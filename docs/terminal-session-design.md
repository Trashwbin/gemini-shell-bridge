# gemini-shell-bridge 终端会话设计文档

- **状态**：已合入并上线（现行仓库与已安装 `GeminiShellBridge.app` / LaunchAgent 均基于此终端会话模型运行）
- **适用仓库**：`gemini-shell-bridge`（macOS：stdio MCP + 本地 Unix Socket + LaunchAgent Helper + Swift Approver）
- **面向读者**：后续实现与维护工程师
- **实现说明**：仓库现提供 `shell.exec` + `shell.write` 两个终端工具，底层由多线程 helper 持有真实 PTY、持续排空输出并保留有界会话；本文档是产品与实现契约及验收依据。远端 MCP 转发（`gsb remote` / `src/bridge_http.py`）现已通过共享 `src/mcp_core.py` 复用同一 `TerminalManager` 与会话池。

## 1. 产品定位与设计原则

`gemini-shell-bridge` 的核心定位是：**给 Gemini 外置一个在本机运行、可长期交互的通用全权限终端**。

- **本机执行面**：作为 Gemini 在 macOS 上的统一执行入口，操作本机文件、CLI、登录态、GUI/浏览器控制工具、任意可执行程序与交互式终端程序。
- **“全权限”的边界**：指以当前 macOS 登录用户身份、在 Gemini Seatbelt 沙盒之外运行；**不是 root**，不绕过 macOS 自身的 TCC、辅助功能或文件系统权限，也不在 bridge 内部另建命令白名单。权限审批沿用 Gemini 既有审批层及项目现有的 safe-mode / full-access（`--dangerously-skip-permissions`）机制。
- **单一产品对象**：产品抽象是**终端会话**本身，而不是任务队列、URL 下载器，也不是为每个本机应用单独造一套 MCP 工具。
- **正交能力定位**：`encodedUrls` 是规避宿主 URL 策略与传输限制的安全/兼容通道，不是产品核心；后台运行是终端进程的自然状态，不另建独立作业调度系统。

## 2. 终端模型与 MCP 工具面

### 2.1 会话模型

- **真实 PTY 作为底层实现**：每个运行中的命令都在真实伪终端（PTY）中执行，以原生支持提示符、行编辑、作业控制、Ctrl-C、全屏 TUI 与窗口尺寸变化。PTY 属于底层实现细节，**不作为额外产品模式暴露，模型侧工具描述中无需出现 “PTY” 术语**。
- **一命令一会话**：每次 `shell.exec` 启动一个运行在独立 PTY 中的进程，`sessionId` 代表该运行中的进程/终端会话，而不是所有命令共享的隐式长驻 zsh。
  - 短命令在等待窗口（`yieldMs`）内退出时，直接返回最终输出与退出状态；
  - 超过 `yieldMs` 仍在运行的命令，返回 `status: "running"`、`sessionId` 与已产生输出，会话留在后台继续运行。
- **无隐式状态污染**：跨命令不隐式保留 `cd` 或环境变量，`cwd` 与 `env` 每次显式传入。需要交互式 shell、REPL、SSH、编辑器时，直接将其作为前台命令启动为一个独立会话（如 `/bin/zsh -il`、`python3 -i`、`vim`）。**禁止**向长期 zsh 注入提示符 sentinel 来猜测命令边界与退出码；模型通过终端读/写直接与交互程序协作。
- **持续服务与后台模型**：dev server 等常驻进程直接作为前台命令启动（例如 `npm run dev`、`python3 -m http.server`），依靠 `yieldMs` 自然留在后台，**不要求**在命令末尾加 `&`。当会话主进程退出时，短暂排空尾部输出后清理仍残留在该进程组的子进程。

### 2.2 工具集（最终决定）

模型侧保持精简，仅提供 **2 个终端工具**（另有既有的 `system.info` 用于查询宿主环境与活跃会话摘要）：

