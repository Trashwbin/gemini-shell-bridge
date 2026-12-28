# gemini-shell-bridge

简体中文 | [English](README.en.md)

依托 **Gemini Mac App 的任务模式**，让本地 MCP 脱离 Seatbelt 沙盒限制，获得完整的本机控制能力。

## 原理与能力

| 技术手段 | 解决什么限制 | 带来的能力 |
|---|---|---|
| **沙盒外桥接**（stdio MCP → Unix Socket → LaunchAgent） | 官方本地 MCP 缺少 `mach-lookup`，无法连 LaunchServices / Mach 服务 | 无沙盒本机 Shell，可直接驱动桌面控制（`cua-driver`）、浏览器（`ego-browser`）、读写 `Desktop`/`Documents`/`Downloads` |
| **SwiftData 注入**（`registrar.py`） | 免手工改 UI 配置 | 自动注册 `Gemini Shell Bridge` 并开启文件与网络 Full Access |
| **按需自动审批与菜单栏助手**（Accessibility API + `NSStatusBar`） | 工具调用每次都需人工点允许、缺少快捷开关 | 顶部菜单栏随时切换自动预填、自动审批与远程 MCP；未授辅助功能权限时菜单栏仍可常驻使用远程 MCP，并在菜单内一键触发系统授权 |
| **灵动岛人工提示 & Metal 接管光效**（`HumanAttentionDrawer` + Metal） | 后台会话提问或需确认容易漏看、自动化操作缺乏视觉反馈 | 后台需人工介入时在 Gemini 顶边弹出零 GPU 琥珀色灵动岛胶囊，点击展开抽屉一键直达；自动接管时以 60fps Metal 流动光效提示，二者自动让位互不干扰 |
| **智能侧边栏 & 5-Tab 偏好面板**（Strategy B 归位 + `gsb panel`） | 置顶多时遮挡新会话、隐藏侧边栏漏收手机任务、清理旧会话繁琐 | 人工滚动冷却后自动静默停靠「全部」贴顶；后台静默刷新不闪光效；隐藏侧边栏收到手机远程信号可后台临时展开审批再收回；5-Tab 面板内置全量会话扫描、搜索跳转、安全批量删除与子代理接入管理 |
| **远程 HTTP MCP**（`bridge_http.py` + Cloudflare Tunnel） | Gemini Web 等云端客户端无法直接连接本地 stdio MCP | 通过 `/<256-bit-secret>/mcp` 与本机 `cloudflared` 暴露 `Gemini Shell Bridge Remote`，与本地共用同一个 `TerminalManager` 与会话池 |
| **`/tmp` 双写兜底**（`stdin` + `returnFiles`） | 宿主会丢弃 MCP 返回的 `image` block、大输出截断 | 图片/PDF/二进制输出自动落盘 `/tmp/gemini-shell-bridge-<uid>/media/`，配合 `view_file` 直接看图操作 |

## 前置条件

- **macOS 14+**（Apple Silicon）+ **Python 3.9+**（Homebrew Python、python.org 或 Xcode Command Line Tools 均可）+ **Gemini Mac App**（需在**任务模式**下使用，且至少打开过一次以初始化本地配置库）
- **完全访问模式 / 桌面控制需要**：在 **系统设置 → 隐私与安全性 → 辅助功能** 中启用自动注册的 `GeminiShellBridge.app`（`helper` 与 `approver` 共用此 App 身份，启用后桌面控制工具如 `cua-driver` 与自动审批均可使用）
- **远程 MCP 模式需要（可选）**：安装 `cloudflared`（`brew install cloudflared`），或配合 `--no-tunnel` 使用自备反向代理

## 安装

### 方式一：下载 DMG 安装（推荐）

