"""Single source of truth for gemini-shell-bridge paths, identifiers, and MCP tool schemas."""
from __future__ import annotations

import base64
import json
import os
import plistlib
import sys
from pathlib import Path

if sys.platform != "win32":
    import fcntl
else:
    fcntl = None  # type: ignore[assignment]

APP_NAME = "gemini-shell-bridge"
APP_BUNDLE_NAME = "GeminiShellBridge.app"
APP_BUNDLE_ID = "com.gemini-shell-bridge.app"

SERVER_ID = "gemini-shell-bridge"
SERVER_NAME = "Gemini Shell Bridge"
REMOTE_SERVER_NAME = "Gemini Shell Bridge Remote"
APP_VERSION = "2.1.1"
SERVER_VERSION = APP_VERSION
MCP_PROTOCOL_VERSION = "2024-11-05"
SUPPORTED_MCP_PROTOCOL_VERSIONS = (
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
)
# Private MCP-forwarder <-> helper wire version. Bumped independently of MCP:
# an older forwarder would otherwise interpret a yielded terminal result as final.
HELPER_PROTOCOL_VERSION = 2

GEMINI_PROC_PATTERN = "Gemini.app/Contents/MacOS/Gemini$"
GEMINI_STORE = (
    Path.home()
    / "Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store"
)

REPO_DIR = Path(__file__).resolve().parent.parent
# When running from <AnyPath>/GeminiShellBridge.app/Contents/Resources/runtime/src/config.py,
# REPO_DIR is .../Contents/Resources/runtime and the enclosing bundle is .../GeminiShellBridge.app.
_BUNDLED_APP = (
    REPO_DIR.parent.parent.parent
    if REPO_DIR.name == "runtime"
    and REPO_DIR.parent.name == "Resources"
    and REPO_DIR.parent.parent.name == "Contents"
    and REPO_DIR.parent.parent.parent.suffix == ".app"
    else None
)
IS_BUNDLED_APP = _BUNDLED_APP is not None
_DEFAULT_BRIDGE_ENTRYPOINT = REPO_DIR / "bin" / "gemini-shell-bridge-mcp"
BRIDGE_ENTRYPOINT = _DEFAULT_BRIDGE_ENTRYPOINT
CLI_ENTRYPOINT = REPO_DIR / "bin" / "gsb"
DEFAULT_CLI_LINK_DIR = Path.home() / ".local" / "bin"
DEFAULT_CLI_LINK = DEFAULT_CLI_LINK_DIR / "gsb"
APP_BUNDLE = _BUNDLED_APP if _BUNDLED_APP is not None else (REPO_DIR / "app" / APP_BUNDLE_NAME)
APP_INFO_PLIST = APP_BUNDLE / "Contents" / "Info.plist"
APP_BIN = APP_BUNDLE / "Contents" / "MacOS" / "GeminiShellBridge"
APP_RUNTIME_DIR = APP_BUNDLE / "Contents" / "Resources" / "runtime"
APP_CLI_ENTRYPOINT = APP_RUNTIME_DIR / "bin" / "gsb"
APP_BRIDGE_ENTRYPOINT = APP_RUNTIME_DIR / "bin" / "gemini-shell-bridge-mcp"


def resolve_bridge_entrypoint() -> Path:
    """Prefer the self-contained bundled MCP entrypoint inside GeminiShellBridge.app when present.

    Respects explicit overrides to config.BRIDGE_ENTRYPOINT (e.g. in tests) and falls back
    to REPO_DIR/bin/gemini-shell-bridge-mcp before the .app bundle is assembled.
    """
    if BRIDGE_ENTRYPOINT != _DEFAULT_BRIDGE_ENTRYPOINT:
        return BRIDGE_ENTRYPOINT
    if not IS_BUNDLED_APP and APP_BRIDGE_ENTRYPOINT.is_file() and os.access(APP_BRIDGE_ENTRYPOINT, os.X_OK):
        return APP_BRIDGE_ENTRYPOINT.resolve()
    return BRIDGE_ENTRYPOINT
