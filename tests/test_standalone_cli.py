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
from contextlib import ExitStack, redirect_stderr, redirect_stdout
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
        bundled_app = REPO_DIR / "app" / "GeminiShellBridge.app"
        bundled_gsb = bundled_app / "Contents" / "Resources" / "runtime" / "bin" / "gsb"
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
        self.assertEqual(Path(data["app_bundle"]).resolve(), bundled_app.resolve())
        # Running bundled Python MUST NOT write __pycache__ inside the signed .app bundle.
        pycache = bundled_app / "Contents" / "Resources" / "runtime" / "src" / "__pycache__"
        self.assertFalse(pycache.exists(), f"unexpected __pycache__ written inside signed bundle: {pycache}")
        verify = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundled_app)],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        self.assertEqual(verify.returncode, 0, msg=verify.stderr)

    def test_bundled_app_install_rejects_rebuild_without_stopping_agents(self) -> None:
        with mock.patch.object(config, "IS_BUNDLED_APP", True), \
             mock.patch.object(cli, "bootout_agent") as m_bootout:
            rc = cli.cmd_install(rebuild=True, skip_fda=True)
            self.assertEqual(rc, 2)
            m_bootout.assert_not_called()

    def test_cmd_panel_invokes_open_new_instance(self) -> None:
        with mock.patch.object(config, "APP_BUNDLE", REPO_DIR), \
             mock.patch.object(config, "APP_BIN", REPO_DIR / "bin" / "gsb"), \
             mock.patch.object(cli, "agent_running", return_value=True), \
             mock.patch.object(cli, "run", return_value=mock.Mock(returncode=0, stdout="", stderr="")) as m_run:
            rc = cli.cmd_panel()
            self.assertEqual(rc, 0)
            m_run.assert_called_once_with(["open", "-n", "-a", str(REPO_DIR)])


    def test_build_parser_default_prog_is_gsb(self) -> None:
        with mock.patch.dict(cli.os.environ, {}, clear=False):
            cli.os.environ.pop("GSB_CLI_PROG", None)
            parser = cli.build_parser()
            self.assertEqual(parser.prog, "gsb")

    def test_cmd_install_auto_installs_cli_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            data_dir = Path(td) / "data"
            log_dir = data_dir / "logs"
            launch_dir = Path(td) / "LaunchAgents"
            link_dir = Path(td) / "local" / "bin"
            fake_gsb = Path(td) / "GeminiShellBridge.app" / "Contents" / "Resources" / "runtime" / "bin" / "gsb"
            fake_gsb.parent.mkdir(parents=True, exist_ok=True)
            fake_gsb.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            os.chmod(fake_gsb, 0o755)
            out = io.StringIO()
            err = io.StringIO()
            with ExitStack() as stack:
                for attr, val in (
                    ("IS_BUNDLED_APP", False),
                    ("DATA_DIR", data_dir),
                    ("LOG_DIR", log_dir),
                    ("LAUNCH_AGENTS_DIR", launch_dir),
                    ("HELPER_PLIST", launch_dir / "helper.plist"),
                    ("APPROVER_PLIST", launch_dir / "approver.plist"),
                    ("LEGACY_APPROVER_PLIST", launch_dir / "legacy.plist"),
                    ("DEFAULT_CLI_LINK_DIR", link_dir),
                    ("DEFAULT_CLI_LINK", link_dir / "gsb"),
                    ("BRIDGE_ENTRYPOINT", fake_gsb),
                ):
                    stack.enter_context(mock.patch.object(config, attr, val))
                stack.enter_context(mock.patch.object(cli, "resolve_cli_link_target", return_value=fake_gsb))
                stack.enter_context(mock.patch.object(cli, "agent_running", return_value=False))
                stack.enter_context(mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None))
                stack.enter_context(mock.patch.object(cli, "bootout_agent"))
                stack.enter_context(mock.patch.object(cli, "bootstrap_agent"))
                stack.enter_context(mock.patch.object(cli, "render_template"))
                stack.enter_context(mock.patch.object(cli, "app_update_reason", return_value=None))
                stack.enter_context(mock.patch.object(cli, "wait_for_helper_socket", return_value=True))
                stack.enter_context(mock.patch.dict(cli.os.environ, {"PATH": "/usr/bin:/bin"}, clear=False))
                stack.enter_context(redirect_stdout(out))
                stack.enter_context(redirect_stderr(err))
                rc = cli.cmd_install(skip_fda=True)
            self.assertEqual(rc, 0, msg=err.getvalue())
            link_path = link_dir / "gsb"
            self.assertTrue(link_path.is_symlink())
            self.assertEqual(link_path.resolve(), fake_gsb.resolve())
            self.assertIn("cli       : installed", out.getvalue())
            self.assertIn("PATH", out.getvalue())

    def test_cmd_install_warns_and_skips_non_symlink_cli_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            data_dir = Path(td) / "data"
            log_dir = data_dir / "logs"
            launch_dir = Path(td) / "LaunchAgents"
            link_dir = Path(td) / "local" / "bin"
            link_dir.mkdir(parents=True, exist_ok=True)
            regular = link_dir / "gsb"
            regular.write_text("user binary", encoding="utf-8")
            out = io.StringIO()
            err = io.StringIO()
            with ExitStack() as stack:
                for attr, val in (
                    ("IS_BUNDLED_APP", False),
                    ("DATA_DIR", data_dir),
                    ("LOG_DIR", log_dir),
                    ("LAUNCH_AGENTS_DIR", launch_dir),
                    ("HELPER_PLIST", launch_dir / "helper.plist"),
                    ("APPROVER_PLIST", launch_dir / "approver.plist"),
                    ("LEGACY_APPROVER_PLIST", launch_dir / "legacy.plist"),
                    ("DEFAULT_CLI_LINK_DIR", link_dir),
                    ("DEFAULT_CLI_LINK", regular),
                    ("BRIDGE_ENTRYPOINT", regular),
                ):
                    stack.enter_context(mock.patch.object(config, attr, val))
                stack.enter_context(mock.patch.object(cli, "agent_running", return_value=False))
                stack.enter_context(mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None))
                stack.enter_context(mock.patch.object(cli, "bootout_agent"))
                stack.enter_context(mock.patch.object(cli, "bootstrap_agent"))
                stack.enter_context(mock.patch.object(cli, "render_template"))
                stack.enter_context(mock.patch.object(cli, "app_update_reason", return_value=None))
                stack.enter_context(mock.patch.object(cli, "wait_for_helper_socket", return_value=True))
                stack.enter_context(redirect_stdout(out))
                stack.enter_context(redirect_stderr(err))
                rc = cli.cmd_install(skip_fda=True)
            self.assertEqual(rc, 0)
            self.assertFalse(regular.is_symlink())
            self.assertEqual(regular.read_text(encoding="utf-8"), "user binary")
            self.assertIn("warning", err.getvalue().lower())

    def test_app_update_reason_checks_launcher_sha(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app_bin = root / "GeminiShellBridge"
            app_bin.write_bytes(b"bin")
            entry = root / "gsb"
            entry.write_bytes(b"#!/bin/sh\n")
            launcher = root / "gsb-pty-launcher"
            launcher.write_bytes(b"launcher-v1")
            with mock.patch.object(config, "IS_BUNDLED_APP", False), \
                 mock.patch.object(config, "APP_BIN", app_bin), \
                 mock.patch.object(config, "APP_CLI_ENTRYPOINT", entry), \
                 mock.patch.object(config, "PREBUILT_BIN", app_bin), \
                 mock.patch.object(config, "PREBUILT_LAUNCHER_BIN", launcher), \
                 mock.patch.object(cli, "installed_app_meta", return_value=(config.APP_VERSION, cli.file_sha256(app_bin))), \
                 mock.patch.object(cli, "compute_runtime_sha", return_value="rtsha"), \
                 mock.patch.object(cli, "installed_app_runtime_sha", return_value="rtsha"), \
                 mock.patch.object(cli, "compute_resources_sha", return_value="ressha"), \
                 mock.patch.object(cli, "installed_app_resources_sha", return_value="ressha"):
                # Missing GSBLauncherSHA256 in plist while launcher exists triggers update
                with mock.patch.object(cli, "installed_app_launcher_sha", return_value=None):
                    self.assertEqual(cli.app_update_reason(), "prebuilt launcher updated")
                # Mismatched GSBLauncherSHA256 triggers update
                with mock.patch.object(cli, "installed_app_launcher_sha", return_value="stale"):
                    self.assertEqual(cli.app_update_reason(), "prebuilt launcher updated")
                # Matching GSBLauncherSHA256 does not trigger update
                with mock.patch.object(cli, "installed_app_launcher_sha", return_value=cli.file_sha256(launcher)):
                    self.assertIsNone(cli.app_update_reason())

    def test_app_update_reason_checks_resources_sha(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app_bin = root / "GeminiShellBridge"
            app_bin.write_bytes(b"bin")
            entry = root / "gsb"
            entry.write_bytes(b"#!/bin/sh\n")
            launcher = root / "gsb-pty-launcher"
            launcher.write_bytes(b"launcher-v1")
            res_dir = root / "app" / "Resources" / "en.lproj"
            res_dir.mkdir(parents=True)
            (res_dir / "Localizable.strings").write_text('"k" = "v1";\n', encoding="utf-8")
            sha_v1 = cli.compute_resources_sha(root)
            self.assertIsNotNone(sha_v1)
            (res_dir / ".DS_Store").write_bytes(b"junk")
            self.assertEqual(cli.compute_resources_sha(root), sha_v1)

            with mock.patch.object(config, "IS_BUNDLED_APP", False), \
                 mock.patch.object(config, "APP_BIN", app_bin), \
                 mock.patch.object(config, "APP_CLI_ENTRYPOINT", entry), \
                 mock.patch.object(config, "PREBUILT_BIN", app_bin), \
                 mock.patch.object(config, "PREBUILT_LAUNCHER_BIN", launcher), \
                 mock.patch.object(cli, "installed_app_meta", return_value=(config.APP_VERSION, cli.file_sha256(app_bin))), \
                 mock.patch.object(cli, "installed_app_launcher_sha", return_value=cli.file_sha256(launcher)), \
                 mock.patch.object(cli, "compute_runtime_sha", return_value="rtsha"), \
                 mock.patch.object(cli, "installed_app_runtime_sha", return_value="rtsha"), \
                 mock.patch.object(cli, "compute_resources_sha", return_value=sha_v1):
                with mock.patch.object(cli, "installed_app_resources_sha", return_value=None):
                    self.assertEqual(cli.app_update_reason(), "localized resources updated")
                with mock.patch.object(cli, "installed_app_resources_sha", return_value="stale"):
                    self.assertEqual(cli.app_update_reason(), "localized resources updated")
                with mock.patch.object(cli, "installed_app_resources_sha", return_value=sha_v1):
                    self.assertIsNone(cli.app_update_reason())

    def test_compute_runtime_sha_excludes_ds_store(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            (base / "src" / "assets").mkdir(parents=True)
            (base / "skills").mkdir(parents=True)
            (base / "src" / "app.py").write_text("print(1)\n", encoding="utf-8")
            (base / "src" / "assets" / "icon.txt").write_text("icon\n", encoding="utf-8")
            (base / "skills" / "SKILL.md").write_text("# skill\n", encoding="utf-8")
            sha_before = cli.compute_runtime_sha(base)
            self.assertIsNotNone(sha_before)
            (base / "src" / ".DS_Store").write_bytes(b"junk1")
            (base / "src" / "assets" / ".DS_Store").write_bytes(b"junk2")
            (base / "skills" / ".DS_Store").write_bytes(b"junk3")
            sha_after = cli.compute_runtime_sha(base)
            self.assertEqual(sha_before, sha_after)

    def test_cli_help_alignment(self) -> None:
        parser = cli.build_parser()
        buf_top = io.StringIO()
        parser.print_help(file=buf_top)
        self.assertIn("menu bar assistant / auto-approver", buf_top.getvalue())

        sub_action = next(a for a in parser._actions if isinstance(a, cli.argparse._SubParsersAction))
        buf_pre = io.StringIO()
        sub_action.choices["preregister"].print_help(file=buf_pre)
        pre_help = buf_pre.getvalue()
        self.assertIn("mode <value>", pre_help)
        self.assertIn("bump [name]", pre_help)

        buf_rem = io.StringIO()
        sub_action.choices["remote"].print_help(file=buf_rem)
        rem_help = buf_rem.getvalue()
        self.assertIn("--no-tunnel", rem_help)
        self.assertIn("--fg", rem_help)
        self.assertIn("--foreground", rem_help)

if __name__ == "__main__":
    unittest.main()
