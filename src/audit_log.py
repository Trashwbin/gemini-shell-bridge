"""Structured audit logging, private rotating log I/O, redaction, and query helpers.

Provides:
- Hardened private log directory (0700, no symlinks) and log file creation (0600, O_NOFOLLOW)
  that also tightens legacy 0644 files via fchmod.
- Thread-safe + cross-process flock multi-generation rotation:
  * audit.jsonl: 10 MiB x 5 gzip-compressed generations (.1.gz .. .5.gz), 4 KiB max line.
  * diagnostic logs (helper/mcp/remote/approver): 5 MiB x 3 generations (.1 .. .3).
- Zero-persistence & redaction pipeline:
  * encodedUrls -> urlKeys only; env -> envKeys only (max 32); stdin/chars -> byte count + control flags.
  * args redacted first (Bearer, sk-, ghp_, AIza, xox, AKIA, JWT, password=/secret=, URL creds, -H Authorization)
    then truncated (max 8 args, <=256 chars/arg, <=512 total preview + 16-hex argsSha256).
- Streaming reader & statistics helpers for `gsb logs` (supports .gz rotated generations).
"""
from __future__ import annotations

from collections import Counter, deque
from contextlib import contextmanager
from datetime import datetime, timezone
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import sys
import threading
import time

if sys.platform != "win32":
    import fcntl
else:
    fcntl = None  # type: ignore[assignment]

_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
from typing import Any, Iterable, Iterator

from src import config

MAX_AUDIT_LINE_BYTES = 4096
MAX_AUDIT_ARGS = 8
MAX_AUDIT_ARG_CHARS = 256
MAX_AUDIT_ARGS_TOTAL_CHARS = 512
MAX_AUDIT_ENV_KEYS = 32
MAX_REMOTE_IP_CHARS = 64
MAX_REDACT_INPUT_CHARS = 4096

TASK_ID_RE = re.compile(r"\.gsb/tasks/(\d{8}-\d{6}-[0-9a-f]{4})(?:/|$)")
_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]+")

_FORBIDDEN_AUDIT_KEYS = frozenset({
    "encodedUrls",
    "encoded_urls",
    "env",
    "stdin",
    "chars",
    "secret",
    "token",
    "tunnelToken",
    "TUNNEL_TOKEN",
    "authorization",
    "Authorization",
})

# Tightened URL embedded credentials regex (bounded scheme length; only run when "://" is present).
_URL_CRED_RE = re.compile(r"(\b[a-zA-Z][a-zA-Z0-9+.-]{0,15}://)([^/\s:@]+):([^/\s@]+)@")
_URL_CRED_REPL = r"\1\2:[REDACTED]@"

# Standalone HTTP header value redaction (used for split `-H`/`--header` argv items and inline headers).
_STANDALONE_HEADER_RE = re.compile(
    r"(?i)^\s*(Authorization|Proxy-Authorization|X-API-Key|X-Auth-Token|Cookie|Set-Cookie)(\s*:\s*)(.+)$"
)
_STANDALONE_HEADER_REPL = r"\1\2[REDACTED]"

_SENSITIVE_VALUE_FLAGS = frozenset({
    "--password",
    "--passwd",
    "--secret",
    "--token",
    "--api-key",
    "--access-key",
    "--user",
})
_SENSITIVE_SHORT_FLAGS = frozenset({"-u"})
_HEADER_NEXT_FLAGS = frozenset({"-H", "--header"})

_REDACT_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    # HTTP header flags: -H "Authorization: ..." / --header 'X-API-Key: ...' / Cookie: ...
    (
        re.compile(
            r"""(?i)(-H|--header)(\s+)(['"]?)(Authorization|Proxy-Authorization|X-API-Key|X-Auth-Token|Cookie|Set-Cookie)(\s*:\s*)([^'"\r\n]+)\3"""
        ),
        r"\1\2\3\4\5[REDACTED]\3",
    ),
    # Standalone HTTP headers without -H prefix (e.g. Authorization: Basic ..., Cookie: a=1; b=2)
    (
        re.compile(
            r"""(?i)\b(Authorization|Proxy-Authorization|X-API-Key|X-Auth-Token|Cookie|Set-Cookie)(\s*:\s*)([^'"\r\n]+)"""
        ),
        r"\1\2[REDACTED]",
    ),
    # Bare Bearer tokens
    (
        re.compile(r"(?i)\b(Bearer)\s+([A-Za-z0-9._~+/=-]{8,})"),
        r"\1 [REDACTED]",
    ),
    # Known token prefixes & JWTs
    (re.compile(r"\bsk-[A-Za-z0-9_-]{16,}\b"), "[REDACTED]"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}\b"), "[REDACTED]"),
    (re.compile(r"\bAIza[0-9A-Za-z_-]{20,}\b"), "[REDACTED]"),
    (re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"), "[REDACTED]"),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "[REDACTED]"),
    (
        re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"),
        "[REDACTED]",
    ),
    # CLI flag secrets with quoted values (supports spaces inside quotes)
    (
        re.compile(r"""(?i)(--(?:password|passwd|secret|token|api-key|access-key|user)|-u)\s+(['"])([^'"\r\n]{1,256})\2"""),
        r"\1 \2[REDACTED]\2",
    ),
    # CLI flag secrets with unquoted values
    (
        re.compile(r"""(?i)(--(?:password|passwd|secret|token|api-key|access-key|user)|-u)\s+([^\s'"]{4,})"""),
        r"\1 [REDACTED]",
    ),
    # Key-value assignments with quoted values (supports spaces inside quotes)
    (
        re.compile(
            r"""(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|auth|cookie|tunnel_token)(\s*[=:]\s*)(['"])([^'"\r\n]{1,256})\3"""
        ),
        r"\1\2\3[REDACTED]\3",
    ),
    # Key-value assignments with unquoted values
    (
        re.compile(
            r"""(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|auth|cookie|tunnel_token)(\s*[=:]\s*)([^\s'"]{4,})"""
        ),
        r"\1\2[REDACTED]",
    ),
)

