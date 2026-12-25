# get_shell_link：经联网远端 VM 的短期 HTTP shell 入口（提案）

> **状态声明：本文件仅为探索性设计提案，尚未实现，不代表当前 Gemini Shell Bridge（v1.3.0）已支持 `get_shell_link` 工具、公网 relay 或任何 HTTP 执行入口。**

## 1. 问题与整体思路

当前模型已经能够通过本地 stdio MCP 调用 Gemini Shell Bridge（`shell.exec` / `shell.write`），但一旦工具参数中出现长或复杂的明文 URL，就会触碰 Gemini App 宿主限制，不得不依赖 `encodedUrls` 做 base64url 转码。

本提案探索另一条路径：在本地 MCP 中新增 `get_shell_link` 工具。模型先调用本地 `get_shell_link`，由本地 bridge 通过固定公网 relay 申请一个短期随机链接（`SHELL_LINK`）；随后模型在**自己内置的联网远端 VM shell 工具**里，用 `curl` 直接向该 `SHELL_LINK` 发送 JSON 请求。请求经公网 relay 与本机 Mac 主动建立的长连接转发到本地 helper，并复用现有 `TerminalManager` 终端会话执行，结果原路经 `curl` 标准输出返回给 Gemini App。

这样，原始 `TARGET_URL` 只留在远端 VM 发出 HTTP 请求的命令/JSON 中；本地 MCP 调用本身只负责领取短期链接，不再背负 `encodedUrls`。

## 2. 角色划分与文本架构图

### 2.1 参与角色

- **Gemini App 模型**：编排调用，先向本地 MCP 申请短期链接，再在内置联网远端 VM 中发 HTTP 请求；
- **本地 `get_shell_link` MCP**：运行在本机的 stdio MCP Server，负责向本机 connector/helper 申请租约并返回短期链接与调用提示；
- **自托管公网 Relay**：固定域名 + HTTPS 服务，仅负责按短期租约路由并转发 HTTP 请求/响应，**自身绝不执行任何命令**；
- **Mac Connector**：运行在用户 Mac 侧的出站客户端，主动与公网 relay 维持出站 WSS/HTTPS 长连接。**默认关闭**，仅在用户本地显式允许时开启，且 **Mac 不开放任何入站监听端口**；
- **Helper / TerminalManager**：本机现有终端会话管理器，负责实际 spawn PTY、读写与会话清理。

需要明确的是：**Gemini 的临时远端 VM 只是发起出站请求的客户端**，通常没有稳定公网地址且随时回收，不能充当常驻中转站，因此需要独立、固定域名的自托管公网 relay。

### 2.2 文本架构图

```text
  +--------------------+
  |  Gemini App 模型   |
  +----+----------+----+
       |          |
  (1) stdio MCP   | (2) 内置远端 VM shell (curl POST SHELL_LINK, 含原始 TARGET_URL)
       v          v
+--------------+  +-----------------------+
| 本地 MCP:    |  | Gemini 联网远端 VM    | (仅作客户端，无稳定公网地址)
|get_shell_link|  +-----------+-----------+
+------+-------+              | HTTPS POST SHELL_LINK
       | 申请租约              v
       |          +-----------------------+
       |          | 自托管公网 Relay       | (固定域名/HTTPS，仅转发不执行)
       |          +-----------+-----------+
       |                      ^ 主动出站 WSS/HTTPS 长连接 (Mac 无入站端口)
       v                      |
+-----------------------------+-----------+
| Mac Connector (默认关闭，需本地显式开启) |
+---------------------+-------------------+
                      | 本地 IPC
                      v
+-----------------------------------------+
| 本地 Helper / TerminalManager (既有会话) |
+-----------------------------------------+
```

## 3. 端到端时序与工具引导

```text
模型                 本地 get_shell_link    公网 Relay        Mac Connector / Helper
 |                          |                  |                        |
 |-- get_shell_link(300s) ->|                  |                        |
 |                          |-- 注册短期租约 -->|                        |
 |<-- {shellLink, hint} ----|                  |                        |
 |                                             |                        |
 |-- [远端 VM] curl POST SHELL_LINK ---------->|                        |
 |   {"op":"exec","command":"/usr/bin/curl",   |-- 经既有出站连接转发 -->|
 |    "args":["-fsSL","TARGET_URL"],...}       |                        |-- TerminalManager 执行
 |                                             |<-- stdout/exitCode ----|
 |<-- curl 输出 (JSON 结果回到 Gemini App) -----|                        |
```

