# 统一会话钩子与唤醒总线（Hooks Architecture）技术设计文档

> **状态**：设计定稿（Ready for PR 1）  
> **前置基础**：`docs/compaction-reattach-and-terminal-ux.md`（PR #13 防压缩引擎）、`docs/gsb-agent-design.md`（GSB Subagent 设计）  
> **设计原则**：**项目尚未正式发版，不做任何历史向后兼容**——直接用统一的 `gsb-hook` 与 `hooks/` 目录队列取代 `gsb-reattach`、单文件 `reattach.json` 及全局 `last_mcp_call.json`，从第一天起做到全链路按 `conv_id` 严格隔离。  
> **涉及模块**：`app/Sources/SafeTurnDispatcher.swift`（新增）、`app/Sources/HookEventBus.swift`（新增）、`app/Sources/CompactionReattachManager.swift`、`app/Sources/ApproverEngine.swift`、`app/Sources/PreferencesPanel.swift`、`app/Sources/McpPreregisterPanel.swift`、`app/Sources/AgentDispatcher.swift`、`src/bridge_helper.py`、`src/agent_runner.py`、`src/agent_mcp.py`、`skills/gemini-shell-bridge/SKILL.md`

---

## 1. 背景与设计动机

随着 Gemini Shell Bridge 从“本地终端桥接 + 自动审批”演进到“MCP 预注册、上下文压缩自愈、多会话 GSB Subagent 编排”，现有实现暴露出三类需要从底座一次性收敛的问题：

1. **会话隔离不够彻底**
   - PR #13 阶段采用的单文件 `/tmp/.../reattach.json` 在多会话并发触发时存在覆盖风险；宿主机全局单时间戳 `last_mcp_call.json` 也不区分 `conv_id`，无法准确表达单个会话的独立恢复状态。
   - 实际上，无论沙盒（`GEMINI_WORKSPACE_DIR`）还是 GSB（`--parent-conv`）都能拿到精确的 `c_<id>`，按 `conv_id` 彻底分桶实现成本很低，应该直接做成所有 Hook 的一等公民约束。
2. **Gemini 调 GSB 的“等待悖论”**
   - 当 **Gemini Mac App 自己作为父会话调用 GSB 派发子任务**时：同步长等容易触碰工具超时或审批卡死；反复轮询浪费上下文并加速触发压缩；直接结束回合又没人通知父会话收口。
   - 借助防压缩已验证的“空闲检测 + Fresh Turn 安全唤醒”引擎，子任务完成后可直接通过 Hook 总线唤醒父会话读取 `result.md`，彻底消灭轮询。
3. **公共底座与统一入口收敛**
   - `CompactionReattachManager.swift`（1500+ 行）里已经把最难的投递护栏打磨成熟，但“业务规则”和“底层投递”仍耦合在一起；`/tmp` 下的触发脚本 `gsb-reattach` 也只服务于防压缩单一场景。
   - 主面板（`PreferencesPanelController.Tab`）里的 `preregister` 本质上只是会话初始化钩子，合并进统一的 `Hooks` 一级 Tab 后，可自然承载 `MCP 预注册`、`防压缩`、`GSB 唤醒` 与 `自定义唤醒`。

---

## 2. 总体架构与核心分层

统一 Hooks 架构采用四层解耦设计，严格围绕 `conv_id` 隔离：

