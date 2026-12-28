# gemini-shell-bridge

English | [简体中文](README.md)

Built on **Gemini Mac App's Task Mode**, freeing local MCP servers from macOS Seatbelt sandbox restrictions to unlock full local machine control.

## How It Works & Capabilities

| Mechanism | Restriction Solved | Capabilities Unlocked |
|---|---|---|
| **Unsandboxed Bridge** (stdio MCP → Unix Socket → LaunchAgent) | Official local MCP lacks `mach-lookup`, blocking LaunchServices and Mach services | Unsandboxed local shell capable of driving desktop automation (`cua-driver`), browsers (`ego-browser`), and reading `Desktop`/`Documents`/`Downloads` |
| **SwiftData Injection** (`registrar.py`) | Eliminates manual UI configuration | Automatically registers `Gemini Shell Bridge` with Full Access for files and network |
| **On-Demand Auto-Approver & Menu Bar Assistant** (Accessibility API + `NSStatusBar`) | Every tool call requires clicking Allow manually; no quick toggle | Menu bar icon lets you toggle auto-prefill, auto-approval, and remote MCP anytime; stays available for remote MCP even before Accessibility is granted, with 1-click native permission prompt |
| **Dynamic Island Attention Notch & Metal Takeover Overlay** (`HumanAttentionDrawer` + Metal) | Background questions or manual confirmations are easy to miss; automated actions lack visual feedback | Zero-GPU amber notch docks to Gemini's top edge when a background chat needs human input, with an expandable jump-to-chat drawer; automatically yields to the 60fps Metal border overlay during active automation |
| **Smart Sidebar & 5-Tab Preferences Panel** (Strategy B auto-rest + `gsb panel`) | Pinned chats hide new threads, collapsed sidebars miss mobile tasks, and bulk chat cleanup is tedious | Quietly docks "All" to the top after manual-scroll cooldown when pinned chats crowd the viewport; silent background sync; temporarily expands hidden sidebars on background remote hints; 5-Tab panel adds full scan, search, jump, protected batch delete, and Subagent harness management |
| **Remote HTTP MCP** (`bridge_http.py` + Cloudflare Tunnel) | Cloud clients like Gemini Web cannot connect to local stdio MCP | Exposes `Gemini Shell Bridge Remote` over `/<256-bit-secret>/mcp` via outbound `cloudflared`, sharing the exact same host `TerminalManager` and session pool |
| **`/tmp` Dual-Write Fallback** (`stdin` + `returnFiles`) | MCP host drops returned `image` blocks and truncates large outputs | Stages images, PDFs, and binary/large outputs under `/tmp/gemini-shell-bridge-<uid>/media/` for direct inspection via `view_file` |

## Prerequisites

- **macOS 14+** (Apple Silicon) + **Python 3.9+** (Homebrew Python, python.org, or Xcode Command Line Tools) + **Gemini Mac App** (requires **Task Mode**, opened at least once to initialize its local store)
- **Required for Full-Access Mode / Desktop Automation**: enable the auto-registered `GeminiShellBridge.app` in **System Settings → Privacy & Security → Accessibility** (`helper` and `approver` share this bundle identity, enabling both auto-approval and desktop tools like `cua-driver`)
- **Optional for Remote MCP**: install `cloudflared` (`brew install cloudflared`), or pass `--no-tunnel` behind your own reverse proxy

## Installation

### Option 1: Download DMG (Recommended)

1. Download the latest `GeminiShellBridge-<version>-arm64.dmg` from [GitHub Releases](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest), open it, and drag `GeminiShellBridge.app` into **Applications**.
2. Release builds are currently ad-hoc signed (not notarized by Apple). If macOS Gatekeeper warns that the app is damaged or from an unverified developer on first launch, clear the quarantine attribute once and relaunch:
   ```sh
   xattr -cr /Applications/GeminiShellBridge.app
   ```
3. Launch the app and use the **General** tab in the menu bar Preferences panel to grant **Accessibility** / **Full Disk Access** as needed and install the global `gsb` CLI symlink into `~/.local/bin/gsb` (no git checkout required).

### Option 2: Install from Source

Clone this repository and run `./bin/gsb install` to assemble and sign `GeminiShellBridge.app`, install background services, and symlink the global `gsb` CLI to `~/.local/bin/gsb`. To build a distributable `.dmg` locally under `dist/`, run `./app/package-dmg.sh` (supports `--zip`, `--sign`, and `--notarize`).

## Usage

