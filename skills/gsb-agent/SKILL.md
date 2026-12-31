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
- **Goal & workspace**: absolute `dir`, short `role`, and concrete objective.
- **File ownership**: explicit read/write boundaries; parallel writers MUST receive strictly disjoint file sets so they never clobber each other.
- **Verification**: exact test, lint, or build commands the subagent must run and report.
- **Artifact handoff**: reference workspace files or prior `~/.gsb/tasks/<task_id>/result.md` paths instead of pasting long transcripts into prompts.

## 4. Lifecycle & Fresh vs. Follow-Up Semantics
- **Iterate (`send`) vs. fresh (`spawn`)**:
  - Call `send(task_id, message)` to iterate in the same uncleaned conversation when prior exploration context helps (e.g., fixing review findings on the same slice).
  - Call a fresh `spawn` when an unbiased perspective or black-box verification is required (e.g., independent review of another agent's edits).
- **Pure async—never spin-poll**: `spawn` and `send` return `status: "running"` in ~3s with `task_id`, `conv_id`, and `result_path`. Continue other work or wait ~60s before calling `status(task_id)`. Never re-spawn an already-running task.
- **Cleanup discipline**:
  - One-shot review, research, or verification -> `cleanup: "after_done"` (auto-deletes sidebar chat right after `result.md` completes).
  - Multi-turn dev work that may need `send` -> omit `cleanup` (defaults to `ttl:30m`).
  - Once results are reviewed and no follow-up is needed, call `close(task_id)` promptly (preserves `~/.gsb/tasks/<task_id>/result.md` by default), or `cleanup(all_done=true)` after a parallel batch.

## 5. Parent-Session Auto-Wakeup (Zero-Poll in Gemini Mac App)
When orchestrating subagents from inside a **Gemini Mac App** conversation, pass your own conversation ID (`c_...`, found as the basename of your workspace directory `/working_dir/c_<id>`) via `parent_conv_id` / `--parent-conv`:
- **Single subagent**: `spawn(..., parent_conv_id="c_<id>")` (or `gsb agent run --parent-conv c_<id> ...`). `wake_parent` defaults to `true` whenever `parent_conv_id` is set.
- **Parallel fan-out barrier**: pass the same `wake_group` (e.g. `wake_group="review-batch"`) to all sibling `spawn` calls. The monitor holds an atomic barrier and wakes the parent **once** with a combined summary after the last sibling finishes (no duplicate wakeups).
- **Zero polling**: after dispatching with `parent_conv_id`, state that you are waiting for the subagent(s) and **end your turn immediately**. `HookEventBus` + `SafeTurnDispatcher` will automatically wake this exact conversation with `@Gemini Shell Bridge` attached once the task(s) reach a terminal state (`completed`, `failed`, or `timed_out`).
- **Safety invariants**: never guess `parent_conv_id`, never pass a subagent's own `conv_id` as `parent_conv_id` (self-wake is blocked), and `close`/`cancelled` tasks never wake the parent.

## 6. Integration Responsibility
- **Subagents own** localized implementation or analysis, scoped verification, and writing a concise report to `result.md`.
- **Main agent owns** cross-module integration, conflict resolution across parallel slices, final end-to-end verification, and the unified response.

## Quick Tool Reference

| Tool | Role | Key Discipline |
|---|---|---|
| `spawn` | Start isolated subagent (~3s async) | Parallel fan-out; disjoint write scopes; pass `parent_conv_id` (+ `wake_group`) for zero-poll wakeup |
| `send` | Async follow-up in same chat (~3s) | Iterate on same slice; inherits `parent_conv_id`/`wake_parent`; refreshes TTL |
| `status` | Non-blocking poll / task list | Check every ~60s (or skip polling when `parent_conv_id` wakeup is used); returns inline `result` (<=24 KB) or preview + `result_path` |
| `close` | Stop & delete one sidebar chat | Call once reviewed; keeps `result.md` on disk unless `purge_files=true` |
| `cleanup` | Batch-remove finished sidebar chats | Strictly ledger-whitelisted; use `all_done=true` after parallel batches |
