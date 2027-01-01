"""Windows-specific platform helpers for gemini-shell-bridge.

Kept isolated from macOS code paths so shared modules (`config.py`,
`bridge_helper.py`, `bridge_http.py`, `terminal_manager.py`, `cli.py`) stay
compact and free of scattered platform branches.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

IS_WINDOWS = sys.platform == "win32"
APPROVER_MUTEX_NAME = "Local\\GeminiShellBridge.Approver"
_SYNCHRONIZE = 0x00100000


def get_data_dir(app_name: str) -> Path:
    env_override = os.environ.get("GSB_DATA_DIR")
    if env_override:
        return Path(env_override)
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        return Path(local_app_data) / app_name
    return Path.home() / "AppData" / "Local" / app_name


def get_log_dir(data_dir: Path) -> Path:
    env_override = os.environ.get("GSB_LOG_DIR")
    if env_override:
        return Path(env_override)
    return data_dir / "logs"


def get_media_tmp_root(app_name: str) -> Path:
    env_override = os.environ.get("GSB_MEDIA_TMP_ROOT")
    if env_override:
        return Path(env_override)
    return Path(tempfile.gettempdir()) / app_name


def lock_fd_exclusive(fd: int, *, nonblocking: bool = False) -> None:
    """Acquire an advisory exclusive byte-range lock on Windows via msvcrt."""
    if not IS_WINDOWS:
        raise RuntimeError("lock_fd_exclusive is Windows-only")
    import msvcrt

    os.lseek(fd, 0, os.SEEK_SET)
    mode = msvcrt.LK_NBLCK if nonblocking else msvcrt.LK_LOCK
    msvcrt.locking(fd, mode, 1)


def unlock_fd(fd: int) -> None:
    """Release an advisory byte-range lock on Windows via msvcrt."""
    if not IS_WINDOWS:
        return
    import msvcrt

    try:
        os.lseek(fd, 0, os.SEEK_SET)
        msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
    except OSError:
        pass


def _is_named_mutex_held(name: str = APPROVER_MUTEX_NAME) -> bool:
    if not IS_WINDOWS:
        return False
    import ctypes

    kernel32 = ctypes.windll.kernel32
    kernel32.OpenMutexW.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_wchar_p]
    kernel32.OpenMutexW.restype = ctypes.c_void_p
    kernel32.CloseHandle.argtypes = [ctypes.c_void_p]
    kernel32.CloseHandle.restype = ctypes.c_int

    handle = kernel32.OpenMutexW(_SYNCHRONIZE, 0, name)
    if handle:
        kernel32.CloseHandle(handle)
        return True
    return False


def is_approver_lock_held(data_dir: Path) -> bool:
    """Return True if the Windows approver mutex or lock file is held."""
    if _is_named_mutex_held():
        return True
    lock_path = data_dir / "approver.lock"
    if not lock_path.exists():
        return False
    if not IS_WINDOWS:
        return False
    import msvcrt

    fd = -1
    try:
        fd = os.open(str(lock_path), os.O_RDWR)
        os.lseek(fd, 0, os.SEEK_SET)
        msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
        return False
    except OSError:
        return True
    finally:
        if fd >= 0:
            os.close(fd)


def read_approver_lock_pid(data_dir: Path) -> int | None:
    if not is_approver_lock_held(data_dir):
        return None
    lock_path = data_dir / "approver.lock"
    try:
        raw = lock_path.read_text(encoding="utf-8", errors="ignore").strip()
        pid = int(raw)
        if pid > 1 and pid != os.getpid():
            return pid
    except (OSError, ValueError):
        pass
    return None


def get_windows_session_id(pid: int | None = None) -> int | None:
    if not IS_WINDOWS:
        return None
    import ctypes

    target_pid = pid if pid is not None else os.getpid()
    session_id = ctypes.c_uint32(0)
    ok = ctypes.windll.kernel32.ProcessIdToSessionId(
        ctypes.c_uint32(target_pid), ctypes.byref(session_id)
    )
    return int(session_id.value) if ok else None


def list_wsl_distros(timeout: float = 2.5) -> list[str]:
    """Return installed WSL distro names without starting stopped distros."""
    wsl_bin = shutil.which("wsl.exe") or shutil.which("wsl")
    if not wsl_bin:
        return []
    try:
        res = subprocess.run(
            [wsl_bin, "-l", "-q"],
            capture_output=True,
            timeout=timeout,
            check=False,
        )
        if res.returncode != 0 or not res.stdout:
            return []
        raw = res.stdout
        if b"\x00" in raw:
            text = raw.decode("utf-16-le", errors="ignore")
        else:
            text = raw.decode("utf-8", errors="ignore")
        return [line.strip().lstrip("\ufeff") for line in text.splitlines() if line.strip()]
    except Exception:
        return []


def detect_shells(*, include_wsl_distros: bool = True) -> dict:
    """Detect available Windows shells, preferring native PowerShell as default."""
    available: list[str] = []
    pwsh = shutil.which("pwsh.exe") or shutil.which("pwsh")
    winps = shutil.which("powershell.exe") or shutil.which("powershell")
    cmd = shutil.which("cmd.exe") or os.environ.get("ComSpec")

    default_shell = "powershell.exe"
    if pwsh:
        default_shell = "pwsh.exe"
        available.append("pwsh")
    if winps:
        if not pwsh:
            default_shell = "powershell.exe"
        available.append("powershell")
    if cmd and Path(cmd).exists():
        available.append("cmd")

    if include_wsl_distros:
        distros = list_wsl_distros()
        if distros:
            for d in distros:
                available.append(f"wsl:{d}")
        elif shutil.which("wsl.exe") or shutil.which("wsl"):
            available.append("wsl")

    git_bash_candidates = [
        Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Git" / "bin" / "bash.exe",
        Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Git" / "bin" / "bash.exe",
    ]
    for candidate in git_bash_candidates:
        if candidate.is_file():
            available.append("git-bash")
            break

    return {
        "defaultShell": default_shell,
        "availableShells": available,
        "pathStyle": "windows",
    }


def find_cloudflared(data_dir: Path | None = None) -> Path | None:
    """Locate cloudflared.exe on Windows across PATH, local app dir, and Program Files."""
    found = shutil.which("cloudflared.exe") or shutil.which("cloudflared")
    if found:
        return Path(found)
    candidates: list[Path] = []
    if data_dir is not None:
        candidates.append(data_dir / "bin" / "cloudflared.exe")
    local_app = os.environ.get("LOCALAPPDATA")
    if local_app:
        candidates.append(Path(local_app) / "gemini-shell-bridge" / "bin" / "cloudflared.exe")
        candidates.append(Path(local_app) / "Microsoft" / "WinGet" / "Links" / "cloudflared.exe")
    for env_key in ("ProgramFiles", "ProgramFiles(x86)"):
        base = os.environ.get(env_key)
        if base:
            candidates.append(Path(base) / "cloudflared" / "cloudflared.exe")
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def windows_system_info() -> dict:
    """Return Windows-specific host metadata for system.info responses."""
    shells = detect_shells(include_wsl_distros=True)
    return {
        "os": "windows",
        "sessionId": get_windows_session_id(),
        "defaultShell": shells["defaultShell"],
        "availableShells": shells["availableShells"],
        "pathStyle": shells["pathStyle"],
    }


def bind_local_ipc_server(endpoint_file: Path) -> tuple:
    """Bind a loopback-only TCP server on an ephemeral port with per-boot token.

    CPython on Windows does not expose socket.AF_UNIX; storing the loopback port
    and a 256-bit random token in the user-private endpoint file gives the same
    same-user local IPC semantics.
    """
    import json
    import secrets
    import socket

    endpoint_file.parent.mkdir(parents=True, exist_ok=True)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
    except Exception:
        srv.close()
        raise
    host, port = srv.getsockname()
    token = secrets.token_hex(32)
    payload = {"host": host, "port": port, "token": token, "pid": os.getpid()}
    tmp = endpoint_file.parent / f".{endpoint_file.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
    tmp.write_text(json.dumps(payload, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, endpoint_file)
    return srv, token, port


def connect_local_ipc(endpoint_file: Path, timeout: float = 5.0) -> tuple:
    """Connect to the Windows helper loopback TCP endpoint and return (socket, token)."""
    import json
    import socket

    if not endpoint_file.is_file():
        raise FileNotFoundError(f"helper endpoint not found: {endpoint_file}")
    raw = json.loads(endpoint_file.read_text(encoding="utf-8"))
    host = str(raw["host"])
    port = int(raw["port"])
    token = str(raw["token"])
    if host not in ("127.0.0.1", "::1", "localhost"):
        raise ValueError(f"refusing non-loopback helper endpoint: {host!r}")
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    sock.connect((host, port))
    return sock, token


def cleanup_local_ipc(endpoint_file: Path, expected_token: str) -> None:
    """Remove endpoint_file only if it still belongs to this helper boot token."""
    import json

    try:
        if not endpoint_file.is_file():
            return
        raw = json.loads(endpoint_file.read_text(encoding="utf-8"))
        if raw.get("token") == expected_token:
            endpoint_file.unlink(missing_ok=True)
    except OSError:
        pass
    except Exception:
        pass