```sh
./bin/gsb install [--full-disk-access]        # First-time source install: assemble & sign GeminiShellBridge.app, install services & global gsb CLI
gsb install-cli / gsb uninstall-cli           # Symlink / remove the global gsb CLI in ~/.local/bin (or --dir)
gsb                                           # Safe mode (unsandboxed shell + menu bar assistant, manual approval)
gsb --dangerously-skip-permissions            # Full-access mode (auto-approve all MCP tool calls)
gsb --full-disk-access                        # Require macOS Full Disk Access before launch (for Desktop/Documents/Mail)
gsb new [--dangerously-skip-permissions]      # Open an additional Gemini window without restarting existing ones
gsb panel                                     # Open the native 5-Tab Preferences panel (General / MCP Pre-registration / Remote Terminal / Session Management / Subagent)
gsb preregister [status|add|remove|toggle|mode|bump|clear]  # Manage automatic per-conversation MCP pre-registration
gsb remote                                    # Start remote HTTP MCP in background (Quick Tunnel + pbcopy)
gsb status                                    # Show compact local, connector, and remote MCP status
gsb logs [--stats|--failed|--transport]       # Query structured audit logs (--stats / --failed / --transport)
gsb stop                                      # Stop auto-approver/menu bar assistant and restore manual-approval annotations (if Gemini is running, relaunch 'gsb' for safe mode)
gsb doctor                                    # Verify services, socket, store, and permissions
gsb uninstall                                 # Unload services, stop remote gateway, and remove socket & connector entry
```

> `--dangerously-skip-permissions` executes local commands automatically under your user account. Do not use it with untrusted external content. Starting or uninstalling gracefully restarts/closes Gemini Mac App to safely update its local store; uninstalling preserves historical backups and logs by default.

## Terminal Session Model

Two terminal tools are exposed to the model (alongside `system.info` for host environment and sanitized active session summaries):

- `shell.exec`: starts a new local terminal session (preserving direct `command` + `args` execution, `cwd`, `env`, `stdin`, `returnFiles`), with `yieldMs` (per-call wait cap, default 10s, max 30s; returns `running` + `sessionId` without killing the process) and optional `timeoutMs` (hard process timeout).
- `shell.write`: continues an existing session (`sessionId` required): pass non-empty `chars` to type input (`\u0003` for Ctrl-C), omit or pass empty `""` to wait/read new output without writing bytes, and optionally pass `signal` (`interrupt`/`terminate`/`kill`) or `resize` (`{cols, rows}`).

## Encoded URL References

`shell.exec` and `shell.write` support per-call encoded URLs without a persistent URL table. Apply uniform `^`-escaping across the URL (`^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d`), put it in `encodedUrls`, and reference `{{GSB_URL.<id>}}` (raw substitution for `args`/`env`/`stdin`/`chars`) or `{{GSB_URL_SH.<id>}}` (POSIX single-quoted substitution for inline shell scripts without outer quotes):

```json
{
  "command": "/usr/bin/curl",
  "args": ["-fsSL", "{{GSB_URL.u1}}"],
  "encodedUrls": {"u1": "https^c^s^slinux^ddo^s"}
}
```

- **No encoding tool needed**: uniform character escaping requires zero arithmetic and works without a remote VM; keep raw URLs out of tool arguments. When passing URLs via `env`, prefer a `GSB_*` prefix (e.g. `GSB_URL_TARGET`) to avoid colliding with host environment variables.
- **Long & complex URLs**: up to 128 entries per call and 16 KiB decoded per URL (32768 encoded chars max), restricted to `http` and `https`. Prefer passing long or special-character URLs via `shell.exec` `args` or `env` rather than typing them into interactive line-buffered prompts via `shell.write`.
- **Validation & logging**: helper decodes locally right before exec/write and fails fast on unescaped `:`/`/`/`.`, invalid `^` escapes, or any unknown `GSB_URL` placeholder (leaving ordinary `{{...}}` templates untouched). Mappings are call-scoped, never persisted, and helper metadata logs retain original placeholders. Natural echo inside interactive terminal sessions may appear in terminal output/private session logs and is not redacted by this mechanism.

## Remote MCP (Gemini Web / Cloudflare Tunnel)

`gsb remote` exposes a Streamable HTTP MCP gateway (`Gemini Shell Bridge Remote`, with app icon metadata and `"transport": "remote"` response tagging) over an outbound `cloudflared` tunnel. It shares `mcp_core.py` and the single host `bridge_helper.py` / `TerminalManager` with the local stdio bridge.

```sh
gsb remote                                    # Background Quick Tunnel, copies https://<host>/<secret>/mcp via pbcopy
gsb remote status                             # Show runtime status and URL (also shown in gsb status)
gsb remote logs                               # View redacted audit log (~/Library/Logs/gemini-shell-bridge/remote.log)
gsb remote rotate                             # Rotate the 256-bit secret path (immediately invalidates the old URL)
gsb remote sync                               # Sync the running remote MCP URL into Gemini (replaces stale entry, syncs to Web)
gsb remote stop                               # Stop both cloudflared and the local HTTP MCP gateway

# Fixed domain (Cloudflare Named Tunnel; save once with --save, then just gsb remote --fixed)
gsb remote --fixed --token <CF_TUNNEL_TOKEN> --url https://mcp.example.com --port 18765 --save
gsb remote --fixed

# Extra flags: --sync | --no-sync | --tunnel <name> | --ttl 2h
```

