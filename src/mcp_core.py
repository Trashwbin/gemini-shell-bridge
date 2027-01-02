"""Shared stateless MCP dispatch layer used by both local stdio and remote HTTP gateways.

Both `bridge_mcp.py` (local Gemini Mac App stdio) and `bridge_http.py` (remote Streamable HTTP
via Cloudflare Tunnel) forward through this module to the single host `bridge_helper.py`
daemon over `config.SOCKET_PATH`, guaranteeing one shared `TerminalManager` and session pool.
"""
from __future__ import annotations

import json
import socket
import threading
from typing import Callable

from src import config, terminal_manager


def call_helper(
    payload: dict,
    timeout: float = 45.0,
    *,
    shutdown_event: threading.Event | None = None,
    active_socks: set[socket.socket] | None = None,
    active_lock: threading.Lock | None = None,
) -> dict:
    """Send one JSON request to the single host bridge_helper.py over Unix socket."""
    wire_payload = {"bridgeProtocol": config.HELPER_PROTOCOL_VERSION, **payload}
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)

    if active_lock is not None and active_socks is not None:
        with active_lock:
            if shutdown_event is not None and shutdown_event.is_set():
                sock.close()
                return {"ok": False, "error": "mcp server shutting down"}
            active_socks.add(sock)
    elif shutdown_event is not None and shutdown_event.is_set():
        sock.close()
        return {"ok": False, "error": "mcp server shutting down"}

    try:
        sock.connect(str(config.SOCKET_PATH))
        if shutdown_event is not None and shutdown_event.is_set():
            return {"ok": False, "error": "mcp server shutting down"}
        sock.sendall((json.dumps(wire_payload, ensure_ascii=False) + "\n").encode("utf-8"))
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
        if active_lock is not None and active_socks is not None:
            with active_lock:
                active_socks.discard(sock)
        try:
            sock.close()
        except OSError:
            pass
    line = buf.split(b"\n", 1)[0]
    return json.loads(line) if line else {"ok": False, "error": "empty reply from helper"}


def calc_socket_timeout(yield_ms: object, default_yield_ms: int = 10_000) -> float:
    try:
        y = int(yield_ms) if yield_ms is not None else default_yield_ms
    except (TypeError, ValueError):
        y = default_yield_ms
    y = max(0, min(y, 55_000))
    return (y / 1000.0) + 15.0


def is_fast_control_call(params: dict) -> bool:
    name = params.get("name")
    if name == "system.info":
        return True
    if name == "shell.write":
        args = params.get("arguments")
        if isinstance(args, dict) and (args.get("signal") or args.get("resize")):
            return True
    return False


def build_initialize_result(
    *,
    transport: str = "local",
    client_protocol_version: str | None = None,
    icons: list[dict] | None = None,
) -> dict:
    """Build MCP initialize result with clear local vs remote identity."""
    if transport == "remote":
        version = (
            client_protocol_version
            if client_protocol_version in config.SUPPORTED_MCP_PROTOCOL_VERSIONS
            else config.SUPPORTED_MCP_PROTOCOL_VERSIONS[0]
        )
        server_info: dict = {
            "name": config.REMOTE_SERVER_NAME,
            "version": config.SERVER_VERSION,
        }
        if version >= "2025-06-18":
            server_info["title"] = config.REMOTE_SERVER_NAME
            server_info["description"] = config.REMOTE_SERVER_DESCRIPTION
            server_info["websiteUrl"] = config.SERVER_WEBSITE_URL
        if icons:
            server_info["icons"] = icons
        instructions = config.REMOTE_MCP_INSTRUCTIONS
    else:
        version = (
            client_protocol_version
            if client_protocol_version in config.SUPPORTED_MCP_PROTOCOL_VERSIONS
            else config.MCP_PROTOCOL_VERSION
        )
        server_info = {
            "name": config.SERVER_ID,
            "version": config.SERVER_VERSION,
        }
        if version >= "2025-06-18":
            server_info["title"] = config.SERVER_NAME
            server_info["description"] = config.LOCAL_SERVER_DESCRIPTION
            server_info["websiteUrl"] = config.SERVER_WEBSITE_URL
        instructions = config.MCP_SERVER_INSTRUCTIONS

    return {
        "protocolVersion": version,
        "capabilities": {"tools": {"listChanged": False}},
        "serverInfo": server_info,
        "instructions": instructions,
    }


def _tag_transport(payload: object, transport: str) -> object:
    if isinstance(payload, dict):
        return {**payload, "transport": transport}
    return payload


