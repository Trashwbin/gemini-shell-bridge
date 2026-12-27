"""Comprehensive tests for structured audit logging, rotation, redaction, gsb logs, and P1/P2 memory/resource fixes."""
from __future__ import annotations

import errno
import gzip
import io
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from src import (  # noqa: E402
    agent_mcp,
    agent_runner,
    audit_log,
    bridge_helper,
    bridge_http,
    bridge_mcp,
    cli,
    config,
    mcp_core,
    terminal_manager,
)


class AuditRedactionAndZeroPersistenceTests(unittest.TestCase):
    def test_redact_text_covers_common_secrets(self) -> None:
        samples = [
            "curl -H 'Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdef1234567890' https://example.com",
            "OPENAI_API_KEY=sk-proj-1234567890abcdefghijklmnop",
            "GH=ghp_1234567890abcdefghijklmno",
            "GOOGLE=AIzaSyA1234567890abcdefghijklmno",
            "SLACK=xoxb-1234567890-abcdef",
            "AWS=AKIAIOSFODNN7EXAMPLE",
            "https://alice:SuperSecretPass@db.internal/app",
            "cmd password=mysecretpass secret=topsecretvalue TUNNEL_TOKEN=tkn123456789",
            "-H \"X-API-Key: super-secret-header\"",
        ]
        for s in samples:
            redacted = audit_log.redact_text(s)
            self.assertIn("[REDACTED]", redacted, f"failed to redact: {s}")
            for leak in (
                "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
                "sk-proj-1234567890abcdefghijklmnop",
                "ghp_1234567890abcdefghijklmno",
                "AIzaSyA1234567890abcdefghijklmno",
                "xoxb-1234567890-abcdef",
                "AKIAIOSFODNN7EXAMPLE",
                "SuperSecretPass",
                "mysecretpass",
                "topsecretvalue",
                "tkn123456789",
                "super-secret-header",
            ):
                self.assertNotIn(leak, redacted)

    def test_summarize_args_redacts_before_truncating_and_caps_size(self) -> None:
        huge = "A" * 100 + " sk-secretvalue1234567890abcdef " + "B" * 2000
        many_args = [f"arg{i}" for i in range(12)]
        many_args[0] = huge
        summary = audit_log.summarize_args(many_args)
        self.assertEqual(summary["argsCount"], 12)
        self.assertGreater(summary["argsBytes"], 2100)
        self.assertEqual(len(summary["argsSha256"]), 16)
        self.assertLessEqual(len(summary["args"]), audit_log.MAX_AUDIT_ARGS)
        self.assertTrue(summary.get("argsTruncated"))
        joined = " ".join(summary["args"])
        self.assertNotIn("sk-secretvalue1234567890abcdef", joined)
        self.assertIn("[REDACTED]", joined)
        self.assertLessEqual(len(summary["args"][0]), audit_log.MAX_AUDIT_ARG_CHARS)

    def test_zero_persistence_helpers_and_4kib_hard_limit(self) -> None:
        env_keys, trunc = audit_log.summarize_env_keys({f"K{i}": f"SECRET_{i}" for i in range(40)})
        self.assertEqual(len(env_keys), audit_log.MAX_AUDIT_ENV_KEYS)
        self.assertTrue(trunc)
        self.assertNotIn("SECRET_0", " ".join(env_keys))

        url_keys = audit_log.summarize_url_keys({"api": "https^c^s^ssecret^dexample^dcom"})
        self.assertEqual(url_keys, ["api"])

        inp = audit_log.summarize_input_bytes("my_sudo_password\n\x03")
        self.assertEqual(inp["bytes"], len("my_sudo_password\n\x03".encode("utf-8")))
        self.assertTrue(inp["hasNewline"])
        self.assertTrue(inp["hasCtrlC"])
        self.assertFalse(inp["hasCtrlD"])

        line = audit_log.sanitize_audit_record({
            "event": "shell.exec",
            "cmd": "python3",
            "env": {"API_KEY": "DO_NOT_LOG"},
            "encodedUrls": {"u": "https^c^s^ssecret"},
            "stdin": "RAW_PASSWORD",
            "chars": "RAW_CHARS",
            "secret": "RAW_SECRET",
            "TUNNEL_TOKEN": "RAW_TUNNEL",
            "cwd": "/" + ("dir/" * 1500),
            "error": "E" * 2000,
        })
        self.assertLessEqual(len(line.encode("utf-8")) + 1, audit_log.MAX_AUDIT_LINE_BYTES)
        parsed = json.loads(line)
        for forbidden in ("env", "encodedUrls", "stdin", "chars", "secret", "TUNNEL_TOKEN"):
            self.assertNotIn(forbidden, parsed)
        for leaked in ("DO_NOT_LOG", "RAW_PASSWORD", "RAW_CHARS", "RAW_SECRET", "RAW_TUNNEL"):
            self.assertNotIn(leaked, line)