- **One-click auto-sync to Gemini Mac & Web**: after starting or rotating the remote URL in the terminal, you are prompted `[y/N]` (`y`/`yes` to sync, Enter to skip, or pass `--sync` / `--no-sync` to skip the prompt). Syncing expands any collapsed sidebar and “More” section, removes stale old entries to prevent duplicates, pastes the new URL, and returns to your original chat.
- **Off by default & secret-path isolation**: requests must hit `/<256-bit-secret>/mcp` (constant-time verified); all other paths including `/` and `/mcp` return `404`. Proxy environment variables are stripped for `cloudflared` (preventing Clash/Mihomo loopback hijacking), and responses `>= 4 KiB` are gzip-compressed automatically.
- **Upgrade hygiene**: `gsb install` stops any stale remote gateway before updating; `--fixed` / `--no-tunnel` gateways automatically restart in place keeping the same URL, while ephemeral Quick Tunnels stay stopped for manual restart.

## Menu Bar Assistant

Running `gsb` keeps the **Gemini Shell Bridge** icon available in the macOS menu bar:

- **Remote MCP controls (no Accessibility required)**: toggle remote MCP on/off (automatically uses `--fixed` if saved, otherwise Quick Tunnel), copy URL, rotate secret path, trigger “Sync to Gemini (Mac/Web)”, or open `remote.log`—fully synced with CLI state. When Accessibility is granted and Gemini is running, starting or rotating remote MCP also auto-syncs it to Gemini.
- **Auto-prefill & auto-approval**: when Accessibility is not yet granted, the menu top shows an Accessibility authorization item that clears any stale signature entry and pops up a floating drag-card; drag the app icon straight into the Accessibility list to enable it and auto-dismiss the card. Once trusted, toggle `@Gemini Shell Bridge` auto-prefill and consent card auto-approval anytime.
- **Dynamic Island human-attention notch & drawer**: when a background conversation asks a question or requires manual confirmation, a zero-GPU amber capsule docks to the top center of Gemini's window; click to expand the drawer, jump straight to that chat, or dismiss it. Automatically yields to the 60fps Metal takeover border while GSB is actively operating Gemini.
- **Smart sidebar & silent background approval**: background cloud sync runs silently without flashing borders; when pinned chats crowd the top viewport, the sidebar quietly docks the conversation list to the top after manual-scroll/hover cooldown (25s foreground / 8s background) to reveal ~2x more chats; if you keep the sidebar collapsed, incoming mobile/remote hints while Gemini is in the background trigger a silent temporary expand-approve-collapse pass.
- **Session Management & Subagent (5-Tab Preferences panel)**: open `gsb panel` and switch to **Session Management** to scan the full sidebar, search/filter chats, spot pinned and GSB subagent badges, jump straight to any conversation, or run safe batch deletion with automatic protection for pinned and active chats; use the **Subagent** tab to connect external AI harnesses and configure anti-disturbance background GC.

## `gsb agent` Native Subagent Engine

Turn your logged-in local Gemini Mac App into an async-first background subagent engine for Antigravity, Claude Code, Codex, OpenCode, Cursor, ZCode, DeepSeek Harness, or shell scripts via `gsb agent` CLI, `gsb-agent` stdio MCP, and the thin `gsb-agent` Skill:

```sh
gsb agent setup [--status|--snippet]             # Auto-detect and register gsb-agent MCP & Skill (or inspect status / print universal JSON snippet)
gsb agent config                                 # View or update default cleanup policy, model, timeout, and auto-GC
gsb agent run "Review recent diff" --dir . --cleanup after_done  # Also supports `gsb agent spawn` alias
gsb agent status [task_id]                       # Instant status & inline result (<=24 KB)
gsb agent send <task_id> "Check edge cases too"  # Async follow-up in the same conversation
gsb agent close <task_id>                        # Stop and delete temporary sidebar conversation
gsb agent cleanup --all-done                     # Batch remove finished temporary subagent chats
```

- **Slotless & 3-layer auto-cleanup**: every dispatch creates a clean chat with pre-registered `@` MCPs appended at the end of the prompt (keeping sidebar titles clean, with legacy leading `@` tokens automatically stripped in Session Management and the Dynamic Island drawer), writes task artifacts to `~/.gsb/tasks/<task_id>/` (zero spaces, clean target git repos), and cleans up temporary sidebar conversations via per-task policy (`after_done` / default `ttl:30m` / `keep`), explicit `close`/`cleanup`, and a 5-minute background GC inside the menubar assistant (strictly ledger-whitelisted exact `conv_id`s, never touching active or user chats).

## Community

Published in and recognizing the [LINUX DO](https://linux.do) community.