_LOCKS_GUARD = threading.Lock()
_PATH_LOCKS: dict[str, threading.Lock] = {}


def _get_path_lock(path: Path) -> threading.Lock:
    key = os.path.realpath(str(path))
    with _LOCKS_GUARD:
        lock = _PATH_LOCKS.get(key)
        if lock is None:
            lock = threading.Lock()
            _PATH_LOCKS[key] = lock
        return lock


def ensure_private_log_dir(path: Path | None = None) -> Path:
    """Create or verify a user-owned, non-symlink 0700 log directory."""
    target = path or config.LOG_DIR
    if target.is_symlink():
        raise PermissionError(f"refusing symlink log directory: {target}")
    if not target.exists():
        target.mkdir(mode=0o700, parents=True, exist_ok=True)
    st = os.lstat(target)
    if not stat.S_ISDIR(st.st_mode):
        raise PermissionError(f"log path is not a directory: {target}")
    if sys.platform != "win32":
        if st.st_uid != os.getuid():
            raise PermissionError(f"log directory owned by unexpected uid {st.st_uid}: {target}")
        os.chmod(target, 0o700)
    return target


def open_private_append(path: Path) -> int:
    """Open a log file for append with O_NOFOLLOW and enforce 0600 permissions."""
    ensure_private_log_dir(path.parent)
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | _O_NOFOLLOW
    fd = os.open(str(path), flags, 0o600)
    if sys.platform != "win32":
        try:
            os.fchmod(fd, 0o600)
        except Exception:
            os.close(fd)
            raise
    return fd


@contextmanager
def _file_flock(path: Path) -> Iterator[None]:
    """Acquire an advisory cross-process flock on `<path>.lock` (0600, O_NOFOLLOW)."""
    ensure_private_log_dir(path.parent)
    lock_path = path.with_name(path.name + ".lock")
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR | _O_NOFOLLOW, 0o600)
    try:
        if sys.platform != "win32":
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
            fcntl.flock(fd, fcntl.LOCK_EX)
        else:
            from src import platform_win

            platform_win.lock_fd_exclusive(fd, nonblocking=False)
        try:
            yield
        finally:
            try:
                if sys.platform != "win32":
                    fcntl.flock(fd, fcntl.LOCK_UN)
                else:
                    from src import platform_win

                    platform_win.unlock_fd(fd)
            except OSError:
                pass
    finally:
        os.close(fd)


def _rotated_path(base: Path, index: int, compress: bool) -> Path:
    suffix = f".{index}.gz" if compress else f".{index}"
    return base.with_name(base.name + suffix)


