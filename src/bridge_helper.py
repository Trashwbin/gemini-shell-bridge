#!/usr/bin/env python3
"""Unsandboxed local terminal session daemon for gemini-shell-bridge.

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
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config  # noqa: E402
from src.terminal_manager import (  # noqa: E402
    DEFAULT_COLS,
    DEFAULT_EXEC_YIELD_MS,
    DEFAULT_MAX_OUTPUT_CHARS,
    DEFAULT_ROWS,
    TerminalManager,
    ensure_private_dir,
)
from src.url_tokens import decode_encoded_urls, expand_url_placeholders  # noqa: E402

MAX_REQUEST_BYTES = 16 * 1024 * 1024
MAX_INLINE_IMAGE_BYTES = 5 * 1024 * 1024
MAX_STAGED_FILE_BYTES = 50 * 1024 * 1024
MAX_CONCURRENT_CONNS = 64
MEDIA_TTL_SECONDS = 24 * 3600

MIME_TO_EXT = {
    "image/png": ".png",
    "image/jpeg": ".jpg",
    "image/webp": ".webp",
    "image/gif": ".gif",
    "application/pdf": ".pdf",
}

CONN_SEMAPHORE = threading.BoundedSemaphore(MAX_CONCURRENT_CONNS)
LOG_LOCK = threading.Lock()


def log(msg: str) -> None:
    try:
        with LOG_LOCK:
            config.LOG_DIR.mkdir(parents=True, exist_ok=True)
            config.rotate_log(config.HELPER_LOG)
            with open(config.HELPER_LOG, "a", encoding="utf-8") as f:
                f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


def ensure_media_dir() -> Path:
    ensure_private_dir(config.MEDIA_TMP_ROOT)
    ensure_private_dir(config.MEDIA_TMP_DIR)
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


def unique_tmp_path(stem: str, ext: str) -> Path:
    media_dir = ensure_media_dir()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    token = secrets.token_hex(4)
    safe_stem = "".join(c if c.isalnum() or c in ("-", "_", ".") else "_" for c in stem)[:64] or "artifact"
    return media_dir / f"{stamp}-{token}-{safe_stem}{ext}"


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


TERMINAL_MANAGER = TerminalManager(
    stage_files_fn=stage_files,
    log_fn=log,
)


def _parse_int(val: object, default: int | None, field: str) -> int | None:
    if val is None:
        return default
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValueError(f"{field} must be an integer")
    return val


def handle_request(req: dict, manager: TerminalManager | None = None) -> dict:
    mgr = manager or TERMINAL_MANAGER
    op = req.get("op")
    rid = req.get("id")

    # `info` stays version-agnostic so CLI status/health probes and older
    # forwarders can diagnose a mismatch without being misled by exec results.
    if op in ("exec", "write") and req.get("bridgeProtocol") != config.HELPER_PROTOCOL_VERSION:
        return {
            "id": rid,
            "ok": False,
            "errorCode": "HELPER_PROTOCOL_MISMATCH",
            "error": (
                f"helper protocol {config.HELPER_PROTOCOL_VERSION} required; "
                f"got {req.get('bridgeProtocol')!r}. Restart the MCP process together with the helper."
            ),
        }

    if op == "info":
        snap = mgr.info_snapshot()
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
                "mediaTmpDir": str(config.MEDIA_TMP_DIR),
                "capabilities": {
                    "shell": True,
                    "exec": True,
                    "write": True,
                    "sessions": True,
                    "open": True,
                    "network": True,
                    "stdin": True,
                    "returnFiles": True,
                    "encodedUrls": True,
                },
                "path": config.default_path(),
                **snap,
            },
        }

    if op == "write":
        session_id = req.get("sessionId")
        if not isinstance(session_id, str) or not session_id.strip():
            return {"id": rid, "ok": False, "error": "sessionId required"}
        chars = req.get("chars")
        if chars is not None and not isinstance(chars, str):
            return {"id": rid, "ok": False, "error": "chars must be string"}
        signal_action = req.get("signal")
        if signal_action is not None and signal_action not in ("interrupt", "terminate", "kill"):
            return {"id": rid, "ok": False, "error": f"invalid signal: {signal_action!r}"}
        resize = req.get("resize")
        if resize is not None:
            if (
                not isinstance(resize, dict)
                or not isinstance(resize.get("cols"), int)
                or not isinstance(resize.get("rows"), int)
            ):
                return {"id": rid, "ok": False, "error": "resize must be {cols: int, rows: int}"}

        try:
            yield_ms = _parse_int(req.get("yieldMs"), None, "yieldMs")
            cursor = _parse_int(req.get("cursor"), None, "cursor")
            max_output_chars = _parse_int(req.get("maxOutputChars"), DEFAULT_MAX_OUTPUT_CHARS, "maxOutputChars")
            encoded_urls = decode_encoded_urls(req.get("encodedUrls"))
            resolved_chars = expand_url_placeholders(chars, encoded_urls) if chars is not None else None
        except ValueError as exc:
            return {"id": rid, "ok": False, "error": str(exc)}

        res = mgr.write_session(
            session_id=session_id,
            chars=resolved_chars,
            yield_ms=yield_ms,
            cursor=cursor,
            max_output_chars=max_output_chars or DEFAULT_MAX_OUTPUT_CHARS,
            signal_action=signal_action,
            resize=resize,
        )
        res["id"] = rid
        return res

    if op != "exec":
        return {"id": rid, "ok": False, "error": f"unknown op {op!r}"}

    command = req.get("command")
    raw_args = req.get("args")
    args = [] if raw_args is None else raw_args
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

    try:
        yield_ms = _parse_int(req.get("yieldMs"), DEFAULT_EXEC_YIELD_MS, "yieldMs")
        timeout_ms = _parse_int(req.get("timeoutMs"), None, "timeoutMs")
        cols = _parse_int(req.get("cols"), DEFAULT_COLS, "cols")
        rows = _parse_int(req.get("rows"), DEFAULT_ROWS, "rows")
        max_output_chars = _parse_int(req.get("maxOutputChars"), DEFAULT_MAX_OUTPUT_CHARS, "maxOutputChars")
        encoded_urls = decode_encoded_urls(req.get("encodedUrls"))
    except ValueError as exc:
        return {"id": rid, "ok": False, "error": str(exc)}

    env = dict(os.environ)
    env["PATH"] = config.default_path()
    try:
        for k, v in (raw_env or {}).items():
            if not isinstance(k, str) or not isinstance(v, str) or not k or "=" in k or "\x00" in k:
                raise ValueError(f"invalid env entry for key {k!r}")
            env[k] = expand_url_placeholders(v, encoded_urls)

        # Always run placeholder expansion (even when encoded_urls is empty) so unknown
        # {{GSB_URL.<id>}} placeholders fail fast instead of leaking literally.
        resolved_command = expand_url_placeholders(command, encoded_urls)
        resolved_args = [expand_url_placeholders(a, encoded_urls) for a in args]
        resolved_stdin = expand_url_placeholders(stdin_text, encoded_urls) if stdin_text is not None else None
    except ValueError as exc:
        return {"id": rid, "ok": False, "error": str(exc)}

    # Keep helper logs free of decoded URLs: record only raw unexpanded command + first 2 args.
    display_cmd = f"{command} {' '.join(args[:2])}".strip()
    if len(display_cmd) > 120:
        display_cmd = display_cmd[:117] + "..."

    try:
        res = mgr.start_session(
            argv=[resolved_command, *resolved_args],
            display_command=display_cmd,
            cwd=cwd,
            env=env,
            stdin_text=resolved_stdin,
            cols=cols or DEFAULT_COLS,
            rows=rows or DEFAULT_ROWS,
            yield_ms=yield_ms if yield_ms is not None else DEFAULT_EXEC_YIELD_MS,
            timeout_ms=timeout_ms,
            max_output_chars=max_output_chars or DEFAULT_MAX_OUTPUT_CHARS,
            return_files=return_files,
        )
        res["id"] = rid
        log(
            f"exec {command} {args[:2]} -> status={res.get('status')} "
            f"exit={res.get('exitCode')} sid={res.get('sessionId')} ({res.get('elapsedMs')}ms)"
        )
        return res
    except FileNotFoundError:
        return {"id": rid, "ok": False, "error": f"command not found: {command}"}
    except Exception as e:
        return {"id": rid, "ok": False, "error": f"{type(e).__name__}: {e}"}


def serve_connection(conn: socket.socket, manager: TerminalManager | None = None) -> None:
    buf = b""
    try:
        conn.settimeout(120.0)
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > MAX_REQUEST_BYTES and b"\n" not in buf:
                conn.sendall(
                    (json.dumps({"ok": False, "error": f"request exceeds {MAX_REQUEST_BYTES} bytes"}) + "\n").encode("utf-8")
                )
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
                        reply = handle_request(req, manager=manager)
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
    ensure_private_dir(config.DATA_DIR)
    try:
        recovered = TERMINAL_MANAGER.acquire_single_instance_and_recover()
        if recovered:
            log(f"recovered {recovered} stale session process group(s) from prior helper state")
    except RuntimeError as exc:
        log(f"startup aborted: {exc}")
        print(f"error: {exc}", file=sys.stderr)
        return 1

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
    srv.settimeout(0.5)
    log(f"listening {sock_path} pid={os.getpid()} boot={TERMINAL_MANAGER.boot_id} ino={sock_ino}")

    stop_event = threading.Event()
    stop_signal: list[int] = []

    def _shutdown(signum, _frame):
        # Signal handler must remain lock-free and reentrant; defer all cleanup to main's finally block.
        if not stop_signal:
            stop_signal.append(signum)
        stop_event.set()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    try:
        while not stop_event.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError as e:
                if not stop_event.is_set():
                    log(f"accept error: {e}")
                break
            if not CONN_SEMAPHORE.acquire(blocking=False):
                try:
                    conn.sendall(b'{"ok":false,"error":"too many concurrent requests"}\n')
                except Exception:
                    pass
                conn.close()
                continue
            threading.Thread(target=serve_connection, args=(conn, TERMINAL_MANAGER), daemon=True).start()
    finally:
        if stop_signal:
            log(f"received signal {stop_signal[0]}, shutting down")
        TERMINAL_MANAGER.shutdown_all()
        try:
            srv.close()
        finally:
            try:
                if os.lstat(sock_path).st_ino == sock_ino:
                    os.unlink(sock_path)
            except OSError:
                pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
