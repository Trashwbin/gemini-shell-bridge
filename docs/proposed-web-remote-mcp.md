# Gemini Web 远程 MCP：OAuth 认证与短期出站转发（提案）

> **状态声明：提案，尚未实现，尚未与真实 Gemini Web 完成授权或远程调用联调。本文所有端点、协议细节与交互流程均属设计参考，不代表当前 Gemini Shell Bridge（v1.3.0）已提供远程 MCP、公网 relay 或 OAuth 服务。**

## 1. 目标与非目标

本提案探索**独立于前两份 Gemini App 侧 URL 绕行方案的第三条路线**：让 Gemini Web（浏览器/云端模型）通过一条经过 OAuth 认证的公网远程 MCP 通道，调用用户本机 Mac 上运行的真实 Gemini Shell Bridge（GSB）。

### 1.1 核心目标与已知前提
- **目标**：使 Gemini Web 后端模型能够按需调用本机 GSB；Mac 端不开放任何公网入站端口；公网入口受 OAuth 保护并由本机租约显式控制开关。
- **已观察到的界面入口**：在当前账号的 Gemini Web 自定义 MCP 弹窗中，可见“MCP 服务器网址”以及展开后的可选 `OAuth 客户端 ID` / `OAuth 客户端密钥` 字段。这仅说明界面提供 OAuth 配置位，**客户端是否支持自动动态注册（DCR）、密钥是否必填、实际回调地址与 MCP 协议版本均未验证**，绝不能将界面存在等同于已互通。

### 1.2 明确非目标与边界
- 本方案**不替代或删除**现有 `encodedUrls`，也不对 Web 端是否允许或禁止明文 URL 做任何断言；
- 不将 `get_shell_link`、短期链接与 OAuth 混成同一条 App 路径；
- 不是远端 VM 执行代管，也不是把 Gemini 临时沙箱当作中转站，且不属于本轮实现范围。

## 2. 角色划分与文本架构图

### 2.1 核心角色
- **Gemini Web 后端**：作为 HTTPS 远程 MCP 客户端，向公网 relay 发起 OAuth 授权与 MCP 请求；
- **自托管公网 Relay**：固定域名 + 可信 TLS，终止 HTTPS、承担 OAuth 资源服务器与远程 MCP 入口职责，**自身绝不执行任何 shell 命令**；
- **Mac Connector**：运行在用户 Mac 侧的出站客户端，主动向 relay 建立出站 WSS 长连接；持有独立的 device 凭据，与 Web 侧 OAuth 凭据严格隔离；
- **本地 MCP Dispatcher / Helper / TerminalManager**：本机既有终端会话管理与执行核心。

需要明确边界：**OAuth 只是门锁，relay 网址只是路径，二者都不是网络隧道本身**；只有当 Mac Connector 主动建立的出站长连接在线时，relay 才有目标可转发。

### 2.2 文本架构图

```text
+-----------------------------------+
| Gemini Web 后端 (HTTPS MCP 客户端) |
+-----------------+-----------------+
                  | HTTPS + OAuth Bearer (Streamable HTTP /mcp)
                  v
+-----------------------------------+
| 自托管公网 Relay (固定域名 / TLS)  |  <-- OAuth 资源服务器 + MCP 入口（不执行 shell）
+-----------------+-----------------+
                  ^ 主动出站 WSS 长连接 (独立 device 凭据；Mac 无入站端口)
                  |
+-----------------+-----------------+
| Mac Connector (默认关闭，短租约开启)|
+-----------------+-----------------+
                  | 本地 IPC
                  v
+-----------------------------------+
| 共享 MCP Dispatcher               |  <-- 与本地 stdio MCP 共用同一层分发
+-----------------+-----------------+
                  |
                  v
+-----------------------------------+
| Helper / TerminalManager          |  <-- 唯一会话 owner
+-----------------------------------+
```

## 3. MCP / HTTP 交换边界

### 3.1 共享分发层与单一会话 Owner
建议将当前 stdio MCP 的请求分发抽离为共享的 **MCP Dispatcher**，使本地 stdio 适配器与远端 WSS 适配器共用同一 `Helper / TerminalManager` 实例，避免出现第二个会话 owner 导致 PTY 生命周期或资源配额分裂。

### 3.2 传输层与工具暴露策略
- **传输协议**：relay 面向 Web 暴露 Streamable HTTP 单入口（例如 `/mcp`，按请求返回 JSON 或请求级 SSE）。现仓库 stdio 实现标称协议版本 `2024-11-05`，但**不得假设 Gemini Web 的实际协议版本**，应在 `initialize` 阶段按实测规范协商。
- **渐进暴露工具**：保持工具列表稳定，初期仅暴露只读探针（如 `ping` 或最小化 `system.info`）；端到端验证通过后再接入 `shell.exec` / `shell.write`。
- **离线即拒与并发模型**：Mac 离线时 relay 必须立即返回明确错误，**不排离线队列，绝不把 Mac 离线伪装成“稍后执行”**。每个 MCP 请求通过 `request id` 映射到出站 WSS 通道，支持多请求并发 pending；命令执行沿用既有 `running` + `sessionId` 返回合同。大图与无界 base64 负载不作为远程通道默认能力，应显式限制体积。