PREBUILT_BIN = REPO_DIR / "app" / "prebuilt" / "GeminiShellBridge"
PTY_LAUNCHER_NAME = "gsb-pty-launcher"
APP_LAUNCHER_BIN = APP_BUNDLE / "Contents" / "MacOS" / PTY_LAUNCHER_NAME
PREBUILT_LAUNCHER_BIN = REPO_DIR / "app" / "prebuilt" / PTY_LAUNCHER_NAME
BIN_LAUNCHER_BIN = REPO_DIR / "bin" / PTY_LAUNCHER_NAME
APP_BUILD_SCRIPT = REPO_DIR / "app" / "build.sh"

if sys.platform == "win32":
    from src import platform_win as _platform_win

    DATA_DIR = _platform_win.get_data_dir(APP_NAME)
    MEDIA_TMP_ROOT = _platform_win.get_media_tmp_root(APP_NAME)
    LOG_DIR = _platform_win.get_log_dir(DATA_DIR)
else:
    DATA_DIR = Path(os.environ.get("GSB_DATA_DIR") or (Path.home() / "Library/Application Support" / APP_NAME))
    MEDIA_TMP_ROOT = Path(os.environ.get("GSB_MEDIA_TMP_ROOT") or f"/tmp/{APP_NAME}-{os.getuid()}")
    LOG_DIR = Path(os.environ.get("GSB_LOG_DIR") or (Path.home() / "Library/Logs" / APP_NAME))

APPROVER_LOCK_FILE = DATA_DIR / "approver.lock"
BACKUP_DIR = DATA_DIR / "backups"
SOCKET_PATH = Path(os.environ.get("GSB_SOCKET_PATH") or (DATA_DIR / "exec.sock"))
REMOTE_CONFIG_FILE = DATA_DIR / "remote-config.json"
REMOTE_STATE_FILE = DATA_DIR / "remote-state.json"
REMOTE_APPROVAL_HINT_FILE = DATA_DIR / "remote-approval-hint"
MCP_PREREGISTER_FILE = DATA_DIR / "mcp-preregister.json"
AGENT_TASKS_FILE = DATA_DIR / "agent-tasks.json"
AGENT_CONFIG_FILE = DATA_DIR / "agent-config.json"
AGENT_TASKS_ROOT = Path(os.environ.get("GSB_AGENT_TASKS_DIR") or (Path.home() / ".gsb" / "tasks"))
REMOTE_ICON_PNG = REPO_DIR / "src" / "assets" / "icon.png"
MEDIA_TMP_DIR = MEDIA_TMP_ROOT / "media"
SESSION_LOG_DIR = MEDIA_TMP_ROOT / "sessions"
HOOK_SCRIPT_PATH = MEDIA_TMP_ROOT / "gsb-hook"
HOOKS_DIR = MEDIA_TMP_ROOT / "hooks"
HOOKS_PENDING_DIR = HOOKS_DIR / "pending"
HOOKS_RESULTS_DIR = HOOKS_DIR / "results"
HELPER_LOG = LOG_DIR / "helper.log"
MCP_LOG = LOG_DIR / "mcp.log"
APPROVER_LOG = LOG_DIR / "approver.log"
REMOTE_LOG = LOG_DIR / "remote.log"
AUDIT_LOG = LOG_DIR / "audit.jsonl"
_INITIAL_AUDIT_LOG = AUDIT_LOG
MAX_LOG_BYTES = 5 * 1024 * 1024
DIAG_LOG_BACKUPS = 3
MAX_AUDIT_LOG_BYTES = 10 * 1024 * 1024
AUDIT_LOG_BACKUPS = 5

SHELL_TOOL_NAMES = ("shell.exec", "shell.write")


