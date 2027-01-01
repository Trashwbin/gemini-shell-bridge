# Gemini Shell Bridge — Windows 移植技术设计文档（全功能一一对应）

> **状态**：设计基线（基于 `v2.1.1` macOS 代码库 + Windows 11 真机实测）  
> **实测目标机**：`DESKTOP-ABIN`（Windows 11 家庭版 中文版 Build 26200 x64，Gemini for Windows `v1.29.3`）  
> **文档目标**：将 macOS 版 `gemini-shell-bridge` 的全部 14 个 Python 模块与 28 个 Swift/C 模块逐一映射到 Windows 平台实现方案，明确可复用层、平台替换层、关键差异及分阶段落地路线。

---

## 1. 真机实测基线与核心架构发现

在设计之前，已通过 `ssh win` 对目标 Windows 11 主机上的 Gemini 客户端做了只读运行时探测，确认以下关键事实：

| 维度 | 实测结果 | 对 Windows 移植的直接影响 |
|---|---|---|
| **Windows Gemini 形态** | Electron `45.7.0`（`v1.29.3`，`--lang=zh-CN`，DPI `1.25`），路径 `AppData\Local\Google\Gemini\app-1.29.3\Gemini.exe` | 窗口类为 `Chrome_WidgetWin_1`，前端即 `https://gemini.google.com/app`，DOM 结构与 macOS 端高度一致 |
| **本地连接器** | `GeminiConnector.exe`（Go `connector 1.8.0`），监听 `\\.\pipe\Google.Gemini.Connector` | 仅管理 `connected_folders.json` 与设备注册；在 Windows 11 24H2 未打 2026-08 补丁前其自带 OS 沙箱不可用 |
| **本地 stdio MCP 支持** | `app.asar` 与 `GeminiConnector.exe` 中**无** `custom-local-mcp` 存储逻辑，仅 `BundledMcpServer` | **核心差异**：Windows 端短期内必须以 **Remote HTTP MCP（`bridge_http.py` + `cloudflared`）** 为主力接入方式，待官方开放本地 MCP 后再启用 `registrar_win.py` |
| **配置与数据目录** | `AppData\Roaming\Gemini\settings.json`、`Local Storage\leveldb`；`AppData\Local\Gemini\connected_folders.json`、`connector.log` | 与 macOS CoreData (`custom-local-mcp-servers.store`) 不同，Windows 端无 CoreData SQLite |
| **UI 自动化（UIA）可见性** | 在 Session 1 下使用原生 .NET `UIAutomationClient`（零第三方依赖），**即使窗口最小化**也成功枚举 `Gemini.exe` 的 **114 个 UIA 节点** | 直接可读 `[Edit] 为 Gemini 输入提示`、`[Button] 打开模式选择器，当前模式为“自动”`、`上传和工具`、`对话`/`任务`、`开启临时对话`、侧边栏会话列表及菜单按钮 |
| **Session 0 隔离** | OpenSSH Server 登录默认落入 **Session 0**，`Gemini.exe` 运行在 **Session 1** | 远程控制或后台服务不能在 Session 0 直接调 UIA；Windows 端辅助进程必须作为 **Session 1 用户态常驻进程**运行（通过登录计划任务或开机自启项拉起） |
| **宿主机工具链** | Python 3.14、Node.js、Git、WSL2 Ubuntu、PowerShell 5.1、.NET Framework 4.x `csc.exe`、`winget` | 具备完善的 Python 复用环境与 Windows 原生编译/自动化能力 |

---

## 2. 总体架构对照（macOS vs Windows）

