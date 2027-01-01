"""Pure-stdlib Windows ConPTY + Job Object terminal session backend.

Uses Win32 kernel32.dll via ctypes (`CreatePseudoConsole`, `ResizePseudoConsole`,
`ClosePseudoConsole`, `CreateProcessW` with `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`,
and `CreateJobObjectW` with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) so zero
third-party Python wheels are required across Python 3.10-3.14.

Exposes the exact session contract expected by `TerminalManager` in
`src/terminal_manager.py`, feeding output through the shared `src/terminal_vt.py`.
"""
from __future__ import annotations

import ctypes
import ctypes.wintypes as wt
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

from src.terminal_vt import (
    TerminalEmulator,
    collapse_repeated_lines,
    render_clean_text,
    truncate_head_tail,
)

DEFAULT_COLS = 120
DEFAULT_ROWS = 36
MIN_COLS, MAX_COLS = 20, 400
MIN_ROWS, MAX_ROWS = 5, 200
DEFAULT_MAX_OUTPUT_CHARS = 20_000
MIN_MAX_OUTPUT_CHARS = 256
MAX_MAX_OUTPUT_CHARS = 64_000
MAX_RING_BYTES = 1024 * 1024

PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016
EXTENDED_STARTUPINFO_PRESENT = 0x00080000
CREATE_UNICODE_ENVIRONMENT = 0x00000400
STARTF_USESTDHANDLES = 0x00000100
JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS = 9
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000
INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
INFINITE = 0xFFFFFFFF


class COORD(ctypes.Structure):
    _fields_ = [("X", ctypes.c_short), ("Y", ctypes.c_short)]


class STARTUPINFOEXW(ctypes.Structure):
    _fields_ = [
        ("cb", wt.DWORD),
        ("lpReserved", wt.LPWSTR),
        ("lpDesktop", wt.LPWSTR),
        ("lpTitle", wt.LPWSTR),
        ("dwX", wt.DWORD),
        ("dwY", wt.DWORD),
        ("dwXSize", wt.DWORD),
        ("dwYSize", wt.DWORD),
        ("dwXCountChars", wt.DWORD),
        ("dwYCountChars", wt.DWORD),
        ("dwFillAttribute", wt.DWORD),
        ("dwFlags", wt.DWORD),
        ("wShowWindow", wt.WORD),
        ("cbReserved2", wt.WORD),
        ("lpReserved2", ctypes.POINTER(ctypes.c_byte)),
        ("hStdInput", wt.HANDLE),
        ("hStdOutput", wt.HANDLE),
        ("hStdError", wt.HANDLE),
        ("lpAttributeList", ctypes.c_void_p),
    ]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("hProcess", wt.HANDLE),
        ("hThread", wt.HANDLE),
        ("dwProcessId", wt.DWORD),
        ("dwThreadId", wt.DWORD),
    ]


class JOBOBJECT_BASIC_LIMIT_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("PerProcessUserTimeLimit", ctypes.c_int64),
        ("PerJobUserTimeLimit", ctypes.c_int64),
        ("LimitFlags", wt.DWORD),
        ("MinimumWorkingSetSize", ctypes.c_size_t),
        ("MaximumWorkingSetSize", ctypes.c_size_t),
        ("ActiveProcessLimit", wt.DWORD),
        ("Affinity", ctypes.c_size_t),
        ("PriorityClass", wt.DWORD),
        ("SchedulingClass", wt.DWORD),
    ]


class IO_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("ReadOperationCount", ctypes.c_uint64),
        ("WriteOperationCount", ctypes.c_uint64),
        ("OtherOperationCount", ctypes.c_uint64),
        ("ReadTransferCount", ctypes.c_uint64),
        ("WriteTransferCount", ctypes.c_uint64),
        ("OtherTransferCount", ctypes.c_uint64),
    ]


class JOBOBJECT_EXTENDED_LIMIT_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("BasicLimitInformation", JOBOBJECT_BASIC_LIMIT_INFORMATION),
        ("IoInfo", IO_COUNTERS),
        ("ProcessMemoryLimit", ctypes.c_size_t),
        ("JobMemoryLimit", ctypes.c_size_t),
        ("PeakProcessMemoryUsed", ctypes.c_size_t),
        ("PeakJobMemoryUsed", ctypes.c_size_t),
    ]


