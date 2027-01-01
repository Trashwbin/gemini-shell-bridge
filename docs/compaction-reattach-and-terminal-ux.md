# 防上下文压缩 MCP 自动重挂载与终端体验优化技术文档

> **适用分支 / PR**：`feat/compaction-reattach`（PR #13 历史设计基线；在后续 PR #14/#15 与 `v2.1.0` 中已演进为统一的 `HookEventBus` + `SafeTurnDispatcher` + `gsb-hook`，`gsb-reattach` / `reattach.json` / `last_mcp_call.json` 已废除，详见 `docs/hooks-architecture.md`）  
> **核心组件**：`app/Sources/CompactionReattachManager.swift`（历史）、`app/Sources/ApproverEngine.swift`、`src/bridge_helper.py`、`src/terminal_manager.py`、`src/terminal_vt.py`、`src/mcp_core.py`、`skills/gsb/SKILL.md`、`tests/test_compaction_reattach.py`（历史）

---

## 1. 背景与问题定义

在 Gemini Mac App 的长对话与多步工程任务中，当上下文窗口逼近上限并触发 **自动压缩（Context Compaction）** 后，会话会以摘要形态重建。此时存在两类显著影响端到端可靠性的体验问题：

1. **压缩后本地 MCP 扩展掉线（Compaction MCP Detach）**
   - 自动压缩重建会话后，原先挂载的本地扩展（`@Gemini Shell Bridge` 等）可能未自动重新挂载，导致后续模型无法直接调用 `shell.exec` / `shell.write` / `system.info`。
   - 此时模型唯一仍可用的本地通道是内置沙盒工具 `client:run_command`（可访问 `/tmp` 与已授权目录，但受 Seatbelt 沙盒限制且不具备完整的宿主机 CLI / TUI / 网络能力）。
2. **终端长命令轮询与输出噪音**
   - 传统轮询模式下，短 `yieldMs` 会产生大量空转；长 `yieldMs`（如 `>= 15000ms`）在部分客户端链路中可能触发 `REMOTE_TOOL_TIMEOUT`。
   - 进度条、重复刷屏日志和交互式分页器（`less` / `git pager` / `gh pager`）容易撑爆上下文，反而加速触发自动压缩。

### 1.1 实测根因定位

在真机排查中，单纯在当前轮次尚未结束时通过 UI 自动发送 `@Gemini Shell Bridge` 会稳定复现挂载失败，核心根因有两点：

1. **Mid-turn Steer 陷阱（Gemini Mac App 诊断日志实证）**
   - 当会话仍处于生成中（in-flight）时，直接往输入框注入 `@mention` 并发送，会被客户端路由为 mid-turn steer：
     `RobinProcessQueryRequestBuilder.swift makeClientGenerateTemplate(for:context:):706`: `Sending a Remy query steer of the in-flight turn`。
   - mid-turn steer **无法**为当前会话挂载此前未挂载的 MCP 扩展，界面会直接返回 `"Gemini Shell Bridge 扩展未成功挂载至当前会话。"`。
   - **解法**：检测会话处于 generating 状态时，**绝不抢发**，而是先向调用方返回 `queued (waiting_for_turn_idle)` 让当前回合立即收尾，等待会话回到空闲状态并额外静置 `350ms`（`turnIdleSettleUsec = 350_000`）后，再以 **fresh turn** 发起重挂载消息。实测该方案在新开未挂载会话与真实上下文压缩场景下均可一次挂载成功。
2. **轮询饥饿（Polling Starvation）**
   - 早期若把重连请求挂在 `ApproverEngine` 的常规 AX 扫描周期中，受 `_isScanningAx` 锁与后台扫描任务拖累，触发延迟可能高达十余秒，导致 `gsb-reattach --wait 8` 超时返回 `timeout_unconsumed`。
   - **解法**：在 `ApproverEngine` 中为重连链路分配独立高优先级串行队列与 `0.5s` 专用定时器，完全解耦常规 AX 审批扫描。

---

## 2. 总体架构与端到端时序

整体采用 **“最小救生艇触发 + 独立定时器消费 + 空闲新回合注入 + 四态回执闭环”** 架构：

