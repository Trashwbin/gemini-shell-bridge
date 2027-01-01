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

- **5-Tab 原生菜单栏面板** — 在「通用 / Hooks / 会话管理 / 远程终端 / 子代理」五个面板中集中管理权限状态、自动审批、Hooks 事件总线、会话清理、远程隧道、防休眠（`SleepAssertionController`）与命令审计日志（`gsb logs` / `audit.jsonl`）。
- **无沙盒本机终端与终端 Skill 自动同步** — 在 Gemini 任务模式中以当前用户身份执行命令、读写本地目录与访问网络，通过持久 PTY 会话（`shell.exec` / `shell.write`）运行交互式 CLI、开发服务器和 TUI 程序；自动将内置终端 Skill（`gsb`）同步到 Gemini 客户端，指导模型优先挂载原生文件夹并规范长任务协作。
- **菜单栏一键自动审批与模型保持（Model Guard）** — 自动识别并确认 Gemini 的工具确认卡片，随时可暂停或恢复；发送后持续检查模型选择器，遇到高峰期被上游静默回落时自动切回原模型。
- **Hooks 事件总线（防压缩重连与主动唤醒）** — 内置按会话隔离的 `HookEventBus` 与熔断器：新建任务会话自动预填 `@MCP`，长对话触发上下文压缩掉线后通过 `gsb-hook reattach` 自动重连续跑，耗时命令或后台任务结束后通过 `gsb-hook wake` 主动唤醒对应会话。
- **远程终端访问** — 通过 Cloudflare Tunnel 将本机终端暴露为远程 Streamable HTTP MCP，支持临时隧道或固定域名（Cloudflare Named Tunnel），以 256-bit 随机路径密钥（`/<secret>/mcp`）保护入口，在 Gemini 网页版或手机端直接操作本机。
- **历史会话管理** — 内置会话管理面板，支持扫描、搜索、跳转和批量清理 Gemini 历史对话。
- **子代理调度（`gsb agent`）** — 将本机 Gemini Mac 客户端封装成可调用的后台子代理，首轮通过 `dirs` / `client:connect_folders` 自动挂载项目目录并支持无弹窗模型切换与恢复；一键探测并接入 12 款主流 AI 工具（含 Gemini Mac App `gsb-agent` Skill 同步、Claude Code、Codex、OpenCode、Cursor、Antigravity、ZCode、DeepSeek Harness、CodeBuddy、Qwen Code、Kimi Code、Trae）。

## 工作原理

- **宿主机本地 MCP 服务与审计日志** — 在本机以独立后台服务运行 Python MCP 与 `pty` 会话管理器，纯界面重启时不中断正在执行的终端命令（版本或运行时升级会自动平滑重启后台服务并清理旧隧道，建议等待长任务完成后再升级）；所有命令调用结构化记录到 `audit.jsonl`（可用 `gsb logs` 查询），活跃期间自动持有防休眠断言。
- **macOS 辅助功能驱动与 Hooks 总线** — 通过系统 Accessibility API 监听审批卡片、发送事件与模型菜单，并由 `HookEventBus` 统一调度防压缩重连与后台唤醒，不注入也不修改 Gemini 客户端二进制文件。
- **Cloudflare Tunnel 远程桥接** — 开启远程模式后，由 `cloudflared` 建立加密隧道（固定域名模式使用 Cloudflare Named Tunnel 的 `--token` / `TUNNEL_TOKEN`），服务端通过 256-bit 随机路径密钥 `/<secret>/mcp` 隔离访问（其余路径一律返回 `404`），把同一套本机终端能力提供给网页端与移动端。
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
| [docs/hooks-architecture.md](docs/hooks-architecture.md) | Hooks 事件总线、防压缩重连（`gsb-hook reattach`）与后台主动唤醒（`gsb-hook wake`）架构 |
| [docs/compaction-reattach-and-terminal-ux.md](docs/compaction-reattach-and-terminal-ux.md) | 防上下文压缩自动重挂载与终端输出卫生优化技术文档 |
| [docs/terminal-session-design.md](docs/terminal-session-design.md) | 持久 PTY 终端会话与并发管理设计 |
| [docs/gsb-agent-design.md](docs/gsb-agent-design.md) | `gsb agent` 子代理调度与模型切换机制 |
| [docs/gemini-app-mcp-reverse-analysis.md](docs/gemini-app-mcp-reverse-analysis.md) | Gemini Mac 客户端 MCP 接入分析 |
