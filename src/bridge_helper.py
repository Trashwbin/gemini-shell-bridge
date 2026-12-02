#!/usr/bin/env python3
"""Unsandboxed local command executor daemon for gemini-mcp-kit.

Runs as a LaunchAgent outside Gemini's seatbelt sandbox and listens on a
user-private Unix domain socket (0600) with newline-delimited JSON.
"""
from __future__ import annotations

import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config  # noqa: E402

MAX_OUTPUT_BYTES = 1024 * 1024
DEFAULT_TIMEOUT_MS = 900_000
MAX_TIMEOUT_MS = 3_600_000


def log(msg: str) -> None:
    try:
        config.LOG_DIR.mkdir(parents=True, exist_ok=True)
        with open(config.HELPER_LOG, "a", encoding="utf-8") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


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
                "capabilities": {
                    "shell": True,
                    "exec": True,
                    "open": True,
                    "network": True,
                },
                "path": config.default_path(),
            },
        }

    if op != "exec":
        return {"id": rid, "ok": False, "error": f"unknown op {op!r}"}

    command = req.get("command")
    args = req.get("args") or []
    cwd = req.get("cwd") or os.path.expanduser("~")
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

    env = dict(os.environ)
    env["PATH"] = config.default_path()
    for k, v in (req.get("env") or {}).items():
        if isinstance(k, str) and isinstance(v, str):
            env[k] = v

    started = time.monotonic()
    try:
        proc = subprocess.run(
            [command, *args],
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout_ms / 1000,
        )
        elapsed_ms = int((time.monotonic() - started) * 1000)
        log(f"exec {command} {args[:2]} -> {proc.returncode} ({elapsed_ms}ms)")
        return {
            "id": rid,
            "ok": True,
            "exit": proc.returncode,
            "stdout": proc.stdout[:MAX_OUTPUT_BYTES].decode("utf-8", "replace"),
            "stderr": proc.stderr[:MAX_OUTPUT_BYTES].decode("utf-8", "replace"),
            "durationMs": elapsed_ms,
        }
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
