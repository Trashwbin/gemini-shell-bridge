#!/usr/bin/env python3
"""End-to-end and unit tests for gemini-shell-bridge PTY terminal sessions.

Uses Python standard library unittest only, runs completely offline, and isolates
all helper instances, Unix sockets, logs, and fake SwiftData stores in temporary
directories without touching any live user services or databases.
"""
from __future__ import annotations

import base64
import json
import os
import signal
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

from src import config, registrar  # noqa: E402
from src.terminal_manager import TerminalManager, get_process_identity  # noqa: E402
from src.terminal_vt import TerminalEmulator, render_clean_text  # noqa: E402
from src.url_tokens import decode_encoded_urls, encode_url_token, expand_url_placeholders  # noqa: E402


def encode_gsb_url(url: str) -> str:
    return encode_url_token(url)


def make_test_url(path: str = "/test") -> str:
    # Assemble scheme dynamically so static scanners don't treat test literals as live links.
    return "https" + "://" + "example.invalid" + path


# Minimal valid 1x1 transparent PNG
TINY_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
)


def send_socket_req(sock_path: Path, payload: dict, timeout: float = 20.0) -> dict:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(str(sock_path))
        s.sendall((json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8"))
        chunks: list[bytes] = []
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
            if b"\n" in chunk:
                break
        line = b"".join(chunks).split(b"\n", 1)[0]
        return json.loads(line)
    finally:
        s.close()


class IsolatedHelperProcess:
    """Context helper managing an isolated bridge_helper.py subprocess in a temp directory."""

    def __init__(self, tmp_root: Path) -> None:
        self.tmp_root = tmp_root
        self.data_dir = tmp_root / "data"
        self.log_dir = tmp_root / "logs"
        self.media_root = tmp_root / "media_root"
        self.socket_path = self.data_dir / "exec.sock"
        self.proc: subprocess.Popen | None = None

    def env(self) -> dict[str, str]:
        e = dict(os.environ)
        e["GSB_DATA_DIR"] = str(self.data_dir)
        e["GSB_LOG_DIR"] = str(self.log_dir)
        e["GSB_MEDIA_TMP_ROOT"] = str(self.media_root)
        e["GSB_SOCKET_PATH"] = str(self.socket_path)
        launcher = config.resolve_pty_launcher()
        if launcher is not None:
            e["GSB_PTY_LAUNCHER"] = str(launcher)
        return e

    def start(self, timeout: float = 5.0) -> None:
        self.proc = subprocess.Popen(
            [sys.executable, str(REPO_DIR / "src" / "bridge_helper.py")],
            env=self.env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                out, err = self.proc.communicate(timeout=1.0)
                raise RuntimeError(
                    f"test helper exited early rc={self.proc.returncode}: {err.decode('utf-8', 'replace')}"
                )
            if self.socket_path.exists():
                try:
                    res = send_socket_req(self.socket_path, {"id": "boot", "op": "info"}, timeout=1.0)
                    if res.get("ok"):
                        return
                except Exception:
                    pass
            time.sleep(0.05)
        raise TimeoutError("test helper socket did not become ready")

    def stop(self, sig: int = signal.SIGTERM) -> None:
        if self.proc is None:
            return
        if self.proc.poll() is None:
            self.proc.send_signal(sig)
            try:
                self.proc.wait(timeout=4.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2.0)
        for stream in (self.proc.stdout, self.proc.stderr, self.proc.stdin):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        self.proc = None


class TestUrlTokens(unittest.TestCase):
    def test_decode_and_expand_raw_and_shell_safe(self) -> None:
        u = make_test_url("/a-b/c_d~e?x=1&y=$(id)&z='q'&caret=a^b&next=" + make_test_url("/nested:8080/p") + "#frag")
        tok = encode_gsb_url(u)
        self.assertNotIn(":", tok)
        self.assertNotIn("/", tok)
        self.assertNotIn(".", tok)
        aliases = decode_encoded_urls({"U1": tok})
        self.assertEqual(expand_url_placeholders("{{GSB_URL.u1}}", aliases), u)
        quoted = expand_url_placeholders("curl {{GSB_URL_SH.u1}}", aliases)
        self.assertTrue(quoted.startswith("curl '"))
        self.assertNotIn("{{GSB_URL", quoted)

    def test_ipv6_http_and_utf8_roundtrip(self) -> None:
        urls = [
            "http" + "://[::1]:8080/health?q=中文&tag=a^b",
            "https" + "://user:pass@127.0.0.1:9443/a//b?k=1&v=2%203",
        ]
        for idx, u in enumerate(urls):
            tok = encode_gsb_url(u)
            self.assertEqual(decode_encoded_urls({f"u{idx}": tok})[f"u{idx}"], u)

    def test_unknown_placeholder_fails_fast_even_without_encoded_urls(self) -> None:
        with self.assertRaises(ValueError):
            expand_url_placeholders("curl {{GSB_URL.missing}}", {})
        with self.assertRaises(ValueError):
            expand_url_placeholders("curl {{GSB_URL_SH.missing}}", {})

    def test_non_gsb_templates_untouched(self) -> None:
        tpl = "echo {{ foo }} {{ .Values.bar }} {{ secrets.TOKEN }}"
        self.assertEqual(expand_url_placeholders(tpl, {}), tpl)

    def test_limits_and_invalid_urls(self) -> None:
        long_ok = make_test_url("/" + ("a" * 15800))
        self.assertLessEqual(len(long_ok.encode("utf-8")), 16384)
        aliases = decode_encoded_urls({"big": encode_gsb_url(long_ok)})
        self.assertEqual(aliases["big"], long_ok)

        prefix = make_test_url("/")
        exact = prefix + ("a" * (16384 - len(prefix.encode("utf-8"))))
        self.assertEqual(len(exact.encode("utf-8")), 16384)
        token = encode_gsb_url(exact)
        self.assertLessEqual(len(token), 32768)
        schema_prop = config.get_tools()[1]["inputSchema"]["properties"]["encodedUrls"]["additionalProperties"]
        self.assertEqual(schema_prop["maxLength"], 32768)
        self.assertEqual(schema_prop["pattern"], r"^[^\s:/.]+$")
        self.assertEqual(decode_encoded_urls({"exact": token})["exact"], exact)
        dense_slashes = prefix + ("/" * (16384 - len(prefix.encode("utf-8"))))
        self.assertEqual(len(dense_slashes.encode("utf-8")), 16384)
        self.assertEqual(decode_encoded_urls({"dense": encode_gsb_url(dense_slashes)})["dense"], dense_slashes)
        with self.assertRaises(ValueError):
            decode_encoded_urls({"over": token + "a"})

        too_long = make_test_url("/" + ("a" * 16400))
        with self.assertRaises(ValueError):
            decode_encoded_urls({"big": encode_gsb_url(too_long)})

        # Reject unescaped ':', '/', '.'
        with self.assertRaises(ValueError):
            decode_encoded_urls({"raw_dot": "https^c^s^sexample.invalid^s"})
        with self.assertRaises(ValueError):
            decode_encoded_urls({"raw_slash": "https^c^s^sexample^dinvalid/a"})
        with self.assertRaises(ValueError):
            decode_encoded_urls({"raw_colon": "https:^s^sexample^dinvalid"})

        # Reject invalid or dangling '^' escapes
        with self.assertRaises(ValueError):
            decode_encoded_urls({"bad_esc": "https^c^s^sexample^xinvalid"})
        with self.assertRaises(ValueError):
            decode_encoded_urls({"upper_esc": "https^c^s^sexample^Dinvalid"})
        with self.assertRaises(ValueError):
            decode_encoded_urls({"trailing": "https^c^s^sexample^dinvalid^"})

        with self.assertRaises(ValueError):
            decode_encoded_urls({"bad": encode_gsb_url("file" + ":///etc/passwd")})

        with self.assertRaises(ValueError):
            decode_encoded_urls({"sp": encode_gsb_url(make_test_url("/a b"))})

        with self.assertRaises(ValueError):
            decode_encoded_urls({"u1": encode_gsb_url(make_test_url("/1")), "U1": encode_gsb_url(make_test_url("/2"))})


class TestTerminalVT(unittest.TestCase):
    def test_streaming_utf8_and_escape_chunks(self) -> None:
        emu = TerminalEmulator(cols=40, rows=5)
        raw = "\x1b[32m你好世界\x1b[0m\r\n".encode("utf-8")
        for i in range(0, len(raw), 2):
            emu.feed(raw[i : i + 2])
        self.assertIn("你好世界", emu.snapshot()["screen"])

    def test_clean_text_progress_cr_and_backspace(self) -> None:
        raw = b"10%\r50%\r100%\r\nabx\bc\r\n\x1b]0;title\x1b\x1b\\OK\r\n"
        self.assertEqual(render_clean_text(raw), "100%\nabc\nOK\n")

    def test_alternate_screen_and_resize(self) -> None:
        emu = TerminalEmulator(cols=40, rows=5)
        emu.feed(b"main line\r\n")
        self.assertFalse(emu.alternate_screen)
        emu.feed(b"\x1b[?1049h\x1b[2;3HALT_TEXT")
        self.assertTrue(emu.alternate_screen)
        snap = emu.snapshot()
        self.assertIn("ALT_TEXT", snap["screen"])
        self.assertNotIn("main line", snap["screen"])
        emu.resize(20, 4)
        self.assertEqual(emu.snapshot()["cols"], 20)
        emu.feed(b"\x1b[?1049l")
        self.assertFalse(emu.alternate_screen)
        self.assertIn("main line", emu.snapshot()["screen"])


class TestTerminalSessionIntegration(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="gsb_test_")
        self.tmp_root = Path(self._tmp.name)
        self.helper = IsolatedHelperProcess(self.tmp_root)
        self.helper.start()

    def tearDown(self) -> None:
        self.helper.stop()
        self._tmp.cleanup()

    def _call(self, payload: dict, timeout: float = 20.0) -> dict:
        payload = dict(payload)
        if payload.get("op") in ("exec", "write"):
            payload.setdefault("bridgeProtocol", config.HELPER_PROTOCOL_VERSION)
        return send_socket_req(self.helper.socket_path, payload, timeout=timeout)

    def test_short_command_normal_and_nonzero(self) -> None:
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": "/bin/sh",
            "args": ["-c", "echo out_line; echo err_line >&2"],
            "cwd": str(self.tmp_root),
            "yieldMs": 5000,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "exited")
        self.assertEqual(res["exitCode"], 0)
        self.assertIn("out_line", res["output"])
        self.assertIn("err_line", res["output"])

        res2 = self._call({
            "id": "2",
            "op": "exec",
            "command": "/usr/bin/false",
            "cwd": str(self.tmp_root),
            "yieldMs": 5000,
        })
        self.assertTrue(res2["ok"])
        self.assertEqual(res2["status"], "exited")
        self.assertEqual(res2["exitCode"], 1)
        # Signaling an already-exited session: interrupt rejects, terminate is a safe no-op.
        sig_int = self._call({
            "id": "2-int",
            "op": "write",
            "sessionId": res2["sessionId"],
            "signal": "interrupt",
        })
        self.assertFalse(sig_int["ok"])
        self.assertIn("not running", sig_int["error"])
        sig_term = self._call({
            "id": "2-term",
            "op": "write",
            "sessionId": res2["sessionId"],
            "signal": "terminate",
        })
        self.assertTrue(sig_term["ok"])
        self.assertEqual(sig_term["status"], "exited")

    def test_sleep_yield_and_empty_write_poll(self) -> None:
        script = "import time; print('STEP1', flush=True); time.sleep(0.8); print('STEP2', flush=True)"
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", script],
            "cwd": str(self.tmp_root),
            "yieldMs": 250,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "running")
        sid = res["sessionId"]
        collected = res.get("output", "")
        cursor = res["nextCursor"]

        for _ in range(10):
            nxt = self._call({
                "id": "poll",
                "op": "write",
                "sessionId": sid,
                "chars": "",
                "cursor": cursor,
                "yieldMs": 2000,
            })
            self.assertTrue(nxt["ok"])
            collected += nxt.get("output", "")
            cursor = nxt["nextCursor"]
            if nxt["status"] != "running":
                self.assertEqual(nxt["status"], "exited")
                self.assertEqual(nxt["exitCode"], 0)
                break
        else:
            self.fail("session did not exit after polling")

        self.assertEqual(collected.count("STEP1"), 1)
        self.assertEqual(collected.count("STEP2"), 1)

    def test_interactive_python_repl(self) -> None:
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-i", "-q"],
            "cwd": str(self.tmp_root),
            "yieldMs": 500,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "running")
        sid = res["sessionId"]

        w1 = self._call({
            "id": "2",
            "op": "write",
            "sessionId": sid,
            "chars": "print(21 * 2)\r",
            "yieldMs": 1500,
        })
        self.assertTrue(w1["ok"])
        self.assertIn("42", w1.get("output", ""))

        w2 = self._call({
            "id": "3",
            "op": "write",
            "sessionId": sid,
            "chars": "exit()\r",
            "yieldMs": 2000,
        })
        self.assertTrue(w2["ok"])
        self.assertEqual(w2["status"], "exited")
        self.assertEqual(w2["exitCode"], 0)

    def test_ctrl_c_delivers_sigint_to_foreground_pgid(self) -> None:
        script = (
            "import signal, sys, time\n"
            "def h(signum, frame):\n"
            "    print('CAUGHT_SIGINT', flush=True)\n"
            "    sys.exit(0)\n"
            "signal.signal(signal.SIGINT, h)\n"
            "print('READY', flush=True)\n"
            "time.sleep(30)\n"
        )
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", script],
            "cwd": str(self.tmp_root),
            "yieldMs": 400,
        })
        self.assertEqual(res["status"], "running")
        sid = res["sessionId"]
        if "READY" not in res.get("output", ""):
            self._call({"id": "w0", "op": "write", "sessionId": sid, "chars": "", "yieldMs": 1000})

        w = self._call({
            "id": "2",
            "op": "write",
            "sessionId": sid,
            "chars": "\u0003",
            "yieldMs": 2000,
        })
        self.assertTrue(w["ok"])
        self.assertEqual(w["status"], "exited")
        self.assertIn("CAUGHT_SIGINT", w.get("output", ""))

    def test_tui_alternate_screen_and_resize(self) -> None:
        script = (
            "import os, signal, sys, time\n"
            "def draw(*_a):\n"
            "    sz = os.get_terminal_size()\n"
            "    sys.stdout.write('\\x1b[2J\\x1b[2;2HSIZE=%dx%d' % (sz.columns, sz.lines))\n"
            "    sys.stdout.flush()\n"
            "sys.stdout.write('\\x1b[?1049h')\n"
            "signal.signal(signal.SIGWINCH, draw)\n"
            "draw()\n"
            "time.sleep(15)\n"
        )
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", script],
            "cwd": str(self.tmp_root),
            "cols": 100,
            "rows": 30,
            "yieldMs": 400,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "running")
        self.assertTrue(res.get("alternateScreen"))
        self.assertIn("SIZE=100x30", res.get("screen", ""))
        sid = res["sessionId"]

        r2 = self._call({
            "id": "2",
            "op": "write",
            "sessionId": sid,
            "resize": {"cols": 80, "rows": 24},
            "yieldMs": 600,
        })
        self.assertTrue(r2["ok"])
        self.assertTrue(r2.get("alternateScreen"))
        self.assertIn("SIZE=80x24", r2.get("screen", ""))

        term = self._call({"id": "3", "op": "write", "sessionId": sid, "signal": "terminate", "yieldMs": 1500})
        self.assertTrue(term["ok"])
        self.assertNotEqual(term["status"], "running")

    def test_background_dev_server_and_terminate_cleanup(self) -> None:
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-u", "-m", "http.server", "0", "--bind", "127.0.0.1"],
            "cwd": str(self.tmp_root),
            "yieldMs": 600,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "running")
        sid = res["sessionId"]

        info = self._call({"id": "info", "op": "info"})
        sessions = {s["sessionId"]: s for s in info["info"]["sessions"]}
        self.assertIn(sid, sessions)
        pid = sessions[sid]["pid"]
        self.assertIsNotNone(get_process_identity(pid))

        stop_res = self._call({
            "id": "2",
            "op": "write",
            "sessionId": sid,
            "signal": "terminate",
            "yieldMs": 2000,
        })
        self.assertTrue(stop_res["ok"])
        self.assertIn(stop_res["status"], ("signaled", "exited"))
        time.sleep(0.2)
        self.assertIsNone(get_process_identity(pid))

    def test_encoded_urls_special_chars_long_url_and_no_log_leak(self) -> None:
        special = make_test_url("/path?a=1&b=$(id)&c='quote'#h")
        tok_special = encode_gsb_url(special)

        # 1) args + env
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", "import os, sys; print(sys.argv[1]); print(os.environ['MY_URL'])", "{{GSB_URL.u1}}"],
            "env": {"MY_URL": "{{GSB_URL.u1}}"},
            "encodedUrls": {"u1": tok_special},
            "cwd": str(self.tmp_root),
            "yieldMs": 5000,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["exitCode"], 0)
        self.assertEqual(res["output"].count(special), 2)

        # 2) shell-safe placeholder inside /bin/sh -c without outer quotes
        res_sh = self._call({
            "id": "2",
            "op": "exec",
            "command": "/bin/sh",
            "args": ["-c", "printf '%s' {{GSB_URL_SH.u1}}"],
            "encodedUrls": {"u1": tok_special},
            "cwd": str(self.tmp_root),
            "yieldMs": 5000,
        })
        self.assertTrue(res_sh["ok"])
        self.assertEqual(res_sh["output"], special)

        # 3) near-16 KiB URL via args and env without truncation
        long_url = make_test_url("/" + ("x" * 15500))
        res_long = self._call({
            "id": "3",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", "import os, sys; print(len(sys.argv[1]), len(os.environ['BIG_U']))", "{{GSB_URL.big}}"],
            "env": {"BIG_U": "{{GSB_URL.big}}"},
            "encodedUrls": {"big": encode_gsb_url(long_url)},
            "cwd": str(self.tmp_root),
            "yieldMs": 5000,
        })
        self.assertTrue(res_long["ok"])
        expected_len = str(len(long_url))
        self.assertIn(f"{expected_len} {expected_len}", res_long["output"])

        # 4) unknown placeholder fail-fast
        res_unk = self._call({
            "id": "4",
            "op": "exec",
            "command": "/bin/echo",
            "args": ["{{GSB_URL.nope}}"],
            "cwd": str(self.tmp_root),
        })
        self.assertFalse(res_unk["ok"])
        self.assertIn("unknown encodedUrls id", res_unk["error"])

        # 5) verify helper.log never contains decoded URL
        helper_log = self.helper.log_dir / "helper.log"
        if helper_log.exists():
            log_text = helper_log.read_text(encoding="utf-8", errors="replace")
            self.assertNotIn("example.invalid", log_text)

    def test_unknown_session_id_error_code(self) -> None:
        res = self._call({
            "id": "1",
            "op": "write",
            "sessionId": "ses_does_not_exist",
            "chars": "",
        })
        self.assertFalse(res["ok"])
        self.assertEqual(res.get("errorCode"), "SESSION_NOT_FOUND")

    def test_return_files_and_inline_image_regression(self) -> None:
        img_path = self.tmp_root / "sample.png"
        img_path.write_bytes(TINY_PNG)
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": "/bin/echo",
            "args": ["done"],
            "cwd": str(self.tmp_root),
            "returnFiles": ["sample.png"],
            "yieldMs": 5000,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "exited")
        self.assertTrue(res.get("files"))
        self.assertEqual(res["files"][0]["mimeType"], "image/png")
        self.assertTrue(Path(res["files"][0]["tmpPath"]).is_file())
        self.assertTrue(res.get("inlineImages"))

    def test_concurrent_sessions_and_fast_termination(self) -> None:
        sids: list[str] = []
        for i in range(4):
            r = self._call({
                "id": f"c{i}",
                "op": "exec",
                "command": "/bin/sleep",
                "args": ["20"],
                "cwd": str(self.tmp_root),
                "yieldMs": 250,
            })
            self.assertTrue(r["ok"])
            self.assertEqual(r["status"], "running")
            sids.append(r["sessionId"])

        # Poll one session in background thread while terminating another.
        poll_res: dict = {}

        def _poll() -> None:
            poll_res.update(
                self._call({"id": "p", "op": "write", "sessionId": sids[0], "chars": "", "yieldMs": 1500})
            )

        t = threading.Thread(target=_poll)
        t.start()
        time.sleep(0.1)
        t0 = time.monotonic()
        k = self._call({"id": "k", "op": "write", "sessionId": sids[1], "signal": "kill", "yieldMs": 1000})
        dt = time.monotonic() - t0
        self.assertTrue(k["ok"])
        self.assertEqual(k["status"], "signaled")
        self.assertLess(dt, 1.5)
        t.join(timeout=3.0)
        self.assertTrue(poll_res.get("ok"))

        for sid in sids:
            self._call({"id": "cleanup", "op": "write", "sessionId": sid, "signal": "kill", "yieldMs": 500})

    def test_timeout_ms_preserves_output_and_marks_timed_out(self) -> None:
        script = "import time; print('BEFORE_TIMEOUT', flush=True); time.sleep(30)"
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", script],
            "cwd": str(self.tmp_root),
            "yieldMs": 4000,
            "timeoutMs": 1000,
        })
        self.assertTrue(res["ok"])
        self.assertEqual(res["status"], "timed_out")
        self.assertIsNone(res["exitCode"])
        self.assertIn("BEFORE_TIMEOUT", res.get("output", ""))

    def test_shell_write_with_encoded_urls(self) -> None:
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", "import sys; line = sys.stdin.readline().strip(); print('GOT:' + line, flush=True)"],
            "cwd": str(self.tmp_root),
            "yieldMs": 300,
        })
        self.assertEqual(res["status"], "running")
        sid = res["sessionId"]
        u = make_test_url("/via-write?k=1&v=2")
        w = self._call({
            "id": "2",
            "op": "write",
            "sessionId": sid,
            "chars": "{{GSB_URL.w1}}\r",
            "encodedUrls": {"w1": encode_gsb_url(u)},
            "yieldMs": 2000,
        })
        self.assertTrue(w["ok"])
        self.assertEqual(w["status"], "exited")
        self.assertIn("GOT:" + u, w.get("output", ""))

    def test_old_mcp_without_bridge_protocol_is_rejected_before_spawn(self) -> None:
        marker = self.tmp_root / "must_not_exist"
        old_exec = send_socket_req(self.helper.socket_path, {
            "id": "old", "op": "exec", "command": "/usr/bin/touch", "args": [str(marker)],
        })
        self.assertFalse(old_exec["ok"])
        self.assertEqual(old_exec.get("errorCode"), "HELPER_PROTOCOL_MISMATCH")
        self.assertFalse(marker.exists())
        old_write = send_socket_req(self.helper.socket_path, {
            "id": "old", "op": "write", "sessionId": "ses_old", "chars": "",
        })
        self.assertEqual(old_write.get("errorCode"), "HELPER_PROTOCOL_MISMATCH")

    def test_helper_crash_recovery_cleans_stale_orphan_pgid(self) -> None:
        # Child ignores SIGHUP so it survives PTY master close when helper is SIGKILLed.
        script = "import signal, time; signal.signal(signal.SIGHUP, signal.SIG_IGN); print('ALIVE', flush=True); time.sleep(60)"
        res = self._call({
            "id": "1",
            "op": "exec",
            "command": sys.executable,
            "args": ["-c", script],
            "cwd": str(self.tmp_root),
            "yieldMs": 400,
        })
        self.assertEqual(res["status"], "running")
        old_sid = res["sessionId"]

        info = self._call({"id": "info", "op": "info"})
        pid = info["info"]["sessions"][0]["pid"]
        self.assertIsNotNone(get_process_identity(pid))

        # Simulate abrupt helper crash (SIGKILL), leaving SIGHUP-ignoring orphan child alive.
        self.helper.stop(sig=signal.SIGKILL)
        time.sleep(0.15)
        self.assertIsNotNone(get_process_identity(pid))

        # Start fresh helper on same isolated data_dir; it must verify and clean up stale pgid.
        self.helper.start()
        time.sleep(0.2)
        self.assertIsNone(get_process_identity(pid))

        # Old sessionId must return SESSION_NOT_FOUND.
        old_res = self._call({"id": "old", "op": "write", "sessionId": old_sid, "chars": ""})
        self.assertFalse(old_res["ok"])
        self.assertEqual(old_res.get("errorCode"), "SESSION_NOT_FOUND")


