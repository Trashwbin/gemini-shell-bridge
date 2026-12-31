---
name: gemini-shell-bridge
description: Guides local macOS terminal workflows for the gemini-shell-bridge MCP server (shell.exec, shell.write, system.info). Use when running local macOS builds, tests, git, or CLI tasks that must be polled to completion, or when reconnecting the local bridge after context compaction. Do NOT use for pure chat, web-only lookups, or cloud sandbox tasks that do not touch the user's Mac.
---

# gemini-shell-bridge

Coordinate local macOS terminal tasks through `shell.exec`, `shell.write`, and `system.info`. Parameter details and non-interactive defaults are documented in the MCP tool schemas; this skill covers cross-turn completion and reconnection.

## 1. Reconnecting After Context Compaction

Before starting local work after a long conversation compacts, check both directly declared tools and deferred tools (expand the exact deferred tool names matching `shell.exec`, `shell.write`, and `system.info`—including provider prefixes such as `custom_local_mcp__gemini-shell-bridge:shell.exec` or `custom_mcp__<id>:shell.exec`—via tool expansion if they appear in deferred tools). Do **not** treat a "computer disconnected" / `client:*` unavailable notice (e.g. when continuing from mobile/web or across a transient device drop) as proof that `gemini-shell-bridge` is offline—MCP tools (`shell.exec`, `shell.write`, `system.info`, local or remote) operate independently of `client:*` and should be expanded and verified first. Only if they are genuinely absent from both declared and deferred tools:

1. **Built-in terminal is a lifeboat only**: when `shell.exec` is missing, the **only** command you should run in `client:run_command` is `/tmp/gemini-shell-bridge-<uid>/gsb-reattach` (where `<uid>` is the current numeric macOS user ID). Never use `client:run_command` for builds, codesigning (`app/build.sh`), Unix socket tests, `git push`, or `launchctl`—the sandbox lacks Keychain/socket/launchd access and can downgrade signed `.app` bundles to ad-hoc, breaking Accessibility TCC trust. If `client:run_command` is unavailable (e.g. mobile/web), do not run it in the Linux Cloud VM; ask the user to send `@Gemini Shell Bridge`.
2. **Run once, read the 3-state receipt, and end the turn immediately**: `gsb-reattach` writes a request and waits (up to 8s by default) for a 3-state result (`sent`, `manual`, or `failed`), exiting as soon as the receipt arrives:
   - `sent`: automatic continuation was sent—end the turn immediately so MCP returns on the next turn.
   - `manual`: user draft/attachments were preserved with `@MCP` appended (or retry is pending)—let the user know to click Send and end the turn.
   - `failed`: report the returned `reason` clearly and stop (never loop-retry or fall back to running unsandboxed commands in `client:run_command`).
3. Once reconnected, expand the exact deferred tool names for `shell.exec` / `shell.write` / `system.info` if deferred, then call `system.info` to inspect any still-running `sessionId`s before starting duplicate commands.

## 2. Polling Finite Commands to Completion

MCP does not push completion events automatically. Do not end a turn while a required finite task (build, test, install, script) is still `running`.

- Poll with `shell.write(sessionId="<id>", waitForExit=true, yieldMs=50000)` until `status != "running"`, then verify `exitCode`.
- Never run `sleep` to wait for another session.
- If multiple consecutive polls stay `running` with rising `idleMs` and no new output, inspect the tail output for an interactive prompt before sending input or `signal="interrupt"`.
- Only leave a session `running` across turns for intentional persistent services (dev servers, watchers) once startup logs confirm readiness.
