# 命令行与进阶用法

本文档补充 `gsb` 命令行、终端会话协议、URL 编码引用、远程终端以及 `gsb agent` 子代理的详细用法。

## 常用 CLI 命令

在菜单栏面板的「通用」页可一键安装全局 `gsb` 命令到 `~/.local/bin/gsb`（源码用户也可直接运行 `./bin/gsb install`）。

```sh
gsb                                           # 安全模式启动（无沙盒终端，手动确认工具调用）
gsb --dangerously-skip-permissions            # 自动审批模式启动
gsb --full-disk-access                        # 校验完全磁盘访问权限后再启动
gsb new [--dangerously-skip-permissions]      # 打开新的 Gemini 窗口（不重启现有窗口）
gsb panel                                     # 打开偏好设置面板
gsb status [--json]                           # 查看当前运行状态
gsb doctor                                    # 检查运行环境与权限
gsb logs [--stats|--failed|--transport]       # 查询命令审计日志
gsb preregister [status|add|remove|toggle|mode|skill]
gsb remote [start|status|stop|rotate|sync|logs]
gsb stop                                      # 停止菜单栏服务
gsb uninstall                                 # 卸载后台服务并清理配置
```

## 终端会话工具

MCP 对外提供三个工具：

- `system.info`：返回宿主环境信息与活跃会话摘要。
- `shell.exec`：启动新终端会话，支持 `command`、`args`、`cwd`、`env`、`stdin`、`returnFiles`、`yieldMs`（单次等待上限，默认 10s，最大 55s，客户端 ~20s 超时下建议 ≤15s）与 `timeoutMs`（可选硬超时）。默认注入非交互环境变量（`PAGER=cat`、`GIT_PAGER=cat`、`GH_PAGER=cat`、`GIT_TERMINAL_PROMPT=0`、`GIT_EDITOR=false`、`PIP_NO_INPUT=1`、`HOMEBREW_NO_AUTO_UPDATE=1`），避免分页器或交互提示卡死。
- `shell.write`：继续已有会话（`sessionId` 必填），传入非空 `chars` 发送输入（Ctrl-C 为 `\u0003`），留空仅等待新输出；支持 `waitForExit`（布尔值，默认 `false`，设为 `true` 时默认单次等待 15s、最大 55s 直到进程退出或超时，减少编译/测试期间的空轮询）、`signal`（`interrupt` / `terminate` / `kill`）和 `resize`（`{cols, rows}`）。

超出 `maxOutputChars` 的大输出会自动折叠连续重复行并采用 20% 头部 + 80% 尾部的截断策略，同时返回 `logFile` 路径便于按需查阅完整日志。

## 宿主终端 Skill 与防压缩自动重挂载

- **终端 Skill（Terminal Skill）**：仓库内置 `skills/gemini-shell-bridge/SKILL.md`，在菜单栏偏好设置的「通用」页顶部可直接点击「接入 Gemini」（启动与打开面板也会在过期时自动刷新），通过无障碍自动化同步到 Gemini 客户端「自定义 → Skill」，指导模型主动通过 `client:connect_folders` 挂载目录使用原生文件工具、清晰划分 `client:*` 与 `shell.exec` 边界，并掌握 `gsb-hook wake` 与防压缩重挂载。
- **新任务会话预填（仅任务模式）**：开启自动预注册后，仅在新建「任务模式（Assign）」对话的空输入框内预填带前导空格的 `@MCP` 后缀并将光标停在开头（位置 0），既不触发 `@` 联想弹窗也不污染侧边栏历史预览；已有对话与问答模式保持 100% 干净，手动清空后尊重用户意图。
- **防压缩自动重挂载（`gsb-hook`）**：当长对话触发上下文压缩导致当前轮次丢失本地 MCP 工具挂载时，可通过沙盒内触发或宿主脚本 `/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach` 向菜单栏助手的 `HookEventBus` 发出定向重挂载事件（自动从 `GEMINI_WORKSPACE_DIR` 读取精确 `conv_id`，严禁猜测）。助手会基于按 `conv_id` 隔离的队列与熔断器，仅在目标对话空闲且不打断用户草稿的前提下，自动向目标对话一起重挂所有已启用的 `@MCP` 并续跑；也可通过 `gsb-hook wake --message <text>` 在外部长任务完成后主动唤醒对应会话。

## URL 编码引用

`shell.exec` 和 `shell.write` 支持按调用传入编码 URL，避免直接传递明文链接。对 URL 做字符转义（`^`→`^^`、`:`→`^c`、`/`→`^s`、`.`→`^d`）后放入 `encodedUrls`，再在参数中引用：

- `{{GSB_URL.<id>}}`：原始替换（适用于 `args`、`env`、`stdin`、`chars`）
- `{{GSB_URL_SH.<id>}}`：POSIX 单引号转义（适用于内联进 shell 脚本，无需再加外层引号）

```json
{
  "command": "/usr/bin/curl",
  "args": ["-fsSL", "{{GSB_URL.u1}}"],
  "encodedUrls": {"u1": "https^c^s^sexample^dcom^s"}
}
```

仅支持 `http` / `https`，单个 URL 上限 16 KiB，映射仅在当次调用有效，不落盘、不写入日志。

## 远程终端（Cloudflare Tunnel）

通过本机 `cloudflared` 暴露 Streamable HTTP MCP 入口，供 Gemini 网页版或手机端连接，与本地共享同一个终端会话池。

```sh
gsb remote                                    # 启动临时隧道并自动复制链接
gsb remote status                             # 查看运行状态与链接
gsb remote rotate                             # 轮换随机路径密钥，旧链接立即失效
gsb remote sync                               # 自动同步到 Gemini 桌面端与网页版
gsb remote stop                               # 停止远程终端

# 固定域名（Cloudflare Named Tunnel，加 --save 保存一次后可直接 gsb remote --fixed）
gsb remote --fixed --token <CF_TUNNEL_TOKEN> --url https://mcp.example.com --port 18765 --save
gsb remote --fixed
```

公网路径格式为 `/<256-bit-secret>/mcp`，其余路径一律返回 `404`。

## 子代理（`gsb agent`）

将已登录的 Gemini Mac 客户端作为后台子代理，支持自动探测并接入 Claude Code、Codex、OpenCode、Cursor、Antigravity、ZCode 等 12 款主流 AI 工具（含 Gemini Mac App Skill 同步）：

```sh
gsb agent setup [--status|--snippet]          # 自动探测并接入本机 AI 工具（含 gemini_app），或导出通用 MCP JSON
gsb agent config                              # 查看或修改默认模型、清理策略与空闲阈值
gsb agent models [--scan]                     # 查看或扫描可用模型
gsb agent run "审查最近改动" --dir . [--dirs /path/b] --cleanup after_done
gsb agent status [task_id]                    # 查看任务状态与结果
gsb agent send <task_id> "补充边界测试"        # 同会话继续追问
gsb agent close <task_id>                     # 停止并清理对应会话
gsb agent cleanup --all-done                  # 批量清理已完成任务
```

任务文件保存在 `~/.gsb/tasks/<task_id>/`，不污染目标项目目录；默认按策略在后台空闲时自动回收临时会话。
