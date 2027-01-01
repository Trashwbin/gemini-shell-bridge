"""Cross-platform and Windows-native tests for the Windows port (M1-M4)."""
from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))

from src import agent_runner, bridge_helper, bridge_http, cli, config, platform_win  # noqa: E402


class TestPlatformWinCrossPlatform(unittest.TestCase):
    """Unit tests that run cleanly on both macOS and Windows."""

    def test_paths_respect_env_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            with mock.patch.dict(
                os.environ,
                {
                    "GSB_DATA_DIR": td,
                    "GSB_LOG_DIR": os.path.join(td, "custom_logs"),
                    "GSB_MEDIA_TMP_ROOT": os.path.join(td, "media_root"),
                },
                clear=False,
            ):
                data_dir = platform_win.get_data_dir("gemini-shell-bridge")
                self.assertEqual(data_dir, Path(td))
                self.assertEqual(platform_win.get_log_dir(data_dir), Path(td) / "custom_logs")
                self.assertEqual(
                    platform_win.get_media_tmp_root("gemini-shell-bridge"),
                    Path(td) / "media_root",
                )

    def test_loopback_ipc_roundtrip_and_token_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ep = Path(td) / "exec.sock"
            try:
                srv, token, port = platform_win.bind_local_ipc_server(ep)
            except PermissionError:
                self.skipTest("loopback TCP bind blocked by sandbox")
            self.assertGreater(port, 0)
            self.assertTrue(ep.is_file())
            srv.listen(4)
            srv.settimeout(2.0)

            received: list[dict] = []

            def _serve_two() -> None:
                for _ in range(2):
                    conn, _ = srv.accept()
                    bridge_helper.CONN_SEMAPHORE.acquire()
                    bridge_helper.serve_connection(conn, ipc_token=token)

            t = threading.Thread(target=_serve_two, daemon=True)
            t.start()
            try:
                # 1. Authorized request succeeds.
                sock, read_token = platform_win.connect_local_ipc(ep, timeout=2.0)
                self.assertEqual(read_token, token)
                with sock:
                    req = {"id": "ok1", "op": "info", "_ipcToken": read_token}
                    sock.sendall((json.dumps(req) + "\n").encode("utf-8"))
                    resp = json.loads(sock.recv(65536).splitlines()[0].decode("utf-8"))
                self.assertTrue(resp.get("ok"))
                self.assertEqual(resp.get("id"), "ok1")
                received.append(resp)

                # 2. Wrong token is rejected.
                bad_sock, _ = platform_win.connect_local_ipc(ep, timeout=2.0)
                with bad_sock:
                    req = {"id": "bad1", "op": "info", "_ipcToken": "wrong-token"}
                    bad_sock.sendall((json.dumps(req) + "\n").encode("utf-8"))
                    resp = json.loads(bad_sock.recv(65536).splitlines()[0].decode("utf-8"))
                self.assertFalse(resp.get("ok"))
                self.assertIn("unauthorized", resp.get("error", "").lower())
                received.append(resp)
            finally:
                t.join(timeout=3.0)
                srv.close()
                platform_win.cleanup_local_ipc(ep, "mismatched-token")
                self.assertTrue(ep.is_file(), "cleanup must not delete another boot's endpoint")
                platform_win.cleanup_local_ipc(ep, token)
                self.assertFalse(ep.is_file())
            self.assertEqual(len(received), 2)

    def test_terminal_win_env_block_formatting(self) -> None:
        from src import terminal_win

        block = terminal_win.build_env_block({"FOO": "bar", "UTF8": "中文"})
        raw = "".join(block[:])
        self.assertIn("FOO=bar\0", raw)
        self.assertIn("UTF8=中文\0", raw)
        self.assertIn("PYTHONUTF8=1\0", raw)
        self.assertTrue(raw.endswith("\0\0"))

    def test_cli_and_agent_runner_import_and_parser(self) -> None:
        parser = cli.build_parser()
        args = parser.parse_args(["remote", "status", "--json"])
        self.assertEqual(args.command, "remote")
        self.assertEqual(args.remote_action, "status")
        self.assertTrue(args.json_out)
        self.assertTrue(callable(agent_runner.ledger_lock))
        self.assertTrue(callable(agent_runner._is_helper_socket_reachable))


