# 统一会话钩子与唤醒总线（Hooks Architecture）技术设计文档

> **状态**：底座（PR #14）、统一 `Tab.hooks` 面板与 4 项安全加固（PR #15）、以及发版终审加固均已合入 `v2.1.0`  
> **前置基础**：`docs/compaction-reattach-and-terminal-ux.md`（PR #13 防压缩引擎）、`docs/gsb-agent-design.md`（GSB Subagent 设计）  
> **核心定位**：**专为 Gemini Mac App 补齐会话级 Hook 与安全唤醒能力**。不向 `gsb-agent` 注入 Gemini 专属参数，避免误导 Claude Code、Codex、OpenCode 等其他调用方；并在 `v2.1.0` 中直接替换了 PR #13 内测时期的 `gsb-reattach`、`reattach.json`、`last_mcp_call.json` 与 `CompactionReattachManager.swift`。  
> **涉及模块**：`app/Sources/SafeTurnDispatcher.swift`、`app/Sources/HookEventBus.swift`、`app/Sources/CompactionReattachHook.swift`、`app/Sources/ApproverEngine.swift`、`app/Sources/PreferencesPanel.swift`、`app/Sources/HooksPanel.swift`、`app/Sources/HooksConfigStore.swift`、`src/bridge_helper.py`、`src/config.py`、`skills/gsb/SKILL.md`、`skills/gsb-agent/SKILL.md`

---

## 1. 背景与设计边界

1. **全链路按 `conv_id` 严格隔离**
   - 废除 PR #13 的单文件 `/tmp/.../reattach.json`（多会话并发覆盖）与宿主机全局 `last_mcp_call.json`（跨会话状态污染）。
   - 所有事件队列、熔断器、限流器、回退预填与提醒状态全部按 `conv_id`（`sidebar.conversation.c_<id>`）独立分桶，绝不猜测当前激活窗口。
2. **克制而极简的触发器（只服务 Gemini Mac App）**
   - 其他主流 harness（Claude Code / Codex / OpenCode）自身已有原生后台任务与 hook 能力，不需要这套 UI 投递总线。
   - 因此 `gsb-hook` 只保留最核心的 3 个子命令和最少参数，**自动读取 `GEMINI_WORKSPACE_DIR`**、**唤醒时由 Swift 侧智能自动挂载已启用的预注册 MCP**（含 `@Gemini Shell Bridge`），不在 CLI 上暴露任何内部协议字段。
3. **不污染 `gsb-agent` 通用接口（保持最小可组合触发器）**
   - `gsb-agent` MCP 与 `gsb agent` CLI 面向所有外部 harness，不能为了 Gemini 单一调用方塞入 `parent_conv_id` / `wake_parent` / `wake_group` 等字段，以免误导其他调用方。
   - 同样也不向 `gsb-hook` 添加专用轮询/路径解析参数，而是保持 `gsb-hook` 作为**最小可组合唤醒原语**：需要异步等待长任务（编译、测试、定时条件或并发 `gsb-agent` 子代理）完成后自动唤醒父会话时，由 Agent 直接在宿主机 `shell.exec` 中组合任意脚本，在条件达成后调用 `/tmp/gemini-shell-bridge-<uid>/gsb-hook wake --conv c_<id> --message "..."`，父会话即可安心结束回合等待回调。

---

## 2. 总体架构与核心分层