def _compress_to_private_gz(src: Path, dst: Path) -> None:
    tmp = dst.with_name(f".{dst.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | _O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "wb") as raw_out:
            with gzip.GzipFile(fileobj=raw_out, mode="wb", compresslevel=4) as gz_out:
                with open(src, "rb") as raw_in:
                    while True:
                        chunk = raw_in.read(65536)
                        if not chunk:
                            break
                        gz_out.write(chunk)
        os.replace(tmp, dst)
        try:
            os.chmod(dst, 0o600)
        except OSError:
            pass
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _rotate_locked(
    path: Path,
    max_bytes: int,
    backups: int,
    compress: bool,
    *,
    incoming_bytes: int = 0,
) -> bool:
    if backups < 1:
        return False
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        return False
    if st.st_size <= 0:
        return False
    if incoming_bytes > 0:
        if st.st_size + incoming_bytes <= max_bytes:
            return False
    elif st.st_size < max_bytes:
        return False

    oldest = _rotated_path(path, backups, compress)
    try:
        oldest.unlink(missing_ok=True)
    except OSError:
        pass

    for idx in range(backups - 1, 0, -1):
        src = _rotated_path(path, idx, compress)
        dst = _rotated_path(path, idx + 1, compress)
        if src.exists() and not src.is_symlink():
            try:
                os.replace(src, dst)
            except OSError:
                pass

    if compress:
        staging = path.with_name(f".{path.name}.rot.{os.getpid()}.{secrets.token_hex(4)}.tmp")
        os.replace(path, staging)
        try:
            _compress_to_private_gz(staging, _rotated_path(path, 1, True))
        finally:
            try:
                staging.unlink(missing_ok=True)
            except OSError:
                pass
    else:
        dst1 = _rotated_path(path, 1, False)
        os.replace(path, dst1)
        try:
            os.chmod(dst1, 0o600)
        except OSError:
            pass
    return True


def rotate_file(
    path: Path,
    max_bytes: int = config.MAX_LOG_BYTES,
    backups: int = 3,
    compress: bool = False,
) -> bool:
    """Thread-safe + cross-process locked multi-generation log rotation."""
    tlock = _get_path_lock(path)
    with tlock:
        try:
            st = os.lstat(path)
        except OSError:
            return False
        if st.st_size < max_bytes:
            return False
        with _file_flock(path):
            return _rotate_locked(path, max_bytes=max_bytes, backups=backups, compress=compress)


def _write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    written = 0
    while written < len(data):
        n = os.write(fd, view[written:])
        if n <= 0:
            break
        written += n


def append_line(
    path: Path,
    line: str,
    *,
    max_bytes: int = config.MAX_LOG_BYTES,
    backups: int = 3,
    compress: bool = False,
) -> None:
    """Append a single UTF-8 line to `path` with 0700/0600 permissions and locked rotation."""
    if not line.endswith("\n"):
        line = line + "\n"
    raw = line.encode("utf-8", errors="replace")

    tlock = _get_path_lock(path)
    with tlock:
        with _file_flock(path):
            fd = open_private_append(path)
            try:
                st = os.fstat(fd)
                if st.st_size > 0 and st.st_size + len(raw) > max_bytes:
                    os.close(fd)
                    fd = -1
                    _rotate_locked(
                        path,
                        max_bytes=max_bytes,
                        backups=backups,
                        compress=compress,
                        incoming_bytes=len(raw),
                    )
                    fd = open_private_append(path)
                _write_all(fd, raw)
            finally:
                if fd >= 0:
                    os.close(fd)


def write_diag_log(path: Path, msg: str) -> None:
    """Write a timestamped diagnostic log line with 0600 permissions and 5 MiB x 3 rotation."""
    try:
        line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
        append_line(
            path,
            line,
            max_bytes=config.MAX_LOG_BYTES,
            backups=getattr(config, "DIAG_LOG_BACKUPS", 3),
            compress=False,
        )
    except Exception:
        pass


def harden_log_permissions(log_dir: Path | None = None) -> list[str]:
    """Tighten LOG_DIR to 0700 and all regular non-symlink log files inside to 0600."""
    target = log_dir or config.LOG_DIR
    fixed: list[str] = []
    if not target.exists():
        return fixed
    ensure_private_log_dir(target)
    for entry in target.iterdir():
        try:
            st = os.lstat(entry)
        except OSError:
            continue
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            continue
        if (stat.S_IMODE(st.st_mode) & 0o077) != 0:
            try:
                os.chmod(entry, 0o600)
                fixed.append(entry.name)
            except OSError:
                pass
    return fixed


def inspect_log_permissions(log_dir: Path | None = None) -> tuple[bool, list[str]]:
    """Inspect LOG_DIR (0700) and log files (0600). Returns (ok, list_of_issues)."""
    target = log_dir or config.LOG_DIR
    issues: list[str] = []
    if target.is_symlink():
        return False, [f"{target} is a symlink (expected private 0700 directory)"]
    if not target.exists():
        return True, []
    try:
        st = os.lstat(target)
    except OSError as exc:
        return False, [f"cannot stat {target}: {exc}"]
    if not stat.S_ISDIR(st.st_mode):
        return False, [f"{target} is not a directory"]
    if sys.platform == "win32":
        return True, []
    if st.st_uid != os.getuid():
        issues.append(f"{target} owned by uid {st.st_uid} (expected {os.getuid()})")
    dir_mode = stat.S_IMODE(st.st_mode)
    if (dir_mode & 0o077) != 0:
        issues.append(f"{target} mode is {oct(dir_mode)} (expected 0o700)")

    try:
        entries = sorted(target.iterdir(), key=lambda p: p.name)
    except OSError as exc:
        issues.append(f"cannot list {target}: {exc}")
        return False, issues

    for entry in entries:
        if entry.name.endswith(".lock"):
            continue
        try:
            fst = os.lstat(entry)
        except OSError:
            continue
        if stat.S_ISLNK(fst.st_mode):
            issues.append(f"{entry.name} is a symlink")
            continue
        if not stat.S_ISREG(fst.st_mode):
            continue
        fmode = stat.S_IMODE(fst.st_mode)
        if (fmode & 0o077) != 0:
            issues.append(f"{entry.name} mode is {oct(fmode)} (expected 0o600)")

    return len(issues) == 0, issues


# MARK: - Sanitization, Redaction & Attribution Helpers

def collapse_ws(text: str) -> str:
    return _CONTROL_RE.sub(" ", text)


def redact_text(
    text: str,
    *,
    extra_secrets: Iterable[str] = (),
    max_input_chars: int = MAX_REDACT_INPUT_CHARS,
) -> str:
    """Redact common inline credentials/tokens and any explicit extra secrets."""
    out = str(text)
    if max_input_chars > 0 and len(out) > max_input_chars:
        omitted = len(out) - max_input_chars
        out = out[:max_input_chars] + f"...[+{omitted} chars]"
    for sec in extra_secrets:
        if sec and len(sec) >= 4 and sec in out:
            out = out.replace(sec, "[REDACTED]")
    if "://" in out:
        out = _URL_CRED_RE.sub(_URL_CRED_REPL, out)
    for pat, repl in _REDACT_PATTERNS:
        out = pat.sub(repl, out)
    return out


def redact_argv(args: Iterable[str], *, extra_secrets: Iterable[str] = ()) -> list[str]:
    """Redact an argv sequence with cross-element state machine for split flags and HTTP headers."""
    result: list[str] = []
    expect_secret = False
    expect_header = False
    for raw in args:
        cleaned = collapse_ws(str(raw))
        if expect_secret:
            result.append("[REDACTED]")
            expect_secret = False
            continue
        if expect_header:
            expect_header = False
            if len(cleaned) > MAX_REDACT_INPUT_CHARS:
                omitted = len(cleaned) - MAX_REDACT_INPUT_CHARS
                cleaned = cleaned[:MAX_REDACT_INPUT_CHARS] + f"...[+{omitted} chars]"
            header_redacted = _STANDALONE_HEADER_RE.sub(_STANDALONE_HEADER_REPL, cleaned)
            result.append(redact_text(header_redacted, extra_secrets=extra_secrets))
            continue

        stripped = cleaned.strip()
        lower = stripped.lower()
        if lower in _SENSITIVE_VALUE_FLAGS or stripped in _SENSITIVE_SHORT_FLAGS:
            expect_secret = True
            result.append(redact_text(cleaned, extra_secrets=extra_secrets))
        elif stripped in _HEADER_NEXT_FLAGS or lower == "--header":
            expect_header = True
            result.append(redact_text(cleaned, extra_secrets=extra_secrets))
        else:
            result.append(redact_text(cleaned, extra_secrets=extra_secrets))
    return result


def summarize_args(args: list[str] | None, *, extra_secrets: Iterable[str] = ()) -> dict[str, Any]:
    """Redact first, then truncate args (max 8 args, <=256/arg, <=512 total preview + 16-hex sha256)."""
    if not args:
        return {"args": [], "argsCount": 0, "argsBytes": 0, "argsSha256": ""}
    raw_list = [str(a) for a in args]
    args_count = len(raw_list)
    args_bytes = sum(len(a.encode("utf-8", errors="replace")) for a in raw_list)
    sha = hashlib.sha256("\x00".join(raw_list).encode("utf-8", errors="replace")).hexdigest()[:16]

    sanitized_all = redact_argv(raw_list[:MAX_AUDIT_ARGS], extra_secrets=extra_secrets)
    preview: list[str] = []
    used = 0
    truncated_total = args_count > MAX_AUDIT_ARGS
    for item in sanitized_all:
        if len(item) > MAX_AUDIT_ARG_CHARS:
            item = item[: MAX_AUDIT_ARG_CHARS - 3] + "..."
        remaining = MAX_AUDIT_ARGS_TOTAL_CHARS - used
        if remaining <= 0:
            truncated_total = True
            break
        if len(item) > remaining:
            omitted = len(item) - remaining
            cut = max(0, remaining - 16)
            item = item[:cut] + f"...[+{omitted} chars]"
            preview.append(item)
            used = MAX_AUDIT_ARGS_TOTAL_CHARS
            truncated_total = True
            break
        preview.append(item)
        used += len(item)

    res: dict[str, Any] = {
        "args": preview,
        "argsCount": args_count,
        "argsBytes": args_bytes,
        "argsSha256": sha,
    }
    if truncated_total:
        res["argsTruncated"] = True
    return res


def summarize_env_keys(raw_env: dict[str, Any] | None) -> tuple[list[str], bool]:
    """Return only environment variable key names (never values), capped at MAX_AUDIT_ENV_KEYS."""
    if not isinstance(raw_env, dict) or not raw_env:
        return [], False
    keys = [str(k) for k in raw_env.keys()]
    return keys[:MAX_AUDIT_ENV_KEYS], len(keys) > MAX_AUDIT_ENV_KEYS


def summarize_url_keys(raw_encoded_urls: dict[str, Any] | None) -> list[str]:
    """Return only encodedUrls alias keys (never encoded/decoded URL values)."""
    if not isinstance(raw_encoded_urls, dict) or not raw_encoded_urls:
        return []
    return [str(k) for k in raw_encoded_urls.keys()][:MAX_AUDIT_ENV_KEYS]


def summarize_input_bytes(text: str | None) -> dict[str, Any]:
    """Summarize stdin/chars by byte length and control flags only (zero raw content)."""
    if not text:
        return {"bytes": 0, "hasNewline": False, "hasCtrlC": False, "hasCtrlD": False}
    return {
        "bytes": len(text.encode("utf-8", errors="replace")),
        "hasNewline": ("\n" in text) or ("\r" in text),
        "hasCtrlC": "\x03" in text,
        "hasCtrlD": "\x04" in text,
    }


def extract_task_id(cwd: str | None = None, args: list[str] | None = None) -> str | None:
    """Extract a `.gsb/tasks/<task_id>/` identifier from cwd or args if present."""
    if cwd:
        m = TASK_ID_RE.search(str(cwd))
        if m:
            return m.group(1)
    for item in args or ():
        if isinstance(item, str):
            m = TASK_ID_RE.search(item)
            if m:
                return m.group(1)
    return None


def format_iso_timestamp(ts: float | None = None) -> str:
    dt = datetime.fromtimestamp(time.time() if ts is None else ts).astimezone()
    return dt.isoformat(timespec="milliseconds")


def sanitize_audit_record(record: dict[str, Any], *, extra_secrets: Iterable[str] = ()) -> str:
    """Sanitize an audit event dict and serialize to compact JSON guaranteed <= 4 KiB."""
    clean: dict[str, Any] = {
        "v": int(record.get("v") or 1),
        "ts": str(record.get("ts") or format_iso_timestamp()),
    }
    for key, val in record.items():
        if key in ("v", "ts") or key in _FORBIDDEN_AUDIT_KEYS or val is None:
            continue
        if isinstance(val, str):
            val = redact_text(collapse_ws(val), extra_secrets=extra_secrets)
            if key == "error" and len(val) > 512:
                val = val[:509] + "..."
            elif key == "remoteIp":
                val = val[:MAX_REMOTE_IP_CHARS]
        elif key == "args" and isinstance(val, list):
            val = redact_argv([str(x) for x in val[:MAX_AUDIT_ARGS]], extra_secrets=extra_secrets)
        clean[key] = val

    def _dumps(obj: dict[str, Any]) -> str:
        return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))

    line = _dumps(clean)
    if len(line.encode("utf-8")) + 1 <= MAX_AUDIT_LINE_BYTES:
        return line

    # Progressively trim verbose fields to stay strictly within 4 KiB.
    clean["lineTruncated"] = True
    for field, limit in (("args", 2), ("error", 160), ("cwd", 256), ("envKeys", 8), ("urlKeys", 8), ("cmd", 128)):
        if len(_dumps(clean).encode("utf-8")) + 1 <= MAX_AUDIT_LINE_BYTES:
            break
        val = clean.get(field)
        if isinstance(val, list):
            clean[field] = val[:limit]
            if field == "args":
                clean[field] = [str(x)[:64] for x in clean[field]]
        elif isinstance(val, str) and len(val) > limit:
            clean[field] = val[: max(0, limit - 3)] + "..."

    line = _dumps(clean)
    if len(line.encode("utf-8")) + 1 <= MAX_AUDIT_LINE_BYTES:
        return line

    # Final hard fallback: keep only core envelope fields.
    minimal = {
        "v": clean["v"],
        "ts": clean["ts"],
        "event": str(clean.get("event") or "unknown")[:64],
        "transport": str(clean.get("transport") or "direct")[:32],
        "sessionId": str(clean.get("sessionId") or "")[:64] or None,
        "status": str(clean.get("status") or "")[:32] or None,
        "exit": clean.get("exit"),
        "ms": clean.get("ms"),
        "lineTruncated": True,
    }
    minimal = {k: v for k, v in minimal.items() if v is not None}
    return _dumps(minimal)


