---
name: gemini-shell-bridge
description: Guides local macOS workflows for the gemini-shell-bridge MCP server (shell.exec, shell.write, system.info) alongside Gemini native file tools. Proactively mount local project folders via client:connect_folders for file reads/edits/search; use shell.exec/shell.write for host commands, builds, tests, git, scripts, and composable gsb-hook wake callbacks; reserve client:run_command strictly for /tmp/gemini-shell-bridge-<uid>/gsb-hook reattach (and status) when MCP tools are missing after compaction. Do NOT use for pure chat, web-only lookups, or cloud sandbox tasks that do not touch the user's Mac.
---

# gemini-shell-bridge

Coordinate local macOS work cleanly across Gemini's native file tools and the unsandboxed `shell.exec` / `shell.write` / `system.info` MCP server. Parameter details and non-interactive defaults are documented in the MCP tool schemas; this skill covers workspace mounting, tool boundaries, waiting/wakeups, and post-compaction reconnection.

## 1. Workspace Mounting & Tool Boundaries

- **Proactively mount local project folders**: When working on a local macOS directory that is not yet mounted and `client:connect_folders` is available, call `client:connect_folders(Paths=["/abs/path/..."])` directly (skip `client:find_folders` when you already know the exact path) to unlock Gemini's native file tools. If `client:*` tools are unavailable (e.g. Web/mobile via remote bridge) or the user declines folder access, fall back cleanly to `shell.exec` without prompting repeatedly.
- **Native `client:*` file tools (preferred for files)**: Use `client:view_file` (code, text, images, PDFs), `client:replace_file_content` / `client:multi_replace_file_content` (targeted edits), `client:write_to_file`, `client:grep_search`, `client:find_by_name`, and `client:list_dir` for day-to-day reading, editing, and searching inside mounted folders instead of `cat`/`sed`/one-liner scripts in `shell.exec`.
- **`shell.exec` / `shell.write` (unsandboxed host terminal)**: Use for builds, tests, `git`, package installs, logs, scripts, host CLI tools, persistent services, complex pipelines/`rg`, paths outside mounted folders, **and** composable `/tmp/gemini-shell-bridge-<uid>/gsb-hook wake --conv <conv_id> --message "<summary>"` callbacks attached to long-running commands or watcher scripts.
- **`client:run_command` (built-in sandbox terminal)**: Reserve strictly for `/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach` (when `shell.exec` is missing after compaction, using the sandbox's `GEMINI_WORKSPACE_DIR` automatically) or quick `gsb-hook status <req_id>` checks.
- When `shell.exec` is missing after context compaction, reconnect via `gsb-hook reattach` first instead of running builds, tests, git, or diagnostics in `client:run_command`. If reconnection fails, report the reason and ask the user to send `@Gemini Shell Bridge`.

## 2. Waiting Strategy: Short Polling vs. Composable `gsb-hook wake`

MCP tool calls have a ~20s client timeout, so choose the waiting strategy based on expected duration:

- **Short finite tasks (~<= 60s: quick builds, unit tests, git, installs)**:
  - Poll with `shell.write(sessionId="<id>", waitForExit=true, yieldMs=15000)` until `status != "running"`, then verify `exitCode`.
  - Keep `yieldMs` at `15000` (safely below the ~20s client tool timeout) and avoid running `sleep` in `shell.exec`.
  - If several consecutive polls stay `running` with rising `idleMs` and no new output, inspect the tail output for an interactive prompt before sending input or `signal="interrupt"`.
- **Long-running tasks (> 60s: large builds, multi-minute scripts, downloads, timers)**:
  - Treat `gsb-hook wake` as a minimal, composable Unix primitive rather than a rigid one-pattern flag. From `shell.exec`, compose it directly into whatever completion condition fits the job:
    - **Single command chain**: run the build/script and chain `/tmp/gemini-shell-bridge-<uid>/gsb-hook wake --conv <conv_id> --message "<concise result>"` on exit (use `;` instead of `&&` if you also want to wake on failure).
    - **Custom watcher script**: launch a lightweight background Python/shell script in `shell.exec` that polls a condition (a build artifact, a health endpoint, a download, or a timer) and calls `gsb-hook wake --conv <conv_id> --message "<summary>"` once ready.
  - **Resolving `<conv_id>`**: Extract `c_<id>` directly from your sandbox workspace directory (`/working_dir/c_<id>`) or `GEMINI_WORKSPACE_DIR`, and pass it explicitly via `--conv c_<id>` when invoking `gsb-hook wake` from `shell.exec` (the host terminal does not inherit `GEMINI_WORKSPACE_DIR`).
  - **Yield cleanly**: Once the background job and wake callback are confirmed running, **end the current turn immediately**—the host waits at zero token cost, and `HookEventBus` delivers a wake turn to this exact conversation when ready.
- **Persistent services (dev servers, file watchers)**:
  - Leave `running` across turns once startup logs confirm readiness.

## 3. Reconnecting After Context Compaction

Before starting local work after a long conversation compacts, check both directly declared tools and deferred tools (expand the exact deferred tool names matching `shell.exec`, `shell.write`, and `system.info`—including provider prefixes such as `custom_local_mcp__gemini-shell-bridge:shell.exec` or `custom_mcp__<id>:shell.exec`—via tool expansion if they appear in deferred tools). Do **not** treat a "computer disconnected" / `client:*` unavailable notice (e.g. when continuing from mobile/web or across a transient device drop) as proof that `gemini-shell-bridge` is offline—MCP tools operate independently of `client:*` and should be expanded and verified first. Only if they are genuinely absent from both declared and deferred tools:

1. **Use `client:run_command` only for `gsb-hook reattach`**: if `client:run_command` is available, run `/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach` once (where `<uid>` is the current numeric macOS user ID). If `client:run_command` is unavailable (e.g. mobile/web), do not invoke it in the Linux Cloud VM; ask the user to send `@Gemini Shell Bridge`.
2. **Run once, check the status, and end the turn immediately**: `gsb-hook reattach` waits briefly (up to 8s by default) for a status result (`queued`, `sent`, `manual`, or `failed`) and exits as soon as it arrives:
   - `queued` or `sent`: reconnection is scheduled and will send as a fresh turn once this turn finishes—end the turn immediately so the bridge tools return on the next turn.
   - `manual`: manual confirmation is needed in the input box—ask the user to send the message and end the turn.
   - `failed`: report the returned `reason` and stop without retrying in a loop.
3. Once reconnected, expand the exact deferred tool names for `shell.exec` / `shell.write` / `system.info` if deferred, then call `system.info` to inspect any still-running `sessionId`s before starting duplicate commands.
