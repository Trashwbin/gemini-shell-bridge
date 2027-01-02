---
name: gsb
description: Guides local macOS development with Gemini native file tools and the Gemini Shell Bridge terminal MCP—covering workspace mounting, tool boundaries, waiting/wakeups, and post-compaction reconnection. Do NOT use for pure chat, web-only lookups, or cloud sandbox tasks that do not touch the user's Mac.
---

# gsb

Coordinate local macOS work across Gemini's native file tools and the unsandboxed `shell.exec` / `shell.write` / `system.info` MCP server. Tool parameters and non-interactive defaults live in the MCP schemas.

## 1. Tool Boundaries & Workspace Mounting

- **Mount local folders first**: When a local directory is not yet mounted and `client:connect_folders` is available, call `client:connect_folders(Paths=["/abs/path/..."])` directly (skip `client:find_folders` for known paths). If unavailable or declined, fall back to `shell.exec`.
- **Native `client:*` file tools**: Prefer `client:view_file`, `client:replace_file_content`, `client:multi_replace_file_content`, `client:write_to_file`, `client:grep_search`, `client:find_by_name`, and `client:list_dir` inside mounted folders.
- **`shell.exec` / `shell.write` (unsandboxed host terminal)**: Run builds, tests, `git`, installs, logs, scripts, host CLIs, persistent services, complex pipelines/`rg`, and unmounted paths.
- **`client:run_command` (built-in sandbox terminal)**: Use only for `/tmp/gemini-shell-bridge-<uid>/gsb-hook` (`reattach`, `wake --session`, `status`; never in `shell.exec`), where `<uid>` is the numeric macOS user ID from `id -u` (typically `501`). Each command auto-detects the local conversation from the sandbox environment.

## 2. Waiting Strategy

MCP tool calls time out after ~20s, so pick the wait mode by duration:

- **Short finite tasks (~<= 60s)**: Poll with `shell.write(sessionId="<id>", waitForExit=true, yieldMs=15000)` until `status != "running"`, then check `exitCode`. Avoid `sleep` in `shell.exec`; if `idleMs` grows with no new output, inspect the tail for an interactive prompt.
- **Long-running tasks (> 60s, custom watchers, timers)**: Start the command or watcher script via `shell.exec` and note its `sessionId`. Then register a wake hook via `client:run_command`:
  - `/tmp/gemini-shell-bridge-<uid>/gsb-hook wake --session <sessionId> --message "<concise summary>"`
  - Repeat `--session <id>` to wait until all listed sessions exit and wake once with combined `status`, `exitCode`, `signal`, `elapsed`, and `log`.
  - Once `gsb-hook` prints `status=watching` or `status=fired_immediately`, end the turn immediately.
- **Persistent services (dev servers, watchers)**: Leave `running` once startup logs confirm readiness.

## 3. Reconnecting After Context Compaction

After compaction, check declared and deferred tools first and expand any deferred `shell.exec`, `shell.write`, or `system.info` entries (including provider-prefixed names). A "computer disconnected" notice only reflects `client:*`, not MCP availability.

Only if those tools are absent from both declared and deferred lists:

1. If `client:run_command` is available, run `/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach` once (if unavailable, ask the user to send `@Gemini Shell Bridge`).
2. Act on the returned receipt and end the turn:
   - `queued` / `sent`: end the turn immediately so the bridge returns on the next turn.
   - `manual`: ask the user to send the drafted message and end the turn.
   - `failed`: report `reason` and stop without retrying in a loop.
3. Once reconnected, expand deferred bridge tools if needed and call `system.info` to recover active `sessionId`s before starting duplicate commands.
