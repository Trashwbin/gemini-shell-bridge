#!/usr/bin/env python3
"""Unsandboxed local command executor daemon for gemini-shell-bridge.

Runs as a LaunchAgent outside Gemini's seatbelt sandbox and listens on a
user-private Unix domain socket (0600) with newline-delimited JSON.
"""
from __future__ import annotations

import base64
import json
import mimetypes
import os
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config  # noqa: E402

MAX_OUTPUT_BYTES = 1024 * 1024
MAX_CAPTURE_BYTES = 50 * 1024 * 1024
MAX_REQUEST_BYTES = 16 * 1024 * 1024
MAX_INLINE_IMAGE_BYTES = 5 * 1024 * 1024
MAX_STAGED_FILE_BYTES = 50 * 1024 * 1024
MAX_CONCURRENT_CONNS = 32
MEDIA_TTL_SECONDS = 24 * 3600
DEFAULT_TIMEOUT_MS = 900_000
MAX_TIMEOUT_MS = 3_600_000

MIME_TO_EXT = {
    "image/png": ".png",
    "image/jpeg": ".jpg",
    "image/webp": ".webp",
    "image/gif": ".gif",
    "application/pdf": ".pdf",
}

CONN_SEMAPHORE = threading.BoundedSemaphore(MAX_CONCURRENT_CONNS)
LOG_LOCK = threading.Lock()
PGIDS_LOCK = threading.Lock()
ACTIVE_PGIDS: set[int] = set()


def log(msg: str) -> None:
    try:
        with LOG_LOCK:
            config.LOG_DIR.mkdir(parents=True, exist_ok=True)
            config.rotate_log(config.HELPER_LOG)
            with open(config.HELPER_LOG, "a", encoding="utf-8") as f:
                f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


def _ensure_private_dir(path: Path) -> None:
    """Create or verify a user-owned, non-symlink 0700 directory (prevents /tmp symlink hijacking)."""
    if path.is_symlink():
        raise PermissionError(f"refusing symlink directory: {path}")
    if not path.exists():
        path.mkdir(mode=0o700, exist_ok=True)
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise PermissionError(f"not a directory: {path}")
    if st.st_uid != os.getuid():
        raise PermissionError(f"directory owned by unexpected uid {st.st_uid}: {path}")
    os.chmod(path, 0o700)


def ensure_media_dir() -> Path:
    _ensure_private_dir(config.MEDIA_TMP_ROOT)
    _ensure_private_dir(config.MEDIA_TMP_DIR)
    # Best-effort cleanup of stale temporary artifacts older than 24h.
    cutoff = time.time() - MEDIA_TTL_SECONDS
    try:
        for entry in config.MEDIA_TMP_DIR.iterdir():
            if not entry.is_symlink() and entry.is_file() and entry.stat().st_mtime < cutoff:
                entry.unlink(missing_ok=True)
    except OSError:
        pass
    return config.MEDIA_TMP_DIR


def detect_mime(path: str | None, data: bytes) -> str:
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data.startswith(b"RIFF") and data[8:12] == b"WEBP":
        return "image/webp"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if data.startswith(b"%PDF-"):
        return "application/pdf"
    if path:
        guessed, _ = mimetypes.guess_type(path)
        if guessed:
            return guessed
    return "application/octet-stream"


def is_owned_in_media_dir(path: str) -> str | None:
    """Return resolved path if path already resolves to a user-owned regular file inside MEDIA_TMP_DIR."""
    try:
        real = os.path.realpath(path)
        media_real = os.path.realpath(str(config.MEDIA_TMP_DIR))
        if not real.startswith(media_real + os.sep):
            return None
        st = os.lstat(real)
        if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid():
            return real
    except OSError:
        return None
    return None


def copy_to_private_tmp(src: str, stem: str, ext: str) -> str:
    dest = unique_tmp_path(stem, ext)
    fd = os.open(str(dest), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "wb") as dst_f, open(src, "rb") as src_f:
            shutil.copyfileobj(src_f, dst_f, length=65536)
    except Exception:
        try:
            dest.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return str(dest)


