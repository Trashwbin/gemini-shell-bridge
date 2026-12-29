# Gemini Shell Bridge

[简体中文](README.md) | English

Gemini Shell Bridge is a lightweight companion app for the Gemini Mac App. It gives Task Mode unsandboxed local shell access, along with auto-approval, remote access, session management, and subagent support.

👉 [Download Latest Release](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest)
👉 [CLI & Advanced Usage](docs/usage.md)
👉 [Build from Source](#build-from-source)

## Features

- Run local shell commands, scripts, and access local directories directly from Gemini Task Mode without sandbox restrictions.
- Toggle auto-approval for tool consent cards from the menu bar.
- Automatically attach selected MCPs when sending messages, and keep your selected model if peak-load fallback switches it.
- Expose your local shell over Cloudflare Tunnel so you can use it from Gemini Web or mobile.
- Built-in session manager to scan, search, jump to, and batch-delete Gemini chat history.
- Use your local Gemini Mac App as a background subagent for Claude Code, Codex, Cursor, and other AI tools.
- Automatic GitHub Releases update checks and one-click `gsb` CLI installation.

## Installation

1. Download the latest `GeminiShellBridge-<version>-arm64.dmg` from [Releases](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest).
2. Open the DMG and drag `GeminiShellBridge.app` into **Applications**.
   - When upgrading, quit the running Gemini Shell Bridge from the menu bar first, then drag and choose **Replace**.
3. Current releases are not Apple-notarized. If macOS reports the app is damaged or from an unidentified developer on first launch, run once in Terminal:
   ```sh
   xattr -cr /Applications/GeminiShellBridge.app
   ```
4. Launch the app and grant **Accessibility** and **Full Disk Access** as needed from the **General** tab.
   - If permissions stop working after an upgrade, select the old entry in System Settings, click `-` to remove it, and add the new app again.

## System Requirements

- macOS 14 or later (Apple Silicon)
- Gemini Mac App installed and signed in (used in Task Mode)
- `cloudflared` for Remote Terminal (optional; can be installed from the settings panel)

## Build from Source

```sh
git clone https://github.com/Trashwbin/gemini-shell-bridge.git
cd gemini-shell-bridge
./bin/gsb install
```

To package a distributable DMG (output in `dist/`):

```sh
./app/package-dmg.sh
```

For CLI flags, fixed-domain tunnel setup, and subagent commands, see [CLI & Advanced Usage](docs/usage.md).

## Security Note

When auto-approval or `--dangerously-skip-permissions` is enabled, Gemini executes local commands with your user privileges. Avoid running untrusted prompts in that mode.

## Community

Published in the [LINUX DO](https://linux.do) community.
