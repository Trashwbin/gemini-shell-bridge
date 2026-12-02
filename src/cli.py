#!/usr/bin/env python3
"""Unified CLI for gemini-shell-bridge.

Usage:
  ./gemini                                     Start Gemini with unsandboxed shell bridge (manual approval)
  ./gemini --dangerously-skip-permissions      Start Gemini in full-access auto-approve mode
  ./gemini stop                                Exit full-access mode (stops approver, keeps helper running)
  ./gemini status                              Show compact runtime status
  ./gemini doctor                              Verify socket, store, LaunchAgents, and TCC permissions
  ./gemini install [--rebuild]                 Install LaunchAgents & build GeminiShellBridge.app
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
        if "approver_trust=true" in line or "approver started trusted=true" in line:
            return True
        if "approver_trust=false" in line or "approver started trusted=false" in line:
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
    """Verify real Accessibility permission under launchd (avoids terminal TCC inheritance)."""
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    config.rotate_log(config.APPROVER_LOG)
    offset = config.APPROVER_LOG.stat().st_size if config.APPROVER_LOG.exists() else 0

    restart_agent(config.APPROVER_LABEL, config.APPROVER_PLIST)
    trusted, offset = wait_for_log_trust(offset, timeout=4.0)
    if trusted is True:
        return True

    print("error: --dangerously-skip-permissions requires Accessibility permission.", file=sys.stderr)
    print("  1. System Settings -> Privacy & Security -> Accessibility", file=sys.stderr)
    print(f"  2. Enable '{config.APP_BUNDLE_NAME}' in the list (or click '+' to add {config.APP_BUNDLE})", file=sys.stderr)
    print(
        "  note: if GeminiShellBridge is already listed & ON, it is a stale build — select it, click '-', then re-run.",
        file=sys.stderr,
    )
    # Register GeminiShellBridge.app into System Settings -> Accessibility once via LaunchServices.
    run(["open", "-n", "-a", str(config.APP_BUNDLE), "--args", "prompt"])
    run(["open", AX_PREF_URL])

    if not sys.stdin.isatty():
        bootout_agent(config.APPROVER_LABEL)
        print("  refusing to enter full-access mode without Accessibility permission.", file=sys.stderr)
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
        "error: Accessibility permission still not granted; refusing to enter full-access mode.",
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


def render_template(template_name: str, dest: Path) -> None:
    from xml.sax.saxutils import escape as xml_escape

    tpl = (config.REPO_DIR / "templates" / template_name).read_text(encoding="utf-8")
    rendered = (
        tpl.replace("__REPO__", xml_escape(str(config.REPO_DIR)))
        .replace("__HOME__", xml_escape(str(Path.home())))
        .replace("__APP_BIN__", xml_escape(str(config.APP_BIN)))
        .replace("__HELPER_LOG__", xml_escape(str(config.HELPER_LOG)))
        .replace("__APPROVER_LOG__", xml_escape(str(config.APPROVER_LOG)))
    )
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(rendered, encoding="utf-8")


LSREGISTER = (
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
    "LaunchServices.framework/Support/lsregister"
)


def cmd_install(rebuild: bool = False) -> int:
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    config.LAUNCH_AGENTS_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(config.BRIDGE_ENTRYPOINT, 0o755)

    # Stop running agents BEFORE replacing GeminiShellBridge.app to avoid stale TCC / Mach-O handles.
    bootout_agent(config.APPROVER_LABEL)
    bootout_agent(config.HELPER_LABEL)

    # Build GeminiShellBridge.app only if missing or --rebuild explicitly requested (preserves TCC grants)
    if rebuild or not config.APP_BIN.exists():
        build_cmd = [str(config.APP_BUILD_SCRIPT)]
        if rebuild:
            build_cmd.append("--compile")
        res = run(build_cmd)
        if res.returncode != 0:
            print(f"error: app build failed:\n{res.stderr}", file=sys.stderr)
            return 1
        run([LSREGISTER, "-f", str(config.APP_BUNDLE)])
        print(f"app      : built ({config.APP_BUNDLE})")
        if rebuild:
            run(["tccutil", "reset", "Accessibility", config.APP_BUNDLE_ID])
            print("           cleared stale Accessibility entry; re-grant when running --dangerously-skip-permissions")
    else:
        print(f"app      : reused existing bundle ({config.APP_BUNDLE})")

    render_template(f"{config.HELPER_LABEL}.plist", config.HELPER_PLIST)
    render_template(f"{config.APPROVER_LABEL}.plist", config.APPROVER_PLIST)

    bootstrap_agent(config.HELPER_LABEL, config.HELPER_PLIST)
    print(f"helper   : installed & running ({config.HELPER_LABEL})")
    print(f"approver : installed on-demand ({config.APPROVER_LABEL})")
    print("\nNext:")
    print("  ./gemini                                  # safe mode (manual tool approval)")
    print("  ./gemini --dangerously-skip-permissions   # full-access mode (auto-approve all MCP tools)")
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
    print(f"{config.APP_NAME} ({'FULL-ACCESS auto-approve' if dangerous else 'safe manual-approve'})")
    if not config.HELPER_PLIST.exists():
        print("error: not installed. Run ./gemini install first.", file=sys.stderr)
        return 1

    if dangerous:
        if not config.APP_BIN.exists():
            print(f"error: {config.APP_BUNDLE_NAME} missing. Run ./gemini install.", file=sys.stderr)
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
        if not config.APP_BIN.exists()
        else (
            "trusted (launchd)"
            if trusted is True
            else ("untrusted (launchd)" if trusted is False else "unknown (not yet launched)")
        )
    )

    print(f"repo      : {config.REPO_DIR}")
    print(f"app       : {config.APP_BUNDLE if config.APP_BIN.exists() else 'not built'}")
    print(f"helper    : {'running' if helper_ok else 'stopped'}")
    print(f"socket    : {'present' if sock_ok else 'missing'}")
    print(f"approver  : {'ACTIVE (full-access mode)' if approver_ok else 'off (safe mode)'}")
    print(f"ax trust  : {trust_text}")
    if reg:
        print(f"connector : {reg['name']} ({reg['id']}) -> {reg['command']}")
        print(f"full acc  : {reg['full_access']} (ops={reg['ops_bytes']}B)")
    else:
        print("connector : not registered")
    return 0


def cmd_doctor() -> int:
    issues = 0
    print(f"{config.APP_NAME} doctor")

    def check(label: str, ok: bool, detail: str) -> None:
        nonlocal issues
        mark = "OK  " if ok else "FAIL"
        if not ok:
            issues += 1
        print(f"  [{mark}] {label}: {detail}")

    check("entrypoint", os.access(config.BRIDGE_ENTRYPOINT, os.X_OK), str(config.BRIDGE_ENTRYPOINT))
    check("companion app", config.APP_BIN.exists(), str(config.APP_BUNDLE))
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
    trusted = latest_approver_log_trust()
    check(
        "accessibility",
        trusted is True,
        f"granted to {config.APP_BUNDLE_NAME} (verified via launchd)"
        if trusted is True
        else f"not yet verified under launchd for {config.APP_BUNDLE} (only required for --dangerously-skip-permissions)",
    )
    return 0 if issues == 0 else 1


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="./gemini",
        description="Launch Gemini Mac App with an unsandboxed local shell MCP bridge.",
    )
    p.add_argument(
        "--dangerously-skip-permissions",
        "--dangerous",
        dest="dangerous",
        action="store_true",
        help="Enable full-access mode (auto-approve all Gemini MCP tool consent dialogs).",
    )
    sub = p.add_subparsers(dest="command")

    p_start = sub.add_parser("start", help="Ensure bridge is running, register MCP, and launch Gemini.")
    p_start.add_argument(
        "--dangerously-skip-permissions",
        "--dangerous",
        dest="dangerous",
        action="store_true",
        help="Enable full-access mode (auto-approve all Gemini MCP tool consent dialogs).",
    )

    p_install = sub.add_parser("install", help=f"Install LaunchAgents and build {config.APP_BUNDLE_NAME}.")
    p_install.add_argument("--rebuild", action="store_true", help=f"Force rebuild {config.APP_BUNDLE_NAME}.")

    sub.add_parser("uninstall", help="Unload LaunchAgents, remove connector and socket.")
    sub.add_parser("stop", help="Stop the auto-approver (exit full-access mode).")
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
