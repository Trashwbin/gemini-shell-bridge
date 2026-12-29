<p align="center">
  <img src="docs/assets/app-icon.png" alt="Gemini Shell Bridge" width="96" height="96">
</p>

<h1 align="center">Gemini Shell Bridge</h1>

<p align="center">
  让 Gemini Mac 客户端的任务模式直接运行无沙盒的本机终端。<br>
  自动审批、模型保持、远程访问、会话管理与子代理，集成在一个菜单栏应用里。<br>
  不修改客户端，开箱即用。
</p>

<p align="center">
  <a href="https://github.com/Trashwbin/gemini-shell-bridge/releases/latest">下载 DMG</a> ·
  <a href="docs/usage.md">进阶用法</a> ·
  <a href="#从源码构建">从源码构建</a> ·
  <a href="https://linux.do">LINUX DO</a> ·
  <a href="README.en.md">English</a>
</p>

---

Gemini Mac 客户端的任务模式运行在 Seatbelt 沙盒内，无法自由访问本机文件系统、网络或交互式命令行工具。Gemini Shell Bridge 作为本机 MCP 服务与菜单栏伴侣应用运行在宿主机上，把真实的 macOS PTY 终端桥接给 Gemini，并补齐自动审批、模型防回落、远程访问与历史会话管理等日常高频能力。

> **安全提示**：开启「自动审批确认卡片」或 `--dangerously-skip-permissions` 后，Gemini 会以当前用户权限直接执行本机命令。请勿在该模式下处理不可信的外部内容。

## 预览

<p align="center">
  <img src="docs/assets/takeover-glow.jpg" alt="Gemini Shell Bridge 接管光效与顶部状态提示" width="720">
</p>

<p align="center">
  <img src="docs/assets/panel-general.png" alt="通用设置面板" width="350">
  &nbsp;
  <img src="docs/assets/panel-subagent.png" alt="子代理接入面板" width="350">
</p>

## 能做什么

- **无沙盒本机终端** — 在 Gemini 任务模式中以当前用户身份执行命令、读写本地目录与访问网络，并通过持久 PTY 会话（`shell.exec` / `shell.write`）运行交互式 CLI、开发服务器和 TUI 程序。
- **菜单栏一键自动审批** — 自动识别并确认 Gemini 的工具确认卡片，省去反复手动点击；随时可从菜单栏暂停或恢复。
- **自动附带 MCP 与模型保持（Model Guard）** — 发送消息时自动带上已选 MCP，并在发送后持续检查模型选择器；遇到高峰期被上游静默回落到其他模型时，自动切回原模型。
- **远程终端访问** — 通过 Cloudflare Tunnel 将本机终端暴露为远程 HTTP MCP，支持临时域名或固定域名（Token 认证），在 Gemini 网页版或手机端直接操作本机。
- **历史会话管理** — 内置会话管理面板，支持扫描、搜索、跳转和批量清理 Gemini 历史对话。
- **子代理调度（`gsb agent`）** — 将本机 Gemini Mac 客户端封装成可调用的后台子代理，支持无弹窗指定模型并在派发后自动恢复原模型，方便接入 Claude Code、Codex、Cursor 等外部工具。

## 工作原理

- **宿主机本地 MCP 服务** — 在本机以独立后台服务运行 Python MCP 与 `pty` 会话管理器，界面重启或升级时不会中断正在执行的终端命令。
- **macOS 辅助功能驱动** — 通过系统 Accessibility API 监听审批卡片、发送事件与模型菜单，不注入也不修改 Gemini 客户端二进制文件。
- **Cloudflare Tunnel 远程桥接** — 开启远程模式后，由 `cloudflared` 建立加密隧道并配合 Bearer Token 鉴权，把同一套本机终端能力提供给网页端与移动端。
- **更新检查与权限对账** — 内置 GitHub Releases 更新提醒；版本或签名变更导致系统权限失效时，自动重置旧的辅助功能条目并引导重新授权。

## 系统要求

| 项目 | 说明 |
| --- | --- |
| **系统** | macOS 14 或更高版本（Apple Silicon） |
| **客户端** | 已安装并登录的 Gemini Mac 客户端（需在任务模式下使用） |
| **权限** | 辅助功能（自动审批、模型保持、会话管理与子代理）与完全磁盘访问（按需授予） |
| **远程模式（可选）** | `cloudflared`，可在设置面板内一键安装 |

## 快速开始

1. 前往 [Releases](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest) 下载最新的 `GeminiShellBridge-<version>-arm64.dmg`。
2. 打开 DMG，将 `GeminiShellBridge.app` 拖入 **Applications**。
   - 如果是从旧版本升级，请先在菜单栏退出正在运行的 Gemini Shell Bridge，再拖入并选择「替换」。
3. 当前版本暂未经过 Apple 公证。首次打开若提示「已损坏」或「无法验证开发者」，在终端执行一次：
   ```sh
   xattr -cr /Applications/GeminiShellBridge.app
   ```
4. 启动后，在菜单栏面板的「通用」页按引导授予权限，并按需安装全局 `gsb` 命令行工具。
   - 升级后如果权限未生效，在系统设置里先选中旧条目点「-」删除，再重新添加新版。

## 从源码构建

```sh
git clone https://github.com/Trashwbin/gemini-shell-bridge.git
cd gemini-shell-bridge
./bin/gsb install
```

如需在本地打包 DMG 安装包（输出至 `dist/`）：

```sh
./app/package-dmg.sh
```

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/usage.md](docs/usage.md) | `gsb` 命令行参数、终端工具说明、URL 编码、Cloudflare Tunnel 与子代理用法 |
| [docs/terminal-session-design.md](docs/terminal-session-design.md) | 持久 PTY 终端会话与并发管理设计 |
| [docs/gsb-agent-design.md](docs/gsb-agent-design.md) | `gsb agent` 子代理调度与模型切换机制 |
| [docs/gemini-app-mcp-reverse-analysis.md](docs/gemini-app-mcp-reverse-analysis.md) | Gemini Mac 客户端 MCP 接入分析 |
