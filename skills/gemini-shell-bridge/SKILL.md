---
name: gemini-shell-bridge
description: Guides local macOS terminal workflows for the gemini-shell-bridge MCP server (shell.exec, shell.write, system.info). Use when running local macOS builds, tests, git, or CLI tasks that must be polled to completion, or when reconnecting the local bridge after context compaction. Do NOT use for pure chat, web-only lookups, or cloud sandbox tasks that do not touch the user's Mac.
---

# gemini-shell-bridge

Coordinate local macOS terminal tasks through `shell.exec`, `shell.write`, and `system.info`. Parameter details and non-interactive defaults are documented in the MCP tool schemas; this skill covers cross-turn completion and reconnection.

## 1. Reconnecting After Context Compaction

Before starting local work after a long conversation compacts, check whether `shell.exec` and `shell.write` are listed in the available tools. If they are absent:

1. Ask the local menu bar app to reconnect by running the `gsb-reattach` helper once (stored in the per-user bridge temp directory `/tmp/gemini-shell-bridge-<uid>/gsb-reattach`, where `<uid>` is the current numeric macOS user ID).
2. Stop after one attempt in the same turn; never retry `gsb-reattach` in a loop.
3. Once reconnected, call `system.info` to inspect any still-running `sessionId`s before starting duplicate commands.

## 2. Polling Finite Commands to Completion

MCP does not push completion events automatically. Do not end a turn while a required finite task (build, test, install, script) is still `running`.

- Poll with `shell.write(sessionId="<id>", waitForExit=true, yieldMs=50000)` until `status != "running"`, then verify `exitCode`.
- Never run `sleep` to wait for another session.
- If multiple consecutive polls stay `running` with rising `idleMs` and no new output, inspect the tail output for an interactive prompt before sending input or `signal="interrupt"`.
- Only leave a session `running` across turns for intentional persistent services (dev servers, watchers) once startup logs confirm readiness.
