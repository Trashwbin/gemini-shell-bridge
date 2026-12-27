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
import struct
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import audit_log, config  # noqa: E402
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
MAX_MEDIA_TOTAL_BYTES = 256 * 1024 * 1024  # 256 MiB total media quota
SOL_LOCAL = 0
LOCAL_PEERPID = 0x002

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
    audit_log.write_diag_log(config.HELPER_LOG, msg)


def get_peer_pid(conn: socket.socket) -> int | None:
    """Read macOS AF_UNIX peer PID via LOCAL_PEERPID; return None on unsupported platforms/errors."""
    try:
        raw = conn.getsockopt(SOL_LOCAL, LOCAL_PEERPID, 4)
        if len(raw) >= 4:
            pid = struct.unpack("i", raw[:4])[0]
            return pid if pid > 0 else None
    except OSError:
        pass
    return None


def ensure_media_dir(max_total_bytes: int = MAX_MEDIA_TOTAL_BYTES) -> Path:
    ensure_private_dir(config.MEDIA_TMP_ROOT)
    ensure_private_dir(config.MEDIA_TMP_DIR)
    # Best-effort cleanup of stale temporary artifacts older than 24h + LRU total byte quota.
    cutoff = time.time() - MEDIA_TTL_SECONDS
    entries: list[tuple[float, int, Path]] = []
    total_bytes = 0
    try:
        for entry in config.MEDIA_TMP_DIR.iterdir():
            if entry.is_symlink() or not entry.is_file():
                continue
            try:
                st = entry.stat()
            except OSError:
                continue
            if st.st_mtime < cutoff:
                entry.unlink(missing_ok=True)
                continue
            total_bytes += st.st_size
            entries.append((st.st_mtime, st.st_size, entry))
        if total_bytes > max_total_bytes:
            entries.sort(key=lambda item: item[0])
            for _mtime, size, entry in entries:
                if total_bytes <= max_total_bytes:
                    break
                try:
                    entry.unlink(missing_ok=True)
                    total_bytes -= size
                except OSError:
                    pass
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


def _extract_origin_meta(req: dict, peer_pid: int | None) -> dict:
    raw_meta = req.get("_meta")
    meta = dict(raw_meta) if isinstance(raw_meta, dict) else {}
    origin: dict = {
        "transport": str(meta.get("transport") or "direct"),
    }
    for key in ("client", "clientPid", "gatewayPid", "mcpSessionId", "remoteIp", "taskId"):
        val = meta.get(key)
        if val is not None and val != "":
            origin[key] = val
    if peer_pid is not None:
        origin["peerPid"] = peer_pid
    return origin


def _audit_meta_fields(origin: dict) -> dict:
    return {
        k: origin[k]
        for k in ("transport", "client", "clientPid", "gatewayPid", "peerPid", "mcpSessionId", "remoteIp", "taskId")
        if k in origin and origin[k] is not None
    }