class TestRingQuotaAndCursorDropped(unittest.TestCase):
    def test_finished_sessions_are_reclaimed_to_keep_registry_bounded(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gsb_cap_") as td:
            root = Path(td)
            log_dir = root / "logs"
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", log_dir / "audit.jsonl"):
                mgr = TerminalManager(
                    data_dir=root / "data",
                    session_log_dir=log_dir / "sessions",
                    socket_path=root / "data" / "exec.sock",
                    max_sessions=2,
                )
                try:
                    mgr.acquire_single_instance_and_recover()
                    ids = []
                    for _ in range(3):
                        res = mgr.start_session(
                            argv=["/bin/echo", "ok"], display_command="/bin/echo ok",
                            cwd=str(root), env=dict(os.environ), yield_ms=2000,
                        )
                        self.assertEqual(res["status"], "exited")
                        ids.append(res["sessionId"])
                    self.assertEqual(len(mgr._sessions), 2)
                    gone = mgr.write_session(session_id=ids[0], chars="", yield_ms=0)
                    self.assertEqual(gone.get("errorCode"), "SESSION_NOT_FOUND")
                finally:
                    mgr.shutdown_all()

    def test_high_output_ring_eviction_log_cap_and_dropped_bytes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gsb_ring_") as td:
            root = Path(td)
            log_dir = root / "logs"
            with mock.patch.object(config, "LOG_DIR", log_dir), \
                 mock.patch.object(config, "AUDIT_LOG", log_dir / "audit.jsonl"):
                mgr = TerminalManager(
                    data_dir=root / "data",
                    session_log_dir=log_dir / "sessions",
                    socket_path=root / "data" / "exec.sock",
                    max_sessions=4,
                    ring_bytes=4096,
                    session_log_bytes=8192,
                    total_log_bytes=32768,
                )
                try:
                    mgr.acquire_single_instance_and_recover()
                    res = mgr.start_session(
                        argv=[sys.executable, "-c", "print('A' * 32000)"],
                        display_command="python3 -c ...",
                        cwd=str(root),
                        env=dict(os.environ),
                        yield_ms=5000,
                        max_output_chars=2000,
                    )
                    self.assertTrue(res["ok"])
                    sid = res["sessionId"]
                    # Poll with advancing cursor until process exits, then read stale cursor=0.
                    cur = res["nextCursor"]
                    for _ in range(30):
                        if res["status"] != "running":
                            break
                        res = mgr.write_session(session_id=sid, chars="", yield_ms=1000, cursor=cur, max_output_chars=2000)
                        cur = res["nextCursor"]
                    self.assertEqual(res["status"], "exited")
                    stale = mgr.write_session(session_id=sid, chars="", yield_ms=0, cursor=0, max_output_chars=2000)
                    self.assertGreater(stale.get("droppedBytes", 0), 0)
                    self.assertTrue(stale.get("truncated"))
                    self.assertTrue(stale.get("logCapped"))
                    log_file = Path(stale["logFile"])
                    self.assertTrue(log_file.is_file())
                    self.assertEqual(stat.S_IMODE(log_file.stat().st_mode), 0o600)
                    self.assertLessEqual(log_file.stat().st_size, 8192)
                finally:
                    mgr.shutdown_all()


class TestMcpStdioAndRegistrar(unittest.TestCase):
    def test_mcp_stdio_end_to_end(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gsb_mcp_") as td:
            root = Path(td)
            helper = IsolatedHelperProcess(root)
            helper.start()
            mcp_proc = subprocess.Popen(
                [sys.executable, str(REPO_DIR / "src" / "bridge_mcp.py")],
                env=helper.env(),
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                assert mcp_proc.stdin and mcp_proc.stdout

                def rpc(obj: dict) -> dict:
                    mcp_proc.stdin.write(json.dumps(obj) + "\n")
                    mcp_proc.stdin.flush()
                    line = mcp_proc.stdout.readline()
                    return json.loads(line)

                init = rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
                instr = init["result"]["instructions"]
                self.assertIn("encodedUrls", instr)
                self.assertIn("^d", instr)
                self.assertNotIn("gsb1:", instr)

                tools_resp = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
                tools = tools_resp["result"]["tools"]
                names = [t["name"] for t in tools]
                self.assertEqual(names, ["system.info", "shell.exec", "shell.write"])
                env_desc = tools[1]["inputSchema"]["properties"]["env"]["description"]
                self.assertIn("GSB_*", env_desc)

                call1 = rpc({
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "shell.exec",
                        "arguments": {"command": "/bin/echo", "args": ["mcp_ok"], "cwd": str(root)},
                    },
                })
                body = json.loads(call1["result"]["content"][0]["text"])
                self.assertTrue(body["ok"])
                self.assertIn("mcp_ok", body["output"])
            finally:
                mcp_proc.terminate()
                try:
                    mcp_proc.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    mcp_proc.kill()
                for stream in (mcp_proc.stdin, mcp_proc.stdout, mcp_proc.stderr):
                    if stream is not None:
                        try:
                            stream.close()
                        except OSError:
                            pass
                helper.stop()

    def test_registrar_fake_swiftdata_store(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gsb_reg_") as td:
            root = Path(td)
            store = root / "custom-local-mcp-servers.store"
            backups = root / "backups"
            con = sqlite3.connect(str(store))
            try:
                con.execute(
                    """create table Z_PRIMARYKEY (
                        Z_ENT integer primary key, Z_NAME varchar, Z_SUPER integer, Z_MAX integer
                    )"""
                )
                con.execute(
                    "insert into Z_PRIMARYKEY values (1, 'PersistentCustomLocalMcpServer', 0, 0)"
                )
                con.execute(
                    """create table ZPERSISTENTCUSTOMLOCALMCPSERVER (
                        Z_PK integer primary key, Z_ENT integer, Z_OPT integer, ZISBUNDLED integer,
                        ZID varchar unique, ZNAME varchar, ZCOMMAND varchar,
                        ZARGUMENTS blob, ZENVIRONMENTVARIABLES blob,
                        ZSANDBOXCONFIGDATA blob, ZSUPPORTEDOPERATIONSDATA blob
                    )"""
                )
                con.commit()
            finally:
                con.close()

            r_safe = registrar.register(readonly_auto_allow=False, store_path=store, backup_dir=backups)
            self.assertEqual(r_safe["tools"], ["system.info", "shell.exec", "shell.write"])
            insp = registrar.inspect_registration(store_path=store)
            self.assertIsNotNone(insp)
            assert insp is not None
            self.assertFalse(insp["readonly_auto_allow"])
            self.assertEqual(insp["tools"], ["system.info", "shell.exec", "shell.write"])

            registrar.register(readonly_auto_allow=True, store_path=store, backup_dir=backups)
            insp2 = registrar.inspect_registration(store_path=store)
            assert insp2 is not None
            self.assertTrue(insp2["readonly_auto_allow"])
            self.assertFalse(insp2["has_description_column"])
            self.assertIsNone(insp2["description"])

    def test_register_writes_server_description_and_local_server_info(self) -> None:
        from src import mcp_core

        with tempfile.TemporaryDirectory() as td:
            store = Path(td) / "store.sqlite"
            backups = Path(td) / "backups"
            con = sqlite3.connect(str(store))
            try:
                con.execute("create table Z_PRIMARYKEY (Z_ENT integer, Z_NAME varchar, Z_SUPER integer, Z_MAX integer)")
                con.execute("insert into Z_PRIMARYKEY values (1, 'PersistentCustomLocalMcpServer', 0, 0)")
                con.execute(
                    """create table ZPERSISTENTCUSTOMLOCALMCPSERVER (
                        Z_PK integer primary key, Z_ENT integer, Z_OPT integer, ZISBUNDLED integer,
                        ZID varchar unique, ZNAME varchar, ZSERVERDESCRIPTION varchar, ZCOMMAND varchar,
                        ZARGUMENTS blob, ZENVIRONMENTVARIABLES blob,
                        ZSANDBOXCONFIGDATA blob, ZSUPPORTEDOPERATIONSDATA blob
                    )"""
                )
                con.commit()
            finally:
                con.close()

            registrar.register(readonly_auto_allow=False, store_path=store, backup_dir=backups)
            insp = registrar.inspect_registration(store_path=store)
            assert insp is not None
            self.assertTrue(insp["has_description_column"])
            self.assertEqual(insp["description"], config.LOCAL_SERVER_DESCRIPTION)

            registrar.register(readonly_auto_allow=True, store_path=store, backup_dir=backups)
            insp2 = registrar.inspect_registration(store_path=store)
            assert insp2 is not None
            self.assertTrue(insp2["has_description_column"])
            self.assertEqual(insp2["description"], config.LOCAL_SERVER_DESCRIPTION)

        local_init_legacy = mcp_core.build_initialize_result(transport="local")
        self.assertEqual(local_init_legacy["protocolVersion"], "2024-11-05")
        self.assertNotIn("title", local_init_legacy["serverInfo"])
        self.assertNotIn("description", local_init_legacy["serverInfo"])
        self.assertNotIn("websiteUrl", local_init_legacy["serverInfo"])

        local_init_2024 = mcp_core.build_initialize_result(
            transport="local",
            client_protocol_version="2024-11-05",
        )
        self.assertEqual(local_init_2024["protocolVersion"], "2024-11-05")
        self.assertNotIn("title", local_init_2024["serverInfo"])

        local_init = mcp_core.build_initialize_result(
            transport="local",
            client_protocol_version="2025-11-25",
        )
        self.assertEqual(local_init["protocolVersion"], "2025-11-25")
        self.assertEqual(local_init["serverInfo"]["title"], config.SERVER_NAME)
        self.assertEqual(local_init["serverInfo"]["description"], config.LOCAL_SERVER_DESCRIPTION)
        self.assertEqual(local_init["serverInfo"]["websiteUrl"], config.SERVER_WEBSITE_URL)


if __name__ == "__main__":
    unittest.main(verbosity=2)
