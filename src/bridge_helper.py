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
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config  # noqa: E402

MAX_OUTPUT_BYTES = 1024 * 1024
MAX_INLINE_IMAGE_BYTES = 5 * 1024 * 1024
MAX_STAGED_FILE_BYTES = 50 * 1024 * 1024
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


def log(msg: str) -> None:
    try:
        config.LOG_DIR.mkdir(parents=True, exist_ok=True)
        with open(config.HELPER_LOG, "a", encoding="utf-8") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


def ensure_media_dir() -> Path:
    config.MEDIA_TMP_DIR.mkdir(parents=True, exist_ok=True)
    # Best-effort cleanup of stale temporary artifacts older than 24h.
    cutoff = time.time() - MEDIA_TTL_SECONDS
    try:
        for entry in config.MEDIA_TMP_DIR.iterdir():
            if entry.is_file() and entry.stat().st_mtime < cutoff:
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


def is_in_tmp(path: str) -> bool:
    real = os.path.realpath(path)
    return real.startswith("/tmp/") or real.startswith("/private/tmp/")


def unique_tmp_path(stem: str, ext: str) -> Path:
    media_dir = ensure_media_dir()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    token = secrets.token_hex(4)
    safe_stem = "".join(c if c.isalnum() or c in ("-", "_", ".") else "_" for c in stem)[:64] or "artifact"
    return media_dir / f"{stamp}-{token}-{safe_stem}{ext}"


def write_tmp_bytes(data: bytes, stem: str, ext: str) -> str:
    dest = unique_tmp_path(stem, ext)
    dest.write_bytes(data)
    return str(dest)


def is_binary_payload(data: bytes) -> bool:
    if not data:
        return False
    if detect_mime(None, data[:16]) in MIME_TO_EXT:
        return True
    return b"\x00" in data[:4096]


def stage_files(paths: list[str]) -> tuple[list[dict], list[dict], list[str]]:
    """Mirror requested files into /tmp/gemini-shell-bridge/media/ and collect inline image payloads."""
    files: list[dict] = []
    inline_images: list[dict] = []
    errors: list[str] = []

    for raw_path in paths:
        src = os.path.expanduser(raw_path)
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

            if is_in_tmp(src):
                tmp_path = src
            else:
                base = Path(src)
                ext = base.suffix or MIME_TO_EXT.get(mime, "")
                dest = unique_tmp_path(base.stem, ext)
                shutil.copy2(src, dest)
                tmp_path = str(dest)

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


def handle_request(req: dict) -> dict:
    op = req.get("op")
    rid = req.get("id")

    if op == "info":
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
    cwd = req.get("cwd") or os.path.expanduser("~")
    stdin_text = req.get("stdin")
    return_files = list(req.get("returnFiles") or [])
    # Backward compatibility alias for callers using returnImages.
    for p in req.get("returnImages") or []:
        if p not in return_files:
            return_files.append(p)

    try:
        timeout_ms = int(req.get("timeoutMs") or DEFAULT_TIMEOUT_MS)
    except (TypeError, ValueError):
        timeout_ms = DEFAULT_TIMEOUT_MS
    timeout_ms = max(1000, min(timeout_ms, MAX_TIMEOUT_MS))

    if not isinstance(command, str) or not command.strip():
        return {"id": rid, "ok": False, "error": "command required"}
    if not isinstance(args, list) or any(not isinstance(a, str) for a in args):
        return {"id": rid, "ok": False, "error": "args must be string[]"}
    if not isinstance(cwd, str) or not os.path.isdir(cwd):
        return {"id": rid, "ok": False, "error": f"invalid cwd: {cwd!r}"}
    if stdin_text is not None and not isinstance(stdin_text, str):
        return {"id": rid, "ok": False, "error": "stdin must be string"}
    if any(not isinstance(p, str) for p in return_files):
        return {"id": rid, "ok": False, "error": "returnFiles must be string[]"}

    env = dict(os.environ)
    env["PATH"] = config.default_path()
    for k, v in (req.get("env") or {}).items():
        if isinstance(k, str) and isinstance(v, str):
            env[k] = v

    started = time.monotonic()
    proc = None
    try:
        proc = subprocess.Popen(
            [command, *args],
            cwd=cwd,
            env=env,
            stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        input_bytes = stdin_text.encode("utf-8") if stdin_text is not None else None
        stdout_raw, stderr_raw = proc.communicate(input=input_bytes, timeout=timeout_ms / 1000)
        elapsed_ms = int((time.monotonic() - started) * 1000)
        log(f"exec {command} {args[:2]} -> {proc.returncode} ({elapsed_ms}ms)")

        files: list[dict] = []
        inline_images: list[dict] = []
        file_errors: list[str] = []

        result: dict = {
            "id": rid,
            "ok": True,
            "exit": proc.returncode,
            "stdout": "",
            "stderr": stderr_raw[:MAX_OUTPUT_BYTES].decode("utf-8", "replace"),
            "durationMs": elapsed_ms,
        }

        if is_binary_payload(stdout_raw):
            mime = detect_mime(None, stdout_raw[:32])
            ext = MIME_TO_EXT.get(mime, ".bin")
            tmp_path = write_tmp_bytes(stdout_raw, "stdout", ext)
            result["stdoutBinary"] = True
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
            if len(stdout_raw) > MAX_OUTPUT_BYTES:
                result["stdoutTruncated"] = True
                result["stdoutFile"] = write_tmp_bytes(stdout_raw, "stdout", ".txt")

        if len(stderr_raw) > MAX_OUTPUT_BYTES:
            result["stderrTruncated"] = True
            result["stderrFile"] = write_tmp_bytes(stderr_raw, "stderr", ".txt")

        if return_files:
            staged, imgs, errs = stage_files(return_files)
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
        if proc is not None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                proc.kill()
            proc.communicate()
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
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if not line.strip():
                    continue
                try:
                    req = json.loads(line)
                except Exception as e:
                    reply = {"ok": False, "error": f"bad json: {e}"}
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


def main() -> int:
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    sock_path = str(config.SOCKET_PATH)
    if os.path.exists(sock_path):
        try:
            os.unlink(sock_path)
        except OSError:
            pass

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    os.chmod(sock_path, 0o600)
    srv.listen(16)
    log(f"listening {sock_path} pid={os.getpid()}")

    def _shutdown(signum, _frame):
        log(f"received signal {signum}, shutting down")
        try:
            srv.close()
        finally:
            try:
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
        threading.Thread(target=serve_connection, args=(conn,), daemon=True).start()
    return 0


if __name__ == "__main__":
    sys.exit(main())
