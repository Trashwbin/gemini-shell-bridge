#!/usr/bin/env python3
"""Unit tests for gsb agent orchestration, 3-layer cleanup, stdio MCP server, setup, and remote approval hints."""
from __future__ import annotations

import io
import json
import os
import stat
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

from src import agent_mcp, agent_runner, bridge_http, cli, config  # noqa: E402


class _IsolatedAgentEnvMixin:
    def enter_isolated_env(self) -> Path:
        self._td = tempfile.TemporaryDirectory()
        root = Path(self._td.name)
        data_dir = root / "data"
        tasks_dir = root / "tasks"
        data_dir.mkdir(parents=True, exist_ok=True)
        tasks_dir.mkdir(parents=True, exist_ok=True)
        self._patches = [
            mock.patch.object(config, "DATA_DIR", data_dir),
            mock.patch.object(config, "AGENT_TASKS_FILE", data_dir / "agent-tasks.json"),
            mock.patch.object(config, "AGENT_CONFIG_FILE", data_dir / "agent-config.json"),
            mock.patch.object(config, "REMOTE_APPROVAL_HINT_FILE", data_dir / "remote-approval-hint"),
            mock.patch.object(config, "AGENT_TASKS_ROOT", tasks_dir),
        ]
        for p in self._patches:
            p.start()
        return root

    def leave_isolated_env(self) -> None:
        for p in reversed(getattr(self, "_patches", [])):
            p.stop()
        if hasattr(self, "_td"):
            self._td.cleanup()


