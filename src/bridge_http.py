#!/usr/bin/env python3
"""Remote Streamable HTTP MCP gateway for Gemini Shell Bridge.

Exposes the exact same host `bridge_helper.py` / `TerminalManager` used by local
stdio `bridge_mcp.py` via a high-entropy secret path (`/<secret>/mcp`) over
Cloudflare Tunnel (`cloudflared`, Quick Tunnel or Named Tunnel) or an external reverse proxy.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from urllib.parse import urlsplit

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import audit_log, config, mcp_core  # noqa: E402
from src.terminal_manager import get_process_identity  # noqa: E402

MAX_HTTP_BODY_BYTES = 4 * 1024 * 1024
MAX_CONCURRENT_HTTP_CONNS = 64
HTTP_READ_TIMEOUT_SEC = 30.0
GZIP_MIN_BYTES = 4096
DEFAULT_FIXED_PORT = 18765
QUICK_TUNNEL_URL_RE = re.compile(r"https://[a-z0-9-]+\.trycloudflare\.com")
FAVICON_PATHS = frozenset({
    "/favicon.ico",
    "/favicon.png",
    "/apple-touch-icon.png",
    "/apple-touch-icon-precomposed.png",
})
PROXY_ENV_KEYS = (
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
    "http_proxy",
    "https_proxy",
    "all_proxy",
)


def log(msg: str) -> None:
    audit_log.write_diag_log(config.REMOTE_LOG, msg)


def generate_secret() -> str:
    """Generate a 256-bit URL-safe path secret (43 chars)."""
    return secrets.token_urlsafe(32)


def normalize_public_origin(raw: str | None) -> str:
    text = str(raw or "").strip().rstrip("/")
    if not text:
        return ""
    parsed = urlsplit(text)
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.netloc:
        raise ValueError(f"invalid public URL origin: {raw!r}")
    return f"{parsed.scheme.lower()}://{parsed.netloc}"


def parse_ttl_seconds(raw: str | None) -> int | None:
    if raw is None or not str(raw).strip():
        return None
    text = str(raw).strip().lower()
    m = re.fullmatch(r"(\d+)\s*([smhd]?)", text)
    if not m:
        raise ValueError(f"invalid --ttl duration {raw!r} (examples: 30m, 2h, 900s)")
    amount = int(m.group(1))
    unit = m.group(2) or "s"
    mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}[unit]
    total = amount * mult
    if total <= 0:
        raise ValueError("--ttl must be greater than 0")
    return total


def write_private_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".{os.getpid()}.{secrets.token_hex(4)}.tmp")
    raw = (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        os.write(fd, raw)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    finally:
        os.close(fd)
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def load_remote_config() -> dict:
    try:
        if config.REMOTE_CONFIG_FILE.exists():
            parsed = json.loads(config.REMOTE_CONFIG_FILE.read_text(encoding="utf-8"))
            if isinstance(parsed, dict):
                return parsed
    except Exception:
        pass
    return {}


def save_remote_config(data: dict) -> None:
    write_private_json(config.REMOTE_CONFIG_FILE, data)


def load_remote_state() -> dict | None:
    try:
        if config.REMOTE_STATE_FILE.exists():
            parsed = json.loads(config.REMOTE_STATE_FILE.read_text(encoding="utf-8"))
            if isinstance(parsed, dict):
                return parsed
    except Exception:
        pass
    return None


def clear_remote_state(expected_pid: int | None = None) -> None:
    try:
        if expected_pid is not None:
            st = load_remote_state()
            if st and st.get("pid") != expected_pid:
                return
        config.REMOTE_STATE_FILE.unlink(missing_ok=True)
    except OSError:
        pass


def pid_alive(pid: object) -> bool:
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _pid_matches_identity(pid: object, expected_start: object) -> bool:
    if not pid_alive(pid):
        return False
    if isinstance(expected_start, str) and expected_start:
        ident = get_process_identity(int(pid))
        if not ident or ident[0] != expected_start:
            return False
    return True


def _terminate_pid(pid: object, expected_start: object, timeout: float = 4.0) -> bool:
    if not _pid_matches_identity(pid, expected_start):
        return False
    int_pid = int(pid)
    try:
        os.kill(int_pid, signal.SIGTERM)
    except OSError:
        return False
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline and _pid_matches_identity(int_pid, expected_start):
        time.sleep(0.1)
    if _pid_matches_identity(int_pid, expected_start):
        try:
            os.kill(int_pid, getattr(signal, "SIGKILL", signal.SIGTERM))
        except OSError:
            pass
        end_kill = time.monotonic() + 1.0
        while time.monotonic() < end_kill and _pid_matches_identity(int_pid, expected_start):
            time.sleep(0.05)
    return True


def get_running_remote_state() -> dict | None:
    st = load_remote_state()
    if not st:
        return None
    if _pid_matches_identity(st.get("pid"), st.get("pid_start_time")):
        return st
    clear_remote_state(expected_pid=st.get("pid"))
    return None


def stop_remote_daemon(timeout: float = 5.0) -> bool:
    st = load_remote_state()
    if not st:
        return False
    stopped_main = _terminate_pid(st.get("pid"), st.get("pid_start_time"), timeout=timeout)
    stopped_tunnel = _terminate_pid(st.get("tunnel_pid"), st.get("tunnel_start_time"), timeout=2.0)
    clear_remote_state()
    return stopped_main or stopped_tunnel


def find_cloudflared() -> str | None:
    if sys.platform == "win32":
        from src import platform_win

        found_win = platform_win.find_cloudflared(config.DATA_DIR)
        return str(found_win) if found_win is not None else None
    found = shutil.which("cloudflared")
    if found:
        return found
    for cand in (
        "/opt/homebrew/bin/cloudflared",
        "/usr/local/bin/cloudflared",
        os.path.expanduser("~/.local/bin/cloudflared"),
    ):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def build_clean_tunnel_env(base_env: dict[str, str] | None = None) -> dict[str, str]:
    """Strip proxy env vars and force loopback into NO_PROXY so Clash/Mihomo never hijacks tunnel traffic."""
    env = dict(os.environ if base_env is None else base_env)
    for k in PROXY_ENV_KEYS:
        env.pop(k, None)
    required = ["127.0.0.1", "localhost", "::1"]
    existing_raw = env.get("NO_PROXY") or env.get("no_proxy") or ""
    parts: list[str] = []
    seen: set[str] = set()
    for item in [p.strip() for p in existing_raw.split(",") if p.strip()] + required:
        if item not in seen:
            seen.add(item)
            parts.append(item)
    merged = ",".join(parts)
    env["NO_PROXY"] = merged
    if "no_proxy" in env:
        env["no_proxy"] = merged
    return env


def _wrap_png_as_ico(png_bytes: bytes) -> bytes:
    """Wrap PNG bytes inside a standard 22-byte PNG-in-ICO container."""
    header = struct.pack(
        "<HHHBBBBHHII",
        0,                  # reserved
        1,                  # icon type
        1,                  # image count
        0,                  # width (0 => 256)
        0,                  # height (0 => 256)
        0,                  # color count
        0,                  # reserved
        1,                  # planes
        32,                 # bit count
        len(png_bytes),     # bytes in res
        22,                 # image offset
    )
    return header + png_bytes


def _load_icon_assets() -> tuple[bytes | None, bytes | None]:
    try:
        if config.REMOTE_ICON_PNG.is_file():
            png = config.REMOTE_ICON_PNG.read_bytes()
            return png, _wrap_png_as_ico(png)
    except OSError:
        pass
    return None, None


class RemoteMcpRuntime:
    """Holds runtime state shared across HTTP handler threads."""

    AUTH_FAIL_MAX_BUCKETS = 1024
    AUTH_FAIL_MAX_EVENTS_PER_MIN = 30

    def __init__(
        self,
        *,
        secret: str,
        public_origin: str = "",
        verbose_stdout: bool = False,
    ) -> None:
        self.secret = secret
        self.public_origin = public_origin
        self.verbose_stdout = verbose_stdout
        self.default_session_id = f"gsb_rem_{secrets.token_hex(12)}"
        self.shutdown_event = threading.Event()
        self.active_lock = threading.Lock()
        self.active_socks: set[socket.socket] = set()
        self.png_icon, self.ico_icon = _load_icon_assets()
        self._hint_lock = threading.Lock()
        self._last_tools_call_mono = 0.0
        self._hint_timers: list[threading.Timer] = []
        self._sessions_lock = threading.Lock()
        self._session_clients: dict[str, str] = {}
        self._auth_fail_lock = threading.Lock()
        self._auth_fail_buckets: dict[tuple[str, int], int] = {}
        self._auth_fail_global_bucket: int = -1
        self._auth_fail_global_emitted: int = 0

    def set_session_client(self, session_id: str, client_name: str) -> None:
        if not session_id or not client_name:
            return
        with self._sessions_lock:
            if len(self._session_clients) >= 512 and session_id not in self._session_clients:
                oldest_key = next(iter(self._session_clients))
                self._session_clients.pop(oldest_key, None)
            self._session_clients[session_id] = client_name[:128]

    def get_session_client(self, session_id: str) -> str | None:
        with self._sessions_lock:
            return self._session_clients.get(session_id)

    def record_auth_fail(self, remote_ip: str, method: str) -> None:
        ip = (remote_ip or "unknown")[:64]
        bucket = int(time.time() // 60)
        key = (ip, bucket)
        emit_count: int | None = None
        with self._auth_fail_lock:
            if len(self._auth_fail_buckets) > 256:
                stale = [k for k in self._auth_fail_buckets if k[1] < bucket - 2]
                for k in stale:
                    self._auth_fail_buckets.pop(k, None)
            if key not in self._auth_fail_buckets and len(self._auth_fail_buckets) >= self.AUTH_FAIL_MAX_BUCKETS:
                oldest_key = next(iter(self._auth_fail_buckets))
                self._auth_fail_buckets.pop(oldest_key, None)
            cnt = self._auth_fail_buckets.get(key, 0) + 1
            self._auth_fail_buckets[key] = cnt
            if bucket != self._auth_fail_global_bucket:
                self._auth_fail_global_bucket = bucket
                self._auth_fail_global_emitted = 0
            if (
                (cnt in (1, 5, 20) or (cnt % 100 == 0))
                and self._auth_fail_global_emitted < self.AUTH_FAIL_MAX_EVENTS_PER_MIN
            ):
                self._auth_fail_global_emitted += 1
                emit_count = cnt
        if emit_count is not None:
            audit_log.write_audit_event(
                "gateway.auth_fail",
                transport="remote",
                remoteIp=ip,
                method=str(method or "?")[:16],
                count=emit_count,
                gatewayPid=os.getpid(),
                extra_secrets=(self.secret,),
            )

    def _cancel_hint_timers_locked(self) -> None:
        for t in self._hint_timers:
            try:
                t.cancel()
            except Exception:
                pass
        self._hint_timers.clear()

    def _touch_remote_approval_hint(self, expected_after_mono: float) -> None:
        with self._hint_lock:
            if self.shutdown_event.is_set() or self._last_tools_call_mono >= expected_after_mono:
                return
        tmp: Path | None = None
        try:
            config.DATA_DIR.mkdir(parents=True, exist_ok=True)
            tmp = config.REMOTE_APPROVAL_HINT_FILE.with_name(
                f".{config.REMOTE_APPROVAL_HINT_FILE.name}.{os.getpid()}.{threading.get_ident()}.{secrets.token_hex(4)}.tmp"
            )
            payload = f"{time.time():.3f}\n".encode("utf-8")
            fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
            with os.fdopen(fd, "wb") as fp:
                fp.write(payload)
            os.replace(tmp, config.REMOTE_APPROVAL_HINT_FILE)
        except OSError:
            if tmp is not None:
                try:
                    tmp.unlink(missing_ok=True)
                except OSError:
                    pass

    def note_remote_tools_list(self) -> None:
        """Schedule lightweight approval hints if tools/list is not followed quickly by tools/call.

        When a user invokes Gemini Shell Bridge Remote from mobile/web on a newly synced connector,
        Gemini cloud fetches tools/list and pauses on the consent card before issuing tools/call.
        Touching REMOTE_APPROVAL_HINT_FILE signals the local ApproverEngine to silently reload the
        background Gemini Mac App sidebar and approve the card within seconds.
        """
        now_mono = time.monotonic()
        with self._hint_lock:
            if self.shutdown_event.is_set():
                return
            self._cancel_hint_timers_locked()
            for delay in (1.5, 6.5):
                t = threading.Timer(delay, self._touch_remote_approval_hint, args=(now_mono,))
                t.daemon = True
                self._hint_timers.append(t)
                t.start()

    def note_remote_tools_call(self) -> None:
        with self._hint_lock:
            self._last_tools_call_mono = time.monotonic()
            self._cancel_hint_timers_locked()

    def build_icons(self) -> list[dict]:
        if not self.png_icon or not self.public_origin:
            return []
        return [
            {
                "src": f"{self.public_origin}/favicon.png",
                "mimeType": "image/png",
                "sizes": ["256x256"],
            }
        ]

    def matches_mcp_path(self, raw_path: str) -> bool:
        path_only = urlsplit(raw_path).path
        parts = [p for p in path_only.split("/") if p]
        return (
            len(parts) == 2
            and parts[1] == "mcp"
            and hmac.compare_digest(parts[0], self.secret)
        )

    def call_helper(self, payload: dict, timeout: float = 45.0) -> dict:
        return mcp_core.call_helper(
            payload,
            timeout=timeout,
            shutdown_event=self.shutdown_event,
            active_socks=self.active_socks,
            active_lock=self.active_lock,
        )

    def audit(self, msg: str) -> None:
        log(msg)
        if self.verbose_stdout:
            print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)

    def shutdown_sockets(self) -> None:
        self.shutdown_event.set()
        with self._hint_lock:
            self._cancel_hint_timers_locked()
        with self.active_lock:
            socks = list(self.active_socks)
        for s in socks:
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def _summarize_tool_call(params: dict) -> str:
    name = params.get("name")
    args = params.get("arguments")
    if not isinstance(args, dict):
        return f"tools/call {name}"
    if name == "shell.exec":
        cmd = audit_log.redact_text(audit_log.collapse_ws(str(args.get("command") or "")))
        argv = args.get("args")
        preview_args = [
            item[:80]
            for item in audit_log.redact_argv(argv[:2] if isinstance(argv, list) else [])
        ]
        summary = f"tools/call shell.exec {cmd} {preview_args}"
        return summary[:160] + ("..." if len(summary) > 160 else "")
    if name == "shell.write":
        sid = args.get("sessionId")
        sig = args.get("signal")
        has_chars = bool(args.get("chars"))
        return f"tools/call shell.write sid={sid} chars={has_chars} signal={sig}"
    return f"tools/call {name}"


def _cors_headers() -> dict[str, str]:
    return {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
        "Access-Control-Allow-Headers": (
            "Content-Type, Accept, Authorization, Mcp-Session-Id, "
            "MCP-Protocol-Version, Last-Event-ID"
        ),
        "Access-Control-Expose-Headers": "Mcp-Session-Id",
    }


def make_handler(runtime: RemoteMcpRuntime) -> type[BaseHTTPRequestHandler]:
    class RemoteMcpHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = HTTP_READ_TIMEOUT_SEC

        def setup(self) -> None:
            super().setup()
            try:
                self.request.settimeout(HTTP_READ_TIMEOUT_SEC)
            except OSError:
                pass

        def log_message(self, fmt: str, *args) -> None:
            return

        def _read_request_body(self) -> tuple[bytes | None, int, str]:
            te = (self.headers.get("Transfer-Encoding") or "").lower()
            if "chunked" in te:
                chunks: list[bytes] = []
                total = 0
                while True:
                    size_line = self.rfile.readline(1024)
                    if not size_line:
                        return None, 400, "unexpected EOF in chunked body"
                    size_str = size_line.split(b";", 1)[0].strip()
                    try:
                        chunk_size = int(size_str, 16)
                    except ValueError:
                        return None, 400, "invalid chunk size"
                    if chunk_size < 0:
                        return None, 400, "invalid chunk size"
                    if chunk_size == 0:
                        while True:
                            trailer = self.rfile.readline(4096)
                            if not trailer or trailer in (b"\r\n", b"\n"):
                                break
                        break
                    total += chunk_size
                    if total > MAX_HTTP_BODY_BYTES:
                        return None, 413, "request body too large"
                    data = self.rfile.read(chunk_size)
                    if len(data) != chunk_size:
                        return None, 400, "truncated chunked body"
                    crlf = self.rfile.read(2)
                    if crlf not in (b"\r\n", b"\n", b""):
                        return None, 400, "malformed chunk delimiter"
                    chunks.append(data)
                raw = b"".join(chunks)
                if not raw:
                    return None, 400, "empty chunked body"
                return raw, 200, ""

            try:
                content_length = int(self.headers.get("Content-Length") or "0")
            except ValueError:
                return None, 400, "invalid Content-Length"
            if content_length <= 0 or content_length > MAX_HTTP_BODY_BYTES:
                return None, (413 if content_length > MAX_HTTP_BODY_BYTES else 400), "invalid body size"
            raw = self.rfile.read(content_length)
            if len(raw) != content_length:
                return None, 400, "truncated body"
            return raw, 200, ""

        def _extract_remote_ip(self) -> str:
            cf_ip = (self.headers.get("CF-Connecting-IP") or "").strip()
            if cf_ip:
                return audit_log.collapse_ws(cf_ip)[:64]
            xff = (self.headers.get("X-Forwarded-For") or "").strip()
            if xff:
                first = xff.split(",", 1)[0].strip()
                if first:
                    return audit_log.collapse_ws(first)[:64]
            addr = self.client_address[0] if getattr(self, "client_address", None) else ""
            return str(addr or "")[:64]

        def _session_header(self) -> dict[str, str]:
            incoming = (self.headers.get("Mcp-Session-Id") or "").strip()
            if incoming and not any(ch in incoming for ch in ("\r", "\n", "\x00")) and len(incoming) <= 128:
                return {"Mcp-Session-Id": incoming}
            return {"Mcp-Session-Id": runtime.default_session_id}

        def _send_json(
            self,
            status: int,
            payload: dict,
            extra_headers: dict[str, str] | None = None,
        ) -> None:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            headers = {
                **_cors_headers(),
                "Content-Type": "application/json; charset=utf-8",
                "Cache-Control": "no-store",
                "X-Content-Type-Options": "nosniff",
            }
            if extra_headers:
                headers.update(extra_headers)

            accept_enc = (self.headers.get("Accept-Encoding") or "").lower()
            if len(raw) >= GZIP_MIN_BYTES and "gzip" in accept_enc:
                compressed = gzip.compress(raw, compresslevel=4)
                if len(compressed) < len(raw):
                    raw = compressed
                    headers["Content-Encoding"] = "gzip"
                    headers["Vary"] = "Accept-Encoding"

            headers["Content-Length"] = str(len(raw))
            self.send_response(status)
            for k, v in headers.items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _send_empty(self, status: int, extra_headers: dict[str, str] | None = None) -> None:
            headers = {
                **_cors_headers(),
                "Cache-Control": "no-store",
                "Content-Length": "0",
            }
            if extra_headers:
                headers.update(extra_headers)
            self.send_response(status)
            for k, v in headers.items():
                self.send_header(k, v)
            self.end_headers()

        def _serve_favicon(self, head_only: bool = False) -> bool:
            path_only = urlsplit(self.path).path
            if path_only not in FAVICON_PATHS:
                return False
            if path_only == "/favicon.ico":
                body = runtime.ico_icon
                ctype = "image/x-icon"
            else:
                body = runtime.png_icon
                ctype = "image/png"
            if not body:
                self._send_json(404, {"error": "not_found"})
                return True
            etag = f'"{hashlib.sha256(body).hexdigest()[:16]}"'
            headers = {
                **_cors_headers(),
                "ETag": etag,
                "Cache-Control": "public, max-age=3600",
                "X-Content-Type-Options": "nosniff",
            }
            if (self.headers.get("If-None-Match") or "").strip() == etag:
                self._send_empty(304, headers)
                return True
            headers["Content-Type"] = ctype
            headers["Content-Length"] = str(len(body))
            self.send_response(200)
            for k, v in headers.items():
                self.send_header(k, v)
            self.end_headers()
            if not head_only:
                self.wfile.write(body)
            return True

        def do_OPTIONS(self) -> None:
            self._send_empty(204)

        def do_HEAD(self) -> None:
            if self._serve_favicon(head_only=True):
                return
            self._send_empty(404)

        def do_GET(self) -> None:
            if self._serve_favicon(head_only=False):
                return
            if runtime.matches_mcp_path(self.path):
                self._send_empty(405, {"Allow": "POST, DELETE, OPTIONS"})
                return
            runtime.record_auth_fail(self._extract_remote_ip(), "GET")
            self._send_json(404, {"error": "not_found"})

        def do_DELETE(self) -> None:
            if runtime.matches_mcp_path(self.path):
                self._send_empty(200)
                return
            runtime.record_auth_fail(self._extract_remote_ip(), "DELETE")
            self._send_json(404, {"error": "not_found"})

        def do_POST(self) -> None:
            if not runtime.matches_mcp_path(self.path):
                runtime.record_auth_fail(self._extract_remote_ip(), "POST")
                self._send_json(404, {"error": "not_found"})
                return

            try:
                raw_body, err_status, err_msg = self._read_request_body()
            except socket.timeout:
                self.close_connection = True
                self._send_json(408, {"error": "request read timeout"}, {"Connection": "close"})
                return
            if raw_body is None:
                self.close_connection = True
                self._send_json(err_status, {"error": err_msg}, {"Connection": "close"})
                return

            try:
                msg = json.loads(raw_body.decode("utf-8"))
            except Exception:
                self._send_json(
                    400,
                    {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}},
                )
                return
            if not isinstance(msg, dict):
                self._send_json(
                    400,
                    {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}},
                )
                return

            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params")
            if not isinstance(params, dict):
                params = {}
            sess_hdr = self._session_header()

            if mid is None:
                # Notification (e.g. notifications/initialized, notifications/cancelled)
                self._send_empty(202, sess_hdr)
                return

            sess_id = sess_hdr["Mcp-Session-Id"]
            remote_ip = self._extract_remote_ip()

            if method == "initialize":
                client_ver = params.get("protocolVersion")
                client_info = params.get("clientInfo") if isinstance(params.get("clientInfo"), dict) else {}
                client_name = str(client_info.get("name") or "").strip()
                client_info_ver = str(client_info.get("version") or "").strip()
                if client_name:
                    runtime.set_session_client(sess_id, client_name)
                runtime.audit(
                    f"initialize client={client_name or '?'} ver={client_ver or 'default'}"
                )
                result = mcp_core.build_initialize_result(
                    transport="remote",
                    client_protocol_version=client_ver if isinstance(client_ver, str) else None,
                    icons=runtime.build_icons(),
                )
                audit_log.write_audit_event(
                    "mcp.init",
                    transport="remote",
                    client=client_name or None,
                    clientVer=client_info_ver or None,
                    protocolVer=result.get("protocolVersion"),
                    mcpSessionId=sess_id,
                    gatewayPid=os.getpid(),
                    remoteIp=remote_ip or None,
                    extra_secrets=(runtime.secret,),
                )
                self._send_json(200, {"jsonrpc": "2.0", "id": mid, "result": result}, sess_hdr)
                return

            if method == "ping":
                self._send_json(200, {"jsonrpc": "2.0", "id": mid, "result": {}}, sess_hdr)
                return

            if method == "tools/list":
                tools = config.get_tools(readonly_auto_allow=False)
                runtime.audit(f"tools/list count={len(tools)}")
                runtime.note_remote_tools_list()
                self._send_json(200, {"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}}, sess_hdr)
                return

            if method == "tools/call":
                runtime.note_remote_tools_call()
                summary = _summarize_tool_call(params)
                t0 = time.monotonic()
                try:
                    req_meta = {
                        "transport": "remote",
                        "client": runtime.get_session_client(sess_id),
                        "gatewayPid": os.getpid(),
                        "mcpSessionId": sess_id,
                        "remoteIp": remote_ip or None,
                    }
                    result = mcp_core.execute_tool_call(
                        mid,
                        params,
                        transport="remote",
                        call_fn=runtime.call_helper,
                        meta=req_meta,
                    )
                    elapsed_ms = int((time.monotonic() - t0) * 1000)
                    runtime.audit(f"{summary} -> ok={not result.get('isError')} ({elapsed_ms}ms)")
                    self._send_json(200, {"jsonrpc": "2.0", "id": mid, "result": result}, sess_hdr)
                except Exception as exc:
                    elapsed_ms = int((time.monotonic() - t0) * 1000)
                    runtime.audit(f"{summary} -> error={type(exc).__name__}: {exc} ({elapsed_ms}ms)")
                    self._send_json(
                        200,
                        {
                            "jsonrpc": "2.0",
                            "id": mid,
                            "result": {
                                "content": [
                                    {
                                        "type": "text",
                                        "text": json.dumps(
                                            {
                                                "ok": False,
                                                "error": f"{type(exc).__name__}: {exc}",
                                                "transport": "remote",
                                            },
                                            ensure_ascii=False,
                                        ),
                                    }
                                ],
                                "isError": True,
                            },
                        },
                        sess_hdr,
                    )
                return

            self._send_json(
                200,
                {
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": -32601, "message": f"method not found: {method}"},
                },
                sess_hdr,
            )

    return RemoteMcpHandler


class BoundedThreadingHTTPServer(ThreadingHTTPServer):
    """ThreadingHTTPServer capped by a bounded semaphore to prevent thread/fd exhaustion."""

    allow_reuse_address = True

    def __init__(self, server_address, RequestHandlerClass, max_conns: int = MAX_CONCURRENT_HTTP_CONNS):
        self._conn_sem = threading.BoundedSemaphore(max_conns)
        super().__init__(server_address, RequestHandlerClass)

    def process_request(self, request, client_address) -> None:
        if not self._conn_sem.acquire(blocking=False):
            body = b'{"error":"too_many_connections"}'
            try:
                request.sendall(
                    b"HTTP/1.1 503 Service Unavailable\r\n"
                    b"Content-Type: application/json\r\n"
                    + f"Content-Length: {len(body)}\r\n".encode("ascii")
                    + b"Connection: close\r\n\r\n"
                    + body
                )
            except OSError:
                pass
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._conn_sem.release()
            raise

    def process_request_thread(self, request, client_address) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._conn_sem.release()


def create_http_server(
    runtime: RemoteMcpRuntime,
    port: int = 0,
    max_conns: int = MAX_CONCURRENT_HTTP_CONNS,
) -> BoundedThreadingHTTPServer:
    handler_cls = make_handler(runtime)
    server = BoundedThreadingHTTPServer(("127.0.0.1", port), handler_cls, max_conns=max_conns)
    server.daemon_threads = True
    return server


def wait_for_public_mcp_ready(
    mcp_url: str,
    *,
    timeout_sec: float = 12.0,
    interval_sec: float = 0.8,
    per_req_timeout: float = 3.5,
) -> tuple[bool, int]:
    """Probe the public /<secret>/mcp endpoint until Cloudflare edge routing & TLS are live (HTTP 405 + Allow: POST).

    Bypasses local system/env HTTP proxies so the probe verifies direct Cloudflare edge reachability.
    Returns (ready, elapsed_ms). If the host itself cannot reach the public origin (e.g. local firewall
    without proxy while Google Cloud can), returns (False, elapsed_ms) after timeout_sec rather than
    aborting the tunnel.
    """
    if not str(mcp_url or "").lower().startswith("https://"):
        return True, 0
    t0 = time.monotonic()
    deadline = t0 + timeout_sec
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(
        mcp_url,
        method="GET",
        headers={"User-Agent": f"gemini-shell-bridge-probe/{config.SERVER_VERSION}"},
    )
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False, int((time.monotonic() - t0) * 1000)
        req_timeout = min(per_req_timeout, max(0.5, remaining))
        try:
            with opener.open(req, timeout=req_timeout) as resp:
                status = getattr(resp, "status", 200)
                allow_hdr = str(resp.headers.get("Allow") or "") if getattr(resp, "headers", None) else ""
                if status == 405 and "POST" in allow_hdr.upper():
                    return True, int((time.monotonic() - t0) * 1000)
        except urllib.error.HTTPError as he:
            try:
                allow_hdr = str(he.headers.get("Allow") or "") if he.headers else ""
                if he.code == 405 and "POST" in allow_hdr.upper():
                    return True, int((time.monotonic() - t0) * 1000)
            finally:
                he.close()
        except Exception:
            pass
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False, int((time.monotonic() - t0) * 1000)
        time.sleep(min(interval_sec, max(0.05, remaining)))


def _spawn_cloudflared(
    *,
    mode: str,
    port: int,
    token: str | None = None,
    tunnel_name: str | None = None,
) -> subprocess.Popen:
    cf_bin = find_cloudflared()
    if not cf_bin:
        hint = (
            "install it via `winget install Cloudflare.cloudflared`"
            if sys.platform == "win32"
            else "install it via `brew install cloudflared`"
        )
        raise RuntimeError(f"cloudflared not found; {hint}")
    env = build_clean_tunnel_env()
    if mode == "quick":
        cmd = [cf_bin, "tunnel", "--no-autoupdate", "--url", f"http://127.0.0.1:{port}"]
    elif token:
        env["TUNNEL_TOKEN"] = token
        cmd = [cf_bin, "tunnel", "--no-autoupdate", "run"]
    elif tunnel_name:
        cmd = [cf_bin, "tunnel", "--no-autoupdate", "run", tunnel_name]
    else:
        raise ValueError("fixed mode requires --token or --tunnel (or use --no-tunnel)")

    popen_kwargs: dict = {
        "env": env,
        "stdout": subprocess.PIPE,
        "stderr": subprocess.STDOUT,
        "text": True,
    }
    if sys.platform == "win32":
        popen_kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    return subprocess.Popen(cmd, **popen_kwargs)


def run_gateway(
    *,
    mode: str,
    port: int,
    secret: str,
    public_origin: str = "",
    token: str | None = None,
    tunnel_name: str | None = None,
    ttl_seconds: int | None = None,
    verbose_stdout: bool = False,
) -> int:
    runtime = RemoteMcpRuntime(
        secret=secret,
        public_origin=public_origin,
        verbose_stdout=verbose_stdout,
    )
    server = create_http_server(runtime, port=port)
    actual_port = int(server.server_address[1])
    cf_proc: subprocess.Popen | None = None
    stop_event = threading.Event()
    pid = os.getpid()

    def _request_stop(signum=None, frame=None) -> None:
        # Keep signal handlers lock-free; finally block performs runtime.shutdown_sockets().
        stop_event.set()

    signal.signal(signal.SIGTERM, _request_stop)
    signal.signal(signal.SIGINT, _request_stop)

    http_thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.25}, daemon=True)
    http_thread.start()

    try:
        if mode in {"quick", "fixed"}:
            cf_proc = _spawn_cloudflared(mode=mode, port=actual_port, token=token, tunnel_name=tunnel_name)
            url_ready = threading.Event()
            conn_registered = threading.Event()
            cf_lines: list[str] = []

            def _pump_cf() -> None:
                assert cf_proc is not None and cf_proc.stdout is not None
                for raw_line in cf_proc.stdout:
                    line = raw_line.rstrip()
                    if len(cf_lines) < 40:
                        cf_lines.append(line)
                    if mode == "quick" and not runtime.public_origin:
                        m = QUICK_TUNNEL_URL_RE.search(line)
                        if m:
                            runtime.public_origin = m.group(0)
                            url_ready.set()
                    if "Registered tunnel connection" in line or (
                        mode == "fixed" and bool(re.search(r"Connection\s+[0-9a-f-]+\s+registered", line, re.I))
                    ):
                        conn_registered.set()
                        if mode == "fixed":
                            url_ready.set()
                url_ready.set()
                conn_registered.set()

            threading.Thread(target=_pump_cf, daemon=True).start()
            wait_sec = 20.0 if mode == "quick" else 15.0
            registered = url_ready.wait(timeout=wait_sec)
            if cf_proc.poll() is not None:
                snippet = " | ".join(cf_lines[-5:])
                raise RuntimeError(f"cloudflared exited early (rc={cf_proc.returncode}): {snippet}")
            if mode == "quick":
                if not runtime.public_origin:
                    snippet = " | ".join(cf_lines[-5:])
                    raise RuntimeError(f"cloudflared quick tunnel did not emit a trycloudflare.com URL: {snippet}")
                # Wait for cloudflared to actually register its edge connection before handing the URL to Gemini.
                if not conn_registered.wait(timeout=10.0):
                    snippet = " | ".join(cf_lines[-5:])
                    raise RuntimeError(f"cloudflared quick tunnel did not register edge connection: {snippet}")
                if cf_proc.poll() is not None:
                    snippet = " | ".join(cf_lines[-5:])
                    raise RuntimeError(f"cloudflared exited before edge registration (rc={cf_proc.returncode}): {snippet}")
            if mode == "fixed" and not registered:
                snippet = " | ".join(cf_lines[-5:])
                raise RuntimeError(f"cloudflared fixed tunnel did not register within {int(wait_sec)}s: {snippet}")

        origin = runtime.public_origin or f"http://127.0.0.1:{actual_port}"
        mcp_url = f"{origin}/{secret}/mcp"
        probe_ok = True
        if mode in {"quick", "fixed"} and origin.lower().startswith("https://"):
            probe_timeout = 12.0 if mode == "quick" else 8.0
            probe_ok, probe_ms = wait_for_public_mcp_ready(mcp_url, timeout_sec=probe_timeout)
            runtime.audit(f"public_probe ok={probe_ok} ms={probe_ms} mode={mode}")
        now_ts = int(time.time())
        expires_at = (now_ts + ttl_seconds) if ttl_seconds else None
        self_ident = get_process_identity(pid)
        tunnel_ident = get_process_identity(cf_proc.pid) if cf_proc else None

        state = {
            "pid": pid,
            "pid_start_time": self_ident[0] if self_ident else "",
            "tunnel_pid": cf_proc.pid if cf_proc else None,
            "tunnel_start_time": tunnel_ident[0] if tunnel_ident else "",
            "mode": mode,
            "port": actual_port,
            "public_origin": origin,
            "mcp_url": mcp_url,
            "public_probe_ok": probe_ok,
            "started_at": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now_ts)),
            "expires_at": (
                time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(expires_at)) if expires_at else None
            ),
            "expires_epoch": expires_at,
        }
        write_private_json(config.REMOTE_STATE_FILE, state)
        runtime.audit(
            f"remote started pid={pid} mode={mode} port={actual_port} "
            f"origin={origin} ttl={ttl_seconds or 'none'}"
        )

        if ttl_seconds:
            def _ttl_timer() -> None:
                if not stop_event.wait(timeout=ttl_seconds):
                    runtime.audit(f"remote TTL ({ttl_seconds}s) expired, shutting down")
                    _request_stop()

            threading.Thread(target=_ttl_timer, daemon=True).start()

        while not stop_event.is_set():
            if cf_proc is not None and cf_proc.poll() is not None:
                runtime.audit(f"cloudflared exited unexpectedly rc={cf_proc.returncode}, stopping gateway")
                _request_stop()
                break
            stop_event.wait(timeout=0.5)
    finally:
        runtime.shutdown_sockets()
        try:
            server.shutdown()
            server.server_close()
        except Exception:
            pass
        if cf_proc is not None:
            if cf_proc.poll() is None:
                try:
                    cf_proc.terminate()
                    cf_proc.wait(timeout=3.0)
                except Exception:
                    try:
                        cf_proc.kill()
                        cf_proc.wait(timeout=1.0)
                    except Exception:
                        pass
            if cf_proc.stdout is not None:
                try:
                    cf_proc.stdout.close()
                except OSError:
                    pass
        clear_remote_state(expected_pid=pid)
        runtime.audit(f"remote stopped pid={pid}")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run the Gemini Shell Bridge Remote HTTP MCP gateway.")
    ap.add_argument("--mode", choices=["quick", "fixed", "no-tunnel"], default="quick")
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--secret", default="")
    ap.add_argument("--url", default="")
    ap.add_argument("--token", default="")
    ap.add_argument("--tunnel", default="")
    ap.add_argument("--ttl-seconds", type=int, default=0)
    ap.add_argument("--foreground", action="store_true")
    args = ap.parse_args(argv)

    secret = os.environ.pop("GSB_REMOTE_SECRET", "") or args.secret
    token = os.environ.pop("GSB_REMOTE_TUNNEL_TOKEN", "") or os.environ.pop("TUNNEL_TOKEN", "") or args.token
    if not secret:
        print("error: remote secret is required (via GSB_REMOTE_SECRET or --secret)", file=sys.stderr)
        return 2

    try:
        audit_log.harden_log_permissions(config.LOG_DIR)
    except Exception:
        pass

    origin = normalize_public_origin(args.url) if args.url else ""
    return run_gateway(
        mode=args.mode,
        port=args.port,
        secret=secret,
        public_origin=origin,
        token=token or None,
        tunnel_name=args.tunnel or None,
        ttl_seconds=args.ttl_seconds if args.ttl_seconds > 0 else None,
        verbose_stdout=bool(args.foreground),
    )


if __name__ == "__main__":
    sys.exit(main())
