"""Thread-safe PTY terminal session manager for bridge_helper.py.

Manages:
- Single-instance flock + stale orphan process-group verification & cleanup (no blind kills).
- PTY sessions launched via the single-threaded native `gsb-pty-launcher` (no fork() in helper).
- Continuous background PTY draining, bounded in-memory ring, private session log files with
  per-session and total directory quotas + TTL, streaming UTF-8/VT screen & text rendering.
- Yield/poll waiting via Condition (never blocks reader thread), graceful process-group cleanup.
"""
from __future__ import annotations

import errno
import json
import os
import secrets
import select
import signal
import stat
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Callable

if sys.platform != "win32":
    import fcntl
    import pty
    import termios
else:
    fcntl = None  # type: ignore[assignment]
    pty = None  # type: ignore[assignment]
    termios = None  # type: ignore[assignment]

_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)

from src import audit_log, config
from src.terminal_vt import (
    TerminalEmulator,
    collapse_repeated_lines,
    find_safe_stream_end,
    render_clean_text,
    truncate_head_tail,
)

DEFAULT_COLS = 120
DEFAULT_ROWS = 36
MIN_COLS, MAX_COLS = 20, 400
MIN_ROWS, MAX_ROWS = 5, 200

DEFAULT_EXEC_YIELD_MS = 10_000
DEFAULT_WRITE_YIELD_MS = 300
DEFAULT_POLL_YIELD_MS = 10_000
DEFAULT_WAIT_FOR_EXIT_YIELD_MS = 15_000
MIN_EXEC_YIELD_MS = 250
MAX_YIELD_MS = 55_000
MIN_TIMEOUT_MS = 1_000
MAX_TIMEOUT_MS = 3_600_000

NON_INTERACTIVE_DEFAULT_ENV: dict[str, str] = {
    "TERM": "xterm-256color",
    "PAGER": "cat",
    "GIT_PAGER": "cat",
    "GH_PAGER": "cat",
    "MANPAGER": "cat",
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_EDITOR": "false",
    "PIP_NO_INPUT": "1",
    "PIP_PROGRESS_BAR": "off",
    "CARGO_TERM_PROGRESS_WHEN": "never",
    "HOMEBREW_NO_AUTO_UPDATE": "1",
}

DEFAULT_MAX_OUTPUT_CHARS = 20_000
MIN_MAX_OUTPUT_CHARS = 256
MAX_MAX_OUTPUT_CHARS = 64_000

MAX_SESSIONS = 32
MAX_RING_BYTES = 1024 * 1024  # 1 MiB per session
MAX_SESSION_LOG_BYTES = 16 * 1024 * 1024  # 16 MiB per session log
MAX_TOTAL_LOG_BYTES = 256 * 1024 * 1024  # 256 MiB across session log dir
SESSION_LOG_TTL_SECONDS = 24 * 3600
EXITED_SESSION_TTL_SECONDS = 300  # keep exited sessions in memory for 5 minutes

EXIT_DRAIN_GRACE_SEC = 0.20  # 200ms grace to drain trailing PTY output after direct child exits
TERM_GRACE_SEC = 1.5
QUIET_COALESCE_SEC = 0.15


def ensure_private_dir(path: Path) -> None:
    """Create or verify a user-owned, non-symlink 0700 directory."""
    if path.is_symlink():
        raise PermissionError(f"refusing symlink directory: {path}")
    if not path.exists():
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise PermissionError(f"not a directory: {path}")
    if sys.platform != "win32":
        if st.st_uid != os.getuid():
            raise PermissionError(f"directory owned by unexpected uid {st.st_uid}: {path}")
        os.chmod(path, 0o700)


def get_process_identity(pid: int) -> tuple[str, int] | None:
    """Return (lstart_str, pgid) for a live process, or None if not running."""
    if pid <= 1 or sys.platform == "win32":
        return None
    try:
        res = subprocess.run(
            ["/bin/ps", "-p", str(pid), "-o", "pgid=,lstart="],
            capture_output=True,
            text=True,
            timeout=2.0,
        )
    except Exception:
        return None
    if res.returncode != 0:
        return None
    line = res.stdout.strip()
    if not line:
        return None
    parts = line.split(None, 1)
    if len(parts) != 2:
        return None
    try:
        pgid = int(parts[0])
    except ValueError:
        return None
    lstart = " ".join(parts[1].split())
    return lstart, pgid


def _signal_name(sig_num: int) -> str:
    try:
        return signal.Signals(sig_num).name
    except ValueError:
        return f"SIG{sig_num}"


def _set_winsize(fd: int, cols: int, rows: int) -> None:
    ws = struct.pack("HHHH", rows, cols, 0, 0)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, ws)


def _kill_pgid_graceful(pgid: int, grace_sec: float = TERM_GRACE_SEC) -> None:
    if pgid <= 1:
        return
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        return
    except OSError:
        return
    deadline = time.monotonic() + grace_sec
    while time.monotonic() < deadline:
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return
        except OSError:
            return
        time.sleep(0.05)
    try:
        os.killpg(pgid, signal.SIGKILL)
    except OSError:
        pass