def resolve_audit_log() -> Path:
    """Resolve active audit.jsonl path, honoring monkeypatches on either AUDIT_LOG or LOG_DIR."""
    audit_path = getattr(config, "AUDIT_LOG", None)
    initial_audit = getattr(config, "_INITIAL_AUDIT_LOG", None)
    if audit_path is not None and audit_path != initial_audit:
        return audit_path
    return config.LOG_DIR / "audit.jsonl"


def write_audit_event(
    event: str,
    *,
    log_path: Path | None = None,
    extra_secrets: Iterable[str] = (),
    **fields: Any,
) -> None:
    """Write a structured audit event line to audit.jsonl (10 MiB x 5 gzip rotation, 0600)."""
    try:
        target = log_path or resolve_audit_log()
        rec: dict[str, Any] = {
            "v": 1,
            "ts": format_iso_timestamp(),
            "event": event,
            **fields,
        }
        line = sanitize_audit_record(rec, extra_secrets=extra_secrets)
        append_line(
            target,
            line,
            max_bytes=getattr(config, "MAX_AUDIT_LOG_BYTES", 10 * 1024 * 1024),
            backups=getattr(config, "AUDIT_LOG_BACKUPS", 5),
            compress=True,
        )
    except Exception:
        pass


# MARK: - Query & Statistics Helpers (`gsb logs`)