| 工具名 | 职责 | 权限标注（safe-mode / full-access） |
|---|---|---|
| `shell.exec` | 启动一个新终端会话并等待最多 `yieldMs` | 沿用现有 `readonly_auto_allow` 开关 |
| `shell.write` | 继续已有终端会话（写入输入、等待/读取新输出，或执行少量控制动作） | 沿用现有 `readonly_auto_allow` 开关 |
| `system.info` | 返回本机环境信息及脱敏后的活跃会话摘要（既有工具扩展） | 固定 `readOnlyHint: true` |

**明确不做的扩张**：不拆分 `shell.read`、`shell.signal`、`shell.resize` 为独立顶级 MCP 工具，也不将启动与继续合并进单一重载的 `shell.exec`。启动新终端与继续已有终端是两个清晰动作，同属一个终端对象。

#### `shell.exec` 参数契约

保留并兼容现有执行参数，扩展终端与等待控制参数：

| 参数 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `command` | `string` | 是 | 可执行文件名或绝对路径（不包含参数，也没有隐式 shell 解析）；shell 语法通过 `command="/bin/zsh"`、`args=["-lc", "<script>"]` 显式启动 |
| `args` | `string[]` | 否 | 直接 argv 参数向量（保留现有无隐式 shell 行为）；支持 `encodedUrls` 占位符 |
| `cwd` | `string` | 否 | 工作目录（支持 `~`，默认用户主目录） |
| `env` | `object` | 否 | 附加环境变量（`string -> string`），支持 `encodedUrls` 占位符（传 URL 变量时建议用 `GSB_*` 前缀避免与宿主变量撞名） |
| `stdin` | `string` | 否 | 启动后写入的初始 UTF-8 输入，支持 `encodedUrls` 占位符 |
| `encodedUrls` | `object` | 否 | 本次调用的临时 URL 编码映射（`id -> ^` 转义 URL：`^`→`^^`、`:`→`^c`、`/`→`^s`、`.`→`^d`） |
| `returnFiles` | `string[]` | 否 | 命令退出后需暂存到私有媒体目录并返回的文件路径（兼容现有图片/PDF/大文件工作流） |
| `yieldMs` | `integer` | 否 | 本次调用最多等待时长（初版建议默认 `10000`，范围 `250–30000`；平台安全上限按实机测试收紧）；到期不杀进程 |
| `timeoutMs` | `integer` | 否 | 可选进程硬超时；**未设置时不因等待到期而自动杀死会话** |
| `cols` / `rows` | `integer` | 否 | 初始终端列数与行数（初版建议默认 `120 × 36`） |
| `maxOutputChars` | `integer` | 否 | 本次响应内联输出字符上限（初版建议默认 `16000–24000` 字符，上限 `64000` 字符） |

#### `shell.write` 参数契约

| 参数 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `sessionId` | `string` | 是 | 目标终端会话 ID |
| `chars` | `string` | 否 | 要写入终端的字符。**非空**表示写入输入（Ctrl-C 可直接传 `\u0003`）；**省略或空字符串 `""`** 完全等价，表示不写字节，仅等待/读取新输出 |
| `encodedUrls` | `object` | 否 | 仅作用于本次 `chars` 的临时 URL 编码映射 |
| `yieldMs` | `integer` | 否 | 本次等待上限：`chars` 非空时初版建议默认 `250–500`ms；`chars` 为空时默认 `10000`ms，上限约 `20000–30000`ms |
| `cursor` | `integer` | 否 | 增量读取起始偏移（原始流绝对字节偏移）；省略时从该会话上次交付位置继续，由 helper 原子更新；显式传入可重读。默认按单会话单消费者使用，并发读取需各自传 `cursor` |
| `maxOutputChars` | `integer` | 否 | 本次响应内联输出上限 |
| `signal` | `string` | 否 | 可选控制字段（如 `"terminate"` / `"kill"`），用于终止整个会话进程组，避免单开 `shell.signal` 工具 |
| `resize` | `object` | 否 | 可选控制字段（`{cols, rows}`），调整窗口大小并发送 `SIGWINCH`，避免单开 `shell.resize` 工具 |

