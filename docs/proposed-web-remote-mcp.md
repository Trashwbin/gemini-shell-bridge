# Gemini Web 远程 MCP：OAuth 认证与短期出站转发（提案）

> **状态声明：提案，尚未实现，尚未与真实 Gemini Web 完成授权或远程调用联调。** 本文协议边界已对齐 [gemini-app-mcp-reverse-analysis.md](./gemini-app-mcp-reverse-analysis.md) 中已查明的 Gemini Cloud MCP 事实，但具体公网部署、Web 端回调行为与长连接策略仍属设计参考，不代表当前 Gemini Shell Bridge（v1.3.0）已提供远程 MCP、公网 relay 或 OAuth 服务。

## 1. 目标与非目标

本提案探索**与本机 URL 编码方案正交的独立演进方向**：让 Gemini Web（浏览器/云端模型）通过一条经过 OAuth 认证的公网远程 MCP 通道，调用用户本机 Mac 上运行的真实 Gemini Shell Bridge（GSB）。

### 1.1 核心目标与已知前提
- **目标**：使 Gemini Web 能够按需调用本机 GSB 终端；Mac 端不开放任何公网入站端口；公网入口受 OAuth 保护并由本机短租约开关显式控制。
- **已知前置事实**：
  1. 在 Gemini Web 自定义 MCP 弹窗中可见“MCP 服务器网址”以及展开后的可选 `OAuth 客户端 ID` / `OAuth 客户端密钥` 字段；
  2. 根据对 Gemini Mac App 客户端的逆向分析（见 [gemini-app-mcp-reverse-analysis.md](./gemini-app-mcp-reverse-analysis.md) 第 4.1 节），Gemini 侧 Cloud MCP 客户端已内置对 **Streamable HTTP**、**OAuth 2.1 + PKCE + DCR（动态客户端注册）** 以及协议版本 **`2024-11-05` 至 `2025-11-25`** 的支持，重定向前缀为 `https://oauth-redirect.googleusercontent.com/r/`，并明确拒绝 Legacy SSE 与非 OAuth 认证。
  3. **仍待 Web 端实测确认**：Gemini Web 后端是否与 Mac App 共享完全一致的 OAuth/DCR 行为、实际回调路径，以及 Gemini Web 是否对远程 MCP 入参执行相同的 `URL_POLICY_ENFORCEMENT` 策略。

### 1.2 明确非目标与边界
- 本方案**不替代或删除**现有的 `encodedUrls`（零特例 `^` 转义）；
- 不与 [proposed-share-link-url-map.md](./proposed-share-link-url-map.md)（面向 Gemini App 远端 VM 的临时链接 URL 映射）混为一谈，两者各自独立；
- 不是把 Gemini 临时沙箱当作中转站，且不属于本轮实现范围。

## 2. 角色划分与文本架构图

### 2.1 核心角色
- **Gemini Web 后端**：作为 HTTPS 远程 MCP 客户端，向公网 relay 发起 OAuth 授权与 Streamable HTTP MCP 请求；
- **自托管公网 Relay**：固定域名 + 可信 TLS，终止 HTTPS、承担 OAuth 资源服务器与远程 MCP 入口职责，**自身绝不执行任何 shell 命令**；
- **Mac Connector**：运行在用户 Mac 侧的出站客户端，主动向 relay 建立出站 WSS 长连接；持有独立的 device 凭据，与 Web 侧 OAuth 凭据严格隔离；
- **本地 MCP Dispatcher / Helper / TerminalManager**：本机既有终端会话管理与执行核心。

核心边界：**OAuth 只是门锁，relay 网址只是入口，二者都不是网络隧道本身**；只有当 Mac Connector 主动建立的出站长连接在线时，relay 才有目标可转发。

### 2.2 架构链路图

```mermaid
flowchart TD
    Web["Gemini Web 后端 (HTTPS MCP 客户端)"]
    Relay["自托管公网 Relay (固定域名 / TLS / OAuth 资源服务器, 不执行 shell)"]
    Connector["Mac Connector (默认关闭, 短租约开启)"]
    Dispatcher["共享 MCP Dispatcher (与本地 stdio MCP 共用)"]
    Helper["Helper / TerminalManager (唯一会话 Owner)"]

    Web -->|"HTTPS + OAuth Bearer (Streamable HTTP /mcp)"| Relay
    Connector -->|"主动出站 WSS 长连接 (独立 device 凭据, Mac 无入站端口)"| Relay
    Relay -.->|"经已建立 WSS 通道转发 MCP 请求"| Connector
    Connector -->|"本地 IPC"| Dispatcher
    Dispatcher --> Helper
```

## 3. MCP / HTTP 交换边界

### 3.1 共享分发层与单一会话 Owner
将当前 stdio MCP（`src/bridge_mcp.py`）的请求分发抽离为共享的 **MCP Dispatcher**，使本地 stdio 适配器与远端 WSS 适配器共用同一 `Helper / TerminalManager` 实例，避免出现第二个会话 owner 导致 PTY 生命周期或资源配额分裂。