```
Gemini (压缩后 MCP 掉线)
  │
  │ 1. 通过内置沙盒执行救生艇命令
  │    /tmp/gemini-shell-bridge-<uid>/gsb-reattach [--wait 8] [conv_id]
  ▼
gsb-reattach (POSIX sh, 0700)
  │ 2. 校验 conv_id / 私有目录属主 / 防符号链接
  │ 3. noclobber 写临时文件并原子 rename 为
  │    /tmp/gemini-shell-bridge-<uid>/reattach.json
  │ 4. 轮询等待对应 req_id 的回执文件
  ▼
ApproverEngine (reattachQueue + 0.5s reattachTimer, leeway 50ms)
  │ 5. 仅在 !isStopped && hasPendingWork() && isExecutableIdentityValid() 时唤醒
  │ 6. 交由 CompactionReattachManager 处理
  ▼
CompactionReattachManager
  ├─ 若当前会话正在生成 (Stop 按钮可见 或 侧边栏 Working)
  │    ├─ 立即写回执 status="queued", reason="waiting_for_turn_idle" (one-shot)
  │    ├─ 回滚熔断器计数，进入 deferredByConv 等待队列
  │    └─ 0.5s(前台只读预检) / 2.5s(后台) 退避重试，直到回合结束
  │
  ├─ 回合空闲后：前台在无锁预检阶段先执行 350ms settle，再获取 UiAutomationLock（折叠侧边栏/后台路径在锁内补做 350ms settle）
  │    ├─ 确认无用户正在输入(>=3s 空闲)、无 IME 组字、无待发送附件
  │    ├─ 路由到目标会话（当前激活 / 折叠侧边栏且当前选中 / 后台切换）
  │    └─ 注入 "Continue previous task (MCP re-attached). @Gemini Shell Bridge ..." 并发送
  │
  └─ 若发送失败 / 无法自动发送 / queued 后终态失败
       ├─ 写回执 status="manual" 或 "failed"
       └─ 触发 fallback 预填/追加 + 状态栏 Attention 提醒（TTL 30m）
```

---

## 3. 核心模块详细设计

### 3.1 救生艇触发器：`gsb-reattach`（`src/bridge_helper.py`）

`gsb-reattach` 随运行时部署至 `/tmp/gemini-shell-bridge-<uid>/gsb-reattach`，权限为 `0700`，具备自愈能力（若文件被删、被替换为符号链接或权限放宽，运行时会自动重建并恢复 `0700`）。

1. **会话 ID 提取与严格校验**
   - 提取优先级：CLI 显式参数 > `GEMINI_WORKSPACE_DIR` 路径中的 `c_<id>`（两者均缺失时直接拒绝猜测并退出码 `1`，不回退 `CWD`）。
   - 使用 POSIX `case` 模式 `c_|c_*[!A-Za-z0-9_-]*` 进行字符集白名单校验，封堵换行符注入与路径穿越绕过。
2. **目录与文件安全加固**
   - 执行前强校验私有根目录 `[ ! -d "$ROOT" ] || [ -L "$ROOT" ] || [ ! -O "$ROOT" ]`，拒绝符号链接与非当前 UID 属主目录。
   - 写入请求时开启 `set -C`（noclobber），写入临时文件后通过原子 `mv` 落地为 `reattach.json`，并配置 `trap '/bin/rm -f ...'` 确保异常退出不留脏文件。
3. **回执等待与退出码契约**
   - `--wait` 参数支持自定义并做上限钳制（默认 `8s`）。
   - 四态回执语义与进程退出码：
     - `queued`（`waiting_for_turn_idle`）：退出码 `0` —— 调用方应立即结束当前回合，等待 Approver 在空闲后自动开启新回合。
     - `sent`：退出码 `0` —— 已成功发送重挂载消息。
     - `manual`：退出码 `0` —— 已降级为输入框预填/人工接管提示。
     - `failed` / `timeout_unconsumed`：退出码 `1` —— 触发失败或超时未被消费。

### 3.2 独立高频调度：`ApproverEngine.swift`

- **专用队列与定时器**：
  - `reattachQueue = DispatchQueue(label: "com.gemini-shell-bridge.reattach", qos: .userInitiated)`
  - `reattachTimer: DispatchSourceTimer`，周期 `0.5s`，leeway `50ms`。
  - 与常规审批扫描（`_isScanningAx`）及后台清理（`bgSweepQueue`）完全隔离，消除审批扫描阻塞重连消费的问题。
- **零开销空转门控**：
  - `reattachTickOnQueue()` 仅在 `!isStopped`、`hasPendingWork()`（内存队列 `!deferredByConv.isEmpty` 或 `Darwin.lstat(tmpRoot + "/reattach.json") == 0`）且 `isExecutableIdentityValid()` 同时满足时才执行。
- **即时错误回执**：
  - 调用处理逻辑时传入 `AXIsProcessTrusted() ? findGeminiPIDs() : []`。即使未授辅助功能权限或 Gemini 窗口未打开，也能立即落盘 `ax_untrusted` 或 `no_gemini_window` 回执，避免客户端白等 `8s` 超时。