## 4. OAuth 认证参考设计（非实测结论）

以下端点与流程均为**示意，具体协议字段以实测抓包与规范为准**：

- **发现与核心端点（示意）**：
  - 受保护资源元数据：`GET /.well-known/oauth-protected-resource`
  - 授权服务器元数据：`GET /.well-known/oauth-authorization-server`
  - 授权端点：`GET /oauth/authorize`（强制授权码模式 + PKCE `S256`）
  - 令牌端点：`POST /oauth/token`（签发短期 access token 与可轮换、可撤销的 refresh token，资源/受众严格限定到当前 relay）
  - 可选端点：动态客户端注册 `POST /oauth/register`（DCR）与令牌撤销 `POST /oauth/revoke`
- **双路径兼容与待抓包项**：同时预留“手动预注册 `client_id`/`client_secret`”与“DCR 自动注册”两条路径，实际启用哪条待在真实弹窗中抓一次授权请求后确定。首次实测需重点记录：`redirect_uri`（不预先编造 Google 回调地址）、`client_id`、PKCE 参数、`resource`/scope 字段以及客户端认证方式（Basic 还是 body）。
- **单所有者与最小权限**：授权服务器仅服务本机唯一所有者，严禁开放任意第三方注册；scope 至少拆分只读探针（如 `mcp:probe`）与终端执行（如 `mcp:shell`），默认优先最小权限。

## 5. 本地开关与租约生命周期

**relay 常驻在线绝不等于本机 shell 常开。**

- **默认关闭 + 短租约开门**：Mac Connector 默认处于关闭状态，仅在用户本机显式开启时建立出站 WSS，并绑定短租约（示例 5–15 分钟）。租约到期后立即停止接收新请求，并按既定策略回收该租约期间启动的活跃会话。
- **固定配置与双生命周期解耦**：用户在 Gemini Web 中配置好的远程 MCP URL 可长期保留，下次需要时只需在本机重新开门即可恢复连通。OAuth access/refresh token 的有效期与本机租约相互独立——OAuth 令牌可随时撤销，但最终命令能否到达本机始终受本地开关约束。
- **入口待定**：从本机现有工具或菜单触发短租约的具体 CLI/交互入口待后续验证，本文不提前冻结。

## 6. 失败、重放与安全边界

### 6.1 认证刷新与非幂等防重放
必须严格区分 **OAuth 自动 refresh** 与 **工具调用重放**：access token 过期时只允许刷新令牌并重新鉴权，**严禁对已派发到本机的非幂等 `shell.exec` / `shell.write` 做自动重发**。
- **派发前失败**（如 Mac 离线或未送达出站连接）：返回明确未执行错误；
- **派发后断线**（请求已送达但响应丢失）：结果只能标记为 `unknown`，不允许跨断线重放或自动重试，同样不设任何离线队列。

### 6.2 信任边界、审批与运维防护
- **明文边界与日志最小化**：公网 relay 作为 HTTPS/WSS 终止点属于可信明文边界；日志必须最小化，严禁落盘 OAuth secret、明文 bearer token、命令敏感参数或输出内容。若日后要求 relay 零可见，需另行设计端到端加密，本提案暂不引入。
- **本地审批隔离**：来自远程 Web 的调用默认需要本机人工确认，除非用户显式授予本次租约全权；**现有 App 侧的 auto-approver 绝不能因开启 relay 而自动演变为 Web 全权放行**。
- **基础安全要点**：全链路可信 TLS、按 IP/令牌限速、支持一键撤销与密钥轮换、服务端仅以单向 hash 存储令牌与密钥。

## 7. 实测顺序、验收路径与未决项

建议严格按以下顺序推进联调与验收：

1. **公网与 OAuth 联调**：部署带可信 TLS 的 relay 与 OAuth 发现/授权端点，在 Gemini Web 弹窗填入服务器网址；抓包观察真实 `authorize` / `token` 请求，确认留空走 DCR 还是必须手填预注册 client ID/secret；
2. **只读 Smoke 验证**：仅暴露 `ping`（或最小只读探针），验证端到端 `tools/list` 与 `tools/call`；
3. **异常与边界验证**：依次验证 Mac 离线拒单、中途断线、租约过期回收、令牌撤销、access token 刷新及多请求并发；
4. **启用 Shell 验收**：接入 `shell.exec` / `shell.write`，验证短命令、交互式 `write`、输出截断、超时、`unknown` 结果语义及无非幂等自动重放。

**当前完全未测的外部约束**：真实 Gemini Web 后端的请求 timeout、工具参数与响应体积上限、OAuth 回调细节以及自定义证书信任策略均尚未实测，在拿到真实抓包前一律视为未决项。

本提案解决的是 **Gemini Web 经公网 OAuth 认证接入本机 MCP 的远程通路问题**，与方案一（App 侧免转码中转 URL 值）及方案二（App 侧经远端 VM 的短期 HTTP shell 入口）定位各自独立、互不替代。
