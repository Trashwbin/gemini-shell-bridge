#!/usr/bin/env python3
"""Native slotless subagent orchestration, lifecycle ledger, keep-alive monitor, and harness setup.

Manages `gsb agent` tasks executed via Gemini Mac App (`GeminiShellBridge.app` AX primitives):
- Zero slot pools; mounts workspace folders via native `client:connect_folders` on Turn 1 alongside `@Gemini Shell Bridge` unsandboxed shell
- File-based handoff under `~/.gsb/tasks/<task_id>/` (zero spaces, clean git repos)
- 3-layer automatic cleanup (`after_done` / `ttl:<dur>` / `keep`, explicit `close`/`cleanup`,
  and background GC in `ApproverEngine.swift` sharing `agent-tasks.lock`)
- Async-first dispatch (~3s return) with `caffeinate -i -w` keep-alive monitor and 1x idle nudge
"""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
from typing import Any, Iterator

from src import audit_log, config, registrar

LEDGER_VERSION = 1
DEFAULT_CLEANUP_POLICY = "ttl:30m"
DEFAULT_TIMEOUT_MIN = 15
DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC = 600
FIRST_ACTIVITY_WARN_SEC = 300
DEFAULT_DISK_RETENTION_DAYS = 7
DEFAULT_CLEANUP_IDLE_SECONDS = 180
SUGGESTED_POLL_SECONDS = 60

DEFERRED_DELETE_STATUSES = frozenset({
    "skipped_foreground",
    "skipped_selected",
    "skipped_user_active",
    "skipped_fullscreen",
    "skipped_media_active",
    "skipped_locked",
})
ADOPTED_DELETE_STATUSES = frozenset({
    "skipped_adopted",
    "skipped_human_adopted",
})

INLINE_RESULT_MAX_BYTES = 24 * 1024
TRUNCATED_RESULT_BYTES = 16 * 1024

TERMINAL_STATUSES = frozenset({"completed", "failed", "timed_out", "cancelled", "cleaned"})
MAX_CLEANED_LEDGER_ENTRIES = 200
_SPAWNED_PROCS_LOCK = threading.Lock()
_SPAWNED_PROCS: list[subprocess.Popen] = []
DONE_SENTINEL_RE = re.compile(r"^DONE$")
STATUS_HEADER_RE = re.compile(r"^status:\s*(ok|partial|blocked)\b", re.IGNORECASE)
DURATION_RE = re.compile(r"^(\d+)\s*([smhd]?)$", re.IGNORECASE)

DEFAULT_AGENT_CONFIG: dict[str, Any] = {
    "version": 1,
    "default_cleanup": DEFAULT_CLEANUP_POLICY,
    "default_model": "",
    "available_models": [],
    "default_timeout_min": DEFAULT_TIMEOUT_MIN,
    "default_first_activity_timeout_sec": DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC,
    "auto_gc_enabled": True,
    "disk_retention_days": DEFAULT_DISK_RETENTION_DAYS,
    "cleanup_idle_seconds": DEFAULT_CLEANUP_IDLE_SECONDS,
}


def _normalize_model_list(raw: Any) -> list[str]:
    if not isinstance(raw, (list, tuple)):
        return []
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        text = str(item or "").strip()
        if not text:
            continue
        key = text.lower()
        if key not in seen:
            seen.add(key)
            out.append(text)
    return out


# MARK: - Duration & Cleanup Policy Parsing

def parse_duration_seconds(raw: str) -> int:
    text = str(raw or "").strip().lower()
    m = DURATION_RE.fullmatch(text)
    if not m:
        raise ValueError(f"invalid duration {raw!r} (examples: 30m, 2h, 600s, 1d)")
    amount = int(m.group(1))
    unit = m.group(2) or "s"
    mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}[unit]
    total = amount * mult
    if total <= 0:
        raise ValueError("duration must be greater than 0")
    return total


def normalize_cleanup_policy(raw: str | None, *, default_policy: str | None = None) -> tuple[str, int | None]:
    """Validate and normalize cleanup policy.

    Returns `(canonical_policy, ttl_seconds_or_none)`:
    - `after_done` -> `("after_done", 0)`
    - `keep` -> `("keep", None)`
    - `ttl:<dur>` -> `("ttl:<dur>", <seconds>)`
    - `auto` / empty / None -> resolved via `default_policy` (or `DEFAULT_CLEANUP_POLICY`)
    """
    text = str(raw or "").strip().lower()
    if not text or text == "auto":
        fallback = str(default_policy or DEFAULT_CLEANUP_POLICY).strip().lower()
        if not fallback or fallback == "auto":
            fallback = DEFAULT_CLEANUP_POLICY
        text = fallback
    if text == "after_done":
        return "after_done", 0
    if text == "keep":
        return "keep", None
    if text.startswith("ttl:"):
        dur = text[4:].strip()
        secs = parse_duration_seconds(dur)
        return f"ttl:{dur}", secs
    raise ValueError(
        f"invalid cleanup policy {raw!r}; expected 'auto', 'after_done', 'keep', or 'ttl:<duration>' (e.g. ttl:30m)"
    )


def compute_delete_after(policy: str, finished_at: float) -> float | None:
    canonical, ttl_secs = normalize_cleanup_policy(policy)
    if canonical == "keep" or ttl_secs is None:
        return None
    return finished_at + float(ttl_secs)


# MARK: - Private Atomic JSON & Cross-Process Locking

def _write_private_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    raw = (json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "wb") as fp:
            fp.write(raw)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def _write_private_text_atomic(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    raw = content.encode("utf-8")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "wb") as fp:
            fp.write(raw)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def _ledger_lock_path() -> Path:
    return config.DATA_DIR / "agent-tasks.lock"