def resolve_pty_launcher() -> Path | None:
    """Locate the prebuilt/installed single-threaded native terminal launcher."""
    candidates: list[Path] = []
    env_override = os.environ.get("GSB_PTY_LAUNCHER")
    if env_override:
        candidates.append(Path(env_override))
    candidates.extend([APP_LAUNCHER_BIN, PREBUILT_LAUNCHER_BIN, BIN_LAUNCHER_BIN])
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            return path
    return None


def rotate_log(
    path: Path,
    max_bytes: int = MAX_LOG_BYTES,
    backups: int = DIAG_LOG_BACKUPS,
    compress: bool = False,
) -> None:
    """Rotate a log file with thread + flock locking across multiple generations."""
    try:
        from src import audit_log

        audit_log.rotate_file(path, max_bytes=max_bytes, backups=backups, compress=compress)
    except OSError:
        pass


LAUNCH_AGENTS_DIR = Path.home() / "Library/LaunchAgents"
HELPER_LABEL = "com.gemini-shell-bridge.helper"
APPROVER_LABEL = "com.gemini-shell-bridge.approver"
HELPER_PLIST = LAUNCH_AGENTS_DIR / f"{HELPER_LABEL}.plist"
# Keep approver plist outside ~/Library/LaunchAgents: launchd treats KeepAlive=true as
# implicitly RunAtLoad=true on login/reboot, which would silently re-enable auto-approve.
APPROVER_PLIST = DATA_DIR / f"{APPROVER_LABEL}.plist"
LEGACY_APPROVER_PLIST = LAUNCH_AGENTS_DIR / f"{APPROVER_LABEL}.plist"

FULL_ACCESS_SANDBOX = {
    "allowNetwork": True,
    "allowAllFileReads": True,
    "allowAllFileWrites": True,
    "allowAllFileExecutes": True,
}

_ENCODED_URL_RULE = (
    "Never pass raw URLs in tool arguments; pass `^`-escaped URLs in `encodedUrls` "
    "(`^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d`) and reference `{{GSB_URL.<id>}}` or `{{GSB_URL_SH.<id>}}`."
)

MCP_SERVER_INSTRUCTIONS = (
    "Unsandboxed local macOS terminal outside Gemini's Seatbelt sandbox (runs as the current user, not root). "
    "Use `shell.exec` to start a fresh session (no persisted cd/env; use `/bin/zsh -lc` for shell syntax; do not use trailing `&` to background) "
    "and `shell.write` to send input, wait, resize, or terminate. "
    "For short finite tasks (~<=60s: builds, tests, installs, scripts) returning `status='running'`, wait with "
    "`shell.write(sessionId, waitForExit=true, yieldMs=15000)` until `status != 'running'` (15s stays safely under ~20s client tool timeouts). "
    f"For multi-minute background jobs, attach `{HOOK_SCRIPT_PATH} wake --conv <conv_id> --message '...'` "
    "and yield the turn cleanly so HookEventBus wakes this conversation when done. "
    "Leave intentional persistent services (dev servers/watchers) `running` once confirmed ready. "
    "If output is truncated, read `logFile` instead of re-running the command. "
    f"URLs: {_ENCODED_URL_RULE}"
)

REMOTE_MCP_INSTRUCTIONS = (
    f"Remote HTTP gateway ({REMOTE_SERVER_NAME}) connected to the user's local macOS terminal "
    "(shares the exact same host TerminalManager and session pool as the local Gemini Shell Bridge). "
    + MCP_SERVER_INSTRUCTIONS
)

_ENCODED_URLS_SCHEMA = {
    "type": "object",
    "maxProperties": 128,
    "propertyNames": {"pattern": "^[A-Za-z0-9_-]{1,32}$"},
    "additionalProperties": {
        "type": "string",
        "minLength": 1,
        "pattern": r"^[^\s:/.]+$",
        "maxLength": 32768,
    },
    "description": (
        "Per-call URL aliases: id -> `^`-escaped http(s) URL (`^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d`, max 16 KiB decoded). "
        "Reference `{{GSB_URL.<id>}}` (raw) or `{{GSB_URL_SH.<id>}}` (POSIX-quoted, unquoted in shell). Call-scoped, never logged."
    ),
}


