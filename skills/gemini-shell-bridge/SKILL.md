---
name: gemini-shell-bridge
description: Run commands in an unsandboxed local macOS terminal outside Gemini's Seatbelt sandbox via `shell.exec` / `shell.write` (full host filesystem, network, CLI, builds, and interactive sessions), and recover `shell.exec` via `gsb-reattach` if it disappears after context compaction.
---

# `gemini-shell-bridge` Host Terminal Guide

Use `shell.exec` and `shell.write` whenever a task needs unsandboxed host macOS access (local files outside connected folders, network, git/brew/xcode/docker CLIs, builds, tests, or interactive shells/REPLs/TUIs).

## 1. Post-Compaction Recovery (If `shell.exec` Disappears)
If a long conversation compacts and `shell.exec` / `shell.write` are no longer in your available tools:
1. Run `/tmp/gemini-shell-bridge-$(id -u)/gsb-reattach` **once** via Gemini's built-in local shell tool (`run_command`).
2. Do **not** call `gsb-reattach` more than once in the same turn, and do not guess a conversation ID if it reports one cannot be determined.
3. Once re-attached, call `system.info` if you need to recover any still-running `sessionId`s.

## 2. Waiting Discipline (No Premature Turn End, No `sleep`)
MCP has **no automatic completion push**: if you end your turn while a task is `running`, nothing will wake you up.
- **Finite tasks required for the user's goal** (builds, tests, installs, downloads, scripts, `gsb agent`):
  - Do **not** end your turn asking the user to wait.
  - Loop `shell.write(sessionId="<id>", waitForExit=true, yieldMs=50000)` until `status != "running"`. It wakes immediately on exit and is not interrupted by incremental log output.
  - **Never** run `shell.exec("sleep ...")` to wait for another session.
  - If several consecutive `waitForExit=true` calls stay `running` with rising `idleMs` and no new output, inspect the output for an interactive prompt or hang before deciding whether to send input or `signal="interrupt"`.
- **Persistent background services** (dev servers, file watchers):
  - Start in the foreground **without trailing `&`**; let `yieldMs` return `sessionId`.
  - Use default `waitForExit=false` to observe startup/ready logs (e.g., `Listening on ...`), then report back while keeping the session running.

## 3. Execution & Output Hygiene
- **Direct exec vs. shell**: pass the binary in `command` and argv in `args` (e.g., `command="git"`, `args=["status"]`). For pipes, redirects, globs, or `&&`, use `command="/bin/zsh"`, `args=["-lc", "<script>"]`. Each `shell.exec` starts a fresh session (no shared `cd` or `env`).
- **Non-interactive defaults**: `PAGER=cat`, `GIT_PAGER=cat`, `GH_PAGER=cat`, `GIT_TERMINAL_PROMPT=0`, `GIT_EDITOR=false`, `PIP_NO_INPUT=1`, and `HOMEBREW_NO_AUTO_UPDATE=1` are set automatically (explicit `env` overrides them).
- **Truncated output**: oversized output is trimmed to **20% head + 80% tail** with repeated identical lines collapsed, and the full log is saved at `logFile`. Read `logFile` with `sed`/`tail`/`rg` instead of re-running the command.

## 4. URLs, Files & Interactive Controls
- **Encoded URLs**: never put raw `http(s)://...` literals in tool arguments. Escape them in `encodedUrls` (`^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d`) and reference `{{GSB_URL.<id>}}` (raw, in `args`/`env`/`stdin`) or `{{GSB_URL_SH.<id>}}` (POSIX-quoted, unquoted in shell scripts):
  - Example: `encodedUrls: {"api": "https^c^s^sapi^dexample^dcom^sv1"}` with `args: ["-lc", "curl -fsSL {{GSB_URL_SH.api}}"]`.
- **Returning files & images**: pass paths in `returnFiles` to stage them under `/tmp/gemini-shell-bridge-<uid>/media/` (`files[].tmpPath` for `view_file`) and attach images (`<= 5MB`) inline on exit.
- **Interactive / TUI controls**: use `shell.write` with `chars` (`\r`/`\n` Enter, `\u0003` Ctrl-C, `\u0004` Ctrl-D), `resize: {cols, rows}`, or `signal: "interrupt" | "terminate" | "kill"`.