### 2.3 `yieldMs`、`timeoutMs` 与显式轮询契约

- **`yieldMs` vs `timeoutMs` 严格分离**：
  - `yieldMs` 仅约束**单次 MCP 调用**的阻塞时间，用于把调用留在远端超时预算内。到期后进程继续运行，工具返回 `status: "running"` 与 `sessionId`。
  - `timeoutMs` 约束**进程生命周期**。若未设置，终端会话可长期驻留（直至自行退出、被终止或 helper 退出）。到期时先向进程组发送 `SIGTERM`，短暂宽限（如 1–2s）后若仍存活则发送 `SIGKILL`，**保留已捕获输出**并返回 `status: "timed_out"`。
- **显式继续契约（不依赖宿主推送）**：由于宿主是否支持 MCP 服务端通知自动唤醒模型尚未验证，模型侧必须采用显式轮询继续模式。若 `shell.write` 空等待返回 `status: "running"` 且暂无新输出，模型可稍后再次调用 `shell.write` 继续等待，不得假设宿主会在进程结束时自动唤醒。
- **状态与诊断返回字段**：
  - `status`：至少区分 `"running"`、`"exited"`、`"signaled"`、`"timed_out"`；
  - `exitCode`：`integer | null`（正常退出为退出码，信号终止或运行中为 `null`）；
  - `signal`：`string | null`（如 `"SIGINT"`、`"SIGTERM"`、`"SIGKILL"`）；
  - `elapsedMs`：会话自启动以来的总耗时；
  - `idleMs`：距最近一次收到终端输出的静默时长（帮助模型判断进程是否卡住或仍在工作）；
  - `sessionId`、输出字段与 `cursor`/`nextCursor`（见第 3.3 节）。

### 2.4 典型交互时序

```mermaid
sequenceDiagram
    participant Model as Gemini 模型
    participant Helper as 本地 GSB Helper

    Note over Model,Helper: 场景 A：短命令
    Model->>Helper: shell.exec(command="git", args=["status"], yieldMs=10000)
    Helper-->>Model: 50ms 内退出并排空尾部 -> {status: "exited", exitCode: 0, output: "..."}

    Note over Model,Helper: 场景 B：长任务 / 后台服务
    Model->>Helper: shell.exec(command="python3", args=["-m", "http.server", "8000"], yieldMs=5000)
    Helper-->>Model: 5000ms 到期仍在运行 -> {status: "running", sessionId: "ses_xxx", nextCursor: 64}
    Model->>Helper: shell.write(sessionId="ses_xxx", chars="", yieldMs=10000, cursor=64)
    Helper-->>Model: 返回增量日志与新 nextCursor
    Model->>Helper: shell.write(sessionId="ses_xxx", signal="terminate")
    Helper-->>Model: 终止进程组并返回最终状态

    Note over Model,Helper: 场景 C：交互式 REPL / TUI
    Model->>Helper: shell.exec(command="python3", args=["-i"], yieldMs=2000)
    Helper-->>Model: {status: "running", sessionId: "ses_yyy", output: "Python 3...\n>>> "}
    Model->>Helper: shell.write(sessionId="ses_yyy", chars="1 + 41\r", yieldMs=500)
    Helper-->>Model: {status: "running", sessionId: "ses_yyy", output: "1 + 41\n42\n>>> "}
    Model->>Helper: shell.write(sessionId="ses_yyy", chars="\u0003")
    Helper-->>Model: 投递 Ctrl-C (SIGINT)
```

## 3. Helper 架构、PTY 生命周期与输出模型

### 3.1 进程职责划分