| 架构层 | macOS (`v2.1.1`) | Windows 移植方案 | 复用度 |
|---|---|---|---|
| **MCP 协议层** | `bridge_mcp.py` (stdio) + `bridge_http.py` (Streamable HTTP + `cloudflared`) + `agent_mcp.py` | **主力**：`bridge_http.py` + `cloudflared`（远端 HTTP MCP）；保留 `bridge_mcp.py` 与 `agent_mcp.py` 复用 | **~90% 复用** |
| **非沙箱终端执行层** | `bridge_helper.py` + `terminal_manager.py` + `terminal_vt.py` + `pty_launcher.c` + `AF_UNIX exec.sock` | `bridge_helper.py`（抽象传输层）+ Windows **ConPTY** (`CreatePseudoConsole`) + PowerShell / WSL2 双后端 + Named Pipe (`\\.\pipe\gsb-helper-<sid>`) 或 Windows `AF_UNIX` | **~65% 复用** |
| **桌面自动化与审批层** | Swift `AXSupport` + `ApproverEngine` + `ConsentMatcher` + `AgentDispatcher`（macOS Accessibility AX API） | 极薄 C#（复用 Win11 内置 `.NET Framework 4.8`）**Windows UI Automation (`UIAutomationClient` / COM `IUIAutomation`)**，运行在 Session 1 | **逻辑 100% 对齐，API 重写** |
| **事件总线与 Hooks** | Swift `HookEventBus` + `HooksConfigStore` + `CompactionReattachHook` + `/tmp/gemini-shell-bridge-<uid>/gsb-hook` | 同协议 JSONL/IPC 钩子总线，CLI 入口改为 `gsb-hook.exe`（位于 `%LOCALAPPDATA%\gemini-shell-bridge\bin\`） | **协议 100% 复用** |
| **托盘与原生控制面板** | macOS `NSStatusBar` + AppKit `PreferencesPanel` / `SessionManagerPanel` / `SubagentPanel` / `HooksPanel` | Windows `NotifyIcon`（系统托盘）+ Win11 内置 **WebView2** HTML/CSS/JS 多标签控制面板（关窗即释放内存） | **交互 1:1 对齐** |
| **进程托管与自启** | `launchd` LaunchAgents（`helper` + `approver`）+ `flock` 单实例锁 | Windows **Task Scheduler 登录任务**（`ONLOGON` + `InteractiveToken`，保证在 Session 1）+ Win32 Named Mutex (`Local\GeminiShellBridge.Approver`) | **平台替换** |
| **分发与打包** | `app/build.sh` + `app/package-dmg.sh` → `.app` + `.dmg`（2.16 MB） | `windows/build.ps1` + `windows/package.ps1` → ~1 MB 原生 exe + `src/*.py` + 11 MB 绿色 Python Embeddable（总计 ~13 MB，零前置环境） | **极简对称打包** |

---

## 3. 全量功能模块一一对应清单

### 3.1 配置、路径、审计与安全基础（Python 共享层）

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `src/config.py` | 路径常量、`APP_VERSION`、权限常量、`is_approver_lock_held()`、`read_approver_lock_pid()` | `src/config.py` 增加 `sys.platform == "win32"` 分支 | 数据目录改 `%LOCALAPPDATA%\gemini-shell-bridge`；日志目录 `%LOCALAPPDATA%\gemini-shell-bridge\logs`；锁探测从 `fcntl.flock` 切换为 Named Mutex / `msvcrt.locking` + `lock.pid` 文件 |
| `src/audit_log.py` | JSONL 审计日志写入、轮转、权限检查（`0700`/`0600`） | 复用 `src/audit_log.py`，权限校验抽象为 `platform_acl` | Windows 无 POSIX `chmod 0600`，改用当前用户私有目录 ACL（`icacls` 验证仅当前用户 + `SYSTEM` 可读写） |
| `src/url_tokens.py` | `{{GSB_URL.<id>}}` / `{{GSB_URL_SH.<id>}}` 编码 URL 展开与转义 | **100% 复用**，增加 PowerShell 单引号转义模式（`{{GSB_URL_PS.<id>}}` 或按 shell 类型转义） | PowerShell 转义规则为 `'` → `''`，与 POSIX `shlex.quote` 不同 |
| `src/mcp_core.py` | MCP JSON-RPC 协议帧处理、Tool Schema 注册与分发 | **100% 复用** | 仅 Tool 描述中补充 Windows PowerShell / WSL 示例 |

---

### 3.2 非沙箱终端执行与伪终端（ConPTY）

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `src/bridge_helper.py` | 非沙箱常驻执行守护进程，监听 `exec.sock`，维护 PTY 会话与 `returnFiles` 暂存 | 复用核心调度与协议，传输层抽象支持 Windows `AF_UNIX`（Win10 1803+ 原生支持 `socket.AF_UNIX`）或 Named Pipe | 优先用 Python 原生 `AF_UNIX`（`%LOCALAPPDATA%\gemini-shell-bridge\exec.sock`），协议与 macOS 保持 100% 一致；`mediaTmpDir` 改为 `%TEMP%\gemini-shell-bridge\media` |
| `src/terminal_manager.py` | PTY 会话生命周期、输出环形缓冲、退避等待、`yieldMs` / `waitForExit`、信号发送（SIGINT/SIGTERM/SIGKILL） | 抽象 `PtyBackend` 接口：macOS 用 `forkpty/pty_launcher`，Windows 用 **ConPTY**（`pywinpty` 或自研极简 C/C++ `conpty_launcher.exe`） | 信号映射：`interrupt` → 写入 `\x03` (Ctrl-C) 或 `GenerateConsoleCtrlEvent`；`terminate`/`kill` → Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) 彻底清理进程树（避免 Windows 子进程孤儿化） |
| `src/terminal_vt.py` | ANSI/VT100 虚拟终端状态机，清洗 TUI 输出与光标渲染 | **100% 复用** | Windows ConPTY 原生输出 VT100/ANSI 序列，可直接复用 `terminal_vt.py` |
| `app/pty_launcher.c` | macOS 轻量 C 包装器，隔离会话组、设置 PTY 窗口尺寸、执行目标命令 | `windows/conpty_launcher.c`（或 C# helper）调用 `CreatePseudoConsole` + `UpdateProcThreadAttribute(PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE)` + Job Object | 默认注入 UTF-8 代码页（`chcp 65001` / `[Console]::OutputEncoding = UTF8`），根治 Windows 中文 GBK 乱码；同时支持 `powershell.exe`、`pwsh.exe`、`cmd.exe` 和 `wsl.exe` |

---

### 3.3 MCP 传输与客户端注册

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `src/bridge_http.py` | Streamable HTTP MCP 服务端 + Bearer Token + `cloudflared` 隧道管理（Quick / Named Tunnel） | **Windows 主力 MCP 传输**，95% 复用 | `cloudflared` 路径探测支持 `winget` / `Program Files\cloudflared\cloudflared.exe` / `%LOCALAPPDATA%`；进程管理改用 Job Object 或 `CREATE_NEW_PROCESS_GROUP` |
| `src/bridge_mcp.py` | 本地 stdio MCP 入口，代理请求到 `bridge_helper` | **100% 复用**（供本地 MCP 客户端如 Claude Desktop / Cursor / 未来支持本地 MCP 的 Windows Gemini 调用） | 仅需打包为 `gemini-shell-bridge-mcp.exe` 或 `.cmd` 启动器 |
| `src/registrar.py` | 读写 macOS Gemini 的 CoreData `custom-local-mcp-servers.store`（注册本地 MCP、切换 `readonly_auto_allow`） | **v1 阶段**：标记为 N/A（Windows Gemini v1.29.3 无本地 MCP store）；**v2 预留**：待 Windows Gemini 支持本地 MCP 后实现 `registrar_win.py` | Windows 端改为通过 `RemoteMcpSyncer` 自动同步 `bridge_http.py` 的公网/局域网 HTTPS URL 到 Gemini 设置页 |
| `app/Sources/RemoteMcpSyncer.swift` | 通过 AX 自动打开 Gemini 设置 → 连接的应用/自定义 MCP，填入或更新 Remote MCP URL 并保存 | `WindowsBridge/Sync/RemoteMcpSyncer.cs`（基于 UIA） | 利用 Electron 45 暴露的 UIA 按钮（`设置` → 连接应用/MCP 表单）自动填入 `cloudflared` URL 与 Bearer Token，实现 Windows 端“一键连上 Gemini” |

---

### 3.4 桌面自动化（UIA）与自动审批引擎

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `app/Sources/AXSupport.swift` | 封装 macOS `AXUIElement` 遍历、超时、焦点检测、剪贴板注入、侧边栏/输入框定位 | `WindowsBridge/Uia/UiaSupport.cs`（封装 COM `IUIAutomation` + `TreeWalker` + `CacheRequest`） | Windows UIA 支持 `CacheRequest` 批量预取属性（`Name`、`ControlType`、`AutomationId`、`BoundingRectangle`、`IsEnabled`），单次跨进程 IPC 性能优于逐节点查询；不需要 macOS 辅助功能 TCC 授权弹窗 |
| `app/Sources/ApproverEngine.swift` | 后台轮询/事件监听 Gemini 窗口，自动识别工具审批按钮并点击、执行模型守护、维护心跳与 watchdog | `WindowsBridge/Engine/ApproverEngine.cs` | 监听 `Gemini.exe`（`Chrome_WidgetWin_1`），支持 `InvokePattern.Invoke()` 后台静默点击（即使窗口未前置，甚至部分场景最小化也能触发），必要时回退 `SetForegroundWindow` + `SendInput` |
| `app/Sources/ConsentMatcher.swift` | 匹配审批弹窗文案（允许/Allow/运行/批准等）与黑名单安全拦截（拒绝破坏性/非目标弹窗） | `WindowsBridge/Engine/ConsentMatcher.cs`（规则 1:1 移植） | 直接复用相同的中英文白名单/黑名单匹配策略与安全护栏 |
| `app/Sources/GeminiLexicon.swift` | 中英文 UI 标签词典（新建对话、发送、停止、模式选择器、模型名、侧边栏按钮） | `WindowsBridge/Uia/GeminiLexicon.cs`（直接对齐实测中文 UIA 标签） | 已实测确认 Windows 中文标签：`为 Gemini 输入提示`、`打开模式选择器，当前模式为“自动”`、`上传和工具`、`关闭边栏`、`开启临时对话`、`设置`、`主菜单 (btn-menu)` |
| `app/Sources/AxDump.swift` | 命令行工具 `ax-dump`，导出 Gemini 窗口树用于排障与测试夹具 | `WindowsBridge/Cli/UiaDump.cs`（`gsb uia-dump`） | 输出与 `ax-dump` 同结构的 JSON 树，方便复用 `tests/test_ax_scan_fixture.py` 的夹具回归测试模式 |

---

### 3.5 多 Agent 调度（`gsb-agent`）与安全回合分发

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `src/agent_mcp.py` | 暴露 `agent.spawn` / `agent.send` / `agent.wait` / `agent.status` / `agent.list` / `agent.stop` / `agent.delete` MCP 工具 | **100% 复用** | 无需改动协议层 |
| `src/agent_runner.py` | 子 Agent 任务目录管理（`~/.gsb/tasks/`）、Prompt 封装、心跳/结果文件轮询、调用原生 App 子命令 | **~90% 复用**，平台适配点：`invoke_app_subcommand()` 改调 `GeminiShellBridge.exe <subcommand>`（直接执行而非 macOS `open -n -a`） | 预检逻辑 `_check_dispatch_services_ready()` 同样校验 Windows Approver 单实例锁 + Helper Socket ping |
| `app/Sources/AgentDispatcher.swift` | 原生自动化驱动 Gemini：`agent-dispatch`（新建对话 + 切模型 + 注入 MCP + 发送）、`agent-send`、`agent-probe`、`agent-stop`、`agent-delete`、`agent-models` | `WindowsBridge/Agent/AgentDispatcher.cs`（基于 UIA） | 输入框赋值优先使用 UIA `ValuePattern` 或剪贴板 `Clipboard.SetText` + `Ctrl+V`（绕开 IME 中文输入法干扰）；发送使用 UIA `InvokePattern` 或 `Enter`；最小化窗口在需要输入前调用 `ShowWindow(SW_RESTORE)` |
| `app/Sources/SafeTurnDispatcher.swift` | 串行化多个并发 UI 操作回合，检测用户键鼠活跃度（防抢焦点） | `WindowsBridge/Agent/SafeTurnDispatcher.cs` | 用户空闲检测改用 Win32 `GetLastInputInfo()`（对应 macOS `CGEventSourceSecondsSinceLastEventType`） |
| `app/Sources/TakeoverOverlayController.swift` | Agent 接管窗口时的全屏/窗口顶部半透明提示条与一键暂停接管 | `WindowsBridge/Ui/TakeoverOverlayWindow.xaml` | WPF 置顶透明无焦点窗口（`WS_EX_NOACTIVATE | WS_EX_TOPMOST`），锚定在 `Gemini.exe` 窗口顶部 |

---

### 3.6 事件总线、Hooks 与上下文压缩续接

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `app/Sources/HookEventBus.swift` | 监听外部脚本触发的唤醒/事件通知（`gsb-hook wake`），通过安全回合分发投递回对应 Gemini 对话 | `WindowsBridge/Hooks/HookEventBus.cs` | 监听目录 `%LOCALAPPDATA%\gemini-shell-bridge\hooks\queue\` 或本地 socket；配套 CLI `gsb-hook.exe` 供长耗时任务回调 |
| `app/Sources/HooksConfigStore.swift` | 持久化用户自定义 Hook 规则与开关 | `WindowsBridge/Hooks/HooksConfigStore.cs` | JSON 配置文件路径同 `%LOCALAPPDATA%\gemini-shell-bridge\hooks.json`，格式 100% 兼容 |
| `app/Sources/CompactionReattachHook.swift` | 检测 Gemini 上下文压缩后自动提示重连活跃终端会话 | `WindowsBridge/Hooks/CompactionReattachHook.cs` | 逻辑 1:1 移植，配合 `system.info` 恢复活跃 `sessionId` |

---

### 3.7 Skill 同步与 MCP 预注册

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `app/Sources/GeminiSkillSyncer.swift` | 通过 UI 自动化将本地 `SKILL.md`（如 `gsb` / `gsb-agent`）同步到 Gemini Skills 面板 | `WindowsBridge/Sync/GeminiSkillSyncer.cs` | 通过 UIA 驱动 Gemini 的 Skills 管理界面，粘贴并校验字段保存 |
| `app/Sources/McpPreregisterStore.swift` | 存储 `@mcp` 预注册前缀/后缀与智能触发规则（`smart` / `always`） | `WindowsBridge/Store/McpPreregisterStore.cs` | JSON 存储格式与 `mcp-preregister.json` 100% 兼容 |

---

### 3.8 常驻托盘、原生面板与系统集成

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `app/Sources/main.swift` | 单二进制多模式入口（`approver` / `helper` / `agent-*` / `sync-*` / `ax-dump` / `--background` / 默认打开面板）与单实例锁 | `WindowsBridge/Program.cs` | 同款单二进制 CLI + GUI 入口；单实例锁改用 Win32 `Mutex(false, "Local\\GeminiShellBridge.Approver")` + Named Pipe 唤醒已有实例打开面板（对应 macOS `DistributedNotificationCenter`） |
| `app/Sources/StatusBarController.swift` | 顶部菜单栏图标、快捷开关（自动审批/模型守护/远程 MCP）、watchdog 异常自重启 | `WindowsBridge/Ui/TrayIconController.cs` | Windows 系统托盘 `NotifyIcon` + 右键菜单；watchdog 检测到 UIA 线程卡死 >15s 时通过 `Process.Start` 拉起独立重启命令并 `Environment.Exit(3)` |
| `app/Sources/PreferencesPanel.swift` | 原生多标签主控面板（常规、远程 MCP、MCP 预注册、Hooks、Subagent、会话管理） | `WindowsBridge/Ui/MainControlPanel.xaml`（WPF） | 按功能页签 1:1 复刻，支持中英文双语 |
| `app/Sources/SessionManager.swift` & `SessionManagerPanel.swift` | 实时查看/终止活跃终端会话 | `WindowsBridge/Ui/SessionManagerView.xaml` | 通过 `exec.sock` / Named Pipe 查询 `bridge_helper` 活跃会话，完全复用协议 |
| `app/Sources/HooksPanel.swift` / `McpPreregisterPanel.swift` / `SubagentPanel.swift` | Hooks 配置、MCP 预注册规则、Subagent 任务监控面板 | 集成进 WPF `MainControlPanel` 对应 Tab | 数据源直接读写 `%LOCALAPPDATA%\gemini-shell-bridge\*.json` 与 `%USERPROFILE%\.gsb\tasks\` |
| `app/Sources/HumanAttentionDrawer.swift` | 顶部刘海/悬浮提醒条（需人工干预时弹出） | `WindowsBridge/Ui/AttentionToastWindow.xaml` | 屏幕右上角/顶部悬浮提示卡片（或 Windows Toast Notification） |
| `app/Sources/SleepAssertionController.swift` | 活跃任务期间防止系统休眠（IOKit `IOPMAssertion`） | `WindowsBridge/System/SleepBlocker.cs` | Win32 `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)` |
| `app/Sources/HelperSupervisor.swift` | 独立模式下监管 `bridge_helper.py` 子进程拉起与保活 | `WindowsBridge/System/HelperSupervisor.cs` | 绑定 Windows Job Object，拉起随附 Python 运行时的 `bridge_helper.py`，主进程退出时自动清理或按配置保活 |
| `app/Sources/PermissionPrompt.swift` | 引导用户授权 macOS Accessibility 与 Full Disk Access | **Windows 极大简化**：无需 TCC 权限弹窗 | 仅保留首次启动的“Windows 防火墙 / 托盘常驻 / UAC 提示说明”（若目标进程以管理员运行，UIA 需同级权限，检测到 UIPI 权限不匹配时提示用户） |
| `app/Sources/UpdateChecker.swift` | 检查 GitHub Releases 新版本并提示更新 | `WindowsBridge/System/UpdateChecker.cs` | 检查 `Trashwbin/gemini-shell-bridge` Release 中的 Windows 资产（`-win-x64.exe` / `.zip`） |
| `app/Sources/L10n.swift` | 中英文界面本地化 | `WindowsBridge/Ui/L10n.cs`（资源字典） | 复用相同词条 |

---

### 3.9 CLI、服务托管与打包分发

| macOS 模块 | 核心职责 | Windows 对应实现 | 差异与改造要点 |
|---|---|---|---|
| `src/cli.py` | `gsb` 命令行全套子命令（`install`/`uninstall`/`status`/`doctor`/`panel`/`stop`/`remote`/`agent`/`new`） | 拆分 `src/platform_macos.py` 与 `src/platform_windows.py`，`cli.py` 保持统一命令体验 | `launchctl` 替换为 Task Scheduler (`schtasks`)；`open -a` 替换为直接启动 `GeminiShellBridge.exe`；`gsb doctor` 检查 ConPTY、`cloudflared`、UIA Session 1 可达性、Gemini 进程状态 |
| `app/build.sh` & `app/package-dmg.sh` | 编译 Swift/C、打 `.app`、生成 `.dmg` 与 `SHA256SUMS.txt` | `windows/build.ps1` & `windows/package.ps1` | 使用 Win11 系统自带 `.NET Framework 4.8 csc.exe` 编译 ~1 MB 原生 `GeminiShellBridge.exe`（不携带 50 MB .NET 运行时）+ 11 MB 官方 Python Embeddable + `SHA256SUMS.txt`，`cloudflared` 按需拉取 |

---

## 4. Windows 技术栈深度选型与考量

### 4.1 架构分层前提

现有 macOS 仓库中，**业务逻辑与协议层（`src/` 共 14 个 Python 模块，约 450KB 代码）已经高度平台无关**（`mcp_core`、`bridge_http`、`terminal_vt`、`agent_mcp`、`agent_runner`、`audit_log`、`url_tokens` 等）。真正强依赖操作系统的只有三块：
1. **桌面自动化引擎**（macOS `AXUIElement` → Windows COM `IUIAutomation`）；
2. **伪终端与进程树托管**（macOS `forkpty`/`pty_launcher.c`/`launchd` → Windows ConPTY `CreatePseudoConsole` / Job Object / Task Scheduler）；
3. **系统托盘与多标签控制面板**（macOS AppKit `NSStatusBar` + `PreferencesPanel` → Windows 托盘 + 控制面板）。

因此，选型的核心问题是：**Windows 原生外壳（托盘 + 面板 + UIA 引擎 + ConPTY 启动器）用什么栈？以及是否继续复用 Python 后端？**

### 4.2 五大候选方案多维度对比

| 维度 | 方案 A：C# / .NET 8（WPF + COM UIA）+ Python 后端 | 方案 A2：C# / .NET 8（WPF + WebView2 混合）+ Python 后端 | 方案 B：C# / .NET 8 全栈重写（去 Python） | 方案 C：Tauri v2（Rust + WebView2）+ Python 后端 | 方案 D：纯 Python（`comtypes` + `pywinpty` + Web/PySide6） |
|---|---|---|---|---|---|
| **COM UIA 稳定性与性能** | **顶级**（.NET 原生 `UIAutomationClient` / `Interop.UIAutomationClient`，STA 线程模型成熟） | **顶级**（同左） | **顶级** | 较高（`windows-rs` 零开销，但手写 `VARIANT`/`SAFEARRAY`/COM 生命周期复杂） | 中等（`comtypes` 偶发 COM 释放/死锁问题，遍历速度慢于编译型语言） |
| **ConPTY / Win32 API 亲和度** | **极高**（P/Invoke 直调 `CreatePseudoConsole`、Job Object、`GetLastInputInfo`、`SetThreadExecutionState`） | **极高** | **极高** | **极高**（`windows-rs` 直调 Win32） | 中等（强依赖 `pywinpty` 等第三方二进制轮子，升级 Python 版本易卡轮子） |
| **UI 颜值与开发效率** | **高**（WPF + `Wpf.Ui` 开源库直接实现 Win11 Fluent / Mica 原生质感，无 MSIX 强绑定） | **极高**（C# 托盘+UIA，面板用 HTML/CSS 跑在系统自带 WebView2，样式和迭代最快） | 高 | **极高**（前端生态最灵活，但需额外维护 Node/前端构建链） | 低～中（PySide6 包体大且风格偏非原生；浏览器打开设置页缺少桌面一体感） |
| **安装包体积与运行时** | Self-Contained 单文件 ~60–75MB；Framework-Dependent 仅 ~5MB（或 .NET Fx 4.8 轻量版 <2MB） | 同左（Win11 已预装 WebView2 Runtime，不增加体积） | 单文件 ~65MB，**无需嵌入 Python** | **极小**（~6–12MB，不含 Python） | 打包嵌入 Python + 依赖约 40–120MB |
| **常驻内存占用** | 轻量（托盘待机 ~25–45MB） | 托盘待机 ~25MB，打开面板时 WebView2 +40–60MB，关闭即释放 | **最低**（单进程 ~30–50MB） | 待机 ~15–25MB，开面板 +40–60MB | 中等（~40–80MB，若用 PySide6 更高） |
| **双端代码维护成本** | **低**（复用 `src/*.py`，与 macOS 共享协议与测试） | **低**（复用 `src/*.py`） | **高**（需重写并长期双端同步 450KB Python 业务逻辑） | 中（新增 Rust + 前端双工具链） | **最低**（全仓库纯 Python） |
| **AI 辅助编码与调试效率** | **极高**（C# / WPF / UIA 语料极其丰富，编译期强类型查错） | **极高**（C# 写底层 + HTML/JS 写面板都是模型最擅长的栈） | 高（但重写工作量大） | 中（Rust COM/生命周期编译报错迭代慢） | 高（但运行时动态类型易漏 Win32 边界问题） |

> **为什么不选 WinUI 3 与 Electron？**
> - **WinUI 3**：强绑定 Windows App SDK 与 MSIX 打包，单文件便携分发、无窗口托盘启动（`NotifyIcon` 官方未内置）和跨机器自包含部署坑较多；WPF 在 .NET 8 上反而更稳、更轻、社区 Fluent 主题（`Wpf.Ui`）已非常成熟。
> - **Electron**：一个常驻后台的轻量桥接工具再自带一整套 Chromium（安装包 >150MB、待机内存 >120MB），且调 UIA / ConPTY 仍需额外写 C++/N-API 原生模块，性价比最低。

### 4.3 最终定稿：与 macOS 100% 对称的「极简零依赖」方案

参考 macOS 版（`GeminiShellBridge-2.1.1-arm64.dmg` 仅 **2.16 MB**）能够保持极度轻量、不拥挤的本质——**复用操作系统自带运行时，不塞冗余重型框架**——Windows 版最终定稿如下：

| 组成 | macOS 现行版（2.16 MB DMG） | Windows 极简对称版（正式包 ~13 MB / 开发者包 ~2 MB） |
|---|---|---|
| **原生外壳（托盘 + UIA + ConPTY）** | Swift 原生二进制（复用 macOS AppKit，2.7 MB） | 极薄 C# 原生二进制（**复用 Win11 内置 `.NET Framework 4.8` + `WebView2`，~1 MB**） |
| **控制面板 UI** | AppKit 原生多标签面板 | **HTML/CSS/JS 跑在系统自带 WebView2**（零前端构建链，关窗即释放内存，平时托盘待机极轻） |
| **业务逻辑（`src/*.py`）** | 450 KB 源码，调用系统/本机 `python3` | 同一份 450 KB `src/*.py`；**正式安装包内附 11 MB 官方 Python Embeddable 绿色版**（用户零环境依赖）；开发者模式直接复用本机 Python |
| **`cloudflared`** | 不打进包，按需调用/提示安装 | 同样不打进包，首次开启「远程 MCP」时按需下载至 `%LOCALAPPDATA%\gemini-shell-bridge\bin\` |

**定稿优势**：
1. **用户端零前置环境**：Win11 自带 `.NET Framework 4.8` 与 `WebView2`，包内自带 11 MB 绿色 Python，双击即用、不污染系统 PATH。
2. **开发端零安装门槛**：`DESKTOP-ABIN` 已有系统自带 `csc.exe` 与 Python 3.14，**无需安装 .NET 8 SDK 或 Rust 工具链**即可本地编译、调试和验证全链路；GitHub Actions `windows-latest` 同样开箱即用。
3. **不选 Rust / Electron / WinUI 3**：项目性能瓶颈在 UIA IPC 与网络隧道而非本地算力，避开 Rust COM `unsafe` 复杂度与 Electron/自包含 .NET 8 的 50–150 MB 运行时膨胀。

---

## 5. Windows 平台五大关键技术难点与对策

1. **Session 0 隔离（SSH / Windows Service 无法访问桌面 UIA）**
   - **对策**：禁止把 Approver 做成传统 Windows Service（Session 0）；必须以 **Session 1 用户态进程**运行（通过 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 或 Task Scheduler `ONLOGON` + `InteractiveToken` 启动）。从 Mac 远程调试时，通过 `schtasks /Create ... /IT` 投递到 Session 1。
2. **UIPI（用户界面特权隔离）**
   - **对策**：普通权限运行的 `Gemini.exe`（实测 `DESKTOP-ABIN` 为标准用户权限）可被普通权限的 `GeminiShellBridge.exe` 完整操控；若用户以管理员身份运行了 Gemini，`gsb doctor` 与托盘状态应明确检测并提示。
3. **Windows 终端编码乱码（GBK vs UTF-8 vs UTF-16LE）**
   - **对策**：`conpty_launcher` 启动 PowerShell 时强制预置 `[Console]::InputEncoding = [Console]::OutputEncoding = [System.Text.Encoding]::UTF8; chcp 65001 > $null`；同时对 `wsl.exe` 管理命令（如 `wsl -l -v`）处理 UTF-16LE 解码。
4. **Electron 45 最小化窗口与剪贴板注入**
   - **对策**：实测最小化时 UIA 树依然可读（114 节点），但 `BoundingRectangle` 为 `Empty`。需要向输入框注入提示词或模拟回车时，先判断 `WindowPattern.WindowVisualState == Minimized`，必要时温和恢复窗口（或优先用 UIA `ValuePattern` + `InvokePattern` 避免抢占焦点）。
5. **Windows Gemini 暂无本地 stdio MCP Store**
   - **对策**：将 `bridge_http.py` + `cloudflared`（及局域网自签/反代选项）提升为 Windows 一等公民，配合 `RemoteMcpSyncer` 一键把隧道地址同步到 Gemini 设置页；同时保持 `bridge_mcp.py` 兼容，等 Google 官方在 Windows Gemini 开放本地 MCP 后无缝接入。

---

## 6. 分阶段实施路线图（M0 → M4）

| 阶段 | 目标范围 | 核心交付物 | 验收标准（DoD） |
|---|---|---|---|
| **M0：核心通道跑通（MVP）** | ConPTY 终端 + Remote HTTP MCP + 基础 UIA 探测 | `src/platform_windows.py`、ConPTY 后端、`bridge_http.py` Windows 适配、`uia-dump` | Windows Gemini 通过 Remote HTTP MCP 成功调用 `shell.exec` 执行 PowerShell 与 WSL 命令，中文无乱码，支持长命令 `yieldMs`/`shell.write` |
| **M1：Session 1 自动审批 + 托盘** | UIA 自动审批引擎、模型守护、系统托盘、单实例锁 | `GeminiShellBridge.exe`（Tray + `ApproverEngine` + `ConsentMatcher` + `SleepBlocker`） | Windows Gemini 工具审批弹窗可在 <500ms 内自动点击通过，托盘可随时开关，崩溃/卡死后自动重启 |
| **M2：多 Agent 调度（`gsb-agent`）** | `agent-dispatch` / `agent-send` / `agent-probe` / `agent-stop` + `SafeTurnDispatcher` | `AgentDispatcher.cs` + `agent_runner.py` Windows 适配 | 可从主对话派发并回收 2 个并发 Windows Gemini 子 Agent 任务，不丢字、不乱码、不抢用户键鼠 |
| **M3：一键同步与控制面板** | `RemoteMcpSyncer`、`GeminiSkillSyncer`、WPF 多标签控制面板、Hooks 事件总线 | 完整 WPF `MainControlPanel`、`gsb-hook.exe`、`CompactionReattachHook` | `gsb remote` 自动启动隧道并同步 URL 到 Gemini；面板完整覆盖 macOS 现有 Tab |
| **M4：安装器、CI 与正式发版** | `gsb install`/`doctor`/`stop`、`windows/package.ps1`、GitHub Actions `windows-latest` 构建 | `GeminiShellBridge-Setup-<ver>-x64.exe` + `SHA256SUMS.txt` | 干净 Windows 11 机器双击安装，5 分钟内跑通 `gsb doctor` 全绿与远程 MCP 对话 |

---

## 7. UI 导航调整与「常规」页强制校验设计

由于 Windows 版 Gemini（v1.29.3）暂不支持 macOS 的本地 stdio MCP Store，Windows 版控制面板的 Tab 顺序和就绪校验逻辑需要针对性重排，让用户按从左到右的自然路径一次配通：

1. **Tab 顺序重排（将「远程 MCP」提前至第 2 位）**：
   - `Tab 1：常规（General）` → `Tab 2：远程 MCP（Remote MCP）` → `Tab 3：终端会话（Sessions）` → `Tab 4：MCP 预注册` → `Tab 5：Hooks` → `Tab 6：Subagent`
   - 原本 macOS 上偏“高级可选”的远程隧道，在 Windows 上成为首屏核心依赖，提前到 Tab 2 可显著降低首次上手成本。
2. **「常规」页改为强制三项就绪校验（Preflight Gate）**：
   - 不再展示 macOS 专属的 Accessibility / Full Disk Access TCC 权限条与 CoreData 注册状态，改为三项强校验红绿灯（任一未就绪时在顶部给出明确的一键修复按钮，并阻止派发子 Agent）：
     1. **Helper 终端服务**：`bridge_helper` 运行中且 ConPTY socket `{"op":"info"}` 探活通过；
     2. **远程 MCP 隧道**：`bridge_http` + `cloudflared` 运行中，且已同步至 Windows Gemini 设置页（未启动时直接提供“前往第 2 页一键开启”跳转按钮）；
     3. **Session 1 UIA 引擎**：当前进程处于 Session 1、可枚举 `Gemini.exe` 窗口且无 UIPI 权限隔离冲突。

---

## 8. Windows Shell 选型调研（PowerShell vs WSL vs Git Bash）

### 8.1 头部大厂在 Windows 上的实践调研

| 产品 / 厂商 | 默认 Shell | WSL2 定位 | Git Bash 定位 | 公开暴露的核心痛点与经验 |
|---|---|---|---|---|
| **OpenAI Codex**（Windows App / CLI / IDE） | **原生 PowerShell**（配合 Windows Sandbox，不强制 WSL 或虚拟机） | **显式可选后端**（仅用于 Linux 原生工具链或 WSL2 内仓库；自 0.115 起放弃 WSL1） | 非默认 | GitHub #36098 暴露的最大坑是**路径混杂与隐式路由错乱**（把 Windows `C:\...` 与 WSL `/home/...` 拼成无效路径，且把本机 `127.0.0.1` 服务误路由到 WSL 导致超时）；结论是必须把原生 Windows 与 WSL 环境严格隔离、显式选择 |
| **Anthropic Claude Code**（Windows 原生） | 装有 Git for Windows 时默认 **Git Bash**；未安装或启用 PowerShell 工具时走 **原生 PowerShell** | 独立可选环境（适合纯 Linux 工程） | 默认优先（利用模型对 POSIX/bash 的高熟练度） | 明确区分原生 Windows 与 WSL2，不把 WSL2 当成所有 Windows 用户的硬依赖 |
| **Microsoft VS Code / GitHub Copilot Agent** | **原生 PowerShell**（`run_in_terminal` 默认拉起 PowerShell） | 依赖终端 Profile 切换 | 依赖终端 Profile 切换 | GitHub #289657 暴露的痛点是**单一写死 PowerShell 导致无法直接跑 `make`/`cmake` 等 WSL 项目**，社区甚至需要外挂专门的 WSL MCP Server 补齐能力 |
| **Google Gemini CLI**（Windows） | **原生 PowerShell + ConPTY**（`@lydell/node-pty`） | 按需显式调用 | 非默认 | 证明 ConPTY + PowerShell 是 Windows 端最通用的底层伪终端方案 |

### 8.2 行业共识总结

1. **没有一家头部大厂把 WSL2 设为 Windows 默认 Shell**：WSL2 存在未安装门槛、冷启动耗时（2–3 秒）、`/mnt/c` 跨盘 I/O 性能大幅下降、以及访问 Windows 本机 `127.0.0.1` 服务与桌面进程的天然隔离问题。
2. **原生 PowerShell 是事实上的默认底座**，但绝不能像早期 Copilot Agent 那样把模型锁死在单一 Shell 里；模型必须拥有**显式调用 WSL2（或 Git Bash）的逃生通道**。
3. **绝对禁止隐式混合路径**：Windows 路径（`C:\...`）走原生 PowerShell，Linux 路径（`/home/...`）走 `wsl.exe`，两者边界由调用参数明确声明，不做猜测式拼接。

### 8.3 我们的落地策略（一步一脚印）

因为 `gemini-shell-bridge` 的 `shell.exec(command, args, cwd)` 天生采用 **可执行文件 + 参数数组（execv）** 模型，可以同时吸取上述所有大厂的优点并避开它们的坑：

1. **默认主通道：原生 PowerShell（`pwsh.exe` 优先，回退 `powershell.exe`）**
   - `conpty_launcher` 启动时统一注入 UTF-8 代码页（`chcp 65001` + `[Console]::OutputEncoding = UTF8`），解决 Windows 中文乱码；
   - 原生访问 `C:\`、`127.0.0.1` 本机服务、Windows 进程/服务/注册表，零额外依赖。
2. **显式多环境能力上报（`system.info`）**
   - `system.info` 启动探测并向模型返回：
     - `os: "windows"`、`defaultShell: "powershell.exe"`（或 `pwsh.exe`）
     - `availableShells`: 实际检测到的列表（如 `["powershell", "cmd", "wsl:Ubuntu", "git-bash"]`）
     - `pathStyle: "windows"`
   - 模型（配合更新后的 `gsb` Skill 提示词）在需要 Linux 工具链或操作 WSL 仓库时，直接显式调用 `command: "wsl.exe", args: ["-d", "Ubuntu", "-e", "bash", "-lc", "..."]`，路径与环境边界完全清晰。
3. **一步一脚印的推进节奏（先跑通，再做厚）**
   - **Step 1（终端底座）**：先在 `src/config.py` + `src/terminal_manager.py` + `src/bridge_helper.py` 补齐 Windows 平台抽象与 ConPTY 后端，在 `DESKTOP-ABIN` 上用单元测试 + 真机验证 PowerShell 与 WSL 命令执行、UTF-8 输出、`yieldMs` 与进程树清理。
   - **Step 2（远程 MCP 连通）**：把 `src/bridge_http.py` 的 `cloudflared` 适配到 Windows，在 `DESKTOP-ABIN` 上启动隧道并连上 Windows Gemini，完成第一条从 Windows Gemini 发出的真实 `shell.exec` 对话。
   - **Step 3（Session 1 UIA 审批原型）**：基于已验证的 `.NET UIAutomationClient`（114 节点），实现最小版 `ApproverEngine`（自动审批弹窗点击 + 单实例 Mutex + 托盘图标）。
   - **Step 4（主控面板与强校验）**：落地重排后的 WPF 面板（常规页三项强制校验 + 远程 MCP 置顶 Tab 2 + `RemoteMcpSyncer` 一键同步）。
   - **Step 5（多 Agent 与发版打包）**：补齐 `AgentDispatcher`（`gsb-agent`）、`Hooks`、`windows/package.ps1` 与 GitHub Actions CI。
