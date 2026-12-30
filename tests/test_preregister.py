#!/usr/bin/env python3
"""Unit tests for MCP pre-registration config & CLI."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

from src import cli, config  # noqa: E402


class TestMcpPreregisterCli(unittest.TestCase):
    def test_preregister_crud_and_legacy_migration(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "mcp-preregister.json"
            with mock.patch.object(config, "MCP_PREREGISTER_FILE", cfg_path):
                # Default config
                default = cli.load_preregister_config()
                self.assertTrue(default["enabled"])
                self.assertEqual(default["mode"], "smart")
                self.assertTrue(default["prefill_shell_skill"])
                self.assertEqual(default["mcps"], [{"name": config.SERVER_NAME, "enabled": True}])
                self.assertNotIn("conversations", default)

                # Add a second MCP (strips leading '@')
                self.assertEqual(cli.main(["preregister", "add", "@Keenable", "Web", "Search"]), 0)
                saved = json.loads(cfg_path.read_text(encoding="utf-8"))
                names = [m["name"] for m in saved["mcps"]]
                self.assertEqual(names, ["Gemini Shell Bridge", "Keenable Web Search"])
                self.assertTrue(saved["mcps"][1]["enabled"])

                # Mode command: view, switch to always, switch back to smart, reject invalid
                self.assertEqual(cli.main(["preregister", "mode"]), 0)
                self.assertEqual(cli.main(["preregister", "mode", "always"]), 0)
                self.assertEqual(cli.load_preregister_config()["mode"], "always")
                self.assertEqual(cli.main(["preregister", "mode", "smart"]), 0)
                self.assertEqual(cli.load_preregister_config()["mode"], "smart")
                self.assertEqual(cli.main(["preregister", "mode", "invalid_mode"]), 2)
                self.assertEqual(cli.load_preregister_config()["mode"], "smart")

                # Shell skill prefill command: view, off, on, reject invalid
                self.assertEqual(cli.main(["preregister", "skill"]), 0)
                self.assertEqual(cli.main(["preregister", "skill", "off"]), 0)
                self.assertFalse(cli.load_preregister_config()["prefill_shell_skill"])
                self.assertEqual(cli.main(["preregister", "skill", "on"]), 0)
                self.assertTrue(cli.load_preregister_config()["prefill_shell_skill"])
                self.assertEqual(cli.main(["preregister", "skill", "maybe"]), 2)
                self.assertTrue(cli.load_preregister_config()["prefill_shell_skill"])

                # Toggle specific MCP & global enabled
                self.assertEqual(cli.main(["preregister", "toggle", "Keenable", "Web", "Search"]), 0)
                self.assertFalse(cli.load_preregister_config()["mcps"][1]["enabled"])
                self.assertEqual(cli.main(["preregister", "toggle"]), 0)
                self.assertFalse(cli.load_preregister_config()["enabled"])

                # Legacy keys on disk (unknown mode/conversations/fingerprints/epoch) fall back cleanly
                cfg_path.write_text(
                    json.dumps({
                        "version": 1,
                        "enabled": True,
                        "mode": "every_send",
                        "mcps": [{"name": "Gemini Shell Bridge", "enabled": True, "epoch": 5}],
                        "conversations": {"sidebar.conversation.c_old": {"Gemini Shell Bridge": 5}},
                        "fingerprints": {"gemini shell bridge": "local:abc"},
                    }),
                    encoding="utf-8",
                )
                migrated = cli.load_preregister_config()
                self.assertEqual(migrated["mcps"], [{"name": "Gemini Shell Bridge", "enabled": True}])
                self.assertEqual(migrated["mode"], "smart")
                self.assertNotIn("conversations", migrated)

                # Remove MCP
                self.assertEqual(cli.main(["preregister", "add", "Keenable", "Web", "Search"]), 0)
                self.assertEqual(cli.main(["preregister", "remove", "Keenable", "Web", "Search"]), 0)
                self.assertEqual(
                    [m["name"] for m in cli.load_preregister_config()["mcps"]],
                    ["Gemini Shell Bridge"],
                )
                self.assertEqual(cli.main(["preregister", "remove", "DoesNotExist"]), 1)

    def test_stable_designated_requirement_detection(self) -> None:
        self.assertTrue(
            cli._is_stable_designated_requirement(
                'identifier "com.gemini-shell-bridge.app" and certificate leaf = H"628c13cf712198ccfc3f20a10a7c38ac07ec2735"'
            )
        )
        self.assertTrue(
            cli._is_stable_designated_requirement(
                'identifier "com.gemini-shell-bridge.app" and anchor apple generic and certificate leaf[subject.OU] = ABCDE12345'
            )
        )
        self.assertFalse(
            cli._is_stable_designated_requirement(
                'cdhash H"7f6dad555ad04f8af3b26a675b80e6497bec36f1" or cdhash H"5d6a8807404592ff541c65ff10fdb2f5f45d6197"'
            )
        )
        self.assertFalse(cli._is_stable_designated_requirement(""))

    def test_preregister_edge_cases_and_corrupted_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "mcp-preregister.json"
            with mock.patch.object(config, "MCP_PREREGISTER_FILE", cfg_path):
                # Empty / '@' only names return 2
                self.assertEqual(cli.main(["preregister", "add", "@@@"]), 2)
                self.assertEqual(cli.main(["preregister", "remove", "   "]), 2)

                # Status command works cleanly
                self.assertEqual(cli.main(["preregister", "status"]), 0)

                # Add, disable, then re-add should re-enable
                self.assertEqual(cli.main(["preregister", "add", "Keenable Web Search"]), 0)
                self.assertEqual(cli.main(["preregister", "toggle", "Keenable", "Web", "Search"]), 0)
                snap = cli.load_preregister_config()
                keenable = [m for m in snap["mcps"] if m["name"] == "Keenable Web Search"][0]
                self.assertFalse(keenable["enabled"])

                self.assertEqual(cli.main(["preregister", "add", "keenable web search"]), 0)
                snap2 = cli.load_preregister_config()
                keenable2 = [m for m in snap2["mcps"] if m["name"] == "Keenable Web Search"][0]
                self.assertTrue(keenable2["enabled"])

                # Toggle on non-existent MCP returns 1
                self.assertEqual(cli.main(["preregister", "toggle", "MissingMCP"]), 1)

                # Corrupted JSON: write operations MUST fail (rc=1) and NOT overwrite the file
                corrupted = "{not valid json"
                cfg_path.write_text(corrupted, encoding="utf-8")
                self.assertEqual(cli.main(["preregister", "add", "Linear"]), 1)
                self.assertEqual(cli.main(["preregister", "toggle"]), 1)
                self.assertEqual(cli.main(["preregister", "remove", "Linear"]), 1)
                self.assertEqual(cfg_path.read_text(encoding="utf-8"), corrupted)
                # Read-only status remains resilient
                self.assertEqual(cli.main(["preregister", "status"]), 0)

    def test_cmd_install_stable_certificate_preserves_tcc_vs_adhoc_resets(self) -> None:
        stable_req = 'identifier "com.gemini-shell-bridge.app" and certificate leaf = H"628c13cf712198ccfc3f20a10a7c38ac07ec2735"'
        adhoc_req_old = 'cdhash H"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'
        adhoc_req_new = 'cdhash H"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'

        for label, reqs, expect_tcc_reset in (
            ("stable_cert", [stable_req, stable_req], False),
            ("adhoc_changed", [adhoc_req_old, adhoc_req_new], True),
        ):
            with tempfile.TemporaryDirectory() as td:
                td_path = Path(td)
                fake_entry = td_path / "bridge_mcp.py"
                fake_entry.write_text("#!/usr/bin/env python3\n", encoding="utf-8")
                run_calls: list[list[str]] = []

                def fake_run(cmd, check=False):
                    run_calls.append(list(cmd))
                    return mock.Mock(returncode=0, stdout="", stderr="")

                with ExitStack() as stack:
                    for attr, val in (
                        ("DATA_DIR", td_path / "data"),
                        ("BACKUP_DIR", td_path / "backups"),
                        ("LOG_DIR", td_path / "logs"),
                        ("LAUNCH_AGENTS_DIR", td_path / "agents"),
                        ("DEFAULT_CLI_LINK_DIR", td_path / "bin"),
                        ("DEFAULT_CLI_LINK", td_path / "bin" / "gsb"),
                        ("GEMINI_STORE", td_path / "missing.store"),
                        ("BRIDGE_ENTRYPOINT", fake_entry),
                        ("APPROVER_LOG", td_path / "logs" / "approver.log"),
                        ("LEGACY_APPROVER_PLIST", td_path / "agents" / "legacy.plist"),
                    ):
                        stack.enter_context(mock.patch.object(config, attr, val))
                    stack.enter_context(mock.patch.object(cli, "agent_running", return_value=False))
                    stack.enter_context(mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None))
                    stack.enter_context(mock.patch.object(cli, "bootout_agent"))
                    stack.enter_context(mock.patch.object(cli, "app_update_reason", return_value="version changed"))
                    stack.enter_context(mock.patch.object(cli, "_read_designated_requirement", side_effect=reqs))
                    stack.enter_context(mock.patch.object(cli, "run", side_effect=fake_run))
                    stack.enter_context(mock.patch.object(cli, "render_template"))
                    stack.enter_context(mock.patch.object(cli, "bootstrap_agent"))
                    stack.enter_context(mock.patch.object(cli, "wait_for_helper_socket", return_value=True))
                    stack.enter_context(mock.patch.object(cli, "_restore_remote_after_install"))
                    rc = cli.cmd_install(rebuild=False, skip_fda=True)
                    self.assertEqual(rc, 0, msg=label)
                    tcc_cmds = [c for c in run_calls if c and c[0] == "tccutil"]
                    if expect_tcc_reset:
                        self.assertEqual(len(tcc_cmds), 1, msg=label)
                        self.assertEqual(tcc_cmds[0][:3], ["tccutil", "reset", "Accessibility"])
                    else:
                        self.assertEqual(tcc_cmds, [], msg=label)

    def test_keep_approver_defers_app_rebuild_while_running(self) -> None:
        for label, approver_launchd_running in (
            ("launchd_running", True),
            ("direct_app_launch", False),
        ):
            with tempfile.TemporaryDirectory() as td:
                td_path = Path(td)
                fake_entry = td_path / "gemini-shell-bridge-mcp"
                fake_entry.write_text("#!/bin/sh\n", encoding="utf-8")
                fake_entry.chmod(0o755)
                run_calls: list[list[str]] = []

                def fake_run(cmd, *args, **kwargs):
                    run_calls.append(list(cmd))
                    return mock.Mock(returncode=0, stdout="", stderr="")

                def fake_agent_running(agent_label: str) -> bool:
                    return approver_launchd_running and agent_label == config.APPROVER_LABEL

                with ExitStack() as stack:
                    for attr, val in (
                        ("DATA_DIR", td_path / "data"),
                        ("BACKUP_DIR", td_path / "backups"),
                        ("LOG_DIR", td_path / "logs"),
                        ("LAUNCH_AGENTS_DIR", td_path / "agents"),
                        ("DEFAULT_CLI_LINK_DIR", td_path / "bin"),
                        ("DEFAULT_CLI_LINK", td_path / "bin" / "gsb"),
                        ("GEMINI_STORE", td_path / "missing.store"),
                        ("BRIDGE_ENTRYPOINT", fake_entry),
                        ("APPROVER_LOG", td_path / "logs" / "approver.log"),
                        ("LEGACY_APPROVER_PLIST", td_path / "agents" / "legacy.plist"),
                    ):
                        stack.enter_context(mock.patch.object(config, attr, val))
                    stack.enter_context(mock.patch.object(cli, "agent_running", side_effect=fake_agent_running))
                    stack.enter_context(mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None))
                    stack.enter_context(mock.patch.object(cli, "bootout_agent"))
                    stack.enter_context(mock.patch.object(cli, "app_update_reason", return_value="version changed"))
                    stack.enter_context(mock.patch.object(cli, "run", side_effect=fake_run))
                    stack.enter_context(mock.patch.object(cli, "render_template"))
                    stack.enter_context(mock.patch.object(cli, "bootstrap_agent"))
                    stack.enter_context(mock.patch.object(cli, "wait_for_helper_socket", return_value=True))
                    stack.enter_context(mock.patch.object(cli, "_restore_remote_after_install"))
                    rc = cli.cmd_install(rebuild=False, skip_fda=True, keep_approver=True)
                    self.assertEqual(rc, 0, msg=label)
                    self.assertFalse(any(str(config.APP_BUILD_SCRIPT) in c for c in run_calls), msg=label)
                    self.assertFalse(any(c and c[0] == "tccutil" for c in run_calls), msg=label)


if __name__ == "__main__":
    unittest.main()