- **`src/bridge_mcp.py`（无状态转发层）**：仅负责 MCP JSON-RPC 协议、工具 schema 暴露与转发至本地 Unix Socket，**不持有任何会话状态**。
  - **并发约束**：现有 `EXECUTOR = ThreadPoolExecutor(max_workers=8)` 在多会话并行轮询时易被占满，应提升并发上限（与 helper 连接池对齐，例如 32）并为终止/控制及 `system.info` 保留不被长等待饿死的通道；单次 socket 超时应随 `yieldMs` 动态计算（例如 `yieldMs / 1000 + 10s`），不再统一使用 930s。
  - MCP 进程退出或重启**不应杀死** helper 中正在运行的终端会话。
- **`src/bridge_helper.py`（常驻执行守护层）**：引入 `TerminalManager` 持有全局 session 注册表、PTY master fd、子进程句柄、输出缓冲与日志文件。
  - Helper 重启后既有会话丢失属于首版可接受行为（不引入 tmux 持久化）。
- **`src/registrar.py` 与 `src/cli.py` 协同**：
  - `registrar.py` 需同步将 `shell.exec` 与 `shell.write` 纳入 `ZSUPPORTEDOPERATIONSDATA` 与 `readonly_auto_allow` 一致性检查；
  - `cli.py` 在刷新 TCC 或重启 helper 前检查 `activeExecs` 的逻辑需区分“短时前台调用”与“长期后台会话”，增加超时/提示策略，避免被后台终端无限卡住。

### 3.2 macOS PTY 创建、进程组与生命周期约束

1. **控制终端与进程组（协议不变量）**：
   - 每个会话必须在独立 session 与独立进程组中运行，并正确绑定控制终端（`setsid()` + `ioctl(slave_fd, TIOCSCTTY, 0)`），同时在 `exec` 前设置初始窗口尺寸（`TIOCSWINSZ`）。
   - **规避多线程 `fork()` 死锁**：`bridge_helper.py` 为多线程进程，在 macOS 上直接于多线程 Python 进程内调用 `pty.fork()` 或复杂的 `subprocess.Popen(..., preexec_fn=...)` 存在锁继承死锁风险。应通过极简单线程 launcher shim（如独立小型 C/Swift 辅助命令或最小化单线程启动器）完成 `setsid` → `TIOCSCTTY` → `TIOCSWINSZ` → `dup2(slave, 0/1/2)` → 关闭无关 fd → `execvp`。
   - **fd 生命周期**：父进程在子进程 spawn 返回后（无论成功与否）必须立即关闭 `slave_fd`，否则子进程退出后 `master_fd` 永不 EOF。读循环将 macOS 上 `read(master_fd)` 抛出的 `EIO` 视为正常 EOF。
2. **I/O 排空与写入并发**：
   - 每个活跃会话必须持续排空 `master_fd`，防止子进程因内核 TTY 缓冲满而阻塞死锁；
   - 写入 `master_fd` 时必须加会话写锁并循环处理 partial write（短写）；
   - 等待新输出的调用通过条件变量/事件唤醒，**不得占住读循环**。实现上可采用“每会话独立读线程 + 条件变量”或“单线程 `selectors`/`kqueue` 事件循环”，只要满足上述并发与排空约束即可。
3. **退出排空与残余进程组清理**：
   - 以直接子进程退出为会话结束判定基准；
   - 直接子进程退出后，先给予短暂宽限（初版建议 `150–250ms`）让读循环排空内核 TTY 残留的最后输出，再对整个进程组（`-pgid`）发送 `SIGTERM` → 短暂宽限（如 `300ms`）→ 若仍存活发送 `SIGKILL`，随后关闭 `master_fd`，防止后台孙进程持有 slave fd 导致永不 EOF 或端口泄漏。
