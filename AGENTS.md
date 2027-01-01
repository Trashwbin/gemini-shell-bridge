# AGENTS.md

Development guardrails for AI coding agents working in `gemini-shell-bridge`.

## Repository Layout

- `src/` — Python CLI (`bin/gsb`), local/remote MCP servers, terminal session helper, hook bus, and subagent runner/MCP.
- `app/Sources/`, `app/Resources/` — macOS Swift menu bar assistant (`GeminiShellBridge.app`), AX approver, subagent dispatcher, and `.lproj` localization tables.
- `app/prebuilt/GeminiShellBridge` — Checked-in prebuilt Swift binary; must stay in sync with `app/Sources/`.
- `skills/` — Runtime skills shipped to end users (`gemini-shell-bridge`, `gsb-agent`), **not** repo development notes.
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

## Testing & Verification

- Run the full Python test suite after any Python, Skill, i18n, or build-script change:
  ```bash
  python3 -m unittest discover -s tests
  ```
- All UI strings in `app/Sources/` must use `L10n.t(...)` / `L10n.f(...)` and match across both `en.lproj` and `zh-Hans.lproj` (checked by `tests/test_i18n.py`).

## Bundled Skills (`skills/*/SKILL.md`) Rules

- **No command substitution (`$(...)`)** anywhere in `skills/*/SKILL.md`—it violates `tests/test_hooks.py` and triggers Gemini Mac App's Skill safety review rejection.
- Keep `skills/gsb-agent/SKILL.md` **harness-agnostic**: no Gemini-internal tool names, no `gsb-hook wake`, and no `launchctl` or `.app` build instructions.
- Keep `gsb-hook wake` and `gsb-hook reattach` strictly inside `skills/gemini-shell-bridge/SKILL.md`.
- After editing either skill, confirm it passes Gemini Mac App's Skill safety review via `approver` auto-sync (`approver.log`: `[skill-sync] synced ...`) or `open -g -W -n -a app/GeminiShellBridge.app --args sync-skill --skill <name>`.

## Git & Release Hygiene

- Never push directly to `main` or create git release tags unless explicitly requested.
- When `app/Sources/` changes, commit the updated `app/prebuilt/GeminiShellBridge` in the same PR.
