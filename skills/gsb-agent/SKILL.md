---
name: gsb-agent
description: Delegate independent coding, code review, test authoring, debugging, or research to the local Gemini Mac App via `gsb-agent` MCP or `gsb agent` CLI. Trigger when offloading high-volume exploration or quota-heavy work to keep the main context clean, fanning out independent modules and review perspectives in parallel, or pairing long-running subagents with composable `gsb-hook wake` watchers in `shell.exec`.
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

## 4. Lifecycle, Composable `gsb-hook wake` & Cleanup
- **Iterate (`send`) vs. fresh (`spawn`)**:
  - Call `send(task_id, message)` to iterate in the same uncleaned conversation when prior exploration context helps (e.g., fixing review findings on the same slice).
  - Call a fresh `spawn` when an unbiased perspective or black-box verification is required (e.g., independent review of another agent's edits).
- **Avoid spin-polling—compose `gsb-hook wake` on the host for multi-minute waits**:
  - `spawn` and `send` return `status: "running"` in ~3s with `task_id`, `conv_id`, and `result_path`. Never re-spawn an already-running task.
  - If you have other local work to do right away, continue working and check `status(task_id)` afterwards.
  - If you are only waiting for one or more subagents to finish (typically 2–5 minutes), do **not** burn turns polling in chat. Instead, start a lightweight host watcher in `shell.exec` (e.g., a short Python script polling `gsb agent status --json` or checking `~/.gsb/tasks/<task_id>/result.md` every 5–10s) that waits until all target tasks leave `running` and then calls:
    `/tmp/gemini-shell-bridge-<uid>/gsb-hook wake --conv <parent_conv_id> --message "<concise completion summary with result paths>"`
  - Obtain `<parent_conv_id>` (`c_<id>`) directly from your sandbox workspace directory (`/working_dir/c_<id>`) or `GEMINI_WORKSPACE_DIR` and pass it explicitly via `--conv c_<id>`.
  - Once the watcher is confirmed running, **end the current turn cleanly**—the host waits at zero token cost and `HookEventBus` wakes this exact conversation automatically once every subagent finishes.
- **Cleanup discipline**:
  - One-shot review, research, or verification -> `cleanup: "after_done"` (auto-deletes sidebar chat right after `result.md` completes).
  - Multi-turn dev work that may need `send` -> omit `cleanup` (defaults to `ttl:30m`).
  - Once results are reviewed and no follow-up is needed, call `close(task_id)` promptly (preserves `~/.gsb/tasks/<task_id>/result.md` by default), or `cleanup(all_done=true)` after a parallel batch.

## 5. Integration Responsibility
- **Subagents own** localized implementation or analysis, scoped verification, and writing a concise report to `result.md`.
- **Main agent owns** cross-module integration, conflict resolution across parallel slices, final end-to-end verification, and the unified response.

## Quick Tool Reference

| Tool | Role | Key Discipline |
|---|---|---|
| `spawn` | Start isolated subagent (~3s async) | Params: `dir`, `prompt`, optional `dirs`, `role`, `cleanup`, `timeout_min`; parallel fan-out with disjoint write scopes |
| `send` | Async follow-up in same chat (~3s) | Params: `task_id`, `message`, optional `timeout_min`; iterate on same slice; use fresh `spawn` for unbiased review |
| `status` | Non-blocking poll / task list | Avoid spin-polling; for multi-minute waits, pair a host watcher in `shell.exec` with `gsb-hook wake` and yield |
| `close` | Stop & delete one sidebar chat | Call once reviewed; keeps `result.md` on disk unless `purge_files=true` |
| `cleanup` | Batch-remove finished sidebar chats | Strictly ledger-whitelisted; use `all_done=true` after parallel batches |