4. **资源上限、回收与异常恢复**：
   - `sessionId` 使用不可预测的随机标识（如 `ses_` + 高熵十六进制串）；
   - 限制全局最大并发会话数（初版建议 `32`），超限时明确报错且不影响现有会话；
   - 已退出会话在内存中保留短 TTL（初版建议 5–10 分钟）供模型读取最终输出与退出码，到期后释放内存缓冲并仅保留落盘日志至保留期结束；
   - Helper 收到 `SIGTERM`/`SIGINT` 优雅退出时，遍历 `TerminalManager` 清理全部活跃进程组（`SIGTERM` → 宽限 → `SIGKILL`）；
   - 使用未知、已回收或 helper 重启前的旧 `sessionId` 调用 `shell.write` 时，返回明确的 `errorCode: "SESSION_NOT_FOUND"`；
   - `system.info` 返回脱敏后的活跃会话摘要（`sessionId`、脱敏命令、`status`、`elapsedMs`、`idleMs`、`pid`），便于对话上下文压缩后找回既有会话。
5. **全量更新的停止与启动接管**：
   - 正常更新先停止旧实例：helper 停止接收新调用，按会话逐组 `SIGTERM` → 宽限 → `SIGKILL`，再退出自身；调用方等待进程真正消失，不能只发一次信号就替换文件。单靠杀 helper 不保证终端进程组一并消失，因为每个会话在独立 session/进程组中。
   - 为了覆盖 helper 崩溃或停机超时，helper 在用户私有状态目录原子记录当前实例的 `pid + 进程启动时间` 和各会话的 `sessionId + leaderPid + pgid + leaderStartTime`，启动子进程时同时注入仅用于清理归属判断的 bridge 实例/会话标记（不属于用户工具 API），成功回收的条目及时删除。启动时先取得独占单实例锁，再只清理仍在运行、身份与旧记录匹配的实例/进程组；PID 可能复用，不能按 PID 直接盲杀，也不能用宽泛的 `pkill` 按脚本名误杀其他进程。
   - 新实例只有在旧 helper 已消失、旧会话已清理、监听 socket 由自己独占绑定后，才开始接单。两个正常实例不得互相抢占；启动清理属于更新/崩溃恢复路径。更新流程同时刷新 schema 并重启 Gemini/MCP；helper 校验客户端协议版本，旧 MCP 必须明确报版本不一致或连接关闭，不能把旧请求交给新实例解释。
   - 上述保证覆盖 bridge 创建并记录的终端会话及其进程组。程序若主动脱离进程组并清除继承的会话标记（如独立 daemon/LaunchAgent），或本身处于外部服务管理器下，不属于 bridge 可无条件追杀的集合；文档与停止操作不得宣称能清理任意本机进程。

### 3.3 输出模型、Cursor 与存储配额

区分**协议不变量**与**初版建议值**：

| 维度 | 协议不变量（必须保证） | 初版建议值（可调参数） |
|---|---|---|
| 流合并 | PTY 下 stdout/stderr 自然合并，明确标注为 combined output，不承诺分离 | — |
| 视图选择 | 普通 CLI 返回可读文本增量；进入 alternate-screen（如 `\x1b[?1049h`/`\x1b[?47h`/`\x1b[?1047h`）返回渲染后的屏幕快照与光标位置；**不无条件双份完整返回** | 默认 `120 × 36` 终端尺寸 |
| 流解码 | 每会话独立维护流式 UTF-8 增量解码器与 ANSI/VT 状态机，禁止在任意字节边界硬切导致乱码或残缺转义码 | 可评估 `pyte` 或轻量流式状态机，不绑定未经验证的单一库 |
| Cursor 语义 | `cursor` 为原始字节流的单调递增绝对偏移；响应返回本次 `cursor` 与 `nextCursor`，`nextCursor` 只推进到本次实际交付内容的边界，因上限截断的剩余内容从 `nextCursor` 继续读取；当请求 `cursor` 早于当前 ring 起点时，**必须明确返回 `droppedBytes` 与日志路径，严禁静默跳号** | — |
| 响应内联上限 | 每次响应受 `maxOutputChars` 限制，截断时明确标注 `truncated: true` 并附 `logFile` | 默认 `16000–24000` 字符，上限 `64000` 字符 |
| 内存与日志配额 | 会话内存保留有界 ring；完整原始日志写入用户私有目录（目录 `0700`、文件 `0600`，防 `/tmp` symlink 劫持），并同时受单会话上限、总目录配额与 TTL 约束 | ring `1 MiB`；单会话日志 `16 MiB`；总目录配额 `256 MiB`；保留 `24h` |
| 轮询唤醒 | `shell.write` 空 `chars` 等待时，有新输出到达后经短聚包窗口返回，避免逐字节高频空转；无新输出则等满 `yieldMs`。`shell.exec` 默认等到进程退出或 `yieldMs` 到期，达到输出上限时可提前返回 | 聚包窗口 `150–250ms` |