- **Attention 状态自动清理**：
  - 在 `ApproverEngine.fallbackTickOnWorkQueue()` 的 `2s` 周期中调用 `pruneStaleAttentionIfNeeded()`，定时回收过期提醒状态。

### 3.3 重连核心状态机：`CompactionReattachManager.swift`

#### 3.3.1 常量与阈值一览

| 参数 / 常量 | 值 | 设计目的 |
| --- | --- | --- |
| `localBridgeMcpName` | `"Gemini Shell Bridge"` | 必选挂载的本地主桥接扩展名 |
| `maxRequestBytes` | `16 * 1024` (16 KB) | 防止异常大文件消耗内存 |
| `maxRequestAgeSeconds` | `90.0s` | 丢弃过期陈旧请求，避免延迟误发 |
| `rapidTriggerWindowSeconds` | `30.0s` | 短时间高频重触发判定窗口 |
| `rapidCooldownSeconds` | `180.0s` | 高频触发熔断冷却时间（3 分钟） |
| `unrecoveredLimit` | `2` | 连续未恢复失败阈值 |
| `unrecoveredCooldownSeconds` | `300.0s` | 连续未恢复熔断冷却时间（5 分钟） |
| `activeTypingGraceSeconds` | `3.0s` | 用户最近输入保护窗口，避免抢焦打断 |
| `deferredLogThrottleSeconds` | `15.0s` | 延迟等待日志节流间隔 |
| `maxDeferredRequests` | `8` | 延迟队列最大容量上限 |
| `retryBackoffSeconds` | `1.5s` | 通用可重试错误退避时间 |
| `turnInFlightRetryBackoffSeconds` | `0.5s` | 前台只读预检发现生成中时的快速轮询退避 |
| `backgroundTurnInFlightRetryBackoffSeconds` | `2.5s` | 后台/加锁路径发现生成中时的退避 |
| `turnIdleSettleUsec` | `350_000` (350ms) | 回合结束后的 UI 稳定等待时间，防止竞态落入 steer |
| `fallbackStateTtlSeconds` | `86400.0s` (24h) | 降级预填状态过期时间 |
| `reattachAttentionTtlSeconds` | `1800.0s` (30m) | 状态栏 Attention 提醒过期时间 |

#### 3.3.2 并发与锁序约束

严格执行单向锁序，杜绝多队列死锁：

```
UiAutomationLock  ──▶  fallbackLock  ──▶  CompactionReattachManager.lock
```

同时，在进入重型 UI 自动化锁（`UiAutomationLock`）之前，前台会话先做 **无锁只读预检**：如果检测到当前会话仍在生成中，直接走 `deferForTurnInFlight(...)` 并以 `0.5s` 退避等待，既不触发任何遮罩层闪烁，也不阻塞其他 UI 自动化操作。

#### 3.3.3 生成中检测（Idle Detection）

为准确判断是否处于 in-flight，结合双信号且严禁滚动侧边栏：

1. **停止按钮检测（`findStopButton(in:composer:)` / `isStopButtonElement(_:)`）**
   - 优先在 `AgentDispatcher.composerContainer(for: comp)` 范围内查找。
   - 要求控件满足：`kAXButtonRole`、`axEnabled == true`，排除 `tab_stop_` 前缀并匹配 `id.contains("stop")`，或标题/描述匹配多语言停止文案（`停止`、`停止回答`、`停止生成`、`停止回應`、`停止產生`、`stop`、`stop generating`、`stop response`）。
2. **侧边栏状态检测（`isConversationGenerating(convId:in:isActive:composer:)`）**
   - 结合 `isWorkingSidebarLabel` 判断后台会话是否仍在运行，全程不滚动侧边栏，避免干扰用户视角。

#### 3.3.4 会话路由与折叠侧边栏兼容

支持三类窗口形态并复用核心发送逻辑 `executeActiveConversationReattach(...)`：

- **Case 1（当前激活会话匹配）**：直接在前台执行只读预检与空闲发送。
- **Case 2（侧边栏折叠但目标行当前选中）**：通过 `AXSupport.isConversationRowSelected(convBtn)` 确认目标即当前会话后，复用 `executeActiveConversationReattach(...)`，无需强制展开侧边栏。
- **Case 3（后台会话）**：在确认安全后切换至目标会话，执行发送并在必要时按后台退避（`2.5s`）重试。

#### 3.3.5 输入保护与降级接管（Fallback Prefill & Attention）