def iter_log_files(base_path: Path, *, oldest_first: bool = True) -> list[Path]:
    """Return existing log files including rotated generations (.N.gz, .N, .old) in chronological order."""
    parent = base_path.parent
    if not parent.is_dir():
        return []
    prefix = base_path.name + "."
    numbered: list[tuple[int, Path]] = []
    legacy_old: list[Path] = []
    try:
        for entry in parent.iterdir():
            if entry.is_symlink() or not entry.is_file():
                continue
            name = entry.name
            if name == base_path.name + ".old":
                legacy_old.append(entry)
                continue
            if not name.startswith(prefix):
                continue
            rest = name[len(prefix):]
            if rest.endswith(".gz"):
                rest = rest[:-3]
            if rest.isdigit():
                numbered.append((int(rest), entry))
    except OSError:
        return []

    # Higher generation number = older.
    numbered.sort(key=lambda item: item[0], reverse=True)
    ordered = [p for _, p in numbered] + legacy_old
    if base_path.is_file() and not base_path.is_symlink():
        ordered.append(base_path)
    if not oldest_first:
        ordered.reverse()
    return ordered


def _open_log_text(path: Path):
    if path.name.endswith(".gz"):
        return gzip.open(path, "rt", encoding="utf-8", errors="replace")
    return open(path, "r", encoding="utf-8", errors="replace")


