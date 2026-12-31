#!/usr/bin/env python3
"""Zero-dependency stdio JSON-RPC MCP Server (`gsb-agent`) for native Gemini subagent delegation.

Exposes 5 async-first tools aligned with modern harness primitives:
- `spawn`:  create a clean Gemini conversation, dispatch asynchronously (~3s return)
- `send`:   follow up inside an uncleaned task conversation asynchronously (~3s return)
- `status`: inspect one task (with <=24 KB inline result) or list active/uncleaned tasks
- `close`:  stop (if running) and delete a task's temporary sidebar conversation
- `cleanup`: batch delete finished/expired temporary subagent conversations

Forward-compatible notifications: a lightweight background watcher pushes MCP
`notifications/message` whenever a task spawned/sent in this MCP session enters a terminal state.
"""
from __future__ import annotations

import json
import os
import sys
import threading
import time
from typing import Any

from src import agent_runner, config

AGENT_MCP_SERVER_NAME = "gsb-agent"
AGENT_MCP_INSTRUCTIONS = (
    "Delegate self-contained coding, review, test, or research slices to the local Gemini Mac App "
    "as isolated, slotless background subagents to keep the main context clean. "
    "Parallel fan-out: when work splits into independent angles or non-overlapping modules, spawn "
    "multiple focused subagents concurrently with strictly disjoint write scopes rather than one broad task. "
    "Every `spawn` starts fresh with zero parent history—provide a self-contained `prompt` (goal, allowed files, "
    "verification commands) and pass context via file paths. Use `send` to iterate in the same conversation, "
    "or a fresh `spawn` for unbiased review/verification. "
    "`spawn` and `send` are purely asynchronous (~3s return with `status='running'`, `task_id`, `conv_id`, "
    "`result_path`); never spin-poll—continue other work and check `status(task_id)` every ~60s, or pass "
    "`parent_conv_id` (plus optional shared `wake_group` for parallel batches) when running inside Gemini Mac App "
    "so completed subagents automatically wake your conversation with zero polling. "
    "Use `cleanup='after_done'` for one-shot tasks or default `ttl:30m` for iterative work, and call "
    "`close(task_id)` or `cleanup(all_done=true)` once reviewed. Subagents verify their own slice; "
    "the orchestrator owns cross-slice integration and final verification."
)


