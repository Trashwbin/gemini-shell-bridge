# gemini-shell-bridge

通过本机无沙盒桥接与可选的**完全访问模式**，为 **Gemini Mac App** 提供更丰富的本机控制能力：核心是补齐不受 Seatbelt 限制的本机 Shell 执行能力，从而能够顺畅接入电脑控制（如 `cua-driver`）、浏览器自动化（如 `ego-browser` / ego lite）以及其他需要 LaunchServices / Mach 服务的本机工具。

## 核心功能

- **无沙盒本机 Shell（Bridge）**：Gemini Mac App 给自定义 MCP 套的 Seatbelt 沙盒缺少 `mach-lookup`，导致启动 App、调用 LaunchServices、控制浏览器或桌面驱动全部失效。本项目通过“沙盒内 stdio MCP 瘦客户端 + 沙盒外 LaunchAgent 守护进程 + 本地 Unix Socket（0600）”的架构，将命令执行移出沙盒。
- **统一伴生应用（`GeminiShellBridge.app`）**：将后台执行器（`helper` 模式）与自动审批器（`approver` 模式）聚合为同一个无界面 `.app` bundle。在 macOS 隐私设置中只需认准 **`GeminiShellBridge.app`** 这一个身份，即可按需授予辅助功能或完全磁盘访问权限。
- **自动注册与 Full Access（Registrar）**：自动备份并写入 Gemini Mac App 的 SwiftData 配置库，独立注册为 `Gemini Shell Bridge`（`gemini-shell-bridge`），直接开启文件读写、执行与网络完整权限，不劫持任何第三方二进制。
- **按需开启的完全访问模式（Approver）**：
  - 默认启动（`./gemini`）为**安全模式**：拥有无沙盒本机 Shell 能力，但每次工具调用仍由你手动点“允许”，无需授予额外系统权限。
  - 传入 `--dangerously-skip-permissions`（或 `--dangerous`）进入**完全访问模式**：按需拉起 `GeminiShellBridge.app` 审批守护进程，自动批准任意 MCP 工具确认弹窗。
  - 强权限门禁：未授予辅助功能权限时拒绝进入完全访问模式，并自动打开系统设置与 Finder 定位应用，授权后 2 秒内自动继续。

## 前置条件

- **操作系统**：macOS（需支持 LaunchAgents 与辅助功能 Accessibility API）
- **Gemini Mac App**：已安装且**至少手动打开过一次**（用于初始化本地 SwiftData 配置库 `~/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store`）
- **开发工具**：已安装 Xcode Command Line Tools（提供 `swiftc` 与 `codesign`，用于编译 `GeminiShellBridge.app`；如未安装可运行 `xcode-select --install`）
- **系统权限**（全部统一授予 `app/GeminiShellBridge.app`）：
  - **安全模式（`./gemini`）**：无需任何系统权限
  - **完全访问模式（`./gemini --dangerously-skip-permissions`）**：首次启动会自动将 `GeminiShellBridge.app` 注册进 **系统设置 → 隐私与安全性 → 辅助功能** 列表，直接打开开关即可
  - **完全磁盘访问权限（可选兜底）**：常规目录及多数桌面/文档访问无需手动开启；仅当需要读取深层受保护目录（如 Mail/Messages/Safari）或遇到 `Operation not permitted` 时，再在 **完全磁盘访问权限** 中添加 `GeminiShellBridge.app`

## 快速开始

```sh
# 1. 首次安装：编译 GeminiShellBridge.app，安装并启动后台桥接服务
./gemini install

# 2. 安全模式启动（默认）：启用无沙盒本机 Shell，工具调用手动确认
./gemini

# 3. 完全访问模式启动：自动批准任意 MCP 工具调用（首次会引导授予辅助功能权限）
./gemini --dangerously-skip-permissions
```

## 常用命令

```sh
./gemini                                      # 安全模式启动（自动关闭完全访问审批器）
./gemini --dangerously-skip-permissions       # 完全访问模式启动（等效别名 --dangerous）
./gemini stop                                 # 退出完全访问模式（仅关闭自动审批，保留桥接与 Gemini）
./gemini status                               # 查看桥接、审批器、辅助功能与 connector 状态
./gemini doctor                               # 逐项体检 socket、数据库、LaunchAgents 与权限
./gemini install [--rebuild]                  # 安装服务（默认复用已有 .app，--rebuild 强制重编并清理旧授权）
./gemini uninstall                            # 彻底卸载后台服务、socket 与 Gemini 中的 connector 记录
```

