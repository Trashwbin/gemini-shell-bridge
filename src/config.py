"""Single source of truth for gemini-shell-bridge paths, identifiers, and MCP tool schemas."""
from __future__ import annotations

import base64
import json
import os
import plistlib
from pathlib import Path

APP_NAME = "gemini-shell-bridge"
APP_BUNDLE_NAME = "GeminiShellBridge.app"
APP_BUNDLE_ID = "com.gemini-shell-bridge.app"

SERVER_ID = "gemini-shell-bridge"
SERVER_NAME = "Gemini Shell Bridge"
REMOTE_SERVER_ID = "gemini-shell-bridge-remote"
REMOTE_SERVER_NAME = "Gemini Shell Bridge Remote"
APP_VERSION = "1.3.0"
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

GEMINI_BUNDLE_ID = "com.google.GeminiMacOS"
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
BRIDGE_ENTRYPOINT = REPO_DIR / "bin" / "gemini-shell-bridge-mcp"
CLI_ENTRYPOINT = REPO_DIR / "bin" / "gsb"
DEFAULT_CLI_LINK_DIR = Path.home() / ".local" / "bin"
DEFAULT_CLI_LINK = DEFAULT_CLI_LINK_DIR / "gsb"
APP_BUNDLE = _BUNDLED_APP if _BUNDLED_APP is not None else (REPO_DIR / "app" / APP_BUNDLE_NAME)
APP_INFO_PLIST = APP_BUNDLE / "Contents" / "Info.plist"
APP_BIN = APP_BUNDLE / "Contents" / "MacOS" / "GeminiShellBridge"
APP_RUNTIME_DIR = APP_BUNDLE / "Contents" / "Resources" / "runtime"
APP_CLI_ENTRYPOINT = APP_RUNTIME_DIR / "bin" / "gsb"
PREBUILT_BIN = REPO_DIR / "app" / "prebuilt" / "GeminiShellBridge"
PTY_LAUNCHER_NAME = "gsb-pty-launcher"
APP_LAUNCHER_BIN = APP_BUNDLE / "Contents" / "MacOS" / PTY_LAUNCHER_NAME
PREBUILT_LAUNCHER_BIN = REPO_DIR / "app" / "prebuilt" / PTY_LAUNCHER_NAME
BIN_LAUNCHER_BIN = REPO_DIR / "bin" / PTY_LAUNCHER_NAME
APP_BUILD_SCRIPT = REPO_DIR / "app" / "build.sh"

DATA_DIR = Path(os.environ.get("GSB_DATA_DIR") or (Path.home() / "Library/Application Support" / APP_NAME))
BACKUP_DIR = DATA_DIR / "backups"
SOCKET_PATH = Path(os.environ.get("GSB_SOCKET_PATH") or (DATA_DIR / "exec.sock"))
HELPER_STATE_FILE = DATA_DIR / "helper-state.json"
HELPER_LOCK_FILE = DATA_DIR / "helper.lock"
REMOTE_CONFIG_FILE = DATA_DIR / "remote-config.json"
REMOTE_STATE_FILE = DATA_DIR / "remote-state.json"
REMOTE_APPROVAL_HINT_FILE = DATA_DIR / "remote-approval-hint"
MCP_PREREGISTER_FILE = DATA_DIR / "mcp-preregister.json"
AGENT_TASKS_FILE = DATA_DIR / "agent-tasks.json"
AGENT_CONFIG_FILE = DATA_DIR / "agent-config.json"
AGENT_TASKS_ROOT = Path(os.environ.get("GSB_AGENT_TASKS_DIR") or (Path.home() / ".gsb" / "tasks"))
REMOTE_ICON_PNG = REPO_DIR / "src" / "assets" / "icon.png"
MEDIA_TMP_ROOT = Path(os.environ.get("GSB_MEDIA_TMP_ROOT") or f"/tmp/{APP_NAME}-{os.getuid()}")
MEDIA_TMP_DIR = MEDIA_TMP_ROOT / "media"
SESSION_LOG_DIR = MEDIA_TMP_ROOT / "sessions"