def _setup_kernel32():
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)

    k32.CreatePipe.argtypes = [
        ctypes.POINTER(wt.HANDLE),
        ctypes.POINTER(wt.HANDLE),
        ctypes.c_void_p,
        wt.DWORD,
    ]
    k32.CreatePipe.restype = wt.BOOL

    k32.CreatePseudoConsole.argtypes = [
        COORD,
        wt.HANDLE,
        wt.HANDLE,
        wt.DWORD,
        ctypes.POINTER(ctypes.c_void_p),
    ]
    k32.CreatePseudoConsole.restype = ctypes.c_long

    k32.ResizePseudoConsole.argtypes = [ctypes.c_void_p, COORD]
    k32.ResizePseudoConsole.restype = ctypes.c_long

    k32.ClosePseudoConsole.argtypes = [ctypes.c_void_p]
    k32.ClosePseudoConsole.restype = None

    k32.InitializeProcThreadAttributeList.argtypes = [
        ctypes.c_void_p,
        wt.DWORD,
        wt.DWORD,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    k32.InitializeProcThreadAttributeList.restype = wt.BOOL

    k32.UpdateProcThreadAttribute.argtypes = [
        ctypes.c_void_p,
        wt.DWORD,
        ctypes.c_size_t,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    k32.UpdateProcThreadAttribute.restype = wt.BOOL

    k32.DeleteProcThreadAttributeList.argtypes = [ctypes.c_void_p]
    k32.DeleteProcThreadAttributeList.restype = None

    k32.CreateProcessW.argtypes = [
        wt.LPCWSTR,
        wt.LPWSTR,
        ctypes.c_void_p,
        ctypes.c_void_p,
        wt.BOOL,
        wt.DWORD,
        ctypes.c_void_p,
        wt.LPCWSTR,
        ctypes.POINTER(STARTUPINFOEXW),
        ctypes.POINTER(PROCESS_INFORMATION),
    ]
    k32.CreateProcessW.restype = wt.BOOL

    k32.CreateJobObjectW.argtypes = [ctypes.c_void_p, wt.LPCWSTR]
    k32.CreateJobObjectW.restype = wt.HANDLE

    k32.SetInformationJobObject.argtypes = [
        wt.HANDLE,
        ctypes.c_int,
        ctypes.c_void_p,
        wt.DWORD,
    ]
    k32.SetInformationJobObject.restype = wt.BOOL

    k32.AssignProcessToJobObject.argtypes = [wt.HANDLE, wt.HANDLE]
    k32.AssignProcessToJobObject.restype = wt.BOOL

    k32.TerminateJobObject.argtypes = [wt.HANDLE, wt.UINT]
    k32.TerminateJobObject.restype = wt.BOOL

    k32.TerminateProcess.argtypes = [wt.HANDLE, wt.UINT]
    k32.TerminateProcess.restype = wt.BOOL

    k32.ReadFile.argtypes = [
        wt.HANDLE,
        ctypes.c_void_p,
        wt.DWORD,
        ctypes.POINTER(wt.DWORD),
        ctypes.c_void_p,
    ]
    k32.ReadFile.restype = wt.BOOL

    k32.WriteFile.argtypes = [
        wt.HANDLE,
        ctypes.c_void_p,
        wt.DWORD,
        ctypes.POINTER(wt.DWORD),
        ctypes.c_void_p,
    ]
    k32.WriteFile.restype = wt.BOOL

    k32.WaitForSingleObject.argtypes = [wt.HANDLE, wt.DWORD]
    k32.WaitForSingleObject.restype = wt.DWORD

    k32.GetExitCodeProcess.argtypes = [wt.HANDLE, ctypes.POINTER(wt.DWORD)]
    k32.GetExitCodeProcess.restype = wt.BOOL

    k32.CloseHandle.argtypes = [wt.HANDLE]
    k32.CloseHandle.restype = wt.BOOL

    return k32


def build_env_block(env: dict[str, str]) -> ctypes.Array:
    """Build a NUL-separated, double-NUL-terminated UTF-16 environment block."""
    merged = {str(k): str(v) for k, v in env.items()}
    merged.setdefault("PYTHONUTF8", "1")
    merged.setdefault("PYTHONIOENCODING", "utf-8")
    merged.setdefault("TERM", "xterm-256color")
    items = sorted(merged.items(), key=lambda kv: kv[0].upper())
    payload = "\0".join(f"{k}={v}" for k, v in items) + "\0\0"
    return ctypes.create_unicode_buffer(payload)


def _close_handle(k32, handle) -> None:
    if handle and handle != INVALID_HANDLE_VALUE:
        try:
            k32.CloseHandle(handle)
        except Exception:
            pass


class WinConPtySession:
    """ConPTY-backed terminal session matching `TerminalSession`'s interface."""

    def __init__(
        self,
        *,
        session_id: str,
        argv: list[str],
        cwd: str,
        env: dict[str, str],
        cols: int = DEFAULT_COLS,
        rows: int = DEFAULT_ROWS,
        log_path: Path,
        log_fd: int,
        ring_bytes: int = MAX_RING_BYTES,
        session_log_bytes: int = 10 * 1024 * 1024,
        timeout_ms: int | None = None,
        return_files: list[str] | None = None,
        stage_files_fn=None,
        on_exit_fn=None,
        cmd_display: str | None = None,
        origin_meta: dict | None = None,
    ) -> None:
        if sys.platform != "win32":
            raise RuntimeError("WinConPtySession can only run on Windows")

        self._k32 = _setup_kernel32()
        self.session_id = session_id
        self.command = argv[0] if argv else ""
        self.args = list(argv[1:]) if len(argv) > 1 else []
        self.cmd_display = cmd_display or subprocess.list2cmdline(argv)
        self.cwd = cwd
        self.cols = max(MIN_COLS, min(MAX_COLS, int(cols)))
        self.rows = max(MIN_ROWS, min(MAX_ROWS, int(rows)))
        self.log_path = log_path
        self._log_fd: int | None = log_fd
        self._log_written = 0
        self._log_truncated = False
        self._session_log_bytes = session_log_bytes
        self._ring_bytes = ring_bytes
        self.timeout_ms = timeout_ms
        self.return_files = list(return_files) if return_files else []
        self._stage_files_fn = stage_files_fn
        self._on_exit_fn = on_exit_fn
        self.origin_meta = dict(origin_meta or {})

        self.created_at = time.time()
        self.started_mono = time.monotonic()
        self.last_output_mono = self.started_mono
        self.finished_at: float | None = None
        self.finished_mono: float | None = None

        self.status = "running"
        self.exit_code: int | None = None
        self.signal_name: str | None = None
        self._killed_by_signal: str | None = None
        self._timed_out = False
        self.staged_files: list[dict] = []
        self.staged_images: list[dict] = []
        self.staged_errors: list[str] = []

        self._cond = threading.Condition()
        self._ring = bytearray()
        self._ring_start_offset = 0
        self.total_bytes = 0
        self.delivered_cursor = 0
        self._screen = TerminalEmulator(cols=self.cols, rows=self.rows)
        self._closed_handles = False

        self._hpc = ctypes.c_void_p()
        self._pipe_in_read = wt.HANDLE()
        self._pipe_in_write = wt.HANDLE()
        self._pipe_out_read = wt.HANDLE()
        self._pipe_out_write = wt.HANDLE()
        self._job_handle = wt.HANDLE()
        self._proc_handle = wt.HANDLE()
        self._thread_handle = wt.HANDLE()
        self.pid = 0
        self.pgid = 0
        self.start_time_str = ""

        self._spawn(argv=argv, cwd=cwd, env=env)

        self._reader_thread = threading.Thread(
            target=self._reader_loop, name=f"conpty-read-{session_id}", daemon=True
        )
        self._waiter_thread = threading.Thread(
            target=self._waiter_loop, name=f"conpty-wait-{session_id}", daemon=True
        )
        self._reader_thread.start()
        self._waiter_thread.start()

        self._timer: threading.Timer | None = None
        if self.timeout_ms is not None and self.timeout_ms > 0:
            self._timer = threading.Timer(self.timeout_ms / 1000.0, self._on_timeout)
            self._timer.daemon = True
            self._timer.start()

    def _spawn(self, *, argv: list[str], cwd: str, env: dict[str, str]) -> None:
        k32 = self._k32
        if not k32.CreatePipe(ctypes.byref(self._pipe_in_read), ctypes.byref(self._pipe_in_write), None, 0):
            raise OSError(ctypes.get_last_error(), "CreatePipe (stdin) failed")
        if not k32.CreatePipe(ctypes.byref(self._pipe_out_read), ctypes.byref(self._pipe_out_write), None, 0):
            self._cleanup_handles()
            raise OSError(ctypes.get_last_error(), "CreatePipe (stdout) failed")

        size = COORD(self.cols, self.rows)
        hr = k32.CreatePseudoConsole(size, self._pipe_in_read, self._pipe_out_write, 0, ctypes.byref(self._hpc))
        _close_handle(k32, self._pipe_in_read)
        _close_handle(k32, self._pipe_out_write)
        self._pipe_in_read = wt.HANDLE()
        self._pipe_out_write = wt.HANDLE()
        if hr != 0:
            self._cleanup_handles()
            raise OSError(f"CreatePseudoConsole failed with HRESULT 0x{hr & 0xFFFFFFFF:08x}")

        attr_size = ctypes.c_size_t(0)
        k32.InitializeProcThreadAttributeList(None, 1, 0, ctypes.byref(attr_size))
        attr_buf = ctypes.create_string_buffer(attr_size.value)
        if not k32.InitializeProcThreadAttributeList(attr_buf, 1, 0, ctypes.byref(attr_size)):
            self._cleanup_handles()
            raise OSError(ctypes.get_last_error(), "InitializeProcThreadAttributeList failed")

        try:
            if not k32.UpdateProcThreadAttribute(
                attr_buf,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                self._hpc,
                ctypes.sizeof(ctypes.c_void_p),
                None,
                None,
            ):
                raise OSError(ctypes.get_last_error(), "UpdateProcThreadAttribute failed")

            si = STARTUPINFOEXW()
            si.cb = ctypes.sizeof(STARTUPINFOEXW)
            si.dwFlags = STARTF_USESTDHANDLES
            si.lpAttributeList = ctypes.cast(attr_buf, ctypes.c_void_p)
            pi = PROCESS_INFORMATION()

            cmd_line = ctypes.create_unicode_buffer(subprocess.list2cmdline(argv))
            env_block = build_env_block(env)
            ok = k32.CreateProcessW(
                None,
                cmd_line,
                None,
                None,
                False,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                ctypes.cast(env_block, ctypes.c_void_p),
                cwd,
                ctypes.byref(si),
                ctypes.byref(pi),
            )
            if not ok:
                raise OSError(ctypes.get_last_error(), f"CreateProcessW failed for {argv[0]!r}")

            self._proc_handle = pi.hProcess
            self._thread_handle = pi.hThread
            self.pid = int(pi.dwProcessId)
            self.pgid = self.pid
            _close_handle(k32, self._thread_handle)
            self._thread_handle = wt.HANDLE()

            job = k32.CreateJobObjectW(None, None)
            if job:
                info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
                info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
                if k32.SetInformationJobObject(
                    job,
                    JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
                    ctypes.byref(info),
                    ctypes.sizeof(info),
                ):
                    if k32.AssignProcessToJobObject(job, self._proc_handle):
                        self._job_handle = job
                    else:
                        _close_handle(k32, job)
                else:
                    _close_handle(k32, job)
        except Exception:
            self._cleanup_handles()
            raise
        finally:
            k32.DeleteProcThreadAttributeList(attr_buf)

    def _cleanup_handles(self) -> None:
        if self._closed_handles:
            return
        self._closed_handles = True
        k32 = self._k32
        if self._hpc and self._hpc.value:
            try:
                k32.ClosePseudoConsole(self._hpc)
            except Exception:
                pass
            self._hpc = ctypes.c_void_p()
        for h_attr in (
            "_pipe_in_read",
            "_pipe_in_write",
            "_pipe_out_read",
            "_pipe_out_write",
            "_job_handle",
            "_proc_handle",
            "_thread_handle",
        ):
            _close_handle(k32, getattr(self, h_attr, None))
            setattr(self, h_attr, wt.HANDLE())
        if self._log_fd is not None:
            try:
                os.close(self._log_fd)
            except OSError:
                pass
            self._log_fd = None

    def _append_bytes(self, data: bytes) -> None:
        if not data:
            return
        with self._cond:
            self.last_output_mono = time.monotonic()
            self.total_bytes += len(data)
            self._ring.extend(data)
            if len(self._ring) > self._ring_bytes:
                drop = len(self._ring) - self._ring_bytes
                del self._ring[:drop]
                self._ring_start_offset += drop
            try:
                self._screen.feed(data)
            except Exception:
                pass
            if self._log_fd is not None and not self._log_truncated:
                remaining = self._session_log_bytes - self._log_written
                if remaining > 0:
                    chunk = data[:remaining]
                    try:
                        os.write(self._log_fd, chunk)
                        self._log_written += len(chunk)
                    except OSError:
                        pass
                if self._log_written >= self._session_log_bytes:
                    self._log_truncated = True
            self._cond.notify_all()

    def _reader_loop(self) -> None:
        k32 = self._k32
        buf = ctypes.create_string_buffer(8192)
        nread = wt.DWORD(0)
        while True:
            h = self._pipe_out_read
            if not h:
                break
            ok = k32.ReadFile(h, buf, 8192, ctypes.byref(nread), None)
            if not ok or nread.value == 0:
                break
            self._append_bytes(buf.raw[: nread.value])

    def _waiter_loop(self) -> None:
        k32 = self._k32
        if self._proc_handle:
            k32.WaitForSingleObject(self._proc_handle, INFINITE)
        code = wt.DWORD(0)
        if self._proc_handle and k32.GetExitCodeProcess(self._proc_handle, ctypes.byref(code)):
            rc = int(code.value)
        else:
            rc = -1

        if self._timer is not None:
            self._timer.cancel()

        if self._hpc and self._hpc.value:
            try:
                k32.ClosePseudoConsole(self._hpc)
            except Exception:
                pass
            self._hpc = ctypes.c_void_p()
        self._reader_thread.join(timeout=1.5)

        if self.return_files and self._stage_files_fn is not None:
            try:
                staged = self._stage_files_fn(self.return_files, self.cwd)
                if len(staged) == 3:
                    files, imgs, errs = staged
                    self.staged_files = files
                    self.staged_images = imgs
                    self.staged_errors = errs
                else:
                    files, errs = staged
                    self.staged_files = files
                    self.staged_errors = errs
            except Exception as exc:
                self.staged_errors = [str(exc)]

        with self._cond:
            self.finished_at = time.time()
            self.finished_mono = time.monotonic()
            if self._timed_out:
                self.status = "timed_out"
                self.exit_code = None
                self.signal_name = self._killed_by_signal or "SIGTERM"
            elif self._killed_by_signal is not None:
                self.status = "signaled"
                self.exit_code = None
                self.signal_name = self._killed_by_signal
            else:
                self.status = "exited"
                self.exit_code = rc
                self.signal_name = None
            self._cond.notify_all()

        self._cleanup_handles()
        if self._on_exit_fn is not None:
            try:
                self._on_exit_fn(self.session_id)
            except Exception:
                pass

    def _on_timeout(self) -> None:
        with self._cond:
            if self.status != "running":
                return
            self._timed_out = True
            self._killed_by_signal = "SIGTERM"
        self.send_signal("terminate")

    def write_bytes(self, data: bytes, timeout: float = 10.0) -> None:
        del timeout
        if not data:
            return
        if not self._pipe_in_write or self.status != "running":
            raise RuntimeError("session is not running")
        written = wt.DWORD(0)
        ok = self._k32.WriteFile(self._pipe_in_write, data, len(data), ctypes.byref(written), None)
        if not ok:
            raise RuntimeError(f"WriteFile failed (err={ctypes.get_last_error()})")

    def write_input(self, chars: str) -> None:
        if not chars:
            return
        self.write_bytes(chars.encode("utf-8"))

    def resize(self, cols: int, rows: int) -> None:
        cols = max(MIN_COLS, min(MAX_COLS, int(cols)))
        rows = max(MIN_ROWS, min(MAX_ROWS, int(rows)))
        with self._cond:
            self.cols = cols
            self.rows = rows
            self._screen.resize(cols, rows)
        if self._hpc and self._hpc.value:
            self._k32.ResizePseudoConsole(self._hpc, COORD(cols, rows))

    def send_signal(self, action: str) -> None:
        if action not in ("interrupt", "terminate", "kill"):
            raise ValueError(f"unknown signal action: {action!r}")
        if action == "interrupt":
            self.write_input("\x03")
            return
        with self._cond:
            if self._killed_by_signal is None:
                self._killed_by_signal = "SIGKILL" if action == "kill" else "SIGTERM"
        if self._job_handle:
            self._k32.TerminateJobObject(self._job_handle, 1)
        elif self._proc_handle:
            self._k32.TerminateProcess(self._proc_handle, 1)

    def terminate_for_shutdown(self) -> None:
        if self.status == "running":
            self.send_signal("terminate")

    def release_memory(self) -> None:
        with self._cond:
            self._ring.clear()

    def wait_for_output(
        self,
        *,
        yield_ms: int,
        wait_for_exit: bool = False,
        min_cursor: int | None = None,
        quiescence_ms: int = 120,
    ) -> None:
        deadline = time.monotonic() + (yield_ms / 1000.0)
        with self._cond:
            start_bytes = self.total_bytes if min_cursor is None else min_cursor
            while self.status == "running":
                now = time.monotonic()
                if now >= deadline:
                    break
                if not wait_for_exit and self.total_bytes > start_bytes:
                    idle = (now - self.last_output_mono) * 1000.0
                    if idle >= quiescence_ms:
                        break
                    wait_sec = min(deadline - now, max(0.01, (quiescence_ms - idle) / 1000.0))
                else:
                    wait_sec = min(deadline - now, 0.2)
                self._cond.wait(timeout=max(0.005, wait_sec))

    def wait_and_read(
        self,
        *,
        yield_ms: int,
        cursor: int | None,
        max_output_chars: int,
        coalesce_on_output: bool = True,
        wait_for_exit: bool = False,
    ) -> dict:
        self.wait_for_output(
            yield_ms=yield_ms,
            wait_for_exit=wait_for_exit or not coalesce_on_output,
            min_cursor=cursor,
        )
        return self.snapshot(cursor=cursor, max_output_chars=max_output_chars)

    def snapshot(
        self,
        *,
        cursor: int | None = None,
        max_output_chars: int = DEFAULT_MAX_OUTPUT_CHARS,
    ) -> dict:
        max_output_chars = max(MIN_MAX_OUTPUT_CHARS, min(MAX_MAX_OUTPUT_CHARS, int(max_output_chars)))
        with self._cond:
            req_cursor = self.delivered_cursor if cursor is None else max(0, int(cursor))
            effective_cursor = max(req_cursor, self._ring_start_offset)
            slice_start = effective_cursor - self._ring_start_offset
            raw_chunk = bytes(self._ring[slice_start:])
            next_cursor = self.total_bytes
            self.delivered_cursor = max(self.delivered_cursor, next_cursor)

            elapsed_ms = int(((self.finished_mono or time.monotonic()) - self.started_mono) * 1000)
            idle_ms = int(max(0.0, time.monotonic() - self.last_output_mono) * 1000)
            status = self.status
            exit_code = self.exit_code
            sig_name = self.signal_name
            alt_screen = bool(getattr(self._screen, "alternate_screen", False))
            screen_snap = self._screen.snapshot() if alt_screen else None

        res: dict = {
            "ok": True,
            "sessionId": self.session_id,
            "status": status,
            "exitCode": exit_code,
            "signal": sig_name,
            "elapsedMs": elapsed_ms,
            "idleMs": idle_ms,
            "cursor": effective_cursor,
            "nextCursor": next_cursor,
        }
        if alt_screen and screen_snap:
            screen_text = screen_snap["screen"]
            truncated = len(screen_text) > max_output_chars
            if truncated:
                screen_text = screen_text[:max_output_chars]
            res["alternateScreen"] = True
            res["screen"] = screen_text
            res["cursorPos"] = screen_snap["cursorPos"]
            res["cols"] = screen_snap["cols"]
            res["rows"] = screen_snap["rows"]
        else:
            cleaned = collapse_repeated_lines(render_clean_text(raw_chunk))
            out_text, truncated = truncate_head_tail(
                cleaned,
                max_output_chars,
                head_ratio=0.20,
                log_file=str(self.log_path),
            )
            res["output"] = out_text

        if truncated or effective_cursor > req_cursor:
            res["truncated"] = True
            res["logFile"] = str(self.log_path)
        if status != "running":
            if self.staged_files:
                res["files"] = self.staged_files
            if self.staged_images:
                res["inlineImages"] = self.staged_images
            if self.staged_errors:
                res["fileErrors"] = self.staged_errors
        return res

    def summary(self) -> dict:
        with self._cond:
            elapsed_ms = int(((self.finished_mono or time.monotonic()) - self.started_mono) * 1000)
            idle_ms = int(max(0.0, time.monotonic() - self.last_output_mono) * 1000)
            return {
                "sessionId": self.session_id,
                "command": self.cmd_display,
                "status": self.status,
                "pid": self.pid,
                "exitCode": self.exit_code,
                "signal": self.signal_name,
                "elapsedMs": elapsed_ms,
                "idleMs": idle_ms,
                "alternateScreen": bool(getattr(self._screen, "alternate_screen", False)),
            }
