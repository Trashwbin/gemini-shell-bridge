from __future__ import annotations

import json
import os
import signal
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

from src import bridge_helper, config


class TestHookBusAndCli(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="gsb-hook-test-")
        self.tmp_root = Path(self._tmp.name)
        os.chmod(self.tmp_root, 0o700)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_hook(self, script: Path, args: list[str], env_extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.tmp_root),
            "GSB_MEDIA_TMP_ROOT": str(self.tmp_root),
        }
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            [str(script), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def test_ensure_and_heal_hook_script_and_legacy_cleanup(self) -> None:
        # Plant legacy pre-release artifacts to verify zero-compat cleanup.
        for legacy in ("gsb-reattach", "reattach.json", "last_mcp_call.json"):
            (self.tmp_root / legacy).write_text("stale", encoding="utf-8")

        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        self.assertEqual(script, self.tmp_root / "gsb-hook")
        self.assertEqual(stat.S_IMODE(os.lstat(script).st_mode), 0o700)
        for sub in ("hooks", "hooks/pending", "hooks/results"):
            sub_path = self.tmp_root / sub
            self.assertTrue(sub_path.is_dir())
            self.assertEqual(stat.S_IMODE(os.lstat(sub_path).st_mode), 0o700)
        for legacy in ("gsb-reattach", "reattach.json", "last_mcp_call.json"):
            self.assertFalse((self.tmp_root / legacy).exists())

        # Intact -> heal returns False.
        self.assertFalse(bridge_helper.maybe_heal_hook_script(tmp_root=self.tmp_root))

        # Tampered permissions on root dir -> heal returns True and restores 0700.
        os.chmod(self.tmp_root, 0o755)
        self.assertTrue(bridge_helper.maybe_heal_hook_script(tmp_root=self.tmp_root))
        self.assertEqual(stat.S_IMODE(os.lstat(self.tmp_root).st_mode), 0o700)

        # Tampered permissions on pending dir -> heal returns True and restores 0700.
        os.chmod(self.tmp_root / "hooks" / "pending", 0o755)
        self.assertTrue(bridge_helper.maybe_heal_hook_script(tmp_root=self.tmp_root))
        self.assertEqual(stat.S_IMODE(os.lstat(self.tmp_root / "hooks" / "pending").st_mode), 0o700)

        # Removed script -> heal returns True and restores script.
        script.unlink()
        self.assertTrue(bridge_helper.maybe_heal_hook_script(tmp_root=self.tmp_root))
        self.assertTrue(script.is_file())

    def test_runtime_dir_permission_enforcement(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        os.chmod(self.tmp_root / "hooks" / "pending", 0o755)
        try:
            r = self._run_hook(script, ["reattach", "c_permtest1", "--wait", "0"])
            self.assertEqual(r.returncode, 1)
            self.assertIn("unsafe directory permissions", r.stderr)
        finally:
            os.chmod(self.tmp_root / "hooks" / "pending", 0o700)

    def test_help_and_unknown_subcommand(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        res = self._run_hook(script, ["--help"])
        self.assertEqual(res.returncode, 0)
        self.assertIn("gsb-hook reattach [conv_id | --conv <id>] [--wait <secs>]", res.stdout)
        self.assertIn("gsb-hook wake --message <text> [--conv <id>] [--wait <secs>]", res.stdout)
        self.assertIn("gsb-hook status <req_id>", res.stdout)
        self.assertNotIn("--no-wait", res.stdout)
        self.assertNotIn("--mentions", res.stdout)

        res_status_help = self._run_hook(script, ["status", "--help"])
        self.assertEqual(res_status_help.returncode, 0)
        self.assertIn("gsb-hook status <req_id>", res_status_help.stdout)

        bad = self._run_hook(script, ["nonexistent"])
        self.assertEqual(bad.returncode, 2)
        self.assertIn("unknown subcommand", bad.stderr)

    def test_reattach_enqueues_per_conv_pending_files_without_overwrite(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)

        r1 = self._run_hook(
            script,
            ["reattach", "--wait", "0"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/working_dir/c_alpha111"},
        )
        self.assertEqual(r1.returncode, 0, msg=r1.stderr)
        self.assertIn("queued compaction_reattach for sidebar.conversation.c_alpha111", r1.stdout)

        r2 = self._run_hook(
            script,
            ["reattach", "sidebar.conversation.c_beta222", "--wait", "0"],
        )
        self.assertEqual(r2.returncode, 0, msg=r2.stderr)
        self.assertIn("queued compaction_reattach for sidebar.conversation.c_beta222", r2.stdout)

        pending_files = sorted((self.tmp_root / "hooks" / "pending").glob("*.json"))
        self.assertEqual(len(pending_files), 2)
        payloads = [json.loads(p.read_text(encoding="utf-8")) for p in pending_files]
        by_conv = {p["conv_id"]: p for p in payloads}
        self.assertIn("sidebar.conversation.c_alpha111", by_conv)
        self.assertIn("sidebar.conversation.c_beta222", by_conv)
        self.assertEqual(by_conv["sidebar.conversation.c_alpha111"]["kind"], "compaction_reattach")
        self.assertEqual(by_conv["sidebar.conversation.c_alpha111"]["schema_version"], 1)
        self.assertEqual(by_conv["sidebar.conversation.c_alpha111"]["source"], "env:GEMINI_WORKSPACE_DIR")
        self.assertTrue(by_conv["sidebar.conversation.c_alpha111"]["delivery"]["fallback_prefill"])
        self.assertEqual(by_conv["sidebar.conversation.c_beta222"]["source"], "arg")

        # Removed --no-wait flag must be rejected cleanly with rc=2.
        r_removed = self._run_hook(script, ["reattach", "c_alpha111", "--no-wait"])
        self.assertEqual(r_removed.returncode, 2)

    def test_reattach_rejects_missing_or_invalid_conv_and_multi_segment_workspace(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        r_missing = self._run_hook(script, ["reattach", "--wait", "0"])
        self.assertEqual(r_missing.returncode, 1)
        self.assertIn("refusing to guess", r_missing.stderr)

        r_bad = self._run_hook(script, ["reattach", "not_a_conv", "--wait", "0"])
        self.assertEqual(r_bad.returncode, 1)
        self.assertIn("must start with c_", r_bad.stderr)

        # Non-ASCII under UTF-8 locale must be rejected strictly as ASCII-only.
        r_non_ascii = self._run_hook(
            script,
            ["reattach", "c_café", "--wait", "0"],
            env_extra={"LC_ALL": "en_US.UTF-8"},
        )
        self.assertEqual(r_non_ascii.returncode, 1)
        self.assertIn("invalid conversation id", r_non_ascii.stderr)

        # >128-char suffix (total >130 chars) must be rejected.
        r_long = self._run_hook(script, ["reattach", "c_" + "a" * 129, "--wait", "0"])
        self.assertEqual(r_long.returncode, 1)
        self.assertIn("invalid conversation id length", r_long.stderr)

        # Multi-c_ path: must pick the first full c_... segment, not a later substring or greedy match.
        r_multi = self._run_hook(
            script,
            ["reattach", "--wait", "0"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/working_dir/c_realconv01/src/c_nested_subdir/foo_c_bar"},
        )
        self.assertEqual(r_multi.returncode, 0, msg=r_multi.stderr)
        self.assertIn("sidebar.conversation.c_realconv01", r_multi.stdout)

    def test_reattach_wait_receipt_states_and_retention(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        pending_dir = self.tmp_root / "hooks" / "pending"
        results_dir = self.tmp_root / "hooks" / "results"

        captured_req_ids: list[str] = []

        def _simulate_bus(status: str, reason: str, write_receipt: bool = True) -> None:
            deadline = time.time() + 5.0
            while time.time() < deadline:
                files = list(pending_dir.glob("*.json"))
                if files:
                    data = json.loads(files[0].read_text(encoding="utf-8"))
                    captured_req_ids.append(data["req_id"])
                    files[0].unlink()
                    if write_receipt:
                        receipt = {
                            "req_id": data["req_id"],
                            "conv_id": data["conv_id"],
                            "kind": data["kind"],
                            "status": status,
                            "reason": reason,
                            "ts": int(time.time()),
                        }
                        (results_dir / f"{data['req_id']}.json").write_text(json.dumps(receipt), encoding="utf-8")
                    return
                time.sleep(0.05)

        # queued -> exit 0 AND receipt retained for subsequent `gsb-hook status`
        t = threading.Thread(target=_simulate_bus, args=("queued", "waiting_for_turn_idle"), daemon=True)
        t.start()
        res_ok = self._run_hook(script, ["reattach", "c_waitok1", "--wait", "3"])
        t.join(timeout=2)
        self.assertEqual(res_ok.returncode, 0, msg=res_ok.stderr)
        self.assertIn('"status": "queued"', res_ok.stdout)
        self.assertEqual(len(captured_req_ids), 1)
        res_status_after = self._run_hook(script, ["status", captured_req_ids[0]])
        self.assertEqual(res_status_after.returncode, 0, msg=res_status_after.stderr)
        self.assertEqual(json.loads(res_status_after.stdout)["status"], "queued")

        # failed -> exit 1
        t2 = threading.Thread(target=_simulate_bus, args=("failed", "circuit_open"), daemon=True)
        t2.start()
        res_fail = self._run_hook(script, ["reattach", "c_waitfail1", "--wait", "3"])
        t2.join(timeout=2)
        self.assertEqual(res_fail.returncode, 1)
        self.assertIn('"status": "failed"', res_fail.stdout)

        # consumed without receipt -> exit 1 with timeout_no_receipt
        t3 = threading.Thread(target=_simulate_bus, args=("", "", False), daemon=True)
        t3.start()
        res_noreceipt = self._run_hook(script, ["reattach", "c_waitnoreceipt1", "--wait", "1"])
        t3.join(timeout=2)
        self.assertEqual(res_noreceipt.returncode, 1)
        self.assertIn("timeout_no_receipt", res_noreceipt.stderr)

        # timeout unconsumed -> exit 1
        res_timeout = self._run_hook(script, ["reattach", "c_waittimeout1", "--wait", "1"])
        self.assertEqual(res_timeout.returncode, 1)
        self.assertIn("timeout_unconsumed", res_timeout.stderr)

    def test_wake_slim_cli_env_auto_bind_and_json_escaping(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)

        # Missing or empty --message must fail fast with rc=2.
        r_no_msg = self._run_hook(script, ["wake", "--conv", "c_parent99", "--wait", "0"])
        self.assertEqual(r_no_msg.returncode, 2)
        self.assertIn("wake requires --message", r_no_msg.stderr)

        r_empty_msg = self._run_hook(script, ["wake", "--conv", "c_parent99", "--message", "", "--wait", "0"])
        self.assertEqual(r_empty_msg.returncode, 2)
        self.assertIn("wake requires --message", r_empty_msg.stderr)

        # Missing both --conv and GEMINI_WORKSPACE_DIR must fail without guessing.
        r_no_conv = self._run_hook(script, ["wake", "--message", "hello", "--wait", "0"])
        self.assertEqual(r_no_conv.returncode, 1)
        self.assertIn("refusing to guess", r_no_conv.stderr)

        # Oversized wake message (>15 KiB raw) rejected early with rc=2.
        r_huge = self._run_hook(script, ["wake", "--conv", "c_parent99", "--message", "x" * 16000, "--wait", "0"])
        self.assertEqual(r_huge.returncode, 2)
        self.assertIn("exceeds 15360 bytes", r_huge.stderr)

        # Dense control-char message (<15 KiB raw, >15 KiB after JSON escaping) rejected with rc=2.
        r_huge_esc = self._run_hook(script, ["wake", "--conv", "c_parent99", "--message", "\x01" * 3000, "--wait", "0"])
        self.assertEqual(r_huge_esc.returncode, 2)
        self.assertIn("escaped wake message exceeds 15360 bytes", r_huge_esc.stderr)

        # In Gemini sandbox, wake automatically extracts conv_id from GEMINI_WORKSPACE_DIR.
        r_env = self._run_hook(
            script,
            ["wake", "--message", "build finished", "--wait", "0"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/working_dir/c_sandbox42"},
        )
        self.assertEqual(r_env.returncode, 0, msg=r_env.stderr)

        # Control chars (\x1b, \x08, \x0c, \r, \t), trailing newlines, and UTF-8/emoji must round-trip cleanly.
        tricky_msg = 'Line 1 with "quotes", \\slash\\, tab\t, bs\x08, ff\x0c, esc\x1b[31m, 中文🚀\n\nLine 3\n\n'
        r_wake = self._run_hook(
            script,
            [
                "wake",
                "--conv", "c_parent99",
                "--message", tricky_msg,
                "--wait", "0",
            ],
        )
        self.assertEqual(r_wake.returncode, 0, msg=r_wake.stderr)

        pending_files = sorted((self.tmp_root / "hooks" / "pending").glob("*.json"))
        self.assertEqual(len(pending_files), 2)
        by_conv = {
            json.loads(p.read_text(encoding="utf-8"))["conv_id"]: json.loads(p.read_text(encoding="utf-8"))
            for p in pending_files
        }
        env_obj = by_conv["sidebar.conversation.c_sandbox42"]
        self.assertEqual(env_obj["kind"], "wake")
        self.assertEqual(env_obj["source"], "env:GEMINI_WORKSPACE_DIR")
        self.assertEqual(env_obj["message"], "build finished")

        arg_obj = by_conv["sidebar.conversation.c_parent99"]
        self.assertEqual(arg_obj["schema_version"], 1)
        self.assertEqual(arg_obj["kind"], "wake")
        self.assertEqual(arg_obj["source"], "arg")
        self.assertNotIn("ttl_seconds", arg_obj)
        self.assertEqual(arg_obj["message"], tricky_msg)
        self.assertEqual(arg_obj["delivery"]["ensure_mcp_mentions"], [])
        self.assertTrue(arg_obj["delivery"]["allow_background_switch"])
        self.assertFalse(arg_obj["delivery"]["fallback_prefill"])

        # Removed verbose flags must fail fast with rc=2.
        for bad_flag in (["--no-wait"], ["--mentions", "Gemini Shell Bridge"], ["--task-id", "t1"]):
            r_bad = self._run_hook(script, ["wake", "--conv", "c_parent99", "--message", "hi", *bad_flag])
            self.assertEqual(r_bad.returncode, 2, msg=f"expected rc=2 for {bad_flag}")

    def test_status_subcommand_exact_match(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        r_enq = self._run_hook(script, ["reattach", "c_status01", "--wait", "0"])
        self.assertEqual(r_enq.returncode, 0)
        pending_files = list((self.tmp_root / "hooks" / "pending").glob("*.json"))
        req_id = json.loads(pending_files[0].read_text(encoding="utf-8"))["req_id"]

        # Pending state exact match
        r_pend = self._run_hook(script, ["status", req_id])
        self.assertEqual(r_pend.returncode, 0)
        self.assertEqual(json.loads(r_pend.stdout)["status"], "pending")

        # Partial/prefix req_id (e.g. just PID before '-') must NOT false-positive match.
        pid_part = req_id.split("-", 1)[0]
        r_partial = self._run_hook(script, ["status", pid_part])
        self.assertEqual(r_partial.returncode, 1)
        self.assertEqual(json.loads(r_partial.stdout)["status"], "not_found")

        # >64-char req_id rejected with rc=2.
        r_long_req = self._run_hook(script, ["status", "a" * 65])
        self.assertEqual(r_long_req.returncode, 2)

        # Receipt state
        pending_files[0].unlink()
        (self.tmp_root / "hooks" / "results" / f"{req_id}.json").write_text(
            json.dumps({"req_id": req_id, "status": "sent", "reason": "active_window"}),
            encoding="utf-8",
        )
        r_done = self._run_hook(script, ["status", req_id])
        self.assertEqual(r_done.returncode, 0)
        self.assertTrue(r_done.stdout.endswith("\n"))
        self.assertEqual(json.loads(r_done.stdout)["status"], "sent")

        # Not found
        r_nf = self._run_hook(script, ["status", "99999-0"])
        self.assertEqual(r_nf.returncode, 1)
        self.assertEqual(json.loads(r_nf.stdout)["status"], "not_found")

    def test_wait_for_receipt_signal_exit_codes(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.tmp_root),
            "GSB_MEDIA_TMP_ROOT": str(self.tmp_root),
        }
        for sig, expected_rc in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
            proc = subprocess.Popen(
                [str(script), "reattach", "c_sigtest1", "--wait", "10"],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                # Wait until the pending file appears so we know wait_for_receipt is active.
                deadline = time.time() + 3.0
                while time.time() < deadline:
                    if list((self.tmp_root / "hooks" / "pending").glob("*.json")):
                        break
                    time.sleep(0.05)
                time.sleep(0.1)
                proc.send_signal(sig)
                rc = proc.wait(timeout=5)
                self.assertEqual(rc, expected_rc, msg=f"expected rc={expected_rc} for {sig.name}, got {rc}")
            finally:
                if proc.poll() is None:
                    proc.kill()
                if proc.stdout:
                    proc.stdout.close()
                if proc.stderr:
                    proc.stderr.close()
                for p in (self.tmp_root / "hooks" / "pending").glob("*.json"):
                    p.unlink(missing_ok=True)

    def test_swift_and_skill_architecture_contracts(self) -> None:
        repo = Path(__file__).resolve().parent.parent
        sources = repo / "app" / "Sources"

        # Legacy CompactionReattachManager and withdrawn AgentWakeupHook must not exist.
        self.assertFalse((sources / "CompactionReattachManager.swift").exists())
        self.assertFalse((sources / "AgentWakeupHook.swift").exists())

        dispatcher_src = (sources / "SafeTurnDispatcher.swift").read_text(encoding="utf-8")
        bus_src = (sources / "HookEventBus.swift").read_text(encoding="utf-8")
        hook_src = (sources / "CompactionReattachHook.swift").read_text(encoding="utf-8")
        approver_src = (sources / "ApproverEngine.swift").read_text(encoding="utf-8")
        skill_src = (repo / "skills" / "gsb" / "SKILL.md").read_text(encoding="utf-8")

        # SafeTurnDispatcher invariants
        self.assertIn("UiAutomationLock.shared.acquire", dispatcher_src)
        self.assertIn("notifyQueuedTerminalFailure", dispatcher_src)
        self.assertIn("applyFallbackPrefillIfNeeded", dispatcher_src)
        self.assertIn("onBeforeUnlockSent", dispatcher_src)

        # HookEventBus invariants: per-conv isolation + smart auto-attach on wake + zero global timestamp file
        self.assertIn("recordConversationTurnCompleted", bus_src)
        self.assertIn("recordConversationTurnStarted", bus_src)
        self.assertIn("includeAllEnabledPreregistered: true", bus_src)
        self.assertIn("evicted_queue_capacity", bus_src)
        self.assertIn("superseded_by_newer", bus_src)
        self.assertIn("Darwin.fchmod(fd, 0o600)", bus_src)
        self.assertNotIn("/last_mcp_call.json", bus_src)
        self.assertNotIn("/reattach.json", bus_src)

        # CompactionReattachHook plugin
        self.assertIn('static let kind = "compaction_reattach"', hook_src)

        # ApproverEngine wiring
        self.assertIn("observeSidebarForHookBus", approver_src)
        self.assertIn("HookEventBus.shared.pollAndHandleIfNeeded", approver_src)
        self.assertIn("HookEventBus.shared.recordConversationTurnCompleted", approver_src)
        self.assertIn("HookEventBus.shared.recordConversationTurnStarted", approver_src)
        self.assertIn("SafeTurnDispatcher.shared.applyFallbackPrefillIfNeeded", approver_src)
        self.assertNotIn("CompactionReattachManager", approver_src)

        # Config exports
        self.assertEqual(config.HOOK_SCRIPT_PATH.name, "gsb-hook")
        self.assertEqual(config.HOOKS_PENDING_DIR.name, "pending")
        self.assertEqual(config.HOOKS_RESULTS_DIR.name, "results")

        # Skill doc & yieldMs hygiene
        agent_skill_src = (repo / "skills" / "gsb-agent" / "SKILL.md").read_text(encoding="utf-8")
        self.assertIn("/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach", skill_src)
        self.assertIn("gsb-hook wake", skill_src)
        self.assertIn("client:connect_folders", skill_src)
        self.assertIn("yieldMs=15000", skill_src)
        self.assertNotIn("yieldMs=50000", skill_src)
        self.assertNotIn("gsb-reattach", skill_src)
        self.assertNotIn("$(", skill_src)
        self.assertNotIn("gsb-hook wake", agent_skill_src)
        self.assertNotIn("$(", agent_skill_src)

        from src import terminal_manager

        self.assertEqual(terminal_manager.DEFAULT_WAIT_FOR_EXIT_YIELD_MS, 15_000)
        self.assertIn("yieldMs=15000", config.MCP_SERVER_INSTRUCTIONS)
        self.assertNotIn("yieldMs=50000", config.MCP_SERVER_INSTRUCTIONS)

    def test_gsb_hook_rejects_explicit_empty_conv(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            os.chmod(root, 0o700)
            script = bridge_helper.ensure_hook_script(tmp_root=root)
            env = {
                **os.environ,
                "GSB_MEDIA_TMP_ROOT": str(root),
                "GEMINI_WORKSPACE_DIR": "/tmp/ws/c_fromenv123",
            }
            for argv in (
                [str(script), "reattach", "--conv", "", "--wait", "0"],
                [str(script), "reattach", "--conv=", "--wait", "0"],
                [str(script), "wake", "--conv", "", "--message", "hi", "--wait", "0"],
                [str(script), "wake", "--conv=", "--message", "hi", "--wait", "0"],
            ):
                proc = subprocess.run(argv, env=env, capture_output=True, text=True)
                self.assertEqual(proc.returncode, 2, f"expected exit 2 for {argv}, got {proc.returncode}: {proc.stderr}")
                self.assertIn("empty value for --conv", proc.stderr)
            self.assertEqual(list((root / "hooks" / "pending").glob("*.json")), [])

    def test_gsb_hook_rejects_symlink_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            os.chmod(root, 0o700)
            script = bridge_helper.ensure_hook_script(tmp_root=root)
            real_target = root / "real_pending"
            real_target.mkdir(mode=0o700)
            pending_dir = root / "hooks" / "pending"
            pending_dir.rmdir()
            pending_dir.symlink_to(real_target)

            env = {**os.environ, "GSB_MEDIA_TMP_ROOT": str(root)}
            proc = subprocess.run(
                [str(script), "wake", "--conv", "c_symlink1", "--message", "hi", "--wait", "0"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("unavailable", proc.stderr.lower())

    def test_gsb_hook_wait_validation_and_shell_metacharacters(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            os.chmod(root, 0o700)
            script = bridge_helper.ensure_hook_script(tmp_root=root)
            env = {**os.environ, "GSB_MEDIA_TMP_ROOT": str(root)}

            bad_wait = subprocess.run(
                [str(script), "wake", "--conv", "c_wait1", "--message", "hi", "--wait", "abc"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(bad_wait.returncode, 2)

            tricky_msg = "-n $(echo PWNED) `id` 'single' \"double\" %s%n line1\r\nline2"
            ok_proc = subprocess.run(
                [str(script), "wake", "--conv", "c_meta1", "--message", tricky_msg, "--wait", "0"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
            files = list((root / "hooks" / "pending").glob("*.json"))
            self.assertEqual(len(files), 1)
            payload = json.loads(files[0].read_text(encoding="utf-8"))
            self.assertEqual(payload["message"], tricky_msg)
            self.assertNotIn("PWNED", ok_proc.stdout)
            # REQ_ID should contain random hex suffix (pid-ts-hex)
            self.assertGreaterEqual(len(payload["req_id"].split("-")), 3)

    def test_maybe_heal_hook_script_heals_empty_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            os.chmod(root, 0o700)
            script = bridge_helper.ensure_hook_script(tmp_root=root)
            script.write_bytes(b"")
            os.chmod(script, 0o700)
            self.assertTrue(bridge_helper.maybe_heal_hook_script(tmp_root=root))
            self.assertGreater(script.stat().st_size, 100)


class TestSessionWakeWatcher(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="gsb-watch-test-")
        self.root = Path(self._tmp.name)
        os.chmod(self.root, 0o700)
        self.data_dir = self.root / "data"
        self.data_dir.mkdir(mode=0o700)
        self.script = bridge_helper.ensure_hook_script(tmp_root=self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_hook(self, args: list[str], env_extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.root),
            "GSB_MEDIA_TMP_ROOT": str(self.root),
        }
        if env_extra:
            env.update(env_extra)
        return subprocess.run([str(self.script), *args], env=env, capture_output=True, text=True, timeout=15)

    def _make_fake_manager(self, states: dict[str, tuple[str, dict | None]]):
        class _FakeMgr:
            def __init__(self, initial):
                self._states = dict(initial)
                self._shutting_down = threading.Event()

            def get_session_exit_snapshot(self, sid: str):
                return self._states.get(sid, ("missing", None))

        return _FakeMgr(states)

    def test_cli_session_validation_watch_enqueue_and_status(self) -> None:
        bad = self._run_hook(
            ["wake", "--session", "not-a-session", "--message", "done", "--wait", "0"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_real1234/workspace"},
        )
        self.assertEqual(bad.returncode, 2)
        self.assertIn("invalid session id", bad.stderr)

        sid1 = "ses_0123456789abcdef"
        sid2 = "ses_fedcba9876543210"
        ok = self._run_hook(
            ["wake", "--session", sid1, f"--session={sid2}", "--message", "build done", "--wait", "0"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_real1234/workspace"},
        )
        self.assertEqual(ok.returncode, 0, msg=ok.stderr)
        self.assertIn("queued wake_on_session for sidebar.conversation.c_real1234", ok.stdout)

        watch_files = list((self.root / "hooks" / "watches").glob("*.json"))
        self.assertEqual(len(watch_files), 1)
        payload = json.loads(watch_files[0].read_text(encoding="utf-8"))
        self.assertEqual(payload["kind"], "wake_on_session")
        self.assertEqual(payload["conv_id"], "sidebar.conversation.c_real1234")
        self.assertEqual(payload["session_ids"], [sid1, sid2])
        self.assertEqual(payload["source"], "env:GEMINI_WORKSPACE_DIR")

        st = self._run_hook(["status", payload["req_id"]])
        self.assertEqual(st.returncode, 0)
        self.assertEqual(json.loads(st.stdout)["reason"], "in_watches_dir")

        # Also assert docs/config/skill no longer instruct cloud /working_dir/ ID extraction for wake.
        skill_text = (Path(__file__).resolve().parent.parent / "skills" / "gsb" / "SKILL.md").read_text(encoding="utf-8")
        self.assertNotIn("wake --conv", skill_text)
        self.assertNotIn("$(", skill_text)
        self.assertIn("wake --session", skill_text)
        self.assertIn("wake --session", config.MCP_SERVER_INSTRUCTIONS)

    def test_watcher_all_settled_aggregation_and_exit_summary(self) -> None:
        sid1 = "ses_1111111111111111"
        sid2 = "ses_2222222222222222"
        mgr = self._make_fake_manager({sid1: ("running", None), sid2: ("running", None)})
        watcher = bridge_helper.SessionWakeWatcher(mgr, tmp_root=self.root, data_dir=self.data_dir)

        r = self._run_hook(
            ["wake", "--session", sid1, "--session", sid2, "--session", sid1, "--message", "all checks done", "--wait", "0"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_agg001/workspace"},
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        req_id = json.loads(next((self.root / "hooks" / "watches").glob("*.json")).read_text(encoding="utf-8"))["req_id"]

        self.assertEqual(watcher.poll_watch_dir(), 1)
        receipt = json.loads((self.root / "hooks" / "results" / f"{req_id}.json").read_text(encoding="utf-8"))
        self.assertEqual(receipt["status"], "watching")
        self.assertEqual(receipt["reason"], "attached_to_session")
        self.assertEqual(list((self.root / "hooks" / "pending").glob("*.json")), [])

        # First session exits -> still waiting for second session.
        watcher.on_session_exit({
            "sessionId": sid1,
            "status": "exited",
            "exitCode": 0,
            "signal": None,
            "elapsedMs": 12500,
            "logFile": "/tmp/s1.log",
        })
        self.assertEqual(list((self.root / "hooks" / "pending").glob("*.json")), [])

        # Second session exits -> combined wake enqueued once into hooks/pending/.
        watcher.on_session_exit({
            "sessionId": sid2,
            "status": "exited",
            "exitCode": 1,
            "signal": None,
            "elapsedMs": 30000,
            "logFile": "/tmp/s2.log",
        })
        pending = list((self.root / "hooks" / "pending").glob("*.json"))
        self.assertEqual(len(pending), 1)
        wake = json.loads(pending[0].read_text(encoding="utf-8"))
        self.assertEqual(wake["kind"], "wake")
        self.assertEqual(wake["conv_id"], "sidebar.conversation.c_agg001")
        self.assertEqual(wake["source"], "session_watch")
        self.assertIn("all checks done", wake["message"])
        self.assertIn(f"session={sid1} status=exited exitCode=0 elapsed=12.5s log=/tmp/s1.log", wake["message"])
        self.assertIn(f"session={sid2} status=exited exitCode=1 elapsed=30.0s log=/tmp/s2.log", wake["message"])

    def test_watcher_already_exited_missing_disabled_and_shutdown_guard(self) -> None:
        sid_done = "ses_aaaaaaaaaaaaaaaa"
        sid_miss = "ses_bbbbbbbbbbbbbbbb"
        sid_run = "ses_cccccccccccccccc"
        snap_done = {
            "sessionId": sid_done,
            "status": "exited",
            "exitCode": 0,
            "signal": None,
            "elapsedMs": 4200,
            "logFile": "/tmp/done.log",
        }
        mgr = self._make_fake_manager({sid_done: ("exited", snap_done), sid_run: ("running", None)})
        watcher = bridge_helper.SessionWakeWatcher(mgr, tmp_root=self.root, data_dir=self.data_dir)
        env = {"GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_edge01/workspace"}

        # 1) Already exited -> fired_immediately (closes lost-wakeup race).
        self.assertEqual(self._run_hook(["wake", "--session", sid_done, "--message", "done", "--wait", "0"], env).returncode, 0)
        req_done = json.loads(next((self.root / "hooks" / "watches").glob("*.json")).read_text(encoding="utf-8"))["req_id"]
        watcher.poll_watch_dir()
        self.assertEqual(json.loads((self.root / "hooks" / "results" / f"{req_done}.json").read_text())["status"], "fired_immediately")
        self.assertEqual(len(list((self.root / "hooks" / "pending").glob("*.json"))), 1)

        # 2) Missing session -> failed/session_not_found.
        self.assertEqual(self._run_hook(["wake", "--session", sid_miss, "--message", "miss", "--wait", "0"], env).returncode, 0)
        req_miss = json.loads(next((self.root / "hooks" / "watches").glob("*.json")).read_text(encoding="utf-8"))["req_id"]
        watcher.poll_watch_dir()
        rec_miss = json.loads((self.root / "hooks" / "results" / f"{req_miss}.json").read_text())
        self.assertEqual(rec_miss["status"], "failed")
        self.assertEqual(rec_miss["reason"], "session_not_found")

        # 3) Shutdown suppresses spurious wake broadcasts.
        self.assertEqual(self._run_hook(["wake", "--session", sid_run, "--message", "run", "--wait", "0"], env).returncode, 0)
        watcher.poll_watch_dir()
        mgr._shutting_down.set()
        watcher.on_session_exit({"sessionId": sid_run, "status": "signaled", "exitCode": None, "signal": "SIGTERM"})
        self.assertEqual(len(list((self.root / "hooks" / "pending").glob("*.json"))), 1)
        watcher.clear_on_shutdown()
        mgr._shutting_down.clear()

        # 4) User disabled wake in hooks-config.json -> hook_disabled_by_user.
        (self.data_dir / "hooks-config.json").write_text(json.dumps({"hooks_enabled": True, "wake_enabled": False}), encoding="utf-8")
        self.assertEqual(self._run_hook(["wake", "--session", sid_run, "--message", "blocked", "--wait", "0"], env).returncode, 0)
        req_dis = json.loads(next((self.root / "hooks" / "watches").glob("*.json")).read_text(encoding="utf-8"))["req_id"]
        watcher.poll_watch_dir()
        rec_dis = json.loads((self.root / "hooks" / "results" / f"{req_dis}.json").read_text())
        self.assertEqual(rec_dis["status"], "failed")
        self.assertEqual(rec_dis["reason"], "hook_disabled_by_user")

    def test_watcher_truncates_oversized_base_message_preserving_summary(self) -> None:
        sid = "ses_dddddddddddddddd"
        mgr = self._make_fake_manager({sid: ("exited", {
            "sessionId": sid,
            "status": "exited",
            "exitCode": 2,
            "signal": None,
            "elapsedMs": 900,
            "logFile": "/tmp/big.log",
        })})
        watcher = bridge_helper.SessionWakeWatcher(mgr, tmp_root=self.root, data_dir=self.data_dir)
        env = {"GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_big01/workspace"}
        big_msg = "中文" * 2500  # 15000 UTF-8 bytes (passes CLI 15360B cap, triggers envelope trim with suffix)
        self.assertEqual(self._run_hook(["wake", "--session", sid, "--message", big_msg, "--wait", "0"], env).returncode, 0)
        watcher.poll_watch_dir()
        pending = list((self.root / "hooks" / "pending").glob("*.json"))
        self.assertEqual(len(pending), 1)
        raw = pending[0].read_bytes()
        self.assertLessEqual(len(raw), 16 * 1024 - 256)
        wake = json.loads(raw.decode("utf-8"))
        self.assertIn("中文", wake["message"])
        self.assertIn(f"session={sid} status=exited exitCode=2", wake["message"])

    def test_cli_session_survives_custom_ifs(self) -> None:
        sid1 = "ses_1234567890abcdef"
        sid2 = "ses_fedcba0987654321"
        ok = self._run_hook(
            ["wake", "--session", sid1, "--session", sid2, "--message", "ifs ok", "--wait", "0"],
            env_extra={
                "IFS": ",",
                "GEMINI_WORKSPACE_DIR": "/Users/abin/.gemini/tasks/users/user1/c_ifs01/workspace",
            },
        )
        self.assertEqual(ok.returncode, 0, msg=ok.stderr)
        payload = json.loads(next((self.root / "hooks" / "watches").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(payload["session_ids"], [sid1, sid2])


if __name__ == "__main__":
    unittest.main()
