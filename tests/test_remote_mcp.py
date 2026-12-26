#!/usr/bin/env python3
"""Offline unit and integration tests for Gemini Shell Bridge Remote HTTP MCP."""
from __future__ import annotations

import gzip
import http.client
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

from src import bridge_http, cli, config  # noqa: E402
from src.url_tokens import encode_url_token  # noqa: E402
from tests.test_terminal_session import IsolatedHelperProcess, make_test_url, send_socket_req  # noqa: E402


def _http_req(
    port: int,
    method: str,
    path: str,
    *,
    body: dict | bytes | None = None,
    headers: dict[str, str] | None = None,
) -> tuple[int, dict[str, str], bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    hdrs = dict(headers or {})
    raw: bytes | None = None
    if isinstance(body, dict):
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json; charset=utf-8")
    elif isinstance(body, bytes):
        raw = body
    try:
        conn.request(method, path, body=raw, headers=hdrs)
        resp = conn.getresponse()
        data = resp.read()
        resp_hdrs = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, resp_hdrs, data
    finally:
        conn.close()


class TestRemoteHelpers(unittest.TestCase):
    def test_parse_ttl_and_origin(self) -> None:
        self.assertEqual(bridge_http.parse_ttl_seconds("30m"), 1800)
        self.assertEqual(bridge_http.parse_ttl_seconds("2h"), 7200)
        self.assertEqual(bridge_http.parse_ttl_seconds("90s"), 90)
        self.assertEqual(bridge_http.parse_ttl_seconds("1d"), 86400)
        self.assertIsNone(bridge_http.parse_ttl_seconds(None))
        with self.assertRaises(ValueError):
            bridge_http.parse_ttl_seconds("0m")
        with self.assertRaises(ValueError):
            bridge_http.parse_ttl_seconds("abc")

        self.assertEqual(
            bridge_http.normalize_public_origin("https://mcp.example.com/some/path/"),
            "https://mcp.example.com",
        )
        with self.assertRaises(ValueError):
            bridge_http.normalize_public_origin("ftp://mcp.example.com")

    def test_wait_for_public_mcp_ready_accepts_405_and_retries(self) -> None:
        # 1) Plain http:// short-circuits immediately
        ok_http, ms_http = bridge_http.wait_for_public_mcp_ready("http://127.0.0.1:8765/sec/mcp")
        self.assertTrue(ok_http)
        self.assertEqual(ms_http, 0)

        # 2) Retries transient network / 502 / 200 / 405-without-POST and accepts 405 with Allow: POST
        calls = {"n": 0, "closed": 0}

        class TrackedHTTPError(bridge_http.urllib.error.HTTPError):
            def close(self) -> None:
                calls["closed"] += 1
                super().close()

        class FakeResp:
            def __init__(self, status: int, headers: dict[str, str]):
                self.status = status
                self.headers = headers

            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc, tb):
                return False

        class FakeOpener:
            def open(self, req, timeout=3.5):
                calls["n"] += 1
                if calls["n"] == 1:
                    raise OSError("TLS not ready yet")
                if calls["n"] == 2:
                    raise TrackedHTTPError(req.full_url, 530, "Origin DNS", {}, None)
                if calls["n"] == 3:
                    return FakeResp(200, {})
                if calls["n"] == 4:
                    raise TrackedHTTPError(req.full_url, 405, "Method Not Allowed", {"Allow": "GET"}, None)
                raise TrackedHTTPError(
                    req.full_url, 405, "Method Not Allowed", {"Allow": "POST, DELETE, OPTIONS"}, None
                )

        with mock.patch.object(bridge_http.urllib.request, "build_opener", return_value=FakeOpener()):
            ok, _ = bridge_http.wait_for_public_mcp_ready(
                "https://demo.trycloudflare.com/sec/mcp", timeout_sec=2.0, interval_sec=0.01
            )
            self.assertTrue(ok)
            self.assertEqual(calls["n"], 5)
            self.assertEqual(calls["closed"], 3)

        # 3) Timeout returns (False, elapsed_ms) and closes every HTTPError
        to_calls = {"closed": 0}

        class Always502Opener:
            def open(self, req, timeout=3.5):
                err = TrackedHTTPError(req.full_url, 502, "Bad Gateway", {}, None)
                orig_close = err.close

                def _counted_close():
                    to_calls["closed"] += 1
                    orig_close()

                err.close = _counted_close  # type: ignore[method-assign]
                raise err

        with mock.patch.object(bridge_http.urllib.request, "build_opener", return_value=Always502Opener()):
            ok_to, ms_to = bridge_http.wait_for_public_mcp_ready(
                "https://demo.trycloudflare.com/sec/mcp", timeout_sec=0.12, interval_sec=0.02
            )
            self.assertFalse(ok_to)
            self.assertGreaterEqual(ms_to, 100)
            self.assertGreaterEqual(to_calls["closed"], 1)

    def test_build_clean_tunnel_env_strips_proxies_and_sets_no_proxy(self) -> None:
        dirty = {
            "PATH": "/usr/bin",
            "HTTP_PROXY": "http://127.0.0.1:7890",
            "https_proxy": "http://127.0.0.1:7890",
            "ALL_PROXY": "socks5://127.0.0.1:7891",
            "NO_PROXY": "corp.local",
        }
        clean = bridge_http.build_clean_tunnel_env(dirty)
        for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
            self.assertNotIn(k, clean)
        no_proxy_items = clean["NO_PROXY"].split(",")
        self.assertIn("corp.local", no_proxy_items)
        self.assertIn("127.0.0.1", no_proxy_items)
        self.assertIn("localhost", no_proxy_items)
        self.assertIn("::1", no_proxy_items)

    def test_build_script_extracts_single_source_version(self) -> None:
        # Verify the exact sed extraction in app/build.sh resolves config.APP_VERSION cleanly.
        build_sh = (REPO_DIR / "app" / "build.sh").read_text(encoding="utf-8")
        self.assertIn("Set :CFBundleShortVersionString $APP_VERSION", build_sh)
        res = subprocess.run(
            ["sed", "-nE", r's/^APP_VERSION[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p', str(REPO_DIR / "src" / "config.py")],
            capture_output=True,
            text=True,
            check=True,
        )
        extracted = res.stdout.splitlines()[0].strip() if res.stdout.strip() else ""
        self.assertEqual(extracted, config.APP_VERSION)

    def test_cli_remote_alias_parser(self) -> None:
        parser = cli.build_parser()
        a1 = parser.parse_args(["remote", "--fixed", "--url", "https://mcp.example.com", "--port", "18765", "--save"])
        self.assertEqual(a1.command, "remote")
        self.assertTrue(a1.fixed)
        self.assertEqual(a1.port, 18765)
        self.assertTrue(a1.save)

        a2 = parser.parse_args(["remotemcp", "status"])
        self.assertEqual(a2.command, "remotemcp")
        self.assertEqual(a2.remote_action, "status")

    def test_restore_remote_after_install_behavior(self) -> None:
        # 1) quick tunnel should NOT auto-restart (URL would change anyway)
        with mock.patch.object(cli, "_start_remote_gateway") as m_start:
            cli._restore_remote_after_install({"mode": "quick", "mcp_url": "https://a.trycloudflare.com/sec/mcp"})
            m_start.assert_not_called()

        # 2) no-tunnel / fixed mode SHOULD auto-restart preserving secret, port, origin, readonly
        with mock.patch.object(bridge_http, "load_remote_config", return_value={"secret": "keep_sec", "port": 18765, "url": "https://mcp.example.com"}), \
             mock.patch.object(cli, "_start_remote_gateway", return_value=0) as m_start:
            cli._restore_remote_after_install({
                "mode": "no-tunnel",
                "port": 18765,
                "public_origin": "https://mcp.example.com",
                "mcp_url": "https://mcp.example.com/keep_sec/mcp",
                "readonly_only": True,
            })
            m_start.assert_called_once()
            kwargs = m_start.call_args.kwargs
            self.assertEqual(kwargs["mode"], "no-tunnel")
            self.assertEqual(kwargs["secret"], "keep_sec")
            self.assertEqual(kwargs["port"], 18765)
            self.assertEqual(kwargs["public_origin"], "https://mcp.example.com")
            self.assertTrue(kwargs["readonly_only"])
            self.assertFalse(kwargs["copy_url"])

    def test_rotate_preserves_readonly_and_remaining_ttl(self) -> None:
        parser = cli.build_parser()
        running = {
            "pid": os.getpid(),
            "mode": "quick",
            "port": 19999,
            "public_origin": "https://old.trycloudflare.com",
            "mcp_url": "https://old.trycloudflare.com/oldsec/mcp",
            "readonly_only": True,
            "expires_epoch": time.time() + 600,
        }
        for argv in (["remote", "rotate"], ["remote", "--rotate"]):
            args = parser.parse_args(argv)
            with mock.patch.object(bridge_http, "load_remote_config", return_value={}), \
                 mock.patch.object(bridge_http, "get_running_remote_state", return_value=running), \
                 mock.patch.object(bridge_http, "stop_remote_daemon", return_value=True), \
                 mock.patch.object(cli, "_maybe_sync_remote_after_start"), \
                 mock.patch.object(cli, "_start_remote_gateway", return_value=0) as m_start:
                rc = cli.cmd_remote(args)
                self.assertEqual(rc, 0)
                kwargs = m_start.call_args.kwargs
                self.assertTrue(kwargs["readonly_only"], f"failed for {argv}")
                self.assertIsNotNone(kwargs["ttl_seconds"], f"failed for {argv}")
                self.assertGreater(kwargs["ttl_seconds"], 500)
                self.assertLessEqual(kwargs["ttl_seconds"], 600)


