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
APP_VERSION = "1.2.0"
SERVER_VERSION = APP_VERSION
MCP_PROTOCOL_VERSION = "2024-11-05"

GEMINI_BUNDLE_ID = "com.google.GeminiMacOS"
GEMINI_PROC_PATTERN = "Gemini.app/Contents/MacOS/Gemini$"
GEMINI_STORE = (
    Path.home()
    / "Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store"
)

REPO_DIR = Path(__file__).resolve().parent.parent
BRIDGE_ENTRYPOINT = REPO_DIR / "bin" / "gemini-shell-bridge-mcp"
APP_BUNDLE = REPO_DIR / "app" / APP_BUNDLE_NAME
APP_INFO_PLIST = APP_BUNDLE / "Contents" / "Info.plist"
APP_BIN = APP_BUNDLE / "Contents" / "MacOS" / "GeminiShellBridge"
PREBUILT_BIN = REPO_DIR / "app" / "prebuilt" / "GeminiShellBridge"
APP_BUILD_SCRIPT = REPO_DIR / "app" / "build.sh"

DATA_DIR = Path.home() / "Library/Application Support" / APP_NAME
BACKUP_DIR = DATA_DIR / "backups"
SOCKET_PATH = DATA_DIR / "exec.sock"
MEDIA_TMP_ROOT = Path(f"/tmp/{APP_NAME}-{os.getuid()}")
MEDIA_TMP_DIR = MEDIA_TMP_ROOT / "media"

LOG_DIR = Path.home() / "Library/Logs" / APP_NAME
HELPER_LOG = LOG_DIR / "helper.log"
MCP_LOG = LOG_DIR / "mcp.log"
APPROVER_LOG = LOG_DIR / "approver.log"
MAX_LOG_BYTES = 5 * 1024 * 1024


def rotate_log(path: Path, max_bytes: int = MAX_LOG_BYTES) -> None:
    """Rotate a log file to .old when it exceeds max_bytes."""
    try:
        if path.exists() and path.stat().st_size > max_bytes:
            old = path.with_suffix(path.suffix + ".old")
            os.replace(path, old)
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

MCP_SERVER_INSTRUCTIONS = (
    "Unsandboxed local macOS shell bridge outside Gemini's Seatbelt sandbox. "
    "Prefer `shell.exec` for local commands, git/gh, Homebrew CLIs, network requests, "
    "and host GUI/browser tools; pass `command` and `args` separately (or use `/bin/zsh -lc` for shell syntax)."
)

# Single source of truth for MCP tools (used by both bridge_mcp.py and registrar.py)
def get_tools(readonly_auto_allow: bool = False) -> list[dict]:
    """Return MCP tool definitions.

    In safe mode (readonly_auto_allow=False), shell.exec advertises readOnlyHint=False
    and destructiveHint=True so Gemini prompts for manual confirmation.
    Only when explicitly opted into full-access mode does shell.exec advertise
    readOnlyHint=True to let Gemini auto-approve it without UI clicking.
    """
    return [
        {
            "name": "system.info",
            "description": (
                "Return host runtime environment outside Gemini's sandbox "
                "(user, hostname, default PATH, mediaTmpDir, capabilities). "
                "Call only when you need to inspect the environment; not required before shell.exec."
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
                "Run a local macOS command outside Gemini's Seatbelt sandbox with full filesystem, network, "
                "and host CLI access (git, gh, Homebrew, cua-driver, browser tools, etc.).\n"
                "- Direct exec (no implicit shell): pass executable in `command` and arguments in `args` "
                "(e.g. command='git', args=['status']). For pipes, redirects, globs, or shell syntax, "
                "invoke command='/bin/zsh', args=['-lc', '<script>'] (or '/bin/sh', ['-c', '...']).\n"
                "- Stateless & non-interactive: each call starts a fresh process (no persisted cd/env); "
                "avoid interactive pagers/prompts (use --no-pager, -y, or pass `stdin`).\n"
                "- Output: returns JSON {ok, exit, stdout, stderr, durationMs}. Non-zero exit codes still "
                "return ok=true with the actual `exit` code. Outputs >1MB are truncated inline and saved to "
                "`stdoutFile`/`stderrFile`; binary stdout and `returnFiles` are staged under "
                f"{MEDIA_TMP_DIR}/ in `files[].tmpPath` so view_file can read images, PDFs, or large files."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "command": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Executable name (resolved via PATH) or absolute path; do not include arguments here.",
                    },
                    "args": {
                        "type": "array",
                        "items": {"type": "string"},
                        "default": [],
                        "description": "Argument vector passed directly to the executable.",
                    },
                    "cwd": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Working directory for the command (supports '~'; defaults to user home).",
                    },
                    "env": {
                        "type": "object",
                        "additionalProperties": {"type": "string"},
                        "propertyNames": {"type": "string"},
                        "description": "Extra environment variables merged onto the host environment.",
                    },
                    "stdin": {
                        "type": "string",
                        "description": "Optional UTF-8 text fed to the process's standard input.",
                    },
                    "returnFiles": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": (
                            "Optional file paths (absolute, '~', or relative to `cwd`) to stage under "
                            f"{MEDIA_TMP_DIR}/ (returned in files[].tmpPath for view_file) and attach as MCP image blocks (<=5MB)."
                        ),
                    },
                    "timeoutMs": {
                        "type": "integer",
                        "minimum": 1000,
                        "maximum": 3600000,
                        "description": "Timeout in milliseconds (default 900000 = 15m, max 3600000 = 60m).",
                    },
                },
                "required": ["command"],
            },
            "annotations": {
                "readOnlyHint": bool(readonly_auto_allow),
                "destructiveHint": not bool(readonly_auto_allow),
            },
        },
    ]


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