def parse_since(raw: str, *, now: float | None = None) -> float:
    """Parse `--since` window: relative (`30m`, `2h`, `1d`, `90s`) or ISO-8601 date/datetime."""
    text = str(raw or "").strip()
    if not text:
        raise ValueError("--since cannot be empty")
    ref = time.time() if now is None else now
    m = re.fullmatch(r"(\d+)\s*([smhdSMHD])", text)
    if m:
        amount = int(m.group(1))
        unit = m.group(2).lower()
        mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}[unit]
        return ref - (amount * mult)
    iso_text = text[:-1] + "+00:00" if text.endswith("Z") else text
    try:
        dt = datetime.fromisoformat(iso_text)
    except ValueError as exc:
        raise ValueError(f"invalid --since value {raw!r} (examples: 30m, 2h, 1d, 2026-12-27)") from exc
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.now().astimezone().tzinfo)
    return dt.timestamp()


def _record_ts_epoch(rec: dict[str, Any]) -> float | None:
    raw = rec.get("ts")
    if not isinstance(raw, str) or not raw:
        return None
    try:
        iso = raw[:-1] + "+00:00" if raw.endswith("Z") else raw
        dt = datetime.fromisoformat(iso)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.timestamp()
    except ValueError:
        return None


def is_failed_record(rec: dict[str, Any]) -> bool:
    if rec.get("ok") is False:
        return True
    if rec.get("error") or rec.get("errorCode"):
        return True
    if rec.get("event") == "gateway.auth_fail":
        return True
    status = rec.get("status")
    if status in ("signaled", "timed_out"):
        return True
    exit_code = rec.get("exit")
    if isinstance(exit_code, int) and exit_code != 0:
        return True
    return False


def matches_audit_filters(
    rec: dict[str, Any],
    *,
    since_ts: float | None = None,
    transport: str | None = None,
    task_id: str | None = None,
    sid: str | None = None,
    cwd: str | None = None,
    cmd: str | None = None,
    failed: bool = False,
) -> bool:
    if since_ts is not None:
        rts = _record_ts_epoch(rec)
        if rts is None or rts < since_ts:
            return False
    if transport and str(rec.get("transport") or "") != transport:
        return False
    if task_id and str(rec.get("taskId") or "") != task_id:
        return False
    if sid:
        rec_sid = str(rec.get("sessionId") or "")
        if not (rec_sid == sid or rec_sid.startswith(sid)):
            return False
    if cwd:
        rec_cwd = str(rec.get("cwd") or "")
        if not (rec_cwd.startswith(cwd) or cwd in rec_cwd):
            return False
    if cmd:
        needle = cmd.lower()
        hay_cmd = str(rec.get("cmd") or "").lower()
        hay_args = " ".join(str(a) for a in (rec.get("args") or [])).lower()
        if needle not in hay_cmd and needle not in hay_args:
            return False
    if failed and not is_failed_record(rec):
        return False
    return True


