#!/usr/bin/env python3
"""Thin stateless stdio MCP server running inside Gemini's seatbelt sandbox.

Forwards tool calls through the shared `mcp_core` dispatcher over the local Unix socket
to `bridge_helper.py`. Uses separate thread pools for normal exec/write waits and fast
control/info requests so concurrent polling can never starve session termination or system.info.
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
from src import config, mcp_core  # noqa: E402

STDOUT_LOCK = threading.Lock()
ACTIVE_LOCK = threading.Lock()
ACTIVE_SOCKS: set[socket.socket] = set()
SHUTTING_DOWN = threading.Event()
EXECUTOR = ThreadPoolExecutor(max_workers=32)
CONTROL_EXECUTOR = ThreadPoolExecutor(max_workers=8)
READONLY_AUTO_ALLOW = os.environ.get("GSB_READONLY_AUTO_ALLOW") == "1"


def log(msg: str) -> None:
    try:
        config.LOG_DIR.mkdir(parents=True, exist_ok=True)
        config.rotate_log(config.MCP_LOG)
        with open(config.MCP_LOG, "a", encoding="utf-8") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


def call_helper(payload: dict, timeout: float = 45.0) -> dict:
    return mcp_core.call_helper(
        payload,
        timeout=timeout,
        shutdown_event=SHUTTING_DOWN,
        active_socks=ACTIVE_SOCKS,
        active_lock=ACTIVE_LOCK,
    )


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
    try:
        result = mcp_core.execute_tool_call(
            mid,
            params,
            transport="local",
            call_fn=call_helper,
            readonly_only=False,
        )
        send({"jsonrpc": "2.0", "id": mid, "result": result})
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
                        "text": json.dumps(
                            {"ok": False, "error": f"{type(e).__name__}: {e}", "transport": "local"},
                            ensure_ascii=False,
                        ),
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
            "result": mcp_core.build_initialize_result(transport="local"),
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
        pool = CONTROL_EXECUTOR if mcp_core.is_fast_control_call(params) else EXECUTOR
        pool.submit(handle_tool_call, mid, params)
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
        CONTROL_EXECUTOR.shutdown(wait=False, cancel_futures=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
