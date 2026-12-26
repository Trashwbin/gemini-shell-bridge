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
        self.assertEqual(out["skipped_count"], 1)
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
             mock.patch("os.path.isfile", return_value=False):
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
             mock.patch("os.path.isfile", return_value=False):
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


if __name__ == "__main__":
    unittest.main()
