<p align="center">
  <img src="docs/assets/app-icon.png" alt="Gemini Shell Bridge" width="96" height="96">
</p>

<h1 align="center">Gemini Shell Bridge</h1>

<p align="center">
  Run an unsandboxed local terminal directly from Gemini for macOS Task Mode.<br>
  Auto-approval, model guard, remote access, session manager, and subagents — in one menu bar app.<br>
  No client patching. Ready out of the box.
</p>

<p align="center">
  <a href="https://github.com/Trashwbin/gemini-shell-bridge/releases/latest">Download DMG</a> ·
  <a href="docs/usage.md">Usage Guide</a> ·
  <a href="#building-from-source">Build from Source</a> ·
  <a href="https://linux.do">LINUX DO</a> ·
  <a href="README.md">简体中文</a>
</p>

---

Gemini for macOS runs Task Mode commands inside a Seatbelt sandbox with restricted filesystem, network, and interactive CLI access. Gemini Shell Bridge runs on the host as a local MCP server and menu bar companion app, giving Gemini a real macOS PTY terminal while adding auto-approval, model drift protection, remote access, and conversation management.

> **Security note:** Enabling **Auto-Approve Confirmation Cards** or `--dangerously-skip-permissions` allows Gemini to run local commands with your user privileges without manual confirmation. Do not use this mode with untrusted external content.

## Preview

<p align="center">
  <img src="docs/assets/takeover-glow.jpg" alt="Gemini Shell Bridge takeover glow and top-edge status notch" width="720">
</p>

<p align="center">
  <img src="docs/assets/panel-general-en.png" alt="General settings panel" width="350">
  &nbsp;
  <img src="docs/assets/panel-subagent-en.png" alt="Subagent integration panel" width="350">
</p>

## What it can do

- **5-Tab native menu bar panel** — Manage permissions, auto-approval, the Hooks event bus, conversation cleanup, remote tunnels, keep-awake (`SleepAssertionController`), and command audit logs (`gsb logs` / `audit.jsonl`) across **General / Hooks / Sessions / Remote / Subagents**.
- **Unsandboxed local terminal & auto-synced Terminal Skill** — Execute commands, access local directories, and reach the network as your macOS user via persistent PTY sessions (`shell.exec` / `shell.write`); automatically syncs the bundled `gsb` Terminal Skill into Gemini so the model mounts native folders and follows long-task workflows.
- **One-click auto-approval & Model Guard** — Automatically detects and confirms Gemini tool approval cards (pause or resume anytime), and monitors the model selector after send to restore your original model if Gemini silently falls back during peak load.
- **Hooks event bus (compaction re-attach & proactive wake)** — Per-conversation `HookEventBus` with circuit breaking: prefills `@MCP` in new Task Mode chats, automatically re-attaches MCPs after context compaction via `gsb-hook reattach`, and wakes idle conversations when long commands finish via `gsb-hook wake`.
- **Remote terminal access** — Exposes the local terminal as a Streamable HTTP MCP over Cloudflare Tunnel (quick tunnel or fixed Cloudflare Named Tunnel domain), protected by a 256-bit random path secret (`/<secret>/mcp`), so you can control your Mac from Gemini web or mobile.
- **Conversation manager** — Scan, search, jump to, and batch-delete historical Gemini conversations from a dedicated panel.
- **Subagent dispatch (`gsb agent`)** — Use the local Gemini Mac app as a scriptable background subagent with Turn 1 native folder mounting (`dirs` / `client:connect_folders`) and popup-free model selection/restoration; one-click detection and setup for 12 mainstream AI tools (including Gemini Mac App `gsb-agent` Skill sync, Claude Code, Codex, OpenCode, Cursor, Antigravity, ZCode, DeepSeek Harness, CodeBuddy, Qwen Code, Kimi Code, and Trae).

## How it works

- **Host-side MCP server & audit log** — A standalone Python MCP server manages real `pty` sessions on the host so pure menu bar UI restarts do not interrupt running commands (version or runtime upgrades reconcile and restart the background helper and close old tunnels, so wait for active long-running commands before upgrading), records structured command history in `audit.jsonl` (queryable via `gsb logs`), and holds sleep assertions while active.
- **macOS Accessibility API & Hooks bus** — Watches approval cards, prompt sends, and the model menu through standard AX APIs while `HookEventBus` coordinates compaction re-attach and background wakeups, without injecting into or modifying the Gemini app binary.
- **Cloudflare Tunnel bridge** — Remote mode runs `cloudflared` (using Cloudflare Named Tunnel's `--token` / `TUNNEL_TOKEN` in fixed-domain mode) and authenticates requests via a 256-bit random path secret `/<secret>/mcp` (all other paths return `404`), exposing the same host terminal to web and mobile clients.
- **Update check & permission reconciliation** — Checks GitHub Releases for updates, resets stale Accessibility entries when the app version or signature changes, and guides re-granting permissions.

## Requirements

| Requirement | Details |
| --- | --- |
| **OS** | macOS 14 or later (Apple Silicon) |
| **Client** | Gemini Mac app installed and signed in (used in Task Mode) |
| **Permissions** | Accessibility (auto-approval, Model Guard, session manager, subagents) and Full Disk Access (as needed) |
| **Remote mode (optional)** | `cloudflared`, installable in one click from the settings panel |

## Getting started

1. Download the latest `GeminiShellBridge-<version>-arm64.dmg` from [Releases](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest).
2. Open the DMG and drag `GeminiShellBridge.app` into **Applications**.
   - When upgrading from an earlier version, quit the running Gemini Shell Bridge from the menu bar first, then drag and choose **Replace**.
3. Current builds are not notarized by Apple. If macOS reports the app as damaged or from an unverified developer on first launch, run once in Terminal:
   ```sh
   xattr -cr /Applications/GeminiShellBridge.app
   ```
4. Launch the app, grant the requested permissions in the **General** tab, and optionally install the global `gsb` CLI.
   - If permissions stop working after an upgrade, remove the old entry with **−** in System Settings and add the new app again.

## Building from source

```sh
git clone https://github.com/Trashwbin/gemini-shell-bridge.git
cd gemini-shell-bridge
./bin/gsb install
```

To package a local DMG installer (written to `dist/`):

```sh
./app/package-dmg.sh
```

## Documentation

| Document | Contents |
| --- | --- |
| [docs/usage.md](docs/usage.md) | `gsb` CLI commands, terminal tool reference, URL encoding, Cloudflare Tunnel, and subagent usage (Chinese) |
| [docs/hooks-architecture.md](docs/hooks-architecture.md) | Hooks event bus, compaction re-attach (`gsb-hook reattach`), and proactive wake (`gsb-hook wake`) architecture (Chinese) |
| [docs/compaction-reattach-and-terminal-ux.md](docs/compaction-reattach-and-terminal-ux.md) | Context compaction auto re-attach and terminal output hygiene design (Chinese) |
| [docs/terminal-session-design.md](docs/terminal-session-design.md) | Persistent PTY terminal session and concurrency design (Chinese) |
| [docs/gsb-agent-design.md](docs/gsb-agent-design.md) | `gsb agent` subagent orchestration and model switching (Chinese) |
| [docs/gemini-app-mcp-reverse-analysis.md](docs/gemini-app-mcp-reverse-analysis.md) | Analysis of Gemini Mac app MCP integration (Chinese) |