```
┌──────────────────────────────────────────────────────────────────────┐
│ 1. 统一触发器 (`/tmp/gemini-shell-bridge-<uid>/gsb-hook`, 0700)       │
│    reattach [conv_id | --conv <id>] [--wait <secs>]                  │
│    wake --message <text> [--conv <id>] [--wait <secs>]               │
│    status <req_id>                                                   │
└──────────────────────────────────┬───────────────────────────────────┘
                                   │ 原子写入 hooks/pending/<event>.json
┌──────────────────────────────────▼───────────────────────────────────┐
│ 2. 事件总线 (`HookEventBus.swift`, 独立 0.5s 串行 hookQueue)          │
│    per-conv 队列隔离 / per-conv 防压缩熔断 / per-conv 唤醒限流         │
│    容量淘汰必发终态失败通知 / 120s 四态回执清理 (hooks/results/)       │
└──────────────────────────────────┬───────────────────────────────────┘
                                   │ 规范化投递请求 + 智能挂载已启用 MCP
┌──────────────────────────────────▼───────────────────────────────────┐
│ 3. 安全投递内核 (`SafeTurnDispatcher.swift`)                          │
│    无锁只读 Idle 预检 -> 350ms Settle -> Fresh Turn 安全注入          │
│    折叠侧边栏兼容 / 3s 键入保护 / IME 保护 / 草稿保护 / Fallback+提醒   │
└──────────────────────────────────┬───────────────────────────────────┘
                                   │ 四态回执 (queued / sent / manual / failed)
┌──────────────────────────────────▼───────────────────────────────────┐
│ 4. Gemini Mac App UI (AXSupport + AgentDispatcher + HumanAttention)  │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 3. 全链路会话区分（Per-Conversation Isolation）

| 维度 | 旧设计（PR #13，已删除） | 新设计（统一 Hooks 架构） |
| --- | --- | --- |
| 信号入队 | 单文件 `/tmp/.../reattach.json` | 目录队列 `/tmp/.../hooks/pending/<event_id>.json`（每事件独立文件，原子 `mv`） |
| 回执输出 | `/tmp/.../reattach-result.<req_id>.json` | `/tmp/.../hooks/results/<req_id>.json`（`0600` 原子写入，120s 自动清理） |
| 触发脚本 | `/tmp/.../gsb-reattach` | `/tmp/.../gsb-hook`（`reattach` / `wake` / `status`） |
| 活跃与恢复判定 | 全局 `last_mcp_call.json` | 废除全局文件；`ApproverEngine` 按 `conv_id` 回调 `recordConversationTurnCompleted` / `recordConversationTurnStarted` |
| 队列 / 熔断 / 提醒 | 混合维护 | `deferredByKey`、`breakerByConv[cid]`、`wakeTimestampsByConv[cid]`、`fallbackByConv[cid]` 全部按 `conv_id` 独立隔离 |

### 3.1 `conv_id` 解析与校验规则

- **`reattach` 与 `wake` 统一规则**：优先使用显式传入的 `conv_id`（支持 `c_<id>` 或 `sidebar.conversation.c_<id>`），未传时自动从环境变量 `GEMINI_WORKSPACE_DIR` 提取 `c_<id>`；两者均缺失直接报错退出码 `1`，**绝不回退 `CWD` 或猜测前台窗口**。
- **严格白名单**：仅允许 `^c_[A-Za-z0-9_-]{1,128}$`，入队前统一规范化为 `sidebar.conversation.c_<id>`。

---

## 4. 极简触发器 `gsb-hook` 与事件协议

### 4.1 零依赖 POSIX CLI（3 个子命令，极简参数）

随 `src/bridge_helper.py` 启动与每 30s 自愈检查自动部署至 `/tmp/gemini-shell-bridge-<uid>/gsb-hook`（权限 `0700`，同时清理旧版 `gsb-reattach` / `reattach.json` / `last_mcp_call.json`）。

```bash
# 1. 防压缩重挂（沙盒内自动读 GEMINI_WORKSPACE_DIR，0 参数即可调用）
/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach [conv_id | --conv <id>] [--wait <secs>]

# 2. 唤醒指定对话（宿主机 shell.exec 可自由组合脚本/命令链，传 --conv c_<id>；Swift 侧自动智能挂载已启用 MCP）
/tmp/gemini-shell-bridge-<uid>/gsb-hook wake --message <text> [--conv <id>] [--wait <secs>]

# 3. 查询回执状态
/tmp/gemini-shell-bridge-<uid>/gsb-hook status <req_id>
```

**参数说明**：
- `--wait <secs>`（可选，默认 `8`，上限 `60`）：等待 `HookEventBus` 返回回执的最长秒数；传 `--wait 0` 即写入队列后立刻返回（不设多余的 `--no-wait` 别名）。
- **无 `--mentions` 参数**：无论是 `reattach` 还是 `wake`，均由 Swift 侧通过 `SafeTurnDispatcher.buildMentions(..., includeAllEnabledPreregistered: true)` 自动补全当前已启用的预注册 `@MCP`（含 `@Gemini Shell Bridge`），避免调用方关心挂载细节。
- **退出码契约**：
  - `0`：`queued`（已入队等待目标对话空闲，调用方应立刻结束本轮）、`sent`（已发送）、`manual`（已降级为预填/提醒）或 `--wait 0` 成功入队。
  - `1`：`failed`、`timeout_unconsumed`、缺少 `conv_id` 或目录安全校验失败。
  - `2`：未知子命令或非法参数。

### 4.2 目录结构与标准事件信封

```
/tmp/gemini-shell-bridge-<uid>/
├── gsb-hook                          # 0700 统一 POSIX 触发器
└── hooks/                            # 0700
    ├── pending/                      # 0700 待消费事件（原子 mv 写入）
    │   └── <ts>-<req_id>-<conv>.json
    └── results/                      # 0700 四态回执（0600，120s 自动清理）
        └── <req_id>.json
