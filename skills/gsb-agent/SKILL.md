---
name: gsb-agent
description: Delegate independent coding, review, test-writing, or research tasks to the local Gemini Mac App via `gsb-agent` MCP or `gsb agent` CLI (clean slotless conversations with 3-layer automatic cleanup).
---

# `gsb-agent` Subagent Delegation Guide

Use the `gsb-agent` MCP server (or `gsb agent` CLI) to offload self-contained work to the user's local Gemini Mac App in the background.

## When to Delegate
- **Good fits**: PR/diff code review, writing unit tests, adding docs/types, localized bug fixes or refactors with clear file boundaries, and independent codebase/web research.
- **Do directly instead**: 1–2 line trivial edits, tightly coupled multi-file architecture work, or commands requiring interactive host credentials (`git push`, `ssh`, `npm publish`).

## Async Workflow & Discipline
1. **Dispatch asynchronously (`spawn`)**: Pass an absolute `dir`, clear `prompt` (goal, allowed scope, verification commands), short `role`, and appropriate `cleanup` policy:
   - One-shot review / lookup -> `cleanup: "after_done"` (auto-deletes the temporary sidebar chat immediately after `result.md` finishes).
   - Multi-turn dev work that may need follow-ups -> omit `cleanup` (defaults to `ttl:30m`).
2. **Never spin-poll**: `spawn` and `send` return `status: "running"` in ~3s. Continue parallel work or schedule a ~60s check before calling `status(task_id)`. Never re-spawn a running task.
3. **Follow up (`send`)**: Use `send(task_id, message)` to iterate in the same conversation while it is uncleaned.
4. **Clean up promptly (`close` / `cleanup`)**: Once you have reviewed the result and no further follow-up is needed, call `close(task_id)` to remove the temporary conversation from Gemini's sidebar (on-disk `~/.gsb/tasks/<task_id>/result.md` is preserved by default). Use `cleanup(all_done=true)` to batch-remove finished tasks anytime.
