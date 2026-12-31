"""Unit tests for Phase 2 output hygiene, waitForExit, MCP schema, and SKILL.md."""
from __future__ import annotations

import threading
import time
import unittest
from pathlib import Path
from unittest import mock

from src import bridge_helper, config, mcp_core, terminal_manager
from src.terminal_vt import collapse_repeated_lines, truncate_head_tail


class OutputHygieneTests(unittest.TestCase):
    def test_collapse_repeated_lines_basic(self) -> None:
        text = "start\nwarn: retry\nwarn: retry\nwarn: retry\nwarn: retry\nFAIL: test_foo\n"
        out = collapse_repeated_lines(text)
        self.assertEqual(
            out,
            "start\nwarn: retry\n[... repeated 3 more times ...]\nFAIL: test_foo\n",
        )

    def test_collapse_repeated_lines_preserves_pairs_and_blank_lines(self) -> None:
        text = "a\na\n\n\n\nb\n"
        self.assertEqual(collapse_repeated_lines(text), text)

    def test_truncate_head_tail_short_untouched(self) -> None:
        out, truncated = truncate_head_tail("hello\nworld\n", 100)
        self.assertFalse(truncated)
        self.assertEqual(out, "hello\nworld\n")

    def test_truncate_head_tail_keeps_head_and_tail_with_logfile(self) -> None:
        lines = [f"line-{i:04d}: " + ("x" * 40) for i in range(200)]
        lines[-1] = "ERROR: final assertion failed in test_auth.py:42"
        text = "\n".join(lines) + "\n"
        log_path = "/tmp/gemini-shell-bridge-501/sessions/test.log"

        out, truncated = truncate_head_tail(text, 1500, head_ratio=0.20, log_file=log_path)
        self.assertTrue(truncated)
        self.assertLessEqual(len(out), 1500)
        self.assertIn("line-0000:", out)
        self.assertIn("ERROR: final assertion failed in test_auth.py:42", out)
        self.assertIn(log_path, out)
        self.assertIn("read it instead of re-running", out)

    def test_truncate_head_tail_tiny_limit(self) -> None:
        text = "A" * 500 + "TAIL_MARKER"
        out, truncated = truncate_head_tail(text, 64, log_file="/tmp/x.log")
        self.assertTrue(truncated)
        self.assertLessEqual(len(out), 64)
        self.assertTrue(out.endswith("TAIL_MARKER"))


