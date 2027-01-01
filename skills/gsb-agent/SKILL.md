---
name: gsb-agent
description: Delegate independent coding, code review, test authoring, debugging, or research to the local Gemini Mac App via `gsb-agent` MCP or `gsb agent` CLI. Trigger when offloading high-volume exploration or quota-heavy work to keep the main context clean, or fanning out independent modules and review perspectives in parallel.
---

# `gsb-agent` Subagent Orchestration Guide

Use `gsb-agent` MCP (`spawn`, `send`, `status`, `close`, `cleanup`)—or `gsb agent` CLI—to run isolated, slotless background subagents in the local Gemini Mac App.

## 1. Delegation & Context Hygiene
- **Delegate** self-contained work that would bloat the main thread: multi-file codebase/web research, verbose test/log triage, localized feature/bugfix/refactor slices, test authoring, docs updates, or independent code review.
- **Keep in main agent** trivial 1–2 line edits, tightly coupled sequential design/edit loops needing shared state, or interactive host-auth commands (`git push`, `ssh`, `npm publish`).
- Decompose by **context boundary**, not arbitrary work type—avoid lossy "telephone game" handoffs across tightly coupled steps.

## 2. Decomposition & Parallel Fan-Out
- When a task splits into independent research angles, distinct review lenses (e.g., correctness, security, tests, docs), or non-overlapping modules, **fan out by calling `spawn` in parallel**—one focused subagent per slice.
- Prefer multiple narrow, parallel subagents over one broad catch-all prompt: each operates in a sharper context and wall-clock time drops to the slowest slice.

## 3. Explicit Ownership & Self-Contained Briefs
Every subagent starts fresh with zero parent history. Each `spawn` prompt must be self-contained:
- **Goal & workspaces**: absolute primary `dir`, optional `dirs` (additional directories to mount alongside `dir` for cross-repo or monorepo tasks), short `role`, and concrete objective.
- **Automatic native file tools**: the subagent automatically mounts `dir` (plus any `dirs`) on Turn 1 via `client:connect_folders` to unlock Gemini's native file tools (`view_file`, `replace_file_content`, `multi_replace_file_content`, `write_to_file`, `grep_search`, `find_by_name`, `list_dir`) for reading and editing, while using `shell.exec` for host commands, tests/builds, `git`, and writing `result.md`.
- **File ownership**: explicit read/write boundaries; parallel writers MUST receive strictly disjoint file sets so they never clobber each other.
- **Verification**: exact test, lint, or build commands the subagent must run and report.
- **Artifact handoff**: reference workspace files or prior `~/.gsb/tasks/<task_id>/result.md` paths instead of pasting long transcripts into prompts.

## 4. Lifecycle & Cleanup
- **Iterate (`send`) vs. fresh (`spawn`)**:
  - Call `send(task_id, message)` to iterate in the same uncleaned conversation when prior exploration context helps (e.g., fixing review findings on the same slice).
  - Call a fresh `spawn` when an unbiased perspective or black-box verification is required (e.g., independent review of another agent's edits).
- **Async polling discipline**:
  - `spawn` and `send` return `status: "running"` in ~3s with `task_id`, `conv_id`, and `result_path`. Never re-spawn an already-running task.
  - Never spin-poll in a tight loop—continue other work while subagents run, then check `status(task_id)` every ~60s (or rely on MCP `notifications/message` when supported, or `gsb agent run --wait` in CLI scripts).
- **Cleanup discipline**:
  - One-shot review, research, or verification -> `cleanup: "after_done"` (auto-deletes sidebar chat right after `result.md` completes).
  - Multi-turn dev work that may need `send` -> omit `cleanup` (defaults to `ttl:30m`).
  - Once results are reviewed and no follow-up is needed, call `close(task_id)` promptly (preserves `~/.gsb/tasks/<task_id>/result.md` by default), or `cleanup(all_done=true)` after a parallel batch.
- **Blocked / `stuck_at_start` recovery**:
  - If a task exits with `outcome: "blocked"` (`stuck_at_start`), check `gsb status` and restart `approver` (`launchctl kickstart -k gui/$(id -u)/com.gemini-shell-bridge.approver`, required after rebuilding `GeminiShellBridge.app`) before retrying; pass `--cleanup keep` temporarily if you need to inspect where the subagent stalled.

## 5. Integration Responsibility
- **Subagents own** localized implementation or analysis, scoped verification, and writing a concise report to `result.md`.
- **Main agent owns** cross-module integration, conflict resolution across parallel slices, final end-to-end verification, and the unified response.

## Quick Tool Reference

| Tool | Role | Key Discipline |
|---|---|---|
| `spawn` | Start isolated subagent (~3s async) | Params: `dir`, `prompt`, optional `dirs`, `role`, `cleanup`, `timeout_min`; parallel fan-out with disjoint write scopes |
| `send` | Async follow-up in same chat (~3s) | Params: `task_id`, `message`, optional `timeout_min`; iterate on same slice; use fresh `spawn` for unbiased review |
| `status` | Non-blocking poll / task list | Never spin-poll; check every ~60s while `running` or use MCP completion notifications |
| `close` | Stop & delete one sidebar chat | Call once reviewed; keeps `result.md` on disk unless `purge_files=true` |
| `cleanup` | Batch-remove finished sidebar chats | Strictly ledger-whitelisted; use `all_done=true` after parallel batches |
