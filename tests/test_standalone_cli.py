#!/usr/bin/env python3
"""Unit tests for standalone .app bundled runtime, gsb CLI symlink, and JSON status."""
from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

from src import cli, config  # noqa: E402


class TestStandaloneAppAndCli(unittest.TestCase):
    def test_install_and_uninstall_cli_symlink_safety(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bin_dir = Path(td) / "bin"
            fake_gsb = Path(td) / "GeminiShellBridge.app" / "Contents" / "Resources" / "runtime" / "bin" / "gsb"
            fake_gsb.parent.mkdir(parents=True, exist_ok=True)
            fake_gsb.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            os.chmod(fake_gsb, 0o755)

            with mock.patch.object(cli, "resolve_cli_link_target", return_value=fake_gsb):
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = cli.cmd_install_cli(str(bin_dir), as_json=True)
                self.assertEqual(rc, 0)
                payload = json.loads(buf.getvalue())
                self.assertTrue(payload["ok"])
                self.assertTrue(payload["installed"])
                self.assertEqual(Path(payload["target"]).resolve(), fake_gsb.resolve())

                # Uninstall removes our symlink cleanly
                buf2 = io.StringIO()
                with redirect_stdout(buf2):
                    rc2 = cli.cmd_uninstall_cli(str(bin_dir), as_json=True)
                self.assertEqual(rc2, 0)
                self.assertTrue(json.loads(buf2.getvalue())["removed"])
                self.assertFalse((bin_dir / "gsb").exists())

                # Refuses to overwrite a regular non-symlink file
                regular = bin_dir / "gsb"
                regular.write_text("user binary", encoding="utf-8")
                self.assertEqual(cli.cmd_install_cli(str(bin_dir), as_json=True), 1)
                self.assertEqual(cli.cmd_uninstall_cli(str(bin_dir), as_json=True), 1)
                self.assertEqual(regular.read_text(encoding="utf-8"), "user binary")
                regular.unlink()

                # Refuses to remove a symlink pointing to an unrelated binary
                other_bin = Path(td) / "other_tool"
                other_bin.write_text("#!/bin/sh\n", encoding="utf-8")
                os.symlink(str(other_bin), str(regular))
                self.assertEqual(cli.cmd_uninstall_cli(str(bin_dir), as_json=True), 1)
                self.assertTrue(regular.is_symlink())

    def test_status_json_output_schema(self) -> None:
        buf = io.StringIO()
        with mock.patch.object(cli.registrar, "inspect_registration", return_value=None), \
             mock.patch.object(cli, "agent_running", return_value=False), \
             mock.patch.object(cli, "ping_helper", return_value=None), \
             mock.patch.object(cli, "latest_approver_log_trust", return_value=None), \
             mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None), \
             redirect_stdout(buf):
            rc = cli.main(["status", "--json"])
        self.assertEqual(rc, 0)
        data = json.loads(buf.getvalue())
        for key in (
            "version",
            "bundled",
            "app_bundle",
            "helper_running",
            "socket_reachable",
            "approver_running",
            "remote",
            "preregister",
            "cli_link",
        ):
            self.assertIn(key, data)

    def test_remote_status_json_output(self) -> None:
        buf = io.StringIO()
        with mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None), \
             mock.patch.object(cli.bridge_http, "load_remote_config", return_value={}), \
             redirect_stdout(buf):
            rc = cli.main(["remote", "status", "--json"])
        self.assertEqual(rc, 0)
        data = json.loads(buf.getvalue())
        self.assertFalse(data["running"])
        self.assertIsNone(data["state"])

    def test_bundled_app_gsb_entrypoint_detects_bundled_mode(self) -> None:
        bundled_gsb = REPO_DIR / "app" / "GeminiShellBridge.app" / "Contents" / "Resources" / "runtime" / "bin" / "gsb"
        if not bundled_gsb.is_file():
            self.skipTest("GeminiShellBridge.app not built in workspace")
        res = subprocess.run(
            [str(bundled_gsb), "status", "--json"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        data = json.loads(res.stdout)
        self.assertTrue(data["bundled"])
        self.assertEqual(
            Path(data["app_bundle"]).resolve(),
            (REPO_DIR / "app" / "GeminiShellBridge.app").resolve(),
        )


if __name__ == "__main__":
    unittest.main()