- **零破坏输入保护**：发送前检查用户是否在 `3.0s` 内有键入动作、是否存在 IME 组字状态（`hasActiveMarkedText`）、输入框是否已有草稿或待发送附件。
- **优雅降级（`applyFallbackPrefillDetailed(...)`）**：
  - 若输入框为空，仅预填 `@MCP` 提及后缀（如 `" @Gemini Shell Bridge ..."`，不预填整段 `Continue previous task...` 提示词）并把光标置于 `0`；
  - 若输入框非空但已空闲 `>= 3s` 且无 IME 组字，在末尾追加 `@MCP` 提及后缀并保留原光标位置。
- **Queued 后终态失败补救（`notifyQueuedTerminalFailure(...)`）**：
  - 一旦此前已经向 `gsb-reattach` 返回过 `ackedQueued == true`（调用方已退出当前回合），后续在异步等待阶段若遇到任何终态失败，必须同时调用 `markPendingFallbackPrefill` 与 `upsertReattachAttention`，确保用户能在界面上看到明确接管提示，不发生“静默丢单”。

#### 3.3.6 基于结果自愈的熔断器（Result-Based Circuit Breaker）

- 不设僵化的“每会话总次数上限”，因为超长任务可能经历多次合法压缩。
- 采用两道动态熔断：
  1. `30s` 内连续触发 -> 冷却 `180s`；
  2. 连续 `2` 次尝试后仍未观测到真实 MCP 恢复 -> 冷却 `300s`。
- **恢复信号判定**：只要 `last_mcp_call.json` 的时间戳大于 `state.lastAttemptAt`（由 `shell.exec` 或 `shell.write` 成功调用写入），即视为已恢复，立即清空未恢复计数。
- **Deferred 回滚**：因 `waiting_for_turn_idle` 进入延迟队列时，回滚本次熔断器计数，防止正常的空闲等待误触熔断。

#### 3.3.7 底层文件 I/O 安全加固

- `resolveTmpRoot()`：规范化临时根目录并去除尾部 `/`。
- `verifyPrivateDirectory(_:)`：校验 `S_IFDIR`、`st_uid == getuid()`、`(st.st_mode & 0o077) == 0`。
- `readOwnedRegularFile(_:maxBytes:)`：使用 `O_RDONLY | O_NOFOLLOW | O_CLOEXEC`，防符号链接替换与 FD 泄漏。
- `writeReattachResult(...)`：使用 `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`（模式 `0o600`）写临时回执后原子 `rename`，并自动清理超过 `120s` 的历史回执文件。

---

## 4. 终端体验与上下文卫生优化

为从源头减少上下文膨胀并提升长命令交互效率，PR #13 同步落地了三项终端层优化：

1. **`shell.write(waitForExit=true)` 退出唤醒长轮询**
   - 默认 `yieldMs=15000`（上限 `55000ms`，与 `skills/gsb/SKILL.md` 及 `src/config.py` / `src/terminal_manager.py` 对齐），基于事件唤醒等待，进程退出即刻返回，同时匹配客户端 ~20s 调用超时并大幅减少“sleep + poll”工具调用轮次。
   - 遇到超长构建或远程链路时，按需多次调用或将单次 `yieldMs` 显式调小即可，避免触发 `REMOTE_TOOL_TIMEOUT`。
2. **VT 输出卫生与防爆上下文**
   - **重复行折叠**：自动合并进度条、spinner 或高频重复刷屏输出。
   - **20% / 80% 头尾截断 + `logFile` 落盘**：超长输出保留前 20% 上下文线索与后 80% 最新错误/结果，完整日志落盘并通过 `logFile` 返回路径供按需精准读取。
3. **非交互默认环境变量**
   - 终端会话默认注入 `PAGER=cat`、`GIT_PAGER=cat`、`GH_PAGER=cat`、`GIT_TERMINAL_PROMPT=0`、`GIT_EDITOR=false`、`PIP_NO_INPUT=1`、`HOMEBREW_NO_AUTO_UPDATE=1`，避免命令在无人工干预的后台会话中因分页器或交互提示挂起。

---

## 5. Host Skill 同步与安全扫描约束

- 仓库内置 `skills/gsb/SKILL.md`，随应用打包至 `Resources/runtime/skills/`，并在 App 的 **General Tab** 提供一键同步终端 Skill 的 UI 入口。
- **Skill 平台安全扫描约束（实测踩坑记录）**：
  - 在通过 `skills:update_skill` 同步或更新用户 Skill 时，平台安全扫描器会对触发 `ZIP_NOT_CLEAN` 的模式进行拦截：
    1. **禁止出现 Shell 命令替换语法**（例如 `$(id -u)`），文档中需统一写为占位符 `<uid>`。
    2. **避免在 Skill 正文中堆砌高敏感系统术语**（如 `Keychain`、`TCC`、`Accessibility`、`launchctl`、`codesigning`、`sandbox`、`app/build.sh`），保持操作指令中性、聚焦工作流本身。