def get_agent_tools() -> list[dict[str, Any]]:
    return [
        {
            "name": "spawn",
            "description": (
                "Spawn a new isolated Gemini Mac App subagent asynchronously (~3s return) with zero parent history. "
                "Prefer parallel `spawn` calls for independent research, review lenses, or non-overlapping coding slices "
                "(assign strictly disjoint write scopes to parallel writers). Auto-attaches `@Gemini Shell Bridge` "
                "(plus enabled pre-registered MCPs) and directs the subagent to write `~/.gsb/tasks/<task_id>/result.md` "
                "ending with `DONE`. Returns `status='running'`, `task_id`, `conv_id`, `result_path`, and `suggested_poll_seconds`."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "dir": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Absolute path to the workspace directory the subagent operates in.",
                    },
                    "prompt": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Self-contained brief: goal, explicit read/write file boundaries (disjoint across parallel writers), verification commands, and artifact paths.",
                    },
                    "role": {
                        "type": "string",
                        "description": "Optional short role label (e.g. 'Security Reviewer', 'Test Author', 'Docs Specialist').",
                    },
                    "model": {
                        "type": "string",
                        "description": "Optional Gemini model name (e.g. 'Neon', 'Hydrogen'); omit to keep the current model.",
                    },
                    "mcps": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "Optional explicit MCP names to `@`-mention; always includes Gemini Shell Bridge.",
                    },
                    "cleanup": {
                        "type": "string",
                        "description": (
                            "Sidebar auto-cleanup policy: 'after_done' (recommended for one-shot review/research; deletes chat on completion), "
                            "'auto' (config default, ttl:30m; recommended for iterative dev), 'ttl:<dur>' (e.g. 'ttl:30m'), or 'keep'."
                        ),
                    },
                    "timeout_min": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 120,
                        "description": "Hard timeout in minutes before marking timed_out (default 15).",
                    },
                    "first_activity_timeout_sec": {
                        "type": "integer",
                        "minimum": 0,
                        "maximum": 1800,
                        "description": "Fail fast with reason='stuck_at_start' if no tool activity occurs within this many seconds (default 150; 0 disables).",
                    },
                    "parent_conv_id": {
                        "type": "string",
                        "description": "Optional parent Gemini conversation ID (`c_<id>` or `sidebar.conversation.c_<id>`) to automatically wake when this subagent finishes.",
                    },
                    "wake_parent": {
                        "type": "boolean",
                        "description": "Whether to wake `parent_conv_id` on completion/failure/timeout (defaults to true when `parent_conv_id` is provided).",
                    },
                    "wake_group": {
                        "type": "string",
                        "description": "Optional barrier group name (`[A-Za-z0-9_.-]{1,64}`) shared across parallel subagents so the parent is woken once when the whole batch finishes.",
                    },
                },
                "required": ["dir", "prompt"],
            },
        },
        {
            "name": "send",
            "description": (
                "Send a follow-up message to an existing uncleaned subagent conversation asynchronously (~3s return). "
                "Use to iterate on the same slice where accumulated context helps; use a fresh `spawn` instead for "
                "unbiased review or clean verification. Resets the task to `running` and refreshes its cleanup TTL."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "task_id": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Task identifier returned by `spawn` (must be an uncleaned conversation).",
                    },
                    "message": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Self-contained follow-up instructions, revision scope, or artifact paths.",
                    },
                    "timeout_min": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 120,
                        "description": "Optional timeout override in minutes for this turn.",
                    },
                    "first_activity_timeout_sec": {
                        "type": "integer",
                        "minimum": 0,
                        "maximum": 1800,
                        "description": "Optional first-activity timeout override in seconds for this turn (0 disables).",
                    },
                    "parent_conv_id": {
                        "type": "string",
                        "description": "Optional parent conversation ID override (`c_<id>` or `sidebar.conversation.c_<id>`); omit to inherit from the task.",
                    },
                    "wake_parent": {
                        "type": "boolean",
                        "description": "Optional override for parent auto-wakeup on this turn; omit to inherit from the task.",
                    },
                    "wake_group": {
                        "type": "string",
                        "description": "Optional wake-group barrier override for this turn; omit to inherit from the task.",
                    },
                },
                "required": ["task_id", "message"],
            },
        },
        {
            "name": "status",
            "description": (
                "Instant non-blocking status check. Never spin-poll; check every ~60s while `running`. "
                "Pass `task_id` to inspect one task (returns inline `result` when <=24 KB, or a 16 KB preview "
                "plus `result_path` when larger), or omit `task_id` to list active/uncleaned tasks."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "task_id": {
                        "type": "string",
                        "description": "Optional specific task_id to inspect; omit to list tasks.",
                    },
                    "all": {
                        "type": "boolean",
                        "description": "When listing tasks, include already-cleaned history entries (default false).",
                    },
                },
            },
        },
        {
            "name": "close",
            "description": (
                "Stop a subagent (if still running) and delete its temporary conversation from the Gemini sidebar "
                "(automatically skips user-adopted conversations and defers UI deletion to background GC during foreground/video/active periods). "
                "Call promptly once results are reviewed and no follow-up is needed; preserves on-disk `result.md` "
                "by default unless `purge_files` is true."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "task_id": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Task identifier to stop (if running) and remove from the Gemini sidebar.",
                    },
                    "purge_files": {
                        "type": "boolean",
                        "description": "Also delete `~/.gsb/tasks/<task_id>/` on disk (default false; keep false to preserve `result.md`).",
                    },
                },
                "required": ["task_id"],
            },
        },
        {
            "name": "cleanup",
            "description": (
                "Batch delete finished or expired temporary `gsb agent` sidebar conversations "
                "(strictly limited to ledger-tracked conversations; automatically skips user-adopted chats and defers cleanup during foreground/video/active periods). "
                "Use `all_done=true` after a parallel batch completes."
            ),
            "inputSchema": {
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "type": "object",
                "properties": {
                    "all_done": {
                        "type": "boolean",
                        "description": "Delete all completed/failed/timed_out/cancelled conversations regardless of TTL.",
                    },
                    "older_than": {
                        "type": "string",
                        "description": "Delete finished conversations older than duration (e.g. '30m', '2h').",
                    },
                    "purge_files": {
                        "type": "boolean",
                        "description": "Also delete corresponding `~/.gsb/tasks/<task_id>/` directories on disk (default false).",
                    },
                },
            },
        },
    ]