1. 前往 [GitHub Releases](https://github.com/Trashwbin/gemini-shell-bridge/releases/latest) 下载最新的 `GeminiShellBridge-<version>-arm64.dmg`，双击打开并将 `GeminiShellBridge.app` 拖入 **Applications（应用程序）**。
2. 当前 Release 使用 ad-hoc 签名（暂未经过 Apple 公证），首次打开若遇到 macOS 提示「已损坏」或「无法验证开发者」，在终端执行一次以下命令移除下载隔离属性后再打开：
   ```sh
   xattr -cr /Applications/GeminiShellBridge.app
   ```
3. 启动应用后，在顶部菜单栏偏好面板的「通用」页即可按需授权**辅助功能**与**完全磁盘访问**，并一键安装全局 `gsb` CLI 到 `~/.local/bin/gsb`（无需克隆本仓库）。

### 方式二：从源码安装

克隆本仓库后运行 `./bin/gsb install`，会自动组装并签名 `GeminiShellBridge.app`、安装后台服务并软链全局 `gsb` CLI 到 `~/.local/bin/gsb`；如需本地打包可分发的 `.dmg`（输出到 `dist/`），运行 `./app/package-dmg.sh`（支持 `--zip`、`--sign`、`--notarize`）。

## 使用

```sh
./bin/gsb install [--full-disk-access]        # 首次从源码安装：组装并签名 GeminiShellBridge.app，安装后台服务与全局 gsb CLI
gsb install-cli / gsb uninstall-cli           # 在 ~/.local/bin（或 --dir）安装 / 移除全局 gsb CLI 软链
gsb                                           # 安全模式启动（无沙盒 Shell + 菜单栏助手，手动点允许）
gsb --dangerously-skip-permissions            # 完全访问模式启动（自动批准所有工具调用）
gsb --full-disk-access                        # 强制校验完全磁盘访问权限后再启动（用于 Desktop/Documents/Mail 等目录）
gsb new [--dangerously-skip-permissions]      # 多开一个新窗口（不重启现有窗口）
gsb panel                                     # 打开原生 5-Tab 偏好面板（通用 / MCP 预注册 / 远程终端 / 会话管理 / 子代理）
gsb preregister [status|add|remove|toggle|mode|bump|clear]  # 管理对话自动 MCP 预注册
gsb remote                                    # 后台启动远程 HTTP MCP（Quick Tunnel，自动复制链接）
gsb status                                    # 查看本地服务、连接器与远程 MCP 状态
gsb logs [--stats|--failed|--transport]       # 查询结构化审计日志（支持 --stats / --failed / --transport）
gsb stop                                      # 停止自动审批/菜单栏助手，并在 Gemini 未运行时恢复手动审批注解（运行中需重启 gsb 切换回安全模式）
gsb doctor                                    # 检查运行状态与权限
gsb uninstall                                 # 卸载服务、停用远程网关、移除 socket 与配置记录
```

> 开启 `--dangerously-skip-permissions` 时会以当前用户权限自动执行本机命令，请勿在该模式下处理不可信的外部内容。启动或卸载时会优雅关闭/重启 Gemini Mac App 以安全同步本地配置库；卸载默认保留历史备份与日志目录。

## 终端会话模型

对外提供两个核心终端工具（以及用于查看环境与活跃会话摘要的 `system.info`）：

- `shell.exec`：启动一个新本机终端会话（保留 `command` + `args` 直接执行、`cwd`、`env`、`stdin`、`returnFiles`），支持 `yieldMs`（单次等待上限，默认 10s、上限 30s，到期不杀进程并返回 `running` + `sessionId`）与可选 `timeoutMs`（硬超时）。
- `shell.write`：继续已有会话（`sessionId` 必填）：传入非空 `chars` 写入输入（Ctrl-C 为 `\u0003`），省略或传空字符串 `""` 仅等待/读取新输出；同时支持可选 `signal`（`interrupt`/`terminate`/`kill`）与 `resize`（`{cols, rows}`）。

## URL 编码引用

`shell.exec` 与 `shell.write` 支持按调用传递编码 URL，无需维护持久化 URL 表。对整条 URL 统一做 `^` 转义（`^`→`^^`、`:`→`^c`、`/`→`^s`、`.`→`^d`）放进 `encodedUrls`，然后引用 `{{GSB_URL.<id>}}`（原始替换，用于 `args`/`env`/`stdin`/`chars`）或 `{{GSB_URL_SH.<id>}}`（POSIX 单引号转义，用于 shell 源码内联且不要再加外层引号）：

```json
{
  "command": "/usr/bin/curl",
  "args": ["-fsSL", "{{GSB_URL.u1}}"],
  "encodedUrls": {"u1": "https^c^s^slinux^ddo^s"}
}
```

- **无需外部编码工具**：纯字符替换零算术，无远端 VM 也能直接写出；不要把明文 URL 放进工具参数。通过 `env` 传 URL 变量时建议使用 `GSB_*` 前缀（如 `GSB_URL_TARGET`）避免与宿主环境变量撞名。
- **长 URL 与复杂 URL**：单个 URL 上限 16 KiB（编码后上限 32768 字符），单次最多 128 个映射，仅接受 `http` 与 `https`。长 URL 或含 `&`、`?`、`$()` 等特殊字符的 URL 请优先通过 `shell.exec` 的 `args` 或 `env` 传入，避免通过 `shell.write` 敲进交互式行缓冲终端。
- **校验与日志**：请求到达 helper 后才在本地解码并展开，遇到未转义的 `:`、`/`、`.`、非法 `^` 转义或未知 `GSB_URL` 占位符都会在执行前立即报错（不会误伤普通 `{{...}}` 模板）。映射仅在本次调用有效，不写盘、不进会话状态；helper 元数据日志只记录原始占位符，不记录解码后的 URL。交互式终端的正常回显可能出现在终端输出/私有日志中，不在此机制遮蔽范围内。

## 远程 MCP（Gemini Web / Cloudflare Tunnel）

`gsb remote` 通过本机 `cloudflared` 主动出站隧道提供 Streamable HTTP MCP 入口（`Gemini Shell Bridge Remote`，带项目品牌图标与 `transport: "remote"` 响应标识），经共享分发层 `mcp_core.py` 直连本机唯一的 `bridge_helper.py` / `TerminalManager`，与本地 Gemini Mac App 共用同一个终端会话池。

```sh
gsb remote                                    # 默认后台启动 Quick Tunnel，自动 pbcopy 复制 https://<host>/<secret>/mcp
gsb remote status                             # 查看运行状态与公网链接（同步显示在 gsb status）
gsb remote logs                               # 查看 ~/Library/Logs/gemini-shell-bridge/remote.log 脱敏审计日志
gsb remote rotate                             # 轮换 256-bit 随机路径密钥，旧链接立即 404 失效
gsb remote sync                               # 将当前运行中的远程 MCP 链接自动同步到 Gemini（删旧 + 加新，同步至网页版）
gsb remote stop                               # 立即关停隧道与本地 HTTP 服务

# 固定域名模式（Cloudflare Named Tunnel，--save 保存一次后可直接 gsb remote --fixed）
gsb remote --fixed --token <CF_TUNNEL_TOKEN> --url https://mcp.example.com --port 18765 --save
gsb remote --fixed

# 其他常用参数：--sync | --no-sync | --tunnel <name> | --ttl 2h
```

- **一键自动同步到 Gemini Mac & 网页版**：终端启动或轮换远程链接后会询问 `[y/N]`（输入 `y`/`yes` 执行，直接回车跳过，也可用 `--sync` / `--no-sync` 跳过询问）。同步时会自动展开折叠边栏与「更多」、彻底删除过期旧连接防止堆积、填入新链接并自动返回你原来的新对话或会话页。
- **默认关闭、随机路径防护**：公网路径采用 `/<256-bit-secret>/mcp` 并以恒定时间比较校验，其余路径（含 `/`、`/mcp`）一律返回 `404`；自动清理代理环境变量（防止 Clash/Mihomo 劫持回环），大响应（`>=4 KiB`）自动 `gzip` 压缩。
- **升级一致性**：运行 `gsb install` 时会自动停掉旧版远程进程；其中 `--fixed` / `--no-tunnel` 模式会在新 helper 就绪后保留原链接自动原地重启，临时 Quick Tunnel 则干净停掉待手动重启。

## 菜单栏助手

运行 `gsb` 后顶部菜单栏会自动驻留 **Gemini Shell Bridge** 图标：

- **远程 MCP 控制**：可直接一键开关远程 MCP（已保存固定域名时自动按 `--fixed` 启动，否则启动 Quick Tunnel）、复制链接、轮换链接、手动触发「同步到 Gemini（Mac/网页）」或打开远程日志，状态与 CLI 实时同步。已授辅助功能权限且 Gemini 运行中时，开启或轮换远程 MCP 会顺便自动同步到 Gemini。
- **自动预填与自动审批**：未授辅助功能权限时，菜单顶部会显示「授权辅助功能权限…」，点击后会自动清除旧签名残留条目并弹出悬浮拖拽卡片，将图标直接拖入「辅助功能」列表即可生效并自动关闭卡片；已授权后可随时开关「新任务自动预填 `@Gemini Shell Bridge`」与「自动审批确认卡片」。
- **灵动岛人工介入提示与抽屉**：后台会话向你提问（`提问`）或出现非自动放行的确认卡片（`需确认`）时，会在 Gemini 窗口顶边居中亮起琥珀色灵动岛胶囊；点击可展开抽屉查看全部待处理会话并一键跳转或忽略，GSB 主动接管窗口时自动让位给 60fps Metal 流动边框。
- **智能侧边栏与后台静默审批**：后台云端同步静默运行不闪烁光效；当置顶会话较多时，在人工滚动与悬停冷却后（前台 25s / 后台 8s）自动将「全部」贴顶以多露约一倍会话；若你隐藏了侧边栏，收到手机端远程信号且 Gemini 在后台时会静默临时展开审批并立刻收回。
- **会话管理 & 子代理（5-Tab 偏好面板）**：在 `gsb panel` 的「会话管理」标签页中，支持全量扫描侧边栏会话、关键词搜索、置顶与 GSB Subagent 标签识别、一键跳转指定会话，以及带置顶/当前会话保护的安全批量删除；在「子代理」标签页中可一键接入外部 AI 工具并配置后台防打扰回收。

## `gsb agent` 原生 Subagent 引擎

通过 `gsb agent` CLI、`gsb-agent` stdio MCP 与 `gsb-agent` Skill，可将本机已登录的 Gemini Mac App 直接作为 Antigravity / Claude Code / Codex / OpenCode / Cursor / ZCode / DeepSeek Harness 等外部 AI 工具的异步后台 Subagent 引擎：

```sh
gsb agent setup [--status|--snippet]             # 自动探测并注册 gsb-agent MCP 与 Skill（支持查看状态或导出通用 MCP JSON）
gsb agent config                                 # 查看或修改默认清理策略、模型、超时与自动 GC
gsb agent run "审查最近改动" --dir . --cleanup after_done  # 也支持 gsb agent spawn 别名
gsb agent status [task_id]                       # 查看任务进度与内联结果（<=24 KB 直接返回）
gsb agent send <task_id> "继续补充边界测试"      # 同会话异步追问并重置 TTL
gsb agent close <task_id>                        # 停止并从侧边栏删除临时对话
gsb agent cleanup --all-done                     # 批量清理已结束的临时 Subagent 对话
```

- **零复用槽 & 自动清理**：每次派单自动创建干净新对话并联动 `McpPreregisterStore` 预注册 `@` 列表（自动追加在提示词末尾，不污染侧边栏标题，并在会话管理与灵动岛展示时清洗历史 `@` 前缀），任务包落盘在 `~/.gsb/tasks/<task_id>/`（零空格短路径、不污染目标仓库）；支持任务级（`after_done` / 默认 `ttl:30m` / `keep`）、调用方显式 `close`/`cleanup` 与常驻助手 5 分钟后台 GC 三层自动清理（仅删除账本白名单内非当前选中的精确 `conv_id`）。

## 社区

本项目发布于并认可 [LINUX DO](https://linux.do) 社区。