def iter_audit_records(
    base_path: Path | None = None,
    *,
    since_ts: float | None = None,
    transport: str | None = None,
    task_id: str | None = None,
    sid: str | None = None,
    cwd: str | None = None,
    cmd: str | None = None,
    failed: bool = False,
) -> Iterator[dict[str, Any]]:
    """Stream audit records across rotated (.gz/plain) and active audit.jsonl files in chronological order."""
    target = base_path or resolve_audit_log()
    for path in iter_log_files(target, oldest_first=True):
        try:
            with _open_log_text(path) as fp:
                for raw_line in fp:
                    line = raw_line.strip()
                    if not line:
                        continue
                    try:
                        rec = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if not isinstance(rec, dict):
                        continue
                    if matches_audit_filters(
                        rec,
                        since_ts=since_ts,
                        transport=transport,
                        task_id=task_id,
                        sid=sid,
                        cwd=cwd,
                        cmd=cmd,
                        failed=failed,
                    ):
                        yield rec
        except OSError:
            continue


def tail_audit_records(
    base_path: Path | None = None,
    *,
    limit: int = 50,
    since_ts: float | None = None,
    transport: str | None = None,
    task_id: str | None = None,
    sid: str | None = None,
    cwd: str | None = None,
    cmd: str | None = None,
    failed: bool = False,
) -> list[dict[str, Any]]:
    """Return up to the last `limit` matching audit records in chronological order."""
    buf: deque[dict[str, Any]] = deque(maxlen=max(1, limit))
    for rec in iter_audit_records(
        base_path,
        since_ts=since_ts,
        transport=transport,
        task_id=task_id,
        sid=sid,
        cwd=cwd,
        cmd=cmd,
        failed=failed,
    ):
        buf.append(rec)
    return list(buf)


def tail_text_lines(base_path: Path, *, limit: int = 50) -> list[str]:
    """Return the last `limit` lines across rotated and current diagnostic log files."""
    buf: deque[str] = deque(maxlen=max(1, limit))
    for path in iter_log_files(base_path, oldest_first=True):
        try:
            with _open_log_text(path) as fp:
                for line in fp:
                    buf.append(line.rstrip("\r\n"))
        except OSError:
            continue
    return list(buf)


def format_audit_record_compact(rec: dict[str, Any]) -> str:
    """Format a single audit record into a compact human-readable one-liner."""
    ts = str(rec.get("ts") or "")
    short_ts = ts[11:19] if len(ts) >= 19 else ts
    event = str(rec.get("event") or "?")
    transport = str(rec.get("transport") or "direct")
    client = str(rec.get("client") or "")
    actor = f"{transport}/{client}" if client else transport
    sid = str(rec.get("sessionId") or "")
    short_sid = sid[:10] if sid else ""
    ms = rec.get("ms")
    ms_str = f"{ms}ms" if isinstance(ms, int) else "-"

    if event == "shell.exec":
        status = str(rec.get("status") or ("err" if rec.get("ok") is False else "?"))
        exit_val = rec.get("exit")
        sig = rec.get("signal")
        outcome = f"exit={exit_val}" if exit_val is not None else (f"sig={sig}" if sig else status)
        cwd = str(rec.get("cwd") or "")
        cmd = str(rec.get("cmd") or "")
        args = rec.get("args") or []
        cmd_str = " ".join([cmd, *[str(a) for a in args]]).strip()
        if len(cmd_str) > 100:
            cmd_str = cmd_str[:97] + "..."
        err = f" err={rec['error']}" if rec.get("error") else ""
        task = f" task={rec['taskId']}" if rec.get("taskId") else ""
        sid_part = f" sid={short_sid}" if short_sid else ""
        return f"{short_ts} {actor}{sid_part}{task} {outcome} {ms_str} {cwd}  {cmd_str}{err}".strip()

    if event == "shell.write":
        action = str(rec.get("action") or "poll")
        status = str(rec.get("status") or ("err" if rec.get("ok") is False else "?"))
        extra: list[str] = []
        if rec.get("charsBytes"):
            extra.append(f"bytes={rec['charsBytes']}")
        if rec.get("controlSignal"):
            extra.append(f"ctl={rec['controlSignal']}")
        if rec.get("resize"):
            extra.append(f"resize={rec['resize']}")
        if rec.get("error"):
            extra.append(f"err={rec['error']}")
        extra_s = (" " + " ".join(extra)) if extra else ""
        return f"{short_ts} {actor} write({action}) sid={short_sid} {status} {ms_str}{extra_s}".strip()

    if event == "shell.exit":
        status = str(rec.get("status") or "exited")
        exit_val = rec.get("exit")
        sig = rec.get("signal")
        outcome = f"exit={exit_val}" if exit_val is not None else (f"sig={sig}" if sig else status)
        cmd = str(rec.get("cmd") or "")
        return f"{short_ts} {actor} exit sid={short_sid} {outcome} total={ms_str} {cmd}".strip()

    if event == "mcp.init":
        ip = f" ip={rec['remoteIp']}" if rec.get("remoteIp") else ""
        ver = str(rec.get("protocolVer") or "")
        return f"{short_ts} {actor} mcp.init proto={ver}{ip}".strip()

    if event == "gateway.auth_fail":
        ip = str(rec.get("remoteIp") or "?")
        method = str(rec.get("method") or "?")
        cnt = rec.get("count", 1)
        return f"{short_ts} remote auth_fail ip={ip} method={method} count={cnt}"

    return f"{short_ts} {actor} {event} {ms_str}".strip()