```
┌──────────────────────────────────────────────────────────────────────┐
│ 1. UI 交互层 (PreferencesPanel: 一级 Tab `Hooks` + 4 个子 Tab)         │
│    [MCP 预注册]  [防压缩]  [GSB 唤醒]  [自定义唤醒]                     │
└──────────────────────────────────┬───────────────────────────────────┘
                                   │ 读写统一配置 & 展示按 conv_id 的状态/回执
┌──────────────────────────────────▼───────────────────────────────────┐
│ 2. 统一触发器与事件总线 (`gsb-hook` + `HookEventBus`)                  │
│    /tmp/gemini-shell-bridge-<uid>/gsb-hook (reattach | wake | status)│
│    目录队列: hooks/pending/<event_id>.json -> hooks/results/<id>.json │
│    按 conv_id 独立分桶: 延迟队列、冷却熔断、幂等去重、聚合窗口           │
└──────────────────────────────────┬───────────────────────────────────┘
                                   │ 规范化投递请求 (target_conv_id, message, policy)
┌──────────────────────────────────▼───────────────────────────────────┐
│ 3. 安全投递内核 (`SafeTurnDispatcher`，抽离自 CompactionReattachManager)│
│    0.5s 专用队列 -> 无锁只读 Idle 预检 -> 350ms Settle -> Fresh Turn   │
│    折叠侧边栏兼容 / 3s 键入保护 / IME 保护 / 草稿保护 / Fallback+提醒   │
└──────────────────────────────────┬───────────────────────────────────┘
                                   │ 四态回执 (queued / sent / manual / failed)
┌──────────────────────────────────▼───────────────────────────────────┐
│ 4. Gemini Mac App UI (AXSupport + AgentDispatcher + HumanAttention)  │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 3. 核心设计：全链路会话区分（Per-Conversation Isolation）

所有 Hook 的队列、状态、熔断、提醒与恢复信号全部严格按 `conv_id`（`sidebar.conversation.c_<id>`）隔离，**彻底废除全局单文件与全局时间戳**：

| 维度 | 旧设计（PR #13，直接废除） | 新设计（Hooks 统一架构） |
| --- | --- | --- |
| 信号入队 | 单文件 `/tmp/.../reattach.json`（并发覆盖） | 目录队列 `/tmp/.../hooks/pending/<event_id>.json`（每事件独立文件，原子 `rename`） |
| 回执输出 | `/tmp/.../reattach-result.<req_id>.json` | `/tmp/.../hooks/results/<req_id>.json`（统一四态回执，120s 自动清理） |
| 触发脚本 | 专用 `/tmp/.../gsb-reattach` | 通用 `/tmp/.../gsb-hook`（`reattach` / `wake` / `status` 子命令，直接删除 `gsb-reattach`） |
| 活跃与恢复判定 | 宿主机全局 `last_mcp_call.json`（跨会话干扰） | 废除全局文件；改由 Approver 按 `conv_id` 追踪该会话自身投递与回合状态（或按 `conv_id` 独立记录），会话 A 零影响会话 B |
| 队列 / 熔断 / 提醒 | 部分依赖全局时间戳清理 | `deferredByConv[cid]`、`breakerByConv[cid]`、`fallbackByConv[cid]`、`attentionByConv[cid]` 全部按 `conv_id` 独立维护 |

### 3.1 会话 ID（`conv_id`）来源契约

- **防压缩（`gsb-hook reattach`）**：优先使用 CLI 显式传入的 `conv_id`，否则从 `GEMINI_WORKSPACE_DIR` 路径提取 `c_<id>`；两者均缺失直接报错退出码 `1`，**绝不回退 `CWD` 或猜测当前激活窗口**。
- **GSB 父会话唤醒（`gsb-hook wake`）**：在 `gsb agent spawn` 时显式绑定 `--parent-conv c_<id>` 写入任务元数据，子任务终态精准唤醒该 `parent_conv_id`。
- **自定义外部唤醒（`gsb-hook wake`）**：必须显式传 `--conv c_<id>`。
- **严格白名单校验**：所有入口统一要求匹配 `^c_[A-Za-z0-9_-]{1,128}$`（POSIX `case` 拦截换行与非法字符），并在入队前规范化为 `sidebar.conversation.c_<id>`。

---

## 4. 统一触发器 `/tmp/.../gsb-hook` 与事件协议

### 4.1 零依赖 POSIX CLI：`gsb-hook`

随 `src/bridge_helper.py` 运行时自动部署至 `/tmp/gemini-shell-bridge-<uid>/gsb-hook`（权限 `0700`，自愈重建，删除旧 `gsb-reattach`）。沙盒内置终端（`client:run_command`）与宿主机终端（`shell.exec`）均可直接执行，不依赖 Python 或网络。

```bash
# 1. 防压缩重挂载（防压缩作为 gsb-hook 的内置子功能）
/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach [--wait 8] [conv_id]

