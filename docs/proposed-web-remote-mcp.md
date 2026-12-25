# Gemini Web 远程 MCP：Cloudflare Tunnel 与随机路径接入设计

> **状态声明：已定稿并进入实施（基于 2026-12-25 Gemini Web 真实联调抓包验证）。** 本设计通过本机 `cloudflared` 主动出站隧道暴露轻量 Streamable HTTP MCP 网关，与本地 Gemini Mac App（stdio MCP）共用同一个 `mcp_core` 分发层及本机唯一 `bridge_helper.py` / `TerminalManager`。

## 1. 目标、实测结论与设计边界

### 1.1 2026-12-25 Gemini Web 实测抓包结论
通过本机只读 Streamable HTTP 探针 + Cloudflare Quick Tunnel，已与真实 Gemini Web 完成端到端联调（`User-Agent: Google`，`clientInfo: {"name": "Gemini", "version": "1.0.0"}`）：
- **免 OAuth 直连可用**：Gemini Web 先探测 `/.well-known/oauth-protected-resource/<path>` 与 `/.well-known/oauth-protected-resource`，收到 `404`（未要求 `401` OAuth）后直接完成标准 Streamable HTTP 握手（`initialize` → `notifications/initialized` → `tools/list` → `tools/call`）；
- **协议与超时参数**：请求头携带 `Mcp-Protocol-Version: 2025-11-25`、`Accept-Encoding: gzip`、`Streamtimeoutms: 300000`（5 分钟）；支持 `GET` 返回 `405 Method Not Allowed`（无需服务端主动 SSE）；
- **每次调用均轻量重握**：实测 Gemini Web 在执行 `tools/call` 前会发起一次轻量 `initialize`，因此网关应保持轻量无状态并稳定回显 `Mcp-Session-Id`。

### 1.2 核心设计原则
- **共用同一本机终端**：本地 stdio（`src/bridge_mcp.py`）与远程 HTTP（`src/bridge_http.py`）共用 `src/mcp_core.py` 分发层，直连同一个 `exec.sock` 与唯一的 `TerminalManager`，不引入第二个会话 owner；
- **默认关闭、后台托管、随开随关**：仅在用户显式运行 `./gemini remote`（别名 `./gemini remotemcp`）时后台开启，随时可 `./gemini remote stop` 关门，零离线队列；
- **随机路径防扫描（免 CT 日志暴露风险）**：公网入口固定采用 `https://<host>/<256-bit-secret>/mcp` 格式；根路径 `/`、`/mcp` 及任意未知路径均返回 `404`，密钥比对使用 `hmac.compare_digest` 恒定时间比较，并支持 `--rotate` 一键轮换作废旧链接；
- **本地与远程明确区分**：
  - Server 名称：本地为 `Gemini Shell Bridge`，远程为 `Gemini Shell Bridge Remote`；
  - 图标：复用项目 [AppIcon.icns](../app/AppIcon.icns) 导出 PNG/ICO，通过 MCP `2025-11-25` 的 `serverInfo.icons` 及 `/favicon.png`、`/favicon.ico` 提供；
  - 响应标识：工具名保持 `system.info` / `shell.exec` / `shell.write` 一致，响应 JSON 附带 `"transport": "remote"`（本地为 `"local"`）以便区分与排障；
- **保留 OAuth 扩展位**：首版聚焦极简免 OAuth 随机路径方案；未来若需接入强制 OAuth 的客户端，可在同一 HTTP 网关上按 RFC 9728 增量扩展 `/.well-known/oauth-*`。

## 2. 架构链路图

```mermaid
flowchart TD
    Web["Gemini Web 后端 (Streamable HTTP / 2025-11-25)"]
    Edge["Cloudflare Edge (自动 TLS / Quick 或 Named Tunnel)"]
    CF["cloudflared (本机后台进程, 主动出站无入站端口, 清洗代理环境)"]
    HTTP["bridge_http.py (127.0.0.1:PORT / /<secret>/mcp / gzip / icon)"]
    Stdio["bridge_mcp.py (本地 Gemini Mac App stdio)"]
    Core["共享 mcp_core.py (JSON-RPC 分发 / 工具 schema / 响应封装)"]
    Helper["bridge_helper.py + TerminalManager (唯一本机终端 Owner / exec.sock)"]

    Web -->|"HTTPS POST /<secret>/mcp (Accept-Encoding: gzip)"| Edge
    CF -->|"主动出站 QUIC/HTTP2 隧道"| Edge
    Edge -.->|"转发请求"| CF
    CF -->|"localhost HTTP"| HTTP
    HTTP --> Core
    Stdio --> Core
    Core -->|"本地 Unix Socket"| Helper
```

