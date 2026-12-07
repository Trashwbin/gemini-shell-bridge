#!/usr/bin/env python3
"""Thin stdio MCP server running inside Gemini's seatbelt sandbox.

Forwards tool calls over the local Unix socket to bridge_helper.py.
Uses a bounded thread pool for tools/call so ping and concurrent calls are never blocked
by long-running commands.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
import os
import socket
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config  # noqa: E402

STDOUT_LOCK = threading.Lock()
ACTIVE_LOCK = threading.Lock()
ACTIVE_SOCKS: set[socket.socket] = set()
SHUTTING_DOWN = threading.Event()
EXECUTOR = ThreadPoolExecutor(max_workers=8)
READONLY_AUTO_ALLOW = os.environ.get("GSB_READONLY_AUTO_ALLOW") == "1"


def log(msg: str) -> None:
    try:
        config.LOG_DIR.mkdir(parents=True, exist_ok=True)
        config.rotate_log(config.MCP_LOG)
        with open(config.MCP_LOG, "a", encoding="utf-8") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


def call_helper(payload: dict, timeout: float = 930.0) -> dict:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    with ACTIVE_LOCK:
        if SHUTTING_DOWN.is_set():
            sock.close()
            return {"ok": False, "error": "mcp server shutting down"}
        ACTIVE_SOCKS.add(sock)
    try:
        sock.connect(str(config.SOCKET_PATH))
        if SHUTTING_DOWN.is_set():
            return {"ok": False, "error": "mcp server shutting down"}
        sock.sendall((json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8"))
        chunks: list[bytes] = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
            if b"\n" in chunk:
                break
        buf = b"".join(chunks)
    finally:
        with ACTIVE_LOCK:
            ACTIVE_SOCKS.discard(sock)
        try:
            sock.close()
        except OSError:
            pass
    line = buf.split(b"\n", 1)[0]
    return json.loads(line) if line else {"ok": False, "error": "empty reply from helper"}


def send(obj: dict) -> None:
    if SHUTTING_DOWN.is_set():
        return
    encoded = json.dumps(obj, ensure_ascii=False) + "\n"
    with STDOUT_LOCK:
        if SHUTTING_DOWN.is_set():
            return
        try:
            sys.stdout.write(encoded)
            sys.stdout.flush()
        except BrokenPipeError:
            SHUTTING_DOWN.set()


def handle_tool_call(mid, params: dict) -> None:
    name = params.get("name")
    args = params.get("arguments")
    if args is None:
        args = {}
    if not isinstance(args, dict):
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "content": [{"type": "text", "text": json.dumps({"ok": False, "error": "arguments must be an object"})}],
                "isError": True,
            },
        })
        return

    try:
        content: list[dict] = []
        if name == "system.info":
            res = call_helper({"id": str(mid or "1"), "op": "info"}, timeout=30.0)
            content.append({
                "type": "text",
                "text": json.dumps(res.get("info", res), ensure_ascii=False),
            })
        elif name == "shell.exec":
            timeout_ms = args.get("timeoutMs")
            try:
                sock_timeout = (
                    min(max(int(timeout_ms), 1000), 3_600_000) / 1000.0 + 30.0
                    if timeout_ms is not None
                    else 930.0
                )
            except (TypeError, ValueError):
                sock_timeout = 930.0
            res = call_helper(
                {
                    "id": str(mid or "1"),
                    "op": "exec",
                    "command": args.get("command"),
                    "args": args.get("args") or [],
                    "cwd": args.get("cwd"),
                    "env": args.get("env"),
                    "stdin": args.get("stdin"),
                    "returnFiles": args.get("returnFiles"),
                    "returnImages": args.get("returnImages"),
                    "timeoutMs": timeout_ms,
                },
                timeout=sock_timeout,
            )
            inline_images = res.pop("inlineImages", None) or []
            content.append({
                "type": "text",
                "text": json.dumps(res, ensure_ascii=False),
            })
            for img in inline_images:
                content.append({
                    "type": "image",
                    "data": img["data"],
                    "mimeType": img["mimeType"],
                })
        else:
            raise ValueError(f"unknown tool {name!r}")

        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"content": content, "isError": False},
        })
    except Exception as e:
        if SHUTTING_DOWN.is_set():
            return
        log(f"tool error {name}: {type(e).__name__}: {e}")
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "content": [
                    {
                        "type": "text",
                        "text": json.dumps({"ok": False, "error": f"{type(e).__name__}: {e}"}),
                    }
                ],
                "isError": True,
            },
        })


def handle_message(msg: dict) -> None:
    method = msg.get("method")
    mid = msg.get("id")
    params = msg.get("params")
    if not isinstance(params, dict):
        params = {}

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": config.MCP_PROTOCOL_VERSION,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {
                    "name": config.SERVER_ID,
                    "version": config.SERVER_VERSION,
                },
                "instructions": config.MCP_SERVER_INSTRUCTIONS,
            },
        })
        return

    if method in ("notifications/initialized", "notifications/cancelled"):
        return

    if method == "ping":
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
        return

    if method == "tools/list":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"tools": config.get_tools(readonly_auto_allow=READONLY_AUTO_ALLOW)},
        })
        return

    if method == "tools/call":
        EXECUTOR.submit(handle_tool_call, mid, params)
        return

    if mid is not None:
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "error": {"code": -32601, "message": f"method not found: {method}"},
        })


def main() -> int:
    log(f"mcp started pid={os.getpid()}")
    try:
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(msg, dict):
                continue
            try:
                handle_message(msg)
            except Exception as e:
                log(f"handle error: {type(e).__name__}: {e}")
    finally:
        SHUTTING_DOWN.set()
        with ACTIVE_LOCK:
            socks = list(ACTIVE_SOCKS)
        for s in socks:
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        EXECUTOR.shutdown(wait=False, cancel_futures=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
