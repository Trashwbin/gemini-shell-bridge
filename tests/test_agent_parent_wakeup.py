from __future__ import annotations

import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from src import agent_mcp, agent_runner, bridge_helper, cli, config


class TestAgentParentWakeup(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="gsb-parent-wake-")
        self.root = Path(self._tmp.name)
        self.data_dir = self.root / "data"
        self.tasks_root = self.root / "tasks"
        self.workspace = self.root / "workspace"
        self.hook_tmp = self.root / "tmp_hook"
        for d in (self.data_dir, self.tasks_root, self.workspace, self.hook_tmp):
            d.mkdir(parents=True, exist_ok=True)
        os.chmod(self.hook_tmp, 0o700)

        self.hook_script = bridge_helper.ensure_hook_script(tmp_root=self.hook_tmp)

        self._patches = [
            mock.patch.object(config, "DATA_DIR", self.data_dir),
            mock.patch.object(config, "AGENT_TASKS_FILE", self.data_dir / "agent-tasks.json"),
            mock.patch.object(config, "AGENT_CONFIG_FILE", self.data_dir / "agent-config.json"),
            mock.patch.object(config, "AGENT_TASKS_ROOT", self.tasks_root),
            mock.patch.object(config, "HOOK_SCRIPT_PATH", self.hook_script),
        ]
        for p in self._patches:
            p.start()

    def tearDown(self) -> None:
        for p in reversed(self._patches):
            p.stop()
        self._tmp.cleanup()

    def _pending_envelopes(self) -> list[dict]:
        files = sorted((self.hook_tmp / "hooks" / "pending").glob("*.json"))
        return [json.loads(f.read_text(encoding="utf-8")) for f in files]

    def test_normalization_and_validation(self) -> None:
        self.assertEqual(agent_runner.normalize_parent_conv_id(None), "")
        self.assertEqual(agent_runner.normalize_parent_conv_id("  "), "")
        self.assertEqual(
            agent_runner.normalize_parent_conv_id("c_abc123"),
            "sidebar.conversation.c_abc123",
        )
        self.assertEqual(
            agent_runner.normalize_parent_conv_id("sidebar.conversation.c_xyz-99"),
            "sidebar.conversation.c_xyz-99",
        )
        with self.assertRaises(ValueError):
            agent_runner.normalize_parent_conv_id("bad_id")
        with self.assertRaises(ValueError):
            agent_runner.normalize_parent_conv_id("c_has spaces")

        self.assertEqual(agent_runner.normalize_wake_group(None), "")
        self.assertEqual(agent_runner.normalize_wake_group("pr-review_1.2"), "pr-review_1.2")
        with self.assertRaises(ValueError):
            agent_runner.normalize_wake_group("bad group!")

    def test_spawn_parent_conv_defaults_and_self_wake_block(self) -> None:
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": True, "conv_id": "sidebar.conversation.c_child1", "title": "Child 1"},
        ):
            res = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="do work",
                role="Worker",
                parent_conv_id="c_parent1",
                start_monitor=False,
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["parent_conv_id"], "sidebar.conversation.c_parent1")
            self.assertTrue(res["wake_parent"])

        # Explicit wake_parent=True without parent_conv_id fails
        with self.assertRaises(ValueError):
            agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="do work",
                wake_parent=True,
                start_monitor=False,
            )

        # wake_group without wake_parent fails
        with self.assertRaises(ValueError):
            agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="do work",
                parent_conv_id="c_parent1",
                wake_parent=False,
                wake_group="grp1",
                start_monitor=False,
            )

        # Self-wake block: parent_conv_id == conv_id
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": True, "conv_id": "sidebar.conversation.c_same99", "title": "Same"},
        ):
            res_self = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="self loop test",
                parent_conv_id="c_same99",
                start_monitor=False,
            )
            self.assertTrue(res_self["ok"])
            self.assertFalse(res_self["wake_parent"])
            self.assertEqual(res_self.get("parent_wake_blocked_reason"), "self_wake_blocked")

    def test_single_task_wake_including_after_done_cleaned_and_turn_dedup(self) -> None:
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": True, "conv_id": "sidebar.conversation.c_child_ad", "title": "Child AD"},
        ):
            res = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="review code",
                role="Reviewer",
                cleanup="after_done",
                parent_conv_id="c_parent_ad",
                start_monitor=False,
            )
        tid = res["task_id"]
        meta_path = self.tasks_root / tid / "meta.json"

        # L1 after_done deletion turns ledger status into "cleaned" before wake runs.
        with mock.patch.object(
            agent_runner,
            "_delete_conversation_via_ax",
            return_value={"ok": True, "status": "deleted"},
        ):
            agent_runner._finalize_monitor_terminal(
                task_id=tid,
                conv_id="sidebar.conversation.c_child_ad",
                meta_path=meta_path,
                on_done_cmd="",
                status="completed",
                outcome="ok",
                started=True,
            )

        # Ledger status is "cleaned", yet parent wakeup MUST still have fired with task_status="completed".
        task = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(task["status"], "cleaned")
        self.assertEqual(task["terminal_status"], "completed")
        self.assertEqual(task["parent_wake_turn"], 1)

        envs = self._pending_envelopes()
        self.assertEqual(len(envs), 1)
        env = envs[0]
        self.assertEqual(env["kind"], "gsb_task_done")
        self.assertEqual(env["conv_id"], "sidebar.conversation.c_parent_ad")
        self.assertEqual(env["meta"]["task_id"], tid)
        self.assertEqual(env["meta"]["role"], "Reviewer")
        self.assertEqual(env["meta"]["turn"], 1)
        self.assertEqual(env["meta"]["task_status"], "completed")
        self.assertEqual(env["meta"]["task_outcome"], "ok")
        self.assertTrue(env["delivery"]["fallback_prefill"])
        self.assertIn(config.SERVER_NAME, env["delivery"]["ensure_mcp_mentions"])

        # Calling _maybe_wake_parent again for the same turn is a no-op (per-turn dedup).
        dup = agent_runner._maybe_wake_parent(task_id=tid, terminal_status="completed")
        self.assertEqual(dup, {"ok": True, "skipped": "already_woken"})
        self.assertEqual(len(self._pending_envelopes()), 1)

    def test_failed_and_timed_out_wake_but_cancelled_does_not(self) -> None:
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            side_effect=[
                {"ok": True, "conv_id": "sidebar.conversation.c_c1", "title": "C1"},
                {"ok": True, "conv_id": "sidebar.conversation.c_c2", "title": "C2"},
                {"ok": True, "conv_id": "sidebar.conversation.c_c3", "title": "C3"},
            ],
        ):
            r_fail = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="p1",
                parent_conv_id="c_par1",
                start_monitor=False,
            )
            r_to = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="p2",
                parent_conv_id="c_par1",
                start_monitor=False,
            )
            r_cancel = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="p3",
                parent_conv_id="c_par1",
                start_monitor=False,
            )

        agent_runner._finalize_monitor_terminal(
            task_id=r_fail["task_id"],
            conv_id="sidebar.conversation.c_c1",
            meta_path=self.tasks_root / r_fail["task_id"] / "meta.json",
            on_done_cmd="",
            status="failed",
            outcome="blocked",
            error="boom",
        )
        agent_runner._finalize_monitor_terminal(
            task_id=r_to["task_id"],
            conv_id="sidebar.conversation.c_c2",
            meta_path=self.tasks_root / r_to["task_id"] / "meta.json",
            on_done_cmd="",
            status="timed_out",
            outcome="blocked",
            error="timeout",
        )
        agent_runner._finalize_monitor_terminal(
            task_id=r_cancel["task_id"],
            conv_id="sidebar.conversation.c_c3",
            meta_path=self.tasks_root / r_cancel["task_id"] / "meta.json",
            on_done_cmd="",
            status="cancelled",
        )

        envs = self._pending_envelopes()
        self.assertEqual(len(envs), 2)
        statuses = {e["meta"]["task_id"]: e["meta"]["task_status"] for e in envs}
        self.assertEqual(statuses, {r_fail["task_id"]: "failed", r_to["task_id"]: "timed_out"})

    def test_send_followup_inherits_parent_and_wakes_turn_2(self) -> None:
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": True, "conv_id": "sidebar.conversation.c_iter1", "title": "Iter 1"},
        ):
            r1 = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="turn 1",
                parent_conv_id="c_par_iter",
                start_monitor=False,
            )
        tid = r1["task_id"]
        meta_path = self.tasks_root / tid / "meta.json"
        agent_runner._finalize_monitor_terminal(
            task_id=tid,
            conv_id="sidebar.conversation.c_iter1",
            meta_path=meta_path,
            on_done_cmd="",
            status="completed",
            outcome="ok",
        )
        self.assertEqual(len(self._pending_envelopes()), 1)

        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": True, "conv_id": "sidebar.conversation.c_iter1"},
        ):
            r2 = agent_runner.send_followup(
                task_id=tid,
                message="turn 2 follow-up",
                start_monitor=False,
            )
        self.assertTrue(r2["ok"])
        self.assertEqual(r2["turn"], 2)
        self.assertEqual(r2["parent_conv_id"], "sidebar.conversation.c_par_iter")
        self.assertTrue(r2["wake_parent"])

        agent_runner._finalize_monitor_terminal(
            task_id=tid,
            conv_id="sidebar.conversation.c_iter1",
            meta_path=meta_path,
            on_done_cmd="",
            status="completed",
            outcome="ok",
        )
        envs = self._pending_envelopes()
        self.assertEqual(len(envs), 2)
        self.assertEqual(sorted(e["meta"]["turn"] for e in envs), [1, 2])

    def test_wake_group_atomic_barrier_combines_once_with_batch_window_zero(self) -> None:
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            side_effect=[
                {"ok": True, "conv_id": "sidebar.conversation.c_g1", "title": "G1"},
                {"ok": True, "conv_id": "sidebar.conversation.c_g2", "title": "G2"},
            ],
        ):
            r1 = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="slice 1",
                role="Backend",
                cleanup="after_done",
                parent_conv_id="c_par_grp",
                wake_group="review-batch",
                start_monitor=False,
            )
            r2 = agent_runner.spawn_task(
                workspace_dir=str(self.workspace),
                prompt="slice 2",
                role="Frontend",
                cleanup="ttl:30m",
                parent_conv_id="c_par_grp",
                wake_group="review-batch",
                start_monitor=False,
            )

        # Task 1 finishes first (and gets L1 cleaned), Task 2 still running -> barrier holds!
        with mock.patch.object(
            agent_runner,
            "_delete_conversation_via_ax",
            return_value={"ok": True, "status": "deleted"},
        ):
            agent_runner._finalize_monitor_terminal(
                task_id=r1["task_id"],
                conv_id="sidebar.conversation.c_g1",
                meta_path=self.tasks_root / r1["task_id"] / "meta.json",
                on_done_cmd="",
                status="completed",
                outcome="ok",
            )
        self.assertEqual(len(self._pending_envelopes()), 0)

        # Task 2 finishes -> barrier releases ONCE with batch_window_seconds=0 and both tasks listed!
        agent_runner._finalize_monitor_terminal(
            task_id=r2["task_id"],
            conv_id="sidebar.conversation.c_g2",
            meta_path=self.tasks_root / r2["task_id"] / "meta.json",
            on_done_cmd="",
            status="completed",
            outcome="ok",
        )
        envs = self._pending_envelopes()
        self.assertEqual(len(envs), 1)
        env = envs[0]
        self.assertEqual(env["conv_id"], "sidebar.conversation.c_par_grp")
        self.assertEqual(env["meta"]["wake_group"], "review-batch")
        self.assertEqual(env["delivery"]["batch_window_seconds"], 0)
        self.assertIn(r1["task_id"], env["message"])
        self.assertIn(r2["task_id"], env["message"])
        self.assertIn("Backend", env["message"])
        self.assertIn("Frontend", env["message"])
        self.assertIn("completed/ok", env["message"])
        self.assertNotIn("cleaned", env["message"])

        # Both tasks are now marked woken for turn 1.
        tasks = agent_runner.load_ledger()["tasks"]
        self.assertEqual(tasks[r1["task_id"]]["parent_wake_turn"], 1)
        self.assertEqual(tasks[r2["task_id"]]["parent_wake_turn"], 1)

    def test_mcp_and_cli_expose_parent_wake_parameters(self) -> None:
        tools = {t["name"]: t for t in agent_mcp.get_agent_tools()}
        for tname in ("spawn", "send"):
            props = tools[tname]["inputSchema"]["properties"]
            self.assertIn("parent_conv_id", props)
            self.assertIn("wake_parent", props)
            self.assertIn("wake_group", props)

        parser = cli.build_parser()
        args_run = parser.parse_args(
            ["agent", "run", "hello", "--parent-conv", "c_cli1", "--no-wake-parent", "--wake-group", "grpA"]
        )
        self.assertEqual(args_run.parent_conv_id, "c_cli1")
        self.assertFalse(args_run.wake_parent)
        self.assertEqual(args_run.wake_group, "grpA")

        args_send = parser.parse_args(
            ["agent", "send", "tid1", "follow", "--parent-conv", "c_cli2", "--wake-parent"]
        )
        self.assertEqual(args_send.parent_conv_id, "c_cli2")
        self.assertTrue(args_send.wake_parent)


if __name__ == "__main__":
    unittest.main()
