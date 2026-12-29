# Gemini Shell Bridge

简体中文 | [English](README.en.md)

Gemini Shell Bridge 是一款面向 Gemini Mac 客户端的轻量级伴侣应用，为任务模式提供无沙盒的本机终端能力，并补齐自动审批、远程访问、会话管理与子代理等常用体验。

👉 [下载最新版本](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest)
👉 [命令行与进阶用法](docs/usage.md)
👉 [从源码构建](#从源码构建)

## 特性

- 在 Gemini 任务模式中直接执行本机终端命令、运行脚本及访问本地目录，突破内置沙盒限制。
- 顶部菜单栏一键开关自动审批，无需每次手动点击确认。
- 发送消息时自动附带已选 MCP，并支持发送后保持原模型，防止高峰期回落被自动切换。
- 支持通过 Cloudflare Tunnel 开启远程终端，在 Gemini 网页版或手机端直接操作本机。
- 内置会话管理面板，支持扫描、搜索、跳转和批量清理历史对话。
- 可将本机 Gemini 客户端作为后台子代理，接入 Claude Code、Codex、Cursor 等外部 AI 工具。
- 支持自动检查新版本更新，以及一键安装全局 `gsb` 命令行工具。

## 安装

1. 前往 [Releases](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest) 下载最新的 `GeminiShellBridge-<version>-arm64.dmg`。
2. 打开 DMG，将 `GeminiShellBridge.app` 拖入 **Applications**。
   - 如果是从旧版本升级，请先在菜单栏退出正在运行的 Gemini Shell Bridge，再拖入并选择「替换」。
3. 当前版本暂未经过 Apple 公证，首次打开若提示「已损坏」或「无法验证开发者」，在终端执行一次以下命令后再打开：
   ```sh
   xattr -cr /Applications/GeminiShellBridge.app
   ```
4. 启动后，在菜单栏面板的「通用」页按需授予**辅助功能**与**完全磁盘访问**权限即可使用。
   - 升级后如果权限未生效，在系统设置里先选中旧条目点「-」删除，再重新拖入新版。

## 系统要求

- macOS 14 或更高版本（Apple Silicon）
- 已安装并登录的 Gemini Mac 客户端（需在任务模式下使用）
- 使用远程终端功能需要 `cloudflared`（可在设置面板内一键安装）

## 从源码构建

```sh
git clone https://github.com/Trashwbin/gemini-shell-bridge.git
cd gemini-shell-bridge
./bin/gsb install
```

如需打包本地 DMG 安装包（输出至 `dist/`）：

```sh
./app/package-dmg.sh
```

更多命令行参数、远程隧道配置与子代理用法请查看 [命令行与进阶用法](docs/usage.md)。

## 安全提示

开启「自动审批确认卡片」或 `--dangerously-skip-permissions` 后，Gemini 会以当前用户权限自动执行本机命令，请勿在该模式下处理不可信的外部内容。

## 社区

本项目发布于 [LINUX DO](https://linux.do) 社区。
