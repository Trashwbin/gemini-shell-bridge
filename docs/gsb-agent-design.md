# `gsb agent` 设计文档：无复用槽原生 Subagent 派单与自动回收引擎

> **定位**：将本机已登录的 `/Applications/Gemini.app` 变成 Antigravity / Claude Code / Codex / Cursor / OpenCode / 终端脚本可直接调用的原生后台 Subagent 引擎。
> **核心差异**：依托 Gemini Shell Bridge 的无沙盒全局终端、静默 MCP 预注册与 Turn 1 原生 `client:connect_folders` 目录挂载，**彻底抛弃旧式 UI 菜单挂载与复用槽池**，采用开源 Agent Harness（Codex `spawn/send/wait/close`、Claude Code `Agent`）成熟的 **用完即弃生命周期 + 三层自动清理（GC）** 模型。

---

## 1. 设计目标与非目标

### 目标
1. **三端统一命名**：CLI `gsb agent`、MCP Server `gsb-agent`、Agent Skill `gsb-agent`，与进方向的 `Gemini Shell Bridge`（给 Gemini 用的 Shell MCP）清晰区隔、零心智冲突。
2. **零复用槽、原生工具优先**：每次派单直接新建一条干净对话，Turn 1 主动通过 `client:connect_folders` 挂载主工作目录与附加 `dirs` 解锁 Gemini 原生文件工具，配合 `@Gemini Shell Bridge`（及用户在面板勾选的其他预注册 MCP）执行宿主命令与测试，彻底消除 `ConnectedFolderNSMenu` 抢焦点与槽位失效（`exit 13`）。
3. **自动清理防污染（核心需求）**：提供「单次参数策略 + 调用方显式关闭/清理工具 + 常驻助手后台定时 GC」三层防线，确保一次性 subagent 对话不会淹没用户侧边栏，且**100% 绝不误删用户自己的真实对话**。
4. **复用 GSB 现有基础设施**：复用同一 `.app` 证书签名与 TCC 权限、共用 `UiAutomationLock` 跨进程锁、复用 `ApproverEngine` 后台毫秒级自动审批与 `McpPreregisterStore` 预注册账本。
5. **默认纯异步秒返 + 非抢焦保活**：`spawn` / `send` 默认纯异步（~3s 内返回 `running` + `task_id` + `conv_id`），天然支持多 Subagent 并行扇出且永不撞 MCP 3 分钟超时；发完立即切回用户原会话、零剪贴板污染，后台守护进程挂 `caffeinate` 保活并在完成时顺手发送 MCP `notifications/message`。

### 非目标
- 不向菜单栏 5-Tab 面板（`通用` / `Hooks` / `会话管理` / `远程终端` / `子代理`）塞入重型任务管理列表，保持面板极简克制。
- 不拦截或代理任何网络流量，不提取任何 Cookie/Token，严格仅通过 macOS Accessibility（AX）与本地文件系统交付。

---

## 2. 架构总览

```text
调用方（Antigravity / Claude Code / Codex / 终端用户）
  │
  ├── MCP (stdio): gsb-agent (`gsb agent mcp`)
  │     tools: spawn / send / status / close / cleanup
  └── CLI: gsb agent run | send | status | close | cleanup | config | models | setup | mcp
  │
  ▼
src/agent_runner.py (任务编排 + 状态机 + caffeinate 保活 + 交付监控)
  │
  ├── 读写账本: ~/Library/Application Support/gemini-shell-bridge/agent-tasks.json (0600)
  ├── 读取配置: ~/Library/Application Support/gemini-shell-bridge/agent-config.json (0600)
  ├── 写入任务包: ~/.gsb/tasks/<task_id>/{brief.md, result.md, .alive, meta.json} (0700, 零空格短路径)
  │
  ▼ (LaunchServices / 共享签名身份)
GeminiShellBridge.app (`agent-dispatch` / `agent-send` / `agent-delete` / `agent-probe`)
  │
  ├── 获取 UiAutomationLock（与 ApproverEngine / SafeTurnDispatcher / RemoteMcpSyncer 互斥）
  ├── 读取 McpPreregisterStore 启用列表自动拼 @mention 并记账
  ├── 纯 AX 新建对话 -> 可选切模型 -> 写 kAXValueAttribute -> AXPress 发送
  ├── 通过发送前 existingIds 差集精确捕获新建的 conv_id
  ├── 立即切回用户原会话（restoreActiveViewInBackground）
  └── 释放 UiAutomationLock；后续审批卡片由常驻 ApproverEngine 自动后台秒批
```

