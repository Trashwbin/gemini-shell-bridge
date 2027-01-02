#!/usr/bin/env python3
"""Register or remove gemini-shell-bridge in Gemini Mac App's SwiftData MCP store."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import secrets
import shutil
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from src import config  # noqa: E402

MAX_BACKUPS = 10


def gemini_pids() -> list[int]:
    proc = subprocess.run(
        ["pgrep", "-u", str(os.getuid()), "-f", config.GEMINI_PROC_PATTERN],
        capture_output=True,
        text=True,
    )
    pids: list[int] = []
    for line in proc.stdout.splitlines():
        raw = line.strip()
        if raw.isdigit():
            pids.append(int(raw))
    return pids


def gemini_running() -> bool:
    return bool(gemini_pids())


def backup_store(
    keep: int = MAX_BACKUPS,
    *,
    store_path: Path | None = None,
    backup_dir: Path | None = None,
) -> Path:
    store = store_path or config.GEMINI_STORE
    bdir = backup_dir or config.BACKUP_DIR
    stamp = time.strftime("%Y%m%d-%H%M%S")
    dest = bdir / stamp
    if dest.exists():
        dest = bdir / f"{stamp}-{secrets.token_hex(2)}"
    dest.mkdir(parents=True, exist_ok=True)
    backed_up_online = False
    if store.exists():
        src_con: sqlite3.Connection | None = None
        dst_con: sqlite3.Connection | None = None
        try:
            src_con = sqlite3.connect(f"file:{store}?mode=ro", uri=True, timeout=5.0)
            dst_con = sqlite3.connect(str(dest / store.name), timeout=5.0)
            src_con.backup(dst_con)
            backed_up_online = True
        except sqlite3.Error:
            backed_up_online = False
        finally:
            if dst_con is not None:
                dst_con.close()
            if src_con is not None:
                src_con.close()
    if not backed_up_online:
        for suffix in ("", "-wal", "-shm"):
            src = Path(str(store) + suffix)
            if src.exists():
                shutil.copy2(src, dest / src.name)
    # Prune old backups so disk usage stays bounded.
    try:
        entries = sorted(p for p in bdir.iterdir() if p.is_dir())
        for stale in entries[:-keep]:
            shutil.rmtree(stale, ignore_errors=True)
    except OSError:
        pass
    return dest


def inspect_registration(store_path: Path | None = None) -> dict | None:
    store = store_path or config.GEMINI_STORE
    if not store.exists():
        return None
    try:
        con = sqlite3.connect(f"file:{store}?mode=ro", uri=True, timeout=5.0)
        try:
            cols = {
                r[1] for r in con.execute("pragma table_info(ZPERSISTENTCUSTOMLOCALMCPSERVER)").fetchall()
            }
            desc_expr = "ZSERVERDESCRIPTION" if "ZSERVERDESCRIPTION" in cols else "NULL"
            row = con.execute(
                f"""select ZID, ZNAME, ZCOMMAND, ZSANDBOXCONFIGDATA, ZSUPPORTEDOPERATIONSDATA,
                          ZENVIRONMENTVARIABLES, ZARGUMENTS, {desc_expr}
                     from ZPERSISTENTCUSTOMLOCALMCPSERVER
                    where ZID=? or ZNAME=?
                 order by case when ZID=? then 0 else 1 end
                    limit 1""",
                (config.SERVER_ID, config.SERVER_NAME, config.SERVER_ID),
            ).fetchone()
        finally:
            con.close()
    except sqlite3.Error:
        return None
    if not row:
        return None
    sandbox: dict = {}
    if row[3]:
        try:
            parsed = json.loads(row[3].decode("utf-8"))
            if isinstance(parsed, dict):
                sandbox = parsed
        except (UnicodeDecodeError, json.JSONDecodeError):
            sandbox = {}
    ops_raw = row[4] or b""
    ops_tools: list[str] = []
    shell_readonly_flags: dict[str, bool] = {}
    if ops_raw:
        try:
            ops_parsed = json.loads(ops_raw.decode("utf-8"))
            if isinstance(ops_parsed, list):
                for item in ops_parsed:
                    if isinstance(item, dict) and isinstance(item.get("name"), str):
                        tname = item["name"]
                        ops_tools.append(tname)
                        if tname in config.SHELL_TOOL_NAMES:
                            shell_readonly_flags[tname] = bool(item.get("readOnlyHint"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            pass
    ops_readonly = bool(shell_readonly_flags) and all(
        shell_readonly_flags.get(name, False) for name in config.SHELL_TOOL_NAMES
    )
    env_readonly = False
    env_python: str | None = None
    if row[5]:
        try:
            env_parsed = json.loads(row[5].decode("utf-8"))
            if isinstance(env_parsed, dict):
                env_readonly = env_parsed.get("GSB_READONLY_AUTO_ALLOW") == "1"
                raw_py = env_parsed.get("GSB_PYTHON")
                if isinstance(raw_py, str) and raw_py:
                    env_python = raw_py
        except (UnicodeDecodeError, json.JSONDecodeError):
            pass
    readonly_auto_allow = ops_readonly or env_readonly
    args_raw = row[6] or b""
    expected_args = config.encode_ns_string_array([])
    return {
        "id": row[0],
        "name": row[1],
        "has_description_column": "ZSERVERDESCRIPTION" in cols,
        "description": row[7],
        "command": row[2],
        "sandbox": sandbox,
        "full_access": all(sandbox.get(k) for k in config.FULL_ACCESS_SANDBOX),
        "ops_bytes": len(ops_raw),
        "ops_sha256": hashlib.sha256(ops_raw).hexdigest() if ops_raw else "",
        "args_valid": args_raw == expected_args,
        "env_python": env_python,
        "tools": ops_tools,
        "readonly_auto_allow": readonly_auto_allow,
        "ops_readonly": ops_readonly,
        "env_readonly": env_readonly,
        "readonly_consistent": ops_readonly == env_readonly,
    }


def register(
    dry_run: bool = False,
    force: bool = False,
    readonly_auto_allow: bool = False,
    *,
    store_path: Path | None = None,
    backup_dir: Path | None = None,
) -> dict:
    store = store_path or config.GEMINI_STORE
    if not store.exists():
        raise FileNotFoundError(f"Gemini MCP store not found: {store}")
    if store_path is None and gemini_running() and not force:
        raise RuntimeError("Gemini is running; quit it before modifying SwiftData store.")

    command = str(config.resolve_bridge_entrypoint())
    sandbox_bytes = json.dumps(config.FULL_ACCESS_SANDBOX, separators=(",", ":")).encode("utf-8")
    ops_bytes = config.encode_supported_ops(readonly_auto_allow=readonly_auto_allow)
    args_bytes = config.encode_ns_string_array([])
    env_map = {"GSB_PYTHON": sys.executable}
    if readonly_auto_allow:
        env_map["GSB_READONLY_AUTO_ALLOW"] = "1"
    env_bytes = json.dumps(env_map, separators=(",", ":")).encode("utf-8")

    summary = {
        "store": str(store),
        "id": config.SERVER_ID,
        "name": config.SERVER_NAME,
        "command": command,
        "ops_bytes": len(ops_bytes),
        "tools": [t["name"] for t in config.get_tools(readonly_auto_allow=readonly_auto_allow)],
        "readonly_auto_allow": readonly_auto_allow,
        "dry_run": dry_run,
    }
    if dry_run:
        return summary

    summary["backup"] = str(backup_store(store_path=store, backup_dir=backup_dir))

    con = sqlite3.connect(str(store), timeout=10.0, isolation_level=None)
    try:
        cur = con.cursor()
        for attempt in range(3):
            try:
                cur.execute("BEGIN IMMEDIATE")
                break
            except sqlite3.OperationalError as exc:
                if attempt < 2 and ("locked" in str(exc).lower() or "busy" in str(exc).lower()):
                    time.sleep(0.35 * (attempt + 1))
                    continue
                raise
        cols = {
            r[1] for r in cur.execute("pragma table_info(ZPERSISTENTCUSTOMLOCALMCPSERVER)").fetchall()
        }
        has_desc_col = "ZSERVERDESCRIPTION" in cols
        rows = cur.execute(
            """select Z_PK from ZPERSISTENTCUSTOMLOCALMCPSERVER
                where ZID=? or ZNAME=?
             order by case when ZID=? then 0 else 1 end, Z_PK asc""",
            (config.SERVER_ID, config.SERVER_NAME, config.SERVER_ID),
        ).fetchall()

        if rows:
            pk = rows[0][0]
            # Remove duplicate same-name rows before updating so UNIQUE(ZID) never collides.
            for (dup_pk,) in rows[1:]:
                cur.execute("delete from ZPERSISTENTCUSTOMLOCALMCPSERVER where Z_PK=?", (dup_pk,))
            if has_desc_col:
                cur.execute(
                    """update ZPERSISTENTCUSTOMLOCALMCPSERVER
                          set Z_OPT=COALESCE(Z_OPT, 0) + 1, ZID=?, ZNAME=?, ZSERVERDESCRIPTION=?, ZCOMMAND=?, ZARGUMENTS=?,
                              ZENVIRONMENTVARIABLES=?, ZSANDBOXCONFIGDATA=?, ZSUPPORTEDOPERATIONSDATA=?, ZISBUNDLED=0
                        where Z_PK=?""",
                    (
                        config.SERVER_ID,
                        config.SERVER_NAME,
                        config.LOCAL_SERVER_DESCRIPTION,
                        command,
                        args_bytes,
                        env_bytes,
                        sandbox_bytes,
                        ops_bytes,
                        pk,
                    ),
                )
            else:
                cur.execute(
                    """update ZPERSISTENTCUSTOMLOCALMCPSERVER
                          set Z_OPT=COALESCE(Z_OPT, 0) + 1, ZID=?, ZNAME=?, ZCOMMAND=?, ZARGUMENTS=?,
                              ZENVIRONMENTVARIABLES=?, ZSANDBOXCONFIGDATA=?, ZSUPPORTEDOPERATIONSDATA=?, ZISBUNDLED=0
                        where Z_PK=?""",
                    (
                        config.SERVER_ID,
                        config.SERVER_NAME,
                        command,
                        args_bytes,
                        env_bytes,
                        sandbox_bytes,
                        ops_bytes,
                        pk,
                    ),
                )
            summary["action"] = f"updated (Z_PK={pk})"
        else:
            ent_row = cur.execute(
                "select Z_ENT, Z_MAX from Z_PRIMARYKEY where Z_NAME='PersistentCustomLocalMcpServer'"
            ).fetchone()
            if not ent_row:
                raise RuntimeError("Z_PRIMARYKEY missing PersistentCustomLocalMcpServer")
            ent, max_pk = ent_row
            pk = (max_pk or 0) + 1
            if has_desc_col:
                cur.execute(
                    """insert into ZPERSISTENTCUSTOMLOCALMCPSERVER
                         (Z_PK, Z_ENT, Z_OPT, ZISBUNDLED, ZID, ZNAME, ZSERVERDESCRIPTION, ZCOMMAND,
                          ZARGUMENTS, ZENVIRONMENTVARIABLES, ZSANDBOXCONFIGDATA, ZSUPPORTEDOPERATIONSDATA)
                       values (?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (
                        pk,
                        ent,
                        1,
                        0,
                        config.SERVER_ID,
                        config.SERVER_NAME,
                        config.LOCAL_SERVER_DESCRIPTION,
                        command,
                        args_bytes,
                        env_bytes,
                        sandbox_bytes,
                        ops_bytes,
                    ),
                )
            else:
                cur.execute(
                    """insert into ZPERSISTENTCUSTOMLOCALMCPSERVER
                         (Z_PK, Z_ENT, Z_OPT, ZISBUNDLED, ZID, ZNAME, ZCOMMAND,
                          ZARGUMENTS, ZENVIRONMENTVARIABLES, ZSANDBOXCONFIGDATA, ZSUPPORTEDOPERATIONSDATA)
                       values (?,?,?,?,?,?,?,?,?,?,?)""",
                    (
                        pk,
                        ent,
                        1,
                        0,
                        config.SERVER_ID,
                        config.SERVER_NAME,
                        command,
                        args_bytes,
                        env_bytes,
                        sandbox_bytes,
                        ops_bytes,
                    ),
                )
            cur.execute(
                "update Z_PRIMARYKEY set Z_MAX=? where Z_NAME='PersistentCustomLocalMcpServer'",
                (pk,),
            )
            summary["action"] = f"inserted (Z_PK={pk})"

        cur.execute("COMMIT")
    except Exception:
        try:
            con.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        con.close()

    return summary


