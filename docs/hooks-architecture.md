# 统一会话钩子与唤醒总线（Hooks Architecture）技术设计文档

> **状态**：设计定稿（PR 1 已落地于 `feat/hook-bus-foundation`）  
> **前置基础**：`docs/compaction-reattach-and-terminal-ux.md`（PR #13 防压缩引擎）、`docs/gsb-agent-design.md`（GSB Subagent 设计）  
> **核心定位**：**专为 Gemini Mac App 补齐会话级 Hook 与安全唤醒能力**。不向 `gsb-agent` 注入 Gemini 专属参数，避免误导 Claude Code、Codex、OpenCode 等其他调用方；项目尚未发版，**不做任何历史向后兼容**（直接删除 `gsb-reattach`、`reattach.json`、`last_mcp_call.json` 与 `CompactionReattachManager.swift`）。  
> **涉及模块**：`app/Sources/SafeTurnDispatcher.swift`、`app/Sources/HookEventBus.swift`、`app/Sources/CompactionReattachHook.swift`、`app/Sources/ApproverEngine.swift`、`src/bridge_helper.py`、`src/config.py`、`skills/gemini-shell-bridge/SKILL.md`

---

## 1. 背景与设计边界

1. **全链路按 `conv_id` 严格隔离**
   - 废除 PR #13 的单文件 `/tmp/.../reattach.json`（多会话并发覆盖）与宿主机全局 `last_mcp_call.json`（跨会话状态污染）。
   - 所有事件队列、熔断器、限流器、回退预填与提醒状态全部按 `conv_id`（`sidebar.conversation.c_<id>`）独立分桶，绝不猜测当前激活窗口。
2. **克制而极简的触发器（只服务 Gemini Mac App）**
   - 其他主流 harness（Claude Code / Codex / OpenCode）自身已有原生后台任务与 hook 能力，不需要这套 UI 投递总线。
   - 因此 `gsb-hook` 只保留最核心的 3 个子命令和最少参数，**自动读取 `GEMINI_WORKSPACE_DIR`**、**唤醒时由 Swift 侧智能自动挂载已启用的预注册 MCP**（含 `@Gemini Shell Bridge`），不在 CLI 上暴露任何内部协议字段。
3. **不污染 `gsb-agent` 通用接口（撤出 `gsb-agent` 自动唤醒回调）**
   - `gsb-agent` MCP 与 `gsb agent` CLI 面向所有外部 harness，不能为了 Gemini 单一调用方塞入 `parent_conv_id` / `wake_parent` / `wake_group` 等字段，以免误导其他调用方。
   - 此外，Gemini 在沙盒中受 Seatbelt 限制并不会从沙盒直接运行 `gsb agent run`，而沙盒外 MCP 进程又拿不到 `GEMINI_WORKSPACE_DIR`。因此 **`gsb-agent` 保持 100% 纯净（零新增参数）**；未来若要支持“父会话先结束回合、异步等待条件/定时完成后自动唤醒”，直接在沙盒侧的 `gsb-hook` 扩展通用异步等待能力（天然自带 `GEMINI_WORKSPACE_DIR`，且不局限于 `gsb-agent`）。

---

## 2. 总体架构与核心分层

```
┌──────────────────────────────────────────────────────────────────────┐
│ 1. 统一触发器 (`/tmp/gemini-shell-bridge-<uid>/gsb-hook`, 0700)       │
│    reattach [conv_id] [--wait <secs>]                                │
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
/tmp/gemini-shell-bridge-<uid>/gsb-hook reattach [conv_id] [--wait <secs>]

# 2. 唤醒指定对话（沙盒内自动读 GEMINI_WORKSPACE_DIR；Swift 侧自动智能挂载已启用 MCP）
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
  "req_id": "37910-1798731228",
  "kind": "compaction_reattach",
  "source": "env:GEMINI_WORKSPACE_DIR",
  "conv_id": "sidebar.conversation.c_3497dda78c1fc00a",
  "ts": 1798731228,
  "ttl_seconds": 90,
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

## 6. 演进路线（克制分步，零冗余）

1. **PR 1（当前分支 `feat/hook-bus-foundation`）**：统一底座 `SafeTurnDispatcher` + `HookEventBus` + `CompactionReattachHook` + 极简 `gsb-hook`（`reattach` / `wake` / `status`）+ `terminal_manager` 短路优化 + 全量单测与真机验证。
2. **PR 2（后续 UI）**：在 `PreferencesPanel.swift` 将 `Tab.preregister` 收口为 `Tab.hooks`（内置 `MCP 预注册` / `防压缩` / `唤醒记录` 子视图），提供按会话可视化冷却状态、最近回执日志与一键清除冷却。
3. **PR 3（按需扩展）**：若后续需要“Gemini 派发耗时后台任务后先结束回合、等条件或定时满足后自动唤醒”，直接在沙盒侧 `gsb-hook` 扩展通用异步等待原语（自动读取 `GEMINI_WORKSPACE_DIR`，不修改 `gsb-agent` 对外参数）。