**关键设计点**：本地 `get_shell_link` 并不感知 Gemini App 远端 VM 的存在，也无法替模型发起远端请求；因此必须依赖 **MCP server instructions** 与 **`get_shell_link` 工具 description**，清晰提示模型拿到 `SHELL_LINK` 后应在联网远端 VM 的 shell 工具里使用 `curl`（并可附带精简的调用模板）发起请求，切勿再把该链接或目标 URL 塞回本地 MCP 参数。

## 4. 建议契约（示意，尚未冻结）

为降低初期复杂度，建议分阶段演进，以下 HTTP JSON 仅作示意：

1. **一期仅支持 `exec`**：`POST SHELL_LINK` 携带 `{"op":"exec","command":"/usr/bin/curl","args":["-fsSL","TARGET_URL"],"cwd":"...","yieldMs":10000}`；
2. **二期同租约扩展 `write`**：在同一未过期租约下支持 `{"op":"write","sessionId":"ses_...","chars":"...","signal":"...","resize":{"cols":120,"rows":36},"yieldMs":300}`，并沿用空 `chars` 轮询新输出/退出状态的语义；
3. **返回语义对齐**：响应字段对齐现有 `shell.exec` / `shell.write`，包含 `ok`、`status`（`running`/`exited`/`signaled`/`timed_out`）、`sessionId`、`exitCode`、`signal`、`cursor`/`nextCursor`、`output` 及结构化错误信息；
4. **负载边界**：大图或大体积 base64 媒体文件不适合走这条 HTTP 中转链路，初期应明确限定为文本输出与合理的请求/响应体大小上限。

## 5. 安全边界与失败语义

`SHELL_LINK` 在有效期内等价于**短期本机 shell 执行凭证**，必须按高敏感能力令牌（bearer capability）防护：

- **访问与生命周期控制**：高熵不可猜测路径/令牌（支持一次性或短租约模式）、全程 TLS、短 TTL（如 180–300 秒）、请求速率限制、本机默认关闭且需显式本地批准开启，支持随时一键撤销与密钥轮换；
- **最小留痕**：公网 relay 与本机日志均不得记录完整 `SHELL_LINK`、命令参数、环境变量、stdin 或输出中的敏感内容；
- **租约到期清理**：TTL 到达或手动撤销后，relay 立即停止接收新请求，同时本地 helper 回收该租约期间启动的活跃终端会话，避免孤儿进程残留；
- **失败与幂等语义**：
  - **无离线队列**：不做命令排队或延迟执行；
  - **Agent 离线**：Mac Connector 未连接时，relay 直接返回 `503 Service Unavailable`，明确语义为“未派发（not dispatched）”；
  - **已派发但响应丢失**：若请求已送达本机但在回传途中连接中断，最终状态对调用方为 `unknown`；由于 `exec` 与 `write` 均非幂等操作，客户端与 relay **绝不自动重试**；
  - **职责隔离**：relay 只做认证转发与背压控制，绝不在云端解析或执行命令。

## 6. 关键未决项与实测清单

在决定是否投入实现之前，必须先完成以下实测与验证：

1. **首要阻塞实测**：验证 Gemini App 内置的联网远端 VM（如 `execute_bash`）是否允许在命令中直接使用普通明文 URL 与 `curl`。只有这一前提成立，本方案才有价值；若远端 VM 侧同样统一拦截 URL，则发放 `SHELL_LINK` 本身就失去交付意义；
2. **出站连通性**：确认远端 VM 能否稳定访问自托管公网 relay 域名及 HTTPS 端口（排查代理、防火墙或域名限制）；
3. **输出截断与超时边界**：验证长输出在远端 VM `curl` 返回与模型上下文中的截断表现，以及 relay / `curl` / `yieldMs` 三层超时的协同策略；
4. **TTL 到期会话回收**：验证租约过期或撤销时，交互式子进程进程组能被可靠终止且不影响其它本地会话。

## 7. 非目标与方案一的区别

- **明确非目标**：本方案**不包含 OAuth**，也不是面向 Web 端的远程 MCP 接入协议；它只是 Gemini App 侧的短期 bearer 能力入口。
- **与方案一（`proposed-url-mailbox.md`）的区别**：方案一中转的是**静态 URL 值**，命令执行仍在本地 stdio MCP 内完成；本方案转发的是**命令执行控制流与输出流**，绕开本地 MCP 参数限制的同时引入了更高的远程执行安全等级与连接维护成本。
