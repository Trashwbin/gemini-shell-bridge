#!/usr/bin/env python3
"""Unified CLI for gemini-shell-bridge.

Usage:
  gsb                                          Auto-install/update, start menubar assistant, and launch Gemini
  gsb --dangerously-skip-permissions           Start Gemini with full-access auto-approve enabled
  gsb --full-disk-access                       Require macOS Full Disk Access before launching Gemini
  gsb new [--dangerously-skip-permissions] [--full-disk-access]
                                               Open an additional Gemini window without restarting existing ones
  gsb stop                                     Stop menubar assistant / approver (keeps helper running)
  gsb remote [status|stop|rotate|sync|logs]
                                               Start/manage remote terminal access over Cloudflare Tunnel
  gsb status                                   Show compact runtime status
  gsb doctor                                   Verify socket, store, LaunchAgents, and TCC permissions
  gsb install [--rebuild] [--full-disk-access]
                                               Install LaunchAgents & assemble/update GeminiShellBridge.app
  gsb uninstall                                Unload LaunchAgents, remove connector & socket
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import secrets
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from xml.sax.saxutils import escape as xml_escape

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import agent_mcp, agent_runner, audit_log, bridge_http, config, registrar  # noqa: E402

AX_PREF_URL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
FDA_PREF_URL = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
FDA_PROMPT_USER_DISMISS_EXIT = 10
LSREGISTER = (
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
    "LaunchServices.framework/Support/lsregister"
)


def uid() -> int:
    return os.getuid()


def run(cmd: list[str], check: bool = False, timeout: float | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, check=check, timeout=timeout)


def launchctl_print(label: str) -> subprocess.CompletedProcess:
    return run(["launchctl", "print", f"gui/{uid()}/{label}"])


def agent_loaded(label: str) -> bool:
    return launchctl_print(label).returncode == 0


def agent_running(label: str) -> bool:
    """Return True only when the LaunchAgent is genuinely running (not merely loaded / not running)."""
    res = launchctl_print(label)
    if res.returncode != 0:
        return False
    out = res.stdout
    return bool(re.search(r"\bstate\s*=\s*running\b", out) or re.search(r"\bpid\s*=\s*\d+", out))


def bootstrap_agent(label: str, plist_path: Path) -> None:
    if not plist_path.exists():
        raise RuntimeError(f"{label} plist missing ({plist_path}); run gsb install first.")
    if agent_running(label):
        return
    if agent_loaded(label):
        res = run(["launchctl", "kickstart", "-k", f"gui/{uid()}/{label}"])
    else:
        res = run(["launchctl", "bootstrap", f"gui/{uid()}", str(plist_path)])
    if res.returncode != 0 and not agent_running(label):
        raise RuntimeError(f"failed to start {label}: {res.stderr.strip() or res.stdout.strip()}")
    for _ in range(10):
        if agent_running(label):
            return
        time.sleep(0.2)
    raise RuntimeError(f"{label} failed to stay running (check {config.LOG_DIR})")


def bootout_agent(label: str, wait_timeout: float = 3.0) -> None:
    run(["launchctl", "bootout", f"gui/{uid()}/{label}"])
    deadline = time.monotonic() + wait_timeout
    while time.monotonic() < deadline:
        if not agent_loaded(label):
            return
        time.sleep(0.1)


def restart_agent(label: str, plist_path: Path) -> None:
    if not plist_path.exists():
        raise RuntimeError(f"{label} plist missing ({plist_path}); run gsb install first.")
    if agent_loaded(label):
        res = run(["launchctl", "kickstart", "-k", f"gui/{uid()}/{label}"])
        if res.returncode != 0:
            bootout_agent(label)
            bootstrap_agent(label, plist_path)
            return
        for _ in range(10):
            if agent_running(label):
                return
            time.sleep(0.2)
        raise RuntimeError(f"{label} failed to stay running after restart")
    else:
        bootstrap_agent(label, plist_path)


def file_sha256(path: Path) -> str | None:
    if not path.is_file():
        return None
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def installed_app_meta() -> tuple[str | None, str | None]:
    """Read (CFBundleShortVersionString, GSBPrebuiltSHA256) from installed GeminiShellBridge.app."""
    if not config.APP_INFO_PLIST.is_file():
        return None, None
    try:
        with open(config.APP_INFO_PLIST, "rb") as f:
            pl = plistlib.load(f)
        return pl.get("CFBundleShortVersionString"), pl.get("GSBPrebuiltSHA256")
    except Exception:
        return None, None


def installed_app_runtime_sha() -> str | None:
    if not config.APP_INFO_PLIST.is_file():
        return None
    try:
        with open(config.APP_INFO_PLIST, "rb") as f:
            pl = plistlib.load(f)
        val = pl.get("GSBRuntimeSHA256")
        return str(val) if val else None
    except Exception:
        return None


def installed_app_launcher_sha() -> str | None:
    if not config.APP_INFO_PLIST.is_file():
        return None
    try:
        with open(config.APP_INFO_PLIST, "rb") as f:
            pl = plistlib.load(f)
        val = pl.get("GSBLauncherSHA256")
        return str(val) if val else None
    except Exception:
        return None


def installed_app_resources_sha() -> str | None:
    if not config.APP_INFO_PLIST.is_file():
        return None
    try:
        with open(config.APP_INFO_PLIST, "rb") as f:
            pl = plistlib.load(f)
        val = pl.get("GSBResourcesSHA256")
        return str(val) if val else None
    except Exception:
        return None


def compute_resources_sha(root: Path | None = None) -> str | None:
    """Deterministic SHA-256 over app/Resources/*.lproj localization files."""
    base = (root or config.REPO_DIR) / "app" / "Resources"
    if not base.is_dir():
        return None
    rel_paths: list[str] = []
    for lproj in sorted(base.glob("*.lproj")):
        if not lproj.is_dir():
            continue
        for p in sorted(lproj.rglob("*")):
            if not p.is_file() or p.name == ".DS_Store":
                continue
            rel_paths.append(p.relative_to(base).as_posix())
    if not rel_paths:
        return None
    h = hashlib.sha256()
    for rel in sorted(set(rel_paths)):
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        h.update((base / rel).read_bytes())
        h.update(b"\0")
    return h.hexdigest()


def compute_runtime_sha(root: Path | None = None) -> str | None:
    """Deterministic SHA-256 over the runtime files bundled into GeminiShellBridge.app."""
    base = root or config.REPO_DIR
    rel_paths: list[str] = []
    src_dir = base / "src"
    if src_dir.is_dir():
        for p in sorted(src_dir.rglob("*")):
            if not p.is_file():
                continue
            if "__pycache__" in p.parts or p.suffix == ".pyc" or p.name == ".DS_Store":
                continue
            rel_paths.append(p.relative_to(base).as_posix())
    for rel in ("bin/gemini-shell-bridge-mcp", "bin/gsb"):
        if (base / rel).is_file():
            rel_paths.append(rel)
    tpl_dir = base / "templates"
    if tpl_dir.is_dir():
        for p in sorted(tpl_dir.glob("*.plist")):
            if p.is_file():
                rel_paths.append(p.relative_to(base).as_posix())
    skill_dir = base / "skills"
    if skill_dir.is_dir():
        for p in sorted(skill_dir.rglob("*")):
            if p.is_file() and p.name != ".DS_Store":
                rel_paths.append(p.relative_to(base).as_posix())
    if not rel_paths:
        return None
    h = hashlib.sha256()
    for rel in sorted(set(rel_paths)):
        p = base / rel
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        h.update(p.read_bytes())
        h.update(b"\0")
    return h.hexdigest()


def app_update_reason() -> str | None:
    """Return a human-readable reason if GeminiShellBridge.app needs re-assembly, or None if up to date."""
    if config.IS_BUNDLED_APP:
        return None
    if not config.APP_BIN.exists():
        return "missing"
    inst_ver, inst_sha = installed_app_meta()
    if inst_ver != config.APP_VERSION:
        return f"version {inst_ver or 'unknown'} -> {config.APP_VERSION}"
    prebuilt_sha = file_sha256(config.PREBUILT_BIN)
    if prebuilt_sha and inst_sha != prebuilt_sha:
        return "prebuilt binary updated"
    launcher_sha = file_sha256(config.PREBUILT_LAUNCHER_BIN)
    if launcher_sha:
        inst_launcher_sha = installed_app_launcher_sha()
        if inst_launcher_sha != launcher_sha:
            return "prebuilt launcher updated"
    if not config.APP_CLI_ENTRYPOINT.is_file():
        return "bundled runtime missing"
    repo_rt_sha = compute_runtime_sha()
    inst_rt_sha = installed_app_runtime_sha()
    if repo_rt_sha and inst_rt_sha != repo_rt_sha:
        return "bundled runtime updated"
    repo_res_sha = compute_resources_sha()
    if repo_res_sha:
        inst_res_sha = installed_app_resources_sha()
        if inst_res_sha != repo_res_sha:
            return "localized resources updated"
    return None


def plist_matches_repo(plist_path: Path) -> bool:
    if not plist_path.is_file():
        return False
    try:
        with open(plist_path, "rb") as f:
            pl = plistlib.load(f)
        args = pl.get("ProgramArguments") or []
        return bool(args and args[0] == str(config.APP_BIN))
    except Exception:
        return False


def read_log_tail(path: Path, offset: int) -> tuple[str, int]:
    if not path.exists():
        return "", offset
    with open(path, "rb") as f:
        f.seek(offset)
        data = f.read()
        new_offset = f.tell()
    return data.decode("utf-8", "replace"), new_offset


def latest_approver_log_trust() -> bool | None:
    """Read the most recent real (launchd-side) trust line from approver.log."""
    if not config.APPROVER_LOG.exists():
        return None
    try:
        lines = config.APPROVER_LOG.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    for line in reversed(lines):
        if "approver_trust=true" in line or "approver started trusted=true" in line:
            return True
        if "approver_trust=false" in line or "approver started trusted=false" in line:
            return False
    return None


def wait_for_log_trust(offset: int, timeout: float) -> tuple[bool | None, int]:
    deadline = time.monotonic() + timeout
    buf = ""
    while time.monotonic() < deadline:
        chunk, offset = read_log_tail(config.APPROVER_LOG, offset)
        if chunk:
            buf += chunk
            if "approver_trust=true" in buf:
                return True, offset
            if "approver_trust=false" in buf:
                return False, offset
        time.sleep(0.15)
    return None, offset


def require_approver_accessibility(wait_seconds: int = 120) -> bool:
    """Verify real Accessibility permission under launchd (avoids terminal TCC inheritance)."""
    audit_log.ensure_private_log_dir(config.LOG_DIR)
    config.rotate_log(config.APPROVER_LOG)
    offset = config.APPROVER_LOG.stat().st_size if config.APPROVER_LOG.exists() else 0

    try:
        restart_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
        trusted, offset = wait_for_log_trust(offset, timeout=4.0)
        if trusted is True:
            return True

        print("error: --dangerously-skip-permissions requires Accessibility permission.", file=sys.stderr)
        print("  1. System Settings -> Privacy & Security -> Accessibility (opened automatically)", file=sys.stderr)
        print(
            f"  2. Stale entry was reset automatically — drag '{config.APP_BUNDLE_NAME}' "
            "from the floating card straight into the Accessibility list.",
            file=sys.stderr,
        )

        if not sys.stdin.isatty():
            run(["tccutil", "reset", "Accessibility", config.APP_BUNDLE_ID])
            run(["open", AX_PREF_URL])
            bootout_agent(config.APPROVER_LABEL)
            print("  refusing to enter full-access mode without Accessibility permission.", file=sys.stderr)
            return False

        prompt_proc = None
        if config.APP_BIN.exists():
            prompt_proc = subprocess.Popen(
                [str(config.APP_BIN), "ax-prompt", "--required"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        else:
            run(["tccutil", "reset", "Accessibility", config.APP_BUNDLE_ID])
            run(["open", AX_PREF_URL])

        print(
            f"  waiting for Accessibility permission (checking every 2s, up to {wait_seconds}s, Ctrl+C or close card to cancel)...",
            flush=True,
        )
        deadline = time.monotonic() + wait_seconds
        next_probe = time.monotonic() + 2.0
        try:
            while time.monotonic() < deadline:
                time.sleep(0.25)
                rc = prompt_proc.poll() if prompt_proc is not None else None
                if rc == FDA_PROMPT_USER_DISMISS_EXIT:
                    break
                if rc is not None:
                    prompt_proc = None
                    next_probe = time.monotonic()
                if time.monotonic() >= next_probe:
                    offset = config.APPROVER_LOG.stat().st_size if config.APPROVER_LOG.exists() else 0
                    restart_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
                    trusted, offset = wait_for_log_trust(offset, timeout=3.0)
                    if trusted is True:
                        print("  accessibility : granted")
                        return True
                    next_probe = time.monotonic() + 2.0
        finally:
            if prompt_proc is not None and prompt_proc.poll() is None:
                prompt_proc.terminate()
                try:
                    prompt_proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    prompt_proc.kill()
    except KeyboardInterrupt:
        print("", file=sys.stderr)
    except Exception:
        bootout_agent(config.APPROVER_LABEL)
        raise

    bootout_agent(config.APPROVER_LABEL)
    print(
        "error: Accessibility permission still not granted; refusing to enter full-access mode.",
        file=sys.stderr,
    )
    return False


def require_full_disk_access(
    wait_seconds: int = 120,
    required: bool = True,
    quiet_granted: bool = False,
) -> bool:
    """Verify real Full Disk Access under launchd (via helper ping, avoiding terminal TCC inheritance)."""
    bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
    ping = wait_for_helper_socket(timeout=5.0)
    if ping and ping.get("ok") and (ping.get("info") or {}).get("fullDiskAccess") is True:
        return True

    if not sys.stdin.isatty():
        if required:
            print("error: --full-disk-access requires macOS Full Disk Access permission.", file=sys.stderr)
            print("  refusing to proceed without Full Disk Access permission.", file=sys.stderr)
            return False
        print("  full disk: skipped (non-interactive; run gsb install --full-disk-access to configure)")
        return True

    if required:
        print("error: --full-disk-access requires macOS Full Disk Access permission.", file=sys.stderr)
    else:
        print("full disk : not granted (recommended for Desktop/Documents/Mail)")
    dismiss_hint = "close card or click Cancel to cancel" if required else "close card or click Skip to skip"
    print(
        f"  drag GeminiShellBridge.app from the floating card into 'Full Disk Access' "
        f"(auto-detecting every 2s; {dismiss_hint})...",
        flush=True,
    )
    print(
        "  note: if GeminiShellBridge is already listed & ON, it is a stale build — "
        "select it, click '-', then drag it in again.",
        flush=True,
    )

    prompt_proc = None
    if config.APP_BIN.exists():
        prompt_cmd = [str(config.APP_BIN), "fda-prompt"]
        if required:
            prompt_cmd.append("--required")
        prompt_proc = subprocess.Popen(
            prompt_cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    else:
        run(["open", FDA_PREF_URL])

    busy_warned = False
    bg_warned = False
    busy_started: float | None = None

    def probe_fda() -> str:
        """Return 'granted', 'busy' (active foreground ops deferred refresh), or 'ungranted'."""
        nonlocal busy_warned, bg_warned, busy_started
        cur = ping_helper()
        if cur and cur.get("ok"):
            info = cur.get("info") or {}
            if info.get("fullDiskAccess") is True:
                return "granted"
            fg_ops = int(info.get("activeForegroundOps", info.get("activeExecs")) or 0)
            bg_sessions = int(info.get("activeSessions") or 0)
            if fg_ops > 0:
                if busy_started is None:
                    busy_started = time.monotonic()
                if time.monotonic() - busy_started < 15.0:
                    if not busy_warned:
                        busy_warned = True
                        print(
                            "  waiting for active terminal requests to finish before refreshing helper TCC state...",
                            flush=True,
                        )
                    return "busy"
            if bg_sessions > 0 and not bg_warned:
                bg_warned = True
                print(
                    f"  note: restarting helper to refresh TCC state will close {bg_sessions} active background terminal session(s)...",
                    flush=True,
                )
        try:
            restart_agent(config.HELPER_LABEL, config.HELPER_PLIST)
        except RuntimeError:
            return "ungranted"
        refreshed = wait_for_helper_socket(timeout=4.0)
        if (
            refreshed
            and refreshed.get("ok")
            and (refreshed.get("info") or {}).get("fullDiskAccess") is True
        ):
            return "granted"
        return "ungranted"

    deadline = time.monotonic() + wait_seconds
    next_probe = time.monotonic() + 2.0
    external_closed = False
    external_closed_probes = 0
    try:
        while time.monotonic() < deadline:
            time.sleep(0.25)
            rc = prompt_proc.poll() if prompt_proc is not None else None
            if rc == FDA_PROMPT_USER_DISMISS_EXIT:
                break
            if rc is not None:
                # Prompt closed externally (e.g. macOS "Quit & Reopen" on TCC grant);
                # trigger immediate probe and keep waiting if activeExecs defer refresh.
                prompt_proc = None
                external_closed = True
                next_probe = time.monotonic()
            if time.monotonic() >= next_probe:
                state = probe_fda()
                if state == "granted":
                    if not quiet_granted:
                        print("  full disk: granted")
                    return True
                if external_closed:
                    if state == "busy":
                        next_probe = time.monotonic() + 1.0
                        continue
                    external_closed_probes += 1
                    if external_closed_probes >= 2:
                        break
                    next_probe = time.monotonic() + 1.0
                else:
                    next_probe = time.monotonic() + 2.0
    except KeyboardInterrupt:
        print("", file=sys.stderr)
    finally:
        if prompt_proc is not None and prompt_proc.poll() is None:
            prompt_proc.terminate()
            try:
                prompt_proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                prompt_proc.kill()

    if not required:
        print("  full disk: skipped (run gsb install --full-disk-access anytime to enable)")
        return True

    print(
        "error: Full Disk Access permission still not granted.",
        file=sys.stderr,
    )
    return False


def quit_gemini() -> None:
    if not registrar.gemini_running():
        return
    print("  stopping Gemini...")
    current_uid = str(uid())
    run(["pkill", "-TERM", "-u", current_uid, "-f", config.GEMINI_PROC_PATTERN])
    for _ in range(20):
        if not registrar.gemini_running():
            return
        time.sleep(0.25)
    run(["pkill", "-KILL", "-u", current_uid, "-f", config.GEMINI_PROC_PATTERN])
    time.sleep(0.5)


def ping_helper() -> dict | None:
    if not config.SOCKET_PATH.exists():
        return None
    s = None
    try:
        req: dict = {"id": "ping", "op": "info"}
        if sys.platform == "win32":
            from src import platform_win

            s, token = platform_win.connect_local_ipc(config.SOCKET_PATH, timeout=2.0)
            req["_ipcToken"] = token
        else:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(2.0)
            s.connect(str(config.SOCKET_PATH))
        s.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8"))
        data = s.recv(65536)
        return json.loads(data.split(b"\n", 1)[0]) if data else None
    except Exception:
        return None
    finally:
        if s is not None:
            s.close()


def wait_for_helper_socket(timeout: float = 5.0) -> dict | None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        res = ping_helper()
        if res and res.get("ok"):
            return res
        time.sleep(0.2)
    return None


def render_template(template_name: str, dest: Path) -> None:
    tpl = (config.REPO_DIR / "templates" / template_name).read_text(encoding="utf-8")
    rendered = (
        tpl.replace("__REPO__", xml_escape(str(config.REPO_DIR)))
        .replace("__HOME__", xml_escape(str(Path.home())))
        .replace("__APP_BIN__", xml_escape(str(config.APP_BIN)))
        .replace("__PYTHON__", xml_escape(sys.executable))
        .replace("__HELPER_LOG__", xml_escape(str(config.HELPER_LOG)))
        .replace("__APPROVER_LOG__", xml_escape(str(config.APPROVER_LOG)))
    )
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(rendered, encoding="utf-8")


def _read_designated_requirement(app_path: Path) -> str:
    if not app_path.exists():
        return ""
    res = run(["/usr/bin/codesign", "-dr", "-", str(app_path)])
    if res.returncode != 0:
        return ""
    for line in (res.stdout + "\n" + res.stderr).splitlines():
        if "designated =>" in line:
            return line.split("designated =>", 1)[1].strip()
    return ""


def _is_stable_designated_requirement(req: str) -> bool:
    """Return True when the app is signed with a persistent certificate (not cdhash ad-hoc)."""
    low = req.lower()
    if not low or "cdhash" in low:
        return False
    return ("certificate leaf" in low) or ("anchor apple generic" in low)


def inspect_connector_health(
    reg: dict | None = None,
    *,
    store_path: Path | None = None,
) -> dict:
    """Check whether Gemini's local MCP store exists and has an up-to-date full-access connector."""
    store = store_path or config.GEMINI_STORE
    store_exists = store.exists()
    if reg is None and store_exists:
        reg = registrar.inspect_registration(store_path=store)
    expected_command = str(config.resolve_bridge_entrypoint())
    readonly_mode = bool(reg.get("readonly_auto_allow")) if reg else False
    expected_tools = [t["name"] for t in config.get_tools(readonly_auto_allow=readonly_mode)]
    expected_ops_sha = hashlib.sha256(
        config.encode_supported_ops(readonly_auto_allow=readonly_mode)
    ).hexdigest()
    tools = list(reg.get("tools") or []) if reg else []
    ready = bool(
        store_exists
        and reg
        and reg.get("id") == config.SERVER_ID
        and reg.get("full_access") is True
        and reg.get("command") == expected_command
        and tools == expected_tools
        and reg.get("ops_sha256") == expected_ops_sha
        and reg.get("args_valid", True) is True
        and reg.get("readonly_consistent", True) is True
    )
    return {
        "gemini_store_exists": store_exists,
        "expected_command": expected_command,
        "expected_ops_sha256": expected_ops_sha,
        "connector_ready": ready,
        "connector": reg,
    }


def _mcp_restart_pending_path() -> Path:
    return config.DATA_DIR / "mcp-restart-pending.json"


def _process_start_time(pid: int) -> str:
    try:
        proc = subprocess.run(
            ["/bin/ps", "-o", "lstart=", "-p", str(pid)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            return ""
        return " ".join(proc.stdout.split())
    except OSError:
        return ""


def _write_mcp_restart_pending(pids: list[int]) -> None:
    if not pids:
        return
    pid_map = {str(pid): start for pid in pids if (start := _process_start_time(pid))}
    if not pid_map:
        return
    payload = json.dumps({"pids": pid_map}, separators=(",", ":")).encode("utf-8")
    path = _mcp_restart_pending_path()
    tmp: Path | None = None
    fd: int | None = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}.{secrets.token_hex(4)}")
        o_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(str(tmp), o_flags, 0o600)
        os.fchmod(fd, 0o600)
        view = memoryview(payload)
        written = 0
        while written < len(view):
            n = os.write(fd, view[written:])
            if n <= 0:
                raise OSError("short write")
            written += n
        os.close(fd)
        fd = None
        os.replace(tmp, path)
        tmp = None
    except OSError:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp is not None:
            try:
                tmp.unlink()
            except OSError:
                pass


def _clear_mcp_restart_pending() -> None:
    try:
        _mcp_restart_pending_path().unlink()
    except FileNotFoundError:
        pass
    except OSError:
        pass


def _is_mcp_restart_pending(running_pids: list[int]) -> bool:
    if not running_pids:
        return False
    path = _mcp_restart_pending_path()
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return False
    recorded = data.get("pids") if isinstance(data, dict) else None
    if not isinstance(recorded, dict):
        return False
    for pid in running_pids:
        key = str(pid)
        if key not in recorded:
            continue
        expected_start = str(recorded.get(key) or "")
        if expected_start and _process_start_time(pid) == expected_start:
            return True
    return False


def ensure_local_mcp_registered(
    *,
    store_path: Path | None = None,
    backup_dir: Path | None = None,
) -> dict:
    """Ensure Gemini Shell Bridge is registered and up to date in Gemini's local MCP store."""
    health = inspect_connector_health(store_path=store_path)
    if not health["gemini_store_exists"]:
        return {
            "status": "store_missing",
            "changed": False,
            "needs_gemini_restart": False,
        }
    reg = health["connector"]
    if health["connector_ready"]:
        if store_path is None and not registrar.gemini_running():
            _clear_mcp_restart_pending()
        return {
            "status": "up_to_date",
            "changed": False,
            "needs_gemini_restart": False,
            "connector": reg,
        }
    existing_readonly = (
        bool(reg.get("readonly_auto_allow")) and bool(reg.get("readonly_consistent", True))
        if reg
        else False
    )
    res = registrar.register(
        force=True,
        readonly_auto_allow=existing_readonly,
        store_path=store_path,
        backup_dir=backup_dir,
    )
    running_pids = registrar.gemini_pids() if store_path is None else []
    needs_restart = bool(running_pids)
    if store_path is None:
        if needs_restart:
            _write_mcp_restart_pending(running_pids)
        else:
            _clear_mcp_restart_pending()
    return {
        "status": "registered",
        "changed": True,
        "needs_gemini_restart": needs_restart,
        "result": res,
    }


_VALID_SKILL_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")


def _validate_skill_name(skill_name: str) -> str:
    if (
        not isinstance(skill_name, str)
        or not skill_name
        or skill_name in {".", ".."}
        or ".." in skill_name
        or not _VALID_SKILL_NAME_RE.match(skill_name)
    ):
        raise ValueError(f"invalid skill name: {skill_name!r}")
    return skill_name


def _gemini_skill_state_path(skill_name: str = "gsb") -> Path:
    skill_name = _validate_skill_name(skill_name)
    if skill_name == "gsb":
        return config.DATA_DIR / "gemini-skill-state.json"
    if skill_name == "gsb-agent":
        return config.DATA_DIR / "gemini-agent-skill-state.json"
    return config.DATA_DIR / f"gemini-skill-{skill_name}-state.json"


def _bundled_skill_sha256(skill_name: str = "gsb") -> str | None:
    """Compute canonical SHA-256 of skills/<skill_name>/SKILL.md matching GeminiSkillSyncer.swift."""
    skill_name = _validate_skill_name(skill_name)
    candidates = [
        config.APP_RUNTIME_DIR / "skills" / skill_name / "SKILL.md",
        config.REPO_DIR / "skills" / skill_name / "SKILL.md",
    ]
    skill_path = next((p for p in candidates if p.is_file()), None)
    if skill_path is None:
        return None
    try:
        raw = skill_path.read_text(encoding="utf-8")
    except OSError:
        return None
    if not raw:
        return None
    normalized = raw.replace("\r\n", "\n")
    name = skill_name
    description = ""
    instructions = normalized.strip()
    if normalized.startswith("---\n"):
        after_open = normalized[4:]
        idx = after_open.find("\n---\n")
        delim_len = 5
        if idx == -1:
            idx = after_open.find("\n---")
            delim_len = 4
        if idx != -1:
            frontmatter = after_open[:idx]
            instructions = after_open[idx + delim_len:].strip()
            for line in frontmatter.split("\n"):
                trimmed = line.strip()
                if trimmed.startswith("name:"):
                    val = trimmed[len("name:"):].strip().strip('"\'').strip()
                    if val:
                        name = val
                elif trimmed.startswith("description:"):
                    val = trimmed[len("description:"):].strip().strip('"\'').strip()
                    if val:
                        description = val
    canonical = f"{name}\n{description}\n{instructions}"
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def _bundled_shell_skill_sha256() -> str | None:
    return _bundled_skill_sha256("gsb")


def ensure_gemini_shell_skill_synced(
    skill_name: str = "gsb",
    *,
    only_if_installed: bool = False,
) -> dict:
    """Best-effort sync of skills/<skill_name>/SKILL.md into Gemini Mac App during install."""
    skill_name = _validate_skill_name(skill_name)
    if not config.GEMINI_STORE.exists():
        return {"status": "store_missing", "changed": False}
    if not config.APP_BIN.exists():
        return {"status": "skipped", "changed": False, "reason": "companion app missing"}
    expected_sha = _bundled_skill_sha256(skill_name)
    state_path = _gemini_skill_state_path(skill_name)
    installed = False
    saved_sha = ""
    if state_path.is_file():
        try:
            obj = json.loads(state_path.read_text(encoding="utf-8"))
            if isinstance(obj, dict) and obj.get("installed") is True:
                installed = True
                saved_sha = str(obj.get("content_sha") or "")
        except Exception:
            pass
    if only_if_installed and not installed:
        return {"status": "not_installed", "changed": False}
    if expected_sha and installed and saved_sha == expected_sha:
        return {"status": "up_to_date", "changed": False}
    if not registrar.gemini_running():
        return {
            "status": "skipped",
            "changed": False,
            "reason": "Gemini Mac App is not running; will auto-sync when Gemini opens",
        }
    try:
        trust = run([str(config.APP_BIN), "--check"], timeout=5.0)
    except Exception:
        return {"status": "skipped", "changed": False, "reason": "unable to check Accessibility trust"}
    if trust.returncode != 0:
        return {
            "status": "skipped",
            "changed": False,
            "reason": "Accessibility not granted yet; will auto-sync once authorized",
        }
    sync_cmd = [str(config.APP_BIN), "sync-skill"]
    if skill_name != "gsb":
        sync_cmd.extend(["--skill", skill_name])
    try:
        res = run(sync_cmd, timeout=45.0)
    except Exception as exc:
        return {"status": "skipped", "changed": False, "reason": str(exc)}
    payload: dict = {}
    for line in reversed((res.stdout or "").splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                obj = json.loads(line)
                if isinstance(obj, dict):
                    payload = obj
                    break
            except Exception:
                pass
    if res.returncode == 0 and payload.get("ok"):
        status = str(payload.get("status") or "synced")
        return {"status": status, "changed": status == "synced", "message": str(payload.get("message") or "")}
    reason = str(payload.get("message") or (res.stderr or "").strip() or f"exit {res.returncode}")
    return {"status": "skipped", "changed": False, "reason": reason}


def cmd_install(
    rebuild: bool = False,
    full_disk_access: bool = False,
    skip_fda: bool = False,
    keep_approver: bool = False,
    sync_mcp: bool = True,
) -> int:
    if full_disk_access and skip_fda:
        print("error: --full-disk-access and --skip-fda cannot be used together.", file=sys.stderr)
        return 2
    if rebuild and config.IS_BUNDLED_APP:
        print("error: --rebuild is only supported from a source checkout (bundled .app is already prebuilt).", file=sys.stderr)
        return 2
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    audit_log.ensure_private_log_dir(config.LOG_DIR)
    try:
        audit_log.harden_log_permissions(config.LOG_DIR)
    except Exception:
        pass
    config.LAUNCH_AGENTS_DIR.mkdir(parents=True, exist_ok=True)
    bridge_entry = config.resolve_bridge_entrypoint()
    if not config.IS_BUNDLED_APP or not os.access(bridge_entry, os.X_OK):
        try:
            os.chmod(bridge_entry, 0o755)
        except OSError:
            pass

    # Stop running agents BEFORE replacing GeminiShellBridge.app to avoid stale TCC / Mach-O handles.
    # When invoked from inside the running menu bar app (--keep-approver), never bootout APPROVER_LABEL
    # or launchd will send SIGTERM to the caller itself without restarting it.
    helper_was_running = agent_running(config.HELPER_LABEL)
    prev_remote = bridge_http.get_running_remote_state()
    if prev_remote:
        bridge_http.stop_remote_daemon()
    if not keep_approver:
        bootout_agent(config.APPROVER_LABEL)
    bootout_agent(config.HELPER_LABEL)

    reason = "forced --rebuild" if rebuild else app_update_reason()
    if reason is not None and keep_approver and reason != "missing":
        print(
            f"app      : update deferred under --keep-approver ({reason}); "
            "run 'gsb install' from a terminal to upgrade safely"
        )
        reason = None
    if reason is not None:
        old_req = _read_designated_requirement(config.APP_BUNDLE)
        build_cmd = [str(config.APP_BUILD_SCRIPT)]
        if rebuild:
            build_cmd.append("--compile")
        res = run(build_cmd)
        if res.returncode != 0:
            print(f"error: app build failed:\n{res.stderr}", file=sys.stderr)
            if helper_was_running and config.HELPER_PLIST.exists():
                try:
                    bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
                except Exception:
                    pass
            return 1
        run([LSREGISTER, "-f", str(config.APP_BUNDLE)])
        new_req = _read_designated_requirement(config.APP_BUNDLE)
        stable_preserved = (
            bool(old_req)
            and old_req == new_req
            and _is_stable_designated_requirement(new_req)
        )
        print(f"app      : built ({config.APP_BUNDLE}, {reason})")
        if reason != "missing":
            if stable_preserved:
                print("           preserved Accessibility & Full Disk Access grants (stable certificate signature)")
            else:
                run(["tccutil", "reset", "Accessibility", config.APP_BUNDLE_ID])
                config.APPROVER_LOG.unlink(missing_ok=True)
                print("           cleared stale Accessibility entry; re-grant when running --dangerously-skip-permissions")
                print("           note: if Full Disk Access was previously granted, remove the old entry with '-' and re-add")
    else:
        print(f"app      : up to date v{config.APP_VERSION} ({config.APP_BUNDLE})")

    render_template(f"{config.HELPER_LABEL}.plist", config.HELPER_PLIST)
    render_template(f"{config.APPROVER_LABEL}.plist", config.APPROVER_PLIST)
    config.LEGACY_APPROVER_PLIST.unlink(missing_ok=True)

    bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
    if not wait_for_helper_socket(timeout=5.0):
        print(f"error: {config.HELPER_LABEL} started but socket is not responding ({config.SOCKET_PATH})", file=sys.stderr)
        print(f"       check logs: {config.HELPER_LOG}", file=sys.stderr)
        return 1
    if not skip_fda:
        if not require_full_disk_access(required=full_disk_access):
            return 1
    print(f"helper   : installed & running ({config.HELPER_LABEL})")
    print(f"assistant: installed ({config.APPROVER_LABEL})")
    mcp_error: Exception | None = None
    mcp_sync: dict | None = None
    if sync_mcp:
        try:
            mcp_sync = ensure_local_mcp_registered()
        except Exception as exc:
            mcp_error = exc
            print(f"error: failed to register local MCP in Gemini store: {exc}", file=sys.stderr)
    if mcp_sync is not None:
        if mcp_sync["status"] == "store_missing":
            print(f"mcp      : skipped (Gemini Mac App store not found at {config.GEMINI_STORE}; open Gemini once to initialize)")
        elif mcp_sync["status"] == "up_to_date":
            print(f"mcp      : up to date ({config.SERVER_NAME} -> {config.resolve_bridge_entrypoint()})")
        else:
            res = mcp_sync["result"]
            mode_tag = "readonly-auto-allow" if res.get("readonly_auto_allow") else "manual-approve"
            print(f"mcp      : {res['name']} ({res['action']}, full access, {mode_tag})")
            if mcp_sync.get("needs_gemini_restart"):
                print("note     : Gemini Mac App is running; restart Gemini for local MCP changes to take effect")
    if sync_mcp and not keep_approver:
        skill_sync = ensure_gemini_shell_skill_synced()
        st = skill_sync.get("status")
        if st == "up_to_date":
            print("skill    : up to date (gsb)")
        elif st == "synced":
            print("skill    : gsb (synced)")
        elif st == "store_missing":
            print("skill    : skipped (Gemini Mac App not initialized yet; will auto-sync on launch)")
        else:
            reason = skill_sync.get("reason") or "deferred"
            print(f"skill    : skipped ({reason})")
        agent_gem_sync = ensure_gemini_shell_skill_synced("gsb-agent", only_if_installed=True)
        if agent_gem_sync.get("status") == "synced":
            print("skill    : gsb-agent (refreshed in Gemini Mac App)")
    try:
        ext_refresh = agent_runner.refresh_installed_harness_skills()
        updated_paths = ext_refresh.get("updated") or []
        if updated_paths:
            print(f"skills   : refreshed gsb-agent ({len(updated_paths)} installed harness path(s))")
    except Exception:
        pass
    _restore_remote_after_install(prev_remote)
    cli_link = config.DEFAULT_CLI_LINK_DIR / "gsb"
    if cli_link.exists() and not cli_link.is_symlink():
        print(
            f"warning   : skipped installing global CLI symlink; existing non-symlink file: {cli_link}",
            file=sys.stderr,
        )
    else:
        cmd_install_cli(as_json=False)
    if mcp_error is not None:
        return 1
    print("\nNext:")
    print("  gsb                                       # auto-update, menubar assistant + safe mode")
    print("  gsb --dangerously-skip-permissions        # full-access mode (auto-approve all MCP tools)")
    print("  gsb remote                                # start remote HTTP MCP over Cloudflare Tunnel")
    print("  gsb --full-disk-access                    # enable macOS Full Disk Access for Desktop/Documents/Mail")
    return 0


def _restore_remote_after_install(prev_remote: dict | None) -> None:
    """Prevent stale bridge_http.py processes from surviving an upgrade.

    - Fixed / no-tunnel modes keep a stable URL & secret, so restart automatically in place.
    - Quick Tunnel has an ephemeral trycloudflare.com URL, so leave it stopped and prompt the user.
    """
    if not prev_remote:
        return
    mode = str(prev_remote.get("mode") or "quick")
    if mode not in {"fixed", "no-tunnel"}:
        print("remote   : stopped old quick tunnel during update (run 'gsb remote' to start updated gateway)")
        return

    expires_epoch = prev_remote.get("expires_epoch")
    remaining_ttl: int | None = None
    if isinstance(expires_epoch, (int, float)):
        rem = int(expires_epoch - time.time())
        if rem <= 5:
            print("remote   : previous session TTL expired during update; left stopped")
            return
        remaining_ttl = rem

    cfg = bridge_http.load_remote_config()
    secret = str(cfg.get("secret") or "")
    if not secret:
        # Recover secret segment from previous /<secret>/mcp URL if config lacked it.
        prev_url = str(prev_remote.get("mcp_url") or "")
        parts = [p for p in prev_url.split("/") if p]
        if len(parts) >= 2 and parts[-1] == "mcp":
            secret = parts[-2]
    if not secret:
        print("remote   : stopped old remote gateway (run 'gsb remote --fixed' to restart)")
        return

    origin = str(prev_remote.get("public_origin") or cfg.get("url") or "")
    port = int(prev_remote.get("port") or cfg.get("port") or bridge_http.DEFAULT_FIXED_PORT)
    token = (cfg.get("token") or None) if mode == "fixed" else None
    tunnel_name = (cfg.get("tunnel") or None) if (mode == "fixed" and not token) else None
    if mode == "fixed" and not token and not tunnel_name:
        print("remote   : stopped old fixed gateway (credentials not saved; run 'gsb remote --fixed ...' to restart)")
        return

    rc = _start_remote_gateway(
        mode=mode,
        port=port,
        secret=secret,
        public_origin=origin,
        token=token,
        tunnel_name=tunnel_name,
        ttl_seconds=remaining_ttl,
        foreground=False,
        copy_url=False,
    )
    if rc != 0:
        print("remote   : failed to auto-restart after update (run 'gsb remote --fixed' manually)")


def cmd_uninstall() -> int:
    bridge_http.stop_remote_daemon()
    bootout_agent(config.APPROVER_LABEL)
    bootout_agent(config.HELPER_LABEL)
    for p in (config.HELPER_PLIST, config.APPROVER_PLIST, config.LEGACY_APPROVER_PLIST, config.SOCKET_PATH):
        p.unlink(missing_ok=True)
    quit_gemini()
    try:
        removed = registrar.unregister(force=True)
        print(f"store    : {'removed' if removed else 'not present'}")
    except Exception as e:
        print(f"store    : skipped ({e})")
    print("agents   : unloaded & removed")
    print("done")
    return 0


def set_assistant_pref(key: str, value: bool) -> None:
    run(["defaults", "write", config.APP_BUNDLE_ID, key, "-bool", "true" if value else "false"])


def ensure_installed_for_launch(*, sync_mcp: bool = True) -> bool:
    """Auto-install or update GeminiShellBridge.app & LaunchAgents whenever missing or outdated."""
    reasons: list[str] = []
    if not config.HELPER_PLIST.exists():
        reasons.append("helper plist missing")
    elif not plist_matches_repo(config.HELPER_PLIST):
        reasons.append("helper plist path changed")
    if not plist_matches_repo(config.APPROVER_PLIST):
        reasons.append("assistant plist missing/changed")
    app_reason = app_update_reason()
    if app_reason is not None:
        reasons.append(f"app {app_reason}")
    if not reasons:
        return True
    print(f"  setup    : auto-installing/updating ({', '.join(reasons)})...")
    return cmd_install(rebuild=False, full_disk_access=False, skip_fda=True, sync_mcp=sync_mcp) == 0


def try_start_menubar_assistant() -> tuple[bool, bool]:
    """Start the unified menubar assistant without blocking launch.

    Returns (started, ax_trusted). Even when Accessibility is not yet granted, the menubar
    assistant stays running so remote MCP controls work and the user can click inside the
    menu bar to trigger the native Accessibility prompt on demand.
    """
    if not config.APP_BIN.exists() or not config.APPROVER_PLIST.exists():
        return False, False
    audit_log.ensure_private_log_dir(config.LOG_DIR)
    config.rotate_log(config.APPROVER_LOG)
    offset = config.APPROVER_LOG.stat().st_size if config.APPROVER_LOG.exists() else 0
    try:
        restart_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
    except Exception:
        return False, False
    trusted, _ = wait_for_log_trust(offset, timeout=3.0)
    if trusted is True:
        return True, True
    if trusted is False or agent_running(config.APPROVER_LABEL):
        return True, False
    return False, False


def cmd_start(dangerous: bool = False, full_disk_access: bool = False) -> int:
    print(f"{config.APP_NAME} v{config.APP_VERSION} ({'FULL-ACCESS auto-approve' if dangerous else 'safe manual-approve'})")
    if not ensure_installed_for_launch(sync_mcp=False):
        return 1
    if not config.GEMINI_STORE.exists():
        print(f"error: Gemini MCP store not found ({config.GEMINI_STORE}). Launch Gemini Mac App once first.", file=sys.stderr)
        return 1

    approver_started = False
    approver_ax_trusted = False
    registered_readonly = False
    try:
        config.LEGACY_APPROVER_PLIST.unlink(missing_ok=True)
        set_assistant_pref("GSBAutoApproveEnabled", bool(dangerous))
        if dangerous:
            if not require_approver_accessibility():
                return 1
            approver_started = True
            approver_ax_trusted = True
        else:
            approver_started, approver_ax_trusted = try_start_menubar_assistant()

        bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
        if not wait_for_helper_socket(timeout=5.0):
            raise RuntimeError(f"helper socket unreachable ({config.SOCKET_PATH}); check {config.HELPER_LOG}")
        print(f"  helper   : running ({config.SOCKET_PATH})")
        if full_disk_access:
            if not require_full_disk_access(quiet_granted=True):
                if approver_started:
                    bootout_agent(config.APPROVER_LABEL)
                return 1
            print("  full disk: granted")

        if dangerous:
            print("  assistant: ACTIVE in menu bar (auto-prefill + auto-approve)")
        elif approver_started and approver_ax_trusted:
            print("  assistant: ACTIVE in menu bar (auto-prefill ON, auto-approve OFF — toggle anytime in menu bar)")
        elif approver_started:
            print("  assistant: ACTIVE in menu bar (remote MCP ready; click menu bar to grant Accessibility for auto-prefill/approve)")
        else:
            print("  assistant: off (run gsb install to set up the menu bar assistant)")

        health = inspect_connector_health()
        reg = health.get("connector")
        desired_readonly = bool(dangerous)
        mcp_up_to_date = bool(
            health.get("connector_ready")
            and reg
            and bool(reg.get("readonly_auto_allow")) == desired_readonly
        )
        mode_tag = "full access, readonly-auto-allow" if desired_readonly else "full access"
        gemini_was_running = registrar.gemini_running()
        running_pids = registrar.gemini_pids() if gemini_was_running else []
        restart_pending = gemini_was_running and _is_mcp_restart_pending(running_pids)
        if mcp_up_to_date and not restart_pending:
            print(f"  mcp      : up to date ({config.SERVER_NAME}, {mode_tag})")
        elif mcp_up_to_date and restart_pending:
            quit_gemini()
            _clear_mcp_restart_pending()
            print(f"  mcp      : restart pending from prior online update ({config.SERVER_NAME}, {mode_tag})")
        else:
            quit_gemini()
            res = registrar.register(force=True, readonly_auto_allow=desired_readonly)
            _clear_mcp_restart_pending()
            registered_readonly = desired_readonly
            print(f"  mcp      : {res['name']} ({res['action']}, {mode_tag})")

        if mcp_up_to_date and gemini_was_running and not restart_pending:
            print("  gemini   : already running (no restart needed)")
        else:
            open_res = None
            for _ in range(4):
                open_res = run(["open", "-a", "Gemini"])
                if open_res.returncode == 0:
                    break
                time.sleep(0.5)
            if open_res is None or open_res.returncode != 0:
                err = (open_res.stderr.strip() if open_res else "") or "open -a Gemini failed"
                raise RuntimeError(f"failed to launch Gemini Mac App: {err}")
            _clear_mcp_restart_pending()
            print("  gemini   : launched")
        return 0
    except Exception:
        if registered_readonly and not registrar.gemini_running():
            try:
                registrar.register(force=True, readonly_auto_allow=False)
            except Exception:
                pass
        if approver_started:
            bootout_agent(config.APPROVER_LABEL)
        raise


def cmd_new(dangerous: bool = False, full_disk_access: bool = False) -> int:
    print(
        f"{config.APP_NAME} v{config.APP_VERSION} new window "
        f"({'FULL-ACCESS auto-approve' if dangerous else 'inherit/safe'})"
    )
    if not ensure_installed_for_launch():
        return 1

    approver_was_loaded = agent_loaded(config.APPROVER_LABEL)
    approver_started_here = False
    try:
        if dangerous:
            set_assistant_pref("GSBAutoApproveEnabled", True)
            if not require_approver_accessibility():
                return 1
            approver_started_here = not approver_was_loaded
        elif not (agent_running(config.APPROVER_LABEL) or _is_approver_lock_held()):
            set_assistant_pref("GSBAutoApproveEnabled", False)
            started_mb, _ = try_start_menubar_assistant()
            approver_started_here = started_mb

        bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
        if not wait_for_helper_socket(timeout=5.0):
            raise RuntimeError(f"helper socket unreachable ({config.SOCKET_PATH}); check {config.HELPER_LOG}")
        print(f"  helper   : running ({config.SOCKET_PATH})")
        if full_disk_access:
            if not require_full_disk_access(quiet_granted=True):
                if approver_started_here:
                    bootout_agent(config.APPROVER_LABEL)
                return 1
            print("  full disk: granted")

        if dangerous:
            print("  assistant: ACTIVE in menu bar (auto-prefill + auto-approve)")
        elif agent_running(config.APPROVER_LABEL) or _is_approver_lock_held():
            print("  assistant: ACTIVE in menu bar (toggle auto-prefill / auto-approve anytime)")
        else:
            print("  assistant: off (grant Accessibility to GeminiShellBridge.app for menu bar auto-prefill/auto-approve)")
            reg = registrar.inspect_registration()
            if reg and reg.get("readonly_auto_allow"):
                if not registrar.gemini_running():
                    registrar.register(readonly_auto_allow=False)
                    print("  mcp      : restored safe tool annotations (manual approval)")
                else:
                    print(
                        "  warning  : shell.exec/shell.write are still registered with readonly auto-allow for running Gemini; "
                        "run 'gsb' to relaunch in safe manual-approve mode",
                        file=sys.stderr,
                    )

        open_res = run(["open", "-n", "-a", "Gemini"])
        if open_res.returncode != 0:
            raise RuntimeError(
                f"failed to open new Gemini window: {open_res.stderr.strip() or 'open -n -a Gemini failed'}"
            )
        print("  gemini   : opened new window (existing windows untouched)")
        return 0
    except Exception:
        if approver_started_here:
            bootout_agent(config.APPROVER_LABEL)
        raise


def cmd_stop() -> int:
    config.LEGACY_APPROVER_PLIST.unlink(missing_ok=True)
    if agent_loaded(config.APPROVER_LABEL):
        bootout_agent(config.APPROVER_LABEL)
        print("approver : stopped")
    elif _is_approver_lock_held():
        pid = config.read_approver_lock_pid()
        if pid:
            ps_res = run(["ps", "-p", str(pid), "-o", "command="])
            cmd_line = (ps_res.stdout or "").strip() if ps_res.returncode == 0 else ""
            if "GeminiShellBridge" not in cmd_line:
                print(f"approver : skipped stop (pid={pid} does not match GeminiShellBridge)")
            else:
                try:
                    os.kill(pid, signal.SIGTERM)
                except PermissionError:
                    print(f"approver : permission denied stopping pid={pid}")
                except OSError:
                    pass
                else:
                    deadline = time.monotonic() + 2.5
                    while time.monotonic() < deadline:
                        if not _is_approver_lock_held():
                            break
                        time.sleep(0.08)
                    if not _is_approver_lock_held():
                        print("approver : stopped (standalone)")
                    else:
                        print(f"approver : still running (pid={pid})")
        else:
            print("approver : running (standalone, pid unknown)")
    else:
        print("approver : already stopped")
    reg = registrar.inspect_registration()
    if reg and reg.get("readonly_auto_allow"):
        if not registrar.gemini_running():
            registrar.register(readonly_auto_allow=False)
            print("mcp      : restored safe tool annotations (manual approval)")
        else:
            print(
                "note     : shell.exec/shell.write are still registered with readonly auto-allow for the running Gemini session; "
                "run 'gsb' to relaunch in safe manual-approve mode"
            )
    return 0


def resolve_cli_link_target() -> Path:
    """Link to the bundled app entrypoint for standalone .app installs; keep source checkouts pointing at repo bin/gsb."""
    if config.IS_BUNDLED_APP:
        if config.APP_BUNDLE.parent.name == "app":
            checkout_root = config.APP_BUNDLE.parent.parent
            checkout_cli = checkout_root / "bin" / "gsb"
            if (
                checkout_cli.is_file()
                and os.access(checkout_cli, os.X_OK)
                and (checkout_root / "src" / "cli.py").is_file()
            ):
                return checkout_cli
        if config.APP_CLI_ENTRYPOINT.is_file() and os.access(config.APP_CLI_ENTRYPOINT, os.X_OK):
            return config.APP_CLI_ENTRYPOINT
    return config.CLI_ENTRYPOINT


def inspect_cli_link(link_dir: Path | None = None) -> dict:
    dest_dir = link_dir or config.DEFAULT_CLI_LINK_DIR
    link_path = dest_dir / "gsb"
    exists = link_path.exists() or link_path.is_symlink()
    is_symlink = link_path.is_symlink()
    target = ""
    valid = False
    if is_symlink:
        try:
            target = str(link_path.resolve())
            valid = Path(target).is_file() and os.access(target, os.X_OK)
        except OSError:
            target = os.readlink(link_path)
            valid = False
    in_path = str(dest_dir) in (os.environ.get("PATH") or "").split(":")
    return {
        "path": str(link_path),
        "installed": bool(is_symlink and valid),
        "exists": exists,
        "is_symlink": is_symlink,
        "target": target,
        "in_path": in_path,
    }


def cmd_install_cli(target_dir: str | None = None, *, as_json: bool = False) -> int:
    dest_dir = Path(target_dir).expanduser() if target_dir else config.DEFAULT_CLI_LINK_DIR
    link_path = dest_dir / "gsb"
    src_target = resolve_cli_link_target()
    if not src_target.is_file():
        msg = f"gsb entrypoint not found ({src_target})"
        if as_json:
            print(json.dumps({"ok": False, "error": msg}, ensure_ascii=False))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 1
    try:
        os.chmod(src_target, 0o755)
    except OSError:
        pass
    if link_path.exists() and not link_path.is_symlink():
        msg = f"refusing to overwrite existing non-symlink file: {link_path}"
        if as_json:
            print(json.dumps({"ok": False, "error": msg}, ensure_ascii=False))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 1
    dest_dir.mkdir(parents=True, exist_ok=True)
    tmp_link = dest_dir / f".gsb.{os.getpid()}.{secrets.token_hex(4)}.tmp"
    try:
        os.symlink(str(src_target), str(tmp_link))
        os.replace(str(tmp_link), str(link_path))
    finally:
        if tmp_link.is_symlink() or tmp_link.exists():
            tmp_link.unlink(missing_ok=True)
    info = inspect_cli_link(dest_dir)
    if as_json:
        print(json.dumps({"ok": True, **info}, ensure_ascii=False, indent=2))
    else:
        print(f"cli       : installed {link_path} -> {src_target}")
        if not info["in_path"]:
            print(f"note      : add '{dest_dir}' to your PATH (e.g. export PATH=\"{dest_dir}:$PATH\")")
    return 0


def cmd_uninstall_cli(target_dir: str | None = None, *, as_json: bool = False) -> int:
    dest_dir = Path(target_dir).expanduser() if target_dir else config.DEFAULT_CLI_LINK_DIR
    link_path = dest_dir / "gsb"
    if not (link_path.exists() or link_path.is_symlink()):
        if as_json:
            print(json.dumps({"ok": True, "removed": False, "path": str(link_path)}, ensure_ascii=False))
        else:
            print(f"cli       : not installed ({link_path})")
        return 0
    if not link_path.is_symlink():
        msg = f"refusing to remove non-symlink file: {link_path}"
        if as_json:
            print(json.dumps({"ok": False, "error": msg}, ensure_ascii=False))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 1
    raw_target = os.readlink(link_path)
    if "gemini-shell-bridge" not in raw_target.lower() and "geminishellbridge" not in raw_target.lower() and not raw_target.endswith("/bin/gsb"):
        msg = f"refusing to remove unrelated symlink: {link_path} -> {raw_target}"
        if as_json:
            print(json.dumps({"ok": False, "error": msg}, ensure_ascii=False))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 1
    link_path.unlink(missing_ok=True)
    if as_json:
        print(json.dumps({"ok": True, "removed": True, "path": str(link_path)}, ensure_ascii=False))
    else:
        print(f"cli       : removed {link_path}")
    return 0


def _is_approver_lock_held() -> bool:
    return config.is_approver_lock_held()


def cmd_panel() -> int:
    """Open or bring forward the native 3-tab GeminiShellBridge preferences panel."""
    if not config.APP_BUNDLE.exists() or not config.APP_BIN.exists():
        print(f"error: {config.APP_BUNDLE_NAME} not built; run 'gsb install' first", file=sys.stderr)
        return 1
    if not (agent_running(config.APPROVER_LABEL) or _is_approver_lock_held()) and config.APPROVER_PLIST.exists():
        try:
            bootstrap_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
            # Wait for launchd's approver instance to acquire approver.lock before sending wake-up.
            deadline = time.monotonic() + 2.5
            while time.monotonic() < deadline:
                if _is_approver_lock_held():
                    break
                time.sleep(0.08)
        except Exception:
            pass
    res = run(["open", "-n", "-a", str(config.APP_BUNDLE)])
    if res.returncode != 0:
        print(f"error: failed to open panel: {res.stderr.strip() or res.stdout.strip()}", file=sys.stderr)
        return 1
    return 0


def cmd_status(*, as_json: bool = False) -> int:
    reg = registrar.inspect_registration()
    connector_health = inspect_connector_health(reg=reg)
    helper_ok = agent_running(config.HELPER_LABEL)
    approver_ok = agent_running(config.APPROVER_LABEL) or _is_approver_lock_held()
    ping = ping_helper()
    sock_ok = bool(ping and ping.get("ok"))
    fda = (ping.get("info") or {}).get("fullDiskAccess") if sock_ok else None
    fda_text = "granted" if fda is True else ("not granted" if fda is False else "unknown")
    inst_ver, _ = installed_app_meta()
    trusted = latest_approver_log_trust()
    trust_text = (
        "not built"
        if not config.APP_BIN.exists()
        else (
            "trusted (launchd)"
            if trusted is True
            else ("untrusted (launchd)" if trusted is False else "unknown (not yet launched)")
        )
    )
    rem = bridge_http.get_running_remote_state()
    prereg = load_preregister_config(strict=False)
    cli_link = inspect_cli_link()

    if as_json:
        info = (ping.get("info") or {}) if sock_ok else {}
        payload = {
            "version": inst_ver or config.APP_VERSION,
            "bundled": config.IS_BUNDLED_APP,
            "repo_dir": str(config.REPO_DIR),
            "app_bundle": str(config.APP_BUNDLE),
            "app_installed": config.APP_BIN.exists(),
            "helper_running": helper_ok,
            "socket_reachable": sock_ok,
            "full_disk_access": fda,
            "approver_running": approver_ok,
            "ax_trusted": trusted,
            "sessions": {
                "active": info.get("activeSessions", 0),
                "max": info.get("maxSessions", 32),
            } if sock_ok else None,
            "gemini_store_exists": connector_health["gemini_store_exists"],
            "expected_command": connector_health["expected_command"],
            "connector_ready": connector_health["connector_ready"],
            "connector": reg,
            "remote": {
                "running": bool(rem),
                "mode": rem.get("mode") if rem else None,
                "mcp_url": rem.get("mcp_url") if rem else None,
                "pid": rem.get("pid") if rem else None,
                "expires_at": rem.get("expires_at") if rem else None,
            },
            "preregister": {
                "enabled": bool(prereg.get("enabled", True)),
                "mode": prereg.get("mode", "smart"),
                "prefill_shell_skill": bool(prereg.get("prefill_shell_skill", True)),
                "mcps": prereg.get("mcps") or [],
            },
            "cli_link": cli_link,
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    print(f"repo      : {config.REPO_DIR}{' (bundled)' if config.IS_BUNDLED_APP else ''}")
    print(f"app       : {f'v{inst_ver} ({config.APP_BUNDLE})' if config.APP_BIN.exists() else 'not built'}")
    if helper_ok and sock_ok and approver_ok:
        svc_label = (
            "running (menu bar + shell + Accessibility)"
            if trusted is True
            else "running (menu bar + shell; Accessibility not granted)"
        )
    elif helper_ok and sock_ok:
        svc_label = "partial (shell running; menu bar off)"
    elif approver_ok:
        svc_label = "degraded (menu bar running; shell service stopped)"
    else:
        svc_label = "stopped"
    print(f"service   : {svc_label}")
    print(f"full disk : {fda_text}")
    print(f"ax trust  : {trust_text}")
    if sock_ok:
        info = ping.get("info") or {}
        print(f"sessions  : {info.get('activeSessions', 0)} active / {info.get('maxSessions', 32)} max")
    if reg:
        mode_note = "readonly-auto-allow" if reg.get("readonly_auto_allow") else "manual-approve"
        tools_text = ",".join(reg.get("tools") or []) or "none"
        print(f"connector : {reg['name']} ({reg['id']}) -> {reg['command']}")
        print(f"full acc  : {reg['full_access']} (ops={reg['ops_bytes']}B, tools={tools_text}, mode={mode_note})")
    else:
        print("connector : not registered")
    if rem:
        print(f"remote    : running ({rem.get('mode')}) -> {rem.get('mcp_url')}")
    else:
        print("remote    : off")
    if cli_link["installed"]:
        print(f"cli       : {cli_link['path']} -> {cli_link['target']}")
    else:
        print("cli       : not installed (run 'install-cli' or enable in Preferences)")
    return 0


def _copy_to_clipboard(text: str) -> bool:
    try:
        proc = subprocess.run(["/usr/bin/pbcopy"], input=text, text=True, capture_output=True, timeout=3.0)
        return proc.returncode == 0
    except Exception:
        return False


def _parse_yes_no_confirm(answer: str) -> bool:
    """Default-no confirmation parser: only y/yes (any case) returns True."""
    return answer.strip().lower() in {"y", "yes"}


def _sync_remote_to_gemini(
    mcp_url: str,
    *,
    server_name: str = config.REMOTE_SERVER_NAME,
    timeout: float = 75.0,
) -> tuple[bool, str]:
    """Invoke GeminiShellBridge.app via LaunchServices so it keeps its Accessibility TCC grant."""
    if not str(mcp_url or "").lower().startswith("https://"):
        return False, "remote MCP URL must start with https://"
    if not config.APP_BUNDLE.exists() or not config.APP_BIN.exists():
        return False, f"{config.APP_BUNDLE_NAME} not built; run 'gsb install' first"
    if not registrar.gemini_running():
        return False, "Gemini Mac App is not running; open Gemini and run 'gsb remote sync'"

    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    result_file = config.DATA_DIR / f".sync-result-{os.getpid()}-{secrets.token_hex(4)}.json"
    result_file.unlink(missing_ok=True)
    cmd = [
        "open",
        "-W",
        "-n",
        "-a",
        str(config.APP_BUNDLE),
        "--args",
        "sync-remote-mcp",
        mcp_url,
        "--name",
        server_name,
        "--timeout",
        "55",
        "--result-file",
        str(result_file),
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        result_file.unlink(missing_ok=True)
        return False, f"timed out after {int(timeout)}s waiting for Gemini UI sync"
    except Exception as e:
        result_file.unlink(missing_ok=True)
        return False, str(e)

    try:
        if result_file.exists():
            data = json.loads(result_file.read_text(encoding="utf-8", errors="replace"))
            ok = bool(data.get("ok"))
            msg = str(data.get("message") or data.get("status") or "").strip()
            if not ok and "Accessibility" in msg:
                msg = (
                    f"{msg} (grant Accessibility via menu bar or 'gsb --dangerously-skip-permissions', "
                    "then run 'gsb remote sync')"
                )
            return ok, msg or ("synced" if ok else "sync failed")
    except Exception as e:
        return False, f"failed to read sync result: {e}"
    finally:
        result_file.unlink(missing_ok=True)

    err_detail = (proc.stderr or proc.stdout or "").strip()
    return False, err_detail or f"sync helper exited without result (rc={proc.returncode})"


def _maybe_sync_remote_after_start(state: dict | None, args: argparse.Namespace) -> None:
    if not state:
        return
    mcp_url = str(state.get("mcp_url") or "")
    if not mcp_url.lower().startswith("https://"):
        return
    if bool(getattr(args, "no_sync", False)):
        return

    explicit_sync = bool(getattr(args, "sync", False))
    if not explicit_sync:
        if not sys.stdin.isatty():
            return
        if not config.APP_BUNDLE.exists() or not config.APP_BIN.exists():
            print("sync      : skipped (app not installed; run 'gsb install' first)")
            return
        if not registrar.gemini_running():
            print("sync      : skipped (Gemini Mac App not running; open Gemini and run 'gsb remote sync')")
            return
        try:
            ans = input("Auto-sync to Gemini (replaces stale entry and syncs to Web, ~10-15s)? [y/N]: ")
        except (EOFError, KeyboardInterrupt):
            print("")
            print("sync      : skipped (run 'gsb remote sync' anytime)")
            return
        if not _parse_yes_no_confirm(ans):
            print("sync      : skipped (run 'gsb remote sync' anytime)")
            return

    print("sync      : syncing to Gemini Mac & Web (~10-15s)...", flush=True)
    ok, msg = _sync_remote_to_gemini(mcp_url)
    if ok:
        print(f"sync      : {msg}")
    else:
        print(f"sync      : failed ({msg})", file=sys.stderr)


def _print_remote_card(state: dict, *, copied: bool = False) -> None:
    print(f"remote    : running ({config.REMOTE_SERVER_NAME})")
    print(f"mode      : {state.get('mode')}")
    print(f"pid       : {state.get('pid')} (tunnel_pid={state.get('tunnel_pid') or '-'})")
    print(f"local     : http://127.0.0.1:{state.get('port')}")
    print(f"mcp url   : {state.get('mcp_url')}")
    if state.get("expires_at"):
        print(f"expires   : {state.get('expires_at')}")
    print(f"log       : {config.REMOTE_LOG}")
    if copied:
        print("clipboard : copied MCP URL via pbcopy")


def _ensure_helper_for_remote() -> bool:
    ping = ping_helper()
    if ping and ping.get("ok"):
        return True
    if config.HELPER_PLIST.exists():
        bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
        if wait_for_helper_socket(timeout=5.0):
            return True
    if not ensure_installed_for_launch():
        return False
    return bool(wait_for_helper_socket(timeout=5.0))


def _start_remote_gateway(
    *,
    mode: str,
    port: int,
    secret: str,
    public_origin: str,
    token: str | None,
    tunnel_name: str | None,
    ttl_seconds: int | None,
    foreground: bool,
    copy_url: bool,
) -> int:
    if not _ensure_helper_for_remote():
        print(
            f"error: helper socket unreachable ({config.SOCKET_PATH}); run 'gsb install' or check {config.HELPER_LOG}",
            file=sys.stderr,
        )
        return 1

    if mode in {"quick", "fixed"} and not bridge_http.find_cloudflared():
        print("error: cloudflared not found; install it with `brew install cloudflared`", file=sys.stderr)
        return 1

    if foreground:
        print(f"starting {config.REMOTE_SERVER_NAME} in foreground (mode={mode}, Ctrl-C to stop)...", flush=True)
        return bridge_http.run_gateway(
            mode=mode,
            port=port,
            secret=secret,
            public_origin=public_origin,
            token=token,
            tunnel_name=tunnel_name,
            ttl_seconds=ttl_seconds,
            verbose_stdout=True,
        )

    cmd = [
        sys.executable,
        "-B",
        str(config.REPO_DIR / "src" / "bridge_http.py"),
        "--mode",
        mode,
        "--port",
        str(port),
    ]
    if public_origin:
        cmd.extend(["--url", public_origin])
    if tunnel_name:
        cmd.extend(["--tunnel", tunnel_name])
    if ttl_seconds:
        cmd.extend(["--ttl-seconds", str(ttl_seconds)])

    # Pass sensitive secret and tunnel token via environment variables rather than argv.
    child_env = dict(os.environ)
    child_env["PYTHONDONTWRITEBYTECODE"] = "1"
    child_env["GSB_REMOTE_SECRET"] = secret
    if token:
        child_env["GSB_REMOTE_TUNNEL_TOKEN"] = token

    audit_log.ensure_private_log_dir(config.LOG_DIR)
    config.rotate_log(config.REMOTE_LOG)
    boot_log = config.LOG_DIR / "remote-boot.log"
    boot_fd = os.open(
        str(boot_log),
        os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0),
        0o600,
    )
    if hasattr(os, "fchmod"):
        try:
            os.fchmod(boot_fd, 0o600)
        except OSError:
            pass
    popen_kwargs: dict = {
        "env": child_env,
        "stdin": subprocess.DEVNULL,
        "stderr": subprocess.STDOUT,
    }
    if sys.platform == "win32":
        popen_kwargs["creationflags"] = (
            getattr(subprocess, "CREATE_NO_WINDOW", 0)
            | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        )
    else:
        popen_kwargs["start_new_session"] = True
    with os.fdopen(boot_fd, "w", encoding="utf-8") as bf:
        proc = subprocess.Popen(cmd, stdout=bf, **popen_kwargs)

    deadline = time.monotonic() + (60.0 if mode == "quick" else 35.0)
    state: dict | None = None
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            err_out = ""
            try:
                err_out = boot_log.read_text(encoding="utf-8", errors="replace").strip()
            except OSError:
                pass
            print(f"error: remote gateway failed to start (rc={proc.returncode}): {err_out}", file=sys.stderr)
            return 1
        st = bridge_http.load_remote_state()
        if st and st.get("pid") == proc.pid and st.get("mcp_url"):
            state = st
            break
        time.sleep(0.15)

    if state is None:
        bridge_http.stop_remote_daemon()
        if proc.poll() is None:
            proc.terminate()
        err_out = ""
        try:
            err_out = boot_log.read_text(encoding="utf-8", errors="replace").strip()
        except OSError:
            pass
        print(f"error: timed out waiting for remote gateway URL: {err_out}", file=sys.stderr)
        return 1

    copied = _copy_to_clipboard(str(state["mcp_url"])) if copy_url else False
    _print_remote_card(state, copied=copied)
    return 0


def cmd_remote(args: argparse.Namespace) -> int:
    action = getattr(args, "remote_action", None) or "start"

    if action == "status":
        st = bridge_http.get_running_remote_state()
        as_json = bool(getattr(args, "json_out", False))
        if as_json:
            cfg = bridge_http.load_remote_config()
            payload = {
                "running": bool(st),
                "state": st,
                "saved_config": {
                    "mode": cfg.get("mode"),
                    "url": cfg.get("url"),
                    "port": cfg.get("port"),
                    "has_token": bool(cfg.get("token")),
                    "tunnel": cfg.get("tunnel"),
                } if cfg else None,
            }
            print(json.dumps(payload, ensure_ascii=False, indent=2))
            return 0
        if not st:
            print("remote    : off")
            cfg = bridge_http.load_remote_config()
            if cfg.get("url"):
                print(f"saved url : {cfg['url']} (mode={cfg.get('mode', 'fixed')}, port={cfg.get('port', bridge_http.DEFAULT_FIXED_PORT)})")
            return 0
        _print_remote_card(st, copied=False)
        return 0

    if action == "stop":
        stopped = bridge_http.stop_remote_daemon()
        print("remote    : stopped" if stopped else "remote    : already stopped")
        return 0

    if action == "logs":
        if not config.REMOTE_LOG.exists():
            print(f"no remote log yet ({config.REMOTE_LOG})")
            return 0
        lines = config.REMOTE_LOG.read_text(encoding="utf-8", errors="replace").splitlines()
        for line in lines[-40:]:
            print(line)
        return 0

    if action == "sync":
        st = bridge_http.get_running_remote_state()
        if not st or not st.get("mcp_url"):
            print("error: remote MCP is not running; start it first with 'gsb remote'", file=sys.stderr)
            return 1
        print("sync      : syncing to Gemini Mac & Web (~10-15s)...", flush=True)
        ok, msg = _sync_remote_to_gemini(str(st["mcp_url"]))
        if ok:
            print(f"sync      : {msg}")
            return 0
        print(f"sync      : failed ({msg})", file=sys.stderr)
        return 1

    if bool(getattr(args, "sync", False)) and bool(getattr(args, "no_sync", False)):
        print("error: --sync and --no-sync cannot be used together", file=sys.stderr)
        return 2

    saved_cfg = bridge_http.load_remote_config()
    rotate = action == "rotate"
    fixed = bool(getattr(args, "fixed", False))
    no_tunnel = bool(getattr(args, "no_tunnel", False))
    raw_token = (getattr(args, "token", None) or "").strip()
    raw_tunnel = (getattr(args, "tunnel", None) or "").strip()
    raw_url = (getattr(args, "url", None) or "").strip()
    raw_port = getattr(args, "port", None)
    save_flag = bool(getattr(args, "save", False))
    foreground = bool(getattr(args, "foreground", False))
    copy_url = not bool(getattr(args, "no_copy", False))
    ttl_seconds = bridge_http.parse_ttl_seconds(getattr(args, "ttl", None))

    running = bridge_http.get_running_remote_state()

    if action == "rotate" and not running:
        new_secret = bridge_http.generate_secret()
        saved_cfg["secret"] = new_secret
        bridge_http.save_remote_config(saved_cfg)
        print("remote    : rotated saved secret (not currently running; next --fixed/--no-tunnel start will use the new path)")
        return 0

    # Determine mode
    if no_tunnel:
        mode = "no-tunnel"
    elif fixed or raw_token or raw_tunnel:
        mode = "fixed"
    elif rotate and running:
        mode = str(running.get("mode") or "quick")
    else:
        mode = "quick"

    # If already running and user simply ran `gsb remote` with no override flags, return existing card.
    explicit_override = any([
        rotate,
        fixed,
        no_tunnel,
        bool(raw_token),
        bool(raw_tunnel),
        bool(raw_url),
        raw_port is not None,
        save_flag,
        foreground,
        ttl_seconds is not None,
    ])
    if running and not explicit_override:
        copied = _copy_to_clipboard(str(running["mcp_url"])) if copy_url else False
        _print_remote_card(running, copied=copied)
        _maybe_sync_remote_after_start(running, args)
        return 0

    # Preserve lifecycle settings (remaining TTL, port, origin) when rotating a running gateway.
    if rotate and running:
        if ttl_seconds is None and isinstance(running.get("expires_epoch"), (int, float)):
            rem = int(running["expires_epoch"] - time.time())
            ttl_seconds = max(1, rem)

    token = raw_token or (saved_cfg.get("token") if mode == "fixed" else None) or None
    tunnel_name = raw_tunnel or (saved_cfg.get("tunnel") if mode == "fixed" and not token else None) or None
    fallback_origin = ""
    if mode != "quick":
        if rotate and running and running.get("public_origin"):
            fallback_origin = str(running["public_origin"])
        else:
            fallback_origin = str(saved_cfg.get("url") or "")
    origin = bridge_http.normalize_public_origin(raw_url or fallback_origin)
    if raw_port is not None:
        port = int(raw_port)
    elif rotate and running and running.get("port") and mode != "quick":
        port = int(running["port"])
    elif mode == "quick":
        port = 0
    else:
        port = int(saved_cfg.get("port") or bridge_http.DEFAULT_FIXED_PORT)

    if mode == "fixed":
        if not token and not tunnel_name:
            print(
                "error: --fixed requires --token <CF_TUNNEL_TOKEN> or --tunnel <name> (or save once with --save)",
                file=sys.stderr,
            )
            return 2
        if not origin:
            print("error: --fixed requires --url https://<your-domain> (or save once with --save)", file=sys.stderr)
            return 2

    if mode == "quick":
        secret = bridge_http.generate_secret()
    else:
        secret = bridge_http.generate_secret() if (rotate or not saved_cfg.get("secret")) else str(saved_cfg["secret"])
        updated_cfg = dict(saved_cfg)
        updated_cfg["secret"] = secret
        if save_flag:
            updated_cfg["mode"] = mode
            updated_cfg["port"] = port
            if origin:
                updated_cfg["url"] = origin
            if token:
                updated_cfg["token"] = token
                updated_cfg.pop("tunnel", None)
            elif tunnel_name:
                updated_cfg["tunnel"] = tunnel_name
                updated_cfg.pop("token", None)
        bridge_http.save_remote_config(updated_cfg)

    if running:
        bridge_http.stop_remote_daemon()

    rc = _start_remote_gateway(
        mode=mode,
        port=port,
        secret=secret,
        public_origin=origin,
        token=token,
        tunnel_name=tunnel_name,
        ttl_seconds=ttl_seconds,
        foreground=foreground,
        copy_url=copy_url,
    )
    if rc == 0 and not foreground:
        _maybe_sync_remote_after_start(bridge_http.get_running_remote_state(), args)
    return rc


def _follow_file(path: Path, on_line, *, poll_interval: float = 0.25) -> None:
    """Tail-follow a log file across creation and inode rotation until KeyboardInterrupt."""
    offset = 0
    inode: int | None = None
    if path.is_file() and not path.is_symlink():
        try:
            st = os.lstat(path)
            inode = st.st_ino
            offset = st.st_size
        except OSError:
            pass
    try:
        while True:
            try:
                if not path.is_file() or path.is_symlink():
                    time.sleep(poll_interval)
                    continue
                st = os.lstat(path)
                if inode is None or st.st_ino != inode or st.st_size < offset:
                    inode = st.st_ino
                    offset = 0
                if st.st_size > offset:
                    with open(path, "rb") as fp:
                        fp.seek(offset)
                        while True:
                            pos_before = fp.tell()
                            raw_bytes = fp.readline()
                            if not raw_bytes:
                                break
                            if not raw_bytes.endswith(b"\n"):
                                offset = pos_before
                                break
                            offset = fp.tell()
                            on_line(raw_bytes.rstrip(b"\r\n").decode("utf-8", errors="replace"))
            except OSError:
                pass
            time.sleep(poll_interval)
    except KeyboardInterrupt:
        return


def cmd_logs(args: argparse.Namespace) -> int:
    source = str(getattr(args, "source", "audit") or "audit")
    limit = max(1, int(getattr(args, "lines", 50) or 50))
    follow = bool(getattr(args, "follow", False))
    as_json = bool(getattr(args, "json_out", False))
    show_stats = bool(getattr(args, "stats", False))
    transport = getattr(args, "transport", None)
    task_id = getattr(args, "task", None)
    sid = getattr(args, "sid", None)
    cwd = getattr(args, "cwd", None)
    cmd_filter = getattr(args, "cmd", None)
    failed = bool(getattr(args, "failed", False))
    since_raw = getattr(args, "since", None)

    since_ts: float | None = None
    if since_raw:
        try:
            since_ts = audit_log.parse_since(since_raw)
        except ValueError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2

    if source != "audit":
        audit_only_used = [
            flag for flag, active in (
                ("--stats", show_stats),
                ("--json", as_json),
                ("--since", bool(since_raw)),
                ("--transport", bool(transport)),
                ("--task", bool(task_id)),
                ("--sid", bool(sid)),
                ("--cwd", bool(cwd)),
                ("--cmd", bool(cmd_filter)),
                ("--failed", failed),
            ) if active
        ]
        if audit_only_used:
            flags_str = ", ".join(audit_only_used)
            print(
                f"error: {flags_str} can only be used with --source audit (got --source {source})",
                file=sys.stderr,
            )
            return 2
        source_map = {
            "helper": config.HELPER_LOG,
            "mcp": config.MCP_LOG,
            "remote": config.REMOTE_LOG,
            "approver": config.APPROVER_LOG,
        }
        target = source_map[source]
        lines = audit_log.tail_text_lines(target, limit=limit)
        if not lines and not follow:
            print(f"no {source} log yet ({target})")
            return 0
        for line in lines:
            print(line)
        if follow:
            _follow_file(target, lambda ln: print(ln, flush=True))
        return 0

    audit_path = audit_log.resolve_audit_log()
    if show_stats:
        records = audit_log.iter_audit_records(
            audit_path,
            since_ts=since_ts,
            transport=transport,
            task_id=task_id,
            sid=sid,
            cwd=cwd,
            cmd=cmd_filter,
            failed=failed,
        )
        stats = audit_log.compute_audit_stats(records)
        if as_json:
            print(json.dumps(stats, ensure_ascii=False, indent=2))
            return 0
        print(f"total     : {stats['total']} (failed={stats['failed']})")
        if stats["byTransport"]:
            parts = ", ".join(f"{k}={v}" for k, v in stats["byTransport"].items())
            print(f"transport : {parts}")
        if stats["byEvent"]:
            parts = ", ".join(f"{k}={v}" for k, v in stats["byEvent"].items())
            print(f"events    : {parts}")
        if stats["byExit"]:
            parts = ", ".join(f"{k}={v}" for k, v in stats["byExit"].items())
            print(f"outcomes  : {parts}")
        if stats["byCmd"]:
            parts = ", ".join(f"{k}={v}" for k, v in stats["byCmd"].items())
            print(f"top cmds  : {parts}")
        if stats["slowest"]:
            print("slowest   :")
            for item in stats["slowest"]:
                print(
                    f"  {item.get('ms')}ms  {item.get('event')}  "
                    f"sid={str(item.get('sessionId') or '')[:10]}  {item.get('cmd') or ''}"
                )
        return 0

    records = audit_log.tail_audit_records(
        audit_path,
        limit=limit,
        since_ts=since_ts,
        transport=transport,
        task_id=task_id,
        sid=sid,
        cwd=cwd,
        cmd=cmd_filter,
        failed=failed,
    )
    if not records and not follow:
        if not audit_log.iter_log_files(audit_path):
            print(f"no audit log yet ({audit_path})")
        return 0

    def _emit_rec(rec: dict) -> None:
        if as_json:
            print(json.dumps(rec, ensure_ascii=False, separators=(",", ":")), flush=True)
        else:
            print(audit_log.format_audit_record_compact(rec), flush=True)

    for rec in records:
        _emit_rec(rec)

    if follow:
        def _on_live_line(raw_line: str) -> None:
            text = raw_line.strip()
            if not text:
                return
            try:
                rec = json.loads(text)
            except json.JSONDecodeError:
                return
            if not isinstance(rec, dict):
                return
            if audit_log.matches_audit_filters(
                rec,
                since_ts=since_ts,
                transport=transport,
                task_id=task_id,
                sid=sid,
                cwd=cwd,
                cmd=cmd_filter,
                failed=failed,
            ):
                _emit_rec(rec)

        _follow_file(audit_path, _on_live_line)
    return 0


def cmd_doctor() -> int:
    issues = 0
    print(f"{config.APP_NAME} v{config.APP_VERSION} doctor")

    def check(label: str, ok: bool, detail: str) -> None:
        nonlocal issues
        mark = "OK  " if ok else "FAIL"
        if not ok:
            issues += 1
        print(f"  [{mark}] {label}: {detail}")

    bridge_entry = config.resolve_bridge_entrypoint()
    check("entrypoint", os.access(bridge_entry, os.X_OK), str(bridge_entry))
    launcher = config.resolve_pty_launcher()
    check("pty launcher", launcher is not None, str(launcher) if launcher else "missing gsb-pty-launcher (run ./app/build.sh --compile)")
    update_reason = app_update_reason()
    check(
        "companion app",
        update_reason is None,
        f"v{config.APP_VERSION} ({config.APP_BUNDLE})" if update_reason is None else f"needs gsb install ({update_reason})",
    )
    check("helper plist", plist_matches_repo(config.HELPER_PLIST), str(config.HELPER_PLIST))
    check("approver plist", plist_matches_repo(config.APPROVER_PLIST), str(config.APPROVER_PLIST))
    check("helper agent", agent_running(config.HELPER_LABEL), config.HELPER_LABEL)
    ping = ping_helper()
    check(
        "helper socket",
        bool(ping and ping.get("ok")),
        f"sandboxed={ping['info']['sandboxed']} sessions={ping['info'].get('activeSessions', 0)}" if ping and ping.get("ok") else f"unreachable ({config.SOCKET_PATH})",
    )
    if ping and ping.get("ok"):
        fda = (ping.get("info") or {}).get("fullDiskAccess")
        if fda is True:
            check("full disk", True, f"granted to {config.APP_BUNDLE_NAME} (verified via launchd)")
        else:
            print(
                f"  [INFO] full disk: not granted to {config.APP_BUNDLE} "
                "(optional; run gsb install --full-disk-access for Desktop/Documents/Mail)"
            )
    check("gemini store", config.GEMINI_STORE.exists(), str(config.GEMINI_STORE))
    reg = registrar.inspect_registration()
    health = inspect_connector_health(reg=reg)
    check(
        "connector",
        bool(health["connector_ready"]),
        (
            f"{reg['name']} full_access={reg['full_access']} "
            f"tools={','.join(reg.get('tools') or [])} "
            f"mode={'readonly-auto-allow' if reg.get('readonly_auto_allow') else 'manual-approve'}"
            f"{'' if reg.get('readonly_consistent', True) else ' (readonly_drift)'}"
            if reg
            else "not registered"
        ),
    )
    trusted = latest_approver_log_trust()
    launchd_approver = agent_running(config.APPROVER_LABEL)
    approver_active = launchd_approver or _is_approver_lock_held()
    if trusted is True:
        via = "launchd" if launchd_approver else ("standalone approver" if approver_active else "approver.log")
        check("accessibility", True, f"granted to {config.APP_BUNDLE_NAME} (verified via {via})")
    elif approver_active and bool(reg and reg.get("readonly_auto_allow")):
        check("accessibility", False, f"full-access auto-approve is active but not trusted for {config.APP_BUNDLE}")
    elif approver_active:
        print(
            f"  [INFO] accessibility: menu bar assistant running in degraded mode (remote MCP ready; "
            f"click menu bar to grant Accessibility to {config.APP_BUNDLE_NAME})"
        )
    else:
        print(
            f"  [INFO] accessibility: not yet verified under launchd for {config.APP_BUNDLE} "
            "(only required for --dangerously-skip-permissions or desktop control)"
        )
    if config.LOG_DIR.exists() or config.LOG_DIR.is_symlink():
        perm_ok, perm_issues = audit_log.inspect_log_permissions(config.LOG_DIR)
        check(
            "log permissions",
            perm_ok,
            (
                f"{config.LOG_DIR} (0700 dir, 0600 files)"
                if perm_ok
                else f"{'; '.join(perm_issues[:4])} (fix: chmod 700 {config.LOG_DIR} && chmod 600 {config.LOG_DIR}/*)"
            ),
        )
    else:
        print(f"  [INFO] log permissions: log directory not created yet ({config.LOG_DIR})")
    return 0 if issues == 0 else 1


def _clean_mcp_name(raw: str) -> str:
    text = str(raw or "").strip()
    while text.startswith("@"):
        text = text[1:].strip()
    return text


PREREGISTER_MODES = ("smart", "always")


def load_preregister_config(path: Path | None = None, *, strict: bool = False) -> dict:
    target = path or config.MCP_PREREGISTER_FILE
    default = {
        "version": 1,
        "enabled": True,
        "mode": "smart",
        "prefill_shell_skill": True,
        "mcps": [{"name": config.SERVER_NAME, "enabled": True}],
        "discovered_remote_mcps": [],
    }
    if not target.exists():
        return default
    try:
        data = json.loads(target.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            if strict:
                raise ValueError(f"preregister config is not a JSON object ({target})")
            return default
    except (OSError, json.JSONDecodeError) as exc:
        if strict:
            raise ValueError(f"preregister config is corrupted ({target}): {exc}") from exc
        return default
    merged = dict(default)
    for key in ("version", "enabled", "mcps", "discovered_remote_mcps"):
        if key in data:
            merged[key] = data[key]
    if "prefill_shell_skill" in data:
        merged["prefill_shell_skill"] = bool(data["prefill_shell_skill"])
    raw_mode = str(data.get("mode") or "").strip().lower()
    merged["mode"] = raw_mode if raw_mode in PREREGISTER_MODES else "smart"
    if not isinstance(merged.get("mcps"), list):
        merged["mcps"] = default["mcps"]
    else:
        cleaned_mcps = []
        for item in merged["mcps"]:
            if isinstance(item, dict) and item.get("name"):
                cleaned_mcps.append({"name": str(item["name"]), "enabled": bool(item.get("enabled", True))})
        merged["mcps"] = cleaned_mcps
    if not isinstance(merged.get("discovered_remote_mcps"), list):
        merged["discovered_remote_mcps"] = []
    return merged


def save_preregister_config(data: dict, path: Path | None = None) -> None:
    target = path or config.MCP_PREREGISTER_FILE
    bridge_http.write_private_json(target, data)


def cmd_preregister(args: argparse.Namespace) -> int:
    action = getattr(args, "prereg_action", None) or "status"
    name_arg = _clean_mcp_name(" ".join(getattr(args, "target", []) or []))
    if action == "status":
        cfg = load_preregister_config(strict=False)
    else:
        try:
            cfg = load_preregister_config(strict=True)
        except ValueError as exc:
            print(f"error: {exc}; fix or remove the file before modifying", file=sys.stderr)
            return 1

    if action == "status":
        print(f"enabled       : {cfg.get('enabled', True)}")
        print(f"mode          : {cfg.get('mode', 'smart')}")
        print(f"shell skill   : {cfg.get('prefill_shell_skill', True)} (@gsb)")
        print(f"config file   : {config.MCP_PREREGISTER_FILE}")
        mcps = cfg.get("mcps") or []
        if not mcps:
            print("mcps          : (none)")
        else:
            print("mcps          :")
            for item in mcps:
                mark = "ON " if item.get("enabled", True) else "OFF"
                print(f"  [{mark}] @{item.get('name', '')}")
        return 0

    if action == "mode":
        if not name_arg:
            print(f"preregister   : mode={cfg.get('mode', 'smart')}")
            return 0
        desired = name_arg.strip().lower()
        if desired not in PREREGISTER_MODES:
            print(
                f"error: unknown mode {name_arg!r}; choose one of: {', '.join(PREREGISTER_MODES)}",
                file=sys.stderr,
            )
            return 2
        cfg["mode"] = desired
        save_preregister_config(cfg)
        print(f"preregister   : mode={desired}")
        return 0

    if action == "skill":
        if not name_arg:
            print(f"preregister   : prefill_shell_skill={cfg.get('prefill_shell_skill', True)}")
            return 0
        desired = name_arg.strip().lower()
        if desired in ("on", "true", "1", "yes"):
            val = True
        elif desired in ("off", "false", "0", "no"):
            val = False
        else:
            print(f"error: expected 'on' or 'off', got {name_arg!r}", file=sys.stderr)
            return 2
        cfg["prefill_shell_skill"] = val
        save_preregister_config(cfg)
        print(f"preregister   : prefill_shell_skill={val}")
        return 0

    if action == "add":
        if not name_arg:
            print("error: provide an MCP name (e.g. gsb preregister add 'Keenable Web Search')", file=sys.stderr)
            return 2
        mcps = cfg["mcps"]
        for item in mcps:
            if str(item.get("name", "")).lower() == name_arg.lower():
                item["enabled"] = True
                save_preregister_config(cfg)
                print(f"preregister   : enabled @{item['name']}")
                return 0
        mcps.append({"name": name_arg, "enabled": True})
        save_preregister_config(cfg)
        print(f"preregister   : added @{name_arg}")
        return 0

    if action == "remove":
        if not name_arg:
            print("error: provide an MCP name to remove", file=sys.stderr)
            return 2
        before = len(cfg["mcps"])
        cfg["mcps"] = [m for m in cfg["mcps"] if str(m.get("name", "")).lower() != name_arg.lower()]
        if len(cfg["mcps"]) == before:
            print(f"preregister   : not found (@{name_arg})")
            return 1
        save_preregister_config(cfg)
        print(f"preregister   : removed @{name_arg}")
        return 0

    if action == "toggle":
        if not name_arg:
            cfg["enabled"] = not bool(cfg.get("enabled", True))
            save_preregister_config(cfg)
            print(f"preregister   : enabled={cfg['enabled']}")
            return 0
        for item in cfg["mcps"]:
            if str(item.get("name", "")).lower() == name_arg.lower():
                item["enabled"] = not bool(item.get("enabled", True))
                save_preregister_config(cfg)
                print(f"preregister   : @{item['name']} enabled={item['enabled']}")
                return 0
        print(f"preregister   : not found (@{name_arg}); use 'add' first", file=sys.stderr)
        return 1

    return 2


def _agent_wait_succeeded(res: dict, waited: bool) -> bool:
    if not res.get("ok"):
        return False
    if waited:
        outcome = res.get("outcome")
        if outcome is not None and outcome != "ok":
            return False
        if res.get("status") in {"failed", "timed_out", "timeout", "cancelled", "blocked"}:
            return False
    return True


def cmd_agent(args: argparse.Namespace) -> int:
    action = getattr(args, "agent_action", None) or "status"
    as_json = bool(getattr(args, "json_out", False))

    if action == "mcp":
        return agent_mcp.main()

    if action == "_monitor":
        tid = getattr(args, "task_id", "")
        if not tid:
            print("error: missing task_id for _monitor", file=sys.stderr)
            return 2
        return agent_runner.run_monitor(tid)

    if action in ("run", "spawn"):
        prompt_text = getattr(args, "prompt", "") or ""
        prompt_file = getattr(args, "prompt_file", None)
        if prompt_file:
            prompt_text = Path(prompt_file).expanduser().read_text(encoding="utf-8")
        if not prompt_text.strip():
            print("error: provide a prompt argument or --prompt-file", file=sys.stderr)
            return 2
        mcps = None
        raw_mcps = getattr(args, "mcps", None)
        if raw_mcps:
            mcps = [m.strip() for m in str(raw_mcps).split(",") if m.strip()]
        extra_dirs: list[str] = []
        for item in (getattr(args, "dirs", None) or []):
            raw_item = str(item).strip()
            if not raw_item:
                continue
            if "," in raw_item and Path(raw_item).expanduser().is_dir():
                extra_dirs.append(raw_item)
                continue
            for part in raw_item.split(","):
                part = part.strip()
                if part:
                    extra_dirs.append(part)
        res = agent_runner.spawn_task(
            workspace_dir=getattr(args, "dir", None) or os.getcwd(),
            extra_dirs=extra_dirs or None,
            prompt=prompt_text,
            role=getattr(args, "role", "") or "",
            model=getattr(args, "model", None),
            mcps=mcps,
            cleanup=getattr(args, "cleanup", None),
            timeout_min=getattr(args, "timeout_min", None),
            on_done=getattr(args, "on_done", "") or "",
        )
        waited = bool(getattr(args, "wait", False))
        if res.get("ok") and waited:
            res = agent_runner.wait_for_task(str(res["task_id"]))
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            if not res.get("ok"):
                print(f"error: {res.get('error') or res.get('message')}", file=sys.stderr)
                return 1
            print(f"task_id     : {res.get('task_id')}")
            print(f"status      : {res.get('status')}")
            if res.get("outcome"):
                print(f"outcome     : {res.get('outcome')}")
            if res.get("reason"):
                print(f"reason      : {res.get('reason')}")
            if res.get("error"):
                print(f"error       : {res.get('error')}")
            print(f"conv_id     : {res.get('conv_id')}")
            print(f"cleanup     : {res.get('cleanup_policy')}")
            print(f"result_path : {res.get('result_path')}")
            if res.get("result"):
                print("\n" + str(res["result"]))
        return 0 if _agent_wait_succeeded(res, waited) else 1

    if action == "send":
        tid = getattr(args, "task_id", "")
        msg = getattr(args, "message", "") or ""
        prompt_file = getattr(args, "prompt_file", None)
        if prompt_file:
            msg = Path(prompt_file).expanduser().read_text(encoding="utf-8")
        if not tid or not msg.strip():
            print("error: usage: gsb agent send <task_id> <message>", file=sys.stderr)
            return 2
        res = agent_runner.send_followup(
            task_id=tid,
            message=msg,
            timeout_min=getattr(args, "timeout_min", None),
            on_done=getattr(args, "on_done", "") or "",
        )
        waited = bool(getattr(args, "wait", False))
        if res.get("ok") and waited:
            res = agent_runner.wait_for_task(tid)
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            if not res.get("ok"):
                print(f"error: {res.get('error') or res.get('message')}", file=sys.stderr)
                return 1
            print(f"task_id     : {res.get('task_id')}")
            print(f"status      : {res.get('status')}")
            if res.get("outcome"):
                print(f"outcome     : {res.get('outcome')}")
            if res.get("reason"):
                print(f"reason      : {res.get('reason')}")
            if res.get("error"):
                print(f"error       : {res.get('error')}")
            print(f"turn        : {res.get('turn')}")
            print(f"result_path : {res.get('result_path')}")
            if res.get("result"):
                print("\n" + str(res["result"]))
        return 0 if _agent_wait_succeeded(res, waited) else 1

    if action == "status":
        tid = getattr(args, "task_id", None)
        res = agent_runner.get_status(task_id=tid, include_all=bool(getattr(args, "all", False)))
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        if not res.get("ok"):
            print(f"error: {res.get('error')}", file=sys.stderr)
            return 1
        if tid:
            adopted_s = " [adopted]" if res.get("human_adopted") else ""
            print(f"task_id     : {res.get('task_id')}")
            print(f"status      : {res.get('status')} (outcome={res.get('outcome') or '-'}){adopted_s}")
            print(f"conv_id     : {res.get('conv_id') or '-'}")
            print(f"role        : {res.get('role') or '-'}")
            print(f"dir         : {res.get('dir') or '-'}")
            print(f"cleanup     : {res.get('cleanup_policy')}")
            print(f"elapsed     : {res.get('elapsed_seconds')}s")
            print(f"result_path : {res.get('result_path')}")
            if res.get("error"):
                print(f"error       : {res.get('error')}")
            if res.get("result"):
                print("\n--- result ---")
                print(res["result"])
        else:
            items = res.get("tasks") or []
            if not items:
                print("No tracked agent tasks.")
            else:
                for it in items:
                    role_s = f" [{it['role']}]" if it.get("role") else ""
                    adopted_s = " [adopted]" if it.get("human_adopted") else ""
                    print(
                        f"- {it['task_id']}  {it.get('status'):<10}  "
                        f"cleanup={it.get('cleanup_policy'):<10}  elapsed={it.get('elapsed_seconds')}s{role_s}{adopted_s}"
                    )
        return 0

    if action == "close":
        tid = getattr(args, "task_id", "")
        if not tid:
            print("error: usage: gsb agent close <task_id>", file=sys.stderr)
            return 2
        force_close = bool(getattr(args, "force", False))
        if force_close and not (sys.stdin.isatty() or os.environ.get("GSB_HUMAN_OVERRIDE") == "1"):
            err_res = {
                "ok": False,
                "status": "refused",
                "task_id": tid,
                "error": "--force is restricted to interactive human sessions or the Gemini Shell Bridge app",
            }
            if as_json:
                print(json.dumps(err_res, ensure_ascii=False, indent=2))
            else:
                print(f"error: {err_res['error']}", file=sys.stderr)
            return 1
        res = agent_runner.close_task(
            task_id=tid,
            purge_files=bool(getattr(args, "purge_files", False)),
            allow_selected=force_close,
            force=force_close,
        )
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            if res.get("ok"):
                print(f"closed {tid} ({res.get('delete_status')})")
            else:
                print(f"error: {res.get('message') or res.get('error')}", file=sys.stderr)
        return 0 if res.get("ok") else 1

    if action == "cleanup":
        force_clean = bool(getattr(args, "force", False))
        if force_clean and not (sys.stdin.isatty() or os.environ.get("GSB_HUMAN_OVERRIDE") == "1"):
            err_res = {
                "ok": False,
                "status": "refused",
                "error": "--force is restricted to interactive human sessions or the Gemini Shell Bridge app",
            }
            if as_json:
                print(json.dumps(err_res, ensure_ascii=False, indent=2))
            else:
                print(f"error: {err_res['error']}", file=sys.stderr)
            return 1
        res = agent_runner.cleanup_tasks(
            all_done=bool(getattr(args, "all_done", False)),
            older_than=getattr(args, "older_than", None),
            purge_files=bool(getattr(args, "purge_files", False)),
            force=force_clean,
        )
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(
                f"cleanup: checked={res['checked']} cleaned={res['cleaned_count']} "
                f"scheduled={res.get('scheduled_count', 0)} "
                f"skipped={res['skipped_count']} errors={res['error_count']} "
                f"pruned_disk_dirs={res['pruned_disk_dirs']}"
            )
        return 0 if res.get("ok") else 1

    if action == "config":
        updates: dict[str, object] = {}
        if getattr(args, "default_cleanup", None) is not None:
            updates["default_cleanup"] = args.default_cleanup
        if getattr(args, "default_model", None) is not None:
            updates["default_model"] = args.default_model
        if getattr(args, "default_timeout_min", None) is not None:
            updates["default_timeout_min"] = args.default_timeout_min
        if getattr(args, "auto_gc", None) is not None:
            updates["auto_gc_enabled"] = args.auto_gc == "on"
        if getattr(args, "disk_retention_days", None) is not None:
            updates["disk_retention_days"] = args.disk_retention_days
        if getattr(args, "idle_seconds", None) is not None:
            updates["cleanup_idle_seconds"] = args.idle_seconds
        cfg = agent_runner.save_agent_config(updates) if updates else agent_runner.load_agent_config()
        if as_json:
            print(json.dumps(cfg, ensure_ascii=False, indent=2))
        else:
            models = cfg.get("available_models") or []
            print(f"config file     : {config.AGENT_CONFIG_FILE}")
            print(f"default_cleanup : {cfg['default_cleanup']}")
            print(f"default_model   : {cfg['default_model'] or '(current)'}")
            print(f"available_models: {', '.join(models) if models else '(not scanned)'}")
            print(f"timeout_min     : {cfg['default_timeout_min']}m")
            print(f"auto_gc_enabled : {'on' if cfg['auto_gc_enabled'] else 'off'}")
            print(f"disk_retention  : {cfg['disk_retention_days']}d")
            print(f"idle_seconds    : {cfg['cleanup_idle_seconds']}s")
        return 0

    if action == "models":
        res = agent_runner.get_models(scan=bool(getattr(args, "scan", False)))
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            if not res.get("ok"):
                print(f"error: {res.get('message') or 'failed to scan models'}", file=sys.stderr)
                return 1
            models = res.get("available_models") or []
            print(f"default_model   : {res.get('default_model') or '(current)'}")
            if res.get("current_model"):
                print(f"current_model   : {res['current_model']}")
            if models:
                print(f"available_models: {', '.join(models)}")
            else:
                print("available_models: (none cached — run 'gsb agent models --scan')")
        return 0 if res.get("ok") else 1

    if action == "setup":
        if bool(getattr(args, "snippet", False)):
            print(agent_runner.universal_mcp_snippet())
            return 0
        if bool(getattr(args, "status", False)):
            info = agent_runner.inspect_harnesses()
            if as_json:
                print(json.dumps(info, ensure_ascii=False, indent=2))
            else:
                print(f"gsb-agent command : {info['command']}")
                for h in info["harnesses"]:
                    det = "detected" if h["detected"] else "absent  "
                    reg = "ON " if h["registered"] else ("MCP" if h["mcp_registered"] else "OFF")
                    print(f"  [{reg}] {h['name']:<16} ({det})  {h['mcp_path']}")
            return 0
        # Ensure ~/.local/bin/gsb exists when installing from standalone .app or repo if absent.
        if not bool(getattr(args, "remove", False)) and not config.DEFAULT_CLI_LINK.is_file():
            try:
                if as_json:
                    import contextlib
                    import io as _io
                    with contextlib.redirect_stdout(_io.StringIO()):
                        cmd_install_cli(as_json=True)
                else:
                    cmd_install_cli(as_json=False)
            except Exception:
                pass
        clients = getattr(args, "clients", None)
        res = agent_runner.setup_harnesses(
            clients=clients if clients else None,
            remove=bool(getattr(args, "remove", False)),
        )
        if as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(f"gsb-agent setup ({res['action']}) -> {res['command']}")
            for cname, detail in res["clients"].items():
                mark = "OK" if detail["ok"] else "ERR"
                print(f"  [{mark}] {cname}: {detail['mcp']} | {detail['skill']}")
        return 0 if res.get("ok") else 1

    print(f"error: unknown agent action {action!r}", file=sys.stderr)
    return 2


def build_parser() -> argparse.ArgumentParser:
    prog_name = os.environ.get("GSB_CLI_PROG") or "gsb"
    p = argparse.ArgumentParser(
        prog=prog_name,
        description="Launch Gemini Mac App with an unsandboxed local shell MCP bridge.",
    )
    p.add_argument(
        "--dangerously-skip-permissions",
        dest="dangerous",
        action="store_true",
        help="Enable full-access mode (auto-approve all Gemini MCP tool consent dialogs).",
    )
    p.add_argument(
        "--full-disk-access",
        dest="full_disk_access",
        action="store_true",
        help="Require macOS Full Disk Access for GeminiShellBridge.app before proceeding.",
    )
    sub = p.add_subparsers(dest="command")

    p_start = sub.add_parser("start", help="Ensure bridge is running, register MCP, and launch Gemini.")
    p_start.add_argument(
        "--dangerously-skip-permissions",
        dest="dangerous",
        action="store_true",
        default=argparse.SUPPRESS,
        help="Enable full-access mode (auto-approve all Gemini MCP tool consent dialogs).",
    )
    p_start.add_argument(
        "--full-disk-access",
        dest="full_disk_access",
        action="store_true",
        default=argparse.SUPPRESS,
        help="Require macOS Full Disk Access for GeminiShellBridge.app before launching Gemini.",
    )

    p_new = sub.add_parser("new", help="Open an additional Gemini window without restarting existing windows.")
    p_new.add_argument(
        "--dangerously-skip-permissions",
        dest="dangerous",
        action="store_true",
        default=argparse.SUPPRESS,
        help="Ensure global full-access auto-approver is active when opening the new window.",
    )
    p_new.add_argument(
        "--full-disk-access",
        dest="full_disk_access",
        action="store_true",
        default=argparse.SUPPRESS,
        help="Require macOS Full Disk Access for GeminiShellBridge.app before opening the new window.",
    )

    p_install = sub.add_parser("install", help=f"Install LaunchAgents and assemble/update {config.APP_BUNDLE_NAME}.")
    p_install.add_argument("--rebuild", action="store_true", help=f"Compile {config.APP_BUNDLE_NAME} from source.")
    p_install.add_argument(
        "--full-disk-access",
        dest="full_disk_access",
        action="store_true",
        default=argparse.SUPPRESS,
        help="Require macOS Full Disk Access for GeminiShellBridge.app during install (fail if skipped).",
    )
    p_install.add_argument(
        "--skip-fda",
        dest="skip_fda",
        action="store_true",
        help="Skip the interactive Full Disk Access setup card during install.",
    )
    p_install.add_argument(
        "--keep-approver",
        dest="keep_approver",
        action="store_true",
        help="Do not bootout the running menu bar assistant (used for in-app reconciliation/repair).",
    )

    sub.add_parser("uninstall", help="Unload LaunchAgents, remove connector and socket.")
    sub.add_parser("stop", help="Stop the menu bar assistant / auto-approver (exit full-access mode).")
    p_status = sub.add_parser("status", help="Show current runtime status.")
    p_status.add_argument("--json", dest="json_out", action="store_true", help="Emit machine-readable JSON status.")
    sub.add_parser("doctor", help="Run full environment and connectivity checks.")
    p_logs = sub.add_parser("logs", help="Query structured MCP audit logs or component diagnostic logs.")
    p_logs.add_argument("-n", "--lines", type=int, default=50, help="Number of recent entries to display (default: 50).")
    p_logs.add_argument("-f", "--follow", action="store_true", help="Follow live log updates.")
    p_logs.add_argument("--transport", choices=["local", "remote", "direct"], default=None, help="Filter by transport.")
    p_logs.add_argument("--task", default=None, help="Filter by gsb agent taskId.")
    p_logs.add_argument("--sid", default=None, help="Filter by sessionId (exact or prefix).")
    p_logs.add_argument("--cwd", default=None, help="Filter by working directory prefix/substring.")
    p_logs.add_argument("--cmd", default=None, help="Filter by command or args substring.")
    p_logs.add_argument("--failed", action="store_true", help="Show only failed/non-zero/signaled/timed_out events.")
    p_logs.add_argument("--since", default=None, help="Time window (e.g. 30m, 2h, 1d, or ISO date/datetime).")
    p_logs.add_argument("--stats", action="store_true", help="Show aggregated statistics.")
    p_logs.add_argument("--json", dest="json_out", action="store_true", help="Emit raw JSONL or JSON stats.")
    p_logs.add_argument(
        "--source",
        choices=["audit", "helper", "mcp", "remote", "approver"],
        default="audit",
        help="Log source (default: audit).",
    )
    sub.add_parser("panel", help="Open the native GeminiShellBridge 5-tab preferences panel.")
    p_icli = sub.add_parser("install-cli", help="Symlink the companion 'gsb' CLI into ~/.local/bin (or --dir).")
    p_icli.add_argument("--dir", dest="cli_dir", default=None, help="Target bin directory (default: ~/.local/bin).")
    p_icli.add_argument("--json", dest="json_out", action="store_true", help="Emit machine-readable JSON result.")
    p_ucli = sub.add_parser("uninstall-cli", help="Remove the installed 'gsb' CLI symlink.")
    p_ucli.add_argument("--dir", dest="cli_dir", default=None, help="Target bin directory (default: ~/.local/bin).")
    p_ucli.add_argument("--json", dest="json_out", action="store_true", help="Emit machine-readable JSON result.")

    p_remote = sub.add_parser(
        "remote",
        help="Start or manage remote terminal access over Cloudflare Tunnel (background by default).",
    )
    p_remote.add_argument(
        "remote_action",
        nargs="?",
        choices=["start", "status", "stop", "rotate", "sync", "logs"],
        default="start",
        help="Action: start (default), status, stop, rotate, sync, or logs.",
    )
    p_remote.add_argument("--fixed", action="store_true", help="Use a fixed Cloudflare Named Tunnel domain.")
    p_remote.add_argument("--token", default="", help="Cloudflare Named Tunnel token (implies --fixed).")
    p_remote.add_argument("--tunnel", default="", help="Local cloudflared Named Tunnel name (implies --fixed).")
    p_remote.add_argument("--no-tunnel", dest="no_tunnel", action="store_true", help="Run local 127.0.0.1 HTTP server only without Cloudflare Tunnel.")
    p_remote.add_argument("--url", default="", help="Fixed public origin URL (e.g. https://mcp.example.com).")
    p_remote.add_argument("--port", type=int, default=None, help="Local 127.0.0.1 HTTP port (default: random for quick, 18765 for fixed).")
    p_remote.add_argument("--save", action="store_true", help="Persist fixed tunnel settings to remote-config.json (0600).")
    p_remote.add_argument("--ttl", default=None, help="Auto-stop after duration (e.g. 30m, 2h).")
    p_remote.add_argument("--fg", "--foreground", dest="foreground", action="store_true", help="Run in the foreground instead of as a background daemon.")
    p_remote.add_argument("--no-copy", dest="no_copy", action="store_true", help="Do not copy URL to clipboard.")
    p_remote.add_argument("--sync", dest="sync", action="store_true", help="Auto-sync remote URL to Gemini Mac & Web without prompting.")
    p_remote.add_argument("--no-sync", dest="no_sync", action="store_true", help="Skip the Gemini auto-sync prompt.")
    p_remote.add_argument("--json", dest="json_out", action="store_true", help="Emit machine-readable JSON (for 'remote status').")

    p_pre = sub.add_parser(
        "preregister",
        help="Manage automatic MCP prefill & compaction re-attach list.",
    )
    p_pre.add_argument(
        "prereg_action",
        nargs="?",
        choices=["status", "add", "remove", "toggle", "mode", "skill"],
        default="status",
        help="Action: status, add <name>, remove <name>, toggle [name], mode [smart|always], or skill [on|off].",
    )
    p_pre.add_argument("target", nargs="*", help="Target MCP name, mode (smart|always), or skill toggle (on|off).")

    p_agent = sub.add_parser(
        "agent",
        help="Delegate background subagent tasks to Gemini Mac App with automatic cleanup.",
    )
    agent_sub = p_agent.add_subparsers(dest="agent_action")

    p_arun = agent_sub.add_parser("run", aliases=["spawn"], help="Spawn a new clean Gemini subagent conversation (async by default).")
    p_arun.add_argument("prompt", nargs="?", default="", help="Task prompt text (or use --prompt-file).")
    p_arun.add_argument("--prompt-file", dest="prompt_file", default=None, help="Read task prompt from a file.")
    p_arun.add_argument("--dir", default=None, help="Target workspace directory (default: current directory).")
    p_arun.add_argument("--dirs", action="append", default=None, help="Additional workspace directories to mount alongside --dir (repeatable or comma-separated).")
    p_arun.add_argument("--role", default="", help="Short role label (e.g. 'Code Reviewer').")
    p_arun.add_argument("--model", default=None, help="Optional Gemini model name (e.g. Neon, Hydrogen).")
    p_arun.add_argument("--mcps", default=None, help="Comma-separated MCP names to @-mention (always includes Gemini Shell Bridge).")
    p_arun.add_argument("--cleanup", default=None, help="Cleanup policy: auto, after_done, keep, or ttl:<dur> (default ttl:30m).")
    p_arun.add_argument("--timeout-min", dest="timeout_min", type=int, default=None, help="Hard timeout in minutes (default 15).")
    p_arun.add_argument("--wait", action="store_true", help="Block until the subagent finishes and print result.")
    p_arun.add_argument("--on-done", dest="on_done", default="", help="Optional shell command to run when the task finishes.")
    p_arun.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_asend = agent_sub.add_parser("send", help="Send a follow-up message to an existing uncleaned subagent.")
    p_asend.add_argument("task_id", help="Task ID returned by 'gsb agent run'.")
    p_asend.add_argument("message", nargs="?", default="", help="Follow-up message text (or use --prompt-file).")
    p_asend.add_argument("--prompt-file", dest="prompt_file", default=None, help="Read follow-up message from a file.")
    p_asend.add_argument("--timeout-min", dest="timeout_min", type=int, default=None, help="Timeout override in minutes.")
    p_asend.add_argument("--wait", action="store_true", help="Block until this turn finishes.")
    p_asend.add_argument("--on-done", dest="on_done", default="", help="Optional shell command to run on completion.")
    p_asend.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_astatus = agent_sub.add_parser("status", help="Inspect one subagent task or list tracked tasks.")
    p_astatus.add_argument("task_id", nargs="?", default=None, help="Optional task ID to inspect in detail.")
    p_astatus.add_argument("--all", action="store_true", help="Include already-cleaned tasks when listing.")
    p_astatus.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_aclose = agent_sub.add_parser("close", help="Stop (if running) and schedule/delete a subagent conversation.")
    p_aclose.add_argument("task_id", help="Task ID to close.")
    p_aclose.add_argument("--purge-files", dest="purge_files", action="store_true", help="Also remove ~/.gsb/tasks/<task_id>/.")
    p_aclose.add_argument("--force", action="store_true", help=argparse.SUPPRESS)
    p_aclose.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_aclean = agent_sub.add_parser("cleanup", help="Batch delete finished/expired temporary subagent conversations.")
    p_aclean.add_argument("--all-done", dest="all_done", action="store_true", help="Delete all finished tasks regardless of TTL.")
    p_aclean.add_argument("--older-than", dest="older_than", default=None, help="Delete finished tasks older than duration (e.g. 30m).")
    p_aclean.add_argument("--purge-files", dest="purge_files", action="store_true", help="Also remove on-disk task directories.")
    p_aclean.add_argument("--force", action="store_true", help=argparse.SUPPRESS)
    p_aclean.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_acfg = agent_sub.add_parser("config", help="View or update default gsb agent settings.")
    p_acfg.add_argument("--default-cleanup", dest="default_cleanup", default=None, help="Default policy: after_done, keep, or ttl:<dur>.")
    p_acfg.add_argument("--default-model", dest="default_model", default=None, help="Default Gemini model name (empty = keep current).")
    p_acfg.add_argument("--default-timeout-min", dest="default_timeout_min", type=int, default=None, help="Default timeout in minutes.")
    p_acfg.add_argument("--auto-gc", dest="auto_gc", choices=["on", "off"], default=None, help="Enable or disable 5-minute background GC.")
    p_acfg.add_argument("--disk-retention-days", dest="disk_retention_days", type=int, default=None, help="Days to retain on-disk task logs.")
    p_acfg.add_argument("--idle-seconds", dest="idle_seconds", type=int, default=None, help="Idle seconds before after_done auto-cleanup (0 disables idle/fullscreen/media gating).")
    p_acfg.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_amodels = agent_sub.add_parser("models", help="List cached Gemini models or scan live via AXMenuBar.")
    p_amodels.add_argument("--scan", action="store_true", help="Silently scan available models from Gemini Mac App and cache them.")
    p_amodels.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    agent_sub.add_parser("mcp", help="Run the stdio JSON-RPC MCP server ('gsb-agent').")

    p_asetup = agent_sub.add_parser("setup", help="Register (or remove) gsb-agent MCP & Skill across AI harnesses.")
    p_asetup.add_argument(
        "--client",
        dest="clients",
        action="append",
        choices=[
            "gemini_app", "claude", "codex", "antigravity", "opencode", "cursor",
            "zcode", "dsh", "codebuddy", "qwen_code", "kimi_code", "trae", "all",
        ],
        help="Target harness client(s); omit to auto-detect installed harnesses.",
    )
    p_asetup.add_argument("--remove", action="store_true", help="Remove gsb-agent MCP & Skill from target clients.")
    p_asetup.add_argument("--status", action="store_true", help="Inspect detected harnesses and registration status without modifying files.")
    p_asetup.add_argument("--snippet", action="store_true", help="Print universal stdio MCP JSON snippet for any unlisted harness.")
    p_asetup.add_argument("--json", dest="json_out", action="store_true", help="Emit JSON output.")

    p_amon = agent_sub.add_parser("_monitor", help=argparse.SUPPRESS)
    p_amon.add_argument("task_id")

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    cmd = args.command or "start"

    try:
        if cmd == "start":
            return cmd_start(
                dangerous=bool(getattr(args, "dangerous", False)),
                full_disk_access=bool(getattr(args, "full_disk_access", False)),
            )
        if cmd == "new":
            return cmd_new(
                dangerous=bool(getattr(args, "dangerous", False)),
                full_disk_access=bool(getattr(args, "full_disk_access", False)),
            )
        if cmd == "stop":
            return cmd_stop()
        if cmd == "status":
            return cmd_status(as_json=bool(getattr(args, "json_out", False)))
        if cmd == "doctor":
            return cmd_doctor()
        if cmd == "logs":
            return cmd_logs(args)
        if cmd == "panel":
            return cmd_panel()
        if cmd == "install-cli":
            return cmd_install_cli(
                target_dir=getattr(args, "cli_dir", None),
                as_json=bool(getattr(args, "json_out", False)),
            )
        if cmd == "uninstall-cli":
            return cmd_uninstall_cli(
                target_dir=getattr(args, "cli_dir", None),
                as_json=bool(getattr(args, "json_out", False)),
            )
        if cmd == "install":
            return cmd_install(
                rebuild=bool(getattr(args, "rebuild", False)),
                full_disk_access=bool(getattr(args, "full_disk_access", False)),
                skip_fda=bool(getattr(args, "skip_fda", False)),
                keep_approver=bool(getattr(args, "keep_approver", False)),
            )
        if cmd == "remote":
            return cmd_remote(args)
        if cmd == "preregister":
            return cmd_preregister(args)
        if cmd == "agent":
            return cmd_agent(args)
        if cmd == "uninstall":
            return cmd_uninstall()
    except Exception as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
