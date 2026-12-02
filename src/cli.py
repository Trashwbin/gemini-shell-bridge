#!/usr/bin/env python3
"""Unified CLI for gemini-mcp-kit.

Usage:
  ./gemini                                     Start Gemini with sandbox-free bridge (manual approval)
  ./gemini --dangerously-skip-permissions      Start Gemini + auto-approver (dangerous mode)
  ./gemini stop                                Stop auto-approver (keeps bridge helper running)
  ./gemini status                              Show compact runtime status
  ./gemini doctor                              Verify socket, store, LaunchAgents, and TCC permissions
  ./gemini install [--rebuild]                 Install LaunchAgents & build GeminiApprover.app
  ./gemini uninstall                           Unload LaunchAgents, remove connector & socket
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config, registrar  # noqa: E402

AX_PREF_URL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"


def uid() -> int:
    return os.getuid()


def run(cmd: list[str], check: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, check=check)


def agent_running(label: str) -> bool:
    return run(["launchctl", "print", f"gui/{uid()}/{label}"]).returncode == 0


def bootstrap_agent(label: str, plist_path: Path) -> None:
    if not plist_path.exists():
        raise RuntimeError(f"{label} plist missing ({plist_path}); run ./gemini install first.")
    if agent_running(label):
        return
    res = run(["launchctl", "bootstrap", f"gui/{uid()}", str(plist_path)])
    if res.returncode != 0 and not agent_running(label):
        raise RuntimeError(f"failed to start {label}: {res.stderr.strip() or res.stdout.strip()}")
    time.sleep(0.4)
    if not agent_running(label):
        raise RuntimeError(f"{label} failed to stay running")


def bootout_agent(label: str) -> None:
    run(["launchctl", "bootout", f"gui/{uid()}/{label}"])


def restart_agent(label: str, plist_path: Path) -> None:
    if not plist_path.exists():
        raise RuntimeError(f"{label} plist missing ({plist_path}); run ./gemini install first.")
    if agent_running(label):
        res = run(["launchctl", "kickstart", "-k", f"gui/{uid()}/{label}"])
        if res.returncode != 0:
            bootout_agent(label)
            bootstrap_agent(label, plist_path)
            return
        time.sleep(0.4)
        if not agent_running(label):
            raise RuntimeError(f"{label} failed to stay running after restart")
    else:
        bootstrap_agent(label, plist_path)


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
        if "approver_trust=true" in line or "GeminiApprover started trusted=true" in line:
            return True
        if "approver_trust=false" in line or "GeminiApprover started trusted=false" in line:
            return False
    return None


def wait_for_log_trust(offset: int, timeout: float) -> tuple[bool | None, int]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        chunk, offset = read_log_tail(config.APPROVER_LOG, offset)
        if "approver_trust=true" in chunk:
            return True, offset
        if "approver_trust=false" in chunk:
            return False, offset
        time.sleep(0.15)
    return None, offset


def require_approver_accessibility(wait_seconds: int = 120) -> bool:
    """Verify real Accessibility permission under launchd (avoids terminal TCC inheritance).

    Starts/restarts the LaunchAgent so macOS evaluates GeminiApprover.app's own TCC grant,
    never the caller terminal's grant. Refuses to proceed unless trusted=true is observed.
    """
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    offset = config.APPROVER_LOG.stat().st_size if config.APPROVER_LOG.exists() else 0

    restart_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
    trusted, offset = wait_for_log_trust(offset, timeout=4.0)
    if trusted is True:
        return True

    print("error: --dangerously-skip-permissions requires Accessibility permission.", file=sys.stderr)
    print("  1. System Settings -> Privacy & Security -> Accessibility", file=sys.stderr)
    print(f"  2. Add & enable: {config.APPROVER_APP}", file=sys.stderr)
    print(
        "  note: if GeminiApprover is already listed & ON, it is a stale build — select it, click '-', then add it again.",
        file=sys.stderr,
    )
    run(["open", AX_PREF_URL])
    run(["open", "-R", str(config.APPROVER_APP)])

    if not sys.stdin.isatty():
        bootout_agent(config.APPROVER_LABEL)
        print("  refusing to enter dangerous mode without Accessibility permission.", file=sys.stderr)
        return False

    print(
        f"  waiting for Accessibility permission (checking every 2s, up to {wait_seconds}s, Ctrl+C to cancel)...",
        flush=True,
    )
    deadline = time.monotonic() + wait_seconds
    try:
        while time.monotonic() < deadline:
            time.sleep(2.0)
            offset = config.APPROVER_LOG.stat().st_size if config.APPROVER_LOG.exists() else 0
            restart_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
            trusted, offset = wait_for_log_trust(offset, timeout=3.0)
            if trusted is True:
                print("  accessibility : granted")
                return True
    except KeyboardInterrupt:
        print("", file=sys.stderr)

    bootout_agent(config.APPROVER_LABEL)
    print(
        "error: Accessibility permission still not granted; refusing to enter dangerous mode.",
        file=sys.stderr,
    )
    return False


def quit_gemini() -> None:
    if not registrar.gemini_running():
        return
    print("  stopping Gemini...")
    run(["pkill", "-TERM", "-f", config.GEMINI_PROC_PATTERN])
    for _ in range(20):
        if not registrar.gemini_running():
            return
        time.sleep(0.25)
    run(["pkill", "-KILL", "-f", config.GEMINI_PROC_PATTERN])
    time.sleep(0.5)


def ping_helper() -> dict | None:
    if not config.SOCKET_PATH.exists():
        return None
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2.0)
    try:
        s.connect(str(config.SOCKET_PATH))
        s.sendall(b'{"id":"ping","op":"info"}\n')
        data = s.recv(65536)
        return json.loads(data.split(b"\n", 1)[0]) if data else None
    except Exception:
        return None
    finally:
        s.close()


def check_approver_trust() -> bool | None:
    if not config.APPROVER_BIN.exists():
        return None
    res = run([str(config.APPROVER_BIN), "--check"])
    return res.returncode == 0


def render_template(template_name: str, dest: Path) -> None:
    tpl = (config.REPO_DIR / "templates" / template_name).read_text(encoding="utf-8")
    rendered = (
        tpl.replace("__REPO__", str(config.REPO_DIR))
        .replace("__HOME__", str(Path.home()))
        .replace("__APPROVER_BIN__", str(config.APPROVER_BIN))
        .replace("__HELPER_LOG__", str(config.HELPER_LOG))
        .replace("__APPROVER_LOG__", str(config.APPROVER_LOG))
    )
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(rendered, encoding="utf-8")


def cmd_install(rebuild: bool = False) -> int:
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    config.LAUNCH_AGENTS_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(config.BRIDGE_ENTRYPOINT, 0o755)

    # Build GeminiApprover.app only if missing or --rebuild explicitly requested (preserves TCC grant)
    if rebuild or not config.APPROVER_BIN.exists():
        res = run([str(config.APPROVER_BUILD_SCRIPT)])
        if res.returncode != 0:
            print(f"error: approver build failed:\n{res.stderr}", file=sys.stderr)
            return 1
        print(f"approver : built ({config.APPROVER_APP})")
        if rebuild:
            run(["tccutil", "reset", "Accessibility", config.APPROVER_LABEL])
            print("           cleared stale Accessibility entry; re-grant when running --dangerously-skip-permissions")
    else:
        print(f"approver : reused existing bundle ({config.APPROVER_APP})")

    render_template(f"{config.HELPER_LABEL}.plist", config.HELPER_PLIST)
    render_template(f"{config.APPROVER_LABEL}.plist", config.APPROVER_PLIST)

    bootout_agent(config.APPROVER_LABEL)
    bootout_agent(config.HELPER_LABEL)
    bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
    print(f"helper   : installed & running ({config.HELPER_LABEL})")
    print(f"approver : installed on-demand ({config.APPROVER_LABEL})")
    print("\nNext:")
    print("  ./gemini                                  # normal mode (manual tool approval)")
    print("  ./gemini --dangerously-skip-permissions   # auto-approve mode")
    return 0


def cmd_uninstall() -> int:
    bootout_agent(config.APPROVER_LABEL)
    bootout_agent(config.HELPER_LABEL)
    for p in (config.HELPER_PLIST, config.APPROVER_PLIST, config.SOCKET_PATH):
        if p.exists():
            p.unlink()
    quit_gemini()
    try:
        removed = registrar.unregister(force=True)
        print(f"store    : {'removed' if removed else 'not present'}")
    except Exception as e:
        print(f"store    : skipped ({e})")
    print("agents   : unloaded & removed")
    print("done")
    return 0


def cmd_start(dangerous: bool = False) -> int:
    print(f"{config.APP_NAME} ({'DANGEROUS auto-approve' if dangerous else 'safe manual-approve'})")
    if not config.HELPER_PLIST.exists():
        print("error: not installed. Run ./gemini install first.", file=sys.stderr)
        return 1

    if dangerous:
        if not config.APPROVER_BIN.exists():
            print("error: GeminiApprover.app missing. Run ./gemini install.", file=sys.stderr)
            return 1
        if not require_approver_accessibility():
            return 1

    bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
    print(f"  helper   : running ({config.SOCKET_PATH})")

    if dangerous:
        print(f"  approver : ACTIVE ({config.APPROVER_LABEL})")
    else:
        if agent_running(config.APPROVER_LABEL):
            bootout_agent(config.APPROVER_LABEL)
            print("  approver : stopped (safe mode)")
        else:
            print("  approver : off")

    quit_gemini()
    res = registrar.register(force=True)
    print(f"  mcp      : {res['name']} ({res['action']}, full access)")

    run(["open", "-a", "Gemini"])
    print("  gemini   : launched")
    return 0


def cmd_stop() -> int:
    if agent_running(config.APPROVER_LABEL):
        bootout_agent(config.APPROVER_LABEL)
        print("approver : stopped")
    else:
        print("approver : already stopped")
    return 0


def cmd_status() -> int:
    reg = registrar.inspect_registration()
    helper_ok = agent_running(config.HELPER_LABEL)
    approver_ok = agent_running(config.APPROVER_LABEL)
    sock_ok = config.SOCKET_PATH.exists()
    trusted = latest_approver_log_trust()
    trust_text = (
        "not built"
        if not config.APPROVER_BIN.exists()
        else ("trusted (launchd)" if trusted is True else ("untrusted (launchd)" if trusted is False else "unknown (not yet launched)"))
    )

    print(f"repo      : {config.REPO_DIR}")
    print(f"helper    : {'running' if helper_ok else 'stopped'}")
    print(f"socket    : {'present' if sock_ok else 'missing'}")
    print(f"approver  : {'ACTIVE (dangerous mode)' if approver_ok else 'off (safe mode)'}")
    print(f"ax trust  : {trust_text}")
    if reg:
        print(f"connector : {reg['name']} ({reg['id']}) -> {reg['command']}")
        print(f"full acc  : {reg['full_access']} (ops={reg['ops_bytes']}B)")
    else:
        print("connector : not registered")
    return 0


def cmd_doctor() -> int:
    issues = 0
    print("gemini-mcp-kit doctor")

    def check(label: str, ok: bool, detail: str) -> None:
        nonlocal issues
        mark = "OK  " if ok else "FAIL"
        if not ok:
            issues += 1
        print(f"  [{mark}] {label}: {detail}")

    check("entrypoint", os.access(config.BRIDGE_ENTRYPOINT, os.X_OK), str(config.BRIDGE_ENTRYPOINT))
    check("helper agent", agent_running(config.HELPER_LABEL), config.HELPER_LABEL)
    ping = ping_helper()
    check(
        "helper socket",
        bool(ping and ping.get("ok")),
        f"sandboxed={ping['info']['sandboxed']}" if ping and ping.get("ok") else f"unreachable ({config.SOCKET_PATH})",
    )
    check("gemini store", config.GEMINI_STORE.exists(), str(config.GEMINI_STORE))
    reg = registrar.inspect_registration()
    check(
        "connector",
        bool(reg and reg["full_access"] and reg["command"] == str(config.BRIDGE_ENTRYPOINT)),
        f"{reg['name']} full_access={reg['full_access']}" if reg else "not registered",
    )
    check("approver app", config.APPROVER_BIN.exists(), str(config.APPROVER_APP))
    trusted = latest_approver_log_trust()
    check(
        "accessibility",
        trusted is True,
        "granted to GeminiApprover.app (verified via launchd)"
        if trusted is True
        else f"not yet verified under launchd for {config.APPROVER_APP} (only required for --dangerously-skip-permissions)",
    )
    return 0 if issues == 0 else 1


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="./gemini",
        description="Launch Gemini Mac App with an unsandboxed local MCP bridge.",
    )
    p.add_argument(
        "--dangerously-skip-permissions",
        "--dangerous",
        dest="dangerous",
        action="store_true",
        help="Enable auto-approver for Gemini tool consent dialogs (Claude Code style).",
    )
    sub = p.add_subparsers(dest="command")

    p_start = sub.add_parser("start", help="Ensure bridge is running, register MCP, and launch Gemini.")
    p_start.add_argument(
        "--dangerously-skip-permissions",
        "--dangerous",
        dest="dangerous",
        action="store_true",
        help="Enable auto-approver for Gemini tool consent dialogs.",
    )

    p_install = sub.add_parser("install", help="Install LaunchAgents and build GeminiApprover.app.")
    p_install.add_argument("--rebuild", action="store_true", help="Force rebuild GeminiApprover.app.")

    sub.add_parser("uninstall", help="Unload LaunchAgents, remove connector and socket.")
    sub.add_parser("stop", help="Stop the auto-approver (exit dangerous mode).")
    sub.add_parser("status", help="Show current runtime status.")
    sub.add_parser("doctor", help="Run full environment and connectivity checks.")
    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    cmd = args.command or "start"

    try:
        if cmd == "start":
            return cmd_start(dangerous=bool(getattr(args, "dangerous", False)))
        if cmd == "stop":
            return cmd_stop()
        if cmd == "status":
            return cmd_status()
        if cmd == "doctor":
            return cmd_doctor()
        if cmd == "install":
            return cmd_install(rebuild=bool(getattr(args, "rebuild", False)))
        if cmd == "uninstall":
            return cmd_uninstall()
    except Exception as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
