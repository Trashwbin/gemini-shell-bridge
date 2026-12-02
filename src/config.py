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
APP_VERSION = "1.1.0"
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

# Single source of truth for MCP tools (used by both bridge_mcp.py and registrar.py)
TOOLS = [
    {
        "name": "system.info",
        "description": "Inspect fresh runtime identity and granted capabilities outside the Gemini sandbox.",
        "inputSchema": {
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {},
        },
        "annotations": {
            "readOnlyHint": True,
        },
    },
    {
        "name": "shell.exec",
        "description": (
            "Execute a local command outside the Gemini seatbelt sandbox without an implicit shell. "
            "Stdout and stderr are returned unchanged. When returnFiles is provided (or stdout is binary/truncated), "
            f"files are staged under {MEDIA_TMP_DIR}/ and listed in files[].tmpPath so view_file can "
            "inspect images, PDFs, or large outputs even if the MCP host drops image content blocks."
        ),
        "inputSchema": {
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {
                "command": {"type": "string", "minLength": 1},
                "args": {"type": "array", "items": {"type": "string"}, "default": []},
                "cwd": {"type": "string", "minLength": 1},
                "env": {
                    "type": "object",
                    "additionalProperties": {"type": "string"},
                    "propertyNames": {"type": "string"},
                },
                "stdin": {"type": "string"},
                "returnFiles": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": (
                        "Optional local file paths (images, PDFs, media, etc.) to mirror under "
                        f"{MEDIA_TMP_DIR}/ (for view_file) and also attach as MCP image blocks when applicable."
                    ),
                },
                "timeoutMs": {
                    "type": "integer",
                    "exclusiveMinimum": 0,
                    "maximum": 9007199254740991,
                },
            },
            "required": ["command"],
        },
        "annotations": {
            "readOnlyHint": False,
            "destructiveHint": True,
        },
    },
]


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


def encode_supported_ops(tools: list[dict] | None = None) -> bytes:
    """Encode tool definitions into Gemini SwiftData's ZSUPPORTEDOPERATIONSDATA JSON format."""
    items = []
    for tool in (tools if tools is not None else TOOLS):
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