## 3. 协议、安全与工程细节

1. **端点与路由**：
   - `POST /<secret>/mcp`：处理 MCP JSON-RPC（`initialize`、`notifications/*`、`ping`、`tools/list`、`tools/call`），动态回显客户端协商的 `protocolVersion` 与 `Mcp-Session-Id`；
   - `GET /<secret>/mcp`：返回 `405 Method Not Allowed`（`Allow: POST, DELETE, OPTIONS`）；
   - `DELETE /<secret>/mcp`：返回 `200 OK`；
   - `GET /favicon.png`、`GET /favicon.ico`：返回项目品牌图标（带 `ETag` 与缓存头）；
   - 其他一切路径（含 `/`、`/mcp`、`/.well-known/*`）：一律 `404`。
2. **传输优化**：
   - 响应体 `>= 4 KiB` 且请求携带 `Accept-Encoding: gzip` 时自动 gzip 压缩；
   - 拉起 `cloudflared` 时自动清理 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`，强制合并 `NO_PROXY=127.0.0.1,localhost,::1`，避免本机 Clash / Mihomo / sing-box 代理或 TUN 模式劫持回环流量。
3. **审计日志与状态持久化**：
   - 配置文件保存于 `~/Library/Application Support/gemini-shell-bridge/remote-config.json`（权限 `0600`），运行时状态（PID、端口、公网 URL、到期时间）保存于 `remote-state.json`（权限 `0600`）；
   - 审计日志写入 `~/Library/Logs/gemini-shell-bridge/remote.log`（受 `rotate_log` 5 MiB 轮转约束），仅记录时间戳、方法、工具名与脱敏命令摘要，**绝不记录完整 `<secret>` 路径、解码后 URL 或命令敏感输出**。
4. **生命周期与租约**：
   - 默认后台启动并常驻直至用户执行 `./gemini remote stop`；
   - 支持可选 `--ttl <duration>`（如 `2h`、`30m`），到期后由本机进程自动关闭 `cloudflared` 与 HTTP 服务；
   - 进程异常退出或停止时自动清理 `cloudflared` 子进程与状态文件，绝不向已断开的会话保留离线队列。

## 4. CLI 交互契约（`./gemini remote` / `./gemini remotemcp`）

```bash
# 默认：后台启动 Quick Tunnel（临时公网域名 + 256-bit 随机路径），打印状态并自动 pbcopy
./gemini remote
./gemini remotemcp              # 等价别名

# 状态、日志、轮换密钥、关停
./gemini remote status          # 查看运行状态与链接（同步展示在 ./gemini status 总览）
./gemini remote stop            # 立即关停隧道与本地 HTTP 服务
./gemini remote rotate          # 轮换 /<secret>/mcp 随机路径密钥，旧链接立即 404
./gemini remote logs            # 查看 remote.log 审计日志

# 固定域名模式（Named Tunnel，支持 --save 持久化后免重复传参）
./gemini remote --fixed --token <CF_TUNNEL_TOKEN> --url https://mcp.yourdomain.com --port 18765 --save
./gemini remote --fixed         # 复用已保存的固定域名配置
./gemini remote --fixed --tunnel <tunnel-name> --url https://mcp.yourdomain.com --port 18765

# 自备反代 / Tailscale Funnel / frp（仅启动本地 HTTP MCP，不拉 cloudflared）
./gemini remote --no-tunnel --port 18765 --url https://mcp.yourdomain.com

# 可选开关
./gemini remote --ttl 2h        # 2 小时后自动关闭
./gemini remote --fg            # 前台运行（便于调试）
./gemini remote --readonly      # 仅暴露 system.info 只读探针
```