---

## 6. 验证与测试矩阵

1. **自动化单元测试（165 / 165 全部通过）**
   - 其中 `tests/test_compaction_reattach.py` 覆盖 **15 / 15** 核心场景：
     - `gsb-reattach` 参数与环境变量解析、非法 `conv_id`（含换行注入）拦截、权限与符号链接防御；
     - 四态回执解析（`queued` / `sent` / `manual` / `failed`）与超时退出码；
     - `SKILL.md` 内容与格式一致性校验。
2. **真机端到端验证**
   - **冷启动未挂载会话测试**：全新会话直接触发重连 -> 返回 `queued (waiting_for_turn_idle)` -> 回合结束后自动发送新回合 `@Gemini Shell Bridge ...` -> 一次挂载成功并完成 `system.info` 验证。
   - **真实上下文压缩自愈测试**：在长对话发生真实 Context Compaction 后自动触发重挂载并无缝续跑后续任务。
   - **打包签名与常驻进程校验**：使用 `Bridge Local Developer` 证书完成 `app/GeminiShellBridge.app` 构建签名；注意每次重新构建替换磁盘二进制后，`approver` 的 executable-identity 安全检查会主动卸载 AX 观察者，需执行 `launchctl kickstart -k gui/<uid>/com.gemini-shell-bridge.approver` 重启服务，并以 `gsb doctor` 确认全项 `[OK]`。

---

## 7. 演进方向：统一 Conversation Hook / 唤醒总线（Hooks 架构）

防压缩（Compaction Reattach）本质上验证了一套 **“外部事件 -> 本地信号文件 / 协议 -> Approver 专用高频队列 -> 目标会话空闲检测 -> 安全注入新回合唤醒”** 的通用底层引擎。

当前 App 中的 **「MCP 预注册」** Tab 仅覆盖了“新建会话前预填 `@MCP`”这一单一钩子，下一步可将其收敛升级为统一的 **Hooks（会话钩子）** 体系，使防压缩、MCP 预注册、GSB 子任务回传唤醒以及未来扩展的事件唤醒共用同一套发送与保护内核：

| Hook 类型 | 触发时机 | 复用内核能力 | 典型场景 |
| --- | --- | --- | --- |
| **MCP 预注册（子 Tab）** | 新建/首次进入会话 | 输入框安全预填与扩展清单管理 | 开新会话自动带入常用 `@MCP` |
| **防压缩重连（Compaction Hook）** | 压缩后 MCP 掉线触发 `gsb-reattach` | `0.5s` 队列 + Idle 检测 + `350ms` settle + 熔断器 | 长任务压缩后自动自愈续跑 |
| **GSB 父会话唤醒（Agent Callback Hook）** | 子任务写出 `result.md` / `DONE` 或异常退出 | 目标 `conv_id` 路由 + Idle 检测 + Fresh Turn 唤醒 | Gemini 派发 GSB 后台任务后，无需人工轮询，完成后自动唤醒父会话汇总 |
| **外部事件唤醒（Watch / CI Hook）** | 构建完成、测试结束、文件变更或定时触发 | 统一信号目录 + 四态回执 + 熔断/冷却 | 长编译、部署或监控完成自动通知当前会话 |

### 7.1 核心抽象收敛建议

1. **统一 Wakeup / Hook 协议**：将 `reattach.json` 抽象为通用的 `hook_events/`（或带 `kind` 字段的事件信封：`compaction_reattach`、`gsb_task_done`、`custom_wakeup`），共享 `conv_id` 校验、属主/防符号链接检查、四态回执和冷却熔断。
2. **共享安全投递器（Safe Turn Dispatcher）**：把 `CompactionReattachManager` 中已打磨成熟的“无锁只读 Idle 预检 + `350ms` settle + 折叠侧边栏兼容 + 输入/IME 保护 + Fallback Prefill/Attention”抽离为独立发送层，所有 Hook 只需声明 **触发条件**、**目标会话** 与 **唤醒文案模板**。
3. **Gemini 调 GSB 特调闭环**：在 `gsb agent spawn` 时携带父会话标识（或注册 `--on-done` 回调到 Hook 总线）；父会话派发完即可直接结束当前回合等待，无需在 `shell.write` 里死等或让用户手动拉取报告；子任务落盘 `DONE` 后由 Approver 通过 Hook 自动唤醒父会话读取 `result.md` 继续决策。