def _build_wire_meta(transport: str, meta: dict | None) -> dict:
    out: dict = {"transport": transport}
    if isinstance(meta, dict):
        for k, v in meta.items():
            if v is not None:
                out[k] = v
    out.setdefault("transport", transport)
    return out


def execute_tool_call(
    mid: object,
    params: dict,
    *,
    transport: str = "local",
    call_fn: Callable[..., dict] = call_helper,
    meta: dict | None = None,
) -> dict:
    """Dispatch one MCP tools/call request to the shared host helper."""
    name = params.get("name")
    args = params.get("arguments")
    if args is None:
        args = {}
    if not isinstance(args, dict):
        return {
            "content": [
                {
                    "type": "text",
                    "text": json.dumps(
                        {"ok": False, "error": "arguments must be an object", "transport": transport},
                        ensure_ascii=False,
                    ),
                }
            ],
            "isError": True,
        }

    wire_meta = _build_wire_meta(transport, meta)
    content: list[dict] = []
    if name == "system.info":
        res = call_fn({"id": str(mid or "1"), "op": "info", "_meta": wire_meta}, timeout=15.0)
        info_payload = _tag_transport(res.get("info", res), transport)
        content.append({
            "type": "text",
            "text": json.dumps(info_payload, ensure_ascii=False),
        })
    elif name == "shell.exec":
        yield_ms = args.get("yieldMs")
        sock_timeout = calc_socket_timeout(yield_ms, default_yield_ms=10_000)
        res = call_fn(
            {
                "id": str(mid or "1"),
                "op": "exec",
                "command": args.get("command"),
                "args": args.get("args") or [],
                "encodedUrls": args.get("encodedUrls"),
                "cwd": args.get("cwd"),
                "env": args.get("env"),
                "stdin": args.get("stdin"),
                "returnFiles": args.get("returnFiles"),
                "returnImages": args.get("returnImages"),
                "yieldMs": yield_ms,
                "timeoutMs": args.get("timeoutMs"),
                "cols": args.get("cols"),
                "rows": args.get("rows"),
                "maxOutputChars": args.get("maxOutputChars"),
                "_meta": wire_meta,
            },
            timeout=sock_timeout,
        )
        inline_images = res.pop("inlineImages", None) or []
        content.append({
            "type": "text",
            "text": json.dumps(_tag_transport(res, transport), ensure_ascii=False),
        })
        for img in inline_images:
            content.append({
                "type": "image",
                "data": img["data"],
                "mimeType": img["mimeType"],
            })
    elif name == "shell.write":
        yield_ms = args.get("yieldMs")
        wait_for_exit = args.get("waitForExit")
        signal_action = args.get("signal")
        resize = args.get("resize")
        has_chars = bool(args.get("chars"))
        effective_wait_for_exit = (
            wait_for_exit is True
            and not has_chars
            and signal_action is None
            and resize is None
        )
        if signal_action in ("terminate", "kill"):
            default_y = 500
        elif has_chars or signal_action == "interrupt" or resize is not None:
            default_y = terminal_manager.DEFAULT_WRITE_YIELD_MS
        elif effective_wait_for_exit:
            default_y = terminal_manager.DEFAULT_WAIT_FOR_EXIT_YIELD_MS
        else:
            default_y = terminal_manager.DEFAULT_POLL_YIELD_MS
        sock_timeout = calc_socket_timeout(yield_ms, default_yield_ms=default_y)
        res = call_fn(
            {
                "id": str(mid or "1"),
                "op": "write",
                "sessionId": args.get("sessionId"),
                "chars": args.get("chars"),
                "encodedUrls": args.get("encodedUrls"),
                "yieldMs": yield_ms,
                "cursor": args.get("cursor"),
                "maxOutputChars": args.get("maxOutputChars"),
                "signal": args.get("signal"),
                "resize": args.get("resize"),
                "waitForExit": wait_for_exit,
                "_meta": wire_meta,
            },
            timeout=sock_timeout,
        )
        inline_images = res.pop("inlineImages", None) or []
        content.append({
            "type": "text",
            "text": json.dumps(_tag_transport(res, transport), ensure_ascii=False),
        })
        for img in inline_images:
            content.append({
                "type": "image",
                "data": img["data"],
                "mimeType": img["mimeType"],
            })
    else:
        raise ValueError(f"unknown tool {name!r}")

    return {"content": content, "isError": False}