# 2. 通用会话唤醒（GSB 子任务回传、构建完成、自定义脚本）
/tmp/gemini-shell-bridge-<uid>/gsb-hook wake \
  --conv c_3497dda78c1fc00a \
  --source gsb_agent \
  --message "[GSB Hook] 子任务 PR Reviewer 已完成，请读取 /Users/abin/.gsb/tasks/.../result.md" \
  [--mentions "Gemini Shell Bridge"] \
  [--task-id 20261231-232319-bb49] \
  [--wait 8]

# 3. 查询回执状态
/tmp/gemini-shell-bridge-<uid>/gsb-hook status <req_id>
```

**退出码契约（所有子命令统一）**：
- `0`：`queued`（已入队等待目标会话空闲，调用方应立即收尾当前回合）、`sent`（已发出）、`manual`（已降级为输入框预填/提醒）。
- `1`：`failed`、`timeout_unconsumed`、参数非法或目录安全校验失败。

### 4.2 目录结构与标准事件信封

在私有临时根目录 `/tmp/gemini-shell-bridge-<uid>/`（`0700`，属主与非软链强校验）下维护：

```
/tmp/gemini-shell-bridge-<uid>/
├── gsb-hook                          # 0700 统一 POSIX 触发器
└── hooks/                            # 0700
    ├── pending/                      # 0700 待消费事件（每事件独立 JSON，原子 mv 写入）
    │   └── <event_id>.json
    └── results/                      # 0700 四态回执（0600，120s 自动清理）
        └── <req_id>.json
```

标准事件信封（JSON Schema v1）：

```json
{
  "schema_version": 1,
  "req_id": "37910-1798731228",
  "kind": "compaction_reattach",
  "source": "gsb-hook",
  "conv_id": "sidebar.conversation.c_3497dda78c1fc00a",
  "ts": 1798731228.5,
  "ttl_seconds": 90,
  "delivery": {
    "ensure_mcp_mentions": ["Gemini Shell Bridge"],
    "allow_background_switch": true,
    "fallback_prefill": true
  },
  "message": null,
  "meta": {
    "task_id": null,
    "role": null,
    "result_path": null
  }
}
```

### 4.3 文件与安全基线

沿用 PR #13 经过严格审查的底层安全约束：
- 根目录与 `hooks/pending`、`hooks/results` 均经 `verifyPrivateDirectory` 强校验（`S_IFDIR`、`st_uid == getuid()`、`(st_mode & 0o077) == 0`）。
- 消费端使用 `O_RDONLY | O_NOFOLLOW | O_CLOEXEC` 读取，单文件上限 `16 KB`，观察后立即 `unlink` 防坏文件死循环。
- 回执落盘使用 `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`（`0o600`）写临时文件后原子 `rename`。

---

## 5. 公共组件拆分：`SafeTurnDispatcher` 与 `HookEventBus`

将原 `CompactionReattachManager.swift` 拆分为**两个公共底层组件 + 若干轻量业务 Hook**：

### 5.1 `SafeTurnDispatcher.swift`（纯安全投递内核）

只关心“如何把一段文本安全、无干扰地投递到指定 `conv_id`”，不感知业务来源：
- **严格单向锁序**：`UiAutomationLock -> fallbackLock -> SafeTurnDispatcher.lock`，杜绝死锁。
- **防 Mid-turn Steer（Fresh Turn 保障）**：
  - 前台无锁只读预检：`findStopButton(in:composer:)` + 侧边栏 `isWorkingSidebarLabel` 双信号判定生成状态。
  - 生成中绝不抢发：立刻落盘一次性 `queued (waiting_for_turn_idle)` 回执，前台 `0.5s` / 后台 `2.5s` 退避轮询，空闲后额外 `350ms` settle（`turnIdleSettleUsec = 350_000`）再发送。
- **三路径会话路由**：当前激活会话、侧边栏折叠但目标行已选中（`AXSupport.isConversationRowSelected`）、后台切窗投递并恢复原视图。
- **输入零破坏保护与降级**：3s 键入保护、IME 组字检测（`hasActiveMarkedText`）、附件检测、后台纯文本草稿保存与恢复；无法自动发送或 `queued` 后终态失败时，统一触发 `applyFallbackPrefillDetailed`（仅追加 `@MCP` 或预填提醒）+ `HumanAttentionDrawer`（TTL `1800s`）。

### 5.2 `HookEventBus.swift`（事件队列、隔离与熔断总线）

挂在 `ApproverEngine` 独立的 `0.5s` 串行 `hookQueue`（leeway `50ms`，与常规审批扫描 `_isScanningAx` 完全隔离）：
- **零开销空转门控**：`hasPendingWork()` 仅检查内存 `deferredByConv` 是否非空或 `hooks/pending/` 是否存在文件，空闲时零 AX 开销。
- **队列容量保护与终态闭环**：每会话/全局有界队列；当达到容量上限淘汰最旧条目时，若被淘汰条目曾返回 `ackedQueued == true`，**必须补发 `notifyQueuedTerminalFailure`**（修复 PR #13 复审 Nit 1），杜绝静默丢单。
- **按 `(conv_id, kind)` 分级熔断与防刷屏**：
  - `compaction_reattach`：保留 30s 高频冷却（180s）与连续 2 次未恢复冷却（300s），恢复判定严格限定在该 `conv_id` 自身，不再读全局 `last_mcp_call.json`。
  - `gsb_task_done`：按 `task_id + terminal_status` 幂等去重，支持 `batch_window`（如 `5s`）合并同一父会话短时间内完成的多个子任务。
  - `custom_wakeup`：按 `conv_id` 令牌桶限流（例如每分钟最多 3 次），防止外部死循环脚本刷爆对话。

### 5.3 轻量业务 Hook 插件

- **`CompactionReattachHook`**（由原 `CompactionReattachManager` 瘦身而来）：只负责拼接 `Continue previous task (MCP re-attached). @Gemini Shell Bridge ...` 与已启用的预注册 MCP/Skill 列表，并委托 `SafeTurnDispatcher` 投递。
- **`AgentWakeupHook`**：负责渲染 GSB 子任务完成/失败文案、按 `batch_window` 聚合以及按需附加 `@Gemini Shell Bridge`。
- **`CustomWakeupHook`**：负责校验与转发外部 `gsb-hook wake` 消息。

---

## 6. 重点特调方案：Gemini 调 GSB 父会话自动唤醒

### 6.1 端到端闭环时序

```
父会话 (Gemini Mac App, conv_id = c_parent)
  │
  │ 1. 调用 gsb agent spawn --parent-conv c_parent --wake-parent ...
  ▼
