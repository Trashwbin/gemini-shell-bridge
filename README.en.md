# gemini-shell-bridge

English | [简体中文](README.md)

Built on **Gemini Mac App's Task Mode**, freeing local MCP servers from macOS Seatbelt sandbox restrictions to unlock full local machine control.

## How It Works & Capabilities

| Mechanism | Restriction Solved | Capabilities Unlocked |
|---|---|---|
| **Unsandboxed Bridge** (stdio MCP → Unix Socket → LaunchAgent) | Official local MCP lacks `mach-lookup`, blocking LaunchServices and Mach services | Unsandboxed local shell capable of driving desktop automation (`cua-driver`), browsers (`ego-browser`), and reading `Desktop`/`Documents`/`Downloads` |
| **SwiftData Injection** (`registrar.py`) | Eliminates manual UI configuration | Automatically registers `Gemini Shell Bridge` with Full Access for files and network |
| **On-Demand Auto-Approver** (Accessibility API) | Every tool call requires clicking Allow manually | `--dangerously-skip-permissions` full-access mode auto-approves all built-in and custom MCP consent cards (off by default in safe mode) |
| **`/tmp` Dual-Write Fallback** (`stdin` + `returnFiles`) | MCP host drops returned `image` blocks and truncates large outputs | Stages images, PDFs, and binary/large outputs under `/tmp/gemini-shell-bridge-<uid>/media/` for direct inspection via `view_file` |

## Prerequisites

- **macOS 14+** (Universal binary for Apple Silicon & Intel) + **Python 3.9+** (Homebrew Python, python.org, or Xcode Command Line Tools) + **Gemini Mac App** (requires **Task Mode**, opened at least once to initialize its local store)
- **Required for Full-Access Mode / Desktop Automation**: enable the auto-registered `GeminiShellBridge.app` in **System Settings → Privacy & Security → Accessibility** (`helper` and `approver` share this bundle identity, enabling both auto-approval and desktop tools like `cua-driver`)

## Usage

```sh
./gemini install [--full-disk-access]         # Assemble & sign GeminiShellBridge.app, install services (optional Full Disk Access card)
./gemini                                      # Safe mode (unsandboxed shell, manual approval)
./gemini --dangerously-skip-permissions       # Full-access mode (auto-approve all MCP tool calls)
./gemini --full-disk-access                   # Require macOS Full Disk Access before launch (for Desktop/Documents/Mail)
./gemini new [--dangerously-skip-permissions] # Open an additional Gemini window without restarting existing ones
./gemini stop                                 # Stop auto-approver and return to safe mode
./gemini doctor                               # Verify services, socket, store, and permissions
./gemini uninstall                            # Unload services and remove socket & connector entry
```

> `--dangerously-skip-permissions` executes local commands automatically under your user account. Do not use it with untrusted external content. Starting or uninstalling gracefully restarts/closes Gemini Mac App to safely update its local store; uninstalling preserves historical backups and logs by default.

## Community

Published in and recognizing the [LINUX DO](https://linux.do) community.