---

## 3. Subagent 生命周期模型（借鉴开源 Harness 原语）

### 3.1 状态机

```text
queued ──► dispatching ──► running ──► completed ──► cleaned (侧边栏已删)
                                  ├──► failed    ──► cleaned
                                  ├──► timed_out ──► cleaned
                                  └──► cancelled ──► cleaned
```

### 3.2 核心原语（MCP 工具 & CLI 命令一一对应）

| 原语 | MCP 工具（`gsb-agent`） | CLI 命令（`gsb agent`） | 说明 |
|---|---|---|---|
| **派发新任务** | `spawn(dir, prompt, ...)` | `gsb agent run "..." --dir <dir> [--wait]` | **默认纯异步**：创建全新干净对话、发送任务、捕 `conv_id`、切回原会话并起后台监控，~3s 内立刻返回 `running`（CLI 可选 `--wait` 阻塞等待、`--on-done <cmd>` 回调）。 |
| **同会话追问** | `send(task_id, message)` | `gsb agent send <task_id> "..." [--wait]` | **默认纯异步**：向尚未清理的 `task_id`（对应 `conv_id`）继续追问、重置 TTL 并立刻返回 `running`。 |
| **查状态与回收** | `status(task_id?, all?)` | `gsb agent status [task_id] [--all] [--json]` | 瞬时返回单任务详情（完成后 ≤ 24 KB 直接内联 `result` 全文，> 24 KB 返回前 16 KB + `truncated: true` + `result_path`）或列出全部活跃/待清理任务。 |
| **显式关闭回收** | `close(task_id, purge_files?)` | `gsb agent close <task_id>` | 若仍在运行则先点停止，再从 Gemini 侧边栏删除该临时对话并标记 `cleaned`（默认保留 `result.md` 供追溯）。 |
| **批量清理** | `cleanup(all_done?, older_than?)` | `gsb agent cleanup [--all-done] [--older-than 30m]` | 批量清理所有已结束或超期的临时 subagent 对话。 |
| **默认配置** | — | `gsb agent config [--default-cleanup ...] [--default-model ...]` | 持久化默认清理策略、TTL、模型与自动 GC 开关。 |
| **一键接入** | — | `gsb agent setup [--client gemini_app\|claude\|codex\|cursor\|all] [--remove]` | 自动探测本机已装的 12 款主流 Harness，一键安全写入 `gsb-agent` MCP 配置与精简 `skills/gsb-agent/SKILL.md`（不破坏已有配置）。 |

### 3.3 `spawn` 参数设计

```json
{
  "dir": "/abs/path/to/workspace",
  "dirs": ["可选：额外挂载的绝对目录路径，供跨仓/Monorepo 原生文件访问"],
  "prompt": "任务说明、约束与验收标准",
  "role": "可选：2-6 字角色名，如 代码审查 / 单测补齐",
  "cleanup": "auto | after_done | keep | ttl:30m（省略则使用 agent-config.json 默认值，出厂默认 ttl:30m）",
  "timeout_min": 15
}
```