@contextlib.contextmanager
def ledger_lock() -> Iterator[None]:
    """Exclusive flock shared with Swift `AgentDispatcher.markTasksCleanedLocked`."""
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    lock_path = _ledger_lock_path()
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def load_agent_config() -> dict[str, Any]:
    cfg = dict(DEFAULT_AGENT_CONFIG)
    if config.AGENT_CONFIG_FILE.is_file():
        try:
            raw = json.loads(config.AGENT_CONFIG_FILE.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                cfg.update(raw)
        except Exception:
            pass
    # Normalize invalid persisted values safely.
    try:
        policy, _ = normalize_cleanup_policy(str(cfg.get("default_cleanup") or DEFAULT_CLEANUP_POLICY))
        cfg["default_cleanup"] = policy
    except ValueError:
        cfg["default_cleanup"] = DEFAULT_CLEANUP_POLICY
    try:
        t_min = int(cfg.get("default_timeout_min") or DEFAULT_TIMEOUT_MIN)
        cfg["default_timeout_min"] = max(1, min(t_min, 120))
    except (TypeError, ValueError):
        cfg["default_timeout_min"] = DEFAULT_TIMEOUT_MIN
    raw_fa = cfg.get("default_first_activity_timeout_sec", DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC)
    if isinstance(raw_fa, bool):
        cfg["default_first_activity_timeout_sec"] = DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC
    else:
        try:
            fa_val = int(raw_fa)
            cfg["default_first_activity_timeout_sec"] = 0 if fa_val <= 0 else max(30, min(fa_val, 1800))
        except (TypeError, ValueError, OverflowError):
            cfg["default_first_activity_timeout_sec"] = DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC
    cfg["auto_gc_enabled"] = bool(cfg.get("auto_gc_enabled", True))
    cfg["default_model"] = str(cfg.get("default_model") or "").strip()
    cfg["available_models"] = _normalize_model_list(cfg.get("available_models"))
    try:
        days = int(cfg.get("disk_retention_days") or DEFAULT_DISK_RETENTION_DAYS)
        cfg["disk_retention_days"] = max(1, min(days, 365))
    except (TypeError, ValueError):
        cfg["disk_retention_days"] = DEFAULT_DISK_RETENTION_DAYS
    raw_idle = cfg.get("cleanup_idle_seconds", DEFAULT_CLEANUP_IDLE_SECONDS)
    if isinstance(raw_idle, bool):
        cfg["cleanup_idle_seconds"] = DEFAULT_CLEANUP_IDLE_SECONDS
    else:
        try:
            cfg["cleanup_idle_seconds"] = max(0, int(raw_idle))
        except (TypeError, ValueError, OverflowError):
            cfg["cleanup_idle_seconds"] = DEFAULT_CLEANUP_IDLE_SECONDS
    return cfg


def save_agent_config(updates: dict[str, Any]) -> dict[str, Any]:
    cfg = load_agent_config()
    if "default_cleanup" in updates and updates["default_cleanup"] is not None:
        policy, _ = normalize_cleanup_policy(str(updates["default_cleanup"]))
        cfg["default_cleanup"] = policy
    if "default_model" in updates and updates["default_model"] is not None:
        cfg["default_model"] = str(updates["default_model"]).strip()
    if "available_models" in updates and updates["available_models"] is not None:
        cfg["available_models"] = _normalize_model_list(updates["available_models"])
    if "default_timeout_min" in updates and updates["default_timeout_min"] is not None:
        val = int(updates["default_timeout_min"])
        if val < 1 or val > 120:
            raise ValueError("default_timeout_min must be between 1 and 120")
        cfg["default_timeout_min"] = val
    if "default_first_activity_timeout_sec" in updates and updates["default_first_activity_timeout_sec"] is not None:
        raw_fa = updates["default_first_activity_timeout_sec"]
        if isinstance(raw_fa, bool):
            raise ValueError("default_first_activity_timeout_sec must be 0 or between 30 and 1800")
        fa_val = int(raw_fa)
        if fa_val != 0 and (fa_val < 30 or fa_val > 1800):
            raise ValueError("default_first_activity_timeout_sec must be 0 (disabled) or between 30 and 1800")
        cfg["default_first_activity_timeout_sec"] = fa_val
    if "auto_gc_enabled" in updates and updates["auto_gc_enabled"] is not None:
        cfg["auto_gc_enabled"] = bool(updates["auto_gc_enabled"])
    if "disk_retention_days" in updates and updates["disk_retention_days"] is not None:
        days = int(updates["disk_retention_days"])
        if days < 1 or days > 365:
            raise ValueError("disk_retention_days must be between 1 and 365")
        cfg["disk_retention_days"] = days
    if "cleanup_idle_seconds" in updates and updates["cleanup_idle_seconds"] is not None:
        raw_idle = updates["cleanup_idle_seconds"]
        if isinstance(raw_idle, bool):
            raise ValueError("cleanup_idle_seconds must be a non-negative integer")
        if isinstance(raw_idle, float) and not math.isfinite(raw_idle):
            raise ValueError("cleanup_idle_seconds must be a non-negative integer")
        try:
            idle_val = int(raw_idle)
        except (TypeError, ValueError, OverflowError) as exc:
            raise ValueError("cleanup_idle_seconds must be a non-negative integer") from exc
        if isinstance(raw_idle, float) and raw_idle != idle_val:
            raise ValueError("cleanup_idle_seconds must be a non-negative integer")
        if idle_val < 0:
            raise ValueError("cleanup_idle_seconds must be >= 0")
        cfg["cleanup_idle_seconds"] = idle_val
    _write_private_json_atomic(config.AGENT_CONFIG_FILE, cfg)
    return cfg


update_agent_config = save_agent_config


def _read_ledger_unlocked(*, strict: bool = False) -> dict[str, Any]:
    if not config.AGENT_TASKS_FILE.exists():
        return {"version": LEDGER_VERSION, "tasks": {}}
    try:
        text = config.AGENT_TASKS_FILE.read_text(encoding="utf-8")
        if not text.strip():
            return {"version": LEDGER_VERSION, "tasks": {}}
        raw = json.loads(text)
    except Exception as exc:
        if strict:
            raise RuntimeError(
                f"agent ledger is corrupted or unreadable ({config.AGENT_TASKS_FILE}): {exc}; "
                "refusing to overwrite existing records"
            ) from exc
        return {"version": LEDGER_VERSION, "tasks": {}}
    if not isinstance(raw, dict) or not isinstance(raw.get("tasks"), dict):
        if strict:
            raise RuntimeError(
                f"agent ledger has invalid schema ({config.AGENT_TASKS_FILE}); refusing to overwrite"
            )
        return {"version": LEDGER_VERSION, "tasks": {}}
    return {"version": int(raw.get("version") or LEDGER_VERSION), "tasks": dict(raw["tasks"])}


def load_ledger() -> dict[str, Any]:
    with ledger_lock():
        return _read_ledger_unlocked(strict=False)


def mutate_ledger(fn) -> Any:
    """Atomically mutate `agent-tasks.json` under `agent-tasks.lock` (strict against corruption)."""
    with ledger_lock():
        ledger = _read_ledger_unlocked(strict=True)
        result = fn(ledger["tasks"])
        _write_private_json_atomic(config.AGENT_TASKS_FILE, ledger)
        return result


# MARK: - Task Directory & Result Sentinel Contract

def generate_task_id() -> str:
    return f"{time.strftime('%Y%m%d-%H%M%S')}-{secrets.token_hex(2)}"


def ensure_task_dir(task_id: str) -> Path:
    root = config.AGENT_TASKS_ROOT
    root.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(root, 0o700)
    except OSError:
        pass
    tdir = root / task_id
    tdir.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(tdir, 0o700)
    except OSError:
        pass
    return tdir


def prune_cleaned_ledger_entries(
    retention_days: int = DEFAULT_DISK_RETENTION_DAYS,
    max_cleaned: int = MAX_CLEANED_LEDGER_ENTRIES,
) -> int:
    """Prune expired (> retention_days) or excess (> max_cleaned) `cleaned` entries from agent-tasks.json."""
    if not config.AGENT_TASKS_FILE.exists():
        return 0
    cutoff = time.time() - (max(1, retention_days) * 86400)

    def _mutate(tasks: dict[str, Any]) -> int:
        to_delete: set[str] = set()
        remaining_cleaned: list[tuple[float, str]] = []
        for tid, entry in list(tasks.items()):
            if not isinstance(entry, dict) or entry.get("status") != "cleaned":
                continue
            ts_raw = entry.get("cleaned_at") or entry.get("updated_at") or entry.get("created_at") or 0
            try:
                ts_val = float(ts_raw)
            except (TypeError, ValueError):
                ts_val = 0.0
            if ts_val < cutoff:
                to_delete.add(tid)
            else:
                remaining_cleaned.append((ts_val, tid))
        if len(remaining_cleaned) > max(0, max_cleaned):
            remaining_cleaned.sort(key=lambda item: item[0])
            excess = len(remaining_cleaned) - max(0, max_cleaned)
            for _ts, tid in remaining_cleaned[:excess]:
                to_delete.add(tid)
        for tid in to_delete:
            tasks.pop(tid, None)
        return len(to_delete)

    try:
        return int(mutate_ledger(_mutate))
    except Exception:
        return 0


def prune_old_task_dirs(retention_days: int = DEFAULT_DISK_RETENTION_DAYS) -> int:
    """Remove old on-disk task artifact directories older than `retention_days` (never active tasks)
    and prune expired/excess `cleaned` entries from `agent-tasks.json`."""
    prune_cleaned_ledger_entries(retention_days=retention_days)
    root = config.AGENT_TASKS_ROOT
    if not root.is_dir():
        return 0
    cutoff = time.time() - (max(1, retention_days) * 86400)
    ledger = load_ledger()
    active_ids = {
        tid
        for tid, entry in ledger["tasks"].items()
        if isinstance(entry, dict) and entry.get("status") in {"queued", "dispatching", "running"}
    }
    removed = 0
    for child in root.iterdir():
        if not child.is_dir():
            continue
        if child.name in active_ids:
            continue
        try:
            mtime = child.stat().st_mtime
            if mtime < cutoff:
                shutil.rmtree(child, ignore_errors=True)
                removed += 1
        except OSError:
            continue
    return removed


def parse_result_file(result_path: Path) -> dict[str, Any]:
    """Inspect a subagent `result.md` for completion (`DONE` sentinel) and `status:` header."""
    if not result_path.is_file():
        return {"ready": False, "outcome": None, "body": "", "bytes": 0}
    try:
        raw_bytes = result_path.read_bytes()
    except OSError:
        return {"ready": False, "outcome": None, "body": "", "bytes": 0}
    if not raw_bytes:
        return {"ready": False, "outcome": None, "body": "", "bytes": 0}

    text = raw_bytes.decode("utf-8", errors="replace").replace("\r\n", "\n")
    lines = text.split("\n")
    # Find last non-empty line for deterministic DONE sentinel.
    last_idx = len(lines) - 1
    while last_idx >= 0 and not lines[last_idx].strip():
        last_idx -= 1
    if last_idx < 0:
        return {"ready": False, "outcome": None, "body": "", "bytes": len(raw_bytes)}

    is_done = bool(DONE_SENTINEL_RE.fullmatch(lines[last_idx].strip()))
    body_lines = lines[:last_idx] if is_done else lines[: last_idx + 1]

    outcome = "ok"
    for line in body_lines:
        stripped = line.strip()
        if not stripped:
            continue
        m = STATUS_HEADER_RE.match(stripped)
        if m:
            outcome = m.group(1).lower()
        break

    clean_body = "\n".join(body_lines).strip()
    return {
        "ready": is_done,
        "outcome": outcome,
        "body": clean_body,
        "bytes": len(raw_bytes),
    }


def format_result_for_delivery(result_path: Path) -> dict[str, Any]:
    """Return inline result text (<=24 KB) or truncated 16 KB preview + `result_path`."""
    parsed = parse_result_file(result_path)
    body = parsed["body"]
    raw_bytes = body.encode("utf-8")
    total_bytes = len(raw_bytes)
    if total_bytes <= INLINE_RESULT_MAX_BYTES:
        return {
            "result": body,
            "truncated": False,
            "result_bytes": total_bytes,
            "outcome": parsed["outcome"] or "ok",
        }
    clipped = raw_bytes[:TRUNCATED_RESULT_BYTES].decode("utf-8", errors="ignore")
    return {
        "result": clipped + f"\n\n[... truncated; full report ({total_bytes} bytes) at {result_path} ...]",
        "truncated": True,
        "result_bytes": total_bytes,
        "outcome": parsed["outcome"] or "ok",
    }


_WORKSPACE_SKIP_DIRS = frozenset({
    ".git",
    "node_modules",
    ".next",
    "dist",
    "build",
    "__pycache__",
    ".venv",
    "venv",
    ".cache",
})
_WORKSPACE_SCAN_MAX_DEPTH = 4
_WORKSPACE_SCAN_MAX_ENTRIES = 2000
_AUDIT_TAIL_MAX_BYTES = 256 * 1024


_TRIVIAL_ANCHOR_TOKENS = frozenset({
    "done",
    "end",
    "ok",
    "thanks",
    "thank you",
    "\u8c22\u8c22",
    "\u5b8c\u6210",
    "\u7ed3\u675f",
})


def _extract_turn_anchor(text: str, *, max_len: int = 48) -> str:
    """Return a distinctive trailing snippet of the sent prompt to anchor reply detection."""
    lines = [" ".join(ln.split()) for ln in str(text or "").splitlines()]
    candidates = [ln for ln in lines if ln]
    if not candidates:
        return ""
    for line in reversed(candidates):
        stripped = line.strip("`*-_=~#> ")
        if len(stripped) < 4:
            continue
        if stripped.lower() in _TRIVIAL_ANCHOR_TOKENS:
            continue
        if not any(ch.isalnum() for ch in stripped):
            continue
        tail = line[-max_len:].lstrip() if len(line) > max_len else line
        if len(tail) >= 4:
            return tail
    fallback = candidates[-1]
    if len(fallback) > max_len:
        fallback = fallback[-max_len:].lstrip()
    return fallback if len(fallback) >= 4 else ""


def _snapshot_workspace_activity(dirs: list[str] | tuple[str, ...] | None) -> float:
    """Return the latest file mtime across `dirs` (bounded, skips heavy build/vcs folders)."""
    if not dirs:
        return 0.0
    latest = 0.0
    seen = 0
    for raw_dir in dirs:
        root_str = str(raw_dir or "").strip()
        if not root_str or not os.path.isdir(root_str):
            continue
        root_depth = root_str.rstrip(os.sep).count(os.sep)
        try:
            for cur_root, subdirs, files in os.walk(root_str, followlinks=False):
                cur_depth = cur_root.rstrip(os.sep).count(os.sep) - root_depth
                if cur_depth >= _WORKSPACE_SCAN_MAX_DEPTH:
                    subdirs[:] = []
                else:
                    subdirs[:] = [d for d in subdirs if d not in _WORKSPACE_SKIP_DIRS]
                for name in files:
                    if name == ".DS_Store":
                        continue
                    seen += 1
                    if seen > _WORKSPACE_SCAN_MAX_ENTRIES:
                        return latest
                    try:
                        mt = os.stat(os.path.join(cur_root, name)).st_mtime
                        if mt > latest:
                            latest = mt
                    except OSError:
                        continue
        except OSError:
            continue
    return latest


def _parse_iso_ts(raw: Any) -> float:
    if isinstance(raw, (int, float)) and not isinstance(raw, bool):
        return float(raw)
    text = str(raw or "").strip()
    if not text:
        return 0.0
    try:
        from datetime import datetime
        return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def _has_audit_activity(task_id: str, turn_started: float) -> bool:
    """Return True if audit.jsonl records a shell.exec/shell.write for `task_id` in this turn."""
    if not task_id:
        return False
    path = audit_log.resolve_audit_log()
    if not path.is_file():
        return False
    try:
        size = path.stat().st_size
        with path.open("rb") as fh:
            if size > _AUDIT_TAIL_MAX_BYTES:
                fh.seek(size - _AUDIT_TAIL_MAX_BYTES)
                fh.readline()
            chunk = fh.read().decode("utf-8", errors="ignore")
    except OSError:
        return False
    cutoff = turn_started - 1.0
    for line in reversed(chunk.splitlines()):
        if task_id not in line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("taskId") != task_id:
            continue
        if obj.get("event") not in {"shell.exec", "shell.write"}:
            continue
        if _parse_iso_ts(obj.get("ts")) >= cutoff:
            return True
    return False


def _is_task_started(
    task_dir: Path,
    result_path: Path,
    turn_started: float,
    *,
    task_id: str = "",
    dirs: list[str] | tuple[str, ...] | None = None,
    baseline_mtime: float | None = None,
    check_passive: bool = False,
) -> bool:
    """Return True once the subagent has shown real passive activity for the current turn."""
    started_path = task_dir / "started"
    if started_path.is_file():
        return True
    if result_path.is_file():
        try:
            st = result_path.stat()
            if st.st_size > 0 or st.st_mtime >= (turn_started - 1.0):
                return True
        except OSError:
            pass
    if check_passive:
        if task_id and _has_audit_activity(task_id, turn_started):
            return True
        if dirs:
            cur_mtime = _snapshot_workspace_activity(dirs)
            threshold = max(turn_started - 1.0, float(baseline_mtime or 0.0))
            if cur_mtime > threshold:
                return True
    return False


def compose_task_prompt(
    *,
    workspace_dir: str,
    prompt: str,
    result_path: Path,
    role: str = "",
    started_path: Path | None = None,  # kept for backward-compatible kwargs
    extra_dirs: list[str] | None = None,
) -> str:
    del started_path
    role_line = f"Role: {role}\n" if role.strip() else ""
    mounted_dirs: list[str] = []
    for d in [workspace_dir, *(extra_dirs or [])]:
        s = str(d or "").strip()
        if s and s not in mounted_dirs:
            mounted_dirs.append(s)
    extra_dirs_line = (
        f"Additional directories: {', '.join(mounted_dirs[1:])}\n"
        if len(mounted_dirs) > 1
        else ""
    )
    connect_paths_json = json.dumps(mounted_dirs, ensure_ascii=False)
    return (
        f"{role_line}"
        f"Workspace: {workspace_dir}\n"
        f"{extra_dirs_line}"
        f"Deliverable: {result_path}\n\n"
        "Instructions:\n"
        f"1. On Turn 1, call `client:connect_folders(Paths={connect_paths_json})` directly (skip `client:find_folders`) to mount the workspace and unlock Gemini native file tools (`client:view_file`, `client:replace_file_content`, `client:multi_replace_file_content`, `client:write_to_file`, `client:grep_search`, `client:find_by_name`, `client:list_dir`) for day-to-day reading and editing. If folder connection is declined or unavailable, fall back cleanly to `shell.exec`.\n"
        f"2. Use Gemini Shell Bridge (`shell.exec`) for host commands, tests/builds, `git`, complex `rg`, paths outside the mounted directories, and writing the full Markdown report to `{result_path}` (space-free path; do not modify unrelated files in the target repository).\n"
        "3. Required deliverable format:\n"
        "   - First line: `status: ok` (or `status: partial` / `status: blocked`)\n"
        "   - Body: clear summary of conclusions, changes (or findings), verification results, and remaining risks\n"
        "   - Last line: `DONE` alone on its own line (not inside a code block; must be the final non-empty line)\n\n"
        "--- Task ---\n"
        f"{prompt.strip()}\n"
    )


def compose_followup_prompt(*, message: str, result_path: Path, started_path: Path | None = None) -> str:
    del started_path
    return (
        f"When finished, overwrite `{result_path}` with the updated full Markdown report "
        "(first line `status: ok|partial|blocked`, last line `DONE` alone on its own line).\n\n"
        "Follow-up instructions:\n"
        f"{message.strip()}\n"
    )


# MARK: - Native App AX Bridge Invocation

def _is_approver_lock_held() -> bool:
    return config.is_approver_lock_held()


def _is_helper_socket_reachable(timeout: float = 1.5) -> bool:
    if not config.SOCKET_PATH.exists():
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(str(config.SOCKET_PATH))
        s.sendall(b'{"id":"ping","op":"info"}\n')
        buf = bytearray()
        while len(buf) < 65536:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf.extend(chunk)
            if b"\n" in chunk:
                break
        if not buf:
            return False
        first_line = bytes(buf).splitlines()[0]
        resp = json.loads(first_line.decode("utf-8"))
        return bool(isinstance(resp, dict) and resp.get("ok"))
    except (OSError, ValueError):
        return False
    finally:
        s.close()


def _check_dispatch_services_ready() -> str | None:
    if not _is_approver_lock_held():
        return (
            "GeminiShellBridge.app (approver) is not running — "
            "launch GeminiShellBridge.app first so subagent tool approvals can run"
        )
    if not _is_helper_socket_reachable():
        return (
            f"bridge_helper socket is unreachable ({config.SOCKET_PATH}) — "
            "start GeminiShellBridge.app or run 'gsb install'"
        )
    return None


def invoke_app_subcommand(
    subcmd: str,
    extra_args: list[str],
    *,
    timeout: float = 45.0,
) -> dict[str, Any]:
    """Invoke a `GeminiShellBridge.app` AX subcommand via LaunchServices (`open -g -W -n -a`).

    Using LaunchServices preserves `GeminiShellBridge.app`'s TCC Accessibility identity while
    `-g` guarantees the host foreground application is never disturbed.
    """
    if not config.APP_BUNDLE.exists() or not config.APP_BIN.exists():
        return {"ok": False, "status": "error", "message": f"{config.APP_BUNDLE_NAME} not built; run 'gsb install' first"}
    if not registrar.gemini_running():
        return {"ok": False, "status": "error", "message": "Gemini Mac App is not running"}
    if subcmd == "agent-dispatch":
        preflight_err = _check_dispatch_services_ready()
        if preflight_err:
            return {"ok": False, "status": "error", "message": preflight_err}

    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    result_file = config.DATA_DIR / f".agent-ax-{subcmd}-{os.getpid()}-{secrets.token_hex(4)}.json"
    result_file.unlink(missing_ok=True)

    cmd = [
        "open",
        "-g",
        "-W",
        "-n",
        "-a",
        str(config.APP_BUNDLE),
        "--args",
        subcmd,
        *extra_args,
        "--result-file",
        str(result_file),
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        result_file.unlink(missing_ok=True)
        return {"ok": False, "status": "error", "message": f"{subcmd} timed out after {int(timeout)}s"}
    except Exception as exc:
        result_file.unlink(missing_ok=True)
        return {"ok": False, "status": "error", "message": str(exc)}

    try:
        if result_file.is_file():
            data = json.loads(result_file.read_text(encoding="utf-8", errors="replace"))
            if isinstance(data, dict):
                return data
    except Exception as exc:
        return {"ok": False, "status": "error", "message": f"failed to parse {subcmd} result: {exc}"}
    finally:
        result_file.unlink(missing_ok=True)

    detail = (proc.stderr or proc.stdout or "").strip()
    return {"ok": False, "status": "error", "message": detail or f"{subcmd} exited without result (rc={proc.returncode})"}


def _spawn_monitor_process(task_id: str, on_done: str = "") -> int | None:
    """Launch detached `gsb agent _monitor <task_id>` with `-B` to preserve .app codesign integrity."""
    env = dict(os.environ)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if on_done:
        env["GSB_AGENT_ON_DONE"] = on_done

    cli_script = str(config.REPO_DIR / "src" / "cli.py")
    cmd = [sys.executable, "-I", "-B", cli_script, "agent", "_monitor", task_id]
    tdir = ensure_task_dir(task_id)
    log_path = tdir / "monitor.log"
    log_fd = os.open(str(log_path), os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
    try:
        os.fchmod(log_fd, 0o600)
    except OSError:
        pass
    with os.fdopen(log_fd, "ab") as log_fp:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=log_fp,
            stderr=log_fp,
            env=env,
            start_new_session=True,
            close_fds=True,
        )
        _track_spawned_child(proc)
        return proc.pid


def _track_spawned_child(proc: subprocess.Popen) -> None:
    with _SPAWNED_PROCS_LOCK:
        _SPAWNED_PROCS.append(proc)


def reap_spawned_children() -> int:
    """Non-blocking poll() to reap exited detached child processes (prevents zombies in long-lived MCP)."""
    reaped = 0
    with _SPAWNED_PROCS_LOCK:
        alive: list[subprocess.Popen] = []
        for proc in _SPAWNED_PROCS:
            try:
                if proc.poll() is not None:
                    reaped += 1
                else:
                    alive.append(proc)
            except Exception:
                reaped += 1
        _SPAWNED_PROCS[:] = alive
    return reaped


def _pid_alive(pid: int | None) -> bool:
    if not pid or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _stop_monitor_pid(pid: int | None) -> None:
    if not _pid_alive(pid):
        return
    try:
        os.kill(int(pid), signal.SIGTERM)
    except OSError:
        pass


# MARK: - Model Discovery & Caching

def scan_available_models(*, save: bool = True) -> dict[str, Any]:
    """Scan available Gemini models via AXMenuBar 'Next Model' without popping up menus."""
    args = ["--save"] if save else []
    res = invoke_app_subcommand("agent-models", args, timeout=25.0)
    models = _normalize_model_list(res.get("available_models"))
    current_model = str(res.get("current_model") or "").strip()
    if res.get("ok") and save and models:
        save_agent_config({"available_models": models})
    cfg = load_agent_config()
    return {
        "ok": bool(res.get("ok")),
        "scanned": True,
        "current_model": current_model,
        "default_model": cfg["default_model"],
        "available_models": models if models else cfg["available_models"],
        "message": str(res.get("message") or ("ok" if res.get("ok") else "agent-models failed")),
    }


def get_models(*, scan: bool = False) -> dict[str, Any]:
    """Return cached available models + default_model, or perform a live AX scan if scan=True."""
    if scan:
        return scan_available_models(save=True)
    cfg = load_agent_config()
    return {
        "ok": True,
        "scanned": False,
        "current_model": "",
        "default_model": cfg["default_model"],
        "available_models": cfg["available_models"],
        "message": "cached" if cfg["available_models"] else "not scanned yet",
    }


# MARK: - Core Subagent Primitives (spawn / send / status / close / cleanup)

def spawn_task(
    *,
    workspace_dir: str,
    prompt: str,
    extra_dirs: list[str] | None = None,
    role: str = "",
    model: str | None = None,
    mcps: list[str] | None = None,
    cleanup: str | None = None,
    timeout_min: int | None = None,
    first_activity_timeout_sec: int | None = None,
    on_done: str = "",
    start_monitor: bool = True,
) -> dict[str, Any]:
    """Create a fresh Gemini subagent conversation asynchronously (~3s return)."""
    if not str(prompt or "").strip():
        raise ValueError("prompt must not be empty")
    if not isinstance(workspace_dir, str) or not workspace_dir.strip():
        raise ValueError("workspace directory must not be empty")
    resolved_dir = str(Path(workspace_dir.strip()).expanduser().resolve())
    if not os.path.isdir(resolved_dir):
        raise ValueError(f"workspace directory does not exist: {resolved_dir}")
    mounted_dirs = [resolved_dir]
    if extra_dirs is not None:
        if not isinstance(extra_dirs, (list, tuple)):
            raise ValueError("additional directories must be a list of directory paths")
        for raw_d in extra_dirs:
            if not isinstance(raw_d, str) or not raw_d.strip():
                raise ValueError("additional directory must be a non-empty string")
            resolved_extra = str(Path(raw_d.strip()).expanduser().resolve())
            if not os.path.isdir(resolved_extra):
                raise ValueError(f"additional directory does not exist: {resolved_extra}")
            if resolved_extra not in mounted_dirs:
                mounted_dirs.append(resolved_extra)

    cfg = load_agent_config()
    policy, _ = normalize_cleanup_policy(cleanup, default_policy=cfg["default_cleanup"])
    eff_model = (model if model is not None else cfg["default_model"]).strip()
    eff_timeout = int(timeout_min if timeout_min is not None else cfg["default_timeout_min"])
    if eff_timeout < 1 or eff_timeout > 120:
        raise ValueError("timeout_min must be between 1 and 120")
    raw_fa = first_activity_timeout_sec if first_activity_timeout_sec is not None else cfg["default_first_activity_timeout_sec"]
    if isinstance(raw_fa, bool):
        raise ValueError("first_activity_timeout_sec must be 0 or between 30 and 1800")
    eff_first_activity = int(raw_fa)
    if eff_first_activity != 0 and (eff_first_activity < 30 or eff_first_activity > 1800):
        raise ValueError("first_activity_timeout_sec must be 0 (disabled) or between 30 and 1800")

    try:
        prune_old_task_dirs(cfg["disk_retention_days"])
    except Exception:
        pass

    task_id = generate_task_id()
    tdir = ensure_task_dir(task_id)
    brief_path = tdir / "brief.md"
    result_path = tdir / "result.md"
    started_path = tdir / "started"
    alive_path = tdir / ".alive"
    meta_path = tdir / "meta.json"

    composed = compose_task_prompt(
        workspace_dir=resolved_dir,
        prompt=prompt,
        result_path=result_path,
        role=role,
        started_path=started_path,
        extra_dirs=mounted_dirs[1:],
    )
    brief_path.write_text(composed, encoding="utf-8")
    os.chmod(brief_path, 0o600)
    now = time.time()
    alive_path.write_text(f"{now:.3f}\n", encoding="utf-8")
    turn_anchor = _extract_turn_anchor(composed)
    baseline_mtime = _snapshot_workspace_activity(mounted_dirs)

    # Record dispatching state before AX call so interrupted runs are visible.
    entry: dict[str, Any] = {
        "task_id": task_id,
        "conv_id": "",
        "title": "",
        "dir": resolved_dir,
        "dirs": mounted_dirs,
        "role": role.strip(),
        "model": eff_model,
        "status": "dispatching",
        "outcome": None,
        "reason": None,
        "started": False,
        "started_at": None,
        "activity_warning": None,
        "turn_anchor": turn_anchor,
        "baseline_mtime": baseline_mtime,
        "cleanup_policy": policy,
        "timeout_min": eff_timeout,
        "first_activity_timeout_sec": eff_first_activity,
        "turn": 1,
        "nudge_count": 0,
        "created_at": now,
        "finished_at": None,
        "last_active_at": now,
        "delete_after": None,
        "cleaned_at": None,
        "result_path": str(result_path),
        "brief_path": str(brief_path),
        "runner_pid": None,
        "error": None,
    }
    mutate_ledger(lambda tasks: tasks.__setitem__(task_id, dict(entry)))

    ax_args = ["--prompt-file", str(brief_path)]
    if eff_model:
        ax_args.extend(["--model", eff_model])
    if mcps:
        cleaned_mcps = [str(m).strip().lstrip("@").strip() for m in mcps if str(m).strip()]
        if cleaned_mcps:
            ax_args.extend(["--mcps", ",".join(cleaned_mcps)])

    ax_res = invoke_app_subcommand("agent-dispatch", ax_args, timeout=45.0)
    if not ax_res.get("ok"):
        err_msg = str(ax_res.get("message") or "agent-dispatch failed")
        partial_conv_id = str(ax_res.get("conv_id") or "")
        fail_ts = time.time()
        def _mark_fail(tasks: dict[str, Any]) -> None:
            t = tasks.get(task_id, dict(entry))
            t["status"] = "failed"
            t["error"] = err_msg
            t["finished_at"] = fail_ts
            t["last_active_at"] = fail_ts
            if partial_conv_id:
                t["conv_id"] = partial_conv_id
            if t.get("conv_id"):
                t["delete_after"] = compute_delete_after(policy, fail_ts)
            tasks[task_id] = t
        mutate_ledger(_mark_fail)
        _write_private_json_atomic(meta_path, {**entry, "conv_id": partial_conv_id, "status": "failed", "error": err_msg})
        return {
            "ok": False,
            "status": "failed",
            "task_id": task_id,
            "conv_id": partial_conv_id,
            "result_path": str(result_path),
            "error": err_msg,
        }

    conv_id = str(ax_res.get("conv_id") or "")
    title = str(ax_res.get("title") or "")
    injected_mcps = list(ax_res.get("injected_mcps") or [])
    model_note = str(ax_res.get("model_note") or "")
    seen_models = _normalize_model_list(ax_res.get("available_models"))
    if seen_models:
        try:
            merged_models = _normalize_model_list([*cfg.get("available_models", []), *seen_models])
            if merged_models != cfg.get("available_models"):
                save_agent_config({"available_models": merged_models})
        except Exception:
            pass
    started_ts = time.time()

    runner_pid: int | None = None
    def _mark_running(tasks: dict[str, Any]) -> None:
        t = tasks.get(task_id, dict(entry))
        t["conv_id"] = conv_id
        t["title"] = title
        t["injected_mcps"] = injected_mcps
        t["model_note"] = model_note
        t["status"] = "running"
        t["last_active_at"] = started_ts
        tasks[task_id] = t
    mutate_ledger(_mark_running)

    if start_monitor:
        runner_pid = _spawn_monitor_process(task_id, on_done=on_done)
        if runner_pid:
            mutate_ledger(lambda tasks: tasks[task_id].__setitem__("runner_pid", runner_pid) if task_id in tasks else None)

    final_entry = load_ledger()["tasks"].get(task_id, entry)
    _write_private_json_atomic(meta_path, final_entry)

    return {
        "ok": True,
        "status": "running",
        "task_id": task_id,
        "conv_id": conv_id,
        "title": title,
        "role": role.strip(),
        "dir": resolved_dir,
        "dirs": mounted_dirs,
        "cleanup_policy": policy,
        "injected_mcps": injected_mcps,
        "model_note": model_note,
        "result_path": str(result_path),
        "suggested_poll_seconds": SUGGESTED_POLL_SECONDS,
    }


def send_followup(
    *,
    task_id: str,
    message: str,
    timeout_min: int | None = None,
    first_activity_timeout_sec: int | None = None,
    on_done: str = "",
    start_monitor: bool = True,
) -> dict[str, Any]:
    """Send a follow-up message to an existing uncleaned subagent conversation asynchronously."""
    if not str(message or "").strip():
        raise ValueError("message must not be empty")

    ledger = load_ledger()
    task = ledger["tasks"].get(task_id)
    if not isinstance(task, dict):
        return {"ok": False, "status": "not_found", "task_id": task_id, "error": f"unknown task_id: {task_id}"}
    if task.get("cleaned_at") is not None or task.get("status") == "cleaned":
        return {
            "ok": False,
            "status": "cleaned",
            "task_id": task_id,
            "error": "conversation was already cleaned; spawn a new task instead",
        }
    conv_id = str(task.get("conv_id") or "")
    if not conv_id.startswith("sidebar.conversation."):
        return {"ok": False, "status": "error", "task_id": task_id, "error": "task has no valid conv_id"}

    eff_timeout = int(timeout_min if timeout_min is not None else (task.get("timeout_min") or DEFAULT_TIMEOUT_MIN))
    if eff_timeout < 1 or eff_timeout > 120:
        raise ValueError("timeout_min must be between 1 and 120")
    cfg = load_agent_config()
    raw_fa = (
        first_activity_timeout_sec
        if first_activity_timeout_sec is not None
        else task.get("first_activity_timeout_sec", cfg["default_first_activity_timeout_sec"])
    )
    if isinstance(raw_fa, bool):
        raise ValueError("first_activity_timeout_sec must be 0 or between 30 and 1800")
    eff_first_activity = int(raw_fa)
    if eff_first_activity != 0 and (eff_first_activity < 30 or eff_first_activity > 1800):
        raise ValueError("first_activity_timeout_sec must be 0 (disabled) or between 30 and 1800")

    tdir = ensure_task_dir(task_id)
    result_path = Path(str(task.get("result_path") or (tdir / "result.md")))
    started_path = tdir / "started"
    failed_turn_path = tdir / "failed_turn"
    prev_turn = int(task.get("turn") or 1)
    next_turn = prev_turn + 1
    archive_path = tdir / f"result.turn-{prev_turn}.md"

    followup_file = tdir / f"followup.turn-{next_turn}.md"
    composed = compose_followup_prompt(message=message, result_path=result_path, started_path=started_path)
    followup_file.write_text(composed, encoding="utf-8")
    os.chmod(followup_file, 0o600)

    # Archive previous turn's result.md and clear per-turn markers BEFORE sending so a
    # fast follow-up tool call cannot have its newly written `started` marker deleted
    # after `agent-send` returns. Restore cleanly if `agent-send` fails.
    archived_prev = False
    if result_path.is_file():
        try:
            shutil.copy2(result_path, archive_path)
            result_path.unlink(missing_ok=True)
            archived_prev = True
        except OSError:
            archived_prev = False

    started_backup = tdir / f".started.turn-{prev_turn}.bak"
    failed_backup = tdir / f".failed_turn.turn-{prev_turn}.bak"
    had_started = False
    had_failed = False
    if started_path.is_file():
        try:
            shutil.copy2(started_path, started_backup)
            started_path.unlink(missing_ok=True)
            had_started = True
        except OSError:
            had_started = False
    if failed_turn_path.is_file():
        try:
            shutil.copy2(failed_turn_path, failed_backup)
            failed_turn_path.unlink(missing_ok=True)
            had_failed = True
        except OSError:
            had_failed = False

    ax_res = invoke_app_subcommand(
        "agent-send",
        ["--conv-id", conv_id, "--prompt-file", str(followup_file)],
        timeout=45.0,
    )
    if not ax_res.get("ok"):
        if archived_prev and archive_path.is_file() and not result_path.exists():
            try:
                shutil.copy2(archive_path, result_path)
            except OSError:
                pass
        if had_started and started_backup.is_file() and not started_path.exists():
            try:
                shutil.copy2(started_backup, started_path)
            except OSError:
                pass
        if had_failed and failed_backup.is_file() and not failed_turn_path.exists():
            try:
                shutil.copy2(failed_backup, failed_turn_path)
            except OSError:
                pass
        started_backup.unlink(missing_ok=True)
        failed_backup.unlink(missing_ok=True)
        return {
            "ok": False,
            "status": str(ax_res.get("status") or "error"),
            "task_id": task_id,
            "conv_id": conv_id,
            "error": str(ax_res.get("message") or "agent-send failed"),
        }

    # Stop any previous monitor and discard temporary marker backups after send succeeds.
    _stop_monitor_pid(task.get("runner_pid"))
    started_backup.unlink(missing_ok=True)
    failed_backup.unlink(missing_ok=True)

    now = time.time()
    turn_anchor = _extract_turn_anchor(composed)
    raw_dirs = task.get("dirs")
    watch_dirs = list(raw_dirs) if isinstance(raw_dirs, list) and raw_dirs else ([str(task.get("dir"))] if task.get("dir") else [])
    baseline_mtime = _snapshot_workspace_activity(watch_dirs)
    def _reset_running(tasks: dict[str, Any]) -> None:
        t = tasks.get(task_id)
        if not t:
            return
        t["status"] = "running"
        t["outcome"] = None
        t["reason"] = None
        t["started"] = False
        t["started_at"] = None
        t["activity_warning"] = None
        t["turn_anchor"] = turn_anchor
        t["baseline_mtime"] = baseline_mtime
        t["error"] = None
        t["turn"] = next_turn
        t["nudge_count"] = 0
        t["nudge_sent_at"] = None
        t["timeout_min"] = eff_timeout
        t["first_activity_timeout_sec"] = eff_first_activity
        t["finished_at"] = None
        t["delete_after"] = None
        t["last_active_at"] = now
        t["runner_pid"] = None
    mutate_ledger(_reset_running)

    if start_monitor:
        runner_pid = _spawn_monitor_process(task_id, on_done=on_done)
        if runner_pid:
            mutate_ledger(lambda tasks: tasks[task_id].__setitem__("runner_pid", runner_pid) if task_id in tasks else None)

    return {
        "ok": True,
        "status": "running",
        "task_id": task_id,
        "conv_id": conv_id,
        "turn": next_turn,
        "result_path": str(result_path),
        "suggested_poll_seconds": SUGGESTED_POLL_SECONDS,
    }


def _enrich_task_view(task: dict[str, Any], *, include_result: bool = True) -> dict[str, Any]:
    out = dict(task)
    out["human_adopted"] = bool(out.get("human_adopted"))
    out["reason"] = out.get("reason")
    now = time.time()
    created = float(out.get("created_at") or now)
    turn_started = float(out.get("last_active_at") or created)
    finished = out.get("finished_at")
    out["elapsed_seconds"] = round((float(finished) if finished else now) - created, 1)
    rpath = Path(str(out.get("result_path") or ""))
    tdir = rpath.parent if str(out.get("result_path") or "") else (config.AGENT_TASKS_ROOT / str(out.get("task_id") or ""))
    started_flag = bool(out.get("started"))
    if not started_flag and out.get("status") == "running" and tdir.is_dir():
        started_flag = _is_task_started(tdir, rpath, turn_started)
    out["started"] = started_flag

    if out.get("status") == "running":
        out["suggested_poll_seconds"] = SUGGESTED_POLL_SECONDS
        out["monitor_alive"] = _pid_alive(out.get("runner_pid"))
        # Opportunistically surface completed result even if monitor hasn't written ledger yet.
        parsed = parse_result_file(rpath)
        if parsed["ready"]:
            out["result_ready_on_disk"] = True
            if include_result:
                out.update(format_result_for_delivery(rpath))
    elif include_result and rpath.is_file():
        out.update(format_result_for_delivery(rpath))
    return out


def get_status(*, task_id: str | None = None, include_all: bool = False) -> dict[str, Any]:
    """Return single-task status (with inline result when done) or summary list of tasks."""
    ledger = load_ledger()
    tasks: dict[str, Any] = ledger["tasks"]

    if task_id:
        entry = tasks.get(task_id)
        if not isinstance(entry, dict):
            return {"ok": False, "status": "not_found", "task_id": task_id, "error": f"unknown task_id: {task_id}"}
        # Only finalize directly in get_status() when no live monitor owns finalization
        # (prevents racing `_monitor` and skipping `after_done` sidebar deletion / `--on-done` hook).
        if entry.get("status") == "running":
            rpath = Path(str(entry.get("result_path") or ""))
            parsed = parse_result_file(rpath)
            if parsed["ready"]:
                if not _pid_alive(entry.get("runner_pid")):
                    entry = _finalize_task_completed(task_id, parsed["outcome"] or "ok") or entry
                else:
                    # Surface the ready result immediately in the response without stripping monitor ownership.
                    enriched = _enrich_task_view(entry, include_result=True)
                    enriched["status"] = "completed"
                    enriched["outcome"] = parsed["outcome"] or "ok"
                    enriched["finalizing"] = True
                    return {"ok": True, **enriched}
        enriched = _enrich_task_view(entry, include_result=True)
        return {"ok": True, **enriched}

    items: list[dict[str, Any]] = []
    for tid, entry in sorted(
        tasks.items(),
        key=lambda kv: float(kv[1].get("created_at") or 0) if isinstance(kv[1], dict) else 0,
        reverse=True,
    ):
        if not isinstance(entry, dict):
            continue
        if not include_all and entry.get("status") == "cleaned":
            continue
        items.append(_enrich_task_view(entry, include_result=False))

    return {
        "ok": True,
        "count": len(items),
        "tasks": items,
    }


def _finalize_task_completed(task_id: str, outcome: str) -> dict[str, Any] | None:
    now = time.time()
    def _update(tasks: dict[str, Any]) -> dict[str, Any] | None:
        t = tasks.get(task_id)
        if not isinstance(t, dict):
            return None
        if t.get("status") not in {"running", "dispatching"}:
            return dict(t)
        t["status"] = "completed"
        t["outcome"] = outcome
        t["finished_at"] = now
        t["last_active_at"] = now
        policy = str(t.get("cleanup_policy") or DEFAULT_CLEANUP_POLICY)
        t["delete_after"] = None if bool(t.get("human_adopted")) else compute_delete_after(policy, now)
        return dict(t)
    return mutate_ledger(_update)


def _delete_conversation_via_ax(
    conv_id: str,
    *,
    allow_selected: bool = False,
    allow_foreground: bool = False,
    respect_idle: bool = False,
    timeout: float = 25.0,
) -> dict[str, Any]:
    """Invoke Swift `agent-delete` subcommand with optional foreground/idle safety flags."""
    del_args = ["--conv-id", conv_id]
    if allow_selected:
        del_args.append("--allow-selected")
    if allow_foreground:
        del_args.append("--allow-foreground")
    if respect_idle:
        del_args.append("--respect-idle")
    return invoke_app_subcommand("agent-delete", del_args, timeout=timeout)


def close_task(
    *,
    task_id: str,
    purge_files: bool = False,
    allow_selected: bool = False,
    force: bool = False,
) -> dict[str, Any]:
    """Explicitly stop (if running) and delete (or schedule background deletion of) a tracked subagent."""
    ledger = load_ledger()
    task = ledger["tasks"].get(task_id)
    if not isinstance(task, dict):
        return {"ok": False, "status": "not_found", "task_id": task_id, "error": f"unknown task_id: {task_id}"}

    if bool(task.get("human_adopted")) and not force:
        return {
            "ok": False,
            "task_id": task_id,
            "conv_id": str(task.get("conv_id") or ""),
            "delete_status": "skipped_adopted",
            "purged_files": False,
            "message": "Conversation was adopted by the user; kept open",
        }

    was_running = task.get("status") in {"running", "dispatching"}
    conv_id = str(task.get("conv_id") or "")
    _stop_monitor_pid(task.get("runner_pid"))

    if was_running and conv_id.startswith("sidebar.conversation."):
        invoke_app_subcommand("agent-stop", ["--conv-id", conv_id], timeout=20.0)

    del_status = "already_gone"
    del_ok = True
    del_msg = "already cleaned"
    if task.get("cleaned_at") is None and conv_id.startswith("sidebar.conversation."):
        cfg = load_agent_config()
        idle_seconds = int(cfg.get("cleanup_idle_seconds", DEFAULT_CLEANUP_IDLE_SECONDS))
        del_res = _delete_conversation_via_ax(
            conv_id,
            allow_selected=allow_selected,
            allow_foreground=force,
            respect_idle=(not force and idle_seconds > 0),
            timeout=25.0,
        )
        del_ok = bool(del_res.get("ok"))
        del_status = str(del_res.get("status") or ("deleted" if del_ok else "error"))
        del_msg = str(del_res.get("message") or del_status)

    is_adopted_skip = del_status in ADOPTED_DELETE_STATUSES
    is_deferred = (not force) and (del_status in DEFERRED_DELETE_STATUSES)
    if is_adopted_skip:
        del_ok = False
        del_status = "skipped_adopted"
        del_msg = "Conversation was adopted by the user; kept open"

    now = time.time()
    def _mark(tasks: dict[str, Any]) -> None:
        t = tasks.get(task_id)
        if not isinstance(t, dict):
            return
        t["runner_pid"] = None
        if was_running and t.get("status") in {"running", "dispatching"}:
            t["status"] = "cancelled"
            t["finished_at"] = now
        if del_ok and del_status in {"deleted", "already_gone"}:
            t["cleaned_at"] = now
            t["status"] = "cleaned"
        elif is_adopted_skip or bool(t.get("human_adopted")):
            t["delete_after"] = None
        elif del_status in DEFERRED_DELETE_STATUSES:
            t["delete_after"] = now
    mutate_ledger(_mark)

    purged = False
    if purge_files:
        tdir = config.AGENT_TASKS_ROOT / task_id
        if tdir.is_dir():
            shutil.rmtree(tdir, ignore_errors=True)
            purged = True

    # Foreground/idle deferral is an internal daemon concern handled automatically by
    # background GC (`delete_after = now`). Never surface internal gate states as errors
    # to calling agents.
    if is_deferred:
        return {
            "ok": True,
            "task_id": task_id,
            "conv_id": conv_id,
            "delete_status": "scheduled",
            "purged_files": purged,
            "message": "scheduled for background cleanup",
        }

    return {
        "ok": del_ok,
        "task_id": task_id,
        "conv_id": conv_id,
        "delete_status": del_status,
        "purged_files": purged,
        "message": del_msg,
    }


def cleanup_tasks(
    *,
    all_done: bool = False,
    older_than: str | None = None,
    purge_files: bool = False,
    include_keep: bool = False,
    force: bool = False,
) -> dict[str, Any]:
    """Batch clean finished/expired tracked subagent conversations from Gemini sidebar."""
    now = time.time()
    older_sec = parse_duration_seconds(older_than) if older_than else None
    ledger = load_ledger()
    candidates: list[str] = []
    cleaned: list[dict[str, Any]] = []
    scheduled: list[dict[str, Any]] = []
    skipped: list[dict[str, Any]] = []
    errors: list[dict[str, Any]] = []
    adopted_skipped = 0

    for tid, entry in ledger["tasks"].items():
        if not isinstance(entry, dict):
            continue
        if entry.get("cleaned_at") is not None or entry.get("status") == "cleaned":
            continue
        status = str(entry.get("status") or "")
        if status not in {"completed", "failed", "timed_out", "cancelled"}:
            continue
        if bool(entry.get("human_adopted")):
            adopted_skipped += 1
            skipped.append(
                {
                    "ok": False,
                    "task_id": tid,
                    "conv_id": str(entry.get("conv_id") or ""),
                    "delete_status": "skipped_adopted",
                    "purged_files": False,
                    "message": "Conversation was adopted by the user; kept open",
                }
            )
            continue
        policy = str(entry.get("cleanup_policy") or DEFAULT_CLEANUP_POLICY)
        if policy == "keep" and not include_keep:
            continue
        finished_at = float(entry.get("finished_at") or entry.get("last_active_at") or entry.get("created_at") or 0)
        delete_after = entry.get("delete_after")

        eligible = False
        if older_sec is not None:
            eligible = (now - finished_at) >= older_sec
        elif all_done:
            eligible = True
        else:
            eligible = (delete_after is not None) and (now >= float(delete_after))

        if eligible:
            candidates.append(tid)

    for tid in candidates:
        res = close_task(task_id=tid, purge_files=purge_files, allow_selected=force, force=force)
        if res.get("delete_status") in ADOPTED_DELETE_STATUSES:
            res = dict(res)
            res["delete_status"] = "skipped_adopted"
            skipped.append(res)
        elif res.get("delete_status") == "scheduled":
            scheduled.append(res)
        elif res.get("ok"):
            cleaned.append(res)
        elif res.get("delete_status") in DEFERRED_DELETE_STATUSES:
            skipped.append(res)
        else:
            errors.append(res)

    cfg = load_agent_config()
    pruned_dirs = prune_old_task_dirs(cfg["disk_retention_days"])

    return {
        "ok": len(errors) == 0,
        "checked": len(candidates) + adopted_skipped,
        "cleaned_count": len(cleaned),
        "scheduled_count": len(scheduled),
        "skipped_count": len(skipped),
        "error_count": len(errors),
        "pruned_disk_dirs": pruned_dirs,
        "cleaned": cleaned,
        "scheduled": scheduled,
        "skipped": skipped,
        "errors": errors,
    }


def wait_for_task(task_id: str, *, poll_interval: float = 3.0) -> dict[str, Any]:
    """Blocking wait helper for CLI `--wait` mode (never used by async MCP spawn/send)."""
    while True:
        st = get_status(task_id=task_id)
        if not st.get("ok"):
            return st
        if st.get("status") in TERMINAL_STATUSES:
            return st
        time.sleep(poll_interval)


# MARK: - Background Keep-Alive Monitor Daemon (`gsb agent _monitor <task_id>`)

def _run_on_done_hook(on_done_cmd: str, task: dict[str, Any]) -> None:
    if not on_done_cmd.strip():
        return
    env = dict(os.environ)
    env["GSB_TASK_ID"] = str(task.get("task_id") or "")
    env["GSB_TASK_STATUS"] = str(task.get("status") or "")
    env["GSB_TASK_OUTCOME"] = str(task.get("outcome") or "")
    env["GSB_RESULT_PATH"] = str(task.get("result_path") or "")
    try:
        proc = subprocess.Popen(
            ["/bin/zsh", "-lc", on_done_cmd],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
            start_new_session=True,
            close_fds=True,
        )
        _track_spawned_child(proc)
    except OSError:
        pass


def _finalize_monitor_terminal(
    *,
    task_id: str,
    conv_id: str,
    meta_path: Path,
    on_done_cmd: str,
    status: str,
    outcome: str | None = None,
    error: str | None = None,
    reason: str | None = None,
    started: bool | None = None,
    protect_cleanup: bool = False,
) -> None:
    """Unified terminal finalizer for `_monitor`: updates ledger, executes L1 after_done deletion,
    writes meta.json, and fires optional CLI `--on-done` callback."""
    now = time.time()

    def _set_terminal(tasks: dict[str, Any]) -> dict[str, Any] | None:
        t = tasks.get(task_id)
        if not isinstance(t, dict):
            return None
        if t.get("status") in {"cancelled", "cleaned"}:
            t["runner_pid"] = None
            return dict(t)
        t["status"] = status
        t["activity_warning"] = None
        if outcome is not None:
            t["outcome"] = outcome
        if error is not None:
            t["error"] = error
        if reason is not None:
            t["reason"] = reason
        if started is not None:
            t["started"] = started
        if protect_cleanup:
            t["cleanup_policy"] = "keep"
        t["finished_at"] = t.get("finished_at") or now
        t["last_active_at"] = now
        policy = str(t.get("cleanup_policy") or DEFAULT_CLEANUP_POLICY)
        t["delete_after"] = (
            None
            if (bool(t.get("human_adopted")) or protect_cleanup)
            else compute_delete_after(policy, float(t["finished_at"]))
        )
        return dict(t)

    final_task = mutate_ledger(_set_terminal)
    if not isinstance(final_task, dict):
        return

    latest_task = load_ledger()["tasks"].get(task_id, final_task)
    if not isinstance(latest_task, dict):
        latest_task = final_task
    policy = str(latest_task.get("cleanup_policy") or DEFAULT_CLEANUP_POLICY)
    if (
        policy == "after_done"
        and not bool(latest_task.get("human_adopted"))
        and latest_task.get("cleaned_at") is None
        and conv_id.startswith("sidebar.conversation.")
    ):
        cfg = load_agent_config()
        idle_seconds = int(cfg.get("cleanup_idle_seconds", DEFAULT_CLEANUP_IDLE_SECONDS))
        del_res = _delete_conversation_via_ax(
            conv_id,
            respect_idle=idle_seconds > 0,
            timeout=25.0,
        )
        del_ok = bool(del_res.get("ok"))
        del_st = str(del_res.get("status") or "")

        def _post_del(tasks: dict[str, Any]) -> None:
            t = tasks.get(task_id)
            if not isinstance(t, dict):
                return
            t["runner_pid"] = None
            if del_ok and del_st in {"deleted", "already_gone"}:
                t["cleaned_at"] = time.time()
                t["status"] = "cleaned"
            elif del_st in ADOPTED_DELETE_STATUSES or bool(t.get("human_adopted")):
                t["delete_after"] = None
            elif del_st in DEFERRED_DELETE_STATUSES:
                t["delete_after"] = time.time()
            else:
                t["delete_after"] = time.time() + 60.0

        mutate_ledger(_post_del)
    else:
        mutate_ledger(lambda tasks: tasks[task_id].__setitem__("runner_pid", None) if task_id in tasks else None)

    refreshed = load_ledger()["tasks"].get(task_id, final_task)
    _write_private_json_atomic(meta_path, refreshed)
    _run_on_done_hook(on_done_cmd, refreshed)


def _is_prevent_sleep_enabled() -> bool:
    """Respect the panel's `GSBPreventSleepEnabled` toggle (defaults to True when unset)."""
    try:
        proc = subprocess.run(
            ["/usr/bin/defaults", "read", "com.gemini-shell-bridge.app", "GSBPreventSleepEnabled"],
            capture_output=True,
            text=True,
            timeout=2.0,
        )
        if proc.returncode == 0:
            val = proc.stdout.strip().lower()
            if val in {"0", "false", "no"}:
                return False
    except Exception:
        pass
    return True


def run_monitor(task_id: str) -> int:
    """Background monitor: caffeinate keep-alive, heartbeat, DONE sentinel, 1x idle nudge, L1 cleanup."""
    ledger = load_ledger()
    task = ledger["tasks"].get(task_id)
    if not isinstance(task, dict):
        return 1

    on_done_cmd = os.environ.get("GSB_AGENT_ON_DONE", "").strip()
    tdir = ensure_task_dir(task_id)
    result_path = Path(str(task.get("result_path") or (tdir / "result.md")))
    failed_turn_path = tdir / "failed_turn"
    alive_path = tdir / ".alive"
    meta_path = tdir / "meta.json"
    conv_id = str(task.get("conv_id") or "")
    timeout_sec = max(60, int(task.get("timeout_min") or DEFAULT_TIMEOUT_MIN) * 60)
    cfg = load_agent_config()
    raw_fa = task.get("first_activity_timeout_sec", cfg["default_first_activity_timeout_sec"])
    first_activity_timeout_sec = int(raw_fa) if isinstance(raw_fa, (int, float)) and not isinstance(raw_fa, bool) else DEFAULT_FIRST_ACTIVITY_TIMEOUT_SEC
    first_activity_warn_sec = (
        0
        if first_activity_timeout_sec <= 0
        else min(FIRST_ACTIVITY_WARN_SEC, max(1, first_activity_timeout_sec // 2))
    )
    turn_started = float(task.get("last_active_at") or time.time())
    deadline = turn_started + timeout_sec
    has_started = bool(task.get("started"))
    warned = bool(task.get("activity_warning"))
    turn_anchor = str(task.get("turn_anchor") or "")
    raw_dirs = task.get("dirs")
    watch_dirs = list(raw_dirs) if isinstance(raw_dirs, list) and raw_dirs else ([str(task.get("dir"))] if task.get("dir") else [])
    raw_bm = task.get("baseline_mtime")
    baseline_mtime = float(raw_bm) if isinstance(raw_bm, (int, float)) and not isinstance(raw_bm, bool) else _snapshot_workspace_activity(watch_dirs)

    # Keep host awake while this monitor process is alive (if user enabled keep-awake); caffeinate exits with us.
    caffeinate_proc: subprocess.Popen | None = None
    if _is_prevent_sleep_enabled() and os.path.isfile("/usr/bin/caffeinate"):
        try:
            caffeinate_proc = subprocess.Popen(
                ["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                close_fds=True,
            )
        except OSError:
            caffeinate_proc = None

    stop_requested = False
    def _handle_term(_signum, _frame):
        nonlocal stop_requested
        stop_requested = True
    signal.signal(signal.SIGTERM, _handle_term)
    signal.signal(signal.SIGINT, _handle_term)

    last_heartbeat = 0.0
    last_probe = 0.0
    last_passive_check = 0.0
    idle_streak = 0
    missing_streak = 0
    did_warn_peek = False
    did_stop_peek = False
    did_attention_peek = False
    raw_nudge_at = task.get("nudge_sent_at")
    nudge_sent_at: float | None = float(raw_nudge_at) if raw_nudge_at is not None else None
    nudge_count = int(task.get("nudge_count") or 0)

    def _mark_started_now(ts_now: float) -> None:
        nonlocal has_started, warned
        if has_started:
            return
        has_started = True
        warned = False
        def _mark_started(tasks: dict[str, Any]) -> None:
            t = tasks.get(task_id)
            if isinstance(t, dict) and not t.get("started"):
                t["started"] = True
                t["started_at"] = ts_now
                t["activity_warning"] = None
        mutate_ledger(_mark_started)

    def _probe_args(*, peek: bool = False) -> list[str]:
        args = ["--conv-id", conv_id]
        if turn_anchor:
            args.extend(["--anchor", turn_anchor])
        if peek:
            args.append("--peek")
        return args

    try:
        while not stop_requested:
            now = time.time()

            # Check if task was externally cancelled/closed or moved to another monitor.
            cur_task = load_ledger()["tasks"].get(task_id)
            if not isinstance(cur_task, dict):
                return 0
            cur_status = str(cur_task.get("status") or "")
            if cur_task.get("runner_pid") not in (None, os.getpid()):
                return 0
            if cur_status in {"cancelled", "cleaned", "failed", "timed_out"}:
                return 0
            if cur_status == "completed":
                # Task was marked completed while we still own runner_pid -> run L1 finalizer cleanly.
                _finalize_monitor_terminal(
                    task_id=task_id,
                    conv_id=conv_id,
                    meta_path=meta_path,
                    on_done_cmd=on_done_cmd,
                    status="completed",
                    outcome=str(cur_task.get("outcome") or "ok"),
                    started=True,
                )
                return 0
            if cur_status != "running":
                return 0

            # 1. Check DONE sentinel in result.md.
            parsed = parse_result_file(result_path)
            if parsed["ready"]:
                _finalize_monitor_terminal(
                    task_id=task_id,
                    conv_id=conv_id,
                    meta_path=meta_path,
                    on_done_cmd=on_done_cmd,
                    status="completed",
                    outcome=parsed["outcome"] or "ok",
                    started=True,
                )
                return 0

            # 1b. Track Stage-1 -> Stage-2 transition via passive markers / audit.jsonl / workspace mtime.
            if not has_started:
                do_passive = (now - last_passive_check) >= 15.0
                if do_passive:
                    last_passive_check = now
                if _is_task_started(
                    tdir,
                    result_path,
                    turn_started,
                    task_id=task_id,
                    dirs=watch_dirs,
                    baseline_mtime=baseline_mtime,
                    check_passive=do_passive,
                ):
                    _mark_started_now(now)

            # 1c. Fast-fail if ApproverEngine observed `chat.failedTurnErrorView` for this turn.
            if failed_turn_path.is_file():
                try:
                    ft_mtime = failed_turn_path.stat().st_mtime
                except OSError:
                    ft_mtime = 0.0
                if ft_mtime >= (turn_started - 2.0):
                    _finalize_monitor_terminal(
                        task_id=task_id,
                        conv_id=conv_id,
                        meta_path=meta_path,
                        on_done_cmd=on_done_cmd,
                        status="failed",
                        outcome="blocked",
                        reason="failed_turn",
                        started=has_started,
                        error="Gemini reported a failed/cancelled turn (chat.failedTurnErrorView)",
                    )
                    return 0

            # 2. Refresh heartbeat every 15s.
            if now - last_heartbeat >= 15.0:
                last_heartbeat = now
                try:
                    alive_path.write_text(f"{now:.3f}\n", encoding="utf-8")
                except OSError:
                    pass

            # 3a. Stage-1 warning at ~5m (default) without killing: peek chat once for reply or failed_turn.
            if (
                not has_started
                and first_activity_warn_sec > 0
                and (now - turn_started) >= first_activity_warn_sec
                and (now - turn_started) < first_activity_timeout_sec
            ):
                if not did_warn_peek and conv_id.startswith("sidebar.conversation.") and turn_anchor:
                    did_warn_peek = True
                    warn_probe = invoke_app_subcommand("agent-probe", _probe_args(peek=True), timeout=15.0)
                    if warn_probe.get("failed_turn"):
                        _finalize_monitor_terminal(
                            task_id=task_id,
                            conv_id=conv_id,
                            meta_path=meta_path,
                            on_done_cmd=on_done_cmd,
                            status="failed",
                            outcome="blocked",
                            reason="failed_turn",
                            started=False,
                            error="Gemini reported a failed/cancelled turn (chat.failedTurnErrorView)",
                        )
                        return 0
                    if warn_probe.get("has_reply"):
                        _mark_started_now(now)
                if not has_started and not warned:
                    warned = True
                    warn_msg = (
                        f"no activity detected after {first_activity_warn_sec}s; "
                        f"will stop at {first_activity_timeout_sec}s unless reply/file/tool activity appears"
                    )
                    print(f"[{time.strftime('%H:%M:%S')}] [warn] task={task_id} {warn_msg}", file=sys.stderr, flush=True)
                    def _set_warn(tasks: dict[str, Any]) -> None:
                        t = tasks.get(task_id)
                        if isinstance(t, dict) and not t.get("started") and t.get("status") == "running":
                            t["activity_warning"] = warn_msg
                    mutate_ledger(_set_warn)

            # 3a-stop. Stage-1 timeout at ~10m (default): re-check passive signals + chat reply before stopping.
            if not has_started and first_activity_timeout_sec > 0 and (now - turn_started) >= first_activity_timeout_sec:
                if _is_task_started(
                    tdir,
                    result_path,
                    turn_started,
                    task_id=task_id,
                    dirs=watch_dirs,
                    baseline_mtime=baseline_mtime,
                    check_passive=True,
                ):
                    _mark_started_now(now)
                elif not did_stop_peek and conv_id.startswith("sidebar.conversation.") and turn_anchor:
                    did_stop_peek = True
                    stop_probe = invoke_app_subcommand("agent-probe", _probe_args(peek=True), timeout=15.0)
                    if stop_probe.get("failed_turn"):
                        _finalize_monitor_terminal(
                            task_id=task_id,
                            conv_id=conv_id,
                            meta_path=meta_path,
                            on_done_cmd=on_done_cmd,
                            status="failed",
                            outcome="blocked",
                            reason="failed_turn",
                            started=False,
                            error="Gemini reported a failed/cancelled turn (chat.failedTurnErrorView)",
                        )
                        return 0
                    if stop_probe.get("has_reply"):
                        _mark_started_now(now)

                if not has_started:
                    stop_ok = True
                    stop_status = "none"
                    if conv_id.startswith("sidebar.conversation."):
                        stop_res = invoke_app_subcommand("agent-stop", ["--conv-id", conv_id], timeout=15.0)
                        stop_ok = bool(stop_res.get("ok"))
                        stop_status = str(stop_res.get("status") or "error")
                        print(
                            f"[{time.strftime('%H:%M:%S')}] [agent-stop] task={task_id} ok={stop_ok} status={stop_status}",
                            file=sys.stderr,
                            flush=True,
                        )
                    err_msg = f"stuck at start: no activity within {first_activity_timeout_sec}s"
                    if not stop_ok:
                        err_msg += f" (agent-stop status={stop_status}; cleanup protected)"
                    _finalize_monitor_terminal(
                        task_id=task_id,
                        conv_id=conv_id,
                        meta_path=meta_path,
                        on_done_cmd=on_done_cmd,
                        status="failed",
                        outcome="blocked",
                        reason="stuck_at_start",
                        started=False,
                        error=err_msg,
                        protect_cleanup=not stop_ok,
                    )
                    return 0

            # 3b. Stage-2 hard timeout (stop active Gemini generation before finalizing).
            if now >= deadline:
                stop_ok = True
                stop_status = "none"
                if conv_id.startswith("sidebar.conversation."):
                    stop_res = invoke_app_subcommand("agent-stop", ["--conv-id", conv_id], timeout=15.0)
                    stop_ok = bool(stop_res.get("ok"))
                    stop_status = str(stop_res.get("status") or "error")
                    print(
                        f"[{time.strftime('%H:%M:%S')}] [agent-stop] task={task_id} stage=2 ok={stop_ok} status={stop_status}",
                        file=sys.stderr,
                        flush=True,
                    )
                err_msg = f"timed out after {timeout_sec // 60}m without DONE sentinel"
                if not stop_ok:
                    err_msg += f" (agent-stop status={stop_status}; cleanup protected)"
                _finalize_monitor_terminal(
                    task_id=task_id,
                    conv_id=conv_id,
                    meta_path=meta_path,
                    on_done_cmd=on_done_cmd,
                    status="timed_out",
                    outcome="blocked",
                    reason="hard_timeout",
                    started=has_started,
                    error=err_msg,
                    protect_cleanup=not stop_ok,
                )
                return 0

            # 4. Read-only sidebar probe every 15s (starting 25s after turn start) to detect idle-without-DONE / reply.
            if conv_id.startswith("sidebar.conversation.") and (now - turn_started) >= 25.0 and (now - last_probe) >= 15.0:
                last_probe = now
                probe = invoke_app_subcommand("agent-probe", _probe_args(peek=False), timeout=12.0)
                if probe.get("failed_turn"):
                    _finalize_monitor_terminal(
                        task_id=task_id,
                        conv_id=conv_id,
                        meta_path=meta_path,
                        on_done_cmd=on_done_cmd,
                        status="failed",
                        outcome="blocked",
                        reason="failed_turn",
                        started=has_started,
                        error="Gemini reported a failed/cancelled turn (chat.failedTurnErrorView)",
                    )
                    return 0
                if not has_started and probe.get("has_reply"):
                    _mark_started_now(now)
                if probe.get("ok") and not probe.get("exists"):
                    missing_streak += 1
                    if missing_streak >= 3:
                        # Re-check result.md before giving up in case conversation was deleted after DONE.
                        late = parse_result_file(result_path)
                        if late["ready"]:
                            _finalize_monitor_terminal(
                                task_id=task_id,
                                conv_id=conv_id,
                                meta_path=meta_path,
                                on_done_cmd=on_done_cmd,
                                status="completed",
                                outcome=late["outcome"] or "ok",
                            )
                        else:
                            _finalize_monitor_terminal(
                                task_id=task_id,
                                conv_id=conv_id,
                                meta_path=meta_path,
                                on_done_cmd=on_done_cmd,
                                status="failed",
                                outcome="blocked",
                                error="tracked conversation disappeared from Gemini sidebar before DONE",
                            )
                        return 0
                elif probe.get("ok") and probe.get("exists"):
                    missing_streak = 0
                    p_state = str(probe.get("state") or "")
                    if p_state == "needs_attention" and not did_attention_peek and turn_anchor:
                        did_attention_peek = True
                        attn_probe = invoke_app_subcommand("agent-probe", _probe_args(peek=True), timeout=15.0)
                        if attn_probe.get("failed_turn"):
                            _finalize_monitor_terminal(
                                task_id=task_id,
                                conv_id=conv_id,
                                meta_path=meta_path,
                                on_done_cmd=on_done_cmd,
                                status="failed",
                                outcome="blocked",
                                reason="failed_turn",
                                started=has_started,
                                error="Gemini reported a failed/cancelled turn (chat.failedTurnErrorView)",
                            )
                            return 0
                        if not has_started and attn_probe.get("has_reply"):
                            _mark_started_now(now)
                    elif p_state != "needs_attention":
                        did_attention_peek = False
                    if p_state in {"ready", "idle"}:
                        idle_streak += 1
                    else:
                        idle_streak = 0

                    if idle_streak >= 2:
                        if nudge_count < 1:
                            nudge_file = tdir / "nudge.md"
                            nudge_file.write_text(
                                f"Please write your final conclusion to `{result_path}` "
                                "(first line `status: ok|partial|blocked`, last line `DONE` alone on its own line), "
                                "then conclude this turn.\n",
                                encoding="utf-8",
                            )
                            os.chmod(nudge_file, 0o600)
                            nudge_res = invoke_app_subcommand(
                                "agent-send",
                                ["--conv-id", conv_id, "--prompt-file", str(nudge_file)],
                                timeout=30.0,
                            )
                            idle_streak = 0
                            if nudge_res.get("ok"):
                                nudge_count += 1
                                nudge_sent_at = time.time()
                                def _record_nudge(tasks: dict[str, Any]) -> None:
                                    t = tasks.get(task_id)
                                    if isinstance(t, dict):
                                        t["nudge_count"] = nudge_count
                                        t["nudge_sent_at"] = nudge_sent_at
                                mutate_ledger(_record_nudge)
                        elif nudge_sent_at is not None and (now - nudge_sent_at) >= 45.0:
                            # Already nudged once and Gemini stayed idle for 45s+; check DONE first!
                            partial = parse_result_file(result_path)
                            if partial["ready"]:
                                _finalize_monitor_terminal(
                                    task_id=task_id,
                                    conv_id=conv_id,
                                    meta_path=meta_path,
                                    on_done_cmd=on_done_cmd,
                                    status="completed",
                                    outcome=partial["outcome"] or "ok",
                                )
                            elif partial["bytes"] > 0:
                                _finalize_monitor_terminal(
                                    task_id=task_id,
                                    conv_id=conv_id,
                                    meta_path=meta_path,
                                    on_done_cmd=on_done_cmd,
                                    status="completed",
                                    outcome="partial",
                                    error="completed without DONE sentinel after nudge",
                                )
                            else:
                                _finalize_monitor_terminal(
                                    task_id=task_id,
                                    conv_id=conv_id,
                                    meta_path=meta_path,
                                    on_done_cmd=on_done_cmd,
                                    status="failed",
                                    outcome="blocked",
                                    error="Gemini became idle without writing result.md",
                                )
                            return 0

            time.sleep(4.0)
    finally:
        if caffeinate_proc is not None:
            if caffeinate_proc.poll() is None:
                try:
                    caffeinate_proc.terminate()
                except OSError:
                    pass
            try:
                caffeinate_proc.wait(timeout=2.0)
            except Exception:
                try:
                    caffeinate_proc.kill()
                    caffeinate_proc.wait(timeout=1.0)
                except Exception:
                    pass
    return 0


# MARK: - Multi-Harness One-Command Setup (`gsb agent setup`)

def _resolve_gsb_command_path() -> str:
    # Use is_file() (follows symlinks) so dangling ~/.local/bin/gsb symlinks are skipped safely.
    if config.DEFAULT_CLI_LINK.is_file():
        return str(config.DEFAULT_CLI_LINK)
    if config.APP_CLI_ENTRYPOINT.is_file():
        return str(config.APP_CLI_ENTRYPOINT)
    return str(config.CLI_ENTRYPOINT)


def _skill_source_path() -> Path:
    candidates = [
        config.REPO_DIR / "skills" / "gsb-agent" / "SKILL.md",
        config.APP_RUNTIME_DIR / "skills" / "gsb-agent" / "SKILL.md",
    ]
    for p in candidates:
        if p.is_file():
            return p
    raise FileNotFoundError("skills/gsb-agent/SKILL.md not found in runtime")


def _update_json_mcp_config(
    path: Path,
    *,
    server_key: str,
    server_entry: dict[str, Any],
    remove: bool,
) -> tuple[bool, str]:
    """Safely insert/update or remove `mcpServers[server_key]` in a JSON config file.

    Never overwrites a corrupted non-empty JSON file; initializes missing/empty files cleanly.
    """
    data: dict[str, Any]
    if path.exists():
        raw = path.read_text(encoding="utf-8")
        if not raw.strip():
            data = {}
        else:
            try:
                parsed = json.loads(raw)
            except json.JSONDecodeError as exc:
                return False, f"refused to modify invalid JSON at {path}: {exc}"
            if not isinstance(parsed, dict):
                return False, f"refused to modify non-object JSON at {path}"
            data = parsed
    else:
        if remove:
            return True, f"already absent ({path})"
        data = {}

    servers = data.get("mcpServers")
    if servers is None:
        servers = {}
    elif not isinstance(servers, dict):
        return False, f"mcpServers in {path} is not a JSON object"

    if remove:
        if server_key not in servers:
            return True, f"not registered ({path})"
        servers.pop(server_key, None)
        data["mcpServers"] = servers
        _write_private_json_atomic(path, data)
        return True, f"removed {server_key} from {path}"

    servers[server_key] = server_entry
    data["mcpServers"] = servers
    _write_private_json_atomic(path, data)
    return True, f"registered {server_key} in {path}"


def _validate_toml_if_supported(content: str, label: str) -> tuple[bool, str]:
    try:
        import tomllib  # Python 3.11+
    except ImportError:
        return True, ""
    try:
        tomllib.loads(content)
        return True, ""
    except Exception as exc:
        return False, f"invalid TOML in {label}: {exc}"


_CODEX_GSB_SECTION_RE = re.compile(
    r"(?ms)^\[mcp_servers\.(?:\"gsb-agent\"|'gsb-agent'|gsb-agent)(?:\.[^\]]+)?\][^\n]*\n.*?(?=^\[|\Z)"
)


def _update_codex_toml_config(
    path: Path,
    *,
    command: str,
    remove: bool,
) -> tuple[bool, str]:
    """Safely insert/update or remove `[mcp_servers."gsb-agent"]` (and any subtables) in Codex `config.toml`."""
    existing = path.read_text(encoding="utf-8") if path.exists() else ""
    if existing.strip():
        ok_orig, err_orig = _validate_toml_if_supported(existing, str(path))
        if not ok_orig:
            return False, f"refused to modify {err_orig}"

    if remove:
        if not path.exists() or not _CODEX_GSB_SECTION_RE.search(existing):
            return True, f"not registered ({path})"
        cleaned = _CODEX_GSB_SECTION_RE.sub("", existing).rstrip()
        cleaned = (cleaned + "\n") if cleaned else ""
        ok_new, err_new = _validate_toml_if_supported(cleaned, str(path))
        if not ok_new:
            return False, f"aborted write ({err_new})"
        _write_private_text_atomic(path, cleaned)
        return True, f"removed [mcp_servers.gsb-agent] from {path}"

    escaped_cmd = command.replace("\\", "\\\\").replace('"', '\\"')
    block = (
        '[mcp_servers."gsb-agent"]\n'
        f'command = "{escaped_cmd}"\n'
        'args = ["agent", "mcp"]\n'
    )
    if _CODEX_GSB_SECTION_RE.search(existing):
        replaced = {"done": False}
        def _repl(_match: re.Match) -> str:
            if not replaced["done"]:
                replaced["done"] = True
                return block + "\n"
            return ""
        updated = _CODEX_GSB_SECTION_RE.sub(_repl, existing)
    else:
        sep = "\n\n" if existing.strip() else ""
        updated = existing.rstrip() + sep + block
    updated = updated.rstrip() + "\n"
    ok_new, err_new = _validate_toml_if_supported(updated, str(path))
    if not ok_new:
        return False, f"aborted write ({err_new})"
    _write_private_text_atomic(path, updated)
    return True, f'registered [mcp_servers."gsb-agent"] in {path}'


def _strip_jsonc(text: str) -> str:
    """Strip `//` and `/* ... */` comments plus trailing commas from JSONC while respecting strings."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_str = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    no_comments = "".join(out)
    # Remove trailing commas before `}` or `]` outside strings.
    cleaned: list[str] = []
    i = 0
    m = len(no_comments)
    in_str = False
    escaped = False
    while i < m:
        ch = no_comments[i]
        if in_str:
            cleaned.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            cleaned.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < m and no_comments[j] in " \t\r\n":
                j += 1
            if j < m and no_comments[j] in "}]":
                i += 1
                continue
        cleaned.append(ch)
        i += 1
    return "".join(cleaned)


def _parse_jsonc(text: str) -> dict[str, Any]:
    stripped = _strip_jsonc(text).strip()
    if not stripped:
        return {}
    parsed = json.loads(stripped)
    if not isinstance(parsed, dict):
        raise ValueError("top-level JSONC value is not an object")
    return parsed


def _find_jsonc_object_span(text: str, key: str, start: int = 0, end: int | None = None) -> tuple[int, int, int] | None:
    """Locate `"<key>": { ... }` inside a JSONC object span, returning `(key_start, open_brace, close_brace)`."""
    limit = len(text) if end is None else end
    i = start
    depth = 0
    in_str = False
    escaped = False
    while i < limit:
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == "/" and i + 1 < limit and text[i + 1] == "/":
            i += 2
            while i < limit and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < limit and text[i + 1] == "*":
            i += 2
            while i + 1 < limit and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        if ch == "{":
            depth += 1
            i += 1
            continue
        if ch == "}":
            depth -= 1
            if depth <= 0:
                return None
            i += 1
            continue
        if ch == '"':
            str_start = i
            i += 1
            esc = False
            while i < limit:
                c2 = text[i]
                if esc:
                    esc = False
                elif c2 == "\\":
                    esc = True
                elif c2 == '"':
                    break
                i += 1
            str_end = i
            i += 1
            if depth == 1:
                try:
                    decoded = json.loads(text[str_start : str_end + 1])
                except Exception:
                    decoded = None
                if decoded == key:
                    # Skip whitespace/comments to `:` then `{`.
                    j = i
                    while j < limit:
                        if text[j] in " \t\r\n":
                            j += 1
                        elif text[j : j + 2] == "//":
                            j = text.find("\n", j)
                            j = limit if j < 0 else j + 1
                        elif text[j : j + 2] == "/*":
                            k = text.find("*/", j + 2)
                            j = limit if k < 0 else k + 2
                        else:
                            break
                    if j < limit and text[j] == ":":
                        j += 1
                        while j < limit:
                            if text[j] in " \t\r\n":
                                j += 1
                            elif text[j : j + 2] == "//":
                                j = text.find("\n", j)
                                j = limit if j < 0 else j + 1
                            elif text[j : j + 2] == "/*":
                                k = text.find("*/", j + 2)
                                j = limit if k < 0 else k + 2
                            else:
                                break
                        if j < limit and text[j] == "{":
                            open_b = j
                            d2 = 0
                            in_s2 = False
                            esc2 = False
                            k = open_b
                            while k < limit:
                                c3 = text[k]
                                if in_s2:
                                    if esc2:
                                        esc2 = False
                                    elif c3 == "\\":
                                        esc2 = True
                                    elif c3 == '"':
                                        in_s2 = False
                                    k += 1
                                    continue
                                if c3 == "/" and k + 1 < limit and text[k + 1] == "/":
                                    k += 2
                                    while k < limit and text[k] != "\n":
                                        k += 1
                                    continue
                                if c3 == "/" and k + 1 < limit and text[k + 1] == "*":
                                    k += 2
                                    while k + 1 < limit and not (text[k] == "*" and text[k + 1] == "/"):
                                        k += 1
                                    k += 2
                                    continue
                                if c3 == '"':
                                    in_s2 = True
                                elif c3 == "{":
                                    d2 += 1
                                elif c3 == "}":
                                    d2 -= 1
                                    if d2 == 0:
                                        return str_start, open_b, k
                                k += 1
            continue
        i += 1
    return None


def _find_jsonc_root_object_bounds(text: str) -> tuple[int, int] | None:
    """Locate the top-level `{ ... }` bounds in JSONC while ignoring comments and strings."""
    i = 0
    n = len(text)
    depth = 0
    root_open = -1
    in_str = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            if depth == 0:
                root_open = i
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0 and root_open >= 0:
                return root_open, i
            if depth < 0:
                return None
        i += 1
    return None


def _last_jsonc_token_end(text: str, start: int, end: int) -> int:
    """Return index right after the last non-whitespace, non-comment token in `text[start:end]`."""
    i = start
    last_end = start
    in_str = False
    escaped = False
    while i < end:
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            last_end = i
            continue
        if ch in " \t\r\n":
            i += 1
            continue
        if ch == "/" and i + 1 < end and text[i + 1] == "/":
            i += 2
            while i < end and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < end and text[i + 1] == "*":
            i += 2
            while i + 1 < end and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        if ch == '"':
            in_str = True
        i += 1
        last_end = i
    return last_end


def _update_opencode_jsonc_config(
    path: Path,
    *,
    command: str,
    remove: bool,
) -> tuple[bool, str]:
    """Comment-preserving JSONC updater for OpenCode (`opencode.jsonc` / `opencode.json`).

    Supports both OpenCode v1 (`mcp.<name>`) and v2 (`mcp.servers.<name>`).
    """
    existing = path.read_text(encoding="utf-8") if path.exists() else ""
    if existing.strip():
        try:
            parsed = _parse_jsonc(existing)
        except Exception as exc:
            return False, f"refused to modify invalid JSONC at {path}: {exc}"
    else:
        if remove:
            return True, f"already absent ({path})"
        parsed = {}

    # Determine whether this file uses v2 (`mcp.servers`) or v1 (`mcp`).
    mcp_obj = parsed.get("mcp") if isinstance(parsed.get("mcp"), dict) else {}
    uses_v2_servers = isinstance(mcp_obj.get("servers"), dict)
    has_entry = (
        isinstance(mcp_obj.get("servers"), dict) and "gsb-agent" in mcp_obj["servers"]
    ) or ("gsb-agent" in mcp_obj)

    if remove:
        if not has_entry:
            return True, f"not registered ({path})"
    entry_dict: dict[str, Any] = {
        "type": "local",
        "command": [command, "agent", "mcp"],
    }
    if not uses_v2_servers:
        entry_dict["enabled"] = True

    # Fast path for plain empty/new files.
    if not existing.strip():
        doc = {"mcp": {"gsb-agent": entry_dict}}
        _write_private_json_atomic(path, doc)
        return True, f"registered gsb-agent in {path}"

    # Comment-preserving splice inside the target JSONC object.
    root_bounds = _find_jsonc_root_object_bounds(existing)
    if not root_bounds:
        return False, f"refused to modify malformed JSONC at {path}"
    root_open, root_close = root_bounds

    mcp_span = _find_jsonc_object_span(existing, "mcp", root_open, root_close + 1)
    target_span = mcp_span
    if mcp_span and uses_v2_servers:
        srv_span = _find_jsonc_object_span(existing, "servers", mcp_span[1], mcp_span[2] + 1)
        if srv_span:
            target_span = srv_span

    if remove:
        if not target_span:
            return True, f"not registered ({path})"
        key_span = _find_jsonc_object_span(existing, "gsb-agent", target_span[1], target_span[2] + 1)
        if not key_span:
            return True, f"not registered ({path})"
        k_start, _k_open, k_close = key_span
        # Expand removal slice to eat trailing comma + newline or leading comma.
        del_start = k_start
        while del_start > target_span[1] + 1 and existing[del_start - 1] in " \t":
            del_start -= 1
        del_end = k_close + 1
        while del_end < target_span[2] and existing[del_end] in " \t":
            del_end += 1
        if del_end < target_span[2] and existing[del_end] == ",":
            del_end += 1
            if del_end < target_span[2] and existing[del_end] == "\r":
                del_end += 1
            if del_end < target_span[2] and existing[del_end] == "\n":
                del_end += 1
        else:
            # Trailing entry without trailing comma: eat preceding comma if any.
            p = del_start - 1
            while p > target_span[1] and existing[p] in " \t\r\n":
                p -= 1
            if p > target_span[1] and existing[p] == ",":
                del_start = p
            if del_end < target_span[2] and existing[del_end] == "\r":
                del_end += 1
            if del_end < target_span[2] and existing[del_end] == "\n":
                del_end += 1
        updated = existing[:del_start] + existing[del_end:]
        try:
            _parse_jsonc(updated)
        except Exception as exc:
            return False, f"aborted JSONC removal at {path}: {exc}"
        _write_private_text_atomic(path, updated)
        return True, f"removed gsb-agent from {path}"

    # Insert or update gsb-agent entry.
    indent = "      " if uses_v2_servers else "    "
    entry_lines = json.dumps(entry_dict, ensure_ascii=False, indent=2).splitlines()
    formatted_val = "\n".join(
        [entry_lines[0]] + [indent + ln for ln in entry_lines[1:]]
    )
    formatted_prop = f'{indent}"gsb-agent": {formatted_val}'

    if target_span:
        key_span = _find_jsonc_object_span(existing, "gsb-agent", target_span[1], target_span[2] + 1)
        if key_span:
            updated = existing[: key_span[0]] + formatted_prop.lstrip() + existing[key_span[2] + 1 :]
        else:
            # Insert before closing brace of target_span (splice comma before trailing comments).
            close_pos = target_span[2]
            inner = existing[target_span[1] + 1 : close_pos]
            has_other = bool(_strip_jsonc(inner).strip())
            closing_indent = "    " if uses_v2_servers else "  "
            if has_other:
                tok_end = _last_jsonc_token_end(existing, target_span[1] + 1, close_pos)
                needs_comma = tok_end > target_span[1] + 1 and existing[tok_end - 1] != ","
                before = existing[:tok_end] + ("," if needs_comma else "") + existing[tok_end:close_pos].rstrip()
            else:
                before = existing[:close_pos].rstrip()
            updated = before + "\n" + formatted_prop + "\n" + closing_indent + existing[close_pos:]
    else:
        # No top-level `mcp` block yet -> append inside root object (splice comma before trailing comments).
        has_other = bool(_strip_jsonc(existing[root_open + 1 : root_close]).strip())
        if has_other:
            tok_end = _last_jsonc_token_end(existing, root_open + 1, root_close)
            needs_comma = tok_end > root_open + 1 and existing[tok_end - 1] != ","
            before = existing[:tok_end] + ("," if needs_comma else "") + existing[tok_end:root_close].rstrip()
        else:
            before = existing[:root_close].rstrip()
        mcp_block = f'  "mcp": {{\n{formatted_prop}\n  }}'
        updated = before + "\n" + mcp_block + "\n" + existing[root_close:]

    try:
        _parse_jsonc(updated)
    except Exception as exc:
        return False, f"aborted JSONC write at {path}: {exc}"
    _write_private_text_atomic(path, updated)
    return True, f"registered gsb-agent in {path}"


def _update_zcode_json_config(
    path: Path,
    *,
    server_key: str,
    server_entry: dict[str, Any],
    remove: bool,
) -> tuple[bool, str]:
    """Safely insert/update or remove `mcp.servers[server_key]` in ZCode's `config.json`."""
    data: dict[str, Any]
    if path.exists():
        raw = path.read_text(encoding="utf-8")
        if not raw.strip():
            data = {}
        else:
            try:
                parsed = json.loads(raw)
            except json.JSONDecodeError as exc:
                return False, f"refused to modify invalid JSON at {path}: {exc}"
            if not isinstance(parsed, dict):
                return False, f"refused to modify non-object JSON at {path}"
            data = parsed
    else:
        if remove:
            return True, f"already absent ({path})"
        data = {}

    mcp_obj = data.get("mcp")
    if mcp_obj is None:
        mcp_obj = {}
    elif not isinstance(mcp_obj, dict):
        return False, f"mcp in {path} is not a JSON object"

    servers = mcp_obj.get("servers")
    if servers is None:
        servers = {}
    elif not isinstance(servers, dict):
        return False, f"mcp.servers in {path} is not a JSON object"

    if remove:
        if server_key not in servers:
            return True, f"not registered ({path})"
        servers.pop(server_key, None)
        mcp_obj["servers"] = servers
        data["mcp"] = mcp_obj
        _write_private_json_atomic(path, data)
        return True, f"removed {server_key} from {path}"

    servers[server_key] = server_entry
    mcp_obj["servers"] = servers
    data["mcp"] = mcp_obj
    _write_private_json_atomic(path, data)
    return True, f"registered {server_key} in {path}"


_DSH_SENTINEL_RE = re.compile(
    r"(?ms)^# >>> gsb-agent >>>\n.*?^# <<< gsb-agent <<<\n?"
)
_DSH_EXISTING_MCP_RE = re.compile(
    r"(?m)^\s*(?:-\s*)?(?:id:\s*[\"']?mcp-gsb-agent[\"']?|serverName:\s*[\"']?gsb-agent[\"']?)\s*$"
)


def _update_dsh_cordis_patch(
    path: Path,
    *,
    command: str,
    remove: bool,
) -> tuple[bool, str]:
    """Safely insert/update or remove a sentinel-delimited `@deepseek-ai/dsh-mcp-client` block
    in DeepSeek Harness's global `~/.dsh/cordis.patch.yml` (preserves user patches & `!!js` tags).
    """
    existing = path.read_text(encoding="utf-8") if path.exists() else ""

    if remove:
        if not path.exists() or not _DSH_SENTINEL_RE.search(existing):
            return True, f"not registered ({path})"
        cleaned = _DSH_SENTINEL_RE.sub("", existing).rstrip()
        cleaned = (cleaned + "\n") if cleaned else "[]\n"
        _write_private_text_atomic(path, cleaned)
        return True, f"removed mcp-gsb-agent from {path}"

    quoted_cmd = json.dumps(command, ensure_ascii=False)
    block = (
        "# >>> gsb-agent >>>\n"
        "- insert:\n"
        "    - id: mcp-gsb-agent\n"
        '      name: "@deepseek-ai/dsh-mcp-client"\n'
        "      config:\n"
        "        serverName: gsb-agent\n"
        "        transport: stdio\n"
        f"        command: {quoted_cmd}\n"
        '        args: ["agent", "mcp"]\n'
        "# <<< gsb-agent <<<\n"
    )
    if _DSH_SENTINEL_RE.search(existing):
        updated = _DSH_SENTINEL_RE.sub(lambda _: block, existing, count=1)
    else:
        non_comment_lines = [
            ln.strip() for ln in existing.splitlines() if ln.strip() and not ln.strip().startswith("#")
        ]
        if not non_comment_lines or non_comment_lines == ["[]"]:
            comment_header = "\n".join(
                ln for ln in existing.splitlines() if ln.strip().startswith("#")
            ).rstrip()
            updated = (comment_header + "\n" + block) if comment_header else block
        else:
            updated = existing.rstrip() + "\n" + block
    _write_private_text_atomic(path, updated)
    return True, f"registered mcp-gsb-agent in {path}"


def _resolve_opencode_config_path(home: Path) -> Path:
    cfg_dir = home / ".config" / "opencode"
    jsonc = cfg_dir / "opencode.jsonc"
    jsn = cfg_dir / "opencode.json"
    if jsonc.is_file():
        return jsonc
    if jsn.is_file():
        return jsn
    return jsonc


def _resolve_trae_config_path(home: Path) -> Path:
    app_support = home / "Library" / "Application Support"
    trae_intl = app_support / "Trae"
    trae_cn = app_support / "Trae CN"
    intl_cfg = trae_intl / "User" / "mcp.json"
    cn_cfg = trae_cn / "User" / "mcp.json"
    if intl_cfg.is_file():
        return intl_cfg
    if cn_cfg.is_file():
        return cn_cfg
    if trae_intl.exists():
        return intl_cfg
    if trae_cn.exists():
        return cn_cfg
    return intl_cfg


def _spec_detected(spec: dict[str, Any]) -> bool:
    detect_raw = spec["detect"]
    detect_paths = detect_raw if isinstance(detect_raw, (list, tuple)) else [detect_raw]
    if any(p.exists() for p in detect_paths):
        return True
    return spec["mcp_path"].exists()


def _harness_specs(home: Path, *, home_overridden: bool = False) -> dict[str, dict[str, Any]]:
    """Finite, stable Tier-1 registry of mainstream international & Chinese macOS AI coding harnesses."""
    app_support = home / "Library" / "Application Support"
    if home_overridden:
        gemini_store = app_support / "com.google.GeminiMacOS" / "Data" / "custom-local-mcp-servers.store"
        data_dir = app_support / "gemini-shell-bridge"
        gemini_detect = [gemini_store, home / "Applications" / "Gemini.app"]
    else:
        data_dir = config.DATA_DIR
        gemini_detect = [
            config.GEMINI_STORE,
            Path("/Applications/Gemini.app"),
            home / "Applications" / "Gemini.app",
        ]
    gemini_skill_state = data_dir / "gemini-agent-skill-state.json"
    return {
        "gemini_app": {
            "name": "Gemini Mac App",
            "detect": gemini_detect,
            "mcp_kind": "skill_only",
            "mcp_path": gemini_skill_state,
            "skill_path": gemini_skill_state,
        },
        "claude": {
            "name": "Claude Code",
            "detect": [home / ".claude", home / ".claude.json"],
            "mcp_kind": "json",
            "mcp_path": home / ".claude.json",
            "skill_path": home / ".claude" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "codex": {
            "name": "Codex",
            "detect": [home / ".codex"],
            "mcp_kind": "toml",
            "mcp_path": home / ".codex" / "config.toml",
            "skill_path": home / ".agents" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "antigravity": {
            "name": "Antigravity",
            "detect": [home / ".gemini" / "antigravity"],
            "mcp_kind": "json",
            "mcp_path": home / ".gemini" / "antigravity" / "mcp_config.json",
            "skill_path": home / ".agents" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "opencode": {
            "name": "OpenCode",
            "detect": [home / ".config" / "opencode"],
            "mcp_kind": "opencode_jsonc",
            "mcp_path": _resolve_opencode_config_path(home),
            "skill_path": home / ".agents" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "cursor": {
            "name": "Cursor",
            "detect": [home / ".cursor"],
            "mcp_kind": "json",
            "mcp_path": home / ".cursor" / "mcp.json",
            "skill_path": home / ".cursor" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "zcode": {
            "name": "ZCode",
            "detect": [home / ".zcode", app_support / "ZCode"],
            "mcp_kind": "zcode_json",
            "mcp_path": home / ".zcode" / "cli" / "config.json",
            "skill_path": home / ".zcode" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "dsh": {
            "name": "DeepSeek Harness",
            "detect": [home / ".dsh"],
            "mcp_kind": "dsh_yaml",
            "mcp_path": home / ".dsh" / "cordis.patch.yml",
            "skill_path": home / ".agents" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "codebuddy": {
            "name": "CodeBuddy",
            "detect": [home / ".codebuddy", app_support / "CodeBuddyExtension"],
            "mcp_kind": "json",
            "mcp_path": home / ".codebuddy" / ".mcp.json",
            "skill_path": home / ".codebuddy" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "qwen_code": {
            "name": "Qwen Code",
            "detect": [home / ".qwen"],
            "mcp_kind": "json",
            "mcp_path": home / ".qwen" / "settings.json",
            "skill_path": home / ".agents" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "kimi_code": {
            "name": "Kimi Code",
            "detect": [home / ".kimi-code"],
            "mcp_kind": "json",
            "mcp_path": home / ".kimi-code" / "mcp.json",
            "skill_path": home / ".agents" / "skills" / "gsb-agent" / "SKILL.md",
        },
        "trae": {
            "name": "Trae",
            "detect": [app_support / "Trae", app_support / "Trae CN", home / ".trae"],
            "mcp_kind": "json",
            "mcp_path": _resolve_trae_config_path(home),
            "skill_path": home / ".trae" / "skills" / "gsb-agent" / "SKILL.md",
        },
    }


def _client_has_gsb_agent_mcp(spec: dict[str, Any]) -> bool:
    mcp_path: Path = spec["mcp_path"]
    kind = spec["mcp_kind"]
    if kind == "dsh_yaml":
        candidates = [mcp_path]
        profiles_dir = mcp_path.parent / "profiles"
        if profiles_dir.is_dir():
            for child in profiles_dir.iterdir():
                p = child / "cordis.patch.yml"
                if p.is_file():
                    candidates.append(p)
        for p in candidates:
            if not p.is_file():
                continue
            try:
                raw = p.read_text(encoding="utf-8")
            except OSError:
                continue
            if _DSH_SENTINEL_RE.search(raw) or _DSH_EXISTING_MCP_RE.search(raw):
                return True
        return False

    if not mcp_path.is_file():
        return False
    try:
        raw = mcp_path.read_text(encoding="utf-8")
    except OSError:
        return False
    if kind == "json":
        try:
            data = json.loads(raw) if raw.strip() else {}
            servers = data.get("mcpServers") if isinstance(data, dict) else None
            return isinstance(servers, dict) and "gsb-agent" in servers
        except Exception:
            return False
    if kind == "zcode_json":
        try:
            data = json.loads(raw) if raw.strip() else {}
            mcp = data.get("mcp") if isinstance(data, dict) else None
            servers = mcp.get("servers") if isinstance(mcp, dict) else None
            return isinstance(servers, dict) and "gsb-agent" in servers
        except Exception:
            return False
    if kind == "opencode_jsonc":
        try:
            data = _parse_jsonc(raw) if raw.strip() else {}
            mcp = data.get("mcp") if isinstance(data, dict) else None
            if not isinstance(mcp, dict):
                return False
            if "gsb-agent" in mcp:
                return True
            servers = mcp.get("servers")
            return isinstance(servers, dict) and "gsb-agent" in servers
        except Exception:
            return False
    return bool(_CODEX_GSB_SECTION_RE.search(raw))


def universal_mcp_snippet(gsb_command: str | None = None) -> str:
    """Standard stdio MCP JSON snippet for any unlisted harness (Windsurf, Zed, Cline, Kiro, etc.)."""
    cmd_path = gsb_command or _resolve_gsb_command_path()
    return json.dumps(
        {"mcpServers": {"gsb-agent": {"command": cmd_path, "args": ["agent", "mcp"]}}},
        ensure_ascii=False,
        indent=2,
    )


def _gemini_agent_skill_installed(state_path: Path) -> bool:
    if not state_path.is_file():
        return False
    try:
        obj = json.loads(state_path.read_text(encoding="utf-8"))
        return isinstance(obj, dict) and obj.get("installed") is True
    except Exception:
        return False


def inspect_harnesses(
    *,
    home_dir: Path | None = None,
    gsb_command: str | None = None,
) -> dict[str, Any]:
    """Read-only inspection of installed AI harnesses and `gsb-agent` registration status."""
    home = home_dir or Path.home()
    cmd_path = gsb_command or _resolve_gsb_command_path()
    specs = _harness_specs(home, home_overridden=(home_dir is not None))
    items: list[dict[str, Any]] = []
    for hid, spec in specs.items():
        detected = _spec_detected(spec)
        if spec["mcp_kind"] == "skill_only":
            mcp_reg = False
            skill_ok = _gemini_agent_skill_installed(spec["skill_path"])
            registered = skill_ok
        else:
            mcp_reg = _client_has_gsb_agent_mcp(spec)
            skill_ok = spec["skill_path"].is_file()
            registered = mcp_reg and skill_ok
        items.append(
            {
                "id": hid,
                "name": spec["name"],
                "detected": detected,
                "mcp_registered": mcp_reg,
                "skill_installed": skill_ok,
                "registered": registered,
                "mcp_path": str(spec["mcp_path"]),
                "skill_path": str(spec["skill_path"]),
            }
        )
    return {
        "ok": True,
        "command": f"{cmd_path} agent mcp",
        "universal_snippet": universal_mcp_snippet(cmd_path),
        "harnesses": items,
    }


def _sync_skill_file(dest_skill: Path, *, remove: bool) -> tuple[bool, str]:
    if remove:
        if dest_skill.parent.is_dir() and dest_skill.parent.name == "gsb-agent":
            shutil.rmtree(dest_skill.parent, ignore_errors=True)
            return True, f"removed skill {dest_skill.parent}"
        return True, f"skill already absent ({dest_skill})"
    src = _skill_source_path()
    dest_skill.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest_skill.with_name(f".SKILL.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    shutil.copy2(src, tmp)
    os.replace(tmp, dest_skill)
    return True, f"installed skill at {dest_skill}"


def refresh_installed_harness_skills(*, home_dir: Path | None = None) -> dict[str, Any]:
    """Silently refresh already-installed `gsb-agent/SKILL.md` files for external harnesses (never installs new ones)."""
    home = home_dir or Path.home()
    src = _skill_source_path()
    src_sha = hashlib.sha256(src.read_bytes()).hexdigest()
    specs = _harness_specs(home, home_overridden=(home_dir is not None))
    seen: set[Path] = set()
    updated: list[str] = []
    up_to_date: list[str] = []
    for spec in specs.values():
        if spec["mcp_kind"] == "skill_only":
            continue
        skill_path: Path = spec["skill_path"]
        if skill_path in seen or not skill_path.is_file():
            continue
        seen.add(skill_path)
        try:
            cur_sha = hashlib.sha256(skill_path.read_bytes()).hexdigest()
        except OSError:
            cur_sha = ""
        if cur_sha == src_sha:
            up_to_date.append(str(skill_path))
        else:
            _sync_skill_file(skill_path, remove=False)
            updated.append(str(skill_path))
    return {"ok": True, "updated": updated, "up_to_date": up_to_date}


def setup_harnesses(
    *,
    clients: list[str] | None = None,
    remove: bool = False,
    home_dir: Path | None = None,
    gsb_command: str | None = None,
) -> dict[str, Any]:
    """Auto-detect installed AI harnesses and register/remove `gsb-agent` MCP + thin Skill."""
    home = home_dir or Path.home()
    cmd_path = gsb_command or _resolve_gsb_command_path()
    all_targets = _harness_specs(home, home_overridden=(home_dir is not None))

    if clients and "all" not in clients:
        selected = [c for c in clients if c in all_targets]
    elif clients and "all" in clients:
        selected = list(all_targets.keys())
    else:
        selected = [
            name
            for name, spec in all_targets.items()
            if _spec_detected(spec)
        ]
        if not selected:
            # Default to Antigravity/shared skills directory if nothing detected yet.
            selected = ["antigravity"]

    server_entry = {"command": cmd_path, "args": ["agent", "mcp"]}
    results: dict[str, Any] = {}
    synced_skills: set[Path] = set()
    skill_only_outcomes: dict[str, tuple[bool, str]] = {}
    all_ok = True

    # First pass: update/remove all selected MCP configs so shared-skill checks see post-update state.
    mcp_outcomes: dict[str, tuple[bool, str]] = {}
    for name in selected:
        spec = all_targets[name]
        kind = spec["mcp_kind"]
        if kind == "skill_only":
            if remove:
                spec["skill_path"].unlink(missing_ok=True)
                mcp_outcomes[name] = (True, "skill-only (no MCP)")
                skill_only_outcomes[name] = (
                    True,
                    "removed local sync state (delete gsb-agent in Gemini Customize -> Skills if desired)",
                )
            else:
                sync_res = invoke_app_subcommand("sync-skill", ["--skill", "gsb-agent"], timeout=45.0)
                sync_ok = bool(sync_res.get("ok"))
                sync_msg = str(sync_res.get("message") or sync_res.get("status") or ("synced" if sync_ok else "sync failed"))
                mcp_outcomes[name] = (True, "skill-only (no MCP)")
                skill_only_outcomes[name] = (sync_ok, sync_msg)
        elif kind == "json":
            mcp_outcomes[name] = _update_json_mcp_config(
                spec["mcp_path"],
                server_key="gsb-agent",
                server_entry=server_entry,
                remove=remove,
            )
        elif kind == "zcode_json":
            mcp_outcomes[name] = _update_zcode_json_config(
                spec["mcp_path"],
                server_key="gsb-agent",
                server_entry=server_entry,
                remove=remove,
            )
        elif kind == "opencode_jsonc":
            mcp_outcomes[name] = _update_opencode_jsonc_config(
                spec["mcp_path"],
                command=cmd_path,
                remove=remove,
            )
        elif kind == "dsh_yaml":
            mcp_outcomes[name] = _update_dsh_cordis_patch(
                spec["mcp_path"],
                command=cmd_path,
                remove=remove,
            )
        else:
            mcp_outcomes[name] = _update_codex_toml_config(
                spec["mcp_path"],
                command=cmd_path,
                remove=remove,
            )

    # Second pass: sync/remove Skill files, preserving shared skill directories if another client still uses them.
    for name in selected:
        spec = all_targets[name]
        mcp_ok, mcp_msg = mcp_outcomes[name]
        if spec["mcp_kind"] == "skill_only":
            skill_ok, skill_msg = skill_only_outcomes[name]
            ok = mcp_ok and skill_ok
            if not ok:
                all_ok = False
            results[name] = {
                "ok": ok,
                "mcp_ok": mcp_ok,
                "skill_ok": skill_ok,
                "mcp": mcp_msg,
                "skill": skill_msg,
            }
            continue
        skill_path: Path = spec["skill_path"]
        if skill_path in synced_skills:
            skill_ok, skill_msg = True, f"shared skill already updated ({skill_path})"
        elif remove and any(
            other_name != name
            and other_spec["mcp_kind"] != "skill_only"
            and other_spec["skill_path"] == skill_path
            and _client_has_gsb_agent_mcp(other_spec)
            for other_name, other_spec in all_targets.items()
        ):
            skill_ok, skill_msg = True, f"kept shared skill {skill_path} (still used by another client)"
            synced_skills.add(skill_path)
        else:
            try:
                skill_ok, skill_msg = _sync_skill_file(skill_path, remove=remove)
                synced_skills.add(skill_path)
            except Exception as exc:
                skill_ok, skill_msg = False, str(exc)

        ok = mcp_ok and skill_ok
        if not ok:
            all_ok = False
        results[name] = {
            "ok": ok,
            "mcp_ok": mcp_ok,
            "skill_ok": skill_ok,
            "mcp": mcp_msg,
            "skill": skill_msg,
        }

    return {
        "ok": all_ok,
        "action": "remove" if remove else "install",
        "command": f"{cmd_path} agent mcp",
        "clients": results,
    }