## 架构概览

```text
Gemini Mac App
  └─ bin/gemini-shell-bridge-mcp (src/bridge_mcp.py)   沙盒内 stdio MCP 瘦客户端
       └─ Unix socket (0600)
            └─ GeminiShellBridge.app (helper 模式)      LaunchAgent 常驻，托管 src/bridge_helper.py
                 └─ 本机 Shell / cua-driver / ego-browser / 任意 CLI 工具

src/registrar.py                                       写入 SwiftData，动态同步工具 schema + full access
GeminiShellBridge.app (approver 模式)                   仅在完全访问模式下由 launchd 按需拉起
```

## 媒体与大输出兜底（看图操作）

`shell.exec` 支持 `stdin` 与通用参数 `returnFiles?: string[]`，并采用**双写 + `/tmp` 兜底**策略，专门适配桌面控制（`cua-driver`）、浏览器截图（`ego-browser`）、PDF / 图表生成以及大体积输出：

- **非文本 / 附件自动转存 `/tmp`**：通过 `returnFiles` 指定的文件（或命令直接输出到 `stdout` 的 PNG/JPEG/PDF 二进制流、超过 1MB 被截断的完整输出），若不在 `/tmp/` 下会自动镜像到 `/tmp/gemini-shell-bridge/media/`（自动清理 24 小时前旧文件），并在返回 JSON 的 `files[].tmpPath`（或 `stdoutFile`）中给出路径。
- **双写返回**：对于 `<= 5MB` 的图片，MCP 协议层会同时附带标准 `{"type": "image"}` content block；即便 Gemini Mac App 宿主未透传 MCP 图片块，模型也可以直接用内置 `view_file` 读取 `/tmp/gemini-shell-bridge/media/...` 下的文件实现高清看图操作（不依赖 Connected Folders）。

## 目录结构

| 路径 | 作用 |
|---|---|
| `gemini` | 唯一 CLI 入口（转交 `src/cli.py`） |
| `bin/gemini-shell-bridge-mcp` | Gemini 调用的本地 MCP 入口 |
| `app/main.swift` | `GeminiShellBridge.app` 源码（`helper` 守护 + `approver` 自动审批合一） |
| `app/Info.plist` | `LSUIElement` 应用配置（`com.gemini-shell-bridge.app`） |
| `app/build.sh` | 编译并签名 `app/GeminiShellBridge.app` |
| `src/config.py` | 唯一配置源：路径、标识符、工具 schema 与 SwiftData 编码 |
| `src/bridge_mcp.py` | 沙盒内 stdio MCP 瘦客户端 |
| `src/bridge_helper.py` | 沙盒外执行守护进程（Unix socket + JSONL + `/tmp` 兜底） |
| `src/registrar.py` | Gemini SwiftData 注册、备份与卸载 |
| `src/cli.py` | 统一命令行控制面 |
| `templates/*.plist` | `helper` 与 `approver` 的 LaunchAgent 模板 |

## 权限与安全说明

- **完全访问模式的风险边界**：开启 `--dangerously-skip-permissions` 后，Gemini 发起的任意 MCP 工具调用都会被自动批准且在沙盒外以当前用户身份运行。**切勿在完全访问模式下处理不可信的外部网页、邮件或文档**，以免提示注入直接落到宿主机。
- **关于临时签名与重新授权**：`GeminiShellBridge.app` 默认使用 ad-hoc 临时签名（`codesign -s -`），无需开发者证书即可使用。`./gemini install` 默认复用已编译的 `.app` 不会丢权限；若使用 `./gemini install --rebuild` 重编，脚本会自动通过 `tccutil` 清理失效的旧辅助功能记录。如手动重编后系统设置里仍显示开关为开启却提示无权限，请先选中 `GeminiShellBridge` 点 `-` 移除旧条目，再重新拖入开启。

## 运行时文件

```text
~/Library/Application Support/gemini-shell-bridge/exec.sock
~/Library/Application Support/gemini-shell-bridge/backups/
~/Library/Logs/gemini-shell-bridge/{helper,mcp,approver}.log
/tmp/gemini-shell-bridge/media/
```