@unittest.skipUnless(sys.platform == "win32", "Windows-native live tests")
class TestWindowsLiveRuntime(unittest.TestCase):
    """Live tests executed on Windows 11 (ConPTY, PowerShell UTF-8, HTTP MCP)."""

    def test_windows_system_info_and_shell_detection(self) -> None:
        info = platform_win.windows_system_info()
        self.assertEqual(info["os"], "windows")
        self.assertEqual(info["pathStyle"], "windows")
        self.assertIn(info["defaultShell"], ("pwsh.exe", "powershell.exe"))
        self.assertTrue(len(info["availableShells"]) >= 1)

    def test_conpty_powershell_utf8_and_interactive_terminate(self) -> None:
        from src.terminal_manager import TerminalManager

        mgr = TerminalManager()
        # 1. One-shot UTF-8 Chinese output through PowerShell + ConPTY.
        res = mgr.start_session(
            argv=[
                "powershell.exe",
                "-NoProfile",
                "-Command",
                "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; Write-Output 'WIN_M4_中文_OK'",
            ],
            display_command="powershell utf8 test",
            cwd=str(REPO_ROOT),
            env=dict(os.environ),
            yield_ms=8000,
        )
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(res.get("status"), "exited")
        self.assertEqual(res.get("exitCode"), 0)
        self.assertIn("WIN_M4_中文_OK", res.get("output", ""))

        # 2. Interactive session write + Job Object terminate.
        inter = mgr.start_session(
            argv=["powershell.exe", "-NoProfile", "-Command", "$x = Read-Host; Write-Output ('GOT:' + $x); Start-Sleep -Seconds 30"],
            display_command="powershell interactive test",
            cwd=str(REPO_ROOT),
            env=dict(os.environ),
            yield_ms=1000,
        )
        self.assertTrue(inter.get("ok"), inter)
        sid = inter["sessionId"]
        try:
            w = mgr.write_session(session_id=sid, chars="hello_conpty\r\n", yield_ms=2500)
            self.assertTrue(w.get("ok"), w)
            self.assertIn("GOT:hello_conpty", w.get("output", ""))
        finally:
            term = mgr.write_session(session_id=sid, signal_action="terminate", yield_ms=2000)
            self.assertTrue(term.get("ok"), term)
            mgr.shutdown_all()

    def test_helper_and_http_mcp_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            env = dict(os.environ)
            env["GSB_DATA_DIR"] = td
            env["GSB_LOG_DIR"] = os.path.join(td, "logs")
            env["GSB_MEDIA_TMP_ROOT"] = os.path.join(td, "media")
            env["PYTHONDONTWRITEBYTECODE"] = "1"

            helper_proc = subprocess.Popen(
                [sys.executable, "-B", str(REPO_ROOT / "src" / "bridge_helper.py")],
                cwd=str(REPO_ROOT),
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            http_proc = None
            try:
                sock_file = Path(td) / "exec.sock"
                deadline = time.monotonic() + 8.0
                while time.monotonic() < deadline and not sock_file.is_file():
                    time.sleep(0.1)
                self.assertTrue(sock_file.is_file(), "bridge_helper did not create exec.sock")

                # Verify cli.ping_helper() and agent_runner._is_helper_socket_reachable()
                with mock.patch.object(config, "SOCKET_PATH", sock_file):
                    ping = cli.ping_helper()
                    self.assertIsNotNone(ping)
                    self.assertTrue(ping.get("ok"))
                    self.assertTrue(agent_runner._is_helper_socket_reachable(timeout=2.0))

                # Pick a free loopback port for bridge_http --mode no-tunnel.
                with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                    s.bind(("127.0.0.1", 0))
                    port = s.getsockname()[1]

                secret = "m4testsecret0123456789abcdef"
                http_env = dict(env)
                http_env["GSB_REMOTE_SECRET"] = secret
                http_proc = subprocess.Popen(
                    [
                        sys.executable,
                        "-B",
                        str(REPO_ROOT / "src" / "bridge_http.py"),
                        "--mode",
                        "no-tunnel",
                        "--port",
                        str(port),
                    ],
                    cwd=str(REPO_ROOT),
                    env=http_env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )

                mcp_url = f"http://127.0.0.1:{port}/{secret}/mcp"
                state_file = Path(td) / "remote-state.json"
                deadline = time.monotonic() + 8.0
                while time.monotonic() < deadline and not state_file.is_file():
                    time.sleep(0.1)
                self.assertTrue(state_file.is_file(), "bridge_http did not write remote-state.json")

                def _rpc(method: str, params: dict | None = None, req_id: int = 1) -> dict:
                    body = json.dumps(
                        {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params or {}}
                    ).encode("utf-8")
                    req = urllib.request.Request(
                        mcp_url,
                        data=body,
                        headers={
                            "Content-Type": "application/json",
                            "Accept": "application/json, text/event-stream",
                        },
                        method="POST",
                    )
                    with urllib.request.urlopen(req, timeout=10.0) as resp:
                        return json.loads(resp.read().decode("utf-8"))

                init = _rpc("initialize", {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}, 1)
                self.assertIn("result", init)
                tools = _rpc("tools/list", {}, 2)
                tool_names = [t["name"] for t in tools["result"]["tools"]]
                self.assertIn("system.info", tool_names)
                self.assertIn("shell.exec", tool_names)

                sysinfo = _rpc("tools/call", {"name": "system.info", "arguments": {}}, 3)
                sys_text = sysinfo["result"]["content"][0]["text"]
                self.assertIn('"os": "windows"', sys_text)
            finally:
                for p in (http_proc, helper_proc):
                    if p is not None and p.poll() is None:
                        p.terminate()
                        try:
                            p.wait(timeout=3.0)
                        except subprocess.TimeoutExpired:
                            p.kill()


if __name__ == "__main__":
    unittest.main()
