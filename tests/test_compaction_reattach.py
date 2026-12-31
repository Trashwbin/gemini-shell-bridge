"""Tests for compaction-proof MCP auto-reattach helper script and activity tracking."""
from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from src import bridge_helper, config
from src.terminal_manager import TerminalManager


class CompactionReattachTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="gsb-reattach-test-")
        self.tmp_root = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_ensure_reattach_script_creates_executable_0700_file(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        self.assertEqual(script, self.tmp_root / "gsb-reattach")
        st = os.lstat(script)
        self.assertTrue(stat.S_ISREG(st.st_mode))
        self.assertFalse(stat.S_ISLNK(st.st_mode))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o700)
        self.assertEqual(st.st_uid, os.getuid())

        # Second call should be idempotent and keep the same inode.
        script2 = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        self.assertEqual(os.lstat(script2).st_ino, st.st_ino)

    def test_maybe_heal_reattach_script_recreates_when_deleted(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        # Healthy script -> no-op (False)
        self.assertFalse(bridge_helper.maybe_heal_reattach_script(tmp_root=self.tmp_root))
        # Simulate external tmp cleaner removing the script -> healed (True)
        script.unlink()
        self.assertFalse(script.exists())
        self.assertTrue(bridge_helper.maybe_heal_reattach_script(tmp_root=self.tmp_root))
        st = os.lstat(script)
        self.assertTrue(stat.S_ISREG(st.st_mode))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o700)

    def test_maybe_heal_reattach_script_heals_symlink_and_loosened_permissions(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        decoy = self.tmp_root / "decoy.sh"
        decoy.write_text("#!/bin/sh\necho decoy\n", encoding="utf-8")
        decoy.chmod(0o700)

        # Replaced by symlink -> healed (True)
        script.unlink()
        script.symlink_to(decoy)
        self.assertTrue(bridge_helper.maybe_heal_reattach_script(tmp_root=self.tmp_root))
        st = os.lstat(script)
        self.assertTrue(stat.S_ISREG(st.st_mode))
        self.assertFalse(stat.S_ISLNK(st.st_mode))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o700)

        # Loosened permissions (0644) -> healed (True)
        os.chmod(script, 0o644)
        self.assertTrue(bridge_helper.maybe_heal_reattach_script(tmp_root=self.tmp_root))
        st2 = os.lstat(script)
        self.assertTrue(stat.S_ISREG(st2.st_mode))
        self.assertEqual(stat.S_IMODE(st2.st_mode), 0o700)

    def test_script_extracts_conv_id_from_gemini_workspace_dir(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        env = {
            "PATH": "/usr/bin:/bin",
            "GSB_MEDIA_TMP_ROOT": str(self.tmp_root),
            "GSB_REATTACH_WAIT_SECS": "0",
            "GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_3497dda78c1fc00a/workspace",
        }
        proc = subprocess.run([str(script)], env=env, capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("sidebar.conversation.c_3497dda78c1fc00a", proc.stdout)

        req_path = self.tmp_root / "reattach.json"
        self.assertTrue(req_path.is_file())
        data = json.loads(req_path.read_text(encoding="utf-8"))
        self.assertEqual(data["conv_id"], "sidebar.conversation.c_3497dda78c1fc00a")
        self.assertEqual(data["raw_conv_id"], "c_3497dda78c1fc00a")
        self.assertEqual(data["source"], "env:GEMINI_WORKSPACE_DIR")
        self.assertIsInstance(data["ts"], int)
        self.assertGreater(data["ts"], 1700000000)

    def test_script_accepts_explicit_raw_or_prefixed_arg(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        base_env = {
            "PATH": "/usr/bin:/bin",
            "GSB_MEDIA_TMP_ROOT": str(self.tmp_root),
            "GSB_REATTACH_WAIT_SECS": "0",
        }

        proc1 = subprocess.run([str(script), "c_deadbeef1234"], env=base_env, capture_output=True, text=True)
        self.assertEqual(proc1.returncode, 0, msg=proc1.stderr)
        data1 = json.loads((self.tmp_root / "reattach.json").read_text(encoding="utf-8"))
        self.assertEqual(data1["conv_id"], "sidebar.conversation.c_deadbeef1234")
        self.assertEqual(data1["source"], "arg")

        proc2 = subprocess.run(
            [str(script), "--conv", "sidebar.conversation.c_cafebabe9999"],
            env=base_env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc2.returncode, 0, msg=proc2.stderr)
        data2 = json.loads((self.tmp_root / "reattach.json").read_text(encoding="utf-8"))
        self.assertEqual(data2["conv_id"], "sidebar.conversation.c_cafebabe9999")

    def test_script_wait_options_and_validation(self) -> None:
        import time

        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        base_env = {"PATH": "/usr/bin:/bin", "GSB_MEDIA_TMP_ROOT": str(self.tmp_root)}

        t0 = time.monotonic()
        proc_nowait = subprocess.run(
            [str(script), "c_nowait123", "--no-wait"],
            env=base_env,
            capture_output=True,
            text=True,
        )
        elapsed_nowait = time.monotonic() - t0
        self.assertEqual(proc_nowait.returncode, 0, msg=proc_nowait.stderr)
        self.assertLess(elapsed_nowait, 2.0)

        t1 = time.monotonic()
        proc_wait1 = subprocess.run(
            [str(script), "c_wait123", "--wait", "1"],
            env=base_env,
            capture_output=True,
            text=True,
        )
        elapsed_wait1 = time.monotonic() - t1
        self.assertEqual(proc_wait1.returncode, 1, msg=proc_wait1.stdout)
        self.assertIn("status=failed reason=timeout_unconsumed", proc_wait1.stderr)
        self.assertGreaterEqual(elapsed_wait1, 0.8)

        proc_bad_wait = subprocess.run(
            [str(script), "c_badwait", "--wait", "abc"],
            env=base_env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc_bad_wait.returncode, 2)

    def test_script_refuses_to_guess_when_missing_or_invalid_id(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        base_env = {
            "PATH": "/usr/bin:/bin",
            "GSB_MEDIA_TMP_ROOT": str(self.tmp_root),
            "GSB_REATTACH_WAIT_SECS": "0",
        }

        proc_missing = subprocess.run([str(script)], env=base_env, capture_output=True, text=True)
        self.assertNotEqual(proc_missing.returncode, 0)
        self.assertFalse((self.tmp_root / "reattach.json").exists())

        proc_bad_prefix = subprocess.run([str(script), "not_a_conv_id"], env=base_env, capture_output=True, text=True)
        self.assertNotEqual(proc_bad_prefix.returncode, 0)
        self.assertFalse((self.tmp_root / "reattach.json").exists())

        proc_injection = subprocess.run([str(script), "c_abc;rm -rf /"], env=base_env, capture_output=True, text=True)
        self.assertNotEqual(proc_injection.returncode, 0)
        self.assertFalse((self.tmp_root / "reattach.json").exists())

        for bad_newline in ("c_valid123\ninjected_line", "c_valid123\n", "c_"):
            proc_nl = subprocess.run([str(script), bad_newline], env=base_env, capture_output=True, text=True)
            self.assertNotEqual(proc_nl.returncode, 0, msg=f"expected rejection for {bad_newline!r}")
            self.assertFalse((self.tmp_root / "reattach.json").exists())

    def test_script_rejects_symlink_runtime_root(self) -> None:
        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        real_dir = self.tmp_root / "real"
        real_dir.mkdir(mode=0o700)
        link_dir = self.tmp_root / "link"
        link_dir.symlink_to(real_dir)

        for candidate in (str(link_dir), f"{link_dir}/"):
            env = {
                "PATH": "/usr/bin:/bin",
                "GSB_MEDIA_TMP_ROOT": candidate,
                "GSB_REATTACH_WAIT_SECS": "0",
            }
            proc = subprocess.run([str(script), "c_1234abcd"], env=env, capture_output=True, text=True)
            self.assertNotEqual(proc.returncode, 0, msg=f"expected symlink rejection for {candidate!r}")
            self.assertFalse((real_dir / "reattach.json").exists())

    def test_script_clamps_huge_wait_and_exits_early_on_receipt(self) -> None:
        import threading
        import time

        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        req_path = self.tmp_root / "reattach.json"

        for status, reason, expected_rc in (
            ("queued", "waiting_for_turn_idle", 0),
            ("sent", "sent_active", 0),
            ("manual", "draft_appended", 0),
            ("failed", "ax_untrusted", 1),
        ):
            stop = threading.Event()
            seen_req_id: list[str] = []

            def consume_and_reply(st: str = status, rsn: str = reason) -> None:
                deadline = time.monotonic() + 3.0
                while not stop.is_set() and time.monotonic() < deadline:
                    if req_path.exists():
                        time.sleep(0.05)
                        try:
                            req_data = json.loads(req_path.read_text(encoding="utf-8"))
                            req_path.unlink()
                        except (FileNotFoundError, json.JSONDecodeError):
                            continue
                        req_id = req_data["req_id"]
                        seen_req_id.append(req_id)
                        res_path = self.tmp_root / f"reattach-result.{req_id}.json"
                        res_path.write_text(
                            json.dumps(
                                {
                                    "req_id": req_id,
                                    "conv_id": req_data["conv_id"],
                                    "status": st,
                                    "reason": rsn,
                                    "ts": int(time.time()),
                                },
                                separators=(",", ":"),
                            ),
                            encoding="utf-8",
                        )
                        return
                    time.sleep(0.02)

            t = threading.Thread(target=consume_and_reply, daemon=True)
            t.start()
            try:
                t0 = time.monotonic()
                proc = subprocess.run(
                    [str(script), "c_hugewait99", "--wait", "99999999999999999999999999999"],
                    env={"PATH": "/usr/bin:/bin", "GSB_MEDIA_TMP_ROOT": str(self.tmp_root)},
                    capture_output=True,
                    text=True,
                    timeout=5,
                )
                elapsed = time.monotonic() - t0
            finally:
                stop.set()
                t.join(timeout=1.0)

            self.assertEqual(proc.returncode, expected_rc, msg=f"{status}: stdout={proc.stdout} stderr={proc.stderr}")
            self.assertLess(elapsed, 2.5)
            self.assertFalse(req_path.exists())
            self.assertIn(f'"status":"{status}"', proc.stdout)
            self.assertIn(f'"reason":"{reason}"', proc.stdout)
            self.assertTrue(seen_req_id)
            self.assertFalse((self.tmp_root / f"reattach-result.{seen_req_id[0]}.json").exists())

    def test_ensure_reattach_script_embeds_custom_media_tmp_root(self) -> None:
        custom_root = self.tmp_root / "custom-gsb-root"
        with mock.patch.object(config, "MEDIA_TMP_ROOT", custom_root):
            script = bridge_helper.ensure_reattach_script()
        self.assertEqual(script, custom_root / "gsb-reattach")
        content = script.read_text(encoding="utf-8")
        self.assertIn(str(custom_root), content)

    def test_record_mcp_activity_on_exec_updates_timestamp_file(self) -> None:
        mgr = TerminalManager(stage_files_fn=lambda paths, cwd=None: ([], [], []), log_fn=lambda _m: None)
        try:
            with mock.patch.object(config, "MEDIA_TMP_ROOT", self.tmp_root), \
                 mock.patch.object(config, "LAST_MCP_CALL_FILE", self.tmp_root / "last_mcp_call.json"):
                res = bridge_helper.handle_request(
                    {
                        "id": "r1",
                        "op": "exec",
                        "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                        "command": "/bin/echo",
                        "args": ["ok"],
                        "cwd": str(self.tmp_root),
                        "yieldMs": 5000,
                    },
                    manager=mgr,
                )
                self.assertTrue(res.get("ok"), msg=res)
                activity_path = self.tmp_root / "last_mcp_call.json"
                self.assertTrue(activity_path.is_file())
                payload = json.loads(activity_path.read_text(encoding="utf-8"))
                self.assertEqual(payload["op"], "shell.exec")
                self.assertIsInstance(payload["ts"], (int, float))
                self.assertGreater(payload["ts"], 1700000000)
        finally:
            mgr.shutdown_all()

    def test_reattach_draft_attention_preserved_on_user_viewed_and_uses_readable_title(self) -> None:
        sources = Path(__file__).resolve().parent.parent / "app" / "Sources"
        approver_src = (sources / "ApproverEngine.swift").read_text(encoding="utf-8")
        overlay_src = (sources / "TakeoverOverlayController.swift").read_text(encoding="utf-8")
        reattach_src = (sources / "CompactionReattachManager.swift").read_text(encoding="utf-8")
        session_src = (sources / "SessionManager.swift").read_text(encoding="utf-8")

        self.assertIn("excludingReasonKeys: Set<String> = []", overlay_src)
        self.assertIn("func preferredWidth(maxWidth: CGFloat) -> CGFloat", overlay_src)
        self.assertIn("sizeThatFits(", overlay_src)
        self.assertIn('reason == "user_viewed"', approver_src)
        self.assertIn('"attention.reason.reattach_draft"', approver_src)
        self.assertIn("applyFallbackPrefillIfNeeded(", approver_src)
        self.assertIn("clearFallbackPrefill(convId: cid)", approver_src)
        self.assertIn("resolveDisplayTitle(for: convId, in: window)", reattach_src)
        self.assertIn("SessionStore.shared.title(for: convId)", reattach_src)
        self.assertIn("func applyFallbackPrefillIfNeeded(", reattach_src)
        self.assertIn('"AXMarkedTextRange"', reattach_src)
        self.assertIn("textAlreadyMentions(", reattach_src)
        self.assertIn("reattachAttentionAtByConv", reattach_src)
        self.assertIn("fallbackLock", reattach_src)
        self.assertIn("reason=active_draft_appended", reattach_src)
        self.assertIn("writeReattachResult(", reattach_src)
        self.assertIn("isValidReqId(", reattach_src)
        self.assertIn("isConversationGenerating(", reattach_src)
        self.assertIn("findStopButton(", reattach_src)
        self.assertIn("waiting_for_turn_idle", reattach_src)
        self.assertIn("turn_in_flight", reattach_src)
        self.assertIn("hasPendingWork(", reattach_src)
        self.assertIn("reattachTimer", approver_src)
        self.assertIn("reattachTickOnQueue", approver_src)
        self.assertIn('"已固定，"', session_src)
        self.assertIn('L10n.t("sessions.untitled")', session_src)

        # PR #13 review hardening assertions
        self.assertIn("backgroundTurnInFlightRetryBackoffSeconds", reattach_src)
        self.assertIn('!id.hasPrefix("tab_stop_")', reattach_src)
        self.assertIn("AXSupport.axEnabled(el)", reattach_src)
        self.assertIn("AgentDispatcher.composerContainer(for:", reattach_src)
        self.assertIn('"停止回應"', reattach_src)
        self.assertIn('"停止產生"', reattach_src)
        self.assertIn("(st.st_mode & 0o077) == 0", reattach_src)
        self.assertIn('root.hasSuffix("/")', reattach_src)
        self.assertIn("func pruneStaleAttentionIfNeeded()", reattach_src)
        self.assertIn("notifyQueuedTerminalFailure(", reattach_src)
        self.assertIn("executeActiveConversationReattach(", reattach_src)
        self.assertIn("AXSupport.isConversationRowSelected(convBtn)", reattach_src)
        self.assertIn("didSettleActiveInPreCheck", reattach_src)
        self.assertNotIn("(no need to wait for Stop)", reattach_src)
        self.assertIn("pruneStaleAttentionIfNeeded()", approver_src)
        self.assertNotIn("guard isExecutableIdentityValid(), AXIsProcessTrusted()", approver_src)

        skill_src = (Path(__file__).resolve().parent.parent / "skills" / "gemini-shell-bridge" / "SKILL.md").read_text(
            encoding="utf-8"
        )
        self.assertIn("/tmp/gemini-shell-bridge-<uid>/gsb-reattach", skill_src)
        self.assertNotIn("$(id -u)", skill_src)

    def test_script_returns_manual_pending_when_consumed_without_receipt(self) -> None:
        import threading
        import time

        script = bridge_helper.ensure_reattach_script(tmp_root=self.tmp_root)
        req_path = self.tmp_root / "reattach.json"
        stop = threading.Event()

        def consume_only() -> None:
            deadline = time.monotonic() + 3.0
            while not stop.is_set() and time.monotonic() < deadline:
                if req_path.exists():
                    try:
                        req_path.unlink()
                    except FileNotFoundError:
                        pass
                    return
                time.sleep(0.02)

        t = threading.Thread(target=consume_only, daemon=True)
        t.start()
        try:
            proc = subprocess.run(
                [str(script), "c_pending123", "--wait", "1"],
                env={"PATH": "/usr/bin:/bin", "GSB_MEDIA_TMP_ROOT": str(self.tmp_root)},
                capture_output=True,
                text=True,
                timeout=5,
            )
        finally:
            stop.set()
            t.join(timeout=1.0)

        self.assertEqual(proc.returncode, 0, msg=f"stdout={proc.stdout} stderr={proc.stderr}")
        self.assertIn("status=manual reason=pending", proc.stdout)
        self.assertFalse(req_path.exists())

    def test_render_reattach_script_safely_quotes_special_tmp_root(self) -> None:
        special_root = self.tmp_root / 'dir$with"chars}here'
        special_root.mkdir(mode=0o700)
        script = bridge_helper.ensure_reattach_script(tmp_root=special_root)
        content = script.read_text(encoding="utf-8")
        self.assertIn("set -C", content)
        self.assertIn('[ ! -O "$ROOT" ]', content)
        self.assertIn('''trap '/bin/rm -f "$TMP_FILE"' EXIT''', content)

        proc = subprocess.run(
            [str(script), "c_specialroot99", "--no-wait"],
            env={"PATH": "/usr/bin:/bin"},
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertTrue((special_root / "reattach.json").is_file())

    def test_record_mcp_activity_on_write_updates_timestamp_file(self) -> None:
        mgr = TerminalManager(stage_files_fn=lambda paths, cwd=None: ([], [], []), log_fn=lambda _m: None)
        try:
            with mock.patch.object(config, "MEDIA_TMP_ROOT", self.tmp_root), \
                 mock.patch.object(config, "LAST_MCP_CALL_FILE", self.tmp_root / "last_mcp_call.json"):
                exec_res = bridge_helper.handle_request(
                    {
                        "id": "r_exec",
                        "op": "exec",
                        "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                        "command": "/bin/cat",
                        "args": [],
                        "cwd": str(self.tmp_root),
                        "yieldMs": 200,
                    },
                    manager=mgr,
                )
                self.assertTrue(exec_res.get("ok"), msg=exec_res)
                sid = exec_res["sessionId"]

                write_res = bridge_helper.handle_request(
                    {
                        "id": "r_write",
                        "op": "write",
                        "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                        "sessionId": sid,
                        "chars": "hello\n\u0004",
                        "yieldMs": 1000,
                    },
                    manager=mgr,
                )
                self.assertTrue(write_res.get("ok"), msg=write_res)
                activity_path = self.tmp_root / "last_mcp_call.json"
                self.assertTrue(activity_path.is_file())
                payload = json.loads(activity_path.read_text(encoding="utf-8"))
                self.assertEqual(payload["op"], "shell.write")
                self.assertIsInstance(payload["ts"], (int, float))
                self.assertGreater(payload["ts"], 1700000000)
        finally:
            mgr.shutdown_all()


if __name__ == "__main__":
    unittest.main()
