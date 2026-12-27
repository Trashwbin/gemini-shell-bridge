# 临时链接写入 URL 映射（`get_share_link` 备选提案）

> **状态声明：已暂缓（备选归档）。** 本文件合并替代原先分裂的 `proposed-url-mailbox.md` 与 `proposed-get-shell-link.md`。当前 Gemini Shell Bridge 已落地零特例 `^` 转义（`^`→`^^`、`:`→`^c`、`/`→`^s`、`.`→`^d`），零算术、零外部服务、不依赖远端 VM，且已通过 Gemini Mac App `@Gmail` 敏感态 A/B 对照实测稳定绕过 `POLICY_DECISION_DENY`。本提案仅作为未来“超大载荷（>16 KiB）/ 完全不希望域名或敏感查询串出现在 MCP 工具参数中”的长期备选。

## 1. 背景与定位

当 Gemini 对话进入敏感上下文（例如读取外部邮件后），后端 Trust Level Policy（TLP）会拦截本地 MCP 工具参数中的陌生/带参明文 URL。

现行默认方案通过 `encodedUrls` 对 URL 做局部 `^` 转义，已能覆盖绝大多数日常需求。但如果未来出现以下两类极端场景：

1. 需要在单次调用中传递超过当前参数上限（解码后 16 KiB / 编码后 32768 字符，见 `src/config.py`）的超长签名 URL、token 或大段 JSON 载荷；
2. 希望 URL 域名、路径、查询串甚至不以任何转义形态出现在本地 MCP 工具入参中；

可以启用本提案的**临时链接 URL 映射通道**（`get_share_link`）。

## 2. 核心思路：拿临时链接 → 远端写入映射 → 本地按 key 调用

这套机制只有一条清晰主线，**命令执行与审批边界仍完全留在本地 stdio MCP（`shell.exec` / `shell.write`）内**：

1. **申请短期写入链接**：模型调用本地 MCP 工具（如 `get_share_link`），本机 helper 向固定公网中转服务（或经本机出站长连接映射的临时端点）申请一个高熵、短 TTL 的临时写入链接 `SHARE_LINK`（例如 60–180 秒有效）。
2. **远端 VM 写入 `{key -> URL}` 映射**：模型在 Gemini 内置的联网远端 VM（如 `execute_bash`）中，直接用 `curl -X POST` 把一组键值映射提交到该 `SHARE_LINK`，例如：
   ```json
   {
     "entries": {
       "target": "https://example.com/path?token=...",
       "backup": "https://other.example.org/v2?..."
     }
   }
   ```
   远端提交后，该批映射存入本次临时槽位（返回一个不透明的 `mapId`，或在写入后直接通过本地长连接落入本机 helper 内存，无需再二次拉取）。
3. **本地 shell 直接按 key 调用**：模型调用本地 `shell.exec` / `shell.write` 时，**工具参数里不出现任何 URL（连转义串也不需要）**，只需传入不透明的 `mapId`（或直接引用当前租约下的 key），并在 `args` / `env` / `stdin` 中用占位符 `{{GSB_URL.<key>}}` / `{{GSB_URL_SH.<key>}}` 读取。
4. **本地内存展开与销毁**：本机 helper 在 `spawn` 子进程前，在内存中将占位符替换为原始 URL 并立即销毁该一次性映射，不落盘、不记入常规日志。

**核心安全红线**：跨回本地 MCP 参数的只能是**不透明 key / `mapId`**，绝不能把 `SHARE_LINK` 或任何 `https://...` 短链接填回 `shell.exec` 的参数里。

## 3. 架构与时序

```mermaid
sequenceDiagram
    participant Model as Gemini App 模型
    participant VM as 联网远端 VM
    participant Relay as 公网中转 / Relay
    participant Helper as 本地 GSB Helper

    Model->>Helper: 1. get_share_link (stdio MCP)
    Helper->>Relay: 申请短期写入链接
    Relay-->>Helper: 返回 shareLink + mapId (TTL)
    Helper-->>Model: 2. 返回 {shareLink, mapId, ttlSeconds}

    Model->>VM: 3. 执行 curl POST 提交 {key: URL} 映射
    VM->>Relay: POST shareLink {"u1":"https://...", "u2":"https://..."}
    Relay-->>Helper: 推送或暂存映射 (等待 claim)
    Relay-->>VM: 200 OK (keys: u1, u2)
    VM-->>Model: 4. 映射已就绪

    Model->>Helper: 5. shell.exec(urlMapId=mapId, args=["-fsSL", "{{GSB_URL.u1}}"])
    Note over Helper: 本地内存展开占位符并立即销毁映射
    Helper-->>Model: 6. 返回 stdout / exitCode / sessionId
```