## 4. URL 编码传输与终端输入安全

### 4.1 格式与编码职责

- **编码格式（零特例 `^` 转义）**：`encodedUrls` 为按次生效的映射表，对整条 URL 统一做 4 条局部字符替换：`^` → `^^`、`:` → `^c`、`/` → `^s`、`.` → `^d`（例如 `https^c^s^sapi^dexample^dcom^sv1`），无需前缀或版本号。单次最多 `128` 项，每 URL 解码后上限 `16 KiB`（编码后上限 `32768` 字符），仅允许 `http` / `https` 且禁止空白与控制字符；解码器严格拒绝残留的未转义 `:` / `/` / `.`、末尾孤立 `^` 或未知 `^x` 转义。映射仅在当次调用内存中有效，**不写入会话状态，不落盘，不记日志**。
- **编码职责红线（必须写入运行期指令）**：
  - 纯字符替换零算术，无远端 VM 也能由模型直接稳定写出，**不得**将明文 URL 放进工具参数，也无需调用额外工具做编码；
  - 此规则写入 `src/config.py` 的 `MCP_SERVER_INSTRUCTIONS` 与 `encodedUrls` 的 schema description，工具主体描述仅保留简洁引用，避免膨胀。

### 4.2 解码、命名空间与 Shell Quoting

- **覆盖范围**：`shell.exec` 在 spawn 前本地解码并展开 `args`、`stdin`、`env` 值（以及使用 shell 命令字符串时的命令文本）；`shell.write` 在写入 PTY 前解码并展开本次 `chars`。
- **命名空间与 fail-fast**：
  - 占位符正则仅锁定明确的 `GSB_URL` 命名空间（大小写不敏感匹配 `{{GSB_URL.<id>}}` 与可选 quoted 变体 `{{GSB_URL_SH.<id>}}`），不误伤 Jinja、Go template、GitHub Actions 等普通 `{{...}}` 语法；
  - 无论本次调用是否传入 `encodedUrls`，只要输入中出现未在本次 `encodedUrls` 定义的 `GSB_URL` 占位符，必须在 spawn/write 之前 **fail-fast 返回错误**，严禁将字面量占位符静默透传给 shell 执行。
- **Shell 词与纯数据的 quoting 区分**：
  - `args`（直接 argv 执行，不经过 shell）、`env` 值与纯 `stdin` 属于数据通道，直接做 raw 替换，**无需 shell quoting**；
  - 若 URL 需进入 shell 源码字符串（例如 `/bin/zsh -lc "..."`），URL 中的 `&`、`?`、`$`、`;`、引号等字符会被 shell 再解释。**禁止**对普通 `{{GSB_URL.<id>}}` 隐式自动套引号（会与模型手写的单/双引号冲突）。推荐按优先级使用以下路径：
    1. **首选**：通过 `args`（直接 argv）或 `env`（如 `env: {"GSB_TARGET_URL": "{{GSB_URL.u1}}"}`，推荐使用 `GSB_*` 前缀避免与宿主环境变量撞名，脚本内用 `"$GSB_TARGET_URL"`）传递；
    2. **次选（内联 shell 词）**：提供独立的 shell-safe 占位符 `{{GSB_URL_SH.<id>}}`，由 helper 做 POSIX 单引号安全转义，并明确约定调用方不得再套外层引号。