```

标准事件信封（JSON Schema v1）：

```json
{
  "schema_version": 1,
  "req_id": "37910-1798731228-a1b2c3d4",
  "kind": "compaction_reattach",
  "source": "env:GEMINI_WORKSPACE_DIR",
  "conv_id": "sidebar.conversation.c_3497dda78c1fc00a",
  "ts": 1798731228,
  "ttl_seconds": 600,
  "message": null,
  "delivery": {
    "ensure_mcp_mentions": [],
    "allow_background_switch": true,
    "fallback_prefill": true
  }
}
```

### 4.3 文件与安全基线

- 根目录与 `hooks/{pending,results}` 均经 `verifyPrivateDirectory` 强校验（`S_IFDIR`、`st_uid == getuid()`、`(st_mode & 0o077) == 0`）。
- 消费端使用 `O_RDONLY | O_NOFOLLOW | O_CLOEXEC` 读取，单文件上限 `16 KB`，观察后立即 `unlink` 防坏文件死循环。
- 回执落盘使用 `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`（`0o600`）写临时文件后原子 `rename`。

---

## 5. 核心 Swift 组件职责

### 5.1 `SafeTurnDispatcher.swift`（纯安全投递内核）

- **严格单向锁序**：`UiAutomationLock -> fallbackLock -> SafeTurnDispatcher.lock`，杜绝死锁。
- **Fresh Turn 防 Mid-turn Steer**：无锁只读预检（`findStopButton` + 侧边栏 `isWorkingSidebarLabel`），生成中绝不抢发，先回 `queued (waiting_for_turn_idle)`，空闲后额外 `350ms` settle 再投递。
- **三路径路由与零破坏保护**：支持前台活跃会话、折叠侧边栏选中会话、后台切窗投递并恢复原视图；完整保留 3s 键入保护、IME 组字检测、附件检测、草稿保存与恢复、失败预填降级与 `HumanAttentionDrawer` 提醒。

### 5.2 `HookEventBus.swift`（事件队列、隔离与熔断总线）

- 挂载在 `ApproverEngine` 独立 `0.5s` 串行 `hookQueue`（leeway `50ms`），`hasPendingWork()` 空闲时零 AX 开销。
- 队列达到容量上限淘汰已 `ackedQueued` 条目时，必补发 `notifyQueuedTerminalFailure`，杜绝静默丢单。
- **按 `(conv_id, kind)` 分级保护**：
  - `compaction_reattach`：30s 高频冷却（180s）与连续 2 次未恢复冷却（300s），仅由该 `conv_id` 自身完成正常回合后重置。
  - `wake`：按 `conv_id` 滑动窗口限流（每 60s 最多 6 次），投递时自动智能挂载已启用的预注册 MCP。

### 5.3 `CompactionReattachHook.swift`

- 防压缩业务插件：构造 `Continue previous task (MCP re-attached).` 与已启用的预注册 MCP 列表，委托 `SafeTurnDispatcher` 执行安全投递。

---

## 6. 统一 Hooks 面板（`Tab.hooks` 收口 `Tab.preregister`）

### 6.1 统一入口、独立开关（保持 5 Tab 结构）

- **概念统一**：**MCP 预注册**本质上属于「会话/输入预填钩子（Pre-fill Hook）」，与 **防压缩重连（`compaction_reattach`）**、**后台任务唤醒（`wake`）** 同属面向 Gemini Mac App 输入框与会话生命周期的 Hook 能力。
- **收口而不捆绑**：在 `PreferencesPanelController.Tab` 中将原 `Tab.preregister` 收口升级为统一的 **`Tab.hooks`**（中英文顶栏标题均保留为 `Hooks`），顶栏继续保持克制的 5 个 Tab（`general` / `hooks` / `sessions` / `remote` / `subagents`）；面板内部采用子视图分段切换，同时**每一类 Hook 各自独立开关**，用户关闭自动唤醒或防压缩重连时完全不影响 MCP 预注册。

### 6.2 分级开关与配置持久化（`HooksConfigStore.swift`）

`McpPreregisterStore` 继续管理预填 MCP 列表及其启用态；动态派发 Hook 策略原子写入（`0600`）至 `dataDirPath/hooks-config.json`：

| 配置项 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `hooks_enabled` | `Bool` | `true` | 自动派发类 Hook 总开关（控制 `reattach` 与 `wake`，不影响 MCP 预注册） |
| `reattach_enabled` | `Bool` | `true` | 防压缩自动重连（`compaction_reattach`）独立开关 |
| `wake_enabled` | `Bool` | `true` | 后台任务 / 子代理完工自动唤醒（`wake`）独立开关 |
| `wake_allow_mid_turn` | `Bool` | `true` | 开启后 `wake` 在对话生成中直接发送（不等回复结束，仅对 `wake` 生效，不影响 `reattach`） |
| `max_consecutive_auto_turns` | `Int` | `5` | 单会话无人类新输入时的连续自动派发硬上限（可调范围 `1...20`） |
| `wake_ttl_seconds` | `Int` | `600` | 排队等待的 `wake` 默认最大存活时长（10 分钟，上限 `1800s`） |

### 6.3 运行时拒收契约（绝不动态改写 `SKILL.md`）

- 当用户在 UI 关闭自动派发总开关或某项子开关时，**绝不动态改写或重新同步 `SKILL.md`**，保持技能指令静态稳定。
- `HookEventBus` 在消费 `hooks/pending/*.json` 时第一时间读取 `HooksConfigStore` 并短路拒收，写入标准终态回执：

```json
{
  "req_id": "37910-1798731228-a1b2c3d4",
  "conv_id": "sidebar.conversation.c_3497dda78c1fc00a",
  "kind": "wake",
  "status": "failed",
  "reason": "hook_disabled_by_user",
  "ts": 1798731228
}
```

- `gsb-hook` 收到 `status == "failed"` 后以退出码 `1` 返回完整 JSON；Agent 识别到 `reason == "hook_disabled_by_user"` 即明确知晓这是用户主动关闭，直接按普通流程向用户汇报，不重试。

### 6.4 `HooksPanel.swift` 子视图布局（沿用 Liquid Glass 风格）

面板顶部提供 2 组分段切换（`NSSegmentedControl`）：

1. **MCP 预注册**：直接承接现有 `McpPreregisterTabView` 能力，管理自动预填的 `@MCP` 列表与启停状态。
2. **防压缩与唤醒**：
   - **开关与上限卡片**：包含自动续接与唤醒总开关、`防压缩自动重连` 开关、`后台任务完成唤醒` 开关以及 `连续唤醒次数上限`（默认 `5`）；总开关关闭即刻拦截新事件，无需额外“急停”面板。
   - **最近记录卡片**：单栏简洁列表展示最近 20 条派发与拦截记录（状态点 + 本地化类型与结果 + 时间，鼠标悬停查看完整会话与原因），附带 `查看日志` 入口打开 `approver.log`；仅当存在待派发队列或触发上限限制的会话时，才在右上角按需展示 `清空队列 (N)` / `重置限制 (N)` 操作按钮。

---

## 7. 生产级安全加固（对标头部 Harness 经验的 4 项硬约束）

结合 Claude Code、Codex CLI、Cursor、OpenCode、Amp 与 Cline 在生产中暴露的高频事故（静默丢单、重启清零死循环烧 token、陈旧回调诈尸唤醒、黑盒失控），在 `HookEventBus` 与 `HooksPanel` 中补齐以下 4 项硬约束：

### 7.1 加固点 1：持久化「连续自动唤醒上限」硬熔断（防重启清零）

- **风险背景**：若连续派发计数仅存内存，当进程崩溃重启或休眠恢复时计数器被清零，无人值守的循环唤醒会持续消耗额度。
- **实现规范**：
  - `HookEventBus` 按 `conv_id` 维护 `consecutiveAutoDispatches`（同时覆盖 `compaction_reattach` 与 `wake`），原子落盘（`0600`）至 `dataDirPath/hooks-breaker-state.json`（自动清理超过 24h 未活跃会话）。
  - 每次成功自动派发计数 `+1`；达到 `max_consecutive_auto_turns`（默认 `5`）后立即熔断拒收，返回 `{"status":"failed","reason":"circuit_breaker_tripped"}`，并在 `Tab.hooks` 与提醒抽屉中标出受阻会话。
  - **严格复位条件**：仅当该 `conv_id` 收到**新的人类手动消息**，或用户在 `Tab.hooks` 点击 **「重置熔断」** 时清零；进程重启后从磁盘恢复计数，绝不自动清零。

### 7.2 加固点 2：显式区分「用户关闭」与「系统失败」的回执语义

- **风险背景**：盲推丢弃（fire-and-forget）或笼统报错会让调用方反复重试，且用户无法判断是策略拦截还是系统故障。
- **实现规范**：统一规范 `hooks/results/<req_id>.json` 的终态 `reason` 分类，调用方与 UI 日志按类别区分处理：
  - **用户策略拒绝（不可重试）**：`hook_disabled_by_user`、`paused_by_user`、`cancelled_by_user`。
  - **熔断与限流（需等待人工介入或冷却结束）**：`circuit_breaker_tripped`、`rapid_repeat_tripped(...)`、`consecutive_unrecovered_tripped(...)`、`rate_limited(...)`。
  - **时效与覆盖淘汰（丢弃即可）**：`expired`、`stale_event`、`superseded_by_newer`。
  - **系统/UI 异常（可诊断或降级预填）**：`invalid_conv_id`、`empty_wake_message`、`evicted_queue_capacity` 及各类 AX 投递错误。

### 7.3 加固点 3：UI 可观测性与一键急停（Kill Switch）

- **风险背景**：后台自动向聊天框发消息若缺少透明日志和紧急刹车，极易引发用户不信任。
- **实现规范**：
  - `HookEventBus` 提供线程安全快照接口 `runtimeSnapshot() -> HooksRuntimeSnapshot`（待派发数、是否暂停、熔断会话列表、最近 20 条环形审计记录 `HookAuditEntry`），供 `HooksPanel` 实时渲染。
  - 关闭 `HooksPanel` 上的总开关或分项开关后，新事件直接返回 `hook_disabled_by_user`（`HookEventBus` 亦预留 `setPaused` 接口返回 `paused_by_user`）；点击 **「清空队列」** 时，立即清空 `deferredByKey`，并对所有已 `ackedQueued` 的条目调用 `SafeTurnDispatcher.notifyQueuedTerminalFailure(..., reason: "cancelled_by_user")`，确保无悬空等待。

### 7.4 加固点 4：防递归唤醒守卫与严格 TTL 过期丢弃

- **风险背景**：自动唤醒触发的新 turn 若被误判为“人类新输入”，会清零熔断计数造成链式递归；此外，Mac 休眠或用户长时间离开后，陈旧的 `wake` 若延迟补发会突然打断当前上下文。
- **实现规范**：
  - **自动派发溯源守卫**：`HookEventBus` 按 `conv_id` 记录 `lastAutoDispatchAt[convId]`，并与 `ApproverEngine` 会话状态变更联动——在 `ownSendGraceSeconds`（`10s`）宽限期内由本总线触发的 `working` 跃迁**绝不**视作人类新输入，不复位 `consecutiveAutoDispatches`；避免“自动唤醒 → 再次挂钩 → 清零计数”的递归绕过。
  - **严格 TTL 过期丢弃 + 休眠唤醒清理**：在入队消费、每次 deferred 重试前，以及监听到 `NSWorkspace.didWakeNotification` 系统唤醒时，统一校验 `now - requestedAt > ttlSeconds`（默认 `600s` / 10 分钟，上限 `1800s`），超期立即以 `{"status":"failed","reason":"expired(<lastReason>)"}` 终结丢弃，绝不补发跨时段陈旧唤醒；若停留在 Connectors/Skills 页且非技能编辑态、超过 `10s` 无键鼠操作，自动返回目标对话完成投递。

---

## 8. 演进路线（克制分步，零冗余）

1. **PR #14（已合并 `main`）**：统一底座 `SafeTurnDispatcher` + `HookEventBus` + `CompactionReattachHook` + 极简 `gsb-hook`（`reattach` / `wake` / `status`）+ `terminal_manager` 短路优化 + 全量单测与真机验证。
2. **PR #15（已合并 `main`）**：落地统一 `Tab.hooks` UI 面板（`HooksConfigStore.swift` + `HooksPanel.swift`，收口 `Tab.preregister`）、4 项生产级安全加固、默认 `wake_allow_mid_turn=true` 与 `yieldMs=15000`。
3. **审查加固与 Skills 可组合唤醒重构**：修复双路审查发现的折叠侧边栏循环与恢复、`findSendButton` 容器作用域与失败回滚、Connectors 页空闲/表单保护、同秒事件覆盖与 `clearPendingQueue` 竞态、Model Guard 关闭态及折叠态熔断器复位、`mcp_core` 超时对齐与 `gsb-hook` 边界加固；同时保持 `gsb-hook` 极简原语不变，在两份 Skill 中明确区分 `client:run_command`（仅用于防压缩 `reattach`）与 `shell.exec`（自由组合任意长任务与多子代理轮询脚本触发 `gsb-hook wake --conv c_<id>`）。