### 3.4 通知与唤醒策略
- **不硬阻塞**：`spawn` / `send` 永不在单次 MCP tool call 中长阻塞，避免 3 分钟超时并支持并行派发多个 subagent；
- **客户端复查**：返回结构携带 `suggested_poll_seconds`（默认 60s），有原生定时器能力的 Harness（如 Antigravity `schedule`）可定时唤醒调用 `status(task_id)`；
- **前向兼容 MCP 通知**：后台任务进入终态时，MCP Server 顺手推送一条 `notifications/message`（含 `task_id`、`status`、`outcome`、`result_path`），对未来支持通知自动唤醒的 Harness 零成本生效，不支持的客户端安全忽略。

---

## 4. 三层自动清理机制（防侧边栏污染核心设计）

### 4.1 账本与绝对安全红线
所有由 `gsb agent` 创建的对话都登记在 `~/Library/Application Support/gemini-shell-bridge/agent-tasks.json`（`0600` 原子写）：

```json
{
  "version": 1,
  "tasks": {
    "20261227-024500-a1b2": {
      "task_id": "20261227-024500-a1b2",
      "conv_id": "sidebar.conversation.c_xxxxxxxxxxxx",
      "dir": "/Users/<user>/Code/demo",
      "role": "代码审查",
      "status": "completed",
      "cleanup_policy": "ttl:30m",
      "created_at": 1798310700.0,
      "finished_at": 1798310920.0,
      "last_active_at": 1798310920.0,
      "delete_after": 1798312720.0,
      "cleaned_at": null,
      "result_path": "/Users/<user>/.gsb/tasks/20261227-024500-a1b2/result.md",
      "runner_pid": 48120
    }
  }
}
```

**三条不可突破的安全红线**：
1. **白名单精确匹配**：只允许删除 `agent-tasks.json` 账本中记录且 `conv_id` 精确匹配（`sidebar.conversation.c_...`）的条目，**绝不按标题模糊匹配删对话**。
2. **绝不打断用户当前阅读**：删除前校验目标行不是当前选中会话（`!AXSupport.isConversationRowSelected`），若用户正打开它查看，跳过本轮等下次 GC。
3. **仅删除侧边栏临时会话，保留交付产物**：默认保留 `~/.gsb/tasks/<task_id>/result.md`（磁盘占用极小且方便追溯），只有显式传 `--purge-files` 时才一并清理本地任务目录。

### 4.2 三层互补清理策略

| 层级 | 触发时机 | 适用场景 |
|---|---|---|
| **L1：任务级策略（`cleanup` 参数）** | `after_done`：任务回收完 `result.md` 立刻删除；<br>`ttl:<时长>`（默认 `30m`）：完成后记 `delete_after = finished_at + ttl`；<br>`keep`：永久跳过 GC。 | 一次性审查/查询用 `after_done`（零残留）；可能需要追问的开发任务用默认 `ttl:30m`。 |
| **L2：调用方显式清理（`close` / `cleanup`）** | 宿主 Agent 验收完结果、确认不再追问时主动调用 `close(task_id)`，或人类随时跑 `gsb agent cleanup --all-done`。 | 仿 Codex `close_agent` / Antigravity `manage_subagents`，即用即清、零等待。 |
| **L3：常驻后台自动 GC（`ApproverEngine`）** | 常驻 `ApproverEngine` 每 5 分钟轻量检查一次 `agent-tasks.json`：发现 `status ∈ {completed, failed, timed_out, cancelled}` 且 `now >= delete_after` 且 `cleaned_at == nil` 的条目，在 Gemini 空闲且拿到 `UiAutomationLock` 时自动静默删除。 | 兜底保障：即便调用方中途退出或忘记调用 `close`，30 分钟后侧边栏依然干干净净。 |