class TestRemoteHttpGatewayIntegration(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory(prefix="gsb_remote_test_")
        self.tmp_root = Path(self._td.name)
        self.helper = IsolatedHelperProcess(self.tmp_root)
        self.helper.start()
        self.secret = bridge_http.generate_secret()
        self.public_origin = "https://remote-test.example.invalid"

        self._patches = [
            mock.patch.object(config, "SOCKET_PATH", self.helper.socket_path),
            mock.patch.object(config, "LOG_DIR", self.helper.log_dir),
            mock.patch.object(config, "REMOTE_LOG", self.helper.log_dir / "remote.log"),
            mock.patch.object(config, "DATA_DIR", self.helper.data_dir),
            mock.patch.object(config, "REMOTE_STATE_FILE", self.helper.data_dir / "remote-state.json"),
            mock.patch.object(config, "REMOTE_CONFIG_FILE", self.helper.data_dir / "remote-config.json"),
        ]
        for p in self._patches:
            p.start()

        self.runtime = bridge_http.RemoteMcpRuntime(
            secret=self.secret,
            public_origin=self.public_origin,
            readonly_only=False,
        )
        self.server = bridge_http.create_http_server(self.runtime, port=0)
        self.port = int(self.server.server_address[1])
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.runtime.shutdown_sockets()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=3.0)
        for p in reversed(self._patches):
            p.stop()
        self.helper.stop()
        self._td.cleanup()

    def test_secret_path_isolation_and_http_methods(self) -> None:
        for bad_path in ("/", "/mcp", "/wrongsecret/mcp", f"/mcp/{self.secret}", "/.well-known/oauth-protected-resource"):
            st, _, _ = _http_req(self.port, "POST", bad_path, body={"jsonrpc": "2.0", "id": 1, "method": "ping"})
            self.assertEqual(st, 404, f"expected 404 for {bad_path}")
            st_get, _, _ = _http_req(self.port, "GET", bad_path)
            self.assertEqual(st_get, 404, f"expected 404 GET for {bad_path}")

        good_path = f"/{self.secret}/mcp"
        st_get, hdrs, _ = _http_req(self.port, "GET", good_path)
        self.assertEqual(st_get, 405)
        self.assertIn("POST", hdrs.get("allow", ""))

        st_opt, opt_hdrs, _ = _http_req(self.port, "OPTIONS", good_path)
        self.assertEqual(st_opt, 204)
        self.assertIn("Mcp-Session-Id", opt_hdrs.get("access-control-expose-headers", ""))

        st_del, _, _ = _http_req(self.port, "DELETE", good_path)
        self.assertEqual(st_del, 200)

    def test_chunked_transfer_encoding_and_connection_limit(self) -> None:
        good_path = f"/{self.secret}/mcp"
        payload = json.dumps({"jsonrpc": "2.0", "id": "chk-1", "method": "ping", "params": {}}).encode("utf-8")
        p1, p2 = payload[:18], payload[18:]
        chunked = (
            f"{len(p1):x}\r\n".encode("ascii") + p1 + b"\r\n"
            + f"{len(p2):x}\r\n".encode("ascii") + p2 + b"\r\n"
            + b"0\r\n\r\n"
        )
        st, _, raw = _http_req(
            self.port,
            "POST",
            good_path,
            body=chunked,
            headers={"Content-Type": "application/json", "Transfer-Encoding": "chunked"},
        )
        self.assertEqual(st, 200)
        self.assertEqual(json.loads(raw)["id"], "chk-1")

        # Malformed chunked request returns 400 and closes Keep-Alive connection.
        st_bad, bad_hdrs, _ = _http_req(
            self.port,
            "POST",
            good_path,
            body=b"ZZZ\r\n",
            headers={"Content-Type": "application/json", "Transfer-Encoding": "chunked"},
        )
        self.assertEqual(st_bad, 400)
        self.assertEqual(bad_hdrs.get("connection"), "close")

        # Verify bounded concurrency returns valid 503 JSON when semaphore is exhausted.
        lim_srv = bridge_http.create_http_server(self.runtime, port=0, max_conns=1)
        lim_port = int(lim_srv.server_address[1])
        lim_th = threading.Thread(target=lim_srv.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        lim_th.start()
        try:
            self.assertTrue(lim_srv._conn_sem.acquire(blocking=False))
            try:
                st_503, _, body_503 = _http_req(lim_port, "GET", "/favicon.png")
                self.assertEqual(st_503, 503)
                self.assertEqual(json.loads(body_503)["error"], "too_many_connections")
            finally:
                lim_srv._conn_sem.release()
        finally:
            lim_srv.shutdown()
            lim_srv.server_close()
            lim_th.join(timeout=3.0)

    def test_favicon_and_etag(self) -> None:
        st, hdrs, png = _http_req(self.port, "GET", "/favicon.png")
        self.assertEqual(st, 200)
        self.assertEqual(hdrs.get("content-type"), "image/png")
        self.assertTrue(png.startswith(b"\x89PNG\r\n\x1a\n"))
        etag = hdrs.get("etag")
        self.assertTrue(etag)

        st_304, _, body_304 = _http_req(self.port, "GET", "/favicon.png", headers={"If-None-Match": etag})
        self.assertEqual(st_304, 304)
        self.assertEqual(body_304, b"")

        st_ico, ico_hdrs, ico = _http_req(self.port, "GET", "/favicon.ico")
        self.assertEqual(st_ico, 200)
        self.assertEqual(ico_hdrs.get("content-type"), "image/x-icon")
        self.assertTrue(ico.startswith(b"\x00\x00\x01\x00"))

    def test_mcp_handshake_gzip_shared_terminal_and_audit_redaction(self) -> None:
        mcp_path = f"/{self.secret}/mcp"

        # 1) initialize negotiates 2025-11-25, returns remote identity + icons
        st, hdrs, data = _http_req(
            self.port,
            "POST",
            mcp_path,
            body={
                "jsonrpc": "2.0",
                "id": "init-1",
                "method": "initialize",
                "params": {"protocolVersion": "2025-11-25", "clientInfo": {"name": "Gemini", "version": "1.0.0"}},
            },
        )
        self.assertEqual(st, 200)
        sid_hdr = hdrs.get("mcp-session-id")
        self.assertTrue(sid_hdr)
        init_res = json.loads(data)["result"]
        self.assertEqual(init_res["protocolVersion"], "2025-11-25")
        self.assertEqual(init_res["serverInfo"]["name"], config.REMOTE_SERVER_NAME)
        self.assertEqual(init_res["serverInfo"]["icons"][0]["src"], f"{self.public_origin}/favicon.png")
        self.assertIn("Remote HTTP gateway", init_res["instructions"])

        # 2) notification returns 202
        st_n, _, _ = _http_req(
            self.port,
            "POST",
            mcp_path,
            body={"jsonrpc": "2.0", "method": "notifications/initialized"},
            headers={"Mcp-Session-Id": sid_hdr},
        )
        self.assertEqual(st_n, 202)

        # 3) tools/list with gzip returns compressed JSON
        st_l, hdrs_l, raw_l = _http_req(
            self.port,
            "POST",
            mcp_path,
            body={"jsonrpc": "2.0", "id": "list-1", "method": "tools/list", "params": {}},
            headers={"Accept-Encoding": "gzip", "Mcp-Session-Id": sid_hdr},
        )
        self.assertEqual(st_l, 200)
        self.assertEqual(hdrs_l.get("content-encoding"), "gzip")
        tools_res = json.loads(gzip.decompress(raw_l))["result"]["tools"]
        self.assertEqual([t["name"] for t in tools_res], ["system.info", "shell.exec", "shell.write"])

        # 4) Start an interactive session via REMOTE HTTP, then confirm the EXACT SAME
        #    host TerminalManager sees it over local exec.sock and can interact with it.
        st_e, _, raw_e = _http_req(
            self.port,
            "POST",
            mcp_path,
            body={
                "jsonrpc": "2.0",
                "id": "exec-1",
                "method": "tools/call",
                "params": {
                    "name": "shell.exec",
                    "arguments": {
                        "command": sys.executable,
                        "args": ["-c", "import sys; print('READY', flush=True); line=sys.stdin.readline().strip(); print('ECHO:' + line, flush=True)"],
                        "cwd": str(self.tmp_root),
                        "yieldMs": 400,
                    },
                },
            },
        )
        self.assertEqual(st_e, 200)
        exec_body = json.loads(json.loads(raw_e)["result"]["content"][0]["text"])
        self.assertTrue(exec_body["ok"])
        self.assertEqual(exec_body["transport"], "remote")
        self.assertEqual(exec_body["status"], "running")
        session_id = exec_body["sessionId"]

        # Verify local socket info sees the remote-started session (single shared TerminalManager)
        local_info = send_socket_req(self.helper.socket_path, {"bridgeProtocol": config.HELPER_PROTOCOL_VERSION, "id": "i1", "op": "info"})
        active_ids = [s["sessionId"] for s in local_info["info"]["sessions"]]
        self.assertIn(session_id, active_ids)

        # Write to that same session from REMOTE HTTP with caret-escaped encodedUrls
        test_url = make_test_url("/remote-shared?k=1&v=2")
        st_w, _, raw_w = _http_req(
            self.port,
            "POST",
            mcp_path,
            body={
                "jsonrpc": "2.0",
                "id": "write-1",
                "method": "tools/call",
                "params": {
                    "name": "shell.write",
                    "arguments": {
                        "sessionId": session_id,
                        "chars": "{{GSB_URL.u1}}\r",
                        "encodedUrls": {"u1": encode_url_token(test_url)},
                        "yieldMs": 2000,
                    },
                },
            },
        )
        self.assertEqual(st_w, 200)
        write_body = json.loads(json.loads(raw_w)["result"]["content"][0]["text"])
        self.assertEqual(write_body["transport"], "remote")
        combined_out = write_body.get("output", "")
        for _ in range(10):
            if write_body.get("status") == "exited" and ("ECHO:" + test_url) in combined_out:
                break
            _, _, raw_p = _http_req(
                self.port,
                "POST",
                mcp_path,
                body={
                    "jsonrpc": "2.0",
                    "id": "write-poll",
                    "method": "tools/call",
                    "params": {
                        "name": "shell.write",
                        "arguments": {"sessionId": session_id, "chars": "", "yieldMs": 2000},
                    },
                },
            )
            write_body = json.loads(json.loads(raw_p)["result"]["content"][0]["text"])
            combined_out += write_body.get("output", "")
        self.assertEqual(write_body["status"], "exited")
        self.assertIn("ECHO:" + test_url, combined_out)

        # 5) Check remote.log never leaks secret or decoded URL
        log_text = (self.helper.log_dir / "remote.log").read_text(encoding="utf-8")
        self.assertIn("tools/call shell.exec", log_text)
        self.assertNotIn(self.secret, log_text)
        self.assertNotIn("example.invalid", log_text)

    def test_readonly_remote_mode_blocks_shell_exec(self) -> None:
        ro_secret = bridge_http.generate_secret()
        ro_runtime = bridge_http.RemoteMcpRuntime(secret=ro_secret, public_origin=self.public_origin, readonly_only=True)
        ro_srv = bridge_http.create_http_server(ro_runtime, port=0)
        ro_port = int(ro_srv.server_address[1])
        ro_th = threading.Thread(target=ro_srv.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        ro_th.start()
        try:
            p = f"/{ro_secret}/mcp"
            _, _, raw_l = _http_req(ro_port, "POST", p, body={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})
            names = [t["name"] for t in json.loads(raw_l)["result"]["tools"]]
            self.assertEqual(names, ["system.info"])

            _, _, raw_i = _http_req(
                ro_port,
                "POST",
                p,
                body={"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "system.info", "arguments": {}}},
            )
            info_body = json.loads(json.loads(raw_i)["result"]["content"][0]["text"])
            self.assertEqual(info_body["transport"], "remote")

            _, _, raw_e = _http_req(
                ro_port,
                "POST",
                p,
                body={
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "shell.exec", "arguments": {"command": "/bin/echo", "args": ["nope"]}},
                },
            )
            res_e = json.loads(raw_e)["result"]
            self.assertTrue(res_e["isError"])
            self.assertIn("readonly", res_e["content"][0]["text"])
        finally:
            ro_runtime.shutdown_sockets()
            ro_srv.shutdown()
            ro_srv.server_close()
            ro_th.join(timeout=3.0)

    def test_daemon_no_tunnel_lifecycle_and_private_state_file(self) -> None:
        sec = bridge_http.generate_secret()
        env = self.helper.env()
        env["GSB_REMOTE_SECRET"] = sec
        proc = subprocess.Popen(
            [
                sys.executable,
                str(REPO_DIR / "src" / "bridge_http.py"),
                "--mode",
                "no-tunnel",
                "--port",
                "0",
                "--url",
                "https://fixed.example.invalid",
            ],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        try:
            state_path = self.helper.data_dir / "remote-state.json"
            deadline = time.monotonic() + 5.0
            state = None
            while time.monotonic() < deadline:
                if state_path.exists():
                    state = json.loads(state_path.read_text(encoding="utf-8"))
                    if state.get("pid") == proc.pid:
                        break
                time.sleep(0.05)
            self.assertIsNotNone(state)
            assert state is not None
            self.assertEqual(stat.S_IMODE(state_path.stat().st_mode), 0o600)
            self.assertEqual(state["mcp_url"], f"https://fixed.example.invalid/{sec}/mcp")
            self.assertTrue(state.get("pid_start_time"))
            self.assertTrue(bridge_http.stop_remote_daemon())
            proc.wait(timeout=4.0)
            self.assertFalse(state_path.exists())
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)
            if proc.stdout is not None:
                proc.stdout.close()


class TestRemoteAutoSyncCli(unittest.TestCase):
    def test_parse_yes_no_confirm_default_no(self) -> None:
        for truthy in ("y", "Y", "yes", "YES", "Yes", "  y  ", "\tyes\n"):
            self.assertTrue(cli._parse_yes_no_confirm(truthy), f"expected True for {truthy!r}")
        for falsy in ("", "   ", "\n", "n", "N", "no", "NO", "true", "1", "yeah", "ok"):
            self.assertFalse(cli._parse_yes_no_confirm(falsy), f"expected False for {falsy!r}")

    def test_remote_sync_flags_and_prompt(self) -> None:
        parser = cli.build_parser()
        # --sync and --no-sync are mutually exclusive
        conflict_args = parser.parse_args(["remote", "--sync", "--no-sync"])
        self.assertEqual(cli.cmd_remote(conflict_args), 2)

        sample_state = {
            "mode": "quick",
            "pid": 12345,
            "tunnel_pid": 12346,
            "port": 55555,
            "mcp_url": "https://demo.trycloudflare.com/secret/mcp",
        }

        # Already running + default interactive prompt: empty input skips sync
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=sample_state), \
             mock.patch.object(cli, "_copy_to_clipboard", return_value=False), \
             mock.patch.object(cli.registrar, "gemini_running", return_value=True), \
             mock.patch.object(cli.config, "APP_BUNDLE", REPO_DIR), \
             mock.patch.object(cli.config, "APP_BIN", REPO_DIR / "gemini"), \
             mock.patch.object(cli.sys.stdin, "isatty", return_value=True), \
             mock.patch("builtins.input", return_value=""), \
             mock.patch.object(cli, "_sync_remote_to_gemini") as mock_sync:
            rc = cli.cmd_remote(parser.parse_args(["remote", "--no-copy"]))
            self.assertEqual(rc, 0)
            mock_sync.assert_not_called()

        # Interactive prompt with "YES" triggers sync
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=sample_state), \
             mock.patch.object(cli, "_copy_to_clipboard", return_value=False), \
             mock.patch.object(cli.registrar, "gemini_running", return_value=True), \
             mock.patch.object(cli.config, "APP_BUNDLE", REPO_DIR), \
             mock.patch.object(cli.config, "APP_BIN", REPO_DIR / "gemini"), \
             mock.patch.object(cli.sys.stdin, "isatty", return_value=True), \
             mock.patch("builtins.input", return_value="YES"), \
             mock.patch.object(cli, "_sync_remote_to_gemini", return_value=(True, "synced")) as mock_sync:
            rc = cli.cmd_remote(parser.parse_args(["remote", "--no-copy"]))
            self.assertEqual(rc, 0)
            mock_sync.assert_called_once_with(sample_state["mcp_url"])

        # Explicit --sync skips prompt and calls sync directly (even non-tty)
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=sample_state), \
             mock.patch.object(cli, "_copy_to_clipboard", return_value=False), \
             mock.patch.object(cli.sys.stdin, "isatty", return_value=False), \
             mock.patch.object(cli, "_sync_remote_to_gemini", return_value=(True, "synced")) as mock_sync:
            rc = cli.cmd_remote(parser.parse_args(["remote", "--no-copy", "--sync"]))
            self.assertEqual(rc, 0)
            mock_sync.assert_called_once_with(sample_state["mcp_url"])

        # Explicit --no-sync never prompts or calls sync
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=sample_state), \
             mock.patch.object(cli, "_copy_to_clipboard", return_value=False), \
             mock.patch.object(cli.sys.stdin, "isatty", return_value=True), \
             mock.patch("builtins.input", side_effect=AssertionError("should not prompt")), \
             mock.patch.object(cli, "_sync_remote_to_gemini") as mock_sync:
            rc = cli.cmd_remote(parser.parse_args(["remote", "--no-copy", "--no-sync"]))
            self.assertEqual(rc, 0)
            mock_sync.assert_not_called()

        # `./gemini remote sync` subcommand
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None):
            self.assertEqual(cli.cmd_remote(parser.parse_args(["remote", "sync"])), 1)
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=sample_state), \
             mock.patch.object(cli, "_sync_remote_to_gemini", return_value=(True, "synced")) as mock_sync:
            self.assertEqual(cli.cmd_remote(parser.parse_args(["remote", "sync"])), 0)
            mock_sync.assert_called_once_with(sample_state["mcp_url"])

    def test_sync_remote_to_gemini_edge_cases(self) -> None:
        # 1) Rejects non-https URLs immediately
        ok, msg = cli._sync_remote_to_gemini("http://127.0.0.1:8765/sec/mcp")
        self.assertFalse(ok)
        self.assertIn("https://", msg)

        # 2) Rejects when Gemini is not running
        with mock.patch.object(cli.config, "APP_BUNDLE", REPO_DIR), \
             mock.patch.object(cli.config, "APP_BIN", REPO_DIR / "gemini"), \
             mock.patch.object(cli.registrar, "gemini_running", return_value=False):
            ok, msg = cli._sync_remote_to_gemini("https://demo.trycloudflare.com/sec/mcp")
            self.assertFalse(ok)
            self.assertIn("not running", msg)

        # 3) Timeout cleans up temporary result file
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)

            def fake_timeout(cmd, capture_output=True, text=True, timeout=75.0):
                rf = Path(cmd[cmd.index("--result-file") + 1])
                rf.write_text('{"ok": false}', encoding="utf-8")
                raise subprocess.TimeoutExpired(cmd=cmd, timeout=timeout)

            with mock.patch.object(cli.config, "DATA_DIR", td_path), \
                 mock.patch.object(cli.config, "APP_BUNDLE", REPO_DIR), \
                 mock.patch.object(cli.config, "APP_BIN", REPO_DIR / "gemini"), \
                 mock.patch.object(cli.registrar, "gemini_running", return_value=True), \
                 mock.patch.object(cli.subprocess, "run", side_effect=fake_timeout):
                ok, msg = cli._sync_remote_to_gemini("https://demo.trycloudflare.com/sec/mcp", timeout=5.0)
                self.assertFalse(ok)
                self.assertIn("timed out", msg)
                self.assertEqual(list(td_path.glob(".sync-result-*.json")), [])

        # 4) Successful result JSON is parsed and temp file cleaned up
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)

            def fake_success(cmd, capture_output=True, text=True, timeout=75.0):
                rf = Path(cmd[cmd.index("--result-file") + 1])
                rf.write_text('{"ok": true, "status": "synced", "removed": 1, "message": "synced ok"}', encoding="utf-8")
                return mock.Mock(returncode=0, stdout="", stderr="")

            with mock.patch.object(cli.config, "DATA_DIR", td_path), \
                 mock.patch.object(cli.config, "APP_BUNDLE", REPO_DIR), \
                 mock.patch.object(cli.config, "APP_BIN", REPO_DIR / "gemini"), \
                 mock.patch.object(cli.registrar, "gemini_running", return_value=True), \
                 mock.patch.object(cli.subprocess, "run", side_effect=fake_success):
                ok, msg = cli._sync_remote_to_gemini("https://demo.trycloudflare.com/sec/mcp")
                self.assertTrue(ok)
                self.assertEqual(msg, "synced ok")
                self.assertEqual(list(td_path.glob(".sync-result-*.json")), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