class TerminalSession:
    """A single PTY-backed terminal session owned by TerminalManager."""

    def __init__(
        self,
        *,
        session_id: str,
        display_command: str,
        cwd: str,
        cols: int,
        rows: int,
        master_fd: int,
        proc: subprocess.Popen,
        log_path: Path,
        log_fd: int,
        timeout_ms: int | None,
        return_files: list[str],
        ring_bytes: int,
        session_log_bytes: int,
        on_exit_callback: Callable[[str], None],
        stage_files_fn: Callable[[list[str], str | None], tuple[list[dict], list[dict], list[str]]] | None = None,
        cmd: str = "",
        origin_meta: dict | None = None,
        on_audit_exit: Callable[["TerminalSession"], None] | None = None,
    ) -> None:
        self.session_id = session_id
        self.display_command = display_command
        self.cmd = cmd or display_command
        self.origin_meta: dict = dict(origin_meta or {})
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
        self.master_fd = master_fd
        self.proc = proc
        self.pid = proc.pid
        self.pgid = proc.pid  # launcher calls setsid(), so pgid == pid
        self.log_path = log_path
        self._log_fd = log_fd
        self.timeout_ms = timeout_ms
        self.return_files = list(return_files)
        self._ring_limit = ring_bytes
        self._session_log_limit = session_log_bytes
        self._on_exit_callback = on_exit_callback
        self._on_audit_exit = on_audit_exit
        self._stage_files_fn = stage_files_fn

        self.started_at = time.monotonic()
        self.last_output_at = self.started_at
        self.finished_at: float | None = None

        self.cond = threading.Condition(threading.Lock())
        self._write_lock = threading.Lock()
        self._master_closed = False
        self._reader_eof = threading.Event()
        self._wake_lock = threading.Lock()
        self._wake_closed = True
        self._wake_r = -1
        self._wake_w = -1
        reader_started = False

        try:
            self._wake_r, self._wake_w = os.pipe()
            self._wake_closed = False
            os.set_blocking(self._wake_r, False)
            os.set_blocking(self._wake_w, False)
            try:
                os.set_blocking(self.master_fd, False)
            except OSError:
                pass

            # Bounded raw byte ring & absolute byte offset tracking.
            self._ring = bytearray()
            self.ring_start_offset = 0
            self.total_bytes = 0
            self.delivered_cursor = 0
            self.log_bytes_written = 0
            self.log_capped = False

            # Streaming UTF-8 + VT screen state.
            self.emulator: TerminalEmulator | None = TerminalEmulator(cols=cols, rows=rows)

            # Lifecycle state.
            self._write_serialize_lock = threading.Lock()
            self._exited = False
            self.status = "running"  # running | exited | signaled | timed_out
            self.exit_code: int | None = None
            self.signal_name: str | None = None
            self._timed_out = False
            self._killed_by_signal: str | None = None
            self._staged_done = False
            self._staged_files: list[dict] = []
            self._staged_images: list[dict] = []
            self._staged_errors: list[str] = []

            # Process start time metadata for stale-orphan verification (non-secret).
            ident = get_process_identity(self.pid)
            self.start_time_str = ident[0] if ident else ""

            self._reader_thread = threading.Thread(target=self._reader_loop, daemon=True)
            self._waiter_thread = threading.Thread(target=self._waiter_loop, daemon=True)
            self._reader_thread.start()
            reader_started = True
            self._waiter_thread.start()
        except Exception:
            if not reader_started:
                with self._write_lock:
                    self._close_master_locked()
                self._close_wake_pipe()
                self._close_log_fd()
            else:
                self._signal_reader_stop()
            raise

    def _close_master_locked(self) -> None:
        if not self._master_closed:
            self._master_closed = True
            try:
                os.close(self.master_fd)
            except OSError:
                pass

    def _signal_reader_stop(self) -> None:
        with self._wake_lock:
            if not self._wake_closed:
                try:
                    os.write(self._wake_w, b"x")
                except OSError:
                    pass

    def _close_wake_pipe(self) -> None:
        with self._wake_lock:
            if self._wake_closed:
                return
            self._wake_closed = True
            for fd in (self._wake_r, self._wake_w):
                try:
                    os.close(fd)
                except OSError:
                    pass

    def _close_log_fd(self) -> None:
        fd = self._log_fd
        if fd is not None and fd >= 0:
            self._log_fd = -1
            try:
                os.close(fd)
            except OSError:
                pass

    def _reader_loop(self) -> None:
        try:
            while True:
                try:
                    rlist, _, _ = select.select([self.master_fd, self._wake_r], [], [], 0.5)
                except (OSError, ValueError):
                    break
                if self._wake_r in rlist:
                    # Drain any remaining buffered bytes once before closing master_fd exclusively.
                    while True:
                        try:
                            chunk = os.read(self.master_fd, 32768)
                        except OSError:
                            break
                        if not chunk:
                            break
                        self._ingest_chunk(chunk)
                    break
                if self.master_fd not in rlist:
                    continue
                eof = False
                while True:
                    try:
                        chunk = os.read(self.master_fd, 32768)
                    except OSError as exc:
                        if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                            break
                        if exc.errno == errno.EINTR:
                            continue
                        eof = True
                        break
                    if not chunk:
                        eof = True
                        break
                    self._ingest_chunk(chunk)
                if eof:
                    break
        finally:
            # Exclusively close master_fd from the reader thread to avoid cross-thread fd reuse races.
            with self._write_lock:
                self._close_master_locked()
            self._close_wake_pipe()
            with self.cond:
                if self.emulator is not None:
                    self.emulator.flush()
                self.cond.notify_all()
            self._reader_eof.set()
            self._close_log_fd()

    def _ingest_chunk(self, chunk: bytes) -> None:
        # Write to private session log file (bounded by _session_log_limit).
        if self._log_fd >= 0 and not self.log_capped:
            remaining = self._session_log_limit - self.log_bytes_written
            if remaining > 0:
                to_write = chunk[:remaining]
                try:
                    os.write(self._log_fd, to_write)
                    self.log_bytes_written += len(to_write)
                except OSError:
                    self.log_capped = True
                if len(chunk) > remaining:
                    self.log_capped = True
            else:
                self.log_capped = True

        now = time.monotonic()
        with self.cond:
            self._ring.extend(chunk)
            self.total_bytes += len(chunk)
            overflow = len(self._ring) - self._ring_limit
            if overflow > 0:
                del self._ring[:overflow]
                self.ring_start_offset += overflow
            if self.emulator is not None:
                self.emulator.feed(chunk)
            self.last_output_at = now
            self.cond.notify_all()

    def _waiter_loop(self) -> None:
        returncode: int | None = None
        try:
            if self.timeout_ms is not None:
                try:
                    returncode = self.proc.wait(timeout=self.timeout_ms / 1000.0)
                except subprocess.TimeoutExpired:
                    self._timed_out = True
                    _kill_pgid_graceful(self.pgid, grace_sec=TERM_GRACE_SEC)
                    try:
                        returncode = self.proc.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        try:
                            self.proc.kill()
                        except OSError:
                            pass
                        returncode = self.proc.wait()
            else:
                returncode = self.proc.wait()
        finally:
            self._exited = True
            # Give reader thread a short grace window to drain trailing kernel PTY buffer bytes.
            if not self._reader_eof.wait(timeout=EXIT_DRAIN_GRACE_SEC):
                # Residual grandchildren may still hold slave fd; terminate remaining process group.
                _kill_pgid_graceful(self.pgid, grace_sec=0.3)
                if not self._reader_eof.wait(timeout=0.15):
                    # Wake the reader thread via pipe so IT closes master_fd exclusively.
                    self._signal_reader_stop()
                    self._reader_eof.wait(timeout=1.0)
            else:
                self._signal_reader_stop()

            now = time.monotonic()
            with self.cond:
                self.finished_at = now
                if self._timed_out:
                    self.status = "timed_out"
                    self.exit_code = None
                    self.signal_name = "SIGKILL" if (returncode is not None and returncode == -signal.SIGKILL) else "SIGTERM"
                elif returncode is not None and returncode < 0:
                    self.status = "signaled"
                    self.exit_code = None
                    self.signal_name = _signal_name(-returncode)
                elif self._killed_by_signal is not None:
                    self.status = "signaled"
                    self.exit_code = None
                    self.signal_name = self._killed_by_signal
                else:
                    self.status = "exited"
                    self.exit_code = returncode if returncode is not None else 0
                    self.signal_name = None
                self.cond.notify_all()

            if self._on_audit_exit is not None:
                try:
                    self._on_audit_exit(self)
                except Exception:
                    pass
            try:
                self._on_exit_callback(self.session_id)
            except Exception:
                pass

    def write_bytes(self, data: bytes, timeout: float = 10.0) -> None:
        if not data:
            return
        deadline = time.monotonic() + max(0.0, float(timeout))
        view = memoryview(data)
        written = 0
        from contextlib import nullcontext
        ser_lock = getattr(self, "_write_serialize_lock", None)
        with (ser_lock if ser_lock is not None else nullcontext()):
            while written < len(data):
                fd_to_wait: int | None = None
                with self._write_lock:
                    if self._master_closed or getattr(self, "_exited", False):
                        raise RuntimeError("session is not running")
                    try:
                        n = os.write(self.master_fd, view[written:])
                    except OSError as exc:
                        if exc.errno == errno.EINTR:
                            continue
                        if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                            fd_to_wait = self.master_fd
                        else:
                            raise RuntimeError(f"write failed: {exc}") from exc
                    else:
                        if n <= 0:
                            raise RuntimeError("short write returned 0 bytes")
                        written += n
                        continue

                # Release _write_lock before select so _reader_loop can close master_fd on exit without blocking.
                if self._master_closed or getattr(self, "_exited", False):
                    raise RuntimeError("session is not running")
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError(f"write timed out after {timeout:.1f}s")
                try:
                    _, wlist, _ = select.select([], [fd_to_wait], [], min(remaining, 0.05))
                except (OSError, ValueError) as sel_exc:
                    if self._master_closed or getattr(self, "_exited", False):
                        raise RuntimeError("session is not running") from sel_exc
                    raise RuntimeError(f"write failed: {sel_exc}") from sel_exc
                if self._master_closed or getattr(self, "_exited", False):
                    raise RuntimeError("session is not running")
                if not wlist and time.monotonic() >= deadline:
                    raise RuntimeError(f"write timed out after {timeout:.1f}s")

    def resize(self, cols: int, rows: int) -> None:
        cols = max(MIN_COLS, min(MAX_COLS, int(cols)))
        rows = max(MIN_ROWS, min(MAX_ROWS, int(rows)))
        with self._write_lock:
            if self._master_closed:
                raise RuntimeError("session is not running")
            _set_winsize(self.master_fd, cols, rows)
        with self.cond:
            self.cols = cols
            self.rows = rows
            if self.emulator is not None:
                self.emulator.resize(cols, rows)
        try:
            os.killpg(self.pgid, signal.SIGWINCH)
        except OSError:
            pass

    def send_signal(self, action: str) -> None:
        if action not in ("interrupt", "terminate", "kill"):
            raise ValueError(f"unknown signal action: {action!r}")
        with self.cond:
            if self.status != "running":
                if action == "interrupt":
                    raise RuntimeError("session is not running")
                # terminate/kill on an already-finished session is a safe no-op (never touch released PGID).
                return
            if action == "terminate":
                self._killed_by_signal = "SIGTERM"
            elif action == "kill":
                self._killed_by_signal = "SIGKILL"
        if action == "interrupt":
            self.write_bytes(b"\x03")
            return
        if action == "terminate":
            _kill_pgid_graceful(self.pgid, grace_sec=TERM_GRACE_SEC)
            return
        try:
            os.killpg(self.pgid, signal.SIGKILL)
        except OSError:
            pass

    def _has_deliverable_output_locked(self, start_cursor: int) -> bool:
        """Return True when the caller can receive new output or a dropped-bytes notice."""
        if self.total_bytes <= start_cursor:
            return False
        if self.status != "running" or (self.emulator is not None and self.emulator.alternate_screen):
            return True
        if start_cursor < self.ring_start_offset:
            return True
        rel_start = start_cursor - self.ring_start_offset
        if len(self._ring) - rel_start >= 512:
            return True
        return find_safe_stream_end(bytes(self._ring[rel_start:])) > 0

    def wait_and_read(
        self,
        *,
        yield_ms: int,
        cursor: int | None,
        max_output_chars: int,
        coalesce_on_output: bool,
        wait_for_exit: bool = False,
    ) -> dict:
        """Wait up to yield_ms for process exit or new output, then build response payload."""
        deadline = time.monotonic() + (yield_ms / 1000.0)
        with self.cond:
            start_cursor = self.delivered_cursor if cursor is None else max(0, int(cursor))
            initial_total = self.total_bytes

            if self.status == "running" and yield_ms > 0:
                if wait_for_exit:
                    # Event-driven sleep: block quietly until process exits or yield_ms elapses.
                    # Background _reader_loop continuously drains the PTY into _ring and log_path.
                    while self.status == "running":
                        rem = deadline - time.monotonic()
                        if rem <= 0:
                            break
                        self.cond.wait(timeout=rem)
                elif coalesce_on_output:
                    # Wait for either exit or new deliverable output; once output arrives, wait a short quiet window.
                    got_new = self._has_deliverable_output_locked(start_cursor)
                    if not got_new:
                        while self.status == "running" and not self._has_deliverable_output_locked(start_cursor):
                            rem = deadline - time.monotonic()
                            if rem <= 0:
                                break
                            self.cond.wait(timeout=rem)
                    if self.status == "running" and self._has_deliverable_output_locked(start_cursor):
                        quiet_deadline = min(deadline, time.monotonic() + QUIET_COALESCE_SEC)
                        while self.status == "running":
                            avail = self.total_bytes - max(start_cursor, self.ring_start_offset)
                            if avail >= max_output_chars:
                                break
                            rem = quiet_deadline - time.monotonic()
                            if rem <= 0:
                                break
                            prev_total = self.total_bytes
                            self.cond.wait(timeout=rem)
                            if self.total_bytes > prev_total:
                                quiet_deadline = min(deadline, time.monotonic() + QUIET_COALESCE_SEC)
                else:
                    # shell.exec mode: wait until exit, deadline, or output fills max_output_chars.
                    while self.status == "running":
                        avail = self.total_bytes - max(start_cursor, self.ring_start_offset)
                        if avail >= max_output_chars and self.total_bytes > initial_total:
                            break
                        rem = deadline - time.monotonic()
                        if rem <= 0:
                            break
                        self.cond.wait(timeout=rem)

            return self._build_snapshot_locked(start_cursor, max_output_chars)

    def _build_snapshot_locked(self, requested_cursor: int, max_output_chars: int) -> dict:
        now = time.monotonic()
        end_ref = self.finished_at if self.finished_at is not None else now
        elapsed_ms = int((end_ref - self.started_at) * 1000)
        idle_ms = int(max(0.0, now - self.last_output_at) * 1000)

        res: dict = {
            "ok": True,
            "sessionId": self.session_id,
            "status": self.status,
            "exitCode": self.exit_code,
            "signal": self.signal_name,
            "elapsedMs": elapsed_ms,
            "idleMs": idle_ms,
            "cursor": requested_cursor,
        }

        if self.emulator is not None and self.emulator.alternate_screen:
            snap = self.emulator.snapshot()
            screen_text = snap["screen"]
            truncated = False
            if len(screen_text) > max_output_chars:
                screen_text = screen_text[:max_output_chars]
                truncated = True
            res["alternateScreen"] = True
            res["screen"] = screen_text
            res["cursorPos"] = snap["cursorPos"]
            res["cols"] = snap["cols"]
            res["rows"] = snap["rows"]
            res["nextCursor"] = self.total_bytes
            self.delivered_cursor = max(self.delivered_cursor, self.total_bytes)
            if truncated:
                res["truncated"] = True
                res["logFile"] = str(self.log_path)
            if self.log_capped:
                res["logCapped"] = True
        else:
            dropped_bytes = 0
            effective_start = requested_cursor
            if effective_start < self.ring_start_offset:
                dropped_bytes = self.ring_start_offset - effective_start
                effective_start = self.ring_start_offset

            was_truncated = False
            if effective_start >= self.total_bytes:
                output_text = ""
                delivered_end = self.total_bytes
            else:
                rel_start = effective_start - self.ring_start_offset
                raw_avail = bytes(self._ring[rel_start:])
                if self.status == "running":
                    safe_len = find_safe_stream_end(raw_avail)
                    raw_slice = raw_avail[:safe_len]
                    delivered_end = effective_start + safe_len
                else:
                    raw_slice = raw_avail
                    delivered_end = self.total_bytes
                cleaned = collapse_repeated_lines(render_clean_text(raw_slice))
                output_text, was_truncated = truncate_head_tail(
                    cleaned,
                    max_output_chars,
                    head_ratio=0.20,
                    log_file=str(self.log_path),
                )

            res["output"] = output_text
            res["nextCursor"] = delivered_end
            self.delivered_cursor = max(self.delivered_cursor, delivered_end)
            if dropped_bytes > 0:
                res["droppedBytes"] = dropped_bytes
                res["truncated"] = True
                res["logFile"] = str(self.log_path)
            elif was_truncated:
                res["truncated"] = True
                res["logFile"] = str(self.log_path)
            if self.log_capped:
                res["logCapped"] = True
                res["logFile"] = str(self.log_path)

        # Stage returnFiles once the session has finished.
        if self.status != "running" and self.return_files and self._stage_files_fn is not None:
            if not self._staged_done:
                self._staged_done = True
                staged, imgs, errs = self._stage_files_fn(self.return_files, self.cwd)
                self._staged_files = staged
                self._staged_images = imgs
                self._staged_errors = errs
            if self._staged_files:
                res["files"] = list(self._staged_files)
            if self._staged_images:
                res["inlineImages"] = list(self._staged_images)
            if self._staged_errors:
                res["fileErrors"] = list(self._staged_errors)

        return res

    def summary(self) -> dict:
        now = time.monotonic()
        with self.cond:
            end_ref = self.finished_at if self.finished_at is not None else now
            return {
                "sessionId": self.session_id,
                "command": self.display_command,
                "status": self.status,
                "pid": self.pid,
                "elapsedMs": int((end_ref - self.started_at) * 1000),
                "idleMs": int(max(0.0, now - self.last_output_at) * 1000),
                "alternateScreen": bool(self.emulator.alternate_screen) if self.emulator is not None else False,
            }

    def release_memory(self) -> None:
        with self.cond:
            self._ring.clear()
            self.ring_start_offset = getattr(self, "total_bytes", 0)
            self._staged_images.clear()
            self._staged_files.clear()
            self._staged_errors.clear()
            if self.status != "running":
                self.emulator = None


