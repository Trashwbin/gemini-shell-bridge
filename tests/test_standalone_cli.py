#!/usr/bin/env python3
"""Unit tests for standalone .app bundled runtime, gsb CLI symlink, and JSON status."""
from __future__ import annotations

import io
import json
import os
import sqlite3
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
        with tempfile.TemporaryDirectory() as td:
            with mock.patch.object(config, "GEMINI_STORE", Path(td) / "missing.store"), \
                 mock.patch.object(cli.registrar, "inspect_registration", return_value=None), \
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
            "gemini_store_exists",
            "expected_command",
            "connector_ready",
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
                    ("GEMINI_STORE", Path(td) / "missing.store"),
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
                    ("GEMINI_STORE", Path(td) / "missing.store"),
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
        pre_help = " ".join(buf_pre.getvalue().split())
        self.assertIn("add <name>", pre_help)
        self.assertIn("toggle [name]", pre_help)
        self.assertNotIn("mode <value>", pre_help)

        buf_rem = io.StringIO()
        sub_action.choices["remote"].print_help(file=buf_rem)
        rem_help = buf_rem.getvalue()
        self.assertIn("--no-tunnel", rem_help)
        self.assertIn("--fg", rem_help)
        self.assertIn("--foreground", rem_help)

    @staticmethod
    def _create_empty_gemini_store(store_path: Path) -> None:
        con = sqlite3.connect(str(store_path))
        try:
            con.executescript(
                """
                CREATE TABLE Z_PRIMARYKEY (
                    Z_ENT INTEGER PRIMARY KEY,
                    Z_NAME VARCHAR,
                    Z_SUPER INTEGER,
                    Z_MAX INTEGER
                );
                INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME, Z_SUPER, Z_MAX)
                VALUES (1, 'PersistentCustomLocalMcpServer', 0, 0);
                CREATE TABLE ZPERSISTENTCUSTOMLOCALMCPSERVER (
                    Z_PK INTEGER PRIMARY KEY,
                    Z_ENT INTEGER,
                    Z_OPT INTEGER,
                    ZISBUNDLED INTEGER,
                    ZID VARCHAR UNIQUE,
                    ZNAME VARCHAR,
                    ZCOMMAND VARCHAR,
                    ZARGUMENTS BLOB,
                    ZENVIRONMENTVARIABLES BLOB,
                    ZSANDBOXCONFIGDATA BLOB,
                    ZSUPPORTEDOPERATIONSDATA BLOB
                );
                """
            )
            con.commit()
        finally:
            con.close()

    def test_ensure_local_mcp_registered_fresh_stale_and_idempotent(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry_v1 = root / "v1" / "gemini-shell-bridge-mcp"
            fake_entry_v2 = root / "v2" / "gemini-shell-bridge-mcp"

            # Missing store -> skipped without error
            res_missing = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
            self.assertEqual(res_missing["status"], "store_missing")
            self.assertFalse(res_missing["changed"])

            # Fresh empty store -> inserts full-access connector
            self._create_empty_gemini_store(store)
            with mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry_v1):
                res_fresh = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertEqual(res_fresh["status"], "registered")
                self.assertTrue(res_fresh["changed"])
                health = cli.inspect_connector_health(store_path=store)
                self.assertTrue(health["gemini_store_exists"])
                self.assertTrue(health["connector_ready"])
                self.assertEqual(health["connector"]["command"], str(fake_entry_v1))
                self.assertFalse(health["connector"]["readonly_auto_allow"])

                # Second run with same path -> up_to_date no-op
                res_noop = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertEqual(res_noop["status"], "up_to_date")
                self.assertFalse(res_noop["changed"])

                # Switch existing registration to readonly_auto_allow=True, then move entrypoint -> preserves mode
                cli.registrar.register(force=True, readonly_auto_allow=True, store_path=store, backup_dir=backups)

            with mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry_v2):
                stale_health = cli.inspect_connector_health(store_path=store)
                self.assertFalse(stale_health["connector_ready"])
                res_updated = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertEqual(res_updated["status"], "registered")
                self.assertTrue(res_updated["changed"])
                fixed_health = cli.inspect_connector_health(store_path=store)
                self.assertTrue(fixed_health["connector_ready"])
                self.assertEqual(fixed_health["connector"]["command"], str(fake_entry_v2))
                self.assertTrue(fixed_health["connector"]["readonly_auto_allow"])

    def test_cmd_install_auto_registers_local_mcp_in_gemini_store(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            data_dir = root / "data"
            log_dir = data_dir / "logs"
            backup_dir = data_dir / "backups"
            launch_dir = root / "LaunchAgents"
            link_dir = root / "local" / "bin"
            store = root / "custom-local-mcp-servers.store"
            self._create_empty_gemini_store(store)
            fake_gsb = root / "GeminiShellBridge.app" / "Contents" / "Resources" / "runtime" / "bin" / "gsb"
            fake_gsb.parent.mkdir(parents=True, exist_ok=True)
            fake_gsb.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            os.chmod(fake_gsb, 0o755)
            fake_mcp = fake_gsb.parent / "gemini-shell-bridge-mcp"
            fake_mcp.write_text("#!/bin/sh\necho mcp\n", encoding="utf-8")
            os.chmod(fake_mcp, 0o755)

            out = io.StringIO()
            err = io.StringIO()
            with ExitStack() as stack:
                for attr, val in (
                    ("IS_BUNDLED_APP", False),
                    ("DATA_DIR", data_dir),
                    ("BACKUP_DIR", backup_dir),
                    ("LOG_DIR", log_dir),
                    ("LAUNCH_AGENTS_DIR", launch_dir),
                    ("HELPER_PLIST", launch_dir / "helper.plist"),
                    ("APPROVER_PLIST", launch_dir / "approver.plist"),
                    ("LEGACY_APPROVER_PLIST", launch_dir / "legacy.plist"),
                    ("DEFAULT_CLI_LINK_DIR", link_dir),
                    ("DEFAULT_CLI_LINK", link_dir / "gsb"),
                    ("BRIDGE_ENTRYPOINT", fake_mcp),
                    ("GEMINI_STORE", store),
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
                stack.enter_context(mock.patch.object(cli.registrar, "gemini_running", return_value=True))
                stack.enter_context(redirect_stdout(out))
                stack.enter_context(redirect_stderr(err))
                rc = cli.cmd_install(skip_fda=True, keep_approver=True)
                self.assertEqual(rc, 0, msg=err.getvalue())
                health = cli.inspect_connector_health(store_path=store)
                self.assertTrue(health["connector_ready"])
                self.assertEqual(health["connector"]["command"], str(fake_mcp))
            self.assertIn("mcp      : Gemini Shell Bridge", out.getvalue())
            self.assertIn("restart Gemini", out.getvalue())

    def test_inspect_connector_health_detects_stale_ops_sha_and_zid_on_inplace_upgrade(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry = root / "Applications" / "GeminiShellBridge.app" / "gemini-shell-bridge-mcp"
            self._create_empty_gemini_store(store)

            with mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry):
                cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertTrue(cli.inspect_connector_health(store_path=store)["connector_ready"])

                # Simulate in-place upgrade where command and tool names match, but tool schema bytes changed
                stale_ops = json.dumps([
                    {"name": t["name"], "description": "old schema"}
                    for t in config.get_tools()
                ]).encode("utf-8")
                con = sqlite3.connect(str(store))
                try:
                    con.execute(
                        "update ZPERSISTENTCUSTOMLOCALMCPSERVER set ZSUPPORTEDOPERATIONSDATA=? where ZID=?",
                        (stale_ops, config.SERVER_ID),
                    )
                    con.commit()
                finally:
                    con.close()

                health_stale_ops = cli.inspect_connector_health(store_path=store)
                self.assertFalse(health_stale_ops["connector_ready"])
                res_fix = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertEqual(res_fix["status"], "registered")
                self.assertTrue(cli.inspect_connector_health(store_path=store)["connector_ready"])

                # Simulate mismatched ZID with matching ZNAME
                con = sqlite3.connect(str(store))
                try:
                    con.execute(
                        "update ZPERSISTENTCUSTOMLOCALMCPSERVER set ZID='legacy-id' where ZNAME=?",
                        (config.SERVER_NAME,),
                    )
                    con.commit()
                finally:
                    con.close()
                self.assertFalse(cli.inspect_connector_health(store_path=store)["connector_ready"])
                res_fix_id = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertEqual(res_fix_id["status"], "registered")
                self.assertTrue(cli.inspect_connector_health(store_path=store)["connector_ready"])

    def test_inspect_connector_health_backfills_missing_or_stale_description(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry = root / "Applications" / "GeminiShellBridge.app" / "gemini-shell-bridge-mcp"
            self._create_empty_gemini_store(store)

            with mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry):
                cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertTrue(cli.inspect_connector_health(store_path=store)["connector_ready"])

                # Simulate upgraded Gemini store where ZSERVERDESCRIPTION exists and defaults to NULL
                con = sqlite3.connect(str(store))
                try:
                    con.execute("ALTER TABLE ZPERSISTENTCUSTOMLOCALMCPSERVER ADD COLUMN ZSERVERDESCRIPTION VARCHAR")
                    con.commit()
                finally:
                    con.close()

                health_null = cli.inspect_connector_health(store_path=store)
                self.assertFalse(health_null["connector_ready"])
                self.assertTrue(health_null["connector"]["has_description_column"])
                self.assertIsNone(health_null["connector"]["description"])

                res_fill = cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                self.assertEqual(res_fill["status"], "registered")
                health_filled = cli.inspect_connector_health(store_path=store)
                self.assertTrue(health_filled["connector_ready"])
                self.assertEqual(health_filled["connector"]["description"], config.LOCAL_SERVER_DESCRIPTION)

                # Simulate outdated description text
                con = sqlite3.connect(str(store))
                try:
                    con.execute(
                        "UPDATE ZPERSISTENTCUSTOMLOCALMCPSERVER SET ZSERVERDESCRIPTION=? WHERE ZID=?",
                        ("Old description", config.SERVER_ID),
                    )
                    con.commit()
                finally:
                    con.close()
                self.assertFalse(cli.inspect_connector_health(store_path=store)["connector_ready"])
                self.assertEqual(
                    cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)["status"],
                    "registered",
                )
                health_updated = cli.inspect_connector_health(store_path=store)
                self.assertTrue(health_updated["connector_ready"])
                self.assertEqual(health_updated["connector"]["description"], config.LOCAL_SERVER_DESCRIPTION)

    def test_cmd_install_restores_remote_even_if_sqlite_registration_fails(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            data_dir = root / "data"
            log_dir = data_dir / "logs"
            launch_dir = root / "LaunchAgents"
            link_dir = root / "local" / "bin"
            fake_gsb = root / "bin" / "gsb"
            fake_gsb.parent.mkdir(parents=True, exist_ok=True)
            fake_gsb.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            os.chmod(fake_gsb, 0o755)
            prev_remote = {"mode": "fixed", "url": "https://example.com"}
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
                stack.enter_context(mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=prev_remote))
                stack.enter_context(mock.patch.object(cli.bridge_http, "stop_remote_daemon"))
                stack.enter_context(mock.patch.object(cli, "bootout_agent"))
                stack.enter_context(mock.patch.object(cli, "bootstrap_agent"))
                stack.enter_context(mock.patch.object(cli, "render_template"))
                stack.enter_context(mock.patch.object(cli, "app_update_reason", return_value=None))
                stack.enter_context(mock.patch.object(cli, "wait_for_helper_socket", return_value=True))
                stack.enter_context(
                    mock.patch.object(cli, "ensure_local_mcp_registered", side_effect=sqlite3.OperationalError("database is locked"))
                )
                m_restore = stack.enter_context(mock.patch.object(cli, "_restore_remote_after_install"))
                stack.enter_context(redirect_stdout(out))
                stack.enter_context(redirect_stderr(err))
                rc = cli.cmd_install(skip_fda=True, keep_approver=True)
            self.assertEqual(rc, 1)
            m_restore.assert_called_once_with(prev_remote)
            self.assertTrue((link_dir / "gsb").is_symlink())
            self.assertIn("database is locked", err.getvalue())

    def test_status_json_transitions_with_temp_store(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry = root / "bin" / "gemini-shell-bridge-mcp"
            self._create_empty_gemini_store(store)
            with mock.patch.object(config, "GEMINI_STORE", store), \
                 mock.patch.object(config, "BACKUP_DIR", backups), \
                 mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry), \
                 mock.patch.object(cli, "agent_running", return_value=False), \
                 mock.patch.object(cli, "ping_helper", return_value=None), \
                 mock.patch.object(cli, "latest_approver_log_trust", return_value=None), \
                 mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None):
                buf1 = io.StringIO()
                with redirect_stdout(buf1):
                    self.assertEqual(cli.cmd_status(as_json=True), 0)
                d1 = json.loads(buf1.getvalue())
                self.assertTrue(d1["gemini_store_exists"])
                self.assertFalse(d1["connector_ready"])

                cli.ensure_local_mcp_registered(store_path=store, backup_dir=backups)
                buf2 = io.StringIO()
                with redirect_stdout(buf2):
                    self.assertEqual(cli.cmd_status(as_json=True), 0)
                d2 = json.loads(buf2.getvalue())
                self.assertTrue(d2["gemini_store_exists"])
                self.assertTrue(d2["connector_ready"])

    def test_resolve_bridge_entrypoint_prefers_bundled_app_entrypoint(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo_entry = root / "bin" / "gemini-shell-bridge-mcp"
            app_entry = root / "app" / "GeminiShellBridge.app" / "Contents" / "Resources" / "runtime" / "bin" / "gemini-shell-bridge-mcp"
            repo_entry.parent.mkdir(parents=True, exist_ok=True)
            repo_entry.write_text("#!/bin/sh\n", encoding="utf-8")
            os.chmod(repo_entry, 0o755)
            with mock.patch.object(config, "IS_BUNDLED_APP", False), \
                 mock.patch.object(config, "_DEFAULT_BRIDGE_ENTRYPOINT", repo_entry), \
                 mock.patch.object(config, "BRIDGE_ENTRYPOINT", repo_entry), \
                 mock.patch.object(config, "APP_BRIDGE_ENTRYPOINT", app_entry):
                # Before .app exists, falls back to repo bin/
                self.assertEqual(config.resolve_bridge_entrypoint(), repo_entry)
                # Once .app bundled entrypoint exists and is executable, prefers its canonical resolved path
                app_entry.parent.mkdir(parents=True, exist_ok=True)
                app_entry.write_text("#!/bin/sh\n", encoding="utf-8")
                os.chmod(app_entry, 0o755)
                self.assertEqual(config.resolve_bridge_entrypoint(), app_entry.resolve())

            # Symlinked .app bundle should also resolve to the canonical path
            symlink_app = root / "Apps" / "GeminiShellBridge.app"
            symlink_app.parent.mkdir(parents=True, exist_ok=True)
            symlink_app.symlink_to(root / "app" / "GeminiShellBridge.app")
            symlink_entry = symlink_app / "Contents" / "Resources" / "runtime" / "bin" / "gemini-shell-bridge-mcp"
            with mock.patch.object(config, "IS_BUNDLED_APP", False), \
                 mock.patch.object(config, "_DEFAULT_BRIDGE_ENTRYPOINT", repo_entry), \
                 mock.patch.object(config, "BRIDGE_ENTRYPOINT", repo_entry), \
                 mock.patch.object(config, "APP_BRIDGE_ENTRYPOINT", symlink_entry):
                self.assertEqual(config.resolve_bridge_entrypoint(), app_entry.resolve())

    def test_cmd_start_skips_gemini_restart_when_mcp_up_to_date(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry = root / "bin" / "gemini-shell-bridge-mcp"
            self._create_empty_gemini_store(store)
            with ExitStack() as stack:
                stack.enter_context(mock.patch.object(config, "GEMINI_STORE", store))
                stack.enter_context(mock.patch.object(config, "BACKUP_DIR", backups))
                stack.enter_context(mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry))
                stack.enter_context(mock.patch.object(config, "LEGACY_APPROVER_PLIST", root / "legacy.plist"))
                m_ensure = stack.enter_context(mock.patch.object(cli, "ensure_installed_for_launch", return_value=True))
                stack.enter_context(mock.patch.object(cli, "set_assistant_pref"))
                stack.enter_context(mock.patch.object(cli, "require_approver_accessibility", return_value=True))
                stack.enter_context(mock.patch.object(cli, "try_start_menubar_assistant", return_value=(True, True)))
                stack.enter_context(mock.patch.object(cli, "bootstrap_agent"))
                stack.enter_context(mock.patch.object(cli, "wait_for_helper_socket", return_value={"ok": True}))
                m_quit = stack.enter_context(mock.patch.object(cli, "quit_gemini"))
                m_run = stack.enter_context(
                    mock.patch.object(cli, "run", return_value=mock.Mock(returncode=0, stdout="", stderr=""))
                )
                m_running = stack.enter_context(mock.patch.object(cli.registrar, "gemini_running", return_value=True))

                # Pre-register in dangerous (readonly_auto_allow=True) mode
                cli.registrar.register(force=True, readonly_auto_allow=True, store_path=store, backup_dir=backups)

                # Case 1: Same mode + Gemini already running -> no quit, no re-register, no open
                out1 = io.StringIO()
                with redirect_stdout(out1):
                    rc1 = cli.cmd_start(dangerous=True)
                self.assertEqual(rc1, 0)
                m_ensure.assert_called_with(sync_mcp=False)
                m_quit.assert_not_called()
                m_run.assert_not_called()
                self.assertIn("up to date", out1.getvalue())
                self.assertIn("no restart needed", out1.getvalue())

                # Case 2: Same mode + Gemini NOT running -> no quit, launches Gemini
                m_running.return_value = False
                out2 = io.StringIO()
                with redirect_stdout(out2):
                    rc2 = cli.cmd_start(dangerous=True)
                self.assertEqual(rc2, 0)
                m_quit.assert_not_called()
                m_run.assert_called_once_with(["open", "-a", "Gemini"])

                # Case 3: Mode switched (dangerous=False) -> quits, re-registers, relaunches
                m_run.reset_mock()
                m_running.return_value = True
                out3 = io.StringIO()
                with redirect_stdout(out3):
                    rc3 = cli.cmd_start(dangerous=False)
                self.assertEqual(rc3, 0)
                m_quit.assert_called_once()
                m_run.assert_called_once_with(["open", "-a", "Gemini"])
                reg_after = cli.registrar.inspect_registration(store_path=store)
                self.assertFalse(reg_after["readonly_auto_allow"])

    def test_inspect_connector_health_and_doctor_detect_readonly_half_drift(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry = root / "bin" / "gemini-shell-bridge-mcp"
            self._create_empty_gemini_store(store)

            with mock.patch.object(config, "GEMINI_STORE", store), \
                 mock.patch.object(config, "BACKUP_DIR", backups), \
                 mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry):
                cli.registrar.register(force=True, readonly_auto_allow=False, store_path=store, backup_dir=backups)
                reg_ok = cli.registrar.inspect_registration(store_path=store)
                self.assertTrue(reg_ok["readonly_consistent"])
                self.assertTrue(cli.inspect_connector_health(store_path=store)["connector_ready"])

                # Corrupt only ZENVIRONMENTVARIABLES to set GSB_READONLY_AUTO_ALLOW=1 while ops remain non-readonly
                drifted_env = json.dumps({"GSB_READONLY_AUTO_ALLOW": "1"}).encode("utf-8")
                con = sqlite3.connect(str(store))
                try:
                    con.execute(
                        "update ZPERSISTENTCUSTOMLOCALMCPSERVER set ZENVIRONMENTVARIABLES=? where ZID=?",
                        (drifted_env, config.SERVER_ID),
                    )
                    con.commit()
                finally:
                    con.close()

                reg_drift = cli.registrar.inspect_registration(store_path=store)
                self.assertFalse(reg_drift["readonly_consistent"])
                self.assertFalse(reg_drift["ops_readonly"])
                self.assertTrue(reg_drift["env_readonly"])
                self.assertFalse(cli.inspect_connector_health(store_path=store)["connector_ready"])

                out = io.StringIO()
                with mock.patch.object(cli, "agent_running", return_value=True), \
                     mock.patch.object(cli, "plist_matches_repo", return_value=True), \
                     mock.patch.object(cli, "app_update_reason", return_value=None), \
                     mock.patch.object(
                         cli,
                         "ping_helper",
                         return_value={"ok": True, "info": {"sandboxed": False, "activeSessions": 0, "fullDiskAccess": True}},
                     ), \
                     mock.patch.object(cli, "latest_approver_log_trust", return_value=True), \
                     redirect_stdout(out):
                    rc = cli.cmd_doctor()
                self.assertEqual(rc, 1)
                self.assertIn("[FAIL] connector:", out.getvalue())
                self.assertIn("readonly_drift", out.getvalue())

    def test_ensure_gemini_shell_skill_synced_lifecycle(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            data_dir = root / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            store = root / "custom-local-mcp-servers.store"
            store.write_bytes(b"placeholder")
            fake_bin = root / "GeminiShellBridge"
            fake_bin.write_text("#!/bin/sh\n", encoding="utf-8")

            with mock.patch.object(config, "DATA_DIR", data_dir), \
                 mock.patch.object(config, "GEMINI_STORE", store), \
                 mock.patch.object(config, "APP_BIN", fake_bin):
                expected_sha = cli._bundled_shell_skill_sha256()
                self.assertIsNotNone(expected_sha)

                # 1) Already up to date -> skips subprocess completely
                (data_dir / "gemini-skill-state.json").write_text(
                    json.dumps({"installed": True, "content_sha": expected_sha}),
                    encoding="utf-8",
                )
                with mock.patch.object(cli, "run") as m_run:
                    res = cli.ensure_gemini_shell_skill_synced()
                self.assertEqual(res["status"], "up_to_date")
                m_run.assert_not_called()

                # 2) Stale hash + Gemini not running -> skips cleanly
                (data_dir / "gemini-skill-state.json").write_text(
                    json.dumps({"installed": True, "content_sha": "stale"}),
                    encoding="utf-8",
                )
                with mock.patch.object(cli.registrar, "gemini_running", return_value=False):
                    res2 = cli.ensure_gemini_shell_skill_synced()
                self.assertEqual(res2["status"], "skipped")
                self.assertIn("not running", res2["reason"])

                # 3) Stale hash + Gemini running + AX trusted -> invokes sync-skill
                def _fake_run(cmd, **_kwargs):
                    if cmd[-1] == "--check":
                        return mock.Mock(returncode=0, stdout="trusted\n", stderr="")
                    if cmd[-1] == "sync-skill":
                        return mock.Mock(
                            returncode=0,
                            stdout=json.dumps({"ok": True, "status": "synced", "message": "Synced"}),
                            stderr="",
                        )
                    raise AssertionError(f"unexpected cmd: {cmd}")

                with mock.patch.object(cli.registrar, "gemini_running", return_value=True), \
                     mock.patch.object(cli, "run", side_effect=_fake_run):
                    res3 = cli.ensure_gemini_shell_skill_synced()
                self.assertEqual(res3["status"], "synced")
                self.assertTrue(res3["changed"])

    def test_ensure_gemini_shell_skill_synced_gsb_agent_and_name_validation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            data_dir = root / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            store = root / "custom-local-mcp-servers.store"
            store.write_bytes(b"placeholder")
            fake_bin = root / "GeminiShellBridge"
            fake_bin.write_text("#!/bin/sh\n", encoding="utf-8")

            with mock.patch.object(config, "DATA_DIR", data_dir), \
                 mock.patch.object(config, "GEMINI_STORE", store), \
                 mock.patch.object(config, "APP_BIN", fake_bin):
                # 1) only_if_installed=True when absent -> not_installed
                with mock.patch.object(cli, "run") as m_run:
                    res_absent = cli.ensure_gemini_shell_skill_synced("gsb-agent", only_if_installed=True)
                self.assertEqual(res_absent, {"status": "not_installed", "changed": False})
                m_run.assert_not_called()

                # 2) only_if_installed=True when installed & stale -> invokes sync-skill --skill gsb-agent
                (data_dir / "gemini-agent-skill-state.json").write_text(
                    json.dumps({"installed": True, "content_sha": "stale"}),
                    encoding="utf-8",
                )
                seen_cmds: list[list[str]] = []

                def _fake_run(cmd, **_kwargs):
                    seen_cmds.append(list(cmd))
                    if cmd[-1] == "--check":
                        return mock.Mock(returncode=0, stdout="trusted\n", stderr="")
                    if cmd[-3:] == ["sync-skill", "--skill", "gsb-agent"]:
                        return mock.Mock(
                            returncode=0,
                            stdout=json.dumps({"ok": True, "status": "synced", "message": "Synced"}),
                            stderr="",
                        )
                    raise AssertionError(f"unexpected cmd: {cmd}")

                with mock.patch.object(cli.registrar, "gemini_running", return_value=True), \
                     mock.patch.object(cli, "run", side_effect=_fake_run):
                    res_sync = cli.ensure_gemini_shell_skill_synced("gsb-agent", only_if_installed=True)
                self.assertEqual(res_sync["status"], "synced")
                self.assertTrue(res_sync["changed"])
                self.assertIn([str(fake_bin), "sync-skill", "--skill", "gsb-agent"], seen_cmds)

                # 3) Path traversal / invalid skill names rejected
                for bad in ("../evil", "a/b", "..", ".", "", "bad name", "a..b"):
                    with self.assertRaises(ValueError):
                        cli._gemini_skill_state_path(bad)
                    with self.assertRaises(ValueError):
                        cli._bundled_skill_sha256(bad)
                    with self.assertRaises(ValueError):
                        cli.ensure_gemini_shell_skill_synced(bad)

    def test_cmd_agent_wait_exit_code_reflects_outcome(self) -> None:
        import argparse

        base_args = {
            "json_out": True,
            "prompt": "Audit repo",
            "prompt_file": None,
            "dir": "/tmp",
            "dirs": None,
            "role": "Reviewer",
            "model": None,
            "mcps": None,
            "cleanup": "after_done",
            "timeout_min": 5,
            "on_done": "",
            "wait": True,
        }
        # 1) run --wait with outcome="ok" -> exit 0
        out_ok = io.StringIO()
        with mock.patch.object(cli.agent_runner, "spawn_task", return_value={"ok": True, "task_id": "t_ok"}), \
             mock.patch.object(
                 cli.agent_runner,
                 "wait_for_task",
                 return_value={"ok": True, "task_id": "t_ok", "status": "completed", "outcome": "ok"},
             ), \
             redirect_stdout(out_ok):
            rc_ok = cli.cmd_agent(argparse.Namespace(agent_action="run", **base_args))
        self.assertEqual(rc_ok, 0)
        self.assertEqual(json.loads(out_ok.getvalue())["outcome"], "ok")

        # 2) run --wait with outcome="blocked" (stuck_at_start) -> exit 1 while still printing JSON
        out_blk = io.StringIO()
        with mock.patch.object(cli.agent_runner, "spawn_task", return_value={"ok": True, "task_id": "t_blk"}), \
             mock.patch.object(
                 cli.agent_runner,
                 "wait_for_task",
                 return_value={
                     "ok": True,
                     "task_id": "t_blk",
                     "status": "cleaned",
                     "outcome": "blocked",
                     "reason": "stuck_at_start",
                 },
             ), \
             redirect_stdout(out_blk):
            rc_blk = cli.cmd_agent(argparse.Namespace(agent_action="run", **base_args))
        self.assertEqual(rc_blk, 1)
        self.assertEqual(json.loads(out_blk.getvalue())["reason"], "stuck_at_start")

        # 3) send --wait with real schema status="timed_out" & outcome=None -> exit 1
        out_to = io.StringIO()
        send_args = argparse.Namespace(
            agent_action="send",
            json_out=True,
            task_id="t_to",
            message="Continue",
            prompt_file=None,
            timeout_min=5,
            on_done="",
            wait=True,
        )
        with mock.patch.object(cli.agent_runner, "send_followup", return_value={"ok": True, "task_id": "t_to"}), \
             mock.patch.object(
                 cli.agent_runner,
                 "wait_for_task",
                 return_value={"ok": True, "task_id": "t_to", "status": "timed_out", "outcome": None},
             ), \
             redirect_stdout(out_to):
            rc_to = cli.cmd_agent(send_args)
        self.assertEqual(rc_to, 1)
        self.assertEqual(json.loads(out_to.getvalue())["status"], "timed_out")

        # 4) non-JSON run --wait prints outcome / reason / error diagnostics on blocked exit
        out_plain = io.StringIO()
        plain_args = dict(base_args)
        plain_args["json_out"] = False
        with mock.patch.object(cli.agent_runner, "spawn_task", return_value={"ok": True, "task_id": "t_plain"}), \
             mock.patch.object(
                 cli.agent_runner,
                 "wait_for_task",
                 return_value={
                     "ok": True,
                     "task_id": "t_plain",
                     "status": "cleaned",
                     "outcome": "blocked",
                     "reason": "stuck_at_start",
                     "error": "stuck at start: no tool activity within 150s",
                     "conv_id": "sidebar.conversation.c_1",
                     "cleanup_policy": "after_done",
                     "result_path": "/tmp/result.md",
                 },
             ), \
             redirect_stdout(out_plain):
            rc_plain = cli.cmd_agent(argparse.Namespace(agent_action="run", **plain_args))
        self.assertEqual(rc_plain, 1)
        plain_text = out_plain.getvalue()
        self.assertIn("outcome     : blocked", plain_text)
        self.assertIn("reason      : stuck_at_start", plain_text)
        self.assertIn("error       : stuck at start", plain_text)

    def test_resolve_cli_link_target_source_vs_bundled(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo_cli = root / "repo-gsb"
            app_cli = root / "app-gsb"
            for p in (repo_cli, app_cli):
                p.write_text("#!/bin/sh\n", encoding="utf-8")
                p.chmod(0o755)
            standalone_bundle = root / "Applications" / "GeminiShellBridge.app"
            checkout_root = root / "checkout"
            checkout_bundle = checkout_root / "app" / "GeminiShellBridge.app"
            (checkout_root / "bin").mkdir(parents=True)
            (checkout_root / "src").mkdir(parents=True)
            checkout_cli = checkout_root / "bin" / "gsb"
            checkout_cli.write_text("#!/bin/sh\n", encoding="utf-8")
            checkout_cli.chmod(0o755)
            (checkout_root / "src" / "cli.py").write_text("# cli\n", encoding="utf-8")

            with mock.patch.object(config, "CLI_ENTRYPOINT", repo_cli), \
                 mock.patch.object(config, "APP_CLI_ENTRYPOINT", app_cli):
                with mock.patch.object(config, "IS_BUNDLED_APP", False):
                    self.assertEqual(cli.resolve_cli_link_target(), repo_cli)
                with mock.patch.object(config, "IS_BUNDLED_APP", True), \
                     mock.patch.object(config, "APP_BUNDLE", standalone_bundle):
                    self.assertEqual(cli.resolve_cli_link_target(), app_cli)
                with mock.patch.object(config, "IS_BUNDLED_APP", True), \
                     mock.patch.object(config, "APP_BUNDLE", checkout_bundle):
                    self.assertEqual(cli.resolve_cli_link_target(), checkout_cli)

    def test_ensure_local_mcp_registered_drift_fail_closed_and_restart_marker(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            data_dir = Path(td)
            fake_health = {
                "gemini_store_exists": True,
                "connector_ready": False,
                "connector": {
                    "readonly_auto_allow": True,
                    "readonly_consistent": False,
                },
            }
            with mock.patch.object(config, "DATA_DIR", data_dir), \
                 mock.patch.object(cli, "inspect_connector_health", return_value=fake_health), \
                 mock.patch.object(cli.registrar, "register", return_value={"name": "GSB", "action": "updated"}) as m_reg, \
                 mock.patch.object(cli.registrar, "gemini_pids", return_value=[4242]), \
                 mock.patch.object(cli, "_process_start_time", return_value="Sat Jan 2 02:00:00 2027"):
                res = cli.ensure_local_mcp_registered()
                self.assertTrue(res["needs_gemini_restart"])
                self.assertEqual(m_reg.call_args.kwargs["readonly_auto_allow"], False)
                self.assertEqual(cli._mcp_restart_pending_path().stat().st_mode & 0o777, 0o600)
                self.assertTrue(cli._is_mcp_restart_pending([4242]))
                with mock.patch.object(cli, "_process_start_time", return_value="Sun Jan 3 09:00:00 2027"):
                    self.assertFalse(cli._is_mcp_restart_pending([4242]))
                # Empty expected lstart must fail-closed rather than matching by PID alone.
                cli._mcp_restart_pending_path().write_text('{"pids":{"4242":""}}', encoding="utf-8")
                self.assertFalse(cli._is_mcp_restart_pending([4242]))
                cli._clear_mcp_restart_pending()
                self.assertFalse(cli._is_mcp_restart_pending([4242]))


    def test_status_and_doctor_recognize_standalone_approver_lock(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            fake_entry = root / "bin" / "gemini-shell-bridge-mcp"
            fake_entry.parent.mkdir(parents=True, exist_ok=True)
            fake_entry.write_text("#!/bin/sh\n", encoding="utf-8")
            os.chmod(fake_entry, 0o755)
            self._create_empty_gemini_store(store)

            with mock.patch.object(config, "GEMINI_STORE", store), \
                 mock.patch.object(config, "BRIDGE_ENTRYPOINT", fake_entry), \
                 mock.patch.object(config, "resolve_bridge_entrypoint", return_value=fake_entry):
                cli.registrar.register(force=True, readonly_auto_allow=False, store_path=store, backup_dir=backups)

                # status --json: agent_running(APPROVER_LABEL) is False, _is_approver_lock_held() is True -> approver_running=True
                buf_status = io.StringIO()
                with mock.patch.object(cli, "agent_running", return_value=False), \
                     mock.patch.object(cli, "_is_approver_lock_held", return_value=True), \
                     mock.patch.object(cli, "ping_helper", return_value=None), \
                     mock.patch.object(cli, "latest_approver_log_trust", return_value=None), \
                     mock.patch.object(cli.bridge_http, "get_running_remote_state", return_value=None), \
                     redirect_stdout(buf_status):
                    rc_s = cli.cmd_status(as_json=True)
                self.assertEqual(rc_s, 0)
                status_data = json.loads(buf_status.getvalue())
                self.assertTrue(status_data["approver_running"])

                # doctor: recognizes standalone approver via lock even when launchd approver label is not running
                def _agent_running(label: str) -> bool:
                    return label == config.HELPER_LABEL

                buf_doc = io.StringIO()
                with mock.patch.object(cli, "agent_running", side_effect=_agent_running), \
                     mock.patch.object(cli, "_is_approver_lock_held", return_value=True), \
                     mock.patch.object(cli, "plist_matches_repo", return_value=True), \
                     mock.patch.object(cli, "app_update_reason", return_value=None), \
                     mock.patch.object(
                         cli,
                         "ping_helper",
                         return_value={"ok": True, "info": {"sandboxed": False, "activeSessions": 0, "fullDiskAccess": True}},
                     ), \
                     mock.patch.object(cli, "latest_approver_log_trust", return_value=False), \
                     redirect_stdout(buf_doc):
                    rc_d = cli.cmd_doctor()
                self.assertEqual(rc_d, 0, msg=buf_doc.getvalue())
                self.assertIn("menu bar assistant running in degraded mode", buf_doc.getvalue())

    def test_cmd_panel_skips_bootstrap_when_standalone_lock_held(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bundle = root / "GeminiShellBridge.app"
            bin_path = bundle / "Contents/MacOS/GeminiShellBridge"
            bin_path.parent.mkdir(parents=True)
            bin_path.write_text("#!/bin/sh\n", encoding="utf-8")
            plist = root / "com.gemini-shell-bridge.approver.plist"
            plist.write_text("<plist/>", encoding="utf-8")

            with mock.patch.object(config, "APP_BUNDLE", bundle), \
                 mock.patch.object(config, "APP_BIN", bin_path), \
                 mock.patch.object(config, "APPROVER_PLIST", plist), \
                 mock.patch.object(cli, "agent_running", return_value=False), \
                 mock.patch.object(cli, "_is_approver_lock_held", return_value=True), \
                 mock.patch.object(cli, "bootstrap_agent") as m_boot, \
                 mock.patch.object(cli, "run", return_value=mock.Mock(returncode=0, stdout="", stderr="")) as m_run:
                rc = cli.cmd_panel()
            self.assertEqual(rc, 0)
            m_boot.assert_not_called()
            m_run.assert_called_once_with(["open", "-n", "-a", str(bundle)])

    def test_cmd_stop_stops_standalone_approver_via_lock_pid(self) -> None:
        import signal

        with tempfile.TemporaryDirectory() as tmp:
            legacy_plist = Path(tmp) / "legacy.plist"
            lock_states = iter([True, False])
            buf = io.StringIO()
            ps_ok = mock.Mock(
                returncode=0,
                stdout="/Applications/GeminiShellBridge.app/Contents/MacOS/GeminiShellBridge\n",
                stderr="",
            )
            with mock.patch.object(config, "LEGACY_APPROVER_PLIST", legacy_plist), \
                 mock.patch.object(cli, "agent_loaded", return_value=False), \
                 mock.patch.object(cli, "_is_approver_lock_held", side_effect=lambda: next(lock_states, False)), \
                 mock.patch.object(config, "read_approver_lock_pid", return_value=424242), \
                 mock.patch.object(cli, "run", return_value=ps_ok) as m_ps, \
                 mock.patch.object(cli.os, "kill") as m_kill, \
                 mock.patch.object(cli.registrar, "inspect_registration", return_value=None), \
                 redirect_stdout(buf):
                rc = cli.cmd_stop()
            self.assertEqual(rc, 0)
            m_ps.assert_called_once_with(["ps", "-p", "424242", "-o", "command="])
            m_kill.assert_called_once_with(424242, signal.SIGTERM)
            self.assertIn("approver : stopped (standalone)", buf.getvalue())

    def test_cmd_doctor_standalone_accessibility_wording(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_bundle = root / "GeminiShellBridge.app"
            app_bin = app_bundle / "Contents/MacOS/GeminiShellBridge"
            app_bin.parent.mkdir(parents=True)
            app_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            helper_plist = root / "helper.plist"
            helper_plist.write_text("<plist/>", encoding="utf-8")
            approver_plist = root / "approver.plist"
            approver_plist.write_text("<plist/>", encoding="utf-8")
            store = root / "store.json"
            store.write_text("{}", encoding="utf-8")
            log_dir = root / "logs"

            reg = {
                "name": "gemini-shell-bridge",
                "full_access": True,
                "tools": ["shell.exec"],
                "readonly_auto_allow": False,
                "readonly_consistent": True,
            }
            buf = io.StringIO()
            with mock.patch.object(config, "APP_BUNDLE", app_bundle), \
                 mock.patch.object(config, "APP_BIN", app_bin), \
                 mock.patch.object(config, "HELPER_PLIST", helper_plist), \
                 mock.patch.object(config, "APPROVER_PLIST", approver_plist), \
                 mock.patch.object(config, "GEMINI_STORE", store), \
                 mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(cli.registrar, "inspect_registration", return_value=reg), \
                 mock.patch.object(cli, "inspect_connector_health", return_value={"connector_ready": True}), \
                 mock.patch.object(cli, "agent_running", side_effect=lambda lbl: lbl == config.HELPER_LABEL), \
                 mock.patch.object(cli, "_is_approver_lock_held", return_value=True), \
                 mock.patch.object(cli, "plist_matches_repo", return_value=True), \
                 mock.patch.object(cli, "app_update_reason", return_value=None), \
                 mock.patch.object(
                     cli,
                     "ping_helper",
                     return_value={"ok": True, "info": {"sandboxed": False, "activeSessions": 0, "fullDiskAccess": True}},
                 ), \
                 mock.patch.object(cli, "latest_approver_log_trust", return_value=True), \
                 redirect_stdout(buf):
                rc = cli.cmd_doctor()
            self.assertEqual(rc, 0, msg=buf.getvalue())
            acc_lines = [line for line in buf.getvalue().splitlines() if "accessibility:" in line]
            self.assertEqual(len(acc_lines), 1, msg=buf.getvalue())
            self.assertIn("verified via standalone approver", acc_lines[0])
            self.assertNotIn("verified via launchd", acc_lines[0])


if __name__ == "__main__":
    unittest.main()