LOG_DIR = Path(os.environ.get("GSB_LOG_DIR") or (Path.home() / "Library/Logs" / APP_NAME))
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
    "Never pass raw URLs in tool arguments. Put them in `encodedUrls` using `^`-escaping "
    "(`^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d`; e.g. `https^c^s^sapi^dexample^dcom^sv1`), "
    "then reference `{{GSB_URL.<id>}}` (args/env/stdin/chars) or `{{GSB_URL_SH.<id>}}` (unquoted in shell scripts)."
)

MCP_SERVER_INSTRUCTIONS = (
    "Unsandboxed general-purpose local macOS terminal outside Gemini's Seatbelt sandbox (runs as the current user, not root). "
    "Use `shell.exec` to start a terminal session (short command, long-running process, background dev server, or interactive shell/REPL/TUI) "
    "and `shell.write` to send input, wait/read new output (omit or pass empty `chars`), resize, or terminate a running session. "
    "Each `shell.exec` starts a fresh session (no implicit shared zsh or persisted cd/env); pass `command` and `args` directly or invoke `/bin/zsh -lc` for shell syntax. "
    "Do not assume automatic completion notifications—poll running sessions explicitly with `shell.write`. "
    f"URL literals: {_ENCODED_URL_RULE}"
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
        "Optional per-call URL aliases: id -> `^`-escaped http(s) URL (max 16 KiB decoded): "
        "replace `^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d` (e.g. `https^c^s^sapi^dexample^dcom^sv1`). "
        "Reference {{GSB_URL.<id>}} (raw, for args/env/stdin/chars) or {{GSB_URL_SH.<id>}} (POSIX shell-quoted, no outer quotes). "
        "Call-scoped, never persisted or logged."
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
                "(user, hostname, default PATH, mediaTmpDir, capabilities, and sanitized active terminal session summaries). "
                "Call when you need environment details or to recover active sessionIds after context compaction."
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
                "Start a local macOS terminal session outside Gemini's Seatbelt sandbox with full user-level filesystem, "
                "network, CLI, and interactive program access.\n"
                "- Direct exec or shell: pass executable in `command` and arguments in `args` (e.g. command='git', args=['status']). "
                "For pipes, redirects, or shell syntax, invoke command='/bin/zsh', args=['-lc', '<script>']. "
                "For interactive shells, REPLs, or TUIs, start them directly in the foreground (e.g. '/bin/zsh' ['-il'], 'python3' ['-i'], 'vim').\n"
                "- Yield vs timeout: `yieldMs` (default 10000, max 30000) only limits how long THIS call waits; if still running, "
                "the process stays alive in the background and returns `status='running'` with `sessionId` for `shell.write`. "
                "Start dev servers in the foreground (without trailing '&') and let `yieldMs` leave them running. "
                "`timeoutMs` is an optional hard process timeout (omitted = never auto-killed on yield).\n"
                "- Output & files: combined terminal output (clean incremental text for normal CLIs; rendered screen snapshot for full-screen TUIs), "
                "with `cursor`/`nextCursor`, `status` (running/exited/signaled/timed_out), `exitCode`, `signal`, `elapsedMs`, `idleMs`, and `logFile` when truncated. "
                "Use `returnFiles` to stage files under "
                f"{MEDIA_TMP_DIR}/ (`files[].tmpPath` for `view_file`) and attach images (<=5MB).\n"
                "- URL literals: never pass raw URLs; pass `^`-escaped URLs via `encodedUrls` and reference `{{GSB_URL.<id>}}` "
                "(prefer `args` or `env` for long/complex URLs) or `{{GSB_URL_SH.<id>}}`."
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
                        "description": "Argument vector passed directly to the executable; supports {{GSB_URL.<id>}} and {{GSB_URL_SH.<id>}} placeholders.",
                    },
                    "encodedUrls": _ENCODED_URLS_SCHEMA,
                    "cwd": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Working directory for the session (supports '~'; defaults to user home).",
                    },
                    "env": {
                        "type": "object",
                        "additionalProperties": {"type": "string"},
                        "propertyNames": {"type": "string"},
                        "description": (
                            "Extra environment variables merged onto the host environment; values support {{GSB_URL.<id>}} placeholders "
                            "(prefer a `GSB_*` prefix for URL variables to avoid colliding with host env vars)."
                        ),
                    },
                    "stdin": {
                        "type": "string",
                        "description": "Optional initial UTF-8 input written after launch; supports {{GSB_URL.<id>}} placeholders.",
                    },
                    "returnFiles": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": (
                            "Optional file paths (absolute, '~', or relative to `cwd`) to stage under "
                            f"{MEDIA_TMP_DIR}/ (returned in files[].tmpPath for view_file) and attach as MCP image blocks (<=5MB) when the session finishes."
                        ),
                    },
                    "yieldMs": {
                        "type": "integer",
                        "minimum": 250,
                        "maximum": 30000,
                        "description": "Max milliseconds this call waits before returning running + sessionId (default 10000, max 30000). Does not kill the process.",
                    },
                    "timeoutMs": {
                        "type": "integer",
                        "minimum": 1000,
                        "maximum": 3600000,
                        "description": "Optional hard process timeout in milliseconds (omitted = no automatic timeout kill).",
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
                        "description": "Max inline output characters returned in this response (default 20000, max 64000).",
                    },
                },
                "required": ["command"],
            },
            "annotations": shell_annotations,
        },
        {
            "name": "shell.write",
            "description": (
                "Continue an existing terminal session started by `shell.exec`: write input, wait/read new output, "
                "resize the terminal window, or terminate the session.\n"
                "- Write vs poll: pass non-empty `chars` to type input (use '\\r' or '\\n' for Enter, '\\u0003' for Ctrl-C, '\\u0004' for Ctrl-D); "
                "omit `chars` or pass empty string '' to wait and read new output without writing any bytes. "
                "Do not assume automatic completion notifications—call `shell.write` again if still running.\n"
                "- Controls: pass `signal` ('interrupt', 'terminate', 'kill') to interrupt or stop the session process group, "
                "or `resize` ({cols, rows}) to resize the terminal window.\n"
                "- URL literals: never pass raw URLs; pass `^`-escaped URLs via `encodedUrls` and reference `{{GSB_URL.<id>}}` "
                "(avoid typing >1 KiB URLs via `chars` into interactive line-buffered prompts; pass them via `shell.exec` `args` or `env` instead)."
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
                        "description": "Characters to write to the terminal (supports {{GSB_URL.<id>}} / {{GSB_URL_SH.<id>}}). Omit or pass '' to only wait/read new output.",
                    },
                    "encodedUrls": _ENCODED_URLS_SCHEMA,
                    "yieldMs": {
                        "type": "integer",
                        "minimum": 0,
                        "maximum": 30000,
                        "description": "Max milliseconds to wait for new output or exit (default 300 when writing chars, 10000 when polling with empty chars; max 30000).",
                    },
                    "cursor": {
                        "type": "integer",
                        "minimum": 0,
                        "description": "Raw byte offset to read from (use `nextCursor` from previous response; omitted continues from last delivered position).",
                    },
                    "maxOutputChars": {
                        "type": "integer",
                        "minimum": 256,
                        "maximum": 64000,
                        "description": "Max inline output characters returned in this response (default 20000, max 64000).",
                    },
                    "signal": {
                        "type": "string",
                        "enum": ["interrupt", "terminate", "kill"],
                        "description": "Optional session control signal: 'interrupt' (Ctrl-C), 'terminate' (SIGTERM then SIGKILL process group), or 'kill' (SIGKILL process group).",
                    },
                    "resize": {
                        "type": "object",
                        "properties": {
                            "cols": {"type": "integer", "minimum": 20, "maximum": 400},
                            "rows": {"type": "integer", "minimum": 5, "maximum": 200},
                        },
                        "required": ["cols", "rows"],
                        "description": "Optional terminal window resize ({cols, rows}); sends SIGWINCH to the session process group.",
                    },
                },
                "required": ["sessionId"],
            },
            "annotations": shell_annotations,
        },
    ]
    return tools


TOOLS = get_tools(readonly_auto_allow=False)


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
