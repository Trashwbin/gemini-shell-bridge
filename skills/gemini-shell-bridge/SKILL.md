---
name: gemini-shell-bridge
description: Guides local macOS terminal workflows for the gemini-shell-bridge MCP server (shell.exec, shell.write, system.info). Prefer shell.exec and shell.write for local macOS builds, tests, git, and CLI tasks; reserve client:run_command for /tmp/gemini-shell-bridge-<uid>/gsb-hook commands (reattach, wake, status) when reconnecting after compaction or working with hooks. Do NOT use for pure chat, web-only lookups, or cloud sandbox tasks that do not touch the user's Mac.
---

# gemini-shell-bridge

Coordinate local macOS terminal tasks through `shell.exec`, `shell.write`, and `system.info`. Parameter details and non-interactive defaults are documented in the MCP tool schemas; this skill covers terminal selection, cross-turn completion, and reconnection.

## 1. Terminal Selection

- Use `shell.exec` and `shell.write` for local macOS work (builds, tests, git, package installs, logs, scripts, and CLI tools).
- Reserve `client:run_command` for `/tmp/gemini-shell-bridge-<uid>/gsb-hook` subcommands (`reattach`, `wake`, `status`), which use the sandbox's `GEMINI_WORKSPACE_DIR` to resolve the current conversation ID automatically.
- When `shell.exec` is missing after context compaction, reconnect via `gsb-hook reattach` first instead of running builds, tests, git, or diagnostics in `client:run_command`. If reconnection fails, report the reason and ask the user to send `@Gemini Shell Bridge`.

## 2. Reconnecting After Context Compaction

Before starting local work after a long conversation compacts, check both directly declared tools and deferred tools (expand the exact deferred tool names matching `shell.exec`, `shell.write`, and `system.info`—including provider prefixes such as `custom_local_mcp__gemini-shell-bridge:shell.exec` or `custom_mcp__<id>:shell.exec`—via tool expansion if they appear in deferred tools). Do **not** treat a "computer disconnected" / `client:*` unavailable notice (e.g. when continuing from mobile/web or across a transient device drop) as proof that `gemini-shell-bridge` is offline—MCP tools (`shell.exec`, `shell.write`, `system.info`, local or remote) operate independently of `client:*` and should be expanded and verified first. Only if they are genuinely absent from both declared and deferred tools:

1. **Use the built-in terminal only for `gsb-hook`**: if `client:run_command` is available, run `/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach` once (where `<uid>` is the current numeric macOS user ID). If `client:run_command` is unavailable (e.g. mobile/web), do not invoke it in the Linux Cloud VM; ask the user to send `@Gemini Shell Bridge`.
2. **Run once, check the status, and end the turn immediately**: `gsb-hook reattach` waits briefly (up to 8s by default) for a status result (`queued`, `sent`, `manual`, or `failed`) and exits as soon as it arrives:
   - `queued` or `sent`: reconnection is scheduled and will send as a fresh turn once this turn finishes—end the turn immediately so the bridge tools return on the next turn.
   - `manual`: manual confirmation is needed in the input box—ask the user to send the message and end the turn.
   - `failed`: report the returned `reason` and stop without retrying in a loop.
3. Once reconnected, expand the exact deferred tool names for `shell.exec` / `shell.write` / `system.info` if deferred, then call `system.info` to inspect any still-running `sessionId`s before starting duplicate commands.

## 3. Polling Finite Commands to Completion

MCP does not push completion events automatically. Do not end a turn while a required finite task (build, test, install, script) is still `running`.

- Poll with `shell.write(sessionId="<id>", waitForExit=true, yieldMs=50000)` until `status != "running"`, then verify `exitCode`.
- Never run `sleep` to wait for another session.
- If multiple consecutive polls stay `running` with rising `idleMs` and no new output, inspect the tail output for an interactive prompt before sending input or `signal="interrupt"`.
- Only leave a session `running` across turns for intentional persistent services (dev servers, watchers) once startup logs confirm readiness.