class AuditPermissionsAndRotationTests(unittest.TestCase):
    def test_permissions_0700_0600_and_symlink_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            log_dir = td_path / "logs"
            log_dir.mkdir(mode=0o755)
            os.chmod(log_dir, 0o755)
            legacy_file = log_dir / "helper.log"
            legacy_file.write_text("old\n", encoding="utf-8")
            os.chmod(legacy_file, 0o644)

            ok, issues = audit_log.inspect_log_permissions(log_dir)
            self.assertFalse(ok)
            self.assertTrue(any("0o755" in i for i in issues))
            self.assertTrue(any("helper.log" in i for i in issues))

            audit_log.append_line(legacy_file, "new line")
            self.assertEqual(stat.S_IMODE(os.lstat(log_dir).st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(os.lstat(legacy_file).st_mode), 0o600)

            ok2, issues2 = audit_log.inspect_log_permissions(log_dir)
            self.assertTrue(ok2, f"unexpected issues: {issues2}")

            # Symlink directory must be rejected.
            sym_dir = td_path / "sym_logs"
            os.symlink(log_dir, sym_dir)
            with self.assertRaises(PermissionError):
                audit_log.ensure_private_log_dir(sym_dir)

            # Symlink file must be rejected by O_NOFOLLOW.
            sym_file = log_dir / "sym.log"
            os.symlink(legacy_file, sym_file)
            with self.assertRaises(OSError):
                audit_log.open_private_append(sym_file)

    def test_multigen_gzip_rotation_and_streaming_reader(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log_dir = Path(td) / "logs"
            audit_path = log_dir / "audit.jsonl"

            # Force small rotation size to produce .1.gz .. .5.gz
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", audit_path), \
                 mock.patch.object(config, "MAX_AUDIT_LOG_BYTES", 320), \
                 mock.patch.object(config, "AUDIT_LOG_BACKUPS", 5):
                for i in range(45):
                    audit_log.write_audit_event(
                        "shell.exec",
                        transport="local" if i % 2 == 0 else "remote",
                        cmd=f"cmd_{i}",
                        cwd="/tmp",
                        exit=0 if i % 5 != 0 else 1,
                        ms=10 + i,
                    )

            gz_files = sorted(p.name for p in log_dir.glob("audit.jsonl.*.gz"))
            self.assertGreaterEqual(len(gz_files), 2)
            self.assertLessEqual(len(gz_files), 5)
            self.assertNotIn("audit.jsonl.6.gz", gz_files)
            for p in log_dir.glob("audit.jsonl*"):
                if p.name.endswith(".lock"):
                    continue
                self.assertEqual(stat.S_IMODE(os.lstat(p).st_mode), 0o600)

            # Verify first rotated file is valid gzip and readable by iter_audit_records.
            with gzip.open(log_dir / "audit.jsonl.1.gz", "rt", encoding="utf-8") as gz_f:
                first_line = gz_f.readline()
                self.assertIn("shell.exec", first_line)

            all_recs = list(audit_log.iter_audit_records(audit_path))
            self.assertGreater(len(all_recs), 10)
            # Chronological order: latest cmd_44 must be last.
            self.assertEqual(all_recs[-1]["cmd"], "cmd_44")

    def test_diag_log_multigen_rotation_and_thread_safety(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log_dir = Path(td) / "logs"
            diag_path = log_dir / "remote.log"
            errors: list[Exception] = []

            def _worker(tid: int) -> None:
                try:
                    for j in range(15):
                        audit_log.append_line(
                            diag_path,
                            f"t={tid} j={j} " + ("x" * 60),
                            max_bytes=500,
                            backups=3,
                            compress=False,
                        )
                except Exception as exc:
                    errors.append(exc)

            threads = [threading.Thread(target=_worker, args=(i,)) for i in range(4)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()

            self.assertEqual(errors, [])
            self.assertTrue(diag_path.exists())
            self.assertTrue((log_dir / "remote.log.1").exists())
            self.assertFalse((log_dir / "remote.log.4").exists())


class AttributionAndLifecycleAuditTests(unittest.TestCase):
    def test_peer_pid_and_exec_write_exit_audit_chain(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            log_dir = td_path / "logs"
            audit_path = log_dir / "audit.jsonl"
            helper_log = log_dir / "helper.log"
            data_dir = td_path / "data"
            sess_dir = td_path / "sessions"

            # Verify LOCAL_PEERPID on a real AF_UNIX socketpair.
            s1, s2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                peer_pid = bridge_helper.get_peer_pid(s1)
                if sys.platform == "darwin":
                    self.assertEqual(peer_pid, os.getpid())
            finally:
                s1.close()
                s2.close()

            mgr = terminal_manager.TerminalManager(
                data_dir=data_dir,
                session_log_dir=sess_dir,
                socket_path=data_dir / "exec.sock",
            )
            try:
                with mock.patch.object(config, "LOG_DIR", log_dir), \
                     mock.patch.object(config, "AUDIT_LOG", audit_path), \
                     mock.patch.object(config, "HELPER_LOG", helper_log):
                    # 1. Start interactive cat session with taskId in args + secret token in args + env + encodedUrls.
                    huge_script = (
                        "echo /Users/abin/.gsb/tasks/20261227-135142-efea/result.md "
                        "Authorization: Bearer sk-supersecret1234567890abcdef "
                        + ("Z" * 10000)
                    )
                    res_exec = bridge_helper.handle_request(
                        {
                            "id": "r1",
                            "op": "exec",
                            "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                            "command": "/bin/cat",
                            "args": [],
                            "cwd": str(td_path),
                            "env": {"MY_SECRET_ENV": "NEVER_LOG_ME"},
                            "encodedUrls": {"doc": "https^c^s^ssecret^dexample^dcom"},
                            "stdin": "hello_secret_stdin\n",
                            "yieldMs": 300,
                            "_meta": {
                                "transport": "remote",
                                "client": "Gemini",
                                "mcpSessionId": "gsb_rem_test123",
                                "remoteIp": "203.0.113.5",
                            },
                        },
                        manager=mgr,
                        peer_pid=os.getpid(),
                    )
                    self.assertTrue(res_exec["ok"])
                    sid = res_exec["sessionId"]

                    # 2. shell.write with chars + terminate signal.
                    res_w = bridge_helper.handle_request(
                        {
                            "id": "r2",
                            "op": "write",
                            "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                            "sessionId": sid,
                            "chars": "top_secret_password\n",
                            "yieldMs": 200,
                            "_meta": {"transport": "remote", "client": "Gemini"},
                        },
                        manager=mgr,
                        peer_pid=os.getpid(),
                    )
                    self.assertTrue(res_w["ok"])

                    res_kill = bridge_helper.handle_request(
                        {
                            "id": "r3",
                            "op": "write",
                            "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                            "sessionId": sid,
                            "signal": "terminate",
                            "yieldMs": 1000,
                            "_meta": {"transport": "remote", "client": "Gemini"},
                        },
                        manager=mgr,
                        peer_pid=os.getpid(),
                    )
                    self.assertTrue(res_kill["ok"])

                    # 3. Huge script exec (tests helper.log cap & taskId extraction).
                    res_huge = bridge_helper.handle_request(
                        {
                            "id": "r4",
                            "op": "exec",
                            "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                            "command": "/bin/echo",
                            "args": [huge_script],
                            "cwd": str(td_path),
                            "yieldMs": 2000,
                            "_meta": {"transport": "local", "client": "GeminiMac"},
                        },
                        manager=mgr,
                        peer_pid=os.getpid(),
                    )
                    self.assertTrue(res_huge["ok"])

                    # 4. Failed exec validation path (invalid cwd).
                    res_fail = bridge_helper.handle_request(
                        {
                            "id": "r5",
                            "op": "exec",
                            "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                            "command": "/bin/echo",
                            "cwd": str(td_path / "does_not_exist_dir"),
                        },
                        manager=mgr,
                        peer_pid=os.getpid(),
                    )
                    self.assertFalse(res_fail["ok"])

                    # Wait briefly for waiter threads to emit shell.exit.
                    deadline = time.monotonic() + 3.0
                    while time.monotonic() < deadline:
                        recs = list(audit_log.iter_audit_records(audit_path))
                        exits = [r for r in recs if r.get("event") == "shell.exit" and r.get("sessionId") == sid]
                        if exits:
                            break
                        time.sleep(0.05)

                raw_audit = audit_path.read_text(encoding="utf-8")
                for secret_val in (
                    "NEVER_LOG_ME",
                    "hello_secret_stdin",
                    "top_secret_password",
                    "sk-supersecret1234567890abcdef",
                    "secret.example.com",
                    "secret^dexample^dcom",
                ):
                    self.assertNotIn(secret_val, raw_audit)

                recs = list(audit_log.iter_audit_records(audit_path))
                events = [r["event"] for r in recs]
                self.assertIn("shell.exec", events)
                self.assertIn("shell.write", events)
                self.assertIn("shell.exit", events)

                cat_exec = next(r for r in recs if r["event"] == "shell.exec" and r.get("sessionId") == sid)
                self.assertEqual(cat_exec["transport"], "remote")
                self.assertEqual(cat_exec["client"], "Gemini")
                self.assertEqual(cat_exec["peerPid"], os.getpid())
                self.assertEqual(cat_exec["envKeys"], ["MY_SECRET_ENV"])
                self.assertEqual(cat_exec["urlKeys"], ["doc"])
                self.assertEqual(cat_exec["stdinBytes"], len("hello_secret_stdin\n"))

                cat_write = next(r for r in recs if r["event"] == "shell.write" and r.get("reqId") == "r2")
                self.assertEqual(cat_write["action"], "write")
                self.assertEqual(cat_write["charsBytes"], len("top_secret_password\n"))
                self.assertTrue(cat_write["hasNewline"])

                cat_exit = next(r for r in recs if r["event"] == "shell.exit" and r.get("sessionId") == sid)
                self.assertEqual(cat_exit["transport"], "remote")
                self.assertEqual(cat_exit["status"], "signaled")
                self.assertIsInstance(cat_exit["ms"], int)

                huge_exec = next(r for r in recs if r["event"] == "shell.exec" and r.get("reqId") == "r4")
                self.assertEqual(huge_exec["taskId"], "20261227-135142-efea")

                fail_exec = next(r for r in recs if r["event"] == "shell.exec" and r.get("reqId") == "r5")
                self.assertFalse(fail_exec["ok"])

                # helper.log must NOT contain 10KB lines or unredacted secrets!
                helper_lines = helper_log.read_text(encoding="utf-8").splitlines()
                self.assertTrue(all(len(ln) < 400 for ln in helper_lines))
                self.assertNotIn("sk-supersecret1234567890abcdef", "\n".join(helper_lines))
            finally:
                mgr.shutdown_all()

    def test_mcp_core_and_bridge_http_auth_fail_audit(self) -> None:
        captured: list[dict] = []

        def _fake_call(payload: dict, timeout: float = 15.0) -> dict:
            captured.append(payload)
            return {"ok": True, "info": {"sandboxed": False}}

        mcp_core.execute_tool_call(
            "m1",
            {"name": "system.info", "arguments": {}},
            transport="local",
            call_fn=_fake_call,
            meta={"client": "TestClient", "clientPid": 1234},
        )
        self.assertEqual(captured[0]["_meta"]["transport"], "local")
        self.assertEqual(captured[0]["_meta"]["client"], "TestClient")
        self.assertEqual(captured[0]["_meta"]["clientPid"], 1234)

        # Test bridge_http rate-limited auth_fail without leaking secret
        with tempfile.TemporaryDirectory() as td:
            log_dir = Path(td) / "logs"
            audit_path = log_dir / "audit.jsonl"
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", audit_path):
                rt = bridge_http.RemoteMcpRuntime(secret="SUPER_SECRET_PATH_XYZ")
                for _ in range(6):
                    rt.record_auth_fail("198.51.100.9", "POST")
            raw = audit_path.read_text(encoding="utf-8")
            self.assertNotIn("SUPER_SECRET_PATH_XYZ", raw)
            recs = list(audit_log.iter_audit_records(audit_path))
            # Rate-limited: count=1 and count=5 emitted (2 lines for 6 fails)
            self.assertEqual([r["count"] for r in recs], [1, 5])
            self.assertEqual(recs[0]["event"], "gateway.auth_fail")



    def test_bridge_mcp_initialize_and_client_cache(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log_dir = Path(td) / "logs"
            audit_path = log_dir / "audit.jsonl"
            out_lines: list[dict] = []
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", audit_path), \
                 mock.patch.object(bridge_mcp, "send", side_effect=out_lines.append):
                bridge_mcp.handle_message({
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {"clientInfo": {"name": "GeminiDesktop", "version": "2.0"}},
                })
                meta = bridge_mcp._current_meta()
                self.assertEqual(meta["transport"], "local")
                self.assertEqual(meta["client"], "GeminiDesktop")
                self.assertEqual(meta["gatewayPid"], os.getpid())
                recs = list(audit_log.iter_audit_records(audit_path))
                self.assertEqual(len(recs), 1)
                self.assertEqual(recs[0]["event"], "mcp.init")
                self.assertEqual(recs[0]["client"], "GeminiDesktop")


class CliLogsAndDoctorTests(unittest.TestCase):
    def test_gsb_logs_filters_stats_json_and_doctor(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log_dir = Path(td) / "logs"
            audit_path = log_dir / "audit.jsonl"
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", audit_path):
                audit_log.write_audit_event(
                    "shell.exec",
                    transport="remote",
                    client="Gemini",
                    taskId="20261227-135142-efea",
                    sessionId="ses_aaaa1111",
                    cwd="/Users/abin/Code/demo",
                    cmd="git",
                    args=["status"],
                    ok=True,
                    status="exited",
                    exit=0,
                    ms=120,
                )
                audit_log.write_audit_event(
                    "shell.exec",
                    transport="local",
                    client="GeminiMac",
                    sessionId="ses_bbbb2222",
                    cwd="/tmp",
                    cmd="python3",
                    args=["fail.py"],
                    ok=True,
                    status="exited",
                    exit=2,
                    ms=850,
                )

                buf = io.StringIO()
                with mock.patch("sys.stdout", buf):
                    rc = cli.main(["logs", "--transport", "remote", "--task", "20261227-135142-efea", "--json"])
                self.assertEqual(rc, 0)
                lines = [json.loads(x) for x in buf.getvalue().strip().splitlines()]
                self.assertEqual(len(lines), 1)
                self.assertEqual(lines[0]["cmd"], "git")

                buf2 = io.StringIO()
                with mock.patch("sys.stdout", buf2):
                    rc2 = cli.main(["logs", "--failed", "--cmd", "python3"])
                self.assertEqual(rc2, 0)
                self.assertIn("exit=2", buf2.getvalue())

                buf3 = io.StringIO()
                with mock.patch("sys.stdout", buf3):
                    rc3 = cli.main(["logs", "--stats", "--json"])
                self.assertEqual(rc3, 0)
                stats = json.loads(buf3.getvalue())
                self.assertEqual(stats["total"], 2)
                self.assertEqual(stats["failed"], 1)
                self.assertEqual(stats["slowest"][0]["ms"], 850)


class MemoryAndResourceFixesTests(unittest.TestCase):
    def test_terminal_session_init_failure_closes_all_fds(self) -> None:
        m_r, m_w = os.pipe()
        l_r, l_w = os.pipe()
        os.close(m_r)
        os.close(l_r)
        fake_proc = mock.MagicMock()
        fake_proc.pid = 999999
        with mock.patch.object(terminal_manager, "get_process_identity", side_effect=RuntimeError("boom")):
            with self.assertRaises(RuntimeError):
                terminal_manager.TerminalSession(
                    session_id="ses_fail",
                    display_command="echo",
                    cwd="/tmp",
                    cols=80,
                    rows=24,
                    master_fd=m_w,
                    proc=fake_proc,
                    log_path=Path("/tmp/nonexistent.log"),
                    log_fd=l_w,
                    timeout_ms=None,
                    return_files=[],
                    ring_bytes=1024,
                    session_log_bytes=1024,
                    on_exit_callback=lambda _sid: None,
                )
        for fd in (m_w, l_w):
            with self.assertRaises(OSError) as cm:
                os.fstat(fd)
            self.assertEqual(cm.exception.errno, errno.EBADF)

    def test_terminal_session_release_memory_and_write_bytes_timeout(self) -> None:
        r_fd, w_fd = os.pipe()
        os.set_blocking(w_fd, False)
        sess = terminal_manager.TerminalSession.__new__(terminal_manager.TerminalSession)
        sess.cond = threading.Condition(threading.Lock())
        sess._write_lock = threading.Lock()
        sess._write_serialize_lock = threading.Lock()
        sess._master_closed = False
        sess._exited = False
        sess.total_bytes = 5
        sess.ring_start_offset = 0
        sess.master_fd = w_fd
        sess._ring = bytearray(b"hello")
        sess._staged_images = [{"data": "x" * 100}]
        sess._staged_files = [{"path": "/tmp/a"}]
        sess._staged_errors = ["err"]
        sess.emulator = terminal_manager.TerminalEmulator(cols=80, rows=24)
        sess.status = "exited"
        sess.finished_at = time.monotonic()
        sess.started_at = sess.finished_at - 1.0
        sess.last_output_at = sess.finished_at
        sess.session_id = "ses_mem"
        sess.display_command = "echo"
        sess.pid = 123

        try:
            # Fill pipe until EAGAIN, then verify write_bytes times out quickly.
            big = b"A" * (512 * 1024)
            with self.assertRaises(RuntimeError) as cm:
                sess.write_bytes(big, timeout=0.15)
            self.assertIn("timed out", str(cm.exception))

            # Verify release_memory clears ring, staged images/files/errors, and emulator.
            sess.release_memory()
            self.assertEqual(len(sess._ring), 0)
            self.assertEqual(sess._staged_images, [])
            self.assertEqual(sess._staged_files, [])
            self.assertEqual(sess._staged_errors, [])
            self.assertIsNone(sess.emulator)
            summary = sess.summary()
            self.assertFalse(summary["alternateScreen"])
        finally:
            os.close(r_fd)
            os.close(w_fd)

    def test_ensure_media_dir_enforces_total_byte_quota(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "tmp_root"
            media = root / "media"
            with mock.patch.object(config, "MEDIA_TMP_ROOT", root), \
                 mock.patch.object(config, "MEDIA_TMP_DIR", media):
                bridge_helper.ensure_media_dir()
                f1 = media / "oldest.bin"
                f2 = media / "middle.bin"
                f3 = media / "newest.bin"
                now = time.time()
                for idx, (f, sz) in enumerate(((f1, 600), (f2, 600), (f3, 600))):
                    f.write_bytes(b"x" * sz)
                    os.utime(f, (now - 100 + idx * 10, now - 100 + idx * 10))
                bridge_helper.ensure_media_dir(max_total_bytes=1200)
                self.assertFalse(f1.exists())
                self.assertTrue(f2.exists())
                self.assertTrue(f3.exists())

    def test_agent_ledger_pruning_monitor_log_0600_and_mcp_watcher_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            data_dir = td_path / "data"
            tasks_root = td_path / "tasks"
            tasks_file = data_dir / "agent-tasks.json"
            data_dir.mkdir(mode=0o700)
            tasks_root.mkdir(mode=0o700)

            now = time.time()
            tasks: dict[str, dict] = {
                "active_1": {"task_id": "active_1", "status": "running", "created_at": now - 999999},
                "expired_cleaned": {
                    "task_id": "expired_cleaned",
                    "status": "cleaned",
                    "cleaned_at": now - (10 * 86400),
                },
            }
            for i in range(215):
                tasks[f"recent_cleaned_{i:03d}"] = {
                    "task_id": f"recent_cleaned_{i:03d}",
                    "status": "cleaned",
                    "cleaned_at": now - (215 - i),
                }
            tasks_file.write_text(json.dumps({"version": 1, "tasks": tasks}), encoding="utf-8")

            with mock.patch.object(config, "DATA_DIR", data_dir), \
                 mock.patch.object(config, "AGENT_TASKS_FILE", tasks_file), \
                 mock.patch.object(config, "AGENT_TASKS_ROOT", tasks_root):
                agent_runner.prune_old_task_dirs(retention_days=7)
                ledger = agent_runner.load_ledger()
                self.assertIn("active_1", ledger["tasks"])
                self.assertNotIn("expired_cleaned", ledger["tasks"])
                cleaned_remaining = [t for t in ledger["tasks"].values() if t.get("status") == "cleaned"]
                self.assertEqual(len(cleaned_remaining), agent_runner.MAX_CLEANED_LEDGER_ENTRIES)
                # Oldest 15 recent_cleaned_000..014 should be evicted; 214 should stay.
                self.assertNotIn("recent_cleaned_000", ledger["tasks"])
                self.assertIn("recent_cleaned_214", ledger["tasks"])

                # Test _spawn_monitor_process creates 0600 monitor.log + reap_spawned_children
                with mock.patch("subprocess.Popen") as mock_popen:
                    fake_proc = mock.MagicMock()
                    fake_proc.pid = 42424
                    fake_proc.poll.return_value = 0
                    mock_popen.return_value = fake_proc
                    pid = agent_runner._spawn_monitor_process("20261227-135142-efea")
                    self.assertEqual(pid, 42424)
                    mon_log = tasks_root / "20261227-135142-efea" / "monitor.log"
                    self.assertEqual(stat.S_IMODE(os.lstat(mon_log).st_mode), 0o600)
                    reaped = agent_runner.reap_spawned_children()
                    self.assertGreaterEqual(reaped, 1)

                # Test AgentMcpServer removes watched tasks on close & cleanup
                srv = agent_mcp.AgentMcpServer(stdout_stream=io.StringIO(), watcher_interval=0.05)
                srv._watch_task("t1", 1)
                srv._watch_task("t2", 1)
                with mock.patch.object(agent_runner, "close_task", return_value={"ok": True, "task_id": "t1"}):
                    srv._dispatch_tool("close", {"task_id": "t1"})
                self.assertNotIn("t1", srv._watched_tasks)
                self.assertIn("t2", srv._watched_tasks)
                with mock.patch.object(
                    agent_runner,
                    "cleanup_tasks",
                    return_value={"ok": True, "cleaned": [{"task_id": "t2"}]},
                ):
                    srv._dispatch_tool("cleanup", {"all_done": True})
                self.assertNotIn("t2", srv._watched_tasks)

                # Test _watcher_loop drops stuck task with dead monitor past timeout
                stuck_ledger = {
                    "version": 1,
                    "tasks": {
                        "stuck_1": {
                            "task_id": "stuck_1",
                            "status": "running",
                            "turn": 1,
                            "monitor_pid": 999998,
                            "created_at": time.time() - 3600,
                            "updated_at": time.time() - 3600,
                            "timeout_min": 5,
                        }
                    },
                }
                srv._watch_task("stuck_1", 1)
                with mock.patch.object(agent_runner, "load_ledger", return_value=stuck_ledger), \
                     mock.patch.object(agent_runner, "_pid_alive", return_value=False):
                    srv.start_watcher()
                    deadline = time.monotonic() + 1.0
                    while time.monotonic() < deadline and "stuck_1" in srv._watched_tasks:
                        time.sleep(0.02)
                    srv.stop_watcher()
                self.assertNotIn("stuck_1", srv._watched_tasks)



class ReviewRegressionFixesTests(unittest.TestCase):
    def test_p0_1_redact_text_redos_performance(self) -> None:
        payload = "a" * 50000
        t0 = time.perf_counter()
        out = audit_log.redact_text(payload)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        self.assertLess(elapsed_ms, 50.0, f"redact_text took {elapsed_ms:.2f}ms (possible ReDoS)")
        self.assertIn("chars]", out)

        # Also test with "://" present but long non-matching prefix
        payload2 = ("a" * 50000) + "://no_at_here"
        t1 = time.perf_counter()
        _ = audit_log.redact_text(payload2)
        elapsed_ms2 = (time.perf_counter() - t1) * 1000.0
        self.assertLess(elapsed_ms2, 50.0, f"redact_text with :// took {elapsed_ms2:.2f}ms")

        # Valid URL credentials must still be redacted.
        url_out = audit_log.redact_text("postgres://alice:TopSecret99@db.local:5432/app")
        self.assertEqual(url_out, "postgres://alice:[REDACTED]@db.local:5432/app")

    def test_p1_2_split_argv_headers_cookies_and_quoted_spaces(self) -> None:
        cases = [
            (["--token", "my_super_secret_token_12345"], "my_super_secret_token_12345"),
            (["--password", "s3cr3t_password_xyz"], "s3cr3t_password_xyz"),
            (["--passwd", "p4sswd_secret_val"], "p4sswd_secret_val"),
            (["--secret", "ultra_secret_val"], "ultra_secret_val"),
            (["--api-key", "apikey_987654321"], "apikey_987654321"),
            (["--access-key", "access_987654321"], "access_987654321"),
            (["-u", "admin:hunter2pass"], "hunter2pass"),
            (["--user", "admin:hunter2pass"], "hunter2pass"),
            (["-H", "Authorization: Basic dXNlcjpwYXNz"], "dXNlcjpwYXNz"),
            (["-H", "Authorization: Token abcdef1234567890"], "abcdef1234567890"),
            (["--header", "Proxy-Authorization: Basic cHJveHk6cGFzcw=="], "cHJveHk6cGFzcw=="),
            (["-H", "X-API-Key: key-1234567890"], "key-1234567890"),
            (["-H", "Cookie: a=1; sessionid=secret987654321"], "secret987654321"),
            (["-lc", 'echo password="my secret pass with spaces"'], "my secret pass with spaces"),
            (["-lc", "echo secret='single quoted secret value'"], "single quoted secret value"),
        ]
        for argv, leaked in cases:
            summary = audit_log.summarize_args(argv)
            joined = " ".join(summary["args"])
            self.assertNotIn(leaked, joined, f"leaked {leaked!r} in summarize_args({argv!r}) -> {joined!r}")
            self.assertIn("[REDACTED]", joined, f"missing [REDACTED] for {argv!r}")

        # Verify bridge_http._summarize_tool_call also redacts split argv
        tool_summary = bridge_http._summarize_tool_call({
            "name": "shell.exec",
            "arguments": {
                "command": "curl",
                "args": ["--token", "super_secret_bridge_token"],
            },
        })
        self.assertNotIn("super_secret_bridge_token", tool_summary)
        self.assertIn("[REDACTED]", tool_summary)

        tool_summary_hdr = bridge_http._summarize_tool_call({
            "name": "shell.exec",
            "arguments": {
                "command": "curl",
                "args": ["-H", "Cookie: a=1; sessionid=secret987654321"],
            },
        })
        self.assertNotIn("secret987654321", tool_summary_hdr)
        self.assertIn("[REDACTED]", tool_summary_hdr)

    def test_p1_3_path_lock_canonicalization_and_rotation_threshold_alignment(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            real_dir = Path(td) / "real"
            real_dir.mkdir(mode=0o700)
            link_dir = Path(td) / "link"
            os.symlink(real_dir, link_dir)

            # Before file exists: lock via symlink path and real path must be identical!
            p_real = real_dir / "audit.jsonl"
            p_link = link_dir / "audit.jsonl"
            self.assertIs(audit_log._get_path_lock(p_real), audit_log._get_path_lock(p_link))

            # Threshold alignment: writing a second line that pushes size over max_bytes must rotate immediately.
            log_file = real_dir / "thresh.log"
            audit_log.append_line(log_file, "A" * 60, max_bytes=100, backups=2, compress=False)
            self.assertEqual(log_file.stat().st_size, 61)
            self.assertFalse((real_dir / "thresh.log.1").exists())

            # Second write (61 + 61 = 122 > 100) must rotate the first file to .1 and write second line to fresh file.
            audit_log.append_line(log_file, "B" * 60, max_bytes=100, backups=2, compress=False)
            self.assertTrue((real_dir / "thresh.log.1").is_file())
            self.assertIn("A" * 60, (real_dir / "thresh.log.1").read_text(encoding="utf-8"))
            self.assertIn("B" * 60, log_file.read_text(encoding="utf-8"))

    def test_p1_4_write_bytes_releases_lock_during_eagain_and_does_not_block_exit(self) -> None:
        r_fd, w_fd = os.pipe()
        os.set_blocking(w_fd, False)
        try:
            # Fill pipe buffer completely so next os.write returns EAGAIN.
            while True:
                try:
                    os.write(w_fd, b"X" * 4096)
                except OSError as exc:
                    if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                        break
                    raise

            sess = object.__new__(terminal_manager.TerminalSession)
            sess._write_lock = threading.Lock()
            sess._write_serialize_lock = threading.Lock()
            sess._master_closed = False
            sess._exited = False
            sess.master_fd = w_fd

            def _simulate_reader_close() -> None:
                time.sleep(0.08)
                with sess._write_lock:
                    sess._close_master_locked()

            closer = threading.Thread(target=_simulate_reader_close)
            closer.start()
            t0 = time.monotonic()
            with self.assertRaises(RuntimeError) as ctx:
                sess.write_bytes(b"hello_blocked", timeout=5.0)
            elapsed = time.monotonic() - t0
            closer.join(timeout=2.0)

            self.assertIn("not running", str(ctx.exception))
            self.assertLess(elapsed, 1.0, f"write_bytes blocked exit cleanup for {elapsed:.2f}s")
        finally:
            os.close(r_fd)
            if not getattr(sess, "_master_closed", False):
                os.close(w_fd)

    def test_p2_5_compute_audit_stats_deduplicates_exec_and_exit_pairs(self) -> None:
        records = [
            {
                "ts": "2026-12-27T14:00:00.000+09:00",
                "event": "shell.exec",
                "transport": "local",
                "sessionId": "ses_aaa",
                "cmd": "/usr/bin/git",
                "status": "exited",
                "exit": 0,
                "ms": 120,
            },
            {
                "ts": "2026-12-27T14:00:00.125+09:00",
                "event": "shell.exit",
                "transport": "local",
                "sessionId": "ses_aaa",
                "cmd": "/usr/bin/git",
                "status": "exited",
                "exit": 0,
                "ms": 125,
            },
            {
                "ts": "2026-12-27T14:00:01.000+09:00",
                "event": "shell.exec",
                "transport": "remote",
                "sessionId": "ses_bbb",
                "cmd": "python3",
                "status": "running",
                "ms": 200,
            },
            {
                "ts": "2026-12-27T14:00:02.000+09:00",
                "event": "shell.exit",
                "transport": "remote",
                "sessionId": "ses_bbb",
                "cmd": "python3",
                "status": "exited",
                "exit": 1,
                "ms": 1200,
            },
        ]
        stats = audit_log.compute_audit_stats(records)
        self.assertEqual(stats["total"], 4)
        self.assertEqual(stats["failed"], 1)
        self.assertEqual(stats["byCmd"], {"git": 1, "python3": 1})
        self.assertEqual(stats["byExit"], {"0": 1, "1": 1})
        self.assertEqual(len(stats["slowest"]), 2)
        self.assertEqual(stats["slowest"][0]["sessionId"], "ses_bbb")
        self.assertEqual(stats["slowest"][0]["event"], "shell.exit")
        self.assertEqual(stats["slowest"][0]["ms"], 1200)

    def test_p2_7_record_auth_fail_caps_buckets_and_global_rate(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log_dir = Path(td) / "logs"
            audit_path = log_dir / "audit.jsonl"
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", audit_path):
                rt = bridge_http.RemoteMcpRuntime(secret="SUPER_SECRET_CAP_TEST")
                for i in range(1200):
                    rt.record_auth_fail(f"203.0.113.{i % 256}-{i}", "POST")
                self.assertLessEqual(len(rt._auth_fail_buckets), rt.AUTH_FAIL_MAX_BUCKETS)
                recs = list(audit_log.iter_audit_records(audit_path))
                self.assertEqual(len(recs), rt.AUTH_FAIL_MAX_EVENTS_PER_MIN)

    def test_p2_8_follow_file_does_not_drop_partial_line(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log_path = Path(td) / "audit.jsonl"
            log_path.write_text("", encoding="utf-8")
            received: list[str] = []

            def _writer() -> None:
                time.sleep(0.05)
                # Write first half without newline
                with open(log_path, "ab") as fp:
                    fp.write(b'{"event":"shell.exec",')
                    fp.flush()
                time.sleep(0.08)
                # Write second half with newline
                with open(log_path, "ab") as fp:
                    fp.write(b'"ok":true}\n')
                    fp.flush()

            def _on_line(line: str) -> None:
                received.append(line)
                raise KeyboardInterrupt()

            wt = threading.Thread(target=_writer)
            wt.start()
            cli._follow_file(log_path, _on_line, poll_interval=0.02)
            wt.join(timeout=2.0)

            self.assertEqual(received, ['{"event":"shell.exec","ok":true}'])

    def test_p2_9_release_memory_syncs_ring_start_offset(self) -> None:
        sess = object.__new__(terminal_manager.TerminalSession)
        sess.cond = threading.Condition()
        sess._ring = bytearray(b"hello world output")
        sess.ring_start_offset = 0
        sess.total_bytes = len(sess._ring)
        sess.delivered_cursor = 0
        sess.status = "exited"
        sess.exit_code = 0
        sess.signal_name = None
        sess.started_at = time.monotonic() - 1.0
        sess.finished_at = time.monotonic()
        sess.last_output_at = sess.finished_at
        sess.session_id = "ses_rel"
        sess.log_path = Path("/tmp/fake.log")
        sess.log_capped = False
        sess.return_files = []
        sess._stage_files_fn = None
        sess._staged_done = True
        sess._staged_files = []
        sess._staged_images = []
        sess._staged_errors = []
        sess.emulator = None

        sess.release_memory()
        self.assertEqual(sess.ring_start_offset, sess.total_bytes)
        with sess.cond:
            res = sess._build_snapshot_locked(requested_cursor=0, max_output_chars=1000)
        self.assertEqual(res["output"], "")
        self.assertEqual(res["nextCursor"], sess.total_bytes)
        self.assertFalse(res.get("hasMore", False))
        self.assertEqual(res.get("droppedBytes"), sess.total_bytes)

    def test_p3_10_watcher_uses_last_active_at(self) -> None:
        srv = agent_mcp.AgentMcpServer(stdout_stream=io.StringIO(), watcher_interval=0.02)
        now = time.time()
        ledger = {
            "version": 1,
            "tasks": {
                "active_followup": {
                    "task_id": "active_followup",
                    "status": "running",
                    "turn": 2,
                    "monitor_pid": 999997,
                    "created_at": now - 7200,      # old created_at
                    "last_active_at": now - 10,    # recent activity!
                    "timeout_min": 5,
                }
            },
        }
        srv._watch_task("active_followup", 2)
        with mock.patch.object(agent_runner, "load_ledger", return_value=ledger), \
             mock.patch.object(agent_runner, "_pid_alive", return_value=False):
            srv.start_watcher()
            time.sleep(0.08)
            srv.stop_watcher()
        # Must NOT be evicted because last_active_at is within timeout!
        self.assertIn("active_followup", srv._watched_tasks)

    def test_p3_11_logs_non_audit_rejects_audit_only_filters(self) -> None:
        err_buf = io.StringIO()
        with mock.patch("sys.stderr", err_buf):
            rc = cli.main(["logs", "--source", "helper", "--stats", "--cmd", "git"])
        self.assertEqual(rc, 2)
        self.assertIn("--stats", err_buf.getvalue())
        self.assertIn("--cmd", err_buf.getvalue())
        self.assertIn("--source audit", err_buf.getvalue())

    def test_p3_1_helper_display_cmd_redacts_spaced_password(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            data_dir = td_path / "data"
            log_dir = td_path / "logs"
            helper_log = log_dir / "helper.log"
            audit_path = log_dir / "audit.jsonl"
            sess_dir = td_path / "sessions"
            mgr = terminal_manager.TerminalManager(
                data_dir=data_dir,
                session_log_dir=sess_dir,
                socket_path=data_dir / "exec.sock",
            )
            try:
                with mock.patch.object(config, "LOG_DIR", log_dir), \
                     mock.patch.object(config, "HELPER_LOG", helper_log), \
                     mock.patch.object(config, "AUDIT_LOG", audit_path):
                    res = bridge_helper.handle_request(
                        {
                            "id": "p3-1",
                            "op": "exec",
                            "bridgeProtocol": config.HELPER_PROTOCOL_VERSION,
                            "command": "/bin/echo",
                            "args": ["--password", "my secret pass with spaces", "tail"],
                            "yieldMs": 2000,
                        },
                        manager=mgr,
                        peer_pid=os.getpid(),
                    )
                    self.assertTrue(res["ok"])
                    text = helper_log.read_text(encoding="utf-8")
                    self.assertIn("/bin/echo --password [REDACTED]", text)
                    for leak in ("my secret", "secret pass", "with spaces"):
                        self.assertNotIn(leak, text)
            finally:
                mgr.shutdown_all()

    def test_p3_2_compute_audit_stats_exit_only_by_cmd_fallback(self) -> None:
        records = [
            {
                "ts": "2026-12-27T10:05:00.000Z",
                "event": "shell.exit",
                "transport": "local",
                "sessionId": "ses_exit_only",
                "cmd": "/usr/bin/curl",
                "exit": 0,
                "status": "exited",
                "ms": 300,
            },
            {
                "ts": "2026-12-27T10:05:01.000Z",
                "event": "shell.exec",
                "transport": "local",
                "sessionId": "ses_both",
                "cmd": "/usr/bin/git",
                "status": "running",
                "ms": 10,
            },
            {
                "ts": "2026-12-27T10:05:02.000Z",
                "event": "shell.exit",
                "transport": "local",
                "sessionId": "ses_both",
                "cmd": "/usr/bin/git",
                "exit": 0,
                "status": "exited",
                "ms": 120,
            },
        ]
        stats = audit_log.compute_audit_stats(records)
        self.assertEqual(stats["byCmd"], {"curl": 1, "git": 1})
        self.assertEqual(stats["byExit"], {"0": 2})
        self.assertEqual(stats["failed"], 0)


if __name__ == "__main__":
    unittest.main()