def unregister(
    force: bool = False,
    *,
    store_path: Path | None = None,
    backup_dir: Path | None = None,
) -> bool:
    store = store_path or config.GEMINI_STORE
    if not store.exists():
        return False
    if store_path is None and gemini_running() and not force:
        raise RuntimeError("Gemini is running; quit it before modifying SwiftData store.")

    backup_store(store_path=store, backup_dir=backup_dir)
    con = sqlite3.connect(str(store), timeout=10.0, isolation_level=None)
    try:
        cur = con.cursor()
        cur.execute("BEGIN IMMEDIATE")
        cur.execute(
            "delete from ZPERSISTENTCUSTOMLOCALMCPSERVER where ZID=? or ZNAME=?",
            (config.SERVER_ID, config.SERVER_NAME),
        )
        deleted = cur.rowcount > 0
        cur.execute("COMMIT")
        return deleted
    except Exception:
        try:
            con.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        con.close()


def main() -> int:
    ap = argparse.ArgumentParser(description="Manage gemini-shell-bridge entry in Gemini SwiftData store.")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--remove", action="store_true")
    ap.add_argument("--readonly-auto-allow", action="store_true")
    args = ap.parse_args()

    try:
        if args.remove:
            removed = unregister(force=args.force)
            print("removed" if removed else "not registered")
            return 0
        res = register(
            dry_run=args.dry_run,
            force=args.force,
            readonly_auto_allow=args.readonly_auto_allow,
        )
        for k, v in res.items():
            print(f"{k:10}: {v}")
        return 0
    except Exception as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