def unique_tmp_path(stem: str, ext: str) -> Path:
    media_dir = ensure_media_dir()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    token = secrets.token_hex(4)
    safe_stem = "".join(c if c.isalnum() or c in ("-", "_", ".") else "_" for c in stem)[:64] or "artifact"
    return media_dir / f"{stamp}-{token}-{safe_stem}{ext}"


def write_tmp_bytes(data: bytes, stem: str, ext: str) -> str:
    dest = unique_tmp_path(stem, ext)
    fd = os.open(str(dest), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
    except Exception:
        try:
            dest.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return str(dest)


def is_binary_payload(data: bytes) -> bool:
    if not data:
        return False
    if detect_mime(None, data[:16]) in MIME_TO_EXT:
        return True
    return b"\x00" in data[:4096]


def _read_bounded_stream(
    stream,
    limit: int,
    out_buf: bytearray,
    capped_flag: list[bool],
    buf_lock: threading.Lock,
    stop_event: threading.Event,
) -> None:
    """Drain a subprocess pipe without exceeding limit bytes in memory (prevents OOM)."""
    try:
        while True:
            chunk = stream.read(65536)
            if not chunk:
                break
            if stop_event.is_set():
                continue
            with buf_lock:
                if stop_event.is_set():
                    continue
                remaining = limit - len(out_buf)
                if remaining > 0:
                    out_buf.extend(chunk[:remaining])
                    if len(chunk) > remaining:
                        capped_flag[0] = True
                else:
                    capped_flag[0] = True
    except Exception:
        pass
    finally:
        try:
            stream.close()
        except Exception:
            pass


def _write_stdin(stream, data: bytes) -> None:
    try:
        stream.write(data)
    except (BrokenPipeError, OSError):
        pass
    finally:
        try:
            stream.close()
        except OSError:
            pass


def run_bounded_process(
    cmd: list[str],
    cwd: str,
    env: dict[str, str],
    stdin_text: str | None,
    timeout_sec: float,
) -> tuple[int, bytes, bytes, bool, bool]:
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
        stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    with PGIDS_LOCK:
        ACTIVE_PGIDS.add(proc.pid)

    out_buf = bytearray()
    err_buf = bytearray()
    out_capped = [False]
    err_capped = [False]
    out_lock = threading.Lock()
    err_lock = threading.Lock()
    stop_event = threading.Event()

    t_out = threading.Thread(
        target=_read_bounded_stream,
        args=(proc.stdout, MAX_CAPTURE_BYTES, out_buf, out_capped, out_lock, stop_event),
        daemon=True,
    )
    t_err = threading.Thread(
        target=_read_bounded_stream,
        args=(proc.stderr, MAX_CAPTURE_BYTES, err_buf, err_capped, err_lock, stop_event),
        daemon=True,
    )
    t_out.start()
    t_err.start()

    t_in = None
    if stdin_text is not None and proc.stdin is not None:
        t_in = threading.Thread(
            target=_write_stdin, args=(proc.stdin, stdin_text.encode("utf-8")), daemon=True
        )
        t_in.start()

    try:
        returncode = proc.wait(timeout=timeout_sec)
        if t_in is not None:
            t_in.join(timeout=2.0)
        t_out.join(timeout=5.0)
        t_err.join(timeout=5.0)
        stop_event.set()
        with out_lock:
            stdout_bytes = bytes(out_buf)
            stdout_was_capped = out_capped[0]
        with err_lock:
            stderr_bytes = bytes(err_buf)
            stderr_was_capped = err_capped[0]
        return returncode, stdout_bytes, stderr_bytes, stdout_was_capped, stderr_was_capped
    except subprocess.TimeoutExpired:
        stop_event.set()
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            proc.kill()
        proc.wait()
        if t_in is not None:
            t_in.join(timeout=1.0)
        t_out.join(timeout=2.0)
        t_err.join(timeout=2.0)
        raise
    finally:
        with PGIDS_LOCK:
            ACTIVE_PGIDS.discard(proc.pid)


def stage_files(paths: list[str], cwd: str | None = None) -> tuple[list[dict], list[dict], list[str]]:
    """Mirror requested files into /tmp/gemini-shell-bridge-<uid>/media/ and collect inline image payloads."""
    files: list[dict] = []
    inline_images: list[dict] = []
    errors: list[str] = []

    for raw_path in paths:
        src = os.path.expanduser(raw_path)
        if not os.path.isabs(src) and cwd:
            src = os.path.join(cwd, src)
        if not os.path.isfile(src):
            errors.append(f"not found: {raw_path}")
            continue
        try:
            size = os.path.getsize(src)
            if size > MAX_STAGED_FILE_BYTES:
                errors.append(f"too large ({size}B > {MAX_STAGED_FILE_BYTES}B): {raw_path}")
                continue
            with open(src, "rb") as f:
                head = f.read(32)
            mime = detect_mime(src, head)

            existing_media = is_owned_in_media_dir(src)
            if existing_media is not None:
                tmp_path = existing_media
            else:
                base = Path(src)
                ext = base.suffix or MIME_TO_EXT.get(mime, "")
                tmp_path = copy_to_private_tmp(src, base.stem, ext)

            files.append({
                "source": raw_path,
                "tmpPath": tmp_path,
                "mimeType": mime,
                "bytes": size,
            })

            if mime.startswith("image/") and size <= MAX_INLINE_IMAGE_BYTES:
                with open(tmp_path, "rb") as f:
                    raw = f.read()
                inline_images.append({
                    "path": tmp_path,
                    "mimeType": mime,
                    "bytes": len(raw),
                    "data": base64.b64encode(raw).decode("ascii"),
                })
        except Exception as e:
            errors.append(f"stage failed ({raw_path}): {type(e).__name__}: {e}")

    return files, inline_images, errors


def has_full_disk_access() -> bool:
    """Probe real macOS Full Disk Access using a TCC-protected file (no GUI prompt)."""
    probes = [
        os.path.expanduser("~/Library/Application Support/com.apple.TCC/TCC.db"),
        "/Library/Application Support/com.apple.TCC/TCC.db",
    ]
    for path in probes:
        if not os.path.exists(path):
            continue
        try:
            with open(path, "rb") as f:
                f.read(1)
            return True
        except PermissionError:
            return False
        except OSError:
            continue
    return False


def handle_request(req: dict) -> dict:
    op = req.get("op")
    rid = req.get("id")

    if op == "info":
        with PGIDS_LOCK:
            active_execs = len(ACTIVE_PGIDS)
        return {
            "id": rid,
            "ok": True,
            "info": {
                "host": socket.gethostname(),
                "cwd": os.getcwd(),
                "uid": os.getuid(),
                "user": os.environ.get("USER"),
                "helper": config.HELPER_LABEL,
                "version": config.SERVER_VERSION,
                "sandboxed": False,
                "fullDiskAccess": has_full_disk_access(),
                "activeExecs": active_execs,
                "mediaTmpDir": str(config.MEDIA_TMP_DIR),
                "capabilities": {
                    "shell": True,
                    "exec": True,
                    "open": True,
                    "network": True,
                    "stdin": True,
                    "returnFiles": True,
                },
                "path": config.default_path(),
            },
        }

    if op != "exec":
        return {"id": rid, "ok": False, "error": f"unknown op {op!r}"}

    command = req.get("command")
    args = req.get("args") or []
    raw_cwd = req.get("cwd") or "~"
    stdin_text = req.get("stdin")
    raw_return_files = req.get("returnFiles")
    raw_return_images = req.get("returnImages")
    raw_env = req.get("env")

    if raw_return_files is not None and not isinstance(raw_return_files, list):
        return {"id": rid, "ok": False, "error": "returnFiles must be string[]"}
    if raw_return_images is not None and not isinstance(raw_return_images, list):
        return {"id": rid, "ok": False, "error": "returnImages must be string[]"}
    if raw_env is not None and not isinstance(raw_env, dict):
        return {"id": rid, "ok": False, "error": "env must be object"}
    if not isinstance(raw_cwd, str) or not raw_cwd.strip():
        return {"id": rid, "ok": False, "error": f"invalid cwd: {raw_cwd!r}"}
    cwd = os.path.expanduser(raw_cwd)

    return_files = list(raw_return_files or [])
    for p in raw_return_images or []:
        if p not in return_files:
            return_files.append(p)

    raw_timeout = req.get("timeoutMs")
    try:
        timeout_ms = int(raw_timeout) if raw_timeout is not None else DEFAULT_TIMEOUT_MS
    except (TypeError, ValueError):
        timeout_ms = DEFAULT_TIMEOUT_MS
    timeout_ms = max(1000, min(timeout_ms, MAX_TIMEOUT_MS))

    if not isinstance(command, str) or not command.strip():
        return {"id": rid, "ok": False, "error": "command required"}
    if not isinstance(args, list) or any(not isinstance(a, str) for a in args):
        return {"id": rid, "ok": False, "error": "args must be string[]"}
    if not os.path.isdir(cwd):
        return {"id": rid, "ok": False, "error": f"invalid cwd: {raw_cwd!r}"}
    if stdin_text is not None and not isinstance(stdin_text, str):
        return {"id": rid, "ok": False, "error": "stdin must be string"}
    if any(not isinstance(p, str) for p in return_files):
        return {"id": rid, "ok": False, "error": "returnFiles must be string[]"}

    env = dict(os.environ)
    env["PATH"] = config.default_path()
    for k, v in (raw_env or {}).items():
        if isinstance(k, str) and isinstance(v, str):
            env[k] = v

    started = time.monotonic()
    try:
        returncode, stdout_raw, stderr_raw, out_capped, err_capped = run_bounded_process(
            [command, *args], cwd=cwd, env=env, stdin_text=stdin_text, timeout_sec=timeout_ms / 1000
        )
        elapsed_ms = int((time.monotonic() - started) * 1000)
        log(f"exec {command} {args[:2]} -> {returncode} ({elapsed_ms}ms)")

        files: list[dict] = []
        inline_images: list[dict] = []
        file_errors: list[str] = []

        result: dict = {
            "id": rid,
            "ok": True,
            "exit": returncode,
            "stdout": "",
            "stderr": stderr_raw[:MAX_OUTPUT_BYTES].decode("utf-8", "replace"),
            "durationMs": elapsed_ms,
        }

        if is_binary_payload(stdout_raw):
            mime = detect_mime(None, stdout_raw[:32])
            ext = MIME_TO_EXT.get(mime, ".bin")
            tmp_path = write_tmp_bytes(stdout_raw, "stdout", ext)
            result["stdoutBinary"] = True
            if out_capped:
                result["stdoutCaptureCapped"] = True
            files.append({
                "source": "<stdout>",
                "tmpPath": tmp_path,
                "mimeType": mime,
                "bytes": len(stdout_raw),
            })
            if mime.startswith("image/") and len(stdout_raw) <= MAX_INLINE_IMAGE_BYTES:
                inline_images.append({
                    "path": tmp_path,
                    "mimeType": mime,
                    "bytes": len(stdout_raw),
                    "data": base64.b64encode(stdout_raw).decode("ascii"),
                })
        else:
            result["stdout"] = stdout_raw[:MAX_OUTPUT_BYTES].decode("utf-8", "replace")
            if len(stdout_raw) > MAX_OUTPUT_BYTES or out_capped:
                result["stdoutTruncated"] = True
                result["stdoutFile"] = write_tmp_bytes(stdout_raw, "stdout", ".txt")
                if out_capped:
                    result["stdoutCaptureCapped"] = True

        if len(stderr_raw) > MAX_OUTPUT_BYTES or err_capped:
            result["stderrTruncated"] = True
            result["stderrFile"] = write_tmp_bytes(stderr_raw, "stderr", ".txt")
            if err_capped:
                result["stderrCaptureCapped"] = True

        if return_files:
            staged, imgs, errs = stage_files(return_files, cwd=cwd)
            files.extend(staged)
            inline_images.extend(imgs)
            file_errors.extend(errs)

        if files:
            result["files"] = files
        if inline_images:
            result["inlineImages"] = inline_images
        if file_errors:
            result["fileErrors"] = file_errors

        return result
    except subprocess.TimeoutExpired:
        log(f"exec {command} TIMEOUT ({timeout_ms}ms)")
        return {"id": rid, "ok": False, "error": f"timeout after {timeout_ms}ms"}
    except FileNotFoundError:
        return {"id": rid, "ok": False, "error": f"command not found: {command}"}
    except Exception as e:
        return {"id": rid, "ok": False, "error": f"{type(e).__name__}: {e}"}


def serve_connection(conn: socket.socket) -> None:
    buf = b""
    try:
        conn.settimeout(MAX_TIMEOUT_MS / 1000 + 60)
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > MAX_REQUEST_BYTES and b"\n" not in buf:
                conn.sendall((json.dumps({"ok": False, "error": f"request exceeds {MAX_REQUEST_BYTES} bytes"}) + "\n").encode("utf-8"))
                break
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if not line.strip():
                    continue
                try:
                    req = json.loads(line)
                except Exception as e:
                    reply = {"ok": False, "error": f"bad json: {e}"}
                else:
                    if not isinstance(req, dict):
                        reply = {"ok": False, "error": "request must be a JSON object"}
                    else:
                        reply = handle_request(req)
                conn.sendall((json.dumps(reply, ensure_ascii=False) + "\n").encode("utf-8"))
    except Exception as e:
        log(f"conn error: {e}")
    finally:
        try:
            conn.close()
        except Exception:
            pass
        CONN_SEMAPHORE.release()


def main() -> int:
    _ensure_private_dir(config.DATA_DIR)
    sock_path = str(config.SOCKET_PATH)
    if os.path.exists(sock_path) or os.path.islink(sock_path):
        try:
            os.unlink(sock_path)
        except OSError:
            pass

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old_umask = os.umask(0o177)
    try:
        srv.bind(sock_path)
    finally:
        os.umask(old_umask)
    os.chmod(sock_path, 0o600)
    sock_ino = os.lstat(sock_path).st_ino
    srv.listen(MAX_CONCURRENT_CONNS)
    log(f"listening {sock_path} pid={os.getpid()} ino={sock_ino}")

    def _shutdown(signum, _frame):
        log(f"received signal {signum}, shutting down")
        with PGIDS_LOCK:
            pgids = list(ACTIVE_PGIDS)
        for pgid in pgids:
            try:
                os.killpg(pgid, signal.SIGTERM)
            except OSError:
                pass
        if pgids:
            time.sleep(0.2)
            for pgid in pgids:
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except OSError:
                    pass
        try:
            srv.close()
        finally:
            try:
                if os.lstat(sock_path).st_ino == sock_ino:
                    os.unlink(sock_path)
            except OSError:
                pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    while True:
        try:
            conn, _ = srv.accept()
        except OSError as e:
            log(f"accept error: {e}")
            break
        if not CONN_SEMAPHORE.acquire(blocking=False):
            try:
                conn.sendall(b'{"ok":false,"error":"too many concurrent requests"}\n')
            except Exception:
                pass
            conn.close()
            continue
        threading.Thread(target=serve_connection, args=(conn,), daemon=True).start()
    return 0


if __name__ == "__main__":
    sys.exit(main())