def compute_audit_stats(records: Iterable[dict[str, Any]]) -> dict[str, Any]:
    """Compute summary statistics over a stream of audit records.

    Deduplicates `shell.exec` and `shell.exit` pairs by `sessionId` (preferring terminal `shell.exit`
    state for outcomes/failures/slowest, and counting `byCmd` on `shell.exec` with fallback to
    `shell.exit` when `shell.exec` falls outside the filtered window).
    """
    total = 0
    failed = 0
    by_event: Counter[str] = Counter()
    by_transport: Counter[str] = Counter()
    by_cmd: Counter[str] = Counter()
    by_exit: Counter[str] = Counter()
    slowest: list[dict[str, Any]] = []
    # sessionId -> {"exec": rec | None, "exit": rec | None}
    sessions: dict[str, dict[str, dict[str, Any] | None]] = {}

    for rec in records:
        total += 1
        event = str(rec.get("event") or "unknown")
        by_event[event] += 1
        by_transport[str(rec.get("transport") or "direct")] += 1

        if event == "shell.exec":
            cmd = rec.get("cmd")
            if isinstance(cmd, str) and cmd:
                by_cmd[os.path.basename(cmd)] += 1

        if event in ("shell.exec", "shell.exit"):
            sid = rec.get("sessionId")
            if isinstance(sid, str) and sid:
                slot = sessions.setdefault(sid, {"exec": None, "exit": None})
                if event == "shell.exit":
                    slot["exit"] = rec
                else:
                    slot["exec"] = rec
                continue
            # Unsessioned exec/exit (e.g. validation error before session creation)
            if is_failed_record(rec):
                failed += 1
            if rec.get("exit") is not None:
                by_exit[str(rec["exit"])] += 1
            elif rec.get("status"):
                by_exit[str(rec["status"])] += 1
            ms = rec.get("ms")
            if isinstance(ms, int):
                slowest.append({
                    "ts": rec.get("ts"),
                    "event": event,
                    "ms": ms,
                    "cmd": rec.get("cmd"),
                    "sessionId": None,
                    "cwd": rec.get("cwd"),
                })
        else:
            if is_failed_record(rec):
                failed += 1

    for sid, slot in sessions.items():
        exec_rec = slot["exec"]
        exit_rec = slot["exit"]
        chosen = exit_rec if exit_rec is not None else exec_rec
        assert chosen is not None
        if exec_rec is None and exit_rec is not None:
            fallback_cmd = exit_rec.get("cmd")
            if isinstance(fallback_cmd, str) and fallback_cmd:
                by_cmd[os.path.basename(fallback_cmd)] += 1
        if is_failed_record(chosen):
            failed += 1
        if chosen.get("exit") is not None:
            by_exit[str(chosen["exit"])] += 1
        elif chosen.get("status"):
            by_exit[str(chosen["status"])] += 1
        ms = chosen.get("ms")
        if isinstance(ms, int):
            slowest.append({
                "ts": chosen.get("ts"),
                "event": chosen.get("event"),
                "ms": ms,
                "cmd": chosen.get("cmd") or (exec_rec.get("cmd") if exec_rec else None),
                "sessionId": sid,
                "cwd": chosen.get("cwd") or (exec_rec.get("cwd") if exec_rec else None),
            })

    slowest.sort(key=lambda item: item["ms"], reverse=True)
    return {
        "total": total,
        "failed": failed,
        "byEvent": dict(by_event.most_common()),
        "byTransport": dict(by_transport.most_common()),
        "byCmd": dict(by_cmd.most_common(10)),
        "byExit": dict(by_exit.most_common()),
        "slowest": slowest[:5],
    }