def handle_request(
    req: dict,
    manager: TerminalManager | None = None,
    *,
    peer_pid: int | None = None,
) -> dict:
    mgr = manager or TERMINAL_MANAGER
    op = req.get("op")
    rid = req.get("id")
    t0 = time.monotonic()
    origin = _extract_origin_meta(req, peer_pid)

    # `info` stays version-agnostic so CLI status/health probes and older
    # forwarders can diagnose a mismatch without being misled by exec results.
    if op in ("exec", "write") and req.get("bridgeProtocol") != config.HELPER_PROTOCOL_VERSION:
        err = (
            f"helper protocol {config.HELPER_PROTOCOL_VERSION} required; "
            f"got {req.get('bridgeProtocol')!r}. Restart the MCP process together with the helper."
        )
        audit_log.write_audit_event(
            f"shell.{op}",
            **_audit_meta_fields(origin),
            reqId=str(rid) if rid is not None else None,
            ok=False,
            errorCode="HELPER_PROTOCOL_MISMATCH",
            error=err,
            ms=int((time.monotonic() - t0) * 1000),
        )
        return {
            "id": rid,
            "ok": False,
            "errorCode": "HELPER_PROTOCOL_MISMATCH",
            "error": err,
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
        chars = req.get("chars")
        signal_action = req.get("signal")
        resize = req.get("resize")
        raw_encoded_urls = req.get("encodedUrls")

        # Inherit session origin attribution if available.
        sess_meta = mgr.get_session_meta(session_id) if isinstance(session_id, str) and session_id.strip() else {}
        merged_origin = {**sess_meta, **origin}
        if sess_meta.get("taskId") and not origin.get("taskId"):
            merged_origin["taskId"] = sess_meta["taskId"]

        input_meta = audit_log.summarize_input_bytes(chars if isinstance(chars, str) else None)
        url_keys = audit_log.summarize_url_keys(raw_encoded_urls if isinstance(raw_encoded_urls, dict) else None)
        actions: list[str] = []
        if isinstance(chars, str) and chars != "":
            actions.append("write")
        if signal_action is not None:
            actions.append("signal")
        if resize is not None:
            actions.append("resize")
        action_str = "+".join(actions) if actions else "poll"
        resize_str = (
            f"{resize.get('cols')}x{resize.get('rows')}"
            if isinstance(resize, dict) and isinstance(resize.get("cols"), int) and isinstance(resize.get("rows"), int)
            else None
        )

        def _audit_write(res_obj: dict) -> dict:
            audit_log.write_audit_event(
                "shell.write",
                **_audit_meta_fields(merged_origin),
                reqId=str(rid) if rid is not None else None,
                sessionId=session_id if isinstance(session_id, str) else None,
                action=action_str,
                controlSignal=signal_action if isinstance(signal_action, str) else None,
                resize=resize_str,
                charsBytes=input_meta["bytes"],
                hasNewline=input_meta["hasNewline"] or None,
                hasCtrlC=input_meta["hasCtrlC"] or None,
                hasCtrlD=input_meta["hasCtrlD"] or None,
                urlKeys=url_keys or None,
                ok=bool(res_obj.get("ok")),
                status=res_obj.get("status"),
                exit=res_obj.get("exitCode"),
                signal=res_obj.get("signal"),
                ms=int((time.monotonic() - t0) * 1000),
                errorCode=res_obj.get("errorCode"),
                error=res_obj.get("error"),
            )
            return res_obj

        if not isinstance(session_id, str) or not session_id.strip():
            return _audit_write({"id": rid, "ok": False, "error": "sessionId required"})
        if chars is not None and not isinstance(chars, str):
            return _audit_write({"id": rid, "ok": False, "error": "chars must be string"})
        if signal_action is not None and signal_action not in ("interrupt", "terminate", "kill"):
            return _audit_write({"id": rid, "ok": False, "error": f"invalid signal: {signal_action!r}"})
        if resize is not None:
            if (
                not isinstance(resize, dict)
                or not isinstance(resize.get("cols"), int)
                or not isinstance(resize.get("rows"), int)
            ):
                return _audit_write({"id": rid, "ok": False, "error": "resize must be {cols: int, rows: int}"})

        try:
            yield_ms = _parse_int(req.get("yieldMs"), None, "yieldMs")
            cursor = _parse_int(req.get("cursor"), None, "cursor")
            max_output_chars = _parse_int(req.get("maxOutputChars"), DEFAULT_MAX_OUTPUT_CHARS, "maxOutputChars")
            encoded_urls = decode_encoded_urls(raw_encoded_urls)
            resolved_chars = expand_url_placeholders(chars, encoded_urls) if chars is not None else None
        except ValueError as exc:
            return _audit_write({"id": rid, "ok": False, "error": str(exc)})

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
        return _audit_write(res)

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
    raw_encoded_urls = req.get("encodedUrls")

    # Collect zero-persistence audit metadata BEFORE any URL placeholder expansion.
    safe_args_list = [a for a in args if isinstance(a, str)] if isinstance(args, list) else []
    args_summary = audit_log.summarize_args(safe_args_list)
    env_keys, env_keys_truncated = audit_log.summarize_env_keys(raw_env if isinstance(raw_env, dict) else None)
    url_keys = audit_log.summarize_url_keys(raw_encoded_urls if isinstance(raw_encoded_urls, dict) else None)
    stdin_meta = audit_log.summarize_input_bytes(stdin_text if isinstance(stdin_text, str) else None)
    resolved_cwd_for_audit = os.path.expanduser(raw_cwd) if isinstance(raw_cwd, str) and raw_cwd.strip() else None
    if not origin.get("taskId"):
        inferred_task_id = audit_log.extract_task_id(resolved_cwd_for_audit, safe_args_list)
        if inferred_task_id:
            origin["taskId"] = inferred_task_id

    def _audit_exec_fail(error_msg: str, error_code: str | None = None) -> dict:
        audit_log.write_audit_event(
            "shell.exec",
            **_audit_meta_fields(origin),
            reqId=str(rid) if rid is not None else None,
            cwd=resolved_cwd_for_audit,
            cmd=command if isinstance(command, str) else None,
            **args_summary,
            envKeys=env_keys or None,
            envKeysTruncated=env_keys_truncated or None,
            urlKeys=url_keys or None,
            stdinBytes=stdin_meta["bytes"],
            ok=False,
            errorCode=error_code,
            error=error_msg,
            ms=int((time.monotonic() - t0) * 1000),
        )
        out: dict = {"id": rid, "ok": False, "error": error_msg}
        if error_code:
            out["errorCode"] = error_code
        return out

    if raw_return_files is not None and not isinstance(raw_return_files, list):
        return _audit_exec_fail("returnFiles must be string[]")
    if raw_return_images is not None and not isinstance(raw_return_images, list):
        return _audit_exec_fail("returnImages must be string[]")
    if raw_env is not None and not isinstance(raw_env, dict):
        return _audit_exec_fail("env must be object")
    if not isinstance(raw_cwd, str) or not raw_cwd.strip():
        return _audit_exec_fail(f"invalid cwd: {raw_cwd!r}")
    cwd = os.path.expanduser(raw_cwd)

    return_files = list(raw_return_files or [])
    for p in raw_return_images or []:
        if p not in return_files:
            return_files.append(p)

    if not isinstance(command, str) or not command.strip():
        return _audit_exec_fail("command required")
    if not isinstance(args, list) or any(not isinstance(a, str) for a in args):
        return _audit_exec_fail("args must be string[]")
    if not os.path.isdir(cwd):
        return _audit_exec_fail(f"invalid cwd: {raw_cwd!r}")
    if stdin_text is not None and not isinstance(stdin_text, str):
        return _audit_exec_fail("stdin must be string")
    if any(not isinstance(p, str) for p in return_files):
        return _audit_exec_fail("returnFiles must be string[]")

    try:
        yield_ms = _parse_int(req.get("yieldMs"), DEFAULT_EXEC_YIELD_MS, "yieldMs")
        timeout_ms = _parse_int(req.get("timeoutMs"), None, "timeoutMs")
        cols = _parse_int(req.get("cols"), DEFAULT_COLS, "cols")
        rows = _parse_int(req.get("rows"), DEFAULT_ROWS, "rows")
        max_output_chars = _parse_int(req.get("maxOutputChars"), DEFAULT_MAX_OUTPUT_CHARS, "maxOutputChars")
        encoded_urls = decode_encoded_urls(raw_encoded_urls)
    except ValueError as exc:
        return _audit_exec_fail(str(exc))

    env = dict(os.environ)
    env["PATH"] = config.default_path()
    try:
        for k, v in (raw_env or {}).items():
            if not isinstance(k, str) or not isinstance(v, str) or not k or "=" in k or "\x00" in k:
                raise ValueError(f"invalid env entry for key {k!r}")
            env[k] = expand_url_placeholders(v, encoded_urls)

        # Always run placeholder expansion (even when encoded_urls is empty) so unknown
        # GSB_URL placeholders fail fast instead of leaking literally.
        resolved_command = expand_url_placeholders(command, encoded_urls)
        resolved_args = [expand_url_placeholders(a, encoded_urls) for a in args]
        resolved_stdin = expand_url_placeholders(stdin_text, encoded_urls) if stdin_text is not None else None
    except ValueError as exc:
        return _audit_exec_fail(str(exc))

    # Keep helper logs free of decoded URLs, huge scripts, and inline secrets.
    safe_cmd = audit_log.redact_text(audit_log.collapse_ws(command))
    safe_args = audit_log.redact_argv(args[:2])
    display_cmd = f"{safe_cmd} {' '.join(safe_args)}".strip()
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
            cmd=command,
            origin_meta=origin,
        )
        res["id"] = rid
        log(
            f"exec {display_cmd} -> status={res.get('status')} "
            f"exit={res.get('exitCode')} sig={res.get('signal')} sid={res.get('sessionId')} "
            f"({res.get('elapsedMs')}ms)"
        )
        audit_log.write_audit_event(
            "shell.exec",
            **_audit_meta_fields(origin),
            reqId=str(rid) if rid is not None else None,
            sessionId=res.get("sessionId"),
            cwd=cwd,
            cmd=command,
            **args_summary,
            envKeys=env_keys or None,
            envKeysTruncated=env_keys_truncated or None,
            urlKeys=url_keys or None,
            stdinBytes=stdin_meta["bytes"],
            returnFilesCount=len(return_files),
            timeoutMs=timeout_ms,
            ok=bool(res.get("ok")),
            status=res.get("status"),
            exit=res.get("exitCode"),
            signal=res.get("signal"),
            ms=res.get("elapsedMs"),
            outBytes=res.get("nextCursor"),
            truncated=bool(res.get("truncated")),
        )
        return res
    except FileNotFoundError:
        return _audit_exec_fail(f"command not found: {command}")
    except Exception as e:
        return _audit_exec_fail(f"{type(e).__name__}: {e}")


def serve_connection(conn: socket.socket, manager: TerminalManager | None = None) -> None:
    buf = bytearray()
    peer_pid = get_peer_pid(conn)
    try:
        conn.settimeout(120.0)
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf.extend(chunk)
            if len(buf) > MAX_REQUEST_BYTES and b"\n" not in buf:
                conn.sendall(
                    (json.dumps({"ok": False, "error": f"request exceeds {MAX_REQUEST_BYTES} bytes"}) + "\n").encode("utf-8")
                )
                break
            while True:
                nl = buf.find(b"\n")
                if nl < 0:
                    break
                line = bytes(buf[:nl])
                del buf[: nl + 1]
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
                        reply = handle_request(req, manager=manager, peer_pid=peer_pid)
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
        audit_log.harden_log_permissions(config.LOG_DIR)
    except Exception:
        pass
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