- **日志与回显边界**：helper 元数据日志与常规 `exec` 日志只记录解码前的占位符，不记录解码后的 URL；但在交互式 shell 中经 `shell.write` 键入的内容会由终端自然回显，因此交互会话的 PTY 缓冲与私有日志可能包含明文 URL，文档与契约**不承诺**终端输出绝不出现 URL。

### 4.3 长 URL 上限与 TTY 输入限制

- 单个 URL 解码后上限为 `16 KiB`（16384 字节），`^` 转义在常规 URL 上近似零膨胀，最坏情况下编码上限为 `32768` 字符。
- macOS 内核 canonical-mode TTY 行输入队列（`MAX_CANON`）通常仅 `1024` 字节。**超长 URL 不应经 `shell.write` 敲入 canonical-mode 交互终端**，应通过 `shell.exec` 的 `args` 或 `env` 一次性注入。

## 5. 全量更新前提下的迁移与功能回归

### 5.1 更新边界与现有工作流

现有仓库的 `shell.exec` 已承担 `command + args` 直接执行、`stdin`、`returnFiles`、二进制 stdout 检测与 `/tmp/gemini-shell-bridge-<uid>/media/` 暂存工作流。本项目按**全量更新**发布：工具 schema、MCP server、helper 与 approver 随同一个版本整体替换并重启，不要求新版本兼容旧版 API、旧返回结构或旧 `sessionId`。

- 可以随版本直接调整模型侧工具 schema 和结果结构，不在产品里保留新旧两套并行入口或兼容模式开关；
- 继续需要的输入参数（如 `command`、`args`、`stdin`、`returnFiles`）应当保留功能或明确替代方案；这是功能回归要求，不是跨版本兼容承诺；
- 更新会终止活跃终端会话并由 helper 清理进程组。新版本收到旧 `sessionId` 时返回 `SESSION_NOT_FOUND` 即可，不要求恢复会话；
- 全量更新必须同时刷新 Gemini 的工具定义并重启相关进程。只替换磁盘文件而继续运行旧 helper/MCP，或让 Gemini App 继续使用缓存的旧 schema，属于版本不一致故障；更新流程应校验实际运行进程与版本。

在切换为默认 PTY 执行前，仍须实测并解决以下功能回归点：

1. **Pager 阻塞**：默认注入 `PAGER=cat`、`GIT_PAGER=cat`、`MANPAGER=cat`、`TERM=xterm-256color`，防止 `git log`/`man` 等 CLI 检测到 TTY 后自动进入 `less`；
2. **二进制 stdout 与 MIME 附件**：验证 `returnFiles` 暂存与需要输出原始二进制流命令的处理方式；若终端模式不再承诺二进制 stdout，应同步更新工具说明；
3. **大输出落盘**：超过内联上限的输出继续落盘至私有目录并返回可读路径；
4. **注册刷新**：工具 schema 更新后需通过 `registrar.py` 刷新 Gemini SwiftData store，并确认重启后的 Gemini、MCP 与 helper 都来自同一新版本。

### 5.2 非首版范围（后续演进）

以下能力明确**不纳入首版交付**，避免首版过度设计：

- 基于 tmux 或独立代理守护进程的跨 helper 重启会话恢复；
- 依赖 MCP 服务端通知（notifications）的自动完成唤醒机制；
- 多 Gemini 窗口之间的细粒度 ACL / 所有权鉴权（首版依赖高熵随机 `sessionId`）；
- 完整 xterm 高级协议（Kitty/iTerm2 图像协议、OSC 52 剪贴板、鼠标事件上报）；
- 面向宿主 UI 的进度条/流式渲染扩展。

## 6. 验收清单

实现完成后必须通过以下端到端真实终端验收：