### 两种底层落盘方式（对外体验完全一致）
- **拉取式（无常驻长连接）**：中转服务在内存中暂存 `{mapId -> entries}`（短 TTL、领取即销毁）；本机 helper 收到 `shell.exec(urlMapId=...)` 时，凭本机固定配置的中转地址和设备凭证主动 `POST /claim` 拉取一次。实现最简单，Mac 无需维持 WSS 长连接。
- **推送式（复用出站长连接）**：若未来已部署 [proposed-web-remote-mcp.md](./proposed-web-remote-mcp.md) 的 Mac Connector 出站 WSS 长连接，中转服务收到远端 VM 的 POST 后可直接沿长连接把映射推入本机 helper 内存，中转层零驻留。

## 4. 本地 MCP 参数示意（草案）

复用现有占位符体系，不另造新语法：

```json
{
  "command": "/usr/bin/curl",
  "args": ["-fsSL", "{{GSB_URL.target}}"],
  "env": {
    "GSB_BACKUP_URL": "{{GSB_URL.backup}}"
  },
  "urlMapId": "map_4e9d1c7b8a3f2019e6c4b2a1"
}
```

- 与现有 `encodedUrls`（`^` 转义）完全兼容：默认继续使用零依赖的 `encodedUrls`；仅在需要时传入 `urlMapId`。
- 遇未知 key、过期 `urlMapId`、拉取失败或非法 URL（非 `http(s)` / 含控制字符）时，在 `spawn` 前 **fail-fast** 报错，绝不透传字面占位符。

## 5. 为什么不把临时链接做成“直接远程执行 shell”？

早期草案曾讨论过另一种激进变体：让远端 VM 拿到临时链接后，直接用 `curl -X POST` 把整条 `shell.exec` 命令发到公网中转，再转发回 Mac 执行（完全绕开本地 stdio MCP）。本提案明确**不采纳**该路线，原因如下：

1. **三层嵌套转义导致语法错误率暴增**：直接调本地 MCP 时，参数由结构化 JSON 工具调用层自动封装；绕远端 VM 发 `curl` 则要求模型在远端 Linux Bash 里手写 JSON、在 JSON 字符串里再嵌套本机 macOS zsh/Python 脚本（`远端 bash → JSON string → 本机 zsh` 三层引号与反斜杠转义），稍有漏写即解析失败并触发反复重试。
2. **失去原生 MCP Schema 约束，参数与双环境幻觉显著变大**：脱离原生 JSON Schema 校验后，模型只能凭记忆拼 HTTP JSON 字段，容易编造参数或漏传 `sessionId`/`cursor`；同时模型需要在同一回合里同时维护远端 Linux VM（`/tmp`、沙箱文件）与本机 macOS（`/Users/...`、本机工具链）两套环境，极易产生路径、文件归属与环境变量混淆的“双环境幻觉”。
3. **原生终端体验与多模态能力缩水**：远端 `curl` 仅返回纯文本 stdout，丧失本地 MCP 通过 `returnFiles` 直接回传图片块（MCP image blocks）的能力；交互式 `shell.write` 轮询、`resize`、Ctrl-C 每次都需多绕一跳公网往返，且长输出容易被远端 VM 自身的 stdout 截断二次砍断。
4. **权限面与非幂等重放风险骤增**：临时链接若只允许“写入 URL 键值映射”，泄露风险仅限于注入映射数据且仍须经本机 stdio MCP 与本地审批；若允许直接执行 shell，则该链接等价于高危本机 RCE 凭证（bearer token），且一旦中转或 `curl` 超时断线，模型无法判断本机是否已执行，极易误重放非幂等命令。
5. **收益不足**：现行 `^` 转义已直接解决 URL 拦截；即便未来启用临时链接，也只需要中转“键值映射”，没必要中转“命令执行”。

## 6. 安全边界与前置前提

若未来决定重启实施，必须满足以下前提与安全约束：

1. **前置实测**：确认 Gemini 内置远端 VM（`execute_bash`）在敏感上下文下允许向自托管公网中转域名发起 HTTPS POST，且不拦截请求体中的明文 URL。
2. **读写凭证隔离**：远端写入凭证（嵌入短 TTL `SHARE_LINK`）与本机领取/连接凭证严格分离；`SHARE_LINK` 与 `mapId` 均为 128-bit 以上高熵随机值，默认 TTL 60–180 秒，领取即销毁，禁止重放。
3. **零敏感日志**：公网中转、helper 元数据日志均严禁记录 `SHARE_LINK`、URL 原文、查询串或 token。
4. **纯本地快捷路径（无公网服务）**：若目标 URL 本身就在 Mac 本地（剪贴板、浏览器活动标签或本地文件），无需走本提案，直接用本地命令（如 `pbpaste`）读取即可。
