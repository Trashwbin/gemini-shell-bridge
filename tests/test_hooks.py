from __future__ import annotations

import json
import os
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

        # Tampered permissions on pending dir -> heal returns True and restores 0700.
        os.chmod(self.tmp_root / "hooks" / "pending", 0o755)
        self.assertTrue(bridge_helper.maybe_heal_hook_script(tmp_root=self.tmp_root))
        self.assertEqual(stat.S_IMODE(os.lstat(self.tmp_root / "hooks" / "pending").st_mode), 0o700)

        # Removed script -> heal returns True and restores script.
        script.unlink()
        self.assertTrue(bridge_helper.maybe_heal_hook_script(tmp_root=self.tmp_root))
        self.assertTrue(script.is_file())

    def test_help_and_unknown_subcommand(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        res = self._run_hook(script, ["--help"])
        self.assertEqual(res.returncode, 0)
        self.assertIn("gsb-hook reattach", res.stdout)
        self.assertIn("gsb-hook wake", res.stdout)
        self.assertIn("gsb-hook status", res.stdout)

        bad = self._run_hook(script, ["nonexistent"])
        self.assertEqual(bad.returncode, 2)
        self.assertIn("unknown subcommand", bad.stderr)

    def test_reattach_enqueues_per_conv_pending_files_without_overwrite(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)

        r1 = self._run_hook(
            script,
            ["reattach", "--no-wait"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/working_dir/c_alpha111"},
        )
        self.assertEqual(r1.returncode, 0, msg=r1.stderr)
        self.assertIn("queued compaction_reattach for sidebar.conversation.c_alpha111", r1.stdout)

        r2 = self._run_hook(
            script,
            ["reattach", "sidebar.conversation.c_beta222", "--no-wait"],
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

    def test_reattach_rejects_missing_or_invalid_conv(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        r_missing = self._run_hook(script, ["reattach", "--no-wait"])
        self.assertEqual(r_missing.returncode, 1)
        self.assertIn("refusing to guess", r_missing.stderr)

        r_bad = self._run_hook(script, ["reattach", "not_a_conv", "--no-wait"])
        self.assertEqual(r_bad.returncode, 1)
        self.assertIn("must start with c_", r_bad.stderr)

    def test_reattach_wait_receipt_states(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        pending_dir = self.tmp_root / "hooks" / "pending"
        results_dir = self.tmp_root / "hooks" / "results"

        def _simulate_bus(status: str, reason: str) -> None:
            deadline = time.time() + 5.0
            while time.time() < deadline:
                files = list(pending_dir.glob("*.json"))
                if files:
                    data = json.loads(files[0].read_text(encoding="utf-8"))
                    files[0].unlink()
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

        # queued -> exit 0
        t = threading.Thread(target=_simulate_bus, args=("queued", "waiting_for_turn_idle"), daemon=True)
        t.start()
        res_ok = self._run_hook(script, ["reattach", "c_waitok1", "--wait", "3"])
        t.join(timeout=2)
        self.assertEqual(res_ok.returncode, 0, msg=res_ok.stderr)
        self.assertIn('"status": "queued"', res_ok.stdout)

        # failed -> exit 1
        t2 = threading.Thread(target=_simulate_bus, args=("failed", "circuit_open"), daemon=True)
        t2.start()
        res_fail = self._run_hook(script, ["reattach", "c_waitfail1", "--wait", "3"])
        t2.join(timeout=2)
        self.assertEqual(res_fail.returncode, 1)
        self.assertIn('"status": "failed"', res_fail.stdout)

        # timeout unconsumed -> exit 1
        res_timeout = self._run_hook(script, ["reattach", "c_waittimeout1", "--wait", "1"])
        self.assertEqual(res_timeout.returncode, 1)
        self.assertIn("timeout_unconsumed", res_timeout.stderr)

    def test_wake_json_escaping_mentions_and_meta(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        # wake must NOT guess conv_id from GEMINI_WORKSPACE_DIR
        r_no_conv = self._run_hook(
            script,
            ["wake", "--message", "hello", "--no-wait"],
            env_extra={"GEMINI_WORKSPACE_DIR": "/working_dir/c_shouldnotguess"},
        )
        self.assertEqual(r_no_conv.returncode, 1)

        tricky_msg = 'Line 1 with "quotes" and \\backslash\\ and\ttab\n\nLine 3 after blank line'
        r_wake = self._run_hook(
            script,
            [
                "wake",
                "--conv", "c_parent99",
                "--kind", "gsb_task_done",
                "--source", "gsb-agent",
                "--message", tricky_msg,
                "--mentions", "Gemini Shell Bridge, Keenable Web Search",
                "--task-id", "task_001",
                "--role", "reviewer",
                "--result-path", "/tmp/out/result.md",
                "--turn", "2",
                "--wake-group", "pr-batch",
                "--task-status", "completed",
                "--task-outcome", "ok",
                "--batch-window", "0",
                "--ttl", "180",
                "--no-bg-switch",
                "--no-wait",
            ],
        )
        self.assertEqual(r_wake.returncode, 0, msg=r_wake.stderr)
        pending_files = list((self.tmp_root / "hooks" / "pending").glob("*.json"))
        self.assertEqual(len(pending_files), 1)
        env_obj = json.loads(pending_files[0].read_text(encoding="utf-8"))
        self.assertEqual(env_obj["schema_version"], 1)
        self.assertEqual(env_obj["kind"], "gsb_task_done")
        self.assertEqual(env_obj["source"], "gsb-agent")
        self.assertEqual(env_obj["conv_id"], "sidebar.conversation.c_parent99")
        self.assertEqual(env_obj["ttl_seconds"], 180)
        self.assertEqual(env_obj["message"], tricky_msg)
        self.assertEqual(env_obj["delivery"]["ensure_mcp_mentions"], ["Gemini Shell Bridge", "Keenable Web Search"])
        self.assertFalse(env_obj["delivery"]["allow_background_switch"])
        self.assertFalse(env_obj["delivery"]["fallback_prefill"])
        self.assertEqual(env_obj["delivery"]["batch_window_seconds"], 0)
        self.assertEqual(env_obj["meta"]["task_id"], "task_001")
        self.assertEqual(env_obj["meta"]["role"], "reviewer")
        self.assertEqual(env_obj["meta"]["result_path"], "/tmp/out/result.md")
        self.assertEqual(env_obj["meta"]["turn"], 2)
        self.assertEqual(env_obj["meta"]["wake_group"], "pr-batch")
        self.assertEqual(env_obj["meta"]["task_status"], "completed")
        self.assertEqual(env_obj["meta"]["task_outcome"], "ok")

        # --batch-window > 30 clamps to 30; non-numeric --batch-window and --turn fail fast with rc=2
        r_clamp_bw = self._run_hook(
            script,
            ["wake", "--conv", "c_clamp99", "--message", "hi", "--batch-window", "31", "--no-wait"],
        )
        self.assertEqual(r_clamp_bw.returncode, 0, msg=r_clamp_bw.stderr)
        clamp_files = [
            p for p in (self.tmp_root / "hooks" / "pending").glob("*.json")
            if "c_clamp99" in p.name
        ]
        self.assertEqual(len(clamp_files), 1)
        clamp_obj = json.loads(clamp_files[0].read_text(encoding="utf-8"))
        self.assertEqual(clamp_obj["delivery"]["batch_window_seconds"], 30)

        r_bad_bw = self._run_hook(
            script,
            ["wake", "--conv", "c_parent99", "--message", "hi", "--batch-window", "nope", "--no-wait"],
        )
        self.assertEqual(r_bad_bw.returncode, 2)
        r_bad_turn = self._run_hook(
            script,
            ["wake", "--conv", "c_parent99", "--message", "hi", "--turn", "abc", "--no-wait"],
        )
        self.assertEqual(r_bad_turn.returncode, 2)

    def test_status_subcommand(self) -> None:
        script = bridge_helper.ensure_hook_script(tmp_root=self.tmp_root)
        r_enq = self._run_hook(script, ["reattach", "c_status01", "--no-wait"])
        self.assertEqual(r_enq.returncode, 0)
        pending_files = list((self.tmp_root / "hooks" / "pending").glob("*.json"))
        req_id = json.loads(pending_files[0].read_text(encoding="utf-8"))["req_id"]

        # Pending state
        r_pend = self._run_hook(script, ["status", req_id])
        self.assertEqual(r_pend.returncode, 0)
        self.assertEqual(json.loads(r_pend.stdout)["status"], "pending")

        # Receipt state
        pending_files[0].unlink()
        (self.tmp_root / "hooks" / "results" / f"{req_id}.json").write_text(
            json.dumps({"req_id": req_id, "status": "sent", "reason": "active_window"}),
            encoding="utf-8",
        )
        r_done = self._run_hook(script, ["status", req_id])
        self.assertEqual(r_done.returncode, 0)
        self.assertEqual(json.loads(r_done.stdout)["status"], "sent")

        # Not found
        r_nf = self._run_hook(script, ["status", "99999-0"])
        self.assertEqual(r_nf.returncode, 1)
        self.assertEqual(json.loads(r_nf.stdout)["status"], "not_found")

    def test_swift_and_skill_architecture_contracts(self) -> None:
        repo = Path(__file__).resolve().parent.parent
        sources = repo / "app" / "Sources"

        # Legacy CompactionReattachManager must be deleted (zero compat).
        self.assertFalse((sources / "CompactionReattachManager.swift").exists())

        dispatcher_src = (sources / "SafeTurnDispatcher.swift").read_text(encoding="utf-8")
        bus_src = (sources / "HookEventBus.swift").read_text(encoding="utf-8")
        hook_src = (sources / "CompactionReattachHook.swift").read_text(encoding="utf-8")
        wakeup_src = (sources / "AgentWakeupHook.swift").read_text(encoding="utf-8")
        approver_src = (sources / "ApproverEngine.swift").read_text(encoding="utf-8")
        skill_src = (repo / "skills" / "gemini-shell-bridge" / "SKILL.md").read_text(encoding="utf-8")
        agent_skill_src = (repo / "skills" / "gsb-agent" / "SKILL.md").read_text(encoding="utf-8")

        # SafeTurnDispatcher invariants
        self.assertIn("UiAutomationLock.shared.acquire", dispatcher_src)
        self.assertIn("notifyQueuedTerminalFailure", dispatcher_src)
        self.assertIn("applyFallbackPrefillIfNeeded", dispatcher_src)

        # HookEventBus invariants: per-conv isolation + batching/dedup + capacity eviction + zero global timestamp file
        self.assertIn("recordConversationTurnCompleted", bus_src)
        self.assertIn("recordConversationTurnStarted", bus_src)
        self.assertIn("PendingAgentWakeBatch", bus_src)
        self.assertIn("seenAgentWakeKeys", bus_src)
        self.assertIn("batch_window_seconds", bus_src)
        self.assertIn("evicted_queue_capacity", bus_src)
        self.assertIn("superseded_by_newer", bus_src)
        self.assertNotIn("/last_mcp_call.json", bus_src)
        self.assertNotIn("/reattach.json", bus_src)

        # Hook plugins
        self.assertIn('static let kind = "compaction_reattach"', hook_src)
        self.assertIn('static let kind = "gsb_task_done"', wakeup_src)
        self.assertIn("buildCombinedMessage", wakeup_src)
        self.assertIn("buildDelivery", wakeup_src)

        # ApproverEngine wiring
        self.assertIn("HookEventBus.shared.pollAndHandleIfNeeded", approver_src)
        self.assertIn("HookEventBus.shared.recordConversationTurnCompleted", approver_src)
        self.assertIn("HookEventBus.shared.recordConversationTurnStarted", approver_src)
        self.assertIn("SafeTurnDispatcher.shared.applyFallbackPrefillIfNeeded", approver_src)
        self.assertNotIn("CompactionReattachManager", approver_src)

        # Config exports
        self.assertEqual(config.HOOK_SCRIPT_PATH.name, "gsb-hook")
        self.assertEqual(config.HOOKS_PENDING_DIR.name, "pending")
        self.assertEqual(config.HOOKS_RESULTS_DIR.name, "results")

        # Skill doc hygiene
        self.assertIn("/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach", skill_src)
        self.assertNotIn("gsb-reattach", skill_src)
        self.assertNotIn("$(", skill_src)
        self.assertIn("parent_conv_id", agent_skill_src)
        self.assertIn("wake_group", agent_skill_src)
        self.assertNotIn("$(", agent_skill_src)


if __name__ == "__main__":
    unittest.main()