### 3.2 传输层与工具暴露策略
- **传输协议**：relay 面向 Web 暴露 **Streamable HTTP** 单入口（例如 `/mcp`，按请求返回 JSON 或请求级 SSE，兼容 `MCP-Session-Id` / `Last-Event-ID`），不实现已被客户端拒绝的 Legacy SSE。协议版本在 `initialize` 阶段动态协商（覆盖 `2024-11-05` 至 `2025-11-25`）。
- **渐进暴露工具**：保持工具列表稳定，初期仅暴露只读探针（`system.info`）；端到端验证通过后再接入 `shell.exec` / `shell.write`。
- **离线即拒与并发模型**：Mac 离线时 relay 必须立即返回明确错误，**不排离线队列，绝不把 Mac 离线伪装成“稍后执行”**。每个 MCP 请求通过 `request id` 映射到出站 WSS 通道，支持多请求并发 pending；命令执行沿用既有 `running` + `sessionId` 返回合同。大图与无界 base64 负载不作为远程通道默认能力，应显式限制体积。

## 4. OAuth 认证参考设计

基于 MCP OAuth 规范与已观察到的 Gemini Cloud MCP 特征，relay 侧需提供：

- **标准端点**：
  - 受保护资源元数据：`GET /.well-known/oauth-protected-resource`
  - 授权服务器元数据：`GET /.well-known/oauth-authorization-server`
  - 授权端点：`GET /oauth/authorize`（强制授权码模式 + PKCE `S256`）
  - 令牌端点：`POST /oauth/token`（签发短期 access token 与可轮换、可撤销的 refresh token，受众严格绑定当前 relay）
  - 动态客户端注册与撤销：`POST /oauth/register`（DCR）与 `POST /oauth/revoke`
- **双路径兼容与首次抓包重点**：同时支持“DCR 自动注册”与“手动预注册 `client_id`/`client_secret`”。首次 Web 联调抓包重点核实：实际 `redirect_uri`（验证是否同为 `https://oauth-redirect.googleusercontent.com/r/...`）、`resource`/scope 字段及令牌端点的客户端认证方式（Basic 还是 body）。
- **单所有者与最小权限**：授权服务器仅服务本机唯一所有者，严禁向任意第三方开放注册；scope 至少拆分只读探针（`mcp:probe`）与终端执行（`mcp:shell`），默认最小权限。

## 5. 本地开关与租约生命周期

**relay 常驻在线绝不等于本机 shell 常开。**

- **默认关闭 + 短租约开门**：Mac Connector 默认关闭，仅在用户本机显式开启时建立出站 WSS，并绑定短租约（示例 5–15 分钟）。租约到期后立即停止接收新请求，并按既定策略回收该租约期间启动的活跃会话。
- **固定配置与双生命周期解耦**：用户在 Gemini Web 中配置好的远程 MCP URL 可长期保留，下次需要时只需在本机重新开门即可恢复连通。OAuth access/refresh token 生命周期与本机租约解耦——OAuth 令牌可随时撤销，但命令能否到达本机始终受本地开关约束。

## 6. 失败、重放与安全边界

### 6.1 认证刷新与非幂等防重放
严格区分 **OAuth 自动 refresh** 与 **工具调用重放**：access token 过期时只允许刷新令牌并重新鉴权，**严禁对已派发到本机的非幂等 `shell.exec` / `shell.write` 做自动重发**。
- **派发前失败**（Mac 离线或未送达出站连接）：返回明确未执行错误；
- **派发后断线**（请求已送达但响应丢失）：结果只能标记为 `unknown`，不允许跨断线重放或自动重试，不设离线队列。

### 6.2 信任边界、审批与运维防护
- **明文边界与日志最小化**：公网 relay 作为 HTTPS/WSS 终止点属于可信明文边界；日志严禁落盘 OAuth secret、明文 bearer token、命令敏感参数或输出内容。
- **本地审批隔离**：来自远程 Web 的调用默认需要本机人工确认，除非用户显式授予本次租约全权；**现有 App 侧的 auto-approver 绝不能因开启 relay 而自动演变为 Web 全权放行**。
- **基础安全要点**：全链路可信 TLS、按 IP/令牌限速、一键撤销与密钥轮换、服务端仅以单向 hash 存储令牌与密钥。

## 7. 实测顺序与未决项

建议按以下顺序推进联调：

1. **公网与 OAuth 联调**：部署带可信 TLS 的 relay 与 OAuth 元数据/授权端点，在 Gemini Web 弹窗填入服务器网址；抓包确认 DCR 与回调细节；
2. **只读 Smoke 验证**：先仅暴露 `system.info`，验证端到端 `tools/list` 与 `tools/call`；
3. **Web 端 URL 策略判别实验**：在 Web 端分别以明文 URL 与现行 `^` 转义 `encodedUrls` 调用一次只读探针，确认 Web 端是否执行与 Mac App 相同的 TLP URL 检查；
4. **异常与边界验证**：依次验证 Mac 离线拒单、中途断线、租约过期回收、令牌撤销、access token 刷新与多请求并发；
5. **启用 Shell 验收**：接入 `shell.exec` / `shell.write`，验证短命令、交互式 `write`、输出截断、`unknown` 结果语义及无非幂等自动重放。