1. **短命令正常与非零退出**：执行正常命令与非零退出命令（如 `false`），验证在 `yieldMs` 内立即返回 `status: "exited"`、准确 `exitCode`、尾输出不丢失。
2. **超时 `yieldMs` 异步轮询**：执行 `sleep 30`（`yieldMs: 5000`），验证返回 `running` + `sessionId`；随后多次调用 `shell.write(sessionId, chars="")` 等待至退出，验证输出不重复、不遗漏。
3. **交互式 REPL**：启动 `python3 -i`，通过 `shell.write` 发送表达式与 `\r`，验证收到提示符与计算结果，再正常退出。
4. **全屏 TUI 与 `resize`**：启动全屏 TUI（如 `vim` 或 curses 测试程序），验证进入 alternate-screen 后返回清晰渲染屏幕而非原始控制码碎片；通过 `resize` 调整尺寸并验证应用收到 `SIGWINCH` 后重绘。
5. **Ctrl-C 信号投递**：启动捕获 `SIGINT` 的前台进程，写入 `\u0003`，验证信号真正投递至前台进程组并触发处理逻辑（证明 `TIOCSCTTY` 生效）。
6. **后台 dev server 与清理**：前台启动 HTTP 服务并靠 `yieldMs` 留后台，验证可读取监听日志并保持服务可用，随后终止会话并确认端口释放、进程组无残留。
7. **URL 特殊字符与安全占位符**：使用含 `&`、`?`、`#`、`;`、`$(...)`、`'` 等特殊字符的测试 URL，分别验证通过 `args`、`env` 与 shell-safe 占位符传递时不被 shell 错误拆分或命令替换，且 `helper.log` 不出现明文 URL。
8. **超长 URL 与异常拦截**：构造接近 `16 KiB` 的合法测试 URL 经 `args` 与 `env` 完整无截断传递；验证超过 `16 KiB` 或包含未知 `{{GSB_URL.<missing>}}` 时在执行前立刻 fail-fast 报错。
9. **大输出内存与磁盘上限**：运行持续高频输出（如 `yes`），验证单会话内存 ring、单会话日志与总目录配额严格受限不 OOM/不写爆磁盘，且旧 `cursor` 读取时准确返回 `droppedBytes` 与 `logFile`。
10. **多会话并发与紧急终止**：同时运行多个长等待与高输出会话，验证在并发 `shell.write` 空轮询期间，对目标会话的终止操作仍能快速响应，且超过最大会话数时明确报错不影响既有会话。
11. **Helper 重启与旧 `sessionId`**：重启 helper，验证退出前全部活跃进程组已被清理无孤儿进程；重启后拿旧 `sessionId` 调用返回明确的 `SESSION_NOT_FOUND`。
12. **既有能力回归**：回归验证 `command + args` 直接执行、`stdin`、`returnFiles` 图片/PDF 暂存与 `system.info` 均无破坏性退化。

## 7. 待实机验证（未决边界）

以下边界**尚不能从当前代码证实**，实现与联调阶段必须通过实机测试确认，不得提前假设结论：

1. **`REMOTE_TOOL_TIMEOUT` 的精确阈值与触发成因**：需实机测量不同 `yieldMs`（如 `15s`、`20s`、`30s`，含安全模式人工审批耗时）以及不同网络/域名场景下的宿主超时表现，以最终定标 `yieldMs` 硬上限。
2. **安全模式下工具标注的实际自动审批行为**：需验证 `shell.exec`、`shell.write` 与 `system.info` 在 safe-mode 下各自的审批弹窗行为，以及 `shell.write` 空轮询在安全模式下的实际交互体验。
3. **Gemini 宿主对超长工具参数与 MCP 服务端通知的支持**：需实测单次工具调用携带接近 `21.8 KiB` token（或多个长 URL）时的宿主参数长度上限，以及宿主是否支持 MCP 服务端异步通知。
4. **PTY launcher shim 的 macOS TCC 权限继承**：需在真实 macOS 环境下验证经独立单线程 launcher 启动的终端子进程，是否正常继承 `GeminiShellBridge.app` 的辅助功能与完全磁盘访问（Full Disk Access）权限且不触发额外授权弹窗。