class WaitForExitAndMcpTests(unittest.TestCase):
    def _make_stub_session(self) -> terminal_manager.TerminalSession:
        sess = object.__new__(terminal_manager.TerminalSession)
        sess.session_id = "ses_test"
        sess.status = "running"
        sess.exit_code = None
        sess.signal_name = None
        sess.started_at = time.monotonic()
        sess.last_output_at = sess.started_at
        sess.finished_at = None
        sess.cond = threading.Condition(threading.Lock())
        sess._ring = bytearray()
        sess._ring_limit = 1024 * 1024
        sess.ring_start_offset = 0
        sess.total_bytes = 0
        sess.delivered_cursor = 0
        sess.log_path = Path("/tmp/test-session.log")
        sess.log_capped = False
        sess.emulator = None
        sess.return_files = []
        sess._stage_files_fn = None
        sess._staged_done = False
        sess._staged_files = []
        sess._staged_images = []
        sess._staged_errors = []
        return sess

    def test_wait_for_exit_ignores_incremental_output_and_wakes_on_exit(self) -> None:
        sess = self._make_stub_session()

        def _producer() -> None:
            time.sleep(0.05)
            with sess.cond:
                chunk = b"progress 1\n"
                sess._ring.extend(chunk)
                sess.total_bytes += len(chunk)
                sess.last_output_at = time.monotonic()
                sess.cond.notify_all()
            time.sleep(0.25)
            with sess.cond:
                chunk = b"DONE\n"
                sess._ring.extend(chunk)
                sess.total_bytes += len(chunk)
                sess.status = "exited"
                sess.exit_code = 0
                sess.finished_at = time.monotonic()
                sess.cond.notify_all()

        t = threading.Thread(target=_producer, daemon=True)
        t.start()
        t0 = time.monotonic()
        res = sess.wait_and_read(
            yield_ms=5000,
            cursor=0,
            max_output_chars=20000,
            coalesce_on_output=True,
            wait_for_exit=True,
        )
        elapsed = time.monotonic() - t0
        t.join(timeout=1.0)

        self.assertEqual(res["status"], "exited")
        self.assertEqual(res["exitCode"], 0)
        self.assertIn("progress 1", res["output"])
        self.assertIn("DONE", res["output"])
        self.assertGreaterEqual(elapsed, 0.25)
        self.assertLess(elapsed, 2.0)

    def test_non_interactive_default_env(self) -> None:
        defaults = terminal_manager.NON_INTERACTIVE_DEFAULT_ENV
        for key in (
            "TERM",
            "PAGER",
            "GIT_PAGER",
            "GH_PAGER",
            "GIT_TERMINAL_PROMPT",
            "GIT_EDITOR",
            "PIP_NO_INPUT",
            "HOMEBREW_NO_AUTO_UPDATE",
        ):
            self.assertIn(key, defaults)

    def test_calc_socket_timeout_and_wait_for_exit_forwarding(self) -> None:
        self.assertEqual(mcp_core.calc_socket_timeout(55_000), 70.0)
        self.assertEqual(mcp_core.calc_socket_timeout(999_999), 70.0)

        captured: dict = {}

        def _fake_call(payload: dict, timeout: float = 45.0) -> dict:
            captured["payload"] = payload
            captured["timeout"] = timeout
            return {"ok": True, "sessionId": "ses_1", "status": "exited", "exitCode": 0, "output": ""}

        mcp_core.execute_tool_call(
            "m1",
            {
                "name": "shell.write",
                "arguments": {"sessionId": "ses_1", "waitForExit": True},
            },
            call_fn=_fake_call,
        )
        self.assertTrue(captured["payload"]["waitForExit"])
        self.assertEqual(captured["timeout"], 30.0)

    def test_mcp_core_wait_for_exit_overrides_for_signal_resize_chars(self) -> None:
        cases = [
            ({"sessionId": "ses_1", "waitForExit": True, "signal": "terminate"}, 15.5),
            ({"sessionId": "ses_1", "waitForExit": True, "signal": "interrupt"}, 15.3),
            ({"sessionId": "ses_1", "waitForExit": True, "resize": {"cols": 80, "rows": 24}}, 15.3),
            ({"sessionId": "ses_1", "waitForExit": True, "chars": "y\n"}, 15.3),
        ]
        for arguments, expected_timeout in cases:
            captured: dict[str, object] = {}

            def _fake_call(payload, timeout=45.0, **_kwargs):
                captured["timeout"] = timeout
                return {"ok": True, "sessionId": "ses_1", "status": "running", "output": ""}

            mcp_core.execute_tool_call(
                "m2",
                {"name": "shell.write", "arguments": arguments},
                call_fn=_fake_call,
            )
            self.assertEqual(captured["timeout"], expected_timeout, f"failed for {arguments}")

    def test_bridge_helper_rejects_non_bool_wait_for_exit(self) -> None:
        mgr = mock.MagicMock()
        mgr.get_session_meta.return_value = {}
        res = bridge_helper.handle_request(
            {
                "id": "r1",
                "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                "op": "write",
                "sessionId": "ses_1",
                "waitForExit": "yes",
            },
            manager=mgr,
        )
        self.assertFalse(res["ok"])
        self.assertIn("waitForExit must be boolean", res["error"])

    def test_bridge_helper_preserves_zero_numeric_overrides(self) -> None:
        mgr = mock.MagicMock()
        mgr.start_session.return_value = {"ok": True, "sessionId": "ses_z", "status": "exited", "exitCode": 0, "output": ""}
        mgr.write_session.return_value = {"ok": True, "sessionId": "ses_z", "status": "running", "output": ""}
        mgr.get_session_meta.return_value = {}

        res_exec = bridge_helper.handle_request(
            {
                "id": "r_zero_exec",
                "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                "op": "exec",
                "command": "/bin/echo",
                "args": ["hi"],
                "maxOutputChars": 0,
                "cols": 0,
                "rows": 0,
            },
            manager=mgr,
        )
        self.assertTrue(res_exec["ok"])
        exec_kwargs = mgr.start_session.call_args.kwargs
        self.assertEqual(exec_kwargs["max_output_chars"], 0)
        self.assertEqual(exec_kwargs["cols"], 0)
        self.assertEqual(exec_kwargs["rows"], 0)

        res_write = bridge_helper.handle_request(
            {
                "id": "r_zero_write",
                "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                "op": "write",
                "sessionId": "ses_z",
                "maxOutputChars": 0,
            },
            manager=mgr,
        )
        self.assertTrue(res_write["ok"])
        write_kwargs = mgr.write_session.call_args.kwargs
        self.assertEqual(write_kwargs["max_output_chars"], 0)

    def test_mcp_schema_and_skill_file(self) -> None:
        tools = {t["name"]: t for t in config.get_tools()}
        self.assertEqual(tools["shell.exec"]["inputSchema"]["properties"]["yieldMs"]["maximum"], 55000)
        write_props = tools["shell.write"]["inputSchema"]["properties"]
        self.assertEqual(write_props["yieldMs"]["maximum"], 55000)
        self.assertEqual(write_props["waitForExit"]["type"], "boolean")

        skill_path = config.REPO_DIR / "skills" / "gemini-shell-bridge" / "SKILL.md"
        self.assertTrue(skill_path.is_file())
        content = skill_path.read_text(encoding="utf-8")
        self.assertIn("name: gemini-shell-bridge", content)
        self.assertIn("gsb-hook reattach", content)
        self.assertIn("waitForExit=true", content)
        self.assertLess(len(content.splitlines()), 150)

    def test_streaming_poll_preserves_split_utf8_and_escape_bytes(self) -> None:
        sess = self._make_stub_session()
        full_text = "你好世界\x1b[31mRED\x1b[0m\x1b]0;title\x1b\\done\n".encode("utf-8")
        # Split mid-UTF-8 ("好" is 3 bytes: e5 a5 bd -> cut after 1st byte) and mid-CSI ("\x1b[3")
        utf8_cut = "你".encode("utf-8") + "好".encode("utf-8")[:1]
        with sess.cond:
            sess._ring.extend(utf8_cut)
            sess.total_bytes = len(utf8_cut)
        r1 = sess.wait_and_read(yield_ms=0, cursor=0, max_output_chars=20000, coalesce_on_output=False)
        self.assertEqual(r1["output"], "你")
        self.assertEqual(r1["nextCursor"], len("你".encode("utf-8")))

        # Append rest of "好世界" + incomplete CSI "\x1b[31"
        mid_csi = "好".encode("utf-8")[1:] + "世界\x1b[31".encode("utf-8")
        with sess.cond:
            sess._ring.extend(mid_csi)
            sess.total_bytes += len(mid_csi)
        r2 = sess.wait_and_read(yield_ms=0, cursor=r1["nextCursor"], max_output_chars=20000, coalesce_on_output=False)
        self.assertEqual(r2["output"], "好世界")
        self.assertNotIn("\ufffd", r2["output"])

        # Append rest of CSI + incomplete OSC ending in ESC of ST ("\x1b]0;title\x1b")
        mid_osc = "mRED\x1b[0m\x1b]0;title\x1b".encode("utf-8")
        with sess.cond:
            sess._ring.extend(mid_osc)
            sess.total_bytes += len(mid_osc)
        r3 = sess.wait_and_read(yield_ms=0, cursor=r2["nextCursor"], max_output_chars=20000, coalesce_on_output=False)
        self.assertEqual(r3["output"], "RED")

        # Complete OSC + exit
        tail = "\\done\n".encode("utf-8")
        with sess.cond:
            sess._ring.extend(tail)
            sess.total_bytes += len(tail)
            sess.status = "exited"
            sess.exit_code = 0
            sess.finished_at = time.monotonic()
        r4 = sess.wait_and_read(yield_ms=0, cursor=r3["nextCursor"], max_output_chars=20000, coalesce_on_output=False)
        self.assertEqual(r4["output"], "done\n")
        self.assertEqual(r4["nextCursor"], len(full_text))

    def test_coalesce_poll_waits_when_only_incomplete_sequence_buffered(self) -> None:
        sess = self._make_stub_session()
        with sess.cond:
            sess._ring.extend(b"\x1b")
            sess.total_bytes = 1

        # With only an incomplete ESC buffered, coalesce_on_output should wait for yield_ms
        # instead of spinning every QUIET_COALESCE_SEC (150ms) with empty output.
        t0 = time.monotonic()
        r1 = sess.wait_and_read(
            yield_ms=350,
            cursor=0,
            max_output_chars=20000,
            coalesce_on_output=True,
            wait_for_exit=False,
        )
        elapsed = time.monotonic() - t0
        self.assertEqual(r1["output"], "")
        self.assertEqual(r1["nextCursor"], 0)
        self.assertGreaterEqual(elapsed, 0.30)

        # Completing the escape sequence + text wakes wait_and_read promptly.
        def _complete() -> None:
            time.sleep(0.05)
            with sess.cond:
                chunk = b"[32mOK\x1b[0m"
                sess._ring.extend(chunk)
                sess.total_bytes += len(chunk)
                sess.last_output_at = time.monotonic()
                sess.cond.notify_all()

        t = threading.Thread(target=_complete, daemon=True)
        t.start()
        t1 = time.monotonic()
        r2 = sess.wait_and_read(
            yield_ms=2000,
            cursor=0,
            max_output_chars=20000,
            coalesce_on_output=True,
            wait_for_exit=False,
        )
        elapsed2 = time.monotonic() - t1
        t.join(timeout=1.0)
        self.assertEqual(r2["output"], "OK")
        self.assertLess(elapsed2, 1.0)


if __name__ == "__main__":
    unittest.main()