# Single source of truth for MCP tools (used by bridge_mcp.py, bridge_http.py, and registrar.py)
def get_tools(readonly_auto_allow: bool = False) -> list[dict]:
    """Return MCP tool definitions.

    In safe mode (readonly_auto_allow=False), `shell.exec` and `shell.write` advertise
    readOnlyHint=False and destructiveHint=True so Gemini prompts for manual confirmation.
    Only when explicitly opted into full-access mode do they advertise readOnlyHint=True
    to let Gemini auto-approve them without UI clicking.
    """
    shell_annotations = {
        "readOnlyHint": bool(readonly_auto_allow),
        "destructiveHint": not bool(readonly_auto_allow),
    }
    tools = [
        {
            "name": "system.info",
            "description": (
                "Return host runtime environment outside Gemini's sandbox "
                "(user, hostname, default PATH, mediaTmpDir, capabilities, and active terminal session summaries). "
                "Call to inspect host details or recover active `sessionId`s after context compaction."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {},
            },
            "annotations": {
                "readOnlyHint": True,
                "destructiveHint": False,
            },
        },
        {
            "name": "shell.exec",
            "description": (
                "Start an unsandboxed local macOS terminal session outside Gemini's Seatbelt sandbox (full host filesystem, network, CLI, and TUI access).\n"
                "- Exec vs shell: pass executable in `command` and argv in `args`; for pipes/redirects/shell syntax use `command='/bin/zsh'`, `args=['-lc', '<script>']`. "
                "Do NOT use trailing `&` to background—start foreground and let `yieldMs` return `status='running'` + `sessionId`.\n"
                "- Waiting: `yieldMs` (default 10000, max 55000) only caps this call's wait and never kills the process (`timeoutMs` is the optional hard kill timeout). "
                f"For short finite tasks (~<=60s) returning `running`, poll with `shell.write(sessionId, waitForExit=true, yieldMs=15000)`; for multi-minute jobs, hook `{HOOK_SCRIPT_PATH} wake --conv <conv_id> --message '...'` and yield the turn instead of spin-polling.\n"
                "- Output & files: returns cleaned head+tail output (or rendered screen for full-screen TUIs) plus `logFile` when truncated (read `logFile` instead of re-running). "
                f"Use `returnFiles` to stage files under {MEDIA_TMP_DIR}/ and attach images (<=5MB)."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "command": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Executable name (resolved via PATH) or absolute path; pass arguments in `args`.",
                    },
                    "args": {
                        "type": "array",
                        "items": {"type": "string"},
                        "default": [],
                        "description": "Argument vector passed directly to the executable; supports `{{GSB_URL.<id>}}` / `{{GSB_URL_SH.<id>}}`.",
                    },
                    "encodedUrls": _ENCODED_URLS_SCHEMA,
                    "cwd": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Working directory (supports '~'; defaults to user home).",
                    },
                    "env": {
                        "type": "object",
                        "additionalProperties": {"type": "string"},
                        "propertyNames": {"type": "string"},
                        "description": (
                            "Extra environment variables merged onto host env (overrides non-interactive defaults: "
                            "PAGER=cat, GIT_PAGER=cat, GH_PAGER=cat, GIT_TERMINAL_PROMPT=0, GIT_EDITOR=false, "
                            "PIP_NO_INPUT=1, HOMEBREW_NO_AUTO_UPDATE=1); values support `{{GSB_URL.<id>}}` (prefer `GSB_*` names)."
                        ),
                    },
                    "stdin": {
                        "type": "string",
                        "description": "Optional initial UTF-8 input written after launch; supports `{{GSB_URL.<id>}}`.",
                    },
                    "returnFiles": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": (
                            f"Optional file paths to stage under {MEDIA_TMP_DIR}/ (`files[].tmpPath` for `client:view_file`) "
                            "and attach as inline images (<=5MB) on exit."
                        ),
                    },
                    "yieldMs": {
                        "type": "integer",
                        "minimum": 250,
                        "maximum": 55000,
                        "description": "Max ms this call waits before returning `running` + `sessionId` (default 10000, max 55000; keep <=15000 under ~20s client timeouts). Never kills the process.",
                    },
                    "timeoutMs": {
                        "type": "integer",
                        "minimum": 1000,
                        "maximum": 3600000,
                        "description": "Optional hard process timeout in ms (omitted = no automatic timeout kill).",
                    },
                    "cols": {
                        "type": "integer",
                        "minimum": 20,
                        "maximum": 400,
                        "description": "Initial terminal width in columns (default 120).",
                    },
                    "rows": {
                        "type": "integer",
                        "minimum": 5,
                        "maximum": 200,
                        "description": "Initial terminal height in rows (default 36).",
                    },
                    "maxOutputChars": {
                        "type": "integer",
                        "minimum": 256,
                        "maximum": 64000,
                        "description": "Max inline output characters returned (default 20000, max 64000; 20% head + 80% tail on truncation).",
                    },
                },
                "required": ["command"],
            },
            "annotations": shell_annotations,
        },
        {
            "name": "shell.write",
            "description": (
                "Continue a running session from `shell.exec`: wait for completion, send input, resize, or signal.\n"
                "- Waiting for finite tasks: set `waitForExit=true` (omit `chars`, `yieldMs` defaults to 15000, max 55000) to sleep quietly until the process exits or `yieldMs` elapses without being interrupted by log bursts. "
                f"For short tasks (~<=60s), repeat until `status != 'running'`; for multi-minute jobs, attach `{HOOK_SCRIPT_PATH} wake --conv <conv_id> --message '...'` and end the turn instead of spin-polling or running `sleep`. "
                "If several polls stay `running` with growing `idleMs` and no new output, inspect recent output for an interactive prompt before sending input or `signal='interrupt'`.\n"
                "- Streaming / interactive input: leave `waitForExit=false` to return shortly after new output arrives; pass `chars` to type (`\\r`/`\\n` Enter, `\\u0003` Ctrl-C, `\\u0004` Ctrl-D), "
                "`signal` ('interrupt', 'terminate', 'kill'), or `resize` ({cols, rows})."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "sessionId": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Session identifier returned by `shell.exec`.",
                    },
                    "chars": {
                        "type": "string",
                        "description": "Characters to write (supports `{{GSB_URL.<id>}}` / `{{GSB_URL_SH.<id>}}`). Omit or pass '' to wait/read only.",
                    },
                    "waitForExit": {
                        "type": "boolean",
                        "default": False,
                        "description": "When true (with empty `chars`), block quietly until process exit or `yieldMs` without returning early on incremental output. Ideal for waiting on builds/tests/scripts.",
                    },
                    "encodedUrls": _ENCODED_URLS_SCHEMA,
                    "yieldMs": {
                        "type": "integer",
                        "minimum": 0,
                        "maximum": 55000,
                        "description": "Max ms to wait (default 300 with `chars`, 15000 with `waitForExit=true`, 10000 otherwise; max 55000; keep <=15000 under ~20s client timeouts).",
                    },
                    "cursor": {
                        "type": "integer",
                        "minimum": 0,
                        "description": "Raw byte offset to read from (`nextCursor` from prior response; omitted continues from last delivered position).",
                    },
                    "maxOutputChars": {
                        "type": "integer",
                        "minimum": 256,
                        "maximum": 64000,
                        "description": "Max inline output characters returned (default 20000, max 64000; 20% head + 80% tail on truncation).",
                    },
                    "signal": {
                        "type": "string",
                        "enum": ["interrupt", "terminate", "kill"],
                        "description": "Session control signal: 'interrupt' (Ctrl-C), 'terminate' (SIGTERM->SIGKILL process group), or 'kill' (SIGKILL).",
                    },
                    "resize": {
                        "type": "object",
                        "properties": {
                            "cols": {"type": "integer", "minimum": 20, "maximum": 400},
                            "rows": {"type": "integer", "minimum": 5, "maximum": 200},
                        },
                        "required": ["cols", "rows"],
                        "description": "Resize terminal window ({cols, rows}) and send SIGWINCH.",
                    },
                },
                "required": ["sessionId"],
            },
            "annotations": shell_annotations,
        },
    ]
    return tools