### 4.3 侧边栏单条对话的 AX 删除路径（已实机验证）
经本机只读 AX 探针验证，Gemini 侧边栏每个会话按钮（`AXButton[id=sidebar.conversation.c_xxx]`）均原生支持 `["AXShowMenu", "AXPress"]`：
1. 获取 `UiAutomationLock`，记录当前活动视图（`captureActiveViewWithoutTogglingSidebar`）；
2. 在侧边栏可见行（必要时滚动定位）找到精确 `AXIdentifier == conv_id` 的按钮，且确认 `!isConversationRowSelected`；
3. 对按钮执行 `AXShowMenu`，在弹出的 `AXMenu` 中查找标签含 `删除` / `Delete` 的 `AXMenuItem` 并 `AXPress`；
4. 若弹出二次确认 `AXSheet` / `AXDialog`，点击确认删除按钮（如 `action-button-1` 或含 `删除` / `Delete` 的主按钮），等待该 `conv_id` 行消失；
5. 标记账本 `cleaned_at = now`，恢复视图并释放 `UiAutomationLock`。

---

## 5. 与现有 GSB 能力的深度联动

1. **无缝复用 MCP 预注册列表**：
   - `spawn` 构造首条提示词时，读取 `McpPreregisterStore` 已启用的 MCP 列表（保底强制包含 `Gemini Shell Bridge`），统一前置为 `@Gemini Shell Bridge @<其他已启用MCP> ...`；
   - 新建 `conv_id` 捕获成功后，立即在 `McpPreregisterStore` 中标记该会话已按最新 epoch 注册，后续 `send` 追问时 `SafeTurnDispatcher` 不会重复注入。
2. **后台毫秒级自动审批护航**：
   - 派发后立即切回用户原本会话，新任务在后台跑工具触发的确认卡片由常驻 `ApproverEngine` 的 `bgSweepQueue` 自动秒批，无需单独维护第二套审批逻辑。
3. **防息屏保活与异常韧性**：
   - `agent_runner.py` 后台守护进程存活期间拉起 `caffeinate -i -w <runner_pid>` 防止长任务中途系统休眠，进程退出自动释放；
   - 心跳文件 `.alive` 每 15s 刷新；若检测到 Gemini 侧边栏该会话已从「进行中」变为静止但 `result.md` 尚未写入 `DONE`，最多自动补发 1 次温和续写提醒（防模型长回复中途截断）。
4. **多 Harness 一键分发与极薄 Skill**：
   - MCP Server 本体唯一（`~/.local/bin/gsb agent mcp`），通过 `gsb agent setup` 自动探测并写入 Antigravity / Claude Code / Codex / Cursor 各自配置；
   - 配套精简 `skills/gsb-agent/SKILL.md`（约 53 行）专管「何时派单 + 异步复查节奏 + 用完调 `close` 清理」，不与 MCP schema 重复。

---

## 6. 任务交付与 `result` 交互契约（File-based Handoff）

> **零空格短路径 + 零污染目标仓库**：任务目录集中存放在 **`~/.gsb/tasks/<task_id>/`**（目录权限 `0700`，绝对路径如 `/Users/<user>/.gsb/tasks/<task_id>/result.md`）。
> - **为什么不放 `~/Library/Application Support/...`**：`Application Support` 中间带空格，大模型通过 `shell.exec` 执行重定向写入时极易漏加引号写歪路径；改用 `~/.gsb/tasks/` 全程零空格、路径极短、重启不丢且目标 git 仓库 `git status` 永远 100% 干净（旧任务磁盘目录默认按 7 天自动清理）。
> - **为什么靠 `shell.exec` 写 `result.md`（而非新增专用 MCP 工具或抓气泡）**：
>   1. **不污染日常工具面**：不在 `Gemini Shell Bridge` 里塞普通对话用不到的任务专用工具；
>   2. **高保真与增量容错**：直接写本地文件 100% 保留原始 Markdown 与代码块（不依赖易虚拟化折叠/截断的 SwiftUI 聊天气泡），且支持长任务分阶段追加写入；
>   3. **停笔未落盘兜底**：若监控检测到 Gemini 侧边栏会话已结束生成但 `result.md` 仍缺少末行 `DONE`，自动补发 1 条短指令提醒它把结论写入 `~/.gsb/tasks/<task_id>/result.md` 并补 `DONE`。