class AgentMcpServer:
    """Stateless stdio JSON-RPC MCP server with background completion notifications."""

    LOG_LEVEL_RANK = {
        "debug": 0,
        "info": 1,
        "notice": 2,
        "warning": 3,
        "error": 4,
        "critical": 5,
        "alert": 6,
        "emergency": 7,
    }

    def __init__(self, *, stdout_stream=None, watcher_interval: float = 3.0) -> None:
        self._out = stdout_stream or sys.stdout
        self._write_lock = threading.Lock()
        self._watch_lock = threading.Lock()
        self._watched_tasks: dict[str, int] = {}  # task_id -> watched turn
        self._min_log_rank = self.LOG_LEVEL_RANK["info"]
        self._stop_event = threading.Event()
        self._watcher_interval = watcher_interval
        self._watcher_thread: threading.Thread | None = None

    def _emit(self, payload: dict[str, Any]) -> None:
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        with self._write_lock:
            self._out.write(line)
            self._out.flush()

    def _watch_task(self, task_id: str, turn: int) -> None:
        with self._watch_lock:
            self._watched_tasks[task_id] = turn

    def _unwatch_tasks(self, task_ids: list[str] | set[str]) -> None:
        if not task_ids:
            return
        with self._watch_lock:
            for tid in task_ids:
                self._watched_tasks.pop(tid, None)

    def _watcher_loop(self) -> None:
        while not self._stop_event.wait(self._watcher_interval):
            agent_runner.reap_spawned_children()
            with self._watch_lock:
                snapshot = dict(self._watched_tasks)
            if not snapshot:
                continue
            try:
                ledger = agent_runner.load_ledger()
                tasks = ledger.get("tasks", {})
            except Exception:
                continue

            finished_notifs: list[dict[str, Any]] = []
            for tid, watched_turn in snapshot.items():
                entry = tasks.get(tid)
                if not isinstance(entry, dict):
                    with self._watch_lock:
                        self._watched_tasks.pop(tid, None)
                    continue
                status = str(entry.get("status") or "")
                cur_turn = int(entry.get("turn") or 1)
                if cur_turn > watched_turn:
                    # Task was advanced to a newer turn externally; drop stale watch entry.
                    with self._watch_lock:
                        if self._watched_tasks.get(tid) == watched_turn:
                            self._watched_tasks.pop(tid, None)
                    continue
                if cur_turn == watched_turn and status in agent_runner.TERMINAL_STATUSES:
                    with self._watch_lock:
                        if self._watched_tasks.get(tid) == watched_turn:
                            self._watched_tasks.pop(tid, None)
                    if self.LOG_LEVEL_RANK["info"] < self._min_log_rank:
                        continue
                    finished_notifs.append(
                        {
                            "jsonrpc": "2.0",
                            "method": "notifications/message",
                            "params": {
                                "level": "info",
                                "logger": AGENT_MCP_SERVER_NAME,
                                "data": {
                                    "event": "task_finished",
                                    "task_id": tid,
                                    "conv_id": entry.get("conv_id") or "",
                                    "status": status,
                                    "outcome": entry.get("outcome") or "",
                                    "reason": entry.get("reason") or "",
                                    "started": bool(entry.get("started")),
                                    "result_path": entry.get("result_path") or "",
                                },
                            },
                        }
                    )
                else:
                    # Safety net: drop watched task if its monitor died and timeout has elapsed.
                    mon_pid = entry.get("monitor_pid")
                    mon_alive = agent_runner._pid_alive(mon_pid) if isinstance(mon_pid, int) else False
                    if not mon_alive:
                        ref_ts = entry.get("last_active_at") or entry.get("updated_at") or entry.get("created_at") or 0
                        timeout_min = entry.get("timeout_min") or agent_runner.DEFAULT_TIMEOUT_MIN
                        try:
                            expired = time.time() > float(ref_ts) + (float(timeout_min) * 60.0) + 60.0
                        except (TypeError, ValueError):
                            expired = False
                        if expired:
                            with self._watch_lock:
                                if self._watched_tasks.get(tid) == watched_turn:
                                    self._watched_tasks.pop(tid, None)
            for notif in finished_notifs:
                try:
                    self._emit(notif)
                except Exception:
                    return

    def start_watcher(self) -> None:
        if self._watcher_thread is not None:
            return
        t = threading.Thread(target=self._watcher_loop, name="gsb-agent-mcp-watcher", daemon=True)
        t.start()
        self._watcher_thread = t

    def stop_watcher(self) -> None:
        self._stop_event.set()
        t = self._watcher_thread
        if t is not None and t.is_alive() and threading.current_thread() is not t:
            t.join(timeout=2.0)

    def _tool_reply(self, payload: dict[str, Any], *, is_error: bool = False) -> dict[str, Any]:
        return {
            "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
            "isError": bool(is_error),
        }

    def handle_message(self, msg: dict[str, Any]) -> dict[str, Any] | None:
        has_id = "id" in msg
        mid = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

        # Notifications omit "id" entirely and expect no reply.
        if not has_id:
            return None

        if not isinstance(method, str) or not method:
            return {
                "jsonrpc": "2.0",
                "id": mid,
                "error": {"code": -32600, "message": "Invalid Request: missing method"},
            }

        if method == "initialize":
            req_ver = params.get("protocolVersion")
            ver = (
                req_ver
                if isinstance(req_ver, str) and req_ver in config.SUPPORTED_MCP_PROTOCOL_VERSIONS
                else config.SUPPORTED_MCP_PROTOCOL_VERSIONS[0]
            )
            return {
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "protocolVersion": ver,
                    "capabilities": {
                        "tools": {"listChanged": False},
                        "logging": {},
                    },
                    "serverInfo": {
                        "name": AGENT_MCP_SERVER_NAME,
                        "title": "GSB Subagent Engine",
                        "version": config.APP_VERSION,
                    },
                    "instructions": AGENT_MCP_INSTRUCTIONS,
                },
            }

        if method == "ping":
            return {"jsonrpc": "2.0", "id": mid, "result": {}}

        if method == "logging/setLevel":
            level = str(params.get("level") or "").strip().lower()
            if level not in self.LOG_LEVEL_RANK:
                return {
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": -32602, "message": f"Invalid log level: {level!r}"},
                }
            self._min_log_rank = self.LOG_LEVEL_RANK[level]
            return {"jsonrpc": "2.0", "id": mid, "result": {}}

        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": mid, "result": {"tools": get_agent_tools()}}

        if method == "tools/call":
            name = str(params.get("name") or "")
            args = params.get("arguments")
            if not isinstance(args, dict):
                args = {}
            try:
                result = self._dispatch_tool(name, args)
                return {"jsonrpc": "2.0", "id": mid, "result": result}
            except Exception as exc:
                return {
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": self._tool_reply({"ok": False, "error": str(exc)}, is_error=True),
                }

        return {
            "jsonrpc": "2.0",
            "id": mid,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }

    def _dispatch_tool(self, name: str, args: dict[str, Any]) -> dict[str, Any]:
        if name == "spawn":
            res = agent_runner.spawn_task(
                workspace_dir=str(args.get("dir") or ""),
                prompt=str(args.get("prompt") or ""),
                role=str(args.get("role") or ""),
                model=args.get("model"),
                mcps=args.get("mcps") if isinstance(args.get("mcps"), list) else None,
                cleanup=args.get("cleanup"),
                timeout_min=args.get("timeout_min"),
                first_activity_timeout_sec=args.get("first_activity_timeout_sec"),
                parent_conv_id=args.get("parent_conv_id"),
                wake_parent=args.get("wake_parent"),
                wake_group=args.get("wake_group"),
            )
            if res.get("ok") and res.get("task_id"):
                self._watch_task(str(res["task_id"]), 1)
            return self._tool_reply(res, is_error=not bool(res.get("ok")))

        if name == "send":
            res = agent_runner.send_followup(
                task_id=str(args.get("task_id") or ""),
                message=str(args.get("message") or ""),
                timeout_min=args.get("timeout_min"),
                first_activity_timeout_sec=args.get("first_activity_timeout_sec"),
                parent_conv_id=args.get("parent_conv_id"),
                wake_parent=args.get("wake_parent"),
                wake_group=args.get("wake_group"),
            )
            if res.get("ok") and res.get("task_id"):
                self._watch_task(str(res["task_id"]), int(res.get("turn") or 2))
            return self._tool_reply(res, is_error=not bool(res.get("ok")))

        if name == "status":
            tid = args.get("task_id")
            res = agent_runner.get_status(
                task_id=str(tid).strip() if tid else None,
                include_all=bool(args.get("all", False)),
            )
            return self._tool_reply(res, is_error=not bool(res.get("ok")))

        if name == "close":
            tid = str(args.get("task_id") or "")
            res = agent_runner.close_task(
                task_id=tid,
                purge_files=bool(args.get("purge_files", False)),
            )
            deferred = str(res.get("delete_status") or "") in agent_runner.DEFERRED_DELETE_STATUSES
            if (res.get("ok") or deferred) and tid:
                self._unwatch_tasks([tid])
            return self._tool_reply(res, is_error=(not bool(res.get("ok")) and not deferred))

        if name == "cleanup":
            res = agent_runner.cleanup_tasks(
                all_done=bool(args.get("all_done", False)),
                older_than=args.get("older_than"),
                purge_files=bool(args.get("purge_files", False)),
            )
            if res.get("ok"):
                cleaned_ids = [
                    str(item["task_id"])
                    for item in (res.get("cleaned") or [])
                    if isinstance(item, dict) and item.get("task_id")
                ]
                self._unwatch_tasks(cleaned_ids)
            return self._tool_reply(res, is_error=not bool(res.get("ok")))

        return self._tool_reply({"ok": False, "error": f"unknown tool: {name}"}, is_error=True)

    def serve_stdio(self) -> int:
        self.start_watcher()
        try:
            for raw_line in sys.stdin:
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    self._emit(
                        {
                            "jsonrpc": "2.0",
                            "id": None,
                            "error": {"code": -32700, "message": "Parse error"},
                        }
                    )
                    continue
                if not isinstance(msg, dict):
                    self._emit(
                        {
                            "jsonrpc": "2.0",
                            "id": None,
                            "error": {"code": -32600, "message": "Invalid Request"},
                        }
                    )
                    continue
                reply = self.handle_message(msg)
                if reply is not None:
                    self._emit(reply)
        except BrokenPipeError:
            return 0
        finally:
            self.stop_watcher()
        return 0


def main() -> int:
    return AgentMcpServer().serve_stdio()


if __name__ == "__main__":
    sys.exit(main())