GSB Subagent Runner (src/agent_runner.py)
  │ 2. 立即返回 task_id 与 result.md 路径
  │ 3. 父会话向用户简短说明“已派发后台子任务，完成后自动汇总”，立即结束当前回合
  │    (父会话进入 Idle，零轮询、零审批阻塞、零上下文浪费)
  ▼
子会话 (独立 Gemini 窗口执行审查 / 修复 / 调研)
  │ 4. 完成任务写出 ~/.gsb/tasks/<task_id>/result.md 与 DONE（或超时/失败终态）
  ▼
agent_runner.py 终态回调
  │ 5. 调用 /tmp/gemini-shell-bridge-<uid>/gsb-hook wake \
  │      --conv c_parent --source gsb_agent --task-id <task_id> \
  │      --mentions "Gemini Shell Bridge" --message "..."
  ▼
HookEventBus -> SafeTurnDispatcher
  │ 6. 确认 c_parent 处于 Idle（若用户正在父会话聊天则排队等到空闲）
  │ 7. 以 Fresh Turn 注入唤醒消息（并附带 @Gemini Shell Bridge 防止等待期间掉线）
  ▼
父会话 (c_parent 自动苏醒)
  │ 8. 读取 result.md 验收并向用户输出最终结果
```

### 6.2 关键边界处理

- **并发 Fan-out / Fan-in**：支持 `batch_window`（默认 `5s` 合并短时间相继完成的子任务）和 `--wake-group <group_id>`（全量屏障，组内所有子任务到达终态后一次性唤醒父会话）。
- **防递归死循环**：禁止子任务将 `parent_conv_id` 设为自身 `conv_id`，并对每个 `(conv_id, task_id, status)` 做幂等去重。
- **与防压缩天然协同**：唤醒消息默认可携带 `ensure_mcp_mentions: ["Gemini Shell Bridge"]`，即使父会话在等待子任务期间发生了压缩或 MCP 断开，Fresh Turn 唤醒会一步完成“重新挂载 + 读取结果”。

---

## 7. UI 结构重构：偏好设置「Hooks」一级 Tab

将 `PreferencesPanelController.Tab` 中的 `.preregister` 直接替换为 `.hooks`（一级 Tab 保持 5 个：`General`、`Hooks`、`Sessions`、`Remote`、`Subagents`），内部采用顶部轻量化二级切换控件，下设 4 个子 Tab：

| 子 Tab | 对应视图 | 核心配置与可观测内容 |
| --- | --- | --- |
| **MCP 预注册** | 复用 `McpPreregisterTabView` | 默认挂载的 `@MCP` 扩展列表、探测/同步、新会话预填开关（底层沿用 `McpPreregisterStore`）。 |
| **防压缩** | `CompactionHookSubTabView` | 防压缩总开关、按会话展示冷却/熔断状态、最近触发时间与四态回执、手动清除冷却、一键测试 `gsb-hook reattach`。 |
| **GSB 唤醒** | `GsbWakeupHookSubTabView` | 子任务完成自动唤醒开关、唤醒文案模板、自动附带 `@Gemini Shell Bridge` 开关、聚合窗口（`batch_window`）设置。 |
| **自定义唤醒** | `CustomHookSubTabView` | 外部 `gsb-hook wake` 开关、最近投递事件与回执日志、单会话限流配置。 |

---

## 8. 分步推进计划（3 个独立 PR，零兼容包袱）

### PR 1：底座抽离 + 会话隔离 + `gsb-hook`（纯内核重构）
1. 在 `app/Sources/` 拆出 `SafeTurnDispatcher.swift` 与 `HookEventBus.swift`，将 `CompactionReattachManager.swift` 瘦身为第一个 Hook 消费者，收掉 PR #13 复审的 2 条 Nit：
   - 队列容量淘汰已 `ackedQueued` 条目时补发 `notifyQueuedTerminalFailure`；
   - `src/terminal_manager.py` 的 `_has_deliverable_output_locked` 在未读缓冲 `>= 256` 字节时短路返回 `True`。
2. `src/bridge_helper.py` 直接替换为部署 `/tmp/gemini-shell-bridge-<uid>/gsb-hook`（支持 `reattach` / `wake` / `status`），写入 `hooks/pending/<event_id>.json` 并等待 `hooks/results/<req_id>.json`；**直接删除 `gsb-reattach`、单文件 `reattach.json` 与全局 `last_mcp_call.json`**。
3. 同步更新 `skills/gemini-shell-bridge/SKILL.md` 改调 `gsb-hook reattach`，更新并扩展单元测试（覆盖多会话并发入队、无覆盖、独立熔断与队列淘汰终态通知），重新编译签名并真机回归防压缩。

### PR 2：Gemini 调 GSB 父会话自动唤醒闭环
1. 扩展 `gsb agent spawn`、`src/agent_mcp.py` 与 `src/agent_runner.py`：支持 `--parent-conv`、`--wake-parent`、`--wake-group`，任务到达终态（`done` / `timeout` / `failed`）时自动调 `gsb-hook wake`。
2. 在 `HookEventBus` 落地 `AgentWakeupHook`（幂等去重、`batch_window` 聚合、防自唤醒递归、自动附带 `@Gemini Shell Bridge`）。
3. 更新 `skills/gsb-agent/SKILL.md`（遵守 Skill 安全扫描约束，不使用命令替换或敏感系统术语），真机验证“父会话派发 -> 立即结束回合 -> 子任务跑完自动唤醒父会话收口”全链路。

### PR 3：偏好设置「Hooks」统一 Tab 与自定义唤醒
1. 在 `PreferencesPanel.swift` 将 `Tab.preregister` 重构为 `Tab.hooks`，内置 4 个子 Tab（`MCP 预注册` / `防压缩` / `GSB 唤醒` / `自定义唤醒`）。
2. 补齐 Hook 配置持久化、实时回执/冷却状态面板与端到端测试矩阵。