- **写入侧（Gemini Subagent → `result.md`）**：
  - 首行：`status: ok | partial | blocked`
  - 正文：结构化 Markdown（结论 / 改动 / 验证 / 遗留）
  - 末行：独占一行 `DONE`（确定性结束哨兵）
- **读取侧（`gsb-agent` MCP `status(task_id)` → 宿主 Agent）**：
  - `result.md` **≤ 24 KB**：全文直接放进返回 JSON 的 `result` 字段内联返回，零二次读文件；
  - **> 24 KB**：内联返回前 16 KB + `truncated: true` + `result_path`，防撑爆宿主上下文，由宿主按需分段 `read_file`；
  - 即使 `cleanup="after_done"` 立刻删除了 Gemini 侧边栏临时对话，磁盘上的 `result.md` 仍保留供随时回查。

---

## 7. 模块规划与分阶段落地

### 新增 / 改动文件清单（预计总增量 ~850 行）
1. **`app/Sources/AgentDispatcher.swift`**（~320 行）：
   - 实现 `agent-dispatch`、`agent-send`、`agent-delete`、`agent-probe` 四个 Swift 子命令；
   - 复用 `AXSupport`、`UiAutomationLock`、`McpPreregisterStore` 实现非抢焦发新对话、可选切模型、差集捕获 `conv_id`、以及 `AXShowMenu` 精确删对话。
2. **`app/Sources/ApproverEngine.swift`**（+40 行）：
   - 新增 5 分钟轻量定时 GC：读取 `agent-tasks.json`，对到期且非当前查看的已结束 `conv_id` 调用 `AgentDispatcher.deleteConversation(...)` 并写回 `cleaned_at`。
3. **`src/agent_runner.py`**（~320 行）：
   - 账本管理（`agent-tasks.json` + `agent-config.json`）、`caffeinate -i -w` 保活、后台守护进程（`spawn` / `send` / `status` / `close` / `cleanup`）、`.alive` 心跳与 1 次中途续跑兜底。
4. **`src/agent_mcp.py`**（~160 行）：
   - 极简零依赖 stdio JSON-RPC MCP Server（`gsb-agent`），暴露 `spawn`、`send`、`status`、`close`、`cleanup`，默认纯异步秒返（~3s 返回 `running`），终态推送 `notifications/message` 前向兼容。
5. **`src/cli.py`**（+100 行）：
   - 接入 `gsb agent run | send | status | close | cleanup | config | mcp | setup`。
6. **`skills/gsb-agent/SKILL.md`**（~40 行）：
   - 精炼规范，指导外部 Agent 何时派单、异步复查节奏、何时传 `cleanup="after_done"`、以及验收后及时 `close`。
7. **`tests/test_gsb_agent.py`**（~180 行）：
   - 覆盖账本并发原子读写、三层清理策略（`after_done` / `ttl` / `keep`）、`DONE` 哨兵解析、MCP 纯异步协议与终态通知、`setup` 配置写入（含空 JSON 防护）。

### 实施顺序
1. **Phase 1（Swift AX 原语实测）**：先实现 `AgentDispatcher.swift` 的 `agent-dispatch`、`agent-send`、`agent-delete` 并实机验证“后台发新任务 → 捕获 `conv_id` → 切回原页 → `AXShowMenu` 精确删除该条对话”。
2. **Phase 2（Python 编排 + 保活 + GC）**：实现 `agent_runner.py`、`agent_mcp.py`、`cli.py` 子命令与 `ApproverEngine` 定时 GC。
3. **Phase 3（Skill + 一键 `setup` + 全量测试 + PR）**：补齐 `skills/gsb-agent/SKILL.md`、单测、文档，实机端到端跑通 `gsb agent run` → 回收 → 自动清理，最后开 PR 并用我们自己刚建好的 `gsb agent` 自举审查它自己！
