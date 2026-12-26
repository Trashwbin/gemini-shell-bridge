#!/usr/bin/env python3
"""Unit tests for per-conversation MCP pre-registration config & epoch CLI."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

from src import cli, config  # noqa: E402


class TestMcpPreregisterCli(unittest.TestCase):
    def test_preregister_crud_mode_bump_and_clear(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "mcp-preregister.json"
            with mock.patch.object(config, "MCP_PREREGISTER_FILE", cfg_path):
                # Default config
                default = cli.load_preregister_config()
                self.assertTrue(default["enabled"])
                self.assertEqual(default["mode"], "on_send")
                self.assertEqual(default["mcps"][0]["name"], config.SERVER_NAME)
                self.assertEqual(default["mcps"][0]["epoch"], 1)

                # Add a second MCP (strips leading '@')
                self.assertEqual(cli.main(["preregister", "add", "@Keenable", "Web", "Search"]), 0)
                saved = json.loads(cfg_path.read_text(encoding="utf-8"))
                names = [m["name"] for m in saved["mcps"]]
                self.assertEqual(names, ["Gemini Shell Bridge", "Keenable Web Search"])
                self.assertEqual(saved["mcps"][1]["epoch"], 1)

                # Bump single MCP epoch
                self.assertEqual(cli.main(["preregister", "bump", "Gemini", "Shell", "Bridge"]), 0)
                saved = json.loads(cfg_path.read_text(encoding="utf-8"))
                self.assertEqual(saved["mcps"][0]["epoch"], 2)
                self.assertEqual(saved["mcps"][1]["epoch"], 1)

                # Bump all MCP epochs
                self.assertEqual(cli.main(["preregister", "bump"]), 0)
                saved = json.loads(cfg_path.read_text(encoding="utf-8"))
                self.assertEqual(saved["mcps"][0]["epoch"], 3)
                self.assertEqual(saved["mcps"][1]["epoch"], 2)

                # Switch mode
                self.assertEqual(cli.main(["preregister", "mode", "prefill"]), 0)
                self.assertEqual(cli.load_preregister_config()["mode"], "prefill")
                self.assertEqual(cli.main(["preregister", "mode", "invalid"]), 2)

                # Toggle specific MCP & global enabled
                self.assertEqual(cli.main(["preregister", "toggle", "Keenable", "Web", "Search"]), 0)
                self.assertFalse(cli.load_preregister_config()["mcps"][1]["enabled"])
                self.assertEqual(cli.main(["preregister", "toggle"]), 0)
                self.assertFalse(cli.load_preregister_config()["enabled"])

                # Seed conversations and clear
                data = cli.load_preregister_config()
                data["conversations"]["sidebar.conversation.c_demo"] = {"Gemini Shell Bridge": 3}
                data["conversation_updated_at"]["sidebar.conversation.c_demo"] = 12345.0
                cli.save_preregister_config(data)
                self.assertEqual(cli.main(["preregister", "clear"]), 0)
                cleared = cli.load_preregister_config()
                self.assertEqual(cleared["conversations"], {})
                self.assertEqual(cleared["conversation_updated_at"], {})

                # Remove MCP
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


if __name__ == "__main__":
    unittest.main()
