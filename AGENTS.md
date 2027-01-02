# AGENTS.md

Development guardrails for AI coding agents working in `gemini-shell-bridge`.

## Repository Layout

- `src/` — Python CLI (`bin/gsb`), local/remote MCP servers, terminal session helper, hook bus, and subagent runner/MCP.
- `app/Sources/`, `app/Resources/` — macOS Swift menu bar assistant (`GeminiShellBridge.app`), AX approver, subagent dispatcher, and `.lproj` localization tables.
- `app/prebuilt/GeminiShellBridge` — Checked-in prebuilt Swift binary; must stay in sync with `app/Sources/`.
- `windows/Sources/`, `windows/ui/`, `windows/build.ps1` — Windows 11 C# tray assistant (`GeminiShellBridge.exe`, zero NuGet, built-in .NET Framework 4.8 `csc.exe`), UIA approver/syncer, and Edge app-mode panel.
- `windows/prebuilt/GeminiShellBridge.exe` — Built locally on Windows (gitignored); rebuild and re-verify on the Windows host after edits.
- `src/platform_win.py`, `src/terminal_win.py` — Windows platform and ConPTY terminal adapters.
- `skills/` — Runtime skills shipped to end users (`gsb`, `gsb-agent`), **not** repo development notes.
- `tests/` — Python `unittest` suite (`python3 -m unittest discover -s tests`).

## Swift Build & Restart Pitfalls

- After editing `app/Sources/*.swift`, typecheck fast first:
  ```bash
  swiftc -typecheck -sdk "$(xcrun --show-sdk-path)" app/Sources/*.swift
  ```
- Rebuild the app, refresh the prebuilt binary, and restart the approver:
  ```bash
  ./app/build.sh --update-prebuilt --restart
  ```
- **Do not chain `./app/build.sh --restart` with follow-up tests or `gsb-hook wake` inside the same `shell.exec` session.** On startup, the newly built `approver` detects the updated `GSBRuntimeSHA256` (`ensureHelperRunningAndCurrent`) and runs `gsb install --skip-fda --keep-approver`, which restarts `com.gemini-shell-bridge.helper` and kills all active `shell.exec` PTY sessions mid-flight. Run `build.sh --restart` as a standalone step, then start tests in a fresh session.
- **Do not run `python3 -m unittest` concurrently with `swiftc -O`.** High CPU load can flake timing-sensitive PTY REPL tests.
- Ensure `app/build.sh` retains executable permissions (`chmod +x app/build.sh`) after edits.

## Windows Build, Restart & UIA Parity Standards

- **Zero-NuGet build (`windows/build.ps1`)**: Compile with built-in .NET Framework 4.8 `csc.exe` via:
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File windows\build.ps1
  ```
  Keep `/target:winexe` in `windows/build.ps1` so launching `GeminiShellBridge.exe` never flashes a console window.
- **Keep changes scoped**: Put Windows-specific code strictly under `windows/`, `src/platform_win.py`, and `src/terminal_win.py`. Do not break macOS tests or touch `/Applications/GeminiShellBridge.app`.
- **Interactive Session 1 only**: Never launch `GeminiShellBridge.exe` directly over SSH (Session 0) for UIA or panel testing—UIA cannot see Gemini Desktop windows there. Stop the running process and relaunch in interactive **Session 1** (e.g., via a one-shot `schtasks` task).
- **Kill stale Edge panel windows on restart**: When restarting `GeminiShellBridge.exe`, also terminate any `msedge.exe` process whose `CommandLine` contains `*panel-profile*`; otherwise the new process can hand off to a dead tab bound to the old port and token.
- **Remote automation tips**: Avoid fragile inline PowerShell quoting over SSH; pipe UTF-8 Python scripts directly into the Windows Python interpreter with `sys.stdout.reconfigure(encoding="utf-8")`.
- **macOS parity first (`app/Sources/` is the spec)**:
  - **Prefill (`ApproverEngine.cs`)**: Treat composer placeholders (`"描述任务"`, `"问问 Gemini"`, etc.) as empty instead of checking `""` alone. Gate prefill to Task mode (`IsTaskModeSelected`: skip Ask/`对话` mode via placeholder and `对话`/`任务` segmented button UIA state). After `ValuePattern.SetValue`, wait ~180 ms and do **not** require `@` in read-back (Chromium turns mentions into `@`-less chips); re-check empty before falling back to paste. Use whitespace-collapsed `IsOnlyPrefillContent` checks so partial deletions do not trigger re-prefill.
  - **Remote MCP discovery (`GeminiSyncer.cs` + `TrayController.cs`)**: `/api/preregister/scan-remote` must **replace** `discovered_remote_mcps` via `SetDiscoveredRemoteMcps` (not append), matching macOS `McpPreregisterStore.swift`, and prune previously discovered remote MCPs that disappeared from the fresh scan. Filter modal/action button noise (`"完成"`, `"Done"`, `"取消"`, `"Cancel"`, `"确定"`, `"OK"`, `"保存"`, `"Save"`, `"删除"`, `"Delete"`, `"移除"`, `"Remove"`) out of `DiscoverRemoteMcps()`.
  - **Session scan (`TrayController.cs`)**: Scope `/api/sessions/scan` strictly to the `近期对话` / `Recent` container and avoid broad `Button` matching. Never delete the user's real Gemini chats during live verification.

## Testing & Verification

- Run the full Python test suite after any Python, Skill, i18n, or build-script change:
  ```bash
  python3 -m unittest discover -s tests
  ```
- All UI strings in `app/Sources/` must use `L10n.t(...)` / `L10n.f(...)` and match across both `en.lproj` and `zh-Hans.lproj` (checked by `tests/test_i18n.py`).

## Bundled Skills (`skills/*/SKILL.md`) Rules

- **No command substitution (`$(...)`)** anywhere in `skills/*/SKILL.md`—it violates `tests/test_hooks.py` and triggers Gemini Mac App's Skill safety review rejection.
- Keep `skills/gsb-agent/SKILL.md` **harness-agnostic**: no Gemini-internal tool names, no `gsb-hook wake`, and no `launchctl` or `.app` build instructions.
- Keep `gsb-hook wake` and `gsb-hook reattach` strictly inside `skills/gsb/SKILL.md`.
- After editing either skill, confirm it passes Gemini Mac App's Skill safety review via `approver` auto-sync (`approver.log`: `[skill-sync] synced ...`) or `open -g -W -n -a app/GeminiShellBridge.app --args sync-skill --skill <name>`.

## Git & Release Hygiene

- Never push directly to `main` or create git release tags unless explicitly requested.
- When `app/Sources/` changes, commit the updated `app/prebuilt/GeminiShellBridge` in the same PR.