def default_path() -> str:
    """Build a clean PATH without hardcoded usernames."""
    home = str(Path.home())
    candidates = [
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
        os.path.join(home, ".local/bin"),
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin",
    ]
    seen = set()
    parts = []
    for p in candidates:
        if p not in seen:
            seen.add(p)
            parts.append(p)
    return ":".join(parts)


def encode_supported_ops(tools: list[dict] | None = None, *, readonly_auto_allow: bool = False) -> bytes:
    """Encode tool definitions into Gemini SwiftData's ZSUPPORTEDOPERATIONSDATA JSON format."""
    items = []
    tool_list = tools if tools is not None else get_tools(readonly_auto_allow=readonly_auto_allow)
    for tool in tool_list:
        schema_json = json.dumps(tool["inputSchema"], separators=(",", ":")).encode("utf-8")
        entry = {
            "name": tool["name"],
            "description": tool["description"],
            "inputSchemaJSON": base64.b64encode(schema_json).decode("ascii"),
        }
        annotations = tool.get("annotations") or {}
        if "readOnlyHint" in annotations:
            entry["readOnlyHint"] = bool(annotations["readOnlyHint"])
        if "destructiveHint" in annotations:
            entry["destructiveHint"] = bool(annotations["destructiveHint"])
        items.append(entry)
    return json.dumps(items, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def encode_ns_string_array(items: list[str] | None = None) -> bytes:
    """Encode a list of strings as an NSKeyedArchiver binary plist NSArray for ZARGUMENTS."""
    values = list(items or [])
    objects: list = [
        "$null",
        {
            "NS.objects": [plistlib.UID(i + 2) for i in range(len(values))],
            "$class": plistlib.UID(len(values) + 2),
        },
        *values,
        {"$classname": "NSArray", "$classes": ["NSArray", "NSObject"]},
    ]
    archive = {
        "$version": 100000,
        "$archiver": "NSKeyedArchiver",
        "$top": {"root": plistlib.UID(1)},
        "$objects": objects,
    }
    return plistlib.dumps(archive, fmt=plistlib.FMT_BINARY)


def is_approver_lock_held() -> bool:
    if sys.platform == "win32":
        from src import platform_win

        return platform_win.is_approver_lock_held(DATA_DIR)
    lock_path = DATA_DIR / "approver.lock"
    if not lock_path.exists():
        return False
    fd = -1
    try:
        fd = os.open(str(lock_path), os.O_RDONLY)
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    except OSError:
        return False
    finally:
        if fd >= 0:
            os.close(fd)


def read_approver_lock_pid() -> int | None:
    if sys.platform == "win32":
        from src import platform_win

        return platform_win.read_approver_lock_pid(DATA_DIR)
    lock_path = DATA_DIR / "approver.lock"
    if not lock_path.exists():
        return None
    fd = -1
    try:
        fd = os.open(str(lock_path), os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return None
        except BlockingIOError:
            pass
        raw = os.read(fd, 64).decode("utf-8", errors="ignore").strip()
        pid = int(raw)
        if pid > 1 and pid != os.getpid():
            return pid
    except (OSError, ValueError):
        pass
    finally:
        if fd >= 0:
            os.close(fd)
    return None