class TerminalManager:
    """Global registry and lifecycle owner for all PTY terminal sessions in bridge_helper."""

    def __init__(
        self,
        *,
        data_dir: Path | None = None,
        session_log_dir: Path | None = None,
        socket_path: Path | None = None,
        launcher_path: Path | None = None,
        max_sessions: int = MAX_SESSIONS,
        ring_bytes: int = MAX_RING_BYTES,
        session_log_bytes: int = MAX_SESSION_LOG_BYTES,
        total_log_bytes: int = MAX_TOTAL_LOG_BYTES,
        exited_ttl_sec: float = EXITED_SESSION_TTL_SECONDS,
        stage_files_fn=None,
        log_fn: Callable[[str], None] | None = None,
    ) -> None:
        self.data_dir = data_dir or config.DATA_DIR
        self.session_log_dir = session_log_dir or config.SESSION_LOG_DIR
        self.socket_path = socket_path or config.SOCKET_PATH
        self.state_file = self.data_dir / "helper-state.json"
        self.lock_file = self.data_dir / "helper.lock"
        self.launcher_path = launcher_path
        self.max_sessions = max_sessions
        self.ring_bytes = ring_bytes
        self.session_log_bytes = session_log_bytes
        self.total_log_bytes = total_log_bytes
        self.exited_ttl_sec = exited_ttl_sec
        self._stage_files_fn = stage_files_fn
        self._log = log_fn or (lambda _msg: None)

        self.boot_id = secrets.token_hex(6)
        self._lock = threading.Lock()
        self._sessions: dict[str, TerminalSession] = {}
        self._pending_sessions = 0
        self._foreground_ops = 0
        self._lock_fd: int | None = None
        self._shutting_down = threading.Event()

    def acquire_single_instance_and_recover(self) -> int:
        """Acquire exclusive helper lock and clean up verified stale session process groups."""
        ensure_private_dir(self.data_dir)
        ensure_private_dir(self.session_log_dir.parent)
        ensure_private_dir(self.session_log_dir)

        fd = os.open(str(self.lock_file), os.O_CREAT | os.O_RDWR | _O_NOFOLLOW, 0o600)
        try:
            if sys.platform == "win32":
                from src import platform_win

                platform_win.lock_fd_exclusive(fd, nonblocking=True)
            else:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            os.close(fd)
            raise RuntimeError(f"another helper instance holds {self.lock_file}") from exc
        self._lock_fd = fd

        cleaned = self._recover_stale_state()
        self._write_state_file()
        self._prune_session_logs()
        return cleaned

    def _recover_stale_state(self) -> int:
        if not self.state_file.is_file() or self.state_file.is_symlink():
            return 0
        try:
            raw = json.loads(self.state_file.read_text(encoding="utf-8"))
        except Exception:
            return 0
        if not isinstance(raw, dict):
            return 0

        cleaned = 0
        # Clean up any recorded stale session process groups after verifying pid + start_time + pgid.
        sessions = raw.get("sessions")
        if isinstance(sessions, dict):
            for sid, meta in sessions.items():
                if not isinstance(meta, dict):
                    continue
                pid = meta.get("pid")
                pgid = meta.get("pgid")
                start_time = meta.get("startTime")
                if not isinstance(pid, int) or not isinstance(pgid, int) or not isinstance(start_time, str) or not start_time:
                    continue
                ident = get_process_identity(pid)
                if ident is None:
                    continue
                live_start, live_pgid = ident
                if live_start == start_time and live_pgid == pgid:
                    self._log(f"recovering stale session {sid} pid={pid} pgid={pgid}")
                    _kill_pgid_graceful(pgid, grace_sec=0.5)
                    cleaned += 1
        return cleaned

    def _write_state_file(self) -> None:
        """Persist non-secret helper/session ownership metadata atomically (0600)."""
        if self._shutting_down.is_set():
            return
        try:
            ensure_private_dir(self.data_dir)
            with self._lock:
                sessions_meta = {
                    sid: {
                        "pid": sess.pid,
                        "pgid": sess.pgid,
                        "startTime": sess.start_time_str,
                    }
                    for sid, sess in self._sessions.items()
                    if sess.status == "running" and sess.start_time_str
                }
            helper_ident = get_process_identity(os.getpid())
            payload = {
                "helperPid": os.getpid(),
                "helperStartTime": helper_ident[0] if helper_ident else "",
                "helperBootId": self.boot_id,
                "socketPath": str(self.socket_path),
                "sessions": sessions_meta,
            }
            tmp_path = self.data_dir / f".helper-state.{os.getpid()}.{secrets.token_hex(4)}.tmp"
            fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL | _O_NOFOLLOW, 0o600)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    json.dump(payload, f, separators=(",", ":"))
                os.replace(tmp_path, self.state_file)
            except Exception:
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError:
                    pass
                raise
        except Exception as exc:
            self._log(f"state file write failed: {exc}")

    def _prune_session_logs(self) -> None:
        """Enforce 24h TTL and global log directory byte quota (LRU by mtime)."""
        try:
            ensure_private_dir(self.session_log_dir.parent)
            ensure_private_dir(self.session_log_dir)
            cutoff = time.time() - SESSION_LOG_TTL_SECONDS
            with self._lock:
                active_paths = {s.log_path for s in self._sessions.values() if s.status == "running"}
            entries: list[tuple[float, int, Path]] = []
            total = 0
            for entry in self.session_log_dir.iterdir():
                if entry.is_symlink() or not entry.is_file():
                    continue
                try:
                    st = entry.stat()
                except OSError:
                    continue
                if entry not in active_paths and st.st_mtime < cutoff:
                    entry.unlink(missing_ok=True)
                    continue
                total += st.st_size
                entries.append((st.st_mtime, st.st_size, entry))
            if total > self.total_log_bytes:
                entries.sort(key=lambda item: item[0])
                for _mtime, size, entry in entries:
                    if total <= self.total_log_bytes:
                        break
                    if entry in active_paths:
                        continue
                    try:
                        entry.unlink(missing_ok=True)
                        total -= size
                    except OSError:
                        pass
        except OSError:
            pass

    def _evict_expired_sessions_locked(self) -> None:
        now = time.monotonic()
        expired = [
            sid
            for sid, sess in self._sessions.items()
            if sess.finished_at is not None and (now - sess.finished_at) > self.exited_ttl_sec
        ]
        for sid in expired:
            sess = self._sessions.pop(sid, None)
            if sess is not None:
                sess.release_memory()

    def _open_session_log(self, session_id: str) -> tuple[Path, int]:
        ensure_private_dir(self.session_log_dir.parent)
        ensure_private_dir(self.session_log_dir)
        stamp = time.strftime("%Y%m%d-%H%M%S")
        path = self.session_log_dir / f"{stamp}-{session_id}.log"
        fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL | _O_NOFOLLOW, 0o600)
        return path, fd

    def _resolve_launcher(self) -> Path:
        if self.launcher_path is not None:
            if self.launcher_path.is_file() and os.access(self.launcher_path, os.X_OK):
                return self.launcher_path
            raise RuntimeError(f"configured pty launcher not executable: {self.launcher_path}")
        resolved = config.resolve_pty_launcher()
        if resolved is None:
            raise RuntimeError(
                "gsb-pty-launcher binary not found; run './app/build.sh --compile' or 'gsb install --rebuild'"
            )
        return resolved

    def _on_session_exit(self, _session_id: str) -> None:
        self._write_state_file()

    def _audit_session_exit(self, sess: TerminalSession) -> None:
        with sess.cond:
            end_ref = sess.finished_at if sess.finished_at is not None else time.monotonic()
            total_ms = int((end_ref - sess.started_at) * 1000)
            status = sess.status
            exit_code = sess.exit_code
            sig_name = sess.signal_name
            out_bytes = sess.total_bytes
            log_capped = sess.log_capped
        meta = sess.origin_meta
        audit_log.write_audit_event(
            "shell.exit",
            transport=meta.get("transport") or "direct",
            client=meta.get("client"),
            clientPid=meta.get("clientPid"),
            gatewayPid=meta.get("gatewayPid"),
            peerPid=meta.get("peerPid"),
            mcpSessionId=meta.get("mcpSessionId"),
            remoteIp=meta.get("remoteIp"),
            taskId=meta.get("taskId"),
            sessionId=sess.session_id,
            pid=sess.pid,
            cwd=sess.cwd,
            cmd=sess.cmd,
            status=status,
            exit=exit_code,
            signal=sig_name,
            ms=total_ms,
            outBytes=out_bytes,
            logCapped=log_capped,
        )

    def get_session_meta(self, session_id: str) -> dict:
        with self._lock:
            sess = self._sessions.get(session_id)
            return dict(sess.origin_meta) if sess is not None else {}

    def start_session(
        self,
        *,
        argv: list[str],
        display_command: str,
        cwd: str,
        env: dict[str, str],
        stdin_text: str | None = None,
        cols: int = DEFAULT_COLS,
        rows: int = DEFAULT_ROWS,
        yield_ms: int = DEFAULT_EXEC_YIELD_MS,
        timeout_ms: int | None = None,
        max_output_chars: int = DEFAULT_MAX_OUTPUT_CHARS,
        return_files: list[str] | None = None,
        cmd: str | None = None,
        origin_meta: dict | None = None,
    ) -> dict:
        cols = max(MIN_COLS, min(MAX_COLS, int(cols)))
        rows = max(MIN_ROWS, min(MAX_ROWS, int(rows)))
        yield_ms = max(MIN_EXEC_YIELD_MS, min(MAX_YIELD_MS, int(yield_ms)))
        max_output_chars = max(MIN_MAX_OUTPUT_CHARS, min(MAX_MAX_OUTPUT_CHARS, int(max_output_chars)))
        if timeout_ms is not None:
            timeout_ms = max(MIN_TIMEOUT_MS, min(MAX_TIMEOUT_MS, int(timeout_ms)))

        launcher = None if sys.platform == "win32" else self._resolve_launcher()
        self._prune_session_logs()

        with self._lock:
            self._evict_expired_sessions_locked()
            # A burst of short commands must not accumulate one MiB ring per
            # finished session until the TTL sweeps them. Reclaim finished
            # sessions oldest-first so the registry itself is bounded too.
            finished = sorted(
                (s for s in self._sessions.values() if s.finished_at is not None),
                key=lambda s: s.finished_at,
            )
            while len(self._sessions) + self._pending_sessions >= self.max_sessions and finished:
                victim = finished.pop(0)
                if self._sessions.pop(victim.session_id, None) is not None:
                    victim.release_memory()
            running_count = sum(1 for s in self._sessions.values() if s.status == "running")
            if (
                running_count + self._pending_sessions >= self.max_sessions
                or len(self._sessions) + self._pending_sessions >= self.max_sessions
            ):
                raise RuntimeError(f"too many active terminal sessions (limit {self.max_sessions})")
            session_id = f"ses_{secrets.token_hex(8)}"
            self._pending_sessions += 1
            self._foreground_ops += 1
        registered = False

        try:
            if sys.platform == "win32":
                from src.terminal_win import WinConPtySession

                log_path, log_fd = self._open_session_log(session_id)
                launch_env = dict(env)
                for env_key, env_val in NON_INTERACTIVE_DEFAULT_ENV.items():
                    launch_env.setdefault(env_key, env_val)
                sess = WinConPtySession(
                    session_id=session_id,
                    argv=argv,
                    cwd=cwd,
                    env=launch_env,
                    cols=cols,
                    rows=rows,
                    log_path=log_path,
                    log_fd=log_fd,
                    ring_bytes=self.ring_bytes,
                    session_log_bytes=self.session_log_bytes,
                    timeout_ms=timeout_ms,
                    return_files=return_files or [],
                    stage_files_fn=self._stage_files_fn,
                    on_exit_fn=self._on_session_exit,
                    cmd_display=display_command,
                    origin_meta=origin_meta,
                )
                with self._lock:
                    self._sessions[session_id] = sess
                    self._pending_sessions = max(0, self._pending_sessions - 1)
                    registered = True
                self._write_state_file()
                if stdin_text:
                    sess.write_input(stdin_text)
                return sess.wait_and_read(
                    yield_ms=yield_ms,
                    cursor=0,
                    max_output_chars=max_output_chars,
                    coalesce_on_output=False,
                )
            master_fd, slave_fd = pty.openpty()
            try:
                _set_winsize(master_fd, cols, rows)
                log_path, log_fd = self._open_session_log(session_id)
                try:
                    launch_env = dict(env)
                    for env_key, env_val in NON_INTERACTIVE_DEFAULT_ENV.items():
                        launch_env.setdefault(env_key, env_val)

                    # Use posix_spawn via Popen(pass_fds=(slave_fd,)) with no preexec_fn (safe in multithreaded helper).
                    proc = subprocess.Popen(
                        [str(launcher), str(slave_fd), str(cols), str(rows), *argv],
                        cwd=cwd,
                        env=launch_env,
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        pass_fds=(slave_fd,),
                        close_fds=True,
                    )
                except Exception:
                    try:
                        os.close(log_fd)
                    except OSError:
                        pass
                    try:
                        log_path.unlink(missing_ok=True)
                    except OSError:
                        pass
                    raise
            except Exception:
                try:
                    os.close(master_fd)
                except OSError:
                    pass
                raise
            finally:
                # Parent MUST close slave_fd immediately so master_fd receives EOF/EIO when child exits.
                try:
                    os.close(slave_fd)
                except OSError:
                    pass

            try:
                sess = TerminalSession(
                    session_id=session_id,
                    display_command=display_command,
                    cwd=cwd,
                    cols=cols,
                    rows=rows,
                    master_fd=master_fd,
                    proc=proc,
                    log_path=log_path,
                    log_fd=log_fd,
                    timeout_ms=timeout_ms,
                    return_files=return_files or [],
                    ring_bytes=self.ring_bytes,
                    session_log_bytes=self.session_log_bytes,
                    on_exit_callback=self._on_session_exit,
                    stage_files_fn=self._stage_files_fn,
                    cmd=cmd or (argv[0] if argv else display_command),
                    origin_meta=origin_meta,
                    on_audit_exit=self._audit_session_exit,
                )
            except Exception:
                try:
                    _kill_pgid_graceful(proc.pid, grace_sec=0.2)
                except Exception:
                    pass
                try:
                    proc.kill()
                except OSError:
                    pass
                try:
                    proc.wait(timeout=1.0)
                except Exception:
                    pass
                raise

            with self._lock:
                self._sessions[session_id] = sess
                self._pending_sessions = max(0, self._pending_sessions - 1)
                registered = True
            self._write_state_file()

            if stdin_text:
                data = stdin_text.encode("utf-8")
                threading.Thread(target=self._write_initial_stdin, args=(sess, data), daemon=True).start()

            return sess.wait_and_read(
                yield_ms=yield_ms,
                cursor=0,
                max_output_chars=max_output_chars,
                coalesce_on_output=False,
            )
        finally:
            with self._lock:
                if not registered:
                    self._pending_sessions = max(0, self._pending_sessions - 1)
                self._foreground_ops = max(0, self._foreground_ops - 1)

    @staticmethod
    def _write_initial_stdin(sess: TerminalSession, data: bytes) -> None:
        try:
            sess.write_bytes(data)
        except Exception:
            pass

    def write_session(
        self,
        *,
        session_id: str,
        chars: str | None = None,
        yield_ms: int | None = None,
        cursor: int | None = None,
        max_output_chars: int = DEFAULT_MAX_OUTPUT_CHARS,
        signal_action: str | None = None,
        resize: dict | None = None,
        wait_for_exit: bool = False,
    ) -> dict:
        with self._lock:
            self._evict_expired_sessions_locked()
            sess = self._sessions.get(session_id)
            if sess is None:
                return {
                    "ok": False,
                    "errorCode": "SESSION_NOT_FOUND",
                    "error": f"session not found or expired: {session_id} (helperBootId={self.boot_id})",
                }
            self._foreground_ops += 1

        try:
            max_output_chars = max(MIN_MAX_OUTPUT_CHARS, min(MAX_MAX_OUTPUT_CHARS, int(max_output_chars)))

            if resize is not None:
                if not isinstance(resize, dict) or "cols" not in resize or "rows" not in resize:
                    return {"ok": False, "error": "resize must be {cols, rows}"}
                sess.resize(resize["cols"], resize["rows"])

            has_chars = chars is not None and chars != ""
            if has_chars:
                sess.write_bytes(chars.encode("utf-8"))

            if signal_action is not None:
                sess.send_signal(signal_action)

            effective_wait_for_exit = bool(wait_for_exit) and not has_chars and signal_action is None and resize is None
            if yield_ms is None:
                if signal_action in ("terminate", "kill"):
                    effective_yield_ms = 500
                elif has_chars or signal_action == "interrupt" or resize is not None:
                    effective_yield_ms = DEFAULT_WRITE_YIELD_MS
                elif effective_wait_for_exit:
                    effective_yield_ms = DEFAULT_WAIT_FOR_EXIT_YIELD_MS
                else:
                    effective_yield_ms = DEFAULT_POLL_YIELD_MS
            else:
                effective_yield_ms = max(0, min(MAX_YIELD_MS, int(yield_ms)))

            return sess.wait_and_read(
                yield_ms=effective_yield_ms,
                cursor=cursor,
                max_output_chars=max_output_chars,
                coalesce_on_output=True,
                wait_for_exit=effective_wait_for_exit,
            )
        except (ValueError, RuntimeError) as exc:
            return {"ok": False, "error": str(exc)}
        finally:
            with self._lock:
                self._foreground_ops = max(0, self._foreground_ops - 1)

    def info_snapshot(self) -> dict:
        with self._lock:
            self._evict_expired_sessions_locked()
            sessions = [s.summary() for s in self._sessions.values()]
            active_sessions = sum(1 for s in sessions if s["status"] == "running")
            fg_ops = self._foreground_ops
        return {
            "helperBootId": self.boot_id,
            "activeExecs": fg_ops,
            "activeForegroundOps": fg_ops,
            "activeSessions": active_sessions,
            "maxSessions": self.max_sessions,
            "sessions": sessions,
            "sessionLogDir": str(self.session_log_dir),
            "ptyLauncher": str(self._resolve_launcher_optional() or ""),
        }

    def _resolve_launcher_optional(self) -> Path | None:
        if self.launcher_path is not None:
            return self.launcher_path if self.launcher_path.is_file() else None
        return config.resolve_pty_launcher()

    def shutdown_all(self) -> None:
        """Terminate all active session process groups cleanly on helper shutdown."""
        self._shutting_down.set()
        with self._lock:
            sessions = list(self._sessions.values())
            running = [s for s in sessions if s.status == "running"]
        for sess in running:
            try:
                if sys.platform == "win32":
                    sess.terminate_for_shutdown()
                else:
                    os.killpg(sess.pgid, signal.SIGTERM)
            except OSError:
                pass
        if running:
            deadline = time.monotonic() + 1.0
            while time.monotonic() < deadline:
                if all(s.status != "running" for s in running):
                    break
                time.sleep(0.05)
            for sess in running:
                if sess.status == "running":
                    try:
                        if sys.platform == "win32":
                            sess.send_signal("kill")
                        else:
                            os.killpg(sess.pgid, signal.SIGKILL)
                    except OSError:
                        pass
        # Exit callbacks run after the status flip in _waiter_loop. Join them
        # before removing helper-state so a late callback cannot recreate a
        # stale ownership file after shutdown reports completion.
        deadline = time.monotonic() + 2.0
        for sess in sessions:
            for thread in (sess._waiter_thread, sess._reader_thread):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                if thread is not threading.current_thread():
                    thread.join(timeout=remaining)
        try:
            if self.state_file.exists():
                self.state_file.unlink(missing_ok=True)
        except OSError:
            pass
        if self._lock_fd is not None:
            try:
                if sys.platform == "win32":
                    from src import platform_win

                    platform_win.unlock_fd(self._lock_fd)
                else:
                    fcntl.flock(self._lock_fd, fcntl.LOCK_UN)
                os.close(self._lock_fd)
            except OSError:
                pass
            self._lock_fd = None