class TestCleanupPoliciesAndSentinel(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_cleanup_policy_normalization(self) -> None:
        self.assertEqual(agent_runner.normalize_cleanup_policy("auto"), ("ttl:30m", 1800))
        self.assertEqual(agent_runner.normalize_cleanup_policy(None, default_policy="after_done"), ("after_done", 0))
        self.assertEqual(agent_runner.normalize_cleanup_policy("after_done"), ("after_done", 0))
        self.assertEqual(agent_runner.normalize_cleanup_policy("keep"), ("keep", None))
        self.assertEqual(agent_runner.normalize_cleanup_policy("ttl:2h"), ("ttl:2h", 7200))
        self.assertEqual(agent_runner.normalize_cleanup_policy("ttl:45s"), ("ttl:45s", 45))
        with self.assertRaises(ValueError):
            agent_runner.normalize_cleanup_policy("ttl:0m")
        with self.assertRaises(ValueError):
            agent_runner.normalize_cleanup_policy("invalid")

    def test_result_sentinel_and_truncation(self) -> None:
        p = self.root / "result.md"
        p.write_text("status: ok\nworking in progress...", encoding="utf-8")
        self.assertFalse(agent_runner.parse_result_file(p)["ready"])

        p.write_text("status: partial\n\n# Summary\nFound 2 issues.\n\nDONE\n\n", encoding="utf-8")
        parsed = agent_runner.parse_result_file(p)
        self.assertTrue(parsed["ready"])
        self.assertEqual(parsed["outcome"], "partial")
        self.assertIn("Found 2 issues.", parsed["body"])
        self.assertFalse(parsed["body"].endswith("DONE"))

        small = agent_runner.format_result_for_delivery(p)
        self.assertFalse(small["truncated"])
        self.assertEqual(small["outcome"], "partial")

        big = self.root / "big.md"
        big_body = "status: ok\n" + ("A" * (30 * 1024)) + "\nDONE\n"
        big.write_text(big_body, encoding="utf-8")
        delivered = agent_runner.format_result_for_delivery(big)
        self.assertTrue(delivered["truncated"])
        self.assertGreater(delivered["result_bytes"], agent_runner.INLINE_RESULT_MAX_BYTES)
        self.assertIn(str(big), delivered["result"])

    def test_concurrent_ledger_mutations_do_not_drop_entries(self) -> None:
        errors: list[Exception] = []

        def worker(idx: int) -> None:
            try:
                agent_runner.mutate_ledger(lambda tasks: tasks.__setitem__(f"t-{idx}", {"task_id": f"t-{idx}"}))
            except Exception as exc:
                errors.append(exc)

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(16)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(errors, [])
        ledger = agent_runner.load_ledger()
        self.assertEqual(len(ledger["tasks"]), 16)
        mode = stat.S_IMODE(config.AGENT_TASKS_FILE.stat().st_mode)
        self.assertEqual(mode, 0o600)


class TestSubagentLifecycleAndCleanup(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.ws = self.root / "workspace"
        self.ws.mkdir()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_spawn_send_status_close_flow(self) -> None:
        ax_calls: list[tuple[str, list[str]]] = []

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            ax_calls.append((subcmd, list(extra_args)))
            if subcmd == "agent-dispatch":
                return {
                    "ok": True,
                    "conv_id": "sidebar.conversation.c_111122223333",
                    "title": "Code review task",
                    "injected_mcps": ["Gemini Shell Bridge"],
                    "model_note": "",
                    "message": "dispatched",
                }
            if subcmd == "agent-send":
                return {"ok": True, "conv_id": "sidebar.conversation.c_111122223333", "status": "sent", "message": "sent"}
            if subcmd == "agent-stop":
                return {"ok": True, "conv_id": "sidebar.conversation.c_111122223333", "status": "idle", "message": "idle"}
            if subcmd == "agent-delete":
                return {"ok": True, "conv_id": "sidebar.conversation.c_111122223333", "status": "deleted", "message": "deleted"}
            return {"ok": False, "status": "error", "message": f"unexpected {subcmd}"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax):
            res = agent_runner.spawn_task(
                workspace_dir=str(self.ws),
                prompt="Review src/cli.py",
                role="代码审查",
                cleanup="ttl:30m",
                start_monitor=False,
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["status"], "running")
            self.assertEqual(res["conv_id"], "sidebar.conversation.c_111122223333")
            tid = res["task_id"]
            rpath = Path(res["result_path"])
            self.assertNotIn(" ", str(rpath))

            # Write DONE result and verify instant status finalization + inline delivery.
            rpath.write_text("status: ok\nAll clean.\nDONE\n", encoding="utf-8")
            st = agent_runner.get_status(task_id=tid)
            self.assertTrue(st["ok"])
            self.assertEqual(st["status"], "completed")
            self.assertEqual(st["outcome"], "ok")
            self.assertIn("All clean.", st["result"])

            # Send follow-up: archives turn 1 result and resets to running.
            fu = agent_runner.send_followup(task_id=tid, message="Check edge cases too", start_monitor=False)
            self.assertTrue(fu["ok"])
            self.assertEqual(fu["status"], "running")
            self.assertEqual(fu["turn"], 2)
            self.assertTrue((rpath.parent / "result.turn-1.md").is_file())
            self.assertFalse(rpath.exists())

            # Close explicitly deletes conversation while preserving task files by default.
            closed = agent_runner.close_task(task_id=tid, purge_files=False)
            self.assertTrue(closed["ok"])
            self.assertEqual(closed["delete_status"], "deleted")
            self.assertTrue((rpath.parent / "result.turn-1.md").is_file())

            # Follow-up on cleaned task must fail gracefully.
            fu_after = agent_runner.send_followup(task_id=tid, message="One more?", start_monitor=False)
            self.assertFalse(fu_after["ok"])
            self.assertEqual(fu_after["status"], "cleaned")

    def test_cleanup_respects_keep_ttl_and_skipped_selected(self) -> None:
        now = time.time()

        def seed(tasks: dict) -> None:
            tasks["t_expired"] = {
                "task_id": "t_expired",
                "conv_id": "sidebar.conversation.c_exp",
                "status": "completed",
                "cleanup_policy": "ttl:30m",
                "created_at": now - 4000,
                "finished_at": now - 3600,
                "last_active_at": now - 3600,
                "delete_after": now - 10,
                "cleaned_at": None,
                "result_path": str(config.AGENT_TASKS_ROOT / "t_expired" / "result.md"),
            }
            tasks["t_keep"] = {
                "task_id": "t_keep",
                "conv_id": "sidebar.conversation.c_keep",
                "status": "completed",
                "cleanup_policy": "keep",
                "created_at": now - 4000,
                "finished_at": now - 3600,
                "last_active_at": now - 3600,
                "delete_after": None,
                "cleaned_at": None,
                "result_path": str(config.AGENT_TASKS_ROOT / "t_keep" / "result.md"),
            }
            tasks["t_selected"] = {
                "task_id": "t_selected",
                "conv_id": "sidebar.conversation.c_sel",
                "status": "completed",
                "cleanup_policy": "ttl:1m",
                "created_at": now - 500,
                "finished_at": now - 400,
                "last_active_at": now - 400,
                "delete_after": now - 10,
                "cleaned_at": None,
                "result_path": str(config.AGENT_TASKS_ROOT / "t_selected" / "result.md"),
            }

        agent_runner.mutate_ledger(seed)

        def fake_del(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            cid = extra_args[extra_args.index("--conv-id") + 1]
            if cid == "sidebar.conversation.c_sel":
                return {"ok": False, "conv_id": cid, "status": "skipped_selected", "message": "selected"}
            return {"ok": True, "conv_id": cid, "status": "deleted", "message": "deleted"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_del):
            out = agent_runner.cleanup_tasks(all_done=False)

        self.assertEqual(out["checked"], 2)  # t_keep excluded
        self.assertEqual(out["cleaned_count"], 1)
        self.assertEqual(out["scheduled_count"], 1)
        self.assertEqual(out["skipped_count"], 0)
        ledger = agent_runner.load_ledger()["tasks"]
        self.assertEqual(ledger["t_expired"]["status"], "cleaned")
        self.assertEqual(ledger["t_keep"]["status"], "completed")
        self.assertIsNone(ledger["t_selected"]["cleaned_at"])


class TestAgentMcpAndSetup(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.ws = self.root / "ws"
        self.ws.mkdir()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_mcp_protocol_async_spawn_and_terminal_notification(self) -> None:
        buf = io.StringIO()
        server = agent_mcp.AgentMcpServer(stdout_stream=buf, watcher_interval=0.05)

        init_reply = server.handle_message(
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}
        )
        assert init_reply is not None
        self.assertEqual(init_reply["result"]["serverInfo"]["name"], "gsb-agent")

        list_reply = server.handle_message({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        assert list_reply is not None
        tool_names = [t["name"] for t in list_reply["result"]["tools"]]
        self.assertEqual(tool_names, ["spawn", "send", "status", "close", "cleanup"])

        fake_dispatch = {
            "ok": True,
            "conv_id": "sidebar.conversation.c_mcp1",
            "title": "MCP test",
            "injected_mcps": ["Gemini Shell Bridge"],
            "model_note": "",
            "message": "dispatched",
        }
        server.start_watcher()
        try:
            with mock.patch.object(agent_runner, "invoke_app_subcommand", return_value=fake_dispatch), \
                 mock.patch.object(agent_runner, "_spawn_monitor_process", return_value=None):
                call_reply = server.handle_message(
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "tools/call",
                        "params": {
                            "name": "spawn",
                            "arguments": {"dir": str(self.ws), "prompt": "Say hi", "cleanup": "after_done"},
                        },
                    }
                )
            assert call_reply is not None
            self.assertFalse(call_reply["result"]["isError"])
            payload = json.loads(call_reply["result"]["content"][0]["text"])
            self.assertEqual(payload["status"], "running")
            tid = payload["task_id"]

            # Simulate monitor finishing the task -> watcher emits notifications/message.
            agent_runner._finalize_task_completed(tid, "ok")
            deadline = time.monotonic() + 1.5
            while time.monotonic() < deadline and "notifications/message" not in buf.getvalue():
                time.sleep(0.05)

            lines = [json.loads(ln) for ln in buf.getvalue().splitlines() if ln.strip()]
            notifs = [m for m in lines if m.get("method") == "notifications/message"]
            self.assertEqual(len(notifs), 1)
            self.assertEqual(notifs[0]["params"]["data"]["task_id"], tid)
            self.assertEqual(notifs[0]["params"]["data"]["status"], "completed")
        finally:
            server.stop_watcher()

    def test_setup_harnesses_install_idempotent_remove_and_corrupt_json_guard(self) -> None:
        fake_home = self.root / "home"
        (fake_home / ".gemini" / "antigravity").mkdir(parents=True)
        (fake_home / ".gemini" / "antigravity" / "mcp_config.json").write_text("", encoding="utf-8")
        (fake_home / ".claude").mkdir(parents=True)
        (fake_home / ".claude.json").write_text('{"mcpServers": {"existing": {"command": "x"}}}', encoding="utf-8")
        (fake_home / ".codex").mkdir(parents=True)
        (fake_home / ".codex" / "config.toml").write_text('model = "gpt-5"\n', encoding="utf-8")
        (fake_home / ".cursor").mkdir(parents=True)
        (fake_home / ".cursor" / "mcp.json").write_text("{broken json", encoding="utf-8")

        res = agent_runner.setup_harnesses(
            clients=["antigravity", "claude", "codex", "cursor"],
            remove=False,
            home_dir=fake_home,
            gsb_command="/Users/test/.local/bin/gsb",
        )
        self.assertFalse(res["ok"])  # cursor failed safely due to corrupt JSON
        self.assertTrue(res["clients"]["antigravity"]["ok"])
        self.assertTrue(res["clients"]["claude"]["ok"])
        self.assertTrue(res["clients"]["codex"]["ok"])
        self.assertFalse(res["clients"]["cursor"]["ok"])
        # Corrupt JSON file must remain untouched.
        self.assertEqual((fake_home / ".cursor" / "mcp.json").read_text(encoding="utf-8"), "{broken json")

        # Existing Claude MCP server preserved alongside gsb-agent.
        claude_cfg = json.loads((fake_home / ".claude.json").read_text(encoding="utf-8"))
        self.assertIn("existing", claude_cfg["mcpServers"])
        self.assertEqual(claude_cfg["mcpServers"]["gsb-agent"]["args"], ["agent", "mcp"])

        # Codex TOML updated cleanly and idempotently.
        codex_toml = (fake_home / ".codex" / "config.toml").read_text(encoding="utf-8")
        self.assertIn('[mcp_servers."gsb-agent"]', codex_toml)
        self.assertIn('model = "gpt-5"', codex_toml)
        self.assertTrue((fake_home / ".agents" / "skills" / "gsb-agent" / "SKILL.md").is_file())

        # Remove cleanly restores configs without touching unrelated entries.
        rem = agent_runner.setup_harnesses(
            clients=["antigravity", "claude", "codex"],
            remove=True,
            home_dir=fake_home,
            gsb_command="/Users/test/.local/bin/gsb",
        )
        self.assertTrue(rem["ok"])
        claude_after = json.loads((fake_home / ".claude.json").read_text(encoding="utf-8"))
        self.assertIn("existing", claude_after["mcpServers"])
        self.assertNotIn("gsb-agent", claude_after["mcpServers"])
        self.assertNotIn("gsb-agent", (fake_home / ".codex" / "config.toml").read_text(encoding="utf-8"))
        self.assertFalse((fake_home / ".agents" / "skills" / "gsb-agent" / "SKILL.md").exists())


class TestRemoteApprovalHint(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_hint_written_when_tools_list_not_followed_by_call_and_cancelled_when_called(self) -> None:
        rt = bridge_http.RemoteMcpRuntime(secret="s" * 43)
        try:
            # Immediate tools/call cancels pending hint timers.
            rt.note_remote_tools_list()
            rt.note_remote_tools_call()
            self.assertFalse(config.REMOTE_APPROVAL_HINT_FILE.exists())

            # Direct trigger writes private 0600 hint file when no subsequent call arrived.
            rt._touch_remote_approval_hint(time.monotonic() + 1.0)
            self.assertTrue(config.REMOTE_APPROVAL_HINT_FILE.is_file())
            mode = stat.S_IMODE(config.REMOTE_APPROVAL_HINT_FILE.stat().st_mode)
            self.assertEqual(mode, 0o600)
        finally:
            rt.shutdown_sockets()

    def test_runtime_sha_includes_bundled_skill(self) -> None:
        sha1 = cli.compute_runtime_sha(REPO_DIR)
        self.assertIsNotNone(sha1)
        self.assertTrue((REPO_DIR / "skills" / "gsb-agent" / "SKILL.md").is_file())


class TestReviewRegressionFixes(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.ws = self.root / "ws"
        self.ws.mkdir()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_corrupted_ledger_refuses_overwrite(self) -> None:
        config.AGENT_TASKS_FILE.write_text("{corrupt json", encoding="utf-8")
        with self.assertRaises(RuntimeError):
            agent_runner.mutate_ledger(lambda tasks: tasks.__setitem__("x", {"task_id": "x"}))
        self.assertEqual(config.AGENT_TASKS_FILE.read_text(encoding="utf-8"), "{corrupt json")

    def test_get_status_does_not_steal_live_monitor_ownership(self) -> None:
        tdir = agent_runner.ensure_task_dir("t_race")
        rpath = tdir / "result.md"
        rpath.write_text("status: ok\nReady!\nDONE\n", encoding="utf-8")
        now = time.time()
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                "t_race",
                {
                    "task_id": "t_race",
                    "conv_id": "sidebar.conversation.c_race",
                    "status": "running",
                    "cleanup_policy": "after_done",
                    "created_at": now - 10,
                    "last_active_at": now - 10,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),  # alive monitor PID
                },
            )
        )
        st = agent_runner.get_status(task_id="t_race")
        self.assertTrue(st["ok"])
        self.assertEqual(st["status"], "completed")
        self.assertTrue(st.get("finalizing"))
        self.assertIn("Ready!", st["result"])
        # Ledger must remain 'running' so the live monitor finishes L1 after_done deletion.
        self.assertEqual(agent_runner.load_ledger()["tasks"]["t_race"]["status"], "running")

    def test_run_monitor_after_done_and_timeout_stops_conversation(self) -> None:
        tdir = agent_runner.ensure_task_dir("t_mon_ok")
        rpath = tdir / "result.md"
        rpath.write_text("status: ok\nDone!\nDONE\n", encoding="utf-8")
        now = time.time()
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                "t_mon_ok",
                {
                    "task_id": "t_mon_ok",
                    "conv_id": "sidebar.conversation.c_mon1",
                    "status": "running",
                    "cleanup_policy": "after_done",
                    "timeout_min": 5,
                    "created_at": now - 5,
                    "last_active_at": now - 5,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        calls: list[str] = []

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            calls.append(subcmd)
            return {"ok": True, "conv_id": "sidebar.conversation.c_mon1", "status": "deleted", "message": "deleted"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor("t_mon_ok")
        self.assertEqual(rc, 0)
        self.assertEqual(calls, ["agent-delete"])
        entry = agent_runner.load_ledger()["tasks"]["t_mon_ok"]
        self.assertEqual(entry["status"], "cleaned")
        self.assertIsNotNone(entry["cleaned_at"])
        self.assertTrue((tdir / "meta.json").is_file())

        # Timeout path stops generation first and runs after_done deletion too.
        tdir2 = agent_runner.ensure_task_dir("t_mon_to")
        rpath2 = tdir2 / "result.md"
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                "t_mon_to",
                {
                    "task_id": "t_mon_to",
                    "conv_id": "sidebar.conversation.c_mon2",
                    "status": "running",
                    "cleanup_policy": "after_done",
                    "timeout_min": 1,
                    "created_at": now - 120,
                    "last_active_at": now - 120,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath2),
                    "runner_pid": os.getpid(),
                },
            )
        )
        calls.clear()
        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc2 = agent_runner.run_monitor("t_mon_to")
        self.assertEqual(rc2, 0)
        self.assertEqual(calls, ["agent-stop", "agent-delete"])

    def test_send_followup_validates_timeout_and_restores_result_on_failure(self) -> None:
        tdir = agent_runner.ensure_task_dir("t_fu")
        rpath = tdir / "result.md"
        rpath.write_text("status: ok\nTurn 1 output\nDONE\n", encoding="utf-8")
        now = time.time()
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                "t_fu",
                {
                    "task_id": "t_fu",
                    "conv_id": "sidebar.conversation.c_fu",
                    "status": "completed",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "turn": 1,
                    "created_at": now - 30,
                    "last_active_at": now - 10,
                    "finished_at": now - 10,
                    "delete_after": now + 1800,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": None,
                },
            )
        )
        with self.assertRaises(ValueError):
            agent_runner.send_followup(task_id="t_fu", message="retry", timeout_min=0, start_monitor=False)
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": False, "status": "error", "message": "send failed"},
        ):
            res = agent_runner.send_followup(task_id="t_fu", message="retry", start_monitor=False)
        self.assertFalse(res["ok"])
        self.assertTrue(rpath.is_file())
        self.assertIn("Turn 1 output", rpath.read_text(encoding="utf-8"))

    def test_codex_toml_backslash_single_quote_subtable_and_shared_skill_remove(self) -> None:
        fake_home = self.root / "home_shared"
        (fake_home / ".gemini" / "antigravity").mkdir(parents=True)
        (fake_home / ".codex").mkdir(parents=True)
        codex_cfg = fake_home / ".codex" / "config.toml"
        codex_cfg.write_text(
            "model = \"gpt-5\"\n\n"
            "[mcp_servers.'gsb-agent']\n"
            "command = \"/old/gsb\"\n"
            "args = [\"agent\", \"mcp\"]\n\n"
            "[mcp_servers.'gsb-agent'.env]\n"
            "FOO = \"1\"\n",
            encoding="utf-8",
        )
        res = agent_runner.setup_harnesses(
            clients=["antigravity", "codex"],
            remove=False,
            home_dir=fake_home,
            gsb_command=r"/tmp/dir\1/gsb",
        )
        self.assertTrue(res["ok"])
        toml_text = codex_cfg.read_text(encoding="utf-8")
        self.assertIn(r'command = "/tmp/dir\\1/gsb"', toml_text)
        self.assertNotIn("[mcp_servers.'gsb-agent'.env]", toml_text)
        self.assertEqual(stat.S_IMODE(codex_cfg.stat().st_mode), 0o600)

        # Removing only codex MUST preserve shared ~/.agents/skills/gsb-agent/SKILL.md for antigravity.
        rem_codex = agent_runner.setup_harnesses(
            clients=["codex"],
            remove=True,
            home_dir=fake_home,
            gsb_command=r"/tmp/dir\1/gsb",
        )
        self.assertTrue(rem_codex["ok"])
        self.assertTrue((fake_home / ".agents" / "skills" / "gsb-agent" / "SKILL.md").is_file())
        self.assertIn("kept shared skill", rem_codex["clients"]["codex"]["skill"])

        # Removing antigravity afterward removes the shared skill cleanly.
        rem_agy = agent_runner.setup_harnesses(
            clients=["antigravity"],
            remove=True,
            home_dir=fake_home,
            gsb_command=r"/tmp/dir\1/gsb",
        )
        self.assertTrue(rem_agy["ok"])
        self.assertFalse((fake_home / ".agents" / "skills" / "gsb-agent" / "SKILL.md").exists())

    def test_mcp_logging_set_level_and_jsonrpc_edge_cases(self) -> None:
        buf = io.StringIO()
        server = agent_mcp.AgentMcpServer(stdout_stream=buf, watcher_interval=0.05)

        ok_lvl = server.handle_message(
            {"jsonrpc": "2.0", "id": 10, "method": "logging/setLevel", "params": {"level": "warning"}}
        )
        assert ok_lvl is not None
        self.assertEqual(ok_lvl["result"], {})

        bad_lvl = server.handle_message(
            {"jsonrpc": "2.0", "id": 11, "method": "logging/setLevel", "params": {"level": "bogus"}}
        )
        assert bad_lvl is not None
        self.assertEqual(bad_lvl["error"]["code"], -32602)

        # Explicit "id": null with missing method returns -32600 instead of being dropped as notification.
        missing_method = server.handle_message({"jsonrpc": "2.0", "id": None})
        assert missing_method is not None
        self.assertEqual(missing_method["error"]["code"], -32600)

        # Notification (omits "id") returns None.
        self.assertIsNone(server.handle_message({"jsonrpc": "2.0", "method": "notifications/initialized"}))

    def test_cli_agent_setup_json_clean_stdout(self) -> None:
        fake_home = self.root / "home_cli"
        (fake_home / ".gemini" / "antigravity").mkdir(parents=True)
        missing_link = self.root / "missing-bin" / "gsb"
        buf = io.StringIO()
        orig_setup = agent_runner.setup_harnesses
        with mock.patch.object(config, "DEFAULT_CLI_LINK", missing_link), \
             mock.patch.object(cli, "cmd_install_cli", side_effect=lambda **kw: print("NOISY_TEXT") or 0), \
             mock.patch.object(
                 agent_runner,
                 "setup_harnesses",
                 side_effect=lambda **kw: orig_setup(
                     clients=kw.get("clients"),
                     remove=kw.get("remove", False),
                     home_dir=fake_home,
                     gsb_command="/usr/local/bin/gsb",
                 ),
             ):
            from contextlib import redirect_stdout
            with redirect_stdout(buf):
                rc = cli.main(["agent", "setup", "--client", "antigravity", "--json"])
        self.assertEqual(rc, 0)
        parsed = json.loads(buf.getvalue())
        self.assertTrue(parsed["ok"])
        self.assertNotIn("NOISY_TEXT", buf.getvalue())


    def test_cleanup_idle_seconds_config_and_cli(self) -> None:
        self.assertEqual(agent_runner.DEFAULT_AGENT_CONFIG["cleanup_idle_seconds"], 180)
        cfg = agent_runner.load_agent_config()
        self.assertEqual(cfg["cleanup_idle_seconds"], 180)

        # Valid updates via update_agent_config (including 0 to disable idle gating).
        self.assertEqual(agent_runner.update_agent_config({"cleanup_idle_seconds": 45})["cleanup_idle_seconds"], 45)
        self.assertEqual(agent_runner.update_agent_config({"cleanup_idle_seconds": 0})["cleanup_idle_seconds"], 0)
        self.assertEqual(agent_runner.load_agent_config()["cleanup_idle_seconds"], 0)

        # Invalid updates must raise ValueError.
        for bad in (-1, True, False, "abc", 1.5):
            with self.assertRaises(ValueError):
                agent_runner.update_agent_config({"cleanup_idle_seconds": bad})

        # CLI `gsb agent config --idle-seconds` updates and displays value.
        from contextlib import redirect_stdout
        buf_json = io.StringIO()
        with redirect_stdout(buf_json):
            rc = cli.main(["agent", "config", "--idle-seconds", "15", "--json"])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(buf_json.getvalue())["cleanup_idle_seconds"], 15)

        buf_txt = io.StringIO()
        with redirect_stdout(buf_txt):
            rc2 = cli.main(["agent", "config"])
        self.assertEqual(rc2, 0)
        self.assertIn("idle_seconds    : 15s", buf_txt.getvalue())

    def test_monitor_after_done_respect_idle_and_deferred_statuses(self) -> None:
        now = time.time()
        agent_runner.update_agent_config({"cleanup_idle_seconds": 30})

        def _seed(tid: str, cid: str) -> Path:
            tdir = agent_runner.ensure_task_dir(tid)
            rpath = tdir / "result.md"
            rpath.write_text("status: ok\nDone!\nDONE\n", encoding="utf-8")
            agent_runner.mutate_ledger(
                lambda tasks: tasks.__setitem__(
                    tid,
                    {
                        "task_id": tid,
                        "conv_id": cid,
                        "status": "running",
                        "cleanup_policy": "after_done",
                        "timeout_min": 5,
                        "created_at": now - 5,
                        "last_active_at": now - 5,
                        "finished_at": None,
                        "delete_after": None,
                        "cleaned_at": None,
                        "result_path": str(rpath),
                        "runner_pid": os.getpid(),
                    },
                )
            )
            return tdir

        for tid, deferred_status in (
            ("t_def_user", "skipped_user_active"),
            ("t_def_media", "skipped_media_active"),
        ):
            _seed(tid, f"sidebar.conversation.c_{tid}")
            seen_args: list[list[str]] = []

            def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0, st: str = deferred_status) -> dict:
                self.assertEqual(subcmd, "agent-delete")
                seen_args.append(list(extra_args))
                return {"ok": False, "status": st, "message": st}

            t_before = time.time()
            with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
                 mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
                rc = agent_runner.run_monitor(tid)
            t_after = time.time()
            self.assertEqual(rc, 0)
            self.assertEqual(len(seen_args), 1)
            self.assertIn("--respect-idle", seen_args[0])
            entry = agent_runner.load_ledger()["tasks"][tid]
            self.assertEqual(entry["status"], "completed")
            self.assertIsNone(entry.get("error"))
            self.assertIsNone(entry.get("cleaned_at"))
            self.assertIsNotNone(entry.get("delete_after"))
            self.assertGreaterEqual(entry["delete_after"], t_before - 1.0)
            self.assertLessEqual(entry["delete_after"], t_after + 1.0)

        # When cleanup_idle_seconds == 0, --respect-idle must NOT be passed.
        agent_runner.update_agent_config({"cleanup_idle_seconds": 0})
        _seed("t_idle_off", "sidebar.conversation.c_idle_off")
        seen_off: list[list[str]] = []

        def fake_ax_off(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            seen_off.append(list(extra_args))
            return {"ok": True, "status": "deleted", "message": "deleted"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax_off), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc_off = agent_runner.run_monitor("t_idle_off")
        self.assertEqual(rc_off, 0)
        self.assertEqual(len(seen_off), 1)
        self.assertNotIn("--respect-idle", seen_off[0])
        self.assertEqual(agent_runner.load_ledger()["tasks"]["t_idle_off"]["status"], "cleaned")

    def test_human_adopted_guards_and_status_output(self) -> None:
        now = time.time()
        tdir_mon = agent_runner.ensure_task_dir("t_ad_mon")
        rpath_mon = tdir_mon / "result.md"
        rpath_mon.write_text("status: ok\nDone!\nDONE\n", encoding="utf-8")

        def seed(tasks: dict) -> None:
            tasks["t_ad_mon"] = {
                "task_id": "t_ad_mon",
                "conv_id": "sidebar.conversation.c_ad_mon",
                "status": "running",
                "cleanup_policy": "after_done",
                "human_adopted": True,
                "timeout_min": 5,
                "created_at": now - 10,
                "last_active_at": now - 10,
                "finished_at": None,
                "delete_after": None,
                "cleaned_at": None,
                "result_path": str(rpath_mon),
                "runner_pid": os.getpid(),
            }
            tasks["t_ad_done"] = {
                "task_id": "t_ad_done",
                "conv_id": "sidebar.conversation.c_ad_done",
                "status": "completed",
                "cleanup_policy": "after_done",
                "human_adopted": True,
                "role": "Reviewer",
                "created_at": now - 20,
                "finished_at": now - 5,
                "last_active_at": now - 5,
                "delete_after": now - 1,
                "cleaned_at": None,
                "result_path": str(config.AGENT_TASKS_ROOT / "t_ad_done" / "result.md"),
            }
            tasks["t_normal_done"] = {
                "task_id": "t_normal_done",
                "conv_id": "sidebar.conversation.c_norm_done",
                "status": "completed",
                "cleanup_policy": "ttl:1m",
                "created_at": now - 20,
                "finished_at": now - 5,
                "last_active_at": now - 5,
                "delete_after": now - 1,
                "cleaned_at": None,
                "result_path": str(config.AGENT_TASKS_ROOT / "t_normal_done" / "result.md"),
            }

        agent_runner.mutate_ledger(seed)

        # 1. _monitor must skip after_done deletion for adopted conversation.
        with mock.patch.object(agent_runner, "invoke_app_subcommand") as mock_ax, \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor("t_ad_mon")
        self.assertEqual(rc, 0)
        mock_ax.assert_not_called()
        self.assertEqual(agent_runner.load_ledger()["tasks"]["t_ad_mon"]["status"], "completed")

        # 2. get_status() exposes human_adopted bool and CLI prints [adopted].
        st_one = agent_runner.get_status(task_id="t_ad_done")
        self.assertTrue(st_one["human_adopted"])
        st_norm = agent_runner.get_status(task_id="t_normal_done")
        self.assertFalse(st_norm["human_adopted"])
        st_list = agent_runner.get_status()
        by_id = {it["task_id"]: it for it in st_list["tasks"]}
        self.assertTrue(by_id["t_ad_done"]["human_adopted"])
        self.assertFalse(by_id["t_normal_done"]["human_adopted"])

        from contextlib import redirect_stdout
        buf_list = io.StringIO()
        with redirect_stdout(buf_list):
            self.assertEqual(cli.main(["agent", "status"]), 0)
        self.assertIn("[adopted]", buf_list.getvalue())

        buf_one = io.StringIO()
        with redirect_stdout(buf_one):
            self.assertEqual(cli.main(["agent", "status", "t_ad_done"]), 0)
        self.assertIn("[adopted]", buf_one.getvalue())

        # 3. cleanup_tasks(all_done=True) skips adopted entries as skipped_adopted.
        deleted_cids: list[str] = []

        def fake_del(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            cid = extra_args[extra_args.index("--conv-id") + 1]
            deleted_cids.append(cid)
            return {"ok": True, "conv_id": cid, "status": "deleted", "message": "deleted"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_del):
            clean = agent_runner.cleanup_tasks(all_done=True)
        self.assertTrue(clean["ok"])
        self.assertEqual(clean["cleaned_count"], 1)
        self.assertEqual(clean["skipped_count"], 2)  # t_ad_mon + t_ad_done
        skipped_statuses = {item["task_id"]: item["delete_status"] for item in clean["skipped"]}
        self.assertEqual(skipped_statuses["t_ad_mon"], "skipped_adopted")
        self.assertEqual(skipped_statuses["t_ad_done"], "skipped_adopted")
        self.assertEqual(deleted_cids, ["sidebar.conversation.c_norm_done"])

        # 4. close_task(force=False) refuses adopted task; close_task(force=True) deletes it.
        with mock.patch.object(agent_runner, "invoke_app_subcommand") as mock_ax2:
            refused = agent_runner.close_task(task_id="t_ad_done", force=False)
        self.assertFalse(refused["ok"])
        self.assertEqual(refused["delete_status"], "skipped_adopted")
        self.assertNotIn("--force", refused["message"])
        self.assertIn("kept open", refused["message"])
        mock_ax2.assert_not_called()

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_del):
            forced = agent_runner.close_task(task_id="t_ad_done", force=True)
        self.assertTrue(forced["ok"])
        self.assertEqual(forced["delete_status"], "deleted")
        self.assertEqual(agent_runner.load_ledger()["tasks"]["t_ad_done"]["status"], "cleaned")

    def test_adopted_status_alignment_and_zero_pollution(self) -> None:
        now = time.time()

        for suffix, swift_status in (
            ("adopted", "skipped_adopted"),
            ("human_adopted", "skipped_human_adopted"),
        ):
            mon_tid = f"t_mon_{suffix}"
            cls_tid = f"t_cls_{suffix}"
            cln_tid = f"t_cln_{suffix}"
            tdir = agent_runner.ensure_task_dir(mon_tid)
            meta_path = tdir / "meta.json"

            def seed(tasks: dict, _mon=mon_tid, _cls=cls_tid, _cln=cln_tid) -> None:
                tasks[_mon] = {
                    "task_id": _mon,
                    "conv_id": f"sidebar.conversation.{_mon}",
                    "status": "running",
                    "cleanup_policy": "after_done",
                    "human_adopted": False,
                    "created_at": now - 10,
                    "last_active_at": now - 10,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(tdir / "result.md"),
                    "runner_pid": os.getpid(),
                }
                tasks[_cls] = {
                    "task_id": _cls,
                    "conv_id": f"sidebar.conversation.{_cls}",
                    "status": "completed",
                    "cleanup_policy": "ttl:1m",
                    "human_adopted": False,
                    "created_at": now - 20,
                    "finished_at": now - 5,
                    "last_active_at": now - 5,
                    "delete_after": now - 1,
                    "cleaned_at": None,
                    "result_path": str(config.AGENT_TASKS_ROOT / _cls / "result.md"),
                }
                tasks[_cln] = {
                    "task_id": _cln,
                    "conv_id": f"sidebar.conversation.{_cln}",
                    "status": "completed",
                    "cleanup_policy": "ttl:1m",
                    "human_adopted": False,
                    "created_at": now - 20,
                    "finished_at": now - 5,
                    "last_active_at": now - 5,
                    "delete_after": now - 1,
                    "cleaned_at": None,
                    "result_path": str(config.AGENT_TASKS_ROOT / _cln / "result.md"),
                }

            agent_runner.mutate_ledger(seed)

            # _finalize_monitor_terminal: must not set retry delete_after on adopted skip.
            with mock.patch.object(
                agent_runner,
                "invoke_app_subcommand",
                return_value={"ok": False, "status": swift_status, "message": "adopted"},
            ):
                agent_runner._finalize_monitor_terminal(
                    task_id=mon_tid,
                    conv_id=f"sidebar.conversation.{mon_tid}",
                    meta_path=meta_path,
                    on_done_cmd="",
                    status="completed",
                    outcome="ok",
                )
            mon_entry = agent_runner.load_ledger()["tasks"][mon_tid]
            self.assertEqual(mon_entry["status"], "completed")
            self.assertIsNone(mon_entry["delete_after"])
            self.assertIsNone(mon_entry["cleaned_at"])

            # close_task: normalizes to skipped_adopted and clears delete_after to None.
            with mock.patch.object(
                agent_runner,
                "invoke_app_subcommand",
                return_value={"ok": False, "status": swift_status, "message": "adopted"},
            ):
                closed = agent_runner.close_task(task_id=cls_tid)
            self.assertFalse(closed["ok"])
            self.assertEqual(closed["delete_status"], "skipped_adopted")
            cls_entry = agent_runner.load_ledger()["tasks"][cls_tid]
            self.assertIsNone(cls_entry["delete_after"])
            self.assertIsNone(cls_entry["cleaned_at"])

            # cleanup_tasks: routes adopted skip to skipped (normalized), never errors.
            with mock.patch.object(
                agent_runner,
                "invoke_app_subcommand",
                return_value={"ok": False, "status": swift_status, "message": "adopted"},
            ):
                clean = agent_runner.cleanup_tasks(all_done=True)
            self.assertTrue(clean["ok"])
            self.assertEqual(clean["error_count"], 0)
            skipped_by_id = {item["task_id"]: item["delete_status"] for item in clean["skipped"]}
            self.assertEqual(skipped_by_id[cln_tid], "skipped_adopted")
            self.assertIsNone(agent_runner.load_ledger()["tasks"][cln_tid]["delete_after"])

    def test_idle_seconds_rejects_non_finite_floats(self) -> None:
        for bad in (float("inf"), float("-inf"), float("nan")):
            with self.assertRaises(ValueError):
                agent_runner.save_agent_config({"cleanup_idle_seconds": bad})

    def test_finalize_task_completed_forces_none_delete_after_when_adopted(self) -> None:
        now = time.time()
        tid = "t_ad_fin_policy"
        tid_mon = "t_ad_mon_policy"
        tdir = agent_runner.ensure_task_dir(tid_mon)

        def seed(tasks: dict) -> None:
            tasks[tid] = {
                "task_id": tid,
                "conv_id": "sidebar.conversation.c_ad_fin_policy",
                "status": "running",
                "cleanup_policy": "ttl:1m",
                "human_adopted": True,
                "created_at": now - 10,
                "last_active_at": now - 10,
                "finished_at": None,
                "delete_after": now + 60,
                "cleaned_at": None,
                "result_path": str(config.AGENT_TASKS_ROOT / tid / "result.md"),
            }
            tasks[tid_mon] = {
                "task_id": tid_mon,
                "conv_id": "sidebar.conversation.c_ad_mon_policy",
                "status": "running",
                "cleanup_policy": "ttl:1m",
                "human_adopted": True,
                "created_at": now - 10,
                "last_active_at": now - 10,
                "finished_at": None,
                "delete_after": now + 60,
                "cleaned_at": None,
                "result_path": str(tdir / "result.md"),
            }

        agent_runner.mutate_ledger(seed)
        done = agent_runner._finalize_task_completed(tid, "ok")
        self.assertIsNotNone(done)
        self.assertEqual(done["status"], "completed")
        self.assertIsNone(done["delete_after"])
        self.assertIsNone(agent_runner.load_ledger()["tasks"][tid]["delete_after"])

        agent_runner._finalize_monitor_terminal(
            task_id=tid_mon,
            conv_id="sidebar.conversation.c_ad_mon_policy",
            meta_path=tdir / "meta.json",
            on_done_cmd="",
            status="completed",
            outcome="ok",
        )
        mon_entry = agent_runner.load_ledger()["tasks"][tid_mon]
        self.assertEqual(mon_entry["status"], "completed")
        self.assertIsNone(mon_entry["delete_after"])

    def test_close_task_unified_anti_disturbance_gate(self) -> None:
        now = time.time()
        agent_runner.update_agent_config({"cleanup_idle_seconds": 180})

        def seed(tasks: dict) -> None:
            for tid in ("t_cls_gate", "t_cls_force", "t_cls_zero"):
                tasks[tid] = {
                    "task_id": tid,
                    "conv_id": f"sidebar.conversation.{tid}",
                    "status": "completed",
                    "cleanup_policy": "ttl:30m",
                    "human_adopted": False,
                    "created_at": now - 20,
                    "finished_at": now - 5,
                    "last_active_at": now - 5,
                    "delete_after": now + 1800,
                    "cleaned_at": None,
                    "result_path": str(config.AGENT_TASKS_ROOT / tid / "result.md"),
                }

        agent_runner.mutate_ledger(seed)

        # 1. Default close_task (force=False) passes --respect-idle and defers to GC queue when user is active.
        seen_gate: list[list[str]] = []

        def fake_busy(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            seen_gate.append(list(extra_args))
            return {"ok": False, "status": "skipped_user_active", "message": "User active"}

        t_before = time.time()
        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_busy):
            res = agent_runner.close_task(task_id="t_cls_gate")
        t_after = time.time()
        self.assertTrue(res["ok"])
        self.assertEqual(res["delete_status"], "scheduled")
        self.assertEqual(len(seen_gate), 1)
        self.assertIn("--respect-idle", seen_gate[0])
        self.assertNotIn("--allow-foreground", seen_gate[0])
        entry = agent_runner.load_ledger()["tasks"]["t_cls_gate"]
        self.assertIsNone(entry["cleaned_at"])
        self.assertGreaterEqual(entry["delete_after"], t_before - 1.0)
        self.assertLessEqual(entry["delete_after"], t_after + 1.0)

        # 2. Explicit force=True bypasses --respect-idle and passes --allow-foreground.
        seen_force: list[list[str]] = []

        def fake_ok(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            seen_force.append(list(extra_args))
            return {"ok": True, "status": "deleted", "message": "deleted"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ok):
            res_f = agent_runner.close_task(task_id="t_cls_force", force=True)
        self.assertTrue(res_f["ok"])
        self.assertNotIn("--respect-idle", seen_force[0])
        self.assertIn("--allow-foreground", seen_force[0])

        # 3. When cleanup_idle_seconds == 0, non-forced close omits --respect-idle.
        agent_runner.update_agent_config({"cleanup_idle_seconds": 0})
        seen_zero: list[list[str]] = []

        def fake_zero(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            seen_zero.append(list(extra_args))
            return {"ok": True, "status": "deleted", "message": "deleted"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_zero):
            res_z = agent_runner.close_task(task_id="t_cls_zero")
        self.assertTrue(res_z["ok"])
        self.assertNotIn("--respect-idle", seen_zero[0])

        # 4. MCP close treats deferred anti-disturbance statuses as non-error and unwatches the task.
        agent_runner.update_agent_config({"cleanup_idle_seconds": 180})
        buf = io.StringIO()
        server = agent_mcp.AgentMcpServer(stdout_stream=buf, watcher_interval=0.05)
        server._watch_task("t_cls_gate", 1)
        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_busy):
            reply = server.handle_message(
                {
                    "jsonrpc": "2.0",
                    "id": 99,
                    "method": "tools/call",
                    "params": {"name": "close", "arguments": {"task_id": "t_cls_gate"}},
                }
            )
        assert reply is not None
        self.assertFalse(reply["result"]["isError"])
        payload = json.loads(reply["result"]["content"][0]["text"])
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["delete_status"], "scheduled")
        self.assertNotIn("t_cls_gate", server._watched_tasks)

    def test_opencode_jsonc_v1_v2_setup_and_inspect(self) -> None:
        fake_home = self.root / "home_multi"
        # OpenCode v1 with JSONC comments & trailing comma
        oc_dir = fake_home / ".config" / "opencode"
        oc_dir.mkdir(parents=True)
        oc_file = oc_dir / "opencode.jsonc"
        oc_file.write_text(
            "// user comment\n{\n  \"mcp\": {\n    // keep this\n    \"existing\": { \"type\": \"local\", \"command\": [\"echo\", \"hi\"], \"enabled\": true, },\n  },\n}\n",
            encoding="utf-8",
        )

        before = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        by_id = {h["id"]: h for h in before["harnesses"]}
        self.assertTrue(by_id["opencode"]["detected"])
        self.assertFalse(by_id["opencode"]["registered"])
        self.assertNotIn("gemini_cli", by_id)
        self.assertFalse(by_id["cursor"]["detected"])

        res = agent_runner.setup_harnesses(
            clients=["opencode"],
            remove=False,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(res["ok"])
        oc_text = oc_file.read_text(encoding="utf-8")
        self.assertIn("// user comment", oc_text)
        self.assertIn("// keep this", oc_text)
        oc_parsed = agent_runner._parse_jsonc(oc_text)
        self.assertEqual(oc_parsed["mcp"]["gsb-agent"]["type"], "local")
        self.assertEqual(oc_parsed["mcp"]["gsb-agent"]["command"], ["/usr/local/bin/gsb", "agent", "mcp"])
        self.assertTrue(oc_parsed["mcp"]["gsb-agent"]["enabled"])
        self.assertIn("existing", oc_parsed["mcp"])

        after = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        by_id2 = {h["id"]: h for h in after["harnesses"]}
        self.assertTrue(by_id2["opencode"]["registered"])

        # Remove cleanly
        rem = agent_runner.setup_harnesses(
            clients=["opencode"],
            remove=True,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(rem["ok"])
        oc_after_text = oc_file.read_text(encoding="utf-8")
        self.assertIn("// user comment", oc_after_text)
        oc_after = agent_runner._parse_jsonc(oc_after_text)
        self.assertNotIn("gsb-agent", oc_after["mcp"])
        self.assertIn("existing", oc_after["mcp"])

        # OpenCode v2 schema (mcp.servers.<name>)
        oc_v2 = fake_home / ".config" / "opencode" / "opencode.jsonc"
        oc_v2.write_text('{"mcp": {"servers": {"other": {"type": "local", "command": ["x"]}}}}', encoding="utf-8")
        res_v2 = agent_runner.setup_harnesses(
            clients=["opencode"],
            remove=False,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(res_v2["ok"])
        v2_parsed = agent_runner._parse_jsonc(oc_v2.read_text(encoding="utf-8"))
        self.assertIn("gsb-agent", v2_parsed["mcp"]["servers"])
        self.assertNotIn("enabled", v2_parsed["mcp"]["servers"]["gsb-agent"])

    def test_cli_force_blocked_for_non_tty_and_allowed_with_human_override(self) -> None:
        now = time.time()
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                "t_force_cli",
                {
                    "task_id": "t_force_cli",
                    "conv_id": "sidebar.conversation.c_fcli",
                    "status": "completed",
                    "cleanup_policy": "ttl:30m",
                    "human_adopted": False,
                    "created_at": now - 20,
                    "finished_at": now - 5,
                    "last_active_at": now - 5,
                    "delete_after": now + 1800,
                    "cleaned_at": None,
                    "result_path": str(config.AGENT_TASKS_ROOT / "t_force_cli" / "result.md"),
                },
            )
        )
        from contextlib import redirect_stdout

        # Non-TTY without GSB_HUMAN_OVERRIDE must refuse --force.
        buf_err = io.StringIO()
        fake_stdin = mock.Mock()
        fake_stdin.isatty.return_value = False
        with mock.patch.object(sys, "stdin", fake_stdin), \
             mock.patch.dict(os.environ, {}, clear=False), \
             redirect_stdout(buf_err):
            os.environ.pop("GSB_HUMAN_OVERRIDE", None)
            rc = cli.main(["agent", "close", "t_force_cli", "--force", "--json"])
        self.assertEqual(rc, 1)
        err_payload = json.loads(buf_err.getvalue())
        self.assertFalse(err_payload["ok"])

        # With GSB_HUMAN_OVERRIDE=1 (used by native App UI), --force is permitted.
        buf_ok = io.StringIO()
        with mock.patch.object(sys, "stdin", fake_stdin), \
             mock.patch.dict(os.environ, {"GSB_HUMAN_OVERRIDE": "1"}, clear=False), \
             mock.patch.object(
                 agent_runner,
                 "invoke_app_subcommand",
                 return_value={"ok": True, "status": "deleted", "message": "deleted"},
             ), \
             redirect_stdout(buf_ok):
            rc_ok = cli.main(["agent", "close", "t_force_cli", "--force", "--json"])
        self.assertEqual(rc_ok, 0)
        ok_payload = json.loads(buf_ok.getvalue())
        self.assertTrue(ok_payload["ok"])
        self.assertEqual(ok_payload["delete_status"], "deleted")


    def test_chinese_harnesses_zcode_dsh_codebuddy_qwen_kimi_trae(self) -> None:
        fake_home = self.root / "home_cn"
        # ZCode with existing plugins & mcp.servers
        zcode_cfg = fake_home / ".zcode" / "cli" / "config.json"
        zcode_cfg.parent.mkdir(parents=True)
        zcode_cfg.write_text(
            json.dumps({"plugins": {"a": True}, "mcp": {"servers": {"other": {"command": "x"}}}}),
            encoding="utf-8",
        )
        # DSH with existing cordis.patch.yml containing !!js
        dsh_dir = fake_home / ".dsh"
        dsh_dir.mkdir(parents=True)
        dsh_patch = dsh_dir / "cordis.patch.yml"
        dsh_patch.write_text(
            "# user header\n- id: custom\n  config:\n    token: !!js process.env.MY_TOKEN\n",
            encoding="utf-8",
        )
        # CodeBuddy, Qwen Code, Kimi Code, Trae CN
        (fake_home / ".codebuddy").mkdir(parents=True)
        (fake_home / ".qwen").mkdir(parents=True)
        (fake_home / ".kimi-code").mkdir(parents=True)
        (fake_home / "Library" / "Application Support" / "Trae CN").mkdir(parents=True)

        before = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        by_id = {h["id"]: h for h in before["harnesses"]}
        for hid in ("zcode", "dsh", "codebuddy", "qwen_code", "kimi_code", "trae"):
            self.assertTrue(by_id[hid]["detected"], msg=f"{hid} should be detected")
            self.assertFalse(by_id[hid]["registered"], msg=f"{hid} should not be registered yet")

        res = agent_runner.setup_harnesses(
            clients=["zcode", "dsh", "codebuddy", "qwen_code", "kimi_code", "trae"],
            remove=False,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(res["ok"])

        # ZCode preserves existing plugins & mcp.servers.other
        zc = json.loads(zcode_cfg.read_text(encoding="utf-8"))
        self.assertEqual(zc["plugins"], {"a": True})
        self.assertIn("other", zc["mcp"]["servers"])
        self.assertEqual(zc["mcp"]["servers"]["gsb-agent"]["args"], ["agent", "mcp"])
        self.assertTrue((fake_home / ".zcode" / "skills" / "gsb-agent" / "SKILL.md").is_file())

        # DSH preserves existing !!js patch and appends sentinel block
        dsh_text = dsh_patch.read_text(encoding="utf-8")
        self.assertIn("!!js process.env.MY_TOKEN", dsh_text)
        self.assertIn("# >>> gsb-agent >>>", dsh_text)
        self.assertIn("id: mcp-gsb-agent", dsh_text)
        self.assertIn("@deepseek-ai/dsh-mcp-client", dsh_text)

        # CodeBuddy / Qwen / Kimi / Trae CN
        self.assertIn("gsb-agent", json.loads((fake_home / ".codebuddy" / ".mcp.json").read_text(encoding="utf-8"))["mcpServers"])
        self.assertIn("gsb-agent", json.loads((fake_home / ".qwen" / "settings.json").read_text(encoding="utf-8"))["mcpServers"])
        self.assertIn("gsb-agent", json.loads((fake_home / ".kimi-code" / "mcp.json").read_text(encoding="utf-8"))["mcpServers"])
        trae_mcp = fake_home / "Library" / "Application Support" / "Trae CN" / "User" / "mcp.json"
        self.assertIn("gsb-agent", json.loads(trae_mcp.read_text(encoding="utf-8"))["mcpServers"])

        after = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        by_id2 = {h["id"]: h for h in after["harnesses"]}
        for hid in ("zcode", "dsh", "codebuddy", "qwen_code", "kimi_code", "trae"):
            self.assertTrue(by_id2[hid]["registered"], msg=f"{hid} should be registered")

        # Clean remove restores ZCode & DSH without losing user config
        rem = agent_runner.setup_harnesses(
            clients=["zcode", "dsh", "codebuddy", "qwen_code", "kimi_code", "trae"],
            remove=True,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(rem["ok"])
        zc_after = json.loads(zcode_cfg.read_text(encoding="utf-8"))
        self.assertIn("other", zc_after["mcp"]["servers"])
        self.assertNotIn("gsb-agent", zc_after["mcp"]["servers"])
        dsh_after = dsh_patch.read_text(encoding="utf-8")
        self.assertIn("!!js process.env.MY_TOKEN", dsh_after)
        self.assertNotIn("mcp-gsb-agent", dsh_after)


    def test_cli_agent_spawn_alias_matches_run(self) -> None:
        from contextlib import redirect_stdout
        buf = io.StringIO()
        fake_res = {
            "ok": True,
            "status": "running",
            "task_id": "20261228-190000-abcd",
            "conv_id": "sidebar.conversation.c_alias",
            "cleanup_policy": "after_done",
            "result_path": "/tmp/result.md",
        }
        with mock.patch.object(agent_runner, "spawn_task", return_value=fake_res) as m_spawn, \
             redirect_stdout(buf):
            rc = cli.main(["agent", "spawn", "--dir", str(self.ws), "--role", "tester", "--json", "say hi"])
        self.assertEqual(rc, 0)
        m_spawn.assert_called_once()
        out = json.loads(buf.getvalue())
        self.assertEqual(out["task_id"], "20261228-190000-abcd")


    def test_opencode_jsonc_braces_in_comments_and_trailing_line_comment(self) -> None:
        fake_home = self.root / "home_jsonc_edge"
        oc_dir = fake_home / ".config" / "opencode"
        oc_dir.mkdir(parents=True)
        oc_file = oc_dir / "opencode.jsonc"
        # Leading/trailing comments with braces + trailing // comment on last entry without comma.
        oc_file.write_text(
            "// leading comment with { fake } braces\n"
            "{\n"
            '  "mcp": {\n'
            '    "existing": { "type": "local", "command": ["echo", "hi"] } // trailing comment\n'
            "  }\n"
            "}\n"
            "// trailing comment with } brace\n",
            encoding="utf-8",
        )
        res = agent_runner.setup_harnesses(
            clients=["opencode"],
            remove=False,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(res["ok"], msg=res)
        updated = oc_file.read_text(encoding="utf-8")
        self.assertIn("// leading comment with { fake } braces", updated)
        self.assertIn("// trailing comment", updated)
        self.assertIn("// trailing comment with } brace", updated)
        parsed = agent_runner._parse_jsonc(updated)
        self.assertIn("existing", parsed["mcp"])
        self.assertIn("gsb-agent", parsed["mcp"])

        # Also test root-level insertion (no `mcp` block yet) with trailing // comment on last root property.
        oc_file.write_text(
            "/* { header } */\n"
            "{\n"
            '  "theme": "dark" // root comment\n'
            "}\n"
            "/* } footer */\n",
            encoding="utf-8",
        )
        res2 = agent_runner.setup_harnesses(
            clients=["opencode"],
            remove=False,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(res2["ok"], msg=res2)
        parsed2 = agent_runner._parse_jsonc(oc_file.read_text(encoding="utf-8"))
        self.assertEqual(parsed2["theme"], "dark")
        self.assertIn("gsb-agent", parsed2["mcp"])

    def test_dsh_cordis_patch_backslash_backref_and_trae_cn_preference(self) -> None:
        fake_home = self.root / "home_dsh_edge"
        (fake_home / ".dsh").mkdir(parents=True)
        dsh_patch = fake_home / ".dsh" / "cordis.patch.yml"
        cmd_with_backrefs = r'/tmp/a\1\g<0>"b/gsb'
        res1 = agent_runner.setup_harnesses(
            clients=["dsh"],
            remove=False,
            home_dir=fake_home,
            gsb_command=cmd_with_backrefs,
        )
        self.assertTrue(res1["ok"])
        # Re-update existing sentinel block (exercises re.sub replacement path with backrefs).
        res2 = agent_runner.setup_harnesses(
            clients=["dsh"],
            remove=False,
            home_dir=fake_home,
            gsb_command=cmd_with_backrefs,
        )
        self.assertTrue(res2["ok"])
        text = dsh_patch.read_text(encoding="utf-8")
        self.assertIn(f"command: {json.dumps(cmd_with_backrefs, ensure_ascii=False)}", text)

        # When both Trae and Trae CN directories exist, prefer the one with existing User/mcp.json.
        (fake_home / "Library" / "Application Support" / "Trae").mkdir(parents=True)
        cn_cfg = fake_home / "Library" / "Application Support" / "Trae CN" / "User" / "mcp.json"
        cn_cfg.parent.mkdir(parents=True)
        cn_cfg.write_text('{"mcpServers": {}}', encoding="utf-8")
        self.assertEqual(agent_runner._resolve_trae_config_path(fake_home), cn_cfg)


class TestSubagentModelSelector(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.ws = self.root / "ws"
        self.ws.mkdir()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_available_models_dedup_and_default_model_config(self) -> None:
        cfg0 = agent_runner.load_agent_config()
        self.assertEqual(cfg0["default_model"], "")
        self.assertEqual(cfg0["available_models"], [])

        updated = agent_runner.update_agent_config(
            {
                "default_model": "  Pro  ",
                "available_models": ["Fast", "Thinking", "fast", "Pro", "", "  Thinking  "],
            }
        )
        self.assertEqual(updated["default_model"], "Pro")
        self.assertEqual(updated["available_models"], ["Fast", "Thinking", "Pro"])

        # Clearing default_model back to empty string (follow Gemini's current model).
        cleared = agent_runner.update_agent_config({"default_model": ""})
        self.assertEqual(cleared["default_model"], "")
        self.assertEqual(cleared["available_models"], ["Fast", "Thinking", "Pro"])

    def test_spawn_task_opportunistically_merges_available_models_and_uses_default(self) -> None:
        agent_runner.update_agent_config({"default_model": "Thinking", "available_models": ["Fast"]})
        seen_args: list[list[str]] = []

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            self.assertEqual(subcmd, "agent-dispatch")
            seen_args.append(list(extra_args))
            return {
                "ok": True,
                "conv_id": "sidebar.conversation.c_mod1",
                "title": "Model test",
                "injected_mcps": [],
                "model_note": "",
                "available_models": ["Fast", "Thinking", "Pro"],
                "message": "dispatched",
            }

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax):
            res = agent_runner.spawn_task(
                workspace_dir=str(self.ws),
                prompt="Check model",
                start_monitor=False,
            )
        self.assertTrue(res["ok"])
        self.assertIn("--model", seen_args[0])
        self.assertEqual(seen_args[0][seen_args[0].index("--model") + 1], "Thinking")
        self.assertEqual(agent_runner.load_agent_config()["available_models"], ["Fast", "Thinking", "Pro"])

    def test_scan_available_models_and_get_models_cache_vs_live(self) -> None:
        agent_runner.update_agent_config({"default_model": "Pro", "available_models": ["Fast", "Pro"]})

        # Cached read must not invoke AX helper.
        with mock.patch.object(agent_runner, "invoke_app_subcommand") as mock_ax:
            cached = agent_runner.get_models(scan=False)
        mock_ax.assert_not_called()
        self.assertTrue(cached["ok"])
        self.assertFalse(cached["scanned"])
        self.assertEqual(cached["default_model"], "Pro")
        self.assertEqual(cached["available_models"], ["Fast", "Pro"])

        # Live scan calls agent-models and persists deduplicated list.
        def fake_scan(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            self.assertEqual(subcmd, "agent-models")
            return {
                "ok": True,
                "current_model": "Thinking",
                "available_models": ["Fast", "Thinking", "Pro", "fast"],
                "message": "Scanned 3 model(s).",
            }

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_scan):
            live = agent_runner.get_models(scan=True)
        self.assertTrue(live["ok"])
        self.assertTrue(live["scanned"])
        self.assertEqual(live["current_model"], "Thinking")
        self.assertEqual(live["available_models"], ["Fast", "Thinking", "Pro"])
        self.assertEqual(agent_runner.load_agent_config()["available_models"], ["Fast", "Thinking", "Pro"])

    def test_cli_agent_models_and_config_output(self) -> None:
        from contextlib import redirect_stdout

        agent_runner.update_agent_config({"default_model": "Thinking", "available_models": ["Fast", "Thinking"]})

        buf_cached = io.StringIO()
        with redirect_stdout(buf_cached):
            rc = cli.main(["agent", "models", "--json"])
        self.assertEqual(rc, 0)
        data = json.loads(buf_cached.getvalue())
        self.assertTrue(data["ok"])
        self.assertFalse(data["scanned"])
        self.assertEqual(data["default_model"], "Thinking")
        self.assertEqual(data["available_models"], ["Fast", "Thinking"])

        buf_scan = io.StringIO()
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={
                "ok": True,
                "current_model": "Pro",
                "available_models": ["Fast", "Thinking", "Pro"],
                "message": "ok",
            },
        ), redirect_stdout(buf_scan):
            rc2 = cli.main(["agent", "models", "--scan", "--json"])
        self.assertEqual(rc2, 0)
        data2 = json.loads(buf_scan.getvalue())
        self.assertTrue(data2["ok"])
        self.assertTrue(data2["scanned"])
        self.assertEqual(data2["current_model"], "Pro")
        self.assertEqual(data2["available_models"], ["Fast", "Thinking", "Pro"])

        buf_cfg = io.StringIO()
        with redirect_stdout(buf_cfg):
            rc3 = cli.main(["agent", "config"])
        self.assertEqual(rc3, 0)
        txt = buf_cfg.getvalue()
        self.assertIn("default_model   : Thinking", txt)
        self.assertIn("available_models: Fast, Thinking, Pro", txt)


class TestStuckAtStartAndFailedTurn(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.ws = self.root / "ws"
        self.ws.mkdir()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_stuck_at_start_fast_fail(self) -> None:
        now = time.time()
        tid = "t_stuck_start"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_stuck1",
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 120,
                    "started": False,
                    "started_at": None,
                    "reason": None,
                    "created_at": now - 200,
                    "last_active_at": now - 200,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        calls: list[str] = []

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            calls.append(subcmd)
            return {"ok": True, "conv_id": "sidebar.conversation.c_stuck1", "status": "idle", "message": "idle"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor(tid)
        self.assertEqual(rc, 0)
        self.assertEqual(calls, ["agent-stop"])
        st = agent_runner.get_status(task_id=tid)
        self.assertTrue(st["ok"])
        self.assertEqual(st["status"], "failed")
        self.assertEqual(st["reason"], "stuck_at_start")
        self.assertFalse(st["started"])

    def test_started_marker_transitions_to_stage2_hard_timeout(self) -> None:
        now = time.time()
        tid = "t_stage2_to"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        (tdir / "started").write_text("", encoding="utf-8")
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_stage2",
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 2,
                    "first_activity_timeout_sec": 60,
                    "started": False,
                    "started_at": None,
                    "reason": None,
                    "created_at": now - 200,
                    "last_active_at": now - 200,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        calls: list[str] = []

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            calls.append(subcmd)
            return {"ok": True, "conv_id": "sidebar.conversation.c_stage2", "status": "idle", "message": "idle"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor(tid)
        self.assertEqual(rc, 0)
        self.assertEqual(calls, ["agent-stop"])
        entry = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(entry["status"], "timed_out")
        self.assertEqual(entry["reason"], "hard_timeout")
        self.assertTrue(entry["started"])
        self.assertIsNotNone(entry["started_at"])

    def test_failed_turn_marker_fast_fail(self) -> None:
        now = time.time()
        tid = "t_failed_turn"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        (tdir / "failed_turn").write_text('{"reason":"failed_turn"}\n', encoding="utf-8")
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_ft1",
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 150,
                    "started": False,
                    "started_at": None,
                    "reason": None,
                    "created_at": now - 10,
                    "last_active_at": now - 10,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        with mock.patch.object(agent_runner, "invoke_app_subcommand") as mock_ax, \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor(tid)
        self.assertEqual(rc, 0)
        mock_ax.assert_not_called()
        entry = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(entry["status"], "failed")
        self.assertEqual(entry["reason"], "failed_turn")
        self.assertFalse(entry["started"])

    def test_send_followup_resets_started_and_failed_turn_markers(self) -> None:
        now = time.time()
        tid = "t_fu_reset"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        rpath.write_text("status: ok\nTurn 1\nDONE\n", encoding="utf-8")
        (tdir / "started").write_text("", encoding="utf-8")
        (tdir / "failed_turn").write_text("{}", encoding="utf-8")
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_fureset",
                    "status": "failed",
                    "reason": "stuck_at_start",
                    "started": True,
                    "started_at": now - 20,
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 150,
                    "turn": 1,
                    "created_at": now - 30,
                    "last_active_at": now - 20,
                    "finished_at": now - 10,
                    "delete_after": now + 1800,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": None,
                },
            )
        )
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": True, "status": "sent", "message": "sent"},
        ):
            res = agent_runner.send_followup(
                task_id=tid,
                message="Retry turn 2",
                first_activity_timeout_sec=90,
                start_monitor=False,
            )
        self.assertTrue(res["ok"])
        self.assertFalse((tdir / "started").exists())
        self.assertFalse((tdir / "failed_turn").exists())
        entry = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(entry["status"], "running")
        self.assertIsNone(entry["reason"])
        self.assertFalse(entry["started"])
        self.assertIsNone(entry["started_at"])
        self.assertEqual(entry["first_activity_timeout_sec"], 90)

    def test_mcp_notification_includes_reason_and_started(self) -> None:
        buf = io.StringIO()
        server = agent_mcp.AgentMcpServer(stdout_stream=buf, watcher_interval=0.05)
        fake_dispatch = {
            "ok": True,
            "conv_id": "sidebar.conversation.c_mcp_stuck",
            "title": "MCP stuck test",
            "injected_mcps": ["Gemini Shell Bridge"],
            "model_note": "",
            "message": "dispatched",
        }
        server.start_watcher()
        try:
            with mock.patch.object(agent_runner, "invoke_app_subcommand", return_value=fake_dispatch), \
                 mock.patch.object(agent_runner, "_spawn_monitor_process", return_value=None):
                call_reply = server.handle_message(
                    {
                        "jsonrpc": "2.0",
                        "id": 21,
                        "method": "tools/call",
                        "params": {
                            "name": "spawn",
                            "arguments": {
                                "dir": str(self.ws),
                                "prompt": "Check stuck notification",
                                "cleanup": "ttl:30m",
                                "first_activity_timeout_sec": 90,
                            },
                        },
                    }
                )
            assert call_reply is not None
            self.assertFalse(call_reply["result"]["isError"])
            payload = json.loads(call_reply["result"]["content"][0]["text"])
            tid = payload["task_id"]
            self.assertEqual(agent_runner.load_ledger()["tasks"][tid]["first_activity_timeout_sec"], 90)

            tdir = agent_runner.ensure_task_dir(tid)
            agent_runner._finalize_monitor_terminal(
                task_id=tid,
                conv_id="sidebar.conversation.c_mcp_stuck",
                meta_path=tdir / "meta.json",
                on_done_cmd="",
                status="failed",
                outcome="blocked",
                reason="stuck_at_start",
                started=False,
                error="stuck at start",
            )
            deadline = time.monotonic() + 1.5
            while time.monotonic() < deadline and "notifications/message" not in buf.getvalue():
                time.sleep(0.05)

            lines = [json.loads(ln) for ln in buf.getvalue().splitlines() if ln.strip()]
            notifs = [m for m in lines if m.get("method") == "notifications/message"]
            self.assertEqual(len(notifs), 1)
            data = notifs[0]["params"]["data"]
            self.assertEqual(data["task_id"], tid)
            self.assertEqual(data["status"], "failed")
            self.assertEqual(data["reason"], "stuck_at_start")
            self.assertFalse(data["started"])
        finally:
            server.stop_watcher()

    def test_send_followup_preserves_new_started_marker_and_restores_on_failure(self) -> None:
        now = time.time()
        tid = "t_fu_race_started"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        rpath.write_text("status: ok\nTurn 1\nDONE\n", encoding="utf-8")
        started_path = tdir / "started"
        failed_path = tdir / "failed_turn"
        started_path.write_text("old-turn", encoding="utf-8")
        failed_path.write_text("old-fail", encoding="utf-8")
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_furace",
                    "status": "completed",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 150,
                    "turn": 1,
                    "created_at": now - 30,
                    "last_active_at": now - 20,
                    "finished_at": now - 10,
                    "delete_after": now + 1800,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": None,
                },
            )
        )

        # Case 1: agent-send fails -> previous started & failed_turn markers are restored.
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": False, "status": "error", "message": "send failed"},
        ):
            fail_res = agent_runner.send_followup(task_id=tid, message="Try again", start_monitor=False)
        self.assertFalse(fail_res["ok"])
        self.assertEqual(started_path.read_text(encoding="utf-8"), "old-turn")
        self.assertEqual(failed_path.read_text(encoding="utf-8"), "old-fail")

        # Case 2: subagent touches `started` while agent-send is still returning -> must be preserved!
        def fake_fast_send(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            self.assertEqual(subcmd, "agent-send")
            self.assertFalse(started_path.exists())
            started_path.write_text("new-turn", encoding="utf-8")
            return {"ok": True, "status": "sent", "message": "sent"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_fast_send):
            ok_res = agent_runner.send_followup(task_id=tid, message="Run long tool", start_monitor=False)
        self.assertTrue(ok_res["ok"])
        self.assertTrue(started_path.is_file())
        self.assertEqual(started_path.read_text(encoding="utf-8"), "new-turn")
        self.assertFalse(failed_path.exists())

    def test_agent_mcp_slimmed_spawn_and_send_schemas(self) -> None:
        tools = {t["name"]: t for t in agent_mcp.get_agent_tools()}
        spawn_props = tools["spawn"]["inputSchema"]["properties"]
        self.assertEqual(set(spawn_props.keys()), {"dir", "dirs", "prompt", "role", "cleanup", "timeout_min"})
        self.assertEqual(spawn_props["dirs"]["type"], "array")
        self.assertEqual(spawn_props["dirs"]["items"]["type"], "string")
        for removed in ("model", "mcps", "first_activity_timeout_sec"):
            self.assertNotIn(removed, spawn_props)

        send_props = tools["send"]["inputSchema"]["properties"]
        self.assertEqual(set(send_props.keys()), {"task_id", "message", "timeout_min"})
        self.assertNotIn("first_activity_timeout_sec", send_props)

    def test_spawn_extra_dirs_dedup_validation_and_connect_folders_prompt(self) -> None:
        ws2 = self.root / "ws2"
        ws3 = self.root / "ws3"
        ws2.mkdir()
        ws3.mkdir()

        fake_dispatch = {
            "ok": True,
            "conv_id": "sidebar.conversation.c_dirs1",
            "title": "Multi-dir task",
            "injected_mcps": ["Gemini Shell Bridge"],
            "model_note": "",
            "message": "dispatched",
        }
        with mock.patch.object(agent_runner, "invoke_app_subcommand", return_value=fake_dispatch):
            res = agent_runner.spawn_task(
                workspace_dir=str(self.ws),
                extra_dirs=[str(ws2), str(self.ws), str(ws3), str(ws2)],
                prompt="Cross-repo refactor",
                start_monitor=False,
            )
        self.assertTrue(res["ok"])
        expected_dirs = [
            str(self.ws.resolve()),
            str(ws2.resolve()),
            str(ws3.resolve()),
        ]
        self.assertEqual(res["dirs"], expected_dirs)
        entry = agent_runner.load_ledger()["tasks"][res["task_id"]]
        self.assertEqual(entry["dirs"], expected_dirs)

        brief_text = Path(entry["brief_path"]).read_text(encoding="utf-8")
        self.assertIn(f"client:connect_folders(Paths={json.dumps(expected_dirs, ensure_ascii=False)})", brief_text)
        self.assertIn("Additional directories:", brief_text)
        self.assertIn("view_file", brief_text)

        # Non-existent extra directory must fail fast with ValueError.
        with self.assertRaises(ValueError):
            agent_runner.spawn_task(
                workspace_dir=str(self.ws),
                extra_dirs=[str(self.root / "missing_dir")],
                prompt="Fail fast",
                start_monitor=False,
            )

        # CLI --dirs (repeatable + comma-separated) forwards extra_dirs cleanly.
        from contextlib import redirect_stdout
        buf = io.StringIO()
        with mock.patch.object(agent_runner, "spawn_task", return_value=res) as m_spawn, \
             redirect_stdout(buf):
            rc = cli.main([
                "agent", "run",
                "--dir", str(self.ws),
                "--dirs", f"{ws2},{ws3}",
                "--dirs", str(ws2),
                "--json",
                "Cross-repo CLI",
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(m_spawn.call_args.kwargs["extra_dirs"], [str(ws2), str(ws3), str(ws2)])

        # Existing directory whose name contains a comma must not be split.
        comma_dir = self.root / "Work, 2027"
        comma_dir.mkdir()
        buf_comma = io.StringIO()
        with mock.patch.object(agent_runner, "spawn_task", return_value=res) as m_spawn_comma, \
             redirect_stdout(buf_comma):
            rc_comma = cli.main([
                "agent", "run",
                "--dir", str(self.ws),
                "--dirs", str(comma_dir),
                "--json",
                "Comma dir CLI",
            ])
        self.assertEqual(rc_comma, 0)
        self.assertEqual(m_spawn_comma.call_args.kwargs["extra_dirs"], [str(comma_dir)])

    def test_refresh_installed_harness_skills_updates_only_installed(self) -> None:
        fake_home = self.root / "home_refresh"
        claude_skill = fake_home / ".claude" / "skills" / "gsb-agent" / "SKILL.md"
        claude_skill.parent.mkdir(parents=True)
        claude_skill.write_text("# stale gsb-agent skill\n", encoding="utf-8")
        cursor_skill = fake_home / ".cursor" / "skills" / "gsb-agent" / "SKILL.md"

        first = agent_runner.refresh_installed_harness_skills(home_dir=fake_home)
        self.assertTrue(first["ok"])
        self.assertEqual(first["updated"], [str(claude_skill)])
        self.assertFalse(cursor_skill.exists())
        self.assertEqual(
            claude_skill.read_bytes(),
            agent_runner._skill_source_path().read_bytes(),
        )

        second = agent_runner.refresh_installed_harness_skills(home_dir=fake_home)
        self.assertTrue(second["ok"])
        self.assertEqual(second["updated"], [])
        self.assertIn(str(claude_skill), second["up_to_date"])

    def test_gemini_app_skill_only_harness_inspect_and_setup(self) -> None:
        fake_home = self.root / "home_gem_app"
        state_path = (
            fake_home
            / "Library"
            / "Application Support"
            / "gemini-shell-bridge"
            / "gemini-agent-skill-state.json"
        )

        before = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        by_id = {h["id"]: h for h in before["harnesses"]}
        self.assertIn("gemini_app", by_id)
        self.assertFalse(by_id["gemini_app"]["detected"])
        self.assertFalse(by_id["gemini_app"]["mcp_registered"])
        self.assertFalse(by_id["gemini_app"]["skill_installed"])
        self.assertFalse(by_id["gemini_app"]["registered"])

        def fake_sync(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            self.assertEqual(subcmd, "sync-skill")
            self.assertEqual(extra_args, ["--skill", "gsb-agent"])
            state_path.parent.mkdir(parents=True, exist_ok=True)
            state_path.write_text(
                json.dumps({"name": "gsb-agent", "installed": True, "content_sha": "abc"}),
                encoding="utf-8",
            )
            return {"ok": True, "status": "synced", "message": "synced"}

        with mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_sync):
            inst = agent_runner.setup_harnesses(
                clients=["gemini_app"],
                remove=False,
                home_dir=fake_home,
                gsb_command="/usr/local/bin/gsb",
            )
        self.assertTrue(inst["ok"])
        self.assertTrue(inst["clients"]["gemini_app"]["ok"])
        self.assertTrue(inst["clients"]["gemini_app"]["mcp_ok"])
        self.assertTrue(inst["clients"]["gemini_app"]["skill_ok"])
        self.assertEqual(inst["clients"]["gemini_app"]["mcp"], "skill-only (no MCP)")

        after = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        gem_after = {h["id"]: h for h in after["harnesses"]}["gemini_app"]
        self.assertFalse(gem_after["mcp_registered"])
        self.assertTrue(gem_after["skill_installed"])
        self.assertTrue(gem_after["registered"])

        rem = agent_runner.setup_harnesses(
            clients=["gemini_app"],
            remove=True,
            home_dir=fake_home,
            gsb_command="/usr/local/bin/gsb",
        )
        self.assertTrue(rem["ok"])
        self.assertFalse(state_path.exists())
        final = {h["id"]: h for h in agent_runner.inspect_harnesses(home_dir=fake_home)["harnesses"]}["gemini_app"]
        self.assertFalse(final["registered"])

    def test_gemini_app_home_dir_isolation_auto_detect_and_failure_propagation(self) -> None:
        fake_home = self.root / "home_gem_iso"
        (fake_home / "Applications" / "Gemini.app").mkdir(parents=True, exist_ok=True)

        insp = agent_runner.inspect_harnesses(home_dir=fake_home, gsb_command="/usr/local/bin/gsb")
        gem = {h["id"]: h for h in insp["harnesses"]}["gemini_app"]
        self.assertTrue(gem["detected"])

        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": False, "status": "error", "message": "AX denied"},
        ) as m_invoke:
            res = agent_runner.setup_harnesses(
                clients=None,
                remove=False,
                home_dir=fake_home,
                gsb_command="/usr/local/bin/gsb",
            )
        m_invoke.assert_called_once_with("sync-skill", ["--skill", "gsb-agent"], timeout=45.0)
        self.assertFalse(res["ok"])
        self.assertIn("gemini_app", res["clients"])
        detail = res["clients"]["gemini_app"]
        self.assertFalse(detail["ok"])
        self.assertTrue(detail["mcp_ok"])
        self.assertFalse(detail["skill_ok"])
        self.assertEqual(detail["skill"], "AX denied")

    def test_mcp_dispatch_spawn_legacy_fields_and_dirs_validation(self) -> None:
        srv = agent_mcp.AgentMcpServer()
        ws = self.root / "ws_dispatch"
        extra = self.root / "ws_extra"
        ws.mkdir(parents=True, exist_ok=True)
        extra.mkdir(parents=True, exist_ok=True)

        with mock.patch.object(
            agent_runner,
            "spawn_task",
            return_value={"ok": True, "task_id": "t_123", "status": "running"},
        ) as m_spawn, mock.patch.object(srv, "_watch_task") as m_watch:
            reply = srv._dispatch_tool(
                "spawn",
                {
                    "dir": str(ws),
                    "dirs": [str(extra)],
                    "prompt": "Audit module",
                    "role": "Reviewer",
                    "model": "Pro",
                    "mcps": ["@Gemini Shell Bridge"],
                    "cleanup": "after_done",
                    "timeout_min": 10,
                    "first_activity_timeout_sec": 120,
                },
            )
        self.assertFalse(reply.get("isError"))
        m_spawn.assert_called_once_with(
            workspace_dir=str(ws),
            extra_dirs=[str(extra)],
            prompt="Audit module",
            role="Reviewer",
            model="Pro",
            mcps=["@Gemini Shell Bridge"],
            cleanup="after_done",
            timeout_min=10,
            first_activity_timeout_sec=120,
        )
        m_watch.assert_called_once_with("t_123", 1)

        for bad_dirs in ("/tmp", [123], [""], ["   "]):
            with mock.patch.object(agent_runner, "spawn_task") as m_spawn_bad:
                bad_reply = srv._dispatch_tool(
                    "spawn",
                    {"dir": str(ws), "dirs": bad_dirs, "prompt": "Audit"},
                )
            self.assertTrue(bad_reply.get("isError"))
            m_spawn_bad.assert_not_called()

        with self.assertRaises(ValueError):
            agent_runner.spawn_task(workspace_dir="", prompt="Audit", start_monitor=False)
        with self.assertRaises(ValueError):
            agent_runner.spawn_task(workspace_dir="   ", prompt="Audit", start_monitor=False)
        with self.assertRaises(ValueError):
            agent_runner.spawn_task(workspace_dir=str(ws), extra_dirs=[""], prompt="Audit", start_monitor=False)


class TestMonitorNudgeAndDisappearedRace(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def _seed_running_task(self, tid: str, conv_id: str, base_now: float) -> Path:
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": conv_id,
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 150,
                    "started": True,
                    "started_at": base_now,
                    "reason": None,
                    "nudge_count": 0,
                    "nudge_sent_at": None,
                    "created_at": base_now,
                    "last_active_at": base_now,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        return rpath

    def test_idle_nudge_single_send_convergence_and_on_done_hook_env(self) -> None:
        cases = (
            ("blocked", None, "failed", "blocked"),
            ("partial", "status: ok\nDraft without sentinel\n", "completed", "partial"),
            ("ok", "status: ok\nFinal report\nDONE\n", "completed", "ok"),
        )
        for label, result_content, expected_status, expected_outcome in cases:
            with self.subTest(case=label):
                base_now = 1_700_000_000.0
                tid = f"t_nudge_{label}"
                conv_id = f"sidebar.conversation.c_nudge_{label}"
                rpath = self._seed_running_task(tid, conv_id, base_now)

                clock = [base_now + 30.0]
                probe_count = [0]
                send_calls: list[list[str]] = []
                popen_calls: list[tuple[list[str], dict[str, str]]] = []

                def fake_sleep(_sec: float) -> None:
                    clock[0] += 16.0

                def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
                    if subcmd == "agent-probe":
                        probe_count[0] += 1
                        # Write late content right during probe #5 (after >=45s post-nudge) so step 1
                        # doesn't short-circuit before testing the post-nudge convergence branch.
                        if probe_count[0] == 5 and result_content is not None:
                            rpath.write_text(result_content, encoding="utf-8")
                        return {"ok": True, "exists": True, "state": "idle"}
                    if subcmd == "agent-send":
                        send_calls.append(list(extra_args))
                        return {"ok": True, "conv_id": conv_id, "status": "sent", "message": "sent"}
                    raise AssertionError(f"unexpected subcmd: {subcmd}")

                def fake_popen(cmd, **kwargs):
                    popen_calls.append((list(cmd), dict(kwargs.get("env") or {})))
                    proc = mock.Mock()
                    proc.poll.return_value = 0
                    return proc

                with mock.patch.object(agent_runner.time, "time", side_effect=lambda: clock[0]), \
                     mock.patch.object(agent_runner.time, "sleep", side_effect=fake_sleep), \
                     mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
                     mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False), \
                     mock.patch.object(agent_runner.subprocess, "Popen", side_effect=fake_popen), \
                     mock.patch.dict(os.environ, {"GSB_AGENT_ON_DONE": "echo done"}, clear=False):
                    rc = agent_runner.run_monitor(tid)

                self.assertEqual(rc, 0)
                # Nudge must be sent exactly once (no duplicate spam on probes #3/#4/#5).
                self.assertEqual(len(send_calls), 1)
                self.assertIn("--prompt-file", send_calls[0])
                nudge_path = Path(send_calls[0][send_calls[0].index("--prompt-file") + 1])
                self.assertEqual(nudge_path.name, "nudge.md")
                self.assertTrue(nudge_path.is_file())
                self.assertEqual(stat.S_IMODE(nudge_path.stat().st_mode), 0o600)

                entry = agent_runner.load_ledger()["tasks"][tid]
                self.assertEqual(entry["nudge_count"], 1)
                self.assertEqual(entry["status"], expected_status)
                self.assertEqual(entry["outcome"], expected_outcome)

                # _run_on_done_hook must receive exact GSB_TASK_* & GSB_RESULT_PATH env vars.
                self.assertEqual(len(popen_calls), 1)
                cmd_argv, hook_env = popen_calls[0]
                self.assertEqual(cmd_argv, ["/bin/zsh", "-lc", "echo done"])
                self.assertEqual(hook_env["GSB_TASK_ID"], tid)
                self.assertEqual(hook_env["GSB_TASK_STATUS"], expected_status)
                self.assertEqual(hook_env["GSB_TASK_OUTCOME"], expected_outcome)
                self.assertEqual(hook_env["GSB_RESULT_PATH"], str(rpath))

    def test_disappeared_session_three_missing_probes_with_and_without_late_done(self) -> None:
        for label, write_late_done, expected_status, expected_outcome in (
            ("late_done", True, "completed", "ok"),
            ("no_result", False, "failed", "blocked"),
        ):
            with self.subTest(case=label):
                base_now = 1_700_000_000.0
                tid = f"t_missing_{label}"
                conv_id = f"sidebar.conversation.c_missing_{label}"
                rpath = self._seed_running_task(tid, conv_id, base_now)

                clock = [base_now + 30.0]
                probe_count = [0]

                def fake_sleep(_sec: float) -> None:
                    clock[0] += 16.0

                def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
                    self.assertEqual(subcmd, "agent-probe")
                    probe_count[0] += 1
                    if probe_count[0] == 3 and write_late_done:
                        rpath.write_text("status: ok\nLate DONE before delete\nDONE\n", encoding="utf-8")
                    return {"ok": True, "exists": False}

                with mock.patch.object(agent_runner.time, "time", side_effect=lambda: clock[0]), \
                     mock.patch.object(agent_runner.time, "sleep", side_effect=fake_sleep), \
                     mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
                     mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
                    rc = agent_runner.run_monitor(tid)

                self.assertEqual(rc, 0)
                self.assertEqual(probe_count[0], 3)
                entry = agent_runner.load_ledger()["tasks"][tid]
                self.assertEqual(entry["status"], expected_status)
                self.assertEqual(entry["outcome"], expected_outcome)


class TestDispatchServicePreflight(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.fake_bundle = self.root / "GeminiShellBridge.app"
        self.fake_bin = self.fake_bundle / "Contents" / "MacOS" / "GeminiShellBridge"
        self.fake_bin.parent.mkdir(parents=True, exist_ok=True)
        self.fake_bin.write_text("#!/bin/sh\n", encoding="utf-8")

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_agent_dispatch_fails_fast_when_approver_or_socket_down(self) -> None:
        with mock.patch.object(config, "APP_BUNDLE", self.fake_bundle), \
             mock.patch.object(config, "APP_BIN", self.fake_bin), \
             mock.patch.object(agent_runner.registrar, "gemini_running", return_value=True), \
             mock.patch.object(agent_runner.subprocess, "run") as m_run:
            # 1) Approver lock not held -> fails fast without spawning `open`
            with mock.patch.object(agent_runner, "_is_approver_lock_held", return_value=False), \
                 mock.patch.object(agent_runner, "_is_helper_socket_reachable", return_value=True):
                res = agent_runner.invoke_app_subcommand("agent-dispatch", ["--prompt", "hi"])
            self.assertFalse(res["ok"])
            self.assertIn("approver", res["message"].lower())
            m_run.assert_not_called()

            # 2) Approver running, helper socket unreachable -> fails fast without spawning `open`
            with mock.patch.object(agent_runner, "_is_approver_lock_held", return_value=True), \
                 mock.patch.object(agent_runner, "_is_helper_socket_reachable", return_value=False):
                res2 = agent_runner.invoke_app_subcommand("agent-dispatch", ["--prompt", "hi"])
            self.assertFalse(res2["ok"])
            self.assertIn("socket", res2["message"].lower())
            m_run.assert_not_called()

            # 3) Both ready -> invokes LaunchServices `open`
            def _fake_open(cmd, **_kw):
                rf = Path(cmd[cmd.index("--result-file") + 1])
                rf.write_text(json.dumps({"ok": True, "conv_id": "sidebar.conversation.c_ok"}), encoding="utf-8")
                return mock.Mock(returncode=0, stdout="", stderr="")

            m_run.side_effect = _fake_open
            with mock.patch.object(agent_runner, "_is_approver_lock_held", return_value=True), \
                 mock.patch.object(agent_runner, "_is_helper_socket_reachable", return_value=True):
                res3 = agent_runner.invoke_app_subcommand("agent-dispatch", ["--prompt", "hi"])
            self.assertTrue(res3["ok"])
            self.assertEqual(res3["conv_id"], "sidebar.conversation.c_ok")
            self.assertEqual(m_run.call_count, 1)

            # 4) Non-dispatch subcommands (e.g. agent-probe) bypass dispatch preflight
            with mock.patch.object(agent_runner, "_is_approver_lock_held", return_value=False), \
                 mock.patch.object(agent_runner, "_is_helper_socket_reachable", return_value=False):
                res4 = agent_runner.invoke_app_subcommand("agent-probe", ["--conv-id", "sidebar.conversation.c_ok"])
            self.assertTrue(res4["ok"])
            self.assertEqual(m_run.call_count, 2)

    def test_is_approver_lock_held_real_flock(self) -> None:
        import fcntl

        lock_path = config.DATA_DIR / "approver.lock"
        self.assertFalse(agent_runner._is_approver_lock_held())
        self.assertIsNone(config.read_approver_lock_pid())

        lock_path.write_text("999999\n", encoding="utf-8")
        self.assertFalse(agent_runner._is_approver_lock_held())
        self.assertIsNone(config.read_approver_lock_pid())

        fd = os.open(str(lock_path), os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertTrue(agent_runner._is_approver_lock_held())
            self.assertEqual(config.read_approver_lock_pid(), 999999)

            # Shared-lock probe must not interfere with an unlocked reader or block
            fcntl.flock(fd, fcntl.LOCK_UN)
            self.assertFalse(agent_runner._is_approver_lock_held())
            self.assertIsNone(config.read_approver_lock_pid())

            # Shared-lock probe succeeds concurrently with another shared lock
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            self.assertFalse(agent_runner._is_approver_lock_held())
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)

    def test_is_helper_socket_reachable_real_unix_socket(self) -> None:
        import socket
        import threading

        sock_path = config.DATA_DIR / "exec.sock"
        with mock.patch.object(config, "SOCKET_PATH", sock_path):
            # 1) Missing socket
            self.assertFalse(agent_runner._is_helper_socket_reachable(timeout=0.2))

            sock_path.write_text("", encoding="utf-8")

            # 2) Stale socket (connect raises ConnectionRefusedError)
            fake_stale = mock.MagicMock()
            fake_stale.connect.side_effect = ConnectionRefusedError("stale")
            with mock.patch.object(agent_runner.socket, "socket", return_value=fake_stale):
                self.assertFalse(agent_runner._is_helper_socket_reachable(timeout=0.2))
            fake_stale.close.assert_called_once()

            class _PairedClientSocket:
                def __init__(self, sock: socket.socket) -> None:
                    self._sock = sock

                def settimeout(self, t: float) -> None:
                    self._sock.settimeout(t)

                def connect(self, _addr: str) -> None:
                    return None

                def sendall(self, data: bytes) -> None:
                    self._sock.sendall(data)

                def recv(self, bufsize: int) -> bytes:
                    return self._sock.recv(bufsize)

                def close(self) -> None:
                    self._sock.close()

            # 3) Responding ping server over real AF_UNIX socketpair
            c_ok, s_ok = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                def _serve_ok() -> None:
                    try:
                        with s_ok:
                            req = s_ok.recv(4096)
                            if b'"op":"info"' in req:
                                s_ok.sendall(b'{"id":"ping","ok":true,"info":{"sandboxed":false}}\n')
                    except OSError:
                        pass

                t_ok = threading.Thread(target=_serve_ok, daemon=True)
                t_ok.start()
                with mock.patch.object(agent_runner.socket, "socket", return_value=_PairedClientSocket(c_ok)):
                    self.assertTrue(agent_runner._is_helper_socket_reachable(timeout=0.5))
                t_ok.join(timeout=1.0)
            finally:
                c_ok.close()
                s_ok.close()

            # 4) Hung / non-responding server times out and returns False
            c_hung, s_hung = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            release = threading.Event()
            try:
                def _serve_hung() -> None:
                    try:
                        with s_hung:
                            release.wait(timeout=1.0)
                    except OSError:
                        pass

                t_hung = threading.Thread(target=_serve_hung, daemon=True)
                t_hung.start()
                with mock.patch.object(agent_runner.socket, "socket", return_value=_PairedClientSocket(c_hung)):
                    self.assertFalse(agent_runner._is_helper_socket_reachable(timeout=0.15))
                release.set()
                t_hung.join(timeout=1.0)
            finally:
                c_hung.close()
                s_hung.close()


class TestPassiveActivityDetection(_IsolatedAgentEnvMixin, unittest.TestCase):
    def setUp(self) -> None:
        self.root = self.enter_isolated_env()
        self.ws = self.root / "ws"
        self.ws.mkdir(parents=True, exist_ok=True)

    def tearDown(self) -> None:
        self.leave_isolated_env()

    def test_defaults_and_prompts_remove_touch_started(self) -> None:
        self.assertEqual(agent_runner.DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC, 600)
        self.assertEqual(agent_runner.FIRST_ACTIVITY_WARN_SEC, 300)

        tdir = agent_runner.ensure_task_dir("t_prompt_clean")
        rpath = tdir / "result.md"
        brief = agent_runner.compose_task_prompt(
            workspace_dir=str(self.ws),
            prompt="Check code quality carefully",
            result_path=rpath,
            role="Reviewer",
        )
        self.assertNotIn("touch ", brief)
        self.assertEqual(agent_runner._extract_turn_anchor(brief), "Check code quality carefully")

        followup = agent_runner.compose_followup_prompt(
            message="Please refine the river bridge scene",
            result_path=rpath,
        )
        self.assertNotIn("touch ", followup)
        self.assertTrue(followup.strip().endswith("Please refine the river bridge scene"))
        self.assertEqual(agent_runner._extract_turn_anchor(followup), "Please refine the river bridge scene")

    def test_5m_warning_then_10m_stop_and_protect_on_stop_failure(self) -> None:
        base_now = 1_700_000_000.0
        tid = "t_warn_stop"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_ws1",
                    "dir": str(self.ws),
                    "dirs": [str(self.ws)],
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 30,
                    "first_activity_timeout_sec": 600,
                    "started": False,
                    "started_at": None,
                    "activity_warning": None,
                    "turn_anchor": "Refine all eight SVG scenes now",
                    "baseline_mtime": base_now - 10.0,
                    "reason": None,
                    "created_at": base_now,
                    "last_active_at": base_now,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        clock = [base_now + 305.0]
        calls: list[tuple[str, list[str]]] = []

        def fake_sleep(_sec: float) -> None:
            clock[0] += 300.0

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            calls.append((subcmd, list(extra_args)))
            if subcmd == "agent-probe":
                return {
                    "ok": True,
                    "conv_id": "sidebar.conversation.c_ws1",
                    "exists": True,
                    "state": "running",
                    "selected": False,
                    "has_reply": False,
                    "failed_turn": False,
                }
            if subcmd == "agent-stop":
                return {
                    "ok": False,
                    "conv_id": "sidebar.conversation.c_ws1",
                    "status": "stop_not_found",
                    "message": "Stop button not found",
                }
            raise AssertionError(f"unexpected subcmd: {subcmd}")

        with mock.patch.object(agent_runner.time, "time", side_effect=lambda: clock[0]), \
             mock.patch.object(agent_runner.time, "sleep", side_effect=fake_sleep), \
             mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor(tid)

        self.assertEqual(rc, 0)
        peek_calls = [args for cmd, args in calls if cmd == "agent-probe" and "--peek" in args]
        self.assertGreaterEqual(len(peek_calls), 2)
        self.assertIn("--anchor", peek_calls[0])
        self.assertIn("Refine all eight SVG scenes now", peek_calls[0])

        entry = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(entry["status"], "failed")
        self.assertEqual(entry["reason"], "stuck_at_start")
        self.assertIsNone(entry["activity_warning"])
        self.assertIn("stop_not_found", entry["error"])
        # Failed stop must protect conversation from automatic TTL deletion.
        self.assertEqual(entry["cleanup_policy"], "keep")
        self.assertIsNone(entry["delete_after"])

    def test_reply_activity_clears_warning_and_marks_started(self) -> None:
        base_now = 1_700_000_000.0
        tid = "t_reply_ok"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_rep1",
                    "dir": str(self.ws),
                    "dirs": [str(self.ws)],
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 600,
                    "started": False,
                    "started_at": None,
                    "activity_warning": "no activity detected after 300s",
                    "turn_anchor": "Please inspect compare_v1_vs_orig_8pairs.jpg",
                    "baseline_mtime": base_now - 10.0,
                    "reason": None,
                    "created_at": base_now,
                    "last_active_at": base_now,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        clock = [base_now + 320.0]

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            if subcmd == "agent-probe":
                # Simulate non-thinking reply detected after anchor; then write DONE on next sleep.
                return {
                    "ok": True,
                    "conv_id": "sidebar.conversation.c_rep1",
                    "exists": True,
                    "state": "running",
                    "selected": True,
                    "has_reply": True,
                    "failed_turn": False,
                }
            raise AssertionError(f"should not call {subcmd}")

        def fake_sleep(_sec: float) -> None:
            rpath.write_text("status: ok\nCompleted\nDONE\n", encoding="utf-8")

        with mock.patch.object(agent_runner.time, "time", side_effect=lambda: clock[0]), \
             mock.patch.object(agent_runner.time, "sleep", side_effect=fake_sleep), \
             mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            rc = agent_runner.run_monitor(tid)

        self.assertEqual(rc, 0)
        entry = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(entry["status"], "completed")
        self.assertTrue(entry["started"])
        self.assertIsNone(entry["activity_warning"])

    def test_workspace_mtime_and_audit_log_count_as_passive_started(self) -> None:
        base_now = time.time()
        tid = "t_passive_ws"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        baseline = agent_runner._snapshot_workspace_activity([str(self.ws)])
        self.assertFalse(
            agent_runner._is_task_started(
                tdir, rpath, base_now, task_id=tid, dirs=[str(self.ws)], baseline_mtime=baseline, check_passive=True
            )
        )

        # Workspace file write triggers started (even without shell.exec or approval popup).
        asset = self.ws / "bg_new.jpg"
        asset.write_bytes(b"img")
        future_ts = max(base_now + 5.0, baseline + 5.0)
        os.utime(asset, (future_ts, future_ts))
        self.assertTrue(
            agent_runner._is_task_started(
                tdir, rpath, base_now, task_id=tid, dirs=[str(self.ws)], baseline_mtime=baseline, check_passive=True
            )
        )

        # Audit log entry matching taskId also triggers started cleanly.
        tid2 = "t_passive_audit"
        tdir2 = agent_runner.ensure_task_dir(tid2)
        audit_path = self.root / "logs" / "audit.jsonl"
        audit_path.parent.mkdir(parents=True, exist_ok=True)
        from datetime import datetime, timezone
        iso_now = datetime.fromtimestamp(base_now + 2.0, tz=timezone.utc).isoformat()
        audit_path.write_text(
            json.dumps({"event": "shell.exec", "taskId": tid2, "ts": iso_now}) + "\n",
            encoding="utf-8",
        )
        with mock.patch.object(agent_runner.config, "AUDIT_LOG", audit_path):
            self.assertTrue(
                agent_runner._is_task_started(
                    tdir2, tdir2 / "result.md", base_now, task_id=tid2, check_passive=True
                )
            )

    def test_extract_turn_anchor_skips_trivial_tail_lines(self) -> None:
        text = "Please inspect ContourMap.tsx and report risks\nDONE\n----\n```\n"
        self.assertEqual(
            agent_runner._extract_turn_anchor(text),
            "Please inspect ContourMap.tsx and report risks",
        )

    def test_short_30s_timeout_emits_warning_at_15s_and_stage2_protects_on_stop_fail(self) -> None:
        base_now = 1_700_000_000.0
        tid = "t_warn_30s"
        tdir = agent_runner.ensure_task_dir(tid)
        rpath = tdir / "result.md"
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid,
                {
                    "task_id": tid,
                    "conv_id": "sidebar.conversation.c_w30",
                    "dir": str(self.ws),
                    "dirs": [str(self.ws)],
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 15,
                    "first_activity_timeout_sec": 30,
                    "started": False,
                    "started_at": None,
                    "activity_warning": None,
                    "turn_anchor": "",
                    "baseline_mtime": base_now - 5.0,
                    "reason": None,
                    "created_at": base_now,
                    "last_active_at": base_now,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(rpath),
                    "runner_pid": os.getpid(),
                },
            )
        )
        clock = [base_now + 16.0]

        def fake_sleep(_sec: float) -> None:
            clock[0] += 16.0

        def fake_ax(subcmd: str, extra_args: list[str], *, timeout: float = 45.0) -> dict:
            if subcmd == "agent-stop":
                return {"ok": True, "status": "idle"}
            return {"ok": True, "exists": True, "state": "running"}

        with mock.patch.object(agent_runner.time, "time", side_effect=lambda: clock[0]), \
             mock.patch.object(agent_runner.time, "sleep", side_effect=fake_sleep), \
             mock.patch.object(agent_runner, "invoke_app_subcommand", side_effect=fake_ax), \
             mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            agent_runner.run_monitor(tid)
        # Warning should have been written before finalization cleared it.
        entry = agent_runner.load_ledger()["tasks"][tid]
        self.assertEqual(entry["status"], "failed")
        self.assertEqual(entry["reason"], "stuck_at_start")

        # Stage-2 hard timeout with failed stop must protect cleanup.
        tid2 = "t_stage2_stop_fail"
        tdir2 = agent_runner.ensure_task_dir(tid2)
        agent_runner.mutate_ledger(
            lambda tasks: tasks.__setitem__(
                tid2,
                {
                    "task_id": tid2,
                    "conv_id": "sidebar.conversation.c_s2f",
                    "dir": str(self.ws),
                    "dirs": [str(self.ws)],
                    "status": "running",
                    "cleanup_policy": "ttl:30m",
                    "timeout_min": 2,
                    "first_activity_timeout_sec": 60,
                    "started": True,
                    "started_at": base_now,
                    "reason": None,
                    "created_at": base_now - 200.0,
                    "last_active_at": base_now - 200.0,
                    "finished_at": None,
                    "delete_after": None,
                    "cleaned_at": None,
                    "result_path": str(tdir2 / "result.md"),
                    "runner_pid": os.getpid(),
                },
            )
        )
        with mock.patch.object(
            agent_runner,
            "invoke_app_subcommand",
            return_value={"ok": False, "status": "switch_failed"},
        ), mock.patch.object(agent_runner, "_is_prevent_sleep_enabled", return_value=False):
            agent_runner.run_monitor(tid2)
        e2 = agent_runner.load_ledger()["tasks"][tid2]
        self.assertEqual(e2["status"], "timed_out")
        self.assertEqual(e2["cleanup_policy"], "keep")
        self.assertIsNone(e2["delete_after"])
        self.assertIn("switch_failed", e2["error"])


if __name__ == "__main__":
    unittest.main()
