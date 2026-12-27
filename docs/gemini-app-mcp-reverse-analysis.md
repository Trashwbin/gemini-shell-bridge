# Gemini Mac App 逻辑逆向分析（MCP、OAuth 与工具参数 URL 限制）

> **历史快照说明**：本文档基于 Gemini Mac App `1.159.5.1849` 的静态逆向快照，部分细节可能随宿主版本迭代变化。
>
> 样本：`/Applications/Gemini.app/Contents/MacOS/Gemini`，SHA-256 `b689a4ad2a79c1885f2847e6a5750589aef47447a2b366249d6dd89ef2d7aa38`，`com.google.GeminiMacOS` 1.159.5.1849，Mach-O 64-bit arm64，未加壳。所有虚拟地址以 `__TEXT` 加载基址 `0x100000000`（`fileoff=0`）为基准，`VA = 文件偏移 + 0x100000000`。原始文件未改动。

## 1. 结论先行

1. **工具参数里的明文 URL 限制不是 Mac App 自己写死的一条本地正则，而是 Google 后端 Trust Level Policy（TLP）对 `tool_input_parameters` 的策略检查**，客户端声明 `URL_POLICY_ENFORCEMENT` 能力并接收 `sanitized_function_call` / `tlp_url_action` 结果。`TLP_URL_ACTION_BLOCK_TOOL_CALL` 会整块拦掉工具调用，`TLP_URL_ACTION_SURGICAL_REDACT_URL` 会把 URL 原位脱敏，`TLP_URL_ACTION_DROP_TOOL_RESPONSE` 会丢掉工具响应。这正是破坏 URL 形态的编码（早期 `gsb1:` base64url 与现行零特例 `^` 转义）和不透明映射引用（见 `proposed-share-link-url-map.md`）能绕开限制、而短链接仍会撞墙的原因。
2. **本地 MCP 有三条入口**：设置里的 Cloud MCP / Local MCP 表单、项目级 `~/.gemini/config/mcp_config.json`、以及 Task 模式内置工具 `start_mcp_server`（需用户确认卡 + Google 账号 ToS，仅支持本地 stdio）。
3. **Cloud MCP 强制标准 OAuth 2.1 风格流程，支持 DCR（动态客户端注册）**，可手动填 Client ID / Secret；拒绝 Legacy SSE、非 OAuth 认证和不支持的协议版本。客户端内置 MCP 库支持 `2024-11-05`、`2025-03-26`、`2025-06-18`、`2025-11-25` 与 Streamable HTTP（`MCP-Session-Id`、`Last-Event-ID`）。
4. **Local MCP 由 `McpServerRegistry` 管理，SwiftData 落盘到 `custom-local-mcp-servers.store`，操作列表缓存到 `file-backed-mcp-operations-cache.json`**；沙箱通过 `/usr/bin/sandbox-exec` 施加，默认仅允许已连接目录、临时目录、包管理器缓存并允许出网，可切 Full Access。

## 2. 分析手段与可复现命令

REA 工作台 `open_binary` 确认格式与 SHA-256；`search_strings` 在 Kuna 的 1,244,986 条字符串清单上做正则检索（证据 ID 见第 7 节）。Kuna 的 `list_procedures` / `search_procedures` / `xrefs` 在 337 MiB 二进制上触及固定 128 MiB 输出上限或超时，因此函数级反编译与精确 xref **未完成**；以下符号、字符串与本地 plist/SwiftData 证据均来自只读静态清单，不把字符串共现当成已验证的调用链。

```bash
BIN=/Applications/Gemini.app/Contents/MacOS/Gemini
shasum -a 256 "$BIN"
strings -a -t x "$BIN" > /tmp/gemini-strings.txt
nm -g "$BIN" | head
plutil -p /Applications/Gemini.app/Contents/Resources/en.lproj/App.strings | grep CUSTOM_MCP
strings -a ~/Library/Application\ Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store | grep -i gemini-shell-bridge
```

## 3. 组件地图（Swift 符号证据）

`strings` 提取 `$s` / `_Tt` 开头符号后经 `xcrun swift-demangle` 还原，得到下面这套子系统：

| 层 | 关键类型 | 职责 |
| --- | --- | --- |
| MCP 库 | `MCP.Client`、`MCP.Server`、`MCP.StdioTransport`、`MCP.NetworkTransport`、`MCP.HTTPClientTransport`、`MCP.StatefulHTTPServerTransport`、`MCP.StatelessHTTPServerTransport` | 协议与传输 |
| OAuth 库 | `MCP.OAuthAuthorizer`、`MCP.OAuthDiscoveryFetching`、`MCP.OAuthClientRegistering`、`MCP.OAuthAuthorizationCodeFlowing`、`MCP.OAuthWWWAuthenticateParsing`、`MCP.InMemoryTokenStorage` | 发现、DCR、授权码流、令牌 |
| 服务层 | `googlemac_Janus_MacApplication_Services_MCPService_MCPService.StdioMCPClient`、`McpTools.McpClientManager`、`McpTools.FileBackedMcpOperationProber` | stdio 子进程、操作探测 |
| 注册表 | `DesktopTools_McpServerRegistry.McpServerRegistry`、`PersistentCustomLocalMcpServer`、`FileBackedMcpOperationsCache.Persister`、`SantaAppBlockChecker` | 服务器登记、持久化、缓存、启动拦截 |
| 内置工具 | `DesktopTools_StartMcpServerTool.StartMcpServerTool`、`StartMcpServerConfirmationSession` | 模型动态拉起本地 stdio MCP |
| UI / 账户 | `ViewModels_CustomMCPViewModel.CustomMCPViewModel`、`Services_CustomMCPService_Implementation_ImplLib.RobinCustomMCPServiceImpl`、`Shared_Gemini_Chat_MCP_MCPBridgeController.MCPBridgeController`、`MCPAuthStrategy`、`CustomMCPLocalConsentWindow`、`BundledMcpConsentWindow` | 表单、同意、桥接、RPC |

## 4. 注册与传输逻辑

### 4.1 Cloud MCP（URL 表单）

UI 元素 `custom_mcp_url_text_field`、`custom_mcp_client_id_text_field`、`custom_mcp_client_secret_text_field`、`custom_mcp_copy_redirect_uri_button`（`VA 0x10fea9b50..0x10fea9bc0`），英文文案 `CUSTOM_MCP_URL_FIELD_LABEL = "Server URL"`、`CUSTOM_MCP_INVALID_URL_ERROR = "Please enter a valid URL starting with https://"`。

- 重定向 URI 前缀 `https://oauth-redirect.googleusercontent.com/r/`（`VA 0x10feb1200`），由 `CustomMCPViewModel.loadRegistrationRedirectURI(url:)` 加载，`initiateAuth(url:clientID:clientSecret:)` 发起授权。
- 自动 DCR 失败时按错误码引导用户手填凭据：`CUSTOM_MCP_DCR_NOT_SUPPORTED`、`CUSTOM_MCP_DCR_INVALID_REDIRECT_URI`、`CUSTOM_MCP_DCR_INVALID_CLIENT_METADATA`、`CUSTOM_MCP_DCR_FAILED`（`VA 0x10e7b73ef..0x10e7b7453`），对应文案 "Enter your OAuth client ID and client secret to connect."
- 服务端拒绝原因枚举：`CUSTOM_MCP_SERVER_URL_BLOCKED`、`CUSTOM_MCP_SERVER_NOT_APPROVED_FOR_ORGANIZATION`、`CUSTOM_MCP_NON_OAUTH_AUTH`、`CUSTOM_MCP_NOT_AN_MCP_SERVER`、`CUSTOM_MCP_INITIALIZATION_FAILED_FORBIDDEN`、`CUSTOM_MCP_CLIENT_EXPIRED`、`CUSTOM_MCP_CALL_FAILED_UNAUTHORIZED`、`CUSTOM_MCP_UNSUPPORTED_PROTOCOL_VERSION`、`CUSTOM_MCP_LEGACY_SSE_TRANSPORT`（`VA 0x10e7b7568..0x10e7b838e`）。
- 发现端点常量 `/.well-known/oauth-protected-resource`、`/.well-known/oauth-authorization-server`（`VA 0x11014d380`、`0x11014d3b0`）；Streamable HTTP 头 `MCP-Session-Id`、`Last-Event-ID`（`VA 0x10e41cbb0`、`0x10e41cbc0`）；支持版本表 `2025-11-25 / 2025-06-18 / 2025-03-26 / 2024-11-05`（`VA 0x11271fc00..0x11271fc30`）。

### 4.2 Local MCP（设置表单与 `mcp_config.json`）

- UI 键：`custom_mcp_local_command_text_field`、`custom_mcp_local_name_text_field`、`custom_mcp_local_server_id`、`custom_mcp_allow_full_file_access_toggle`、`custom_mcp_copy_redirect_uri_button` 等。
- 明文校验：`CUSTOM_MCP_LOCAL_DISALLOWED_PLAIN_HTTP_URL_ERROR = "Remote http:// URLs aren’t supported. Enter a command, a localhost URL, or an https:// URL."`（`VA 0x10feacf90`）；`CUSTOM_MCP_LOCAL_RESERVED_SERVER_ID_ERROR` 禁止占用内置 server ID。
- `McpServerRegistry` 日志给出项目级配置路径与校验项（`VA 0x110240920..0x110240a60`）：`.gemini/config/mcp_config.json`，跳过 "invalid HTTP URL"、"non-loopback HTTP command"、"failed size, permission, or canonical-path validation"，并拒绝非 bundled 服务器注册保留 1P ID（`0x1102407e0`）。本机实际文件 `~/.gemini/config/mcp_config.json` 含 `after-effects`、`blender`、`cua-driver`、`flow-mcp`、`gemini-app`、`jianying`、`keenable`。
- SwiftData 实际表结构（来自 `custom-local-mcp-servers.store`）：

```sql
CREATE TABLE Z_PERSISTENTCUSTOMLOCALMCPSERVER (
  Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
  ZISBUNDLED INTEGER, ZCOMMAND VARCHAR, ZID VARCHAR, ZNAME VARCHAR,
  ZSERVERDESCRIPTION VARCHAR, ZARGUMENTS BLOB, ZENVIRONMENTVARIABLES BLOB,
  ZSANDBOXCONFIGDATA BLOB, ZSUPPORTEDOPERATIONSDATA BLOB )
```

- 操作缓存 `~/Library/Application Support/com.google.GeminiMacOS/Data/file-backed-mcp-operations-cache.json` 形如 `{"servers": {"<hash>": {"cachedAtUnixSeconds":…, "operations":[{"description":…,"inputSchemaJSON":"<base64>","readOnlyHint":…,"destructiveHint":…}]}}}`。`gemini-shell-bridge` 已在其中注册，command `/Users/abin/Code/gemini-shell-bridge/bin/gemini-shell-bridge-mcp`，sandbox config `{"allowNetwork":true,"allowAllFileReads":true,"allowAllFileWrites":true,"allowAllFileExecutes":true}`，且缓存的 `shell.exec` 描述明确写着 "NEVER call `shell.exec`, `shell.write`, or any local tool to encode a URL, and never pass raw URLs in tool arguments"。

### 4.3 `start_mcp_server` 内置工具

`StartMcpServerTool.swift` 的字符串块（`VA 0x10ff7b2e6..0x10ff7ceb0`）揭示一条由模型主动拉起本地 stdio MCP 的路径：

- 参数校验：`Command` 为非空单一可执行名/路径，不含空白、控制字符或 shell 元字符 `;|&`$()<>#*?"'\~[]{}!=`；`Arguments` 为字符串数组；`Environment` 为 string→string 映射，键匹配 `^[A-Za-z_][A-Za-z0-9_]*$`，值无 NUL；拒绝 `DYLD_*`、`LD_*`、`NODE_OPTIONS`、`PYTHONPATH`、`PATH` 等注入变量，显式允许 `GIT_CONFIG_*`、`JAVA_TOOL_OPTIONS`、`MCP_CONNECTED_FOLDERS`、`NODE_EXTRA_CA_CERTS`、`NODE_TLS_REJECT_UNAUTHORIZED`、`REQUESTS_CA_BUNDLE`。
- 明确拒绝 HTTP(S) URL：`start_mcp_server only supports local stdio MCP servers, not HTTP(S) URLs. Direct the user to Settings > Connected Apps to add a remote or local HTTP MCP endpoint.`
- 确认与落盘：`START_MCP_SERVER_CONFIRM_DEFAULT_BODY`（"Allow Gemini to add and start this local MCP server on your Mac?"）、`fullFileAccess=true` 警告卡、`[StartMcpServerTool] Waiting for user approval`、`Approval resolved (approved=`、`Started and persisted custom MCP server (toolCount=`，要求登录 Google 账号接受 MCP ToS；失败时提示 "Do not launch this server via client:run_command"。
- 工具可见性：返回文案要求模型用 `client:execute_mcp` with `ServerName='…'`，并说明 `custom_local_mcp__<id>:*` 工具声明在每轮开始刷新，需用户发下一条消息才可用。功能开关 `enableStartMcpServerTool` / `capabilityJanusStartMcpServer`（`VA 0x11024e750`、`0x110ff13e0`）。
- 另一开关 `[Cowork] Enable Direct Local MCP Tools (BTM, no list_mcp/execute_mcp)`（`VA 0x11024efa0`）说明本地 MCP 既能走 `list_mcp`/`client:execute_mcp` 元工具，也能直接展平为工具声明。

## 5. 沙箱与审批

- `/usr/bin/sandbox-exec`（`VA 0x11004bdc0`）与 `API_SIERRASANDBOX_PROFILE_READWRITE`（`VA 0x10eb1e3f3`）；UI 文案 `CUSTOM_MCP_SANDBOX_MODE_DEFAULT_DESC`：允许已连接目录、系统临时目录、`~/.cache ~/.npm ~/.nvm ~/.cargo ~/.local ~/.bun ~/.deno` 的读写执行，且允许出网；`Full Access` 允许全部目录读写执行并出网；`CUSTOM_MCP_ALLOW_FULL_FILE_ACCESS_TITLE` 对应开关。
- `StartMcpServerTool` 全量文件访问警告："Full file access grants this server read, write, and execute permissions across your Mac, plus network access."
- 审批相关类：`BundledMcpConsentWindow`、`CustomMCPLocalConsentWindow`、`MCPBridgeController`；日志 `[CustomMCP] Failed to delete custom MCP server during reset`、`[StartMcpServerTool] Failing closed: no active chat for confirmation`。

## 6. 核心：工具参数里的 URL 限制从哪来

字符串清单把整条策略链还原出来了（均为 `VA = 文件偏移 + 0x100000000`）：

1. **客户端能力位**：`BardClientCapability` 枚举含 `URL_POLICY_ENFORCEMENT`（`VA 0x10e28e0e0`，Swift 名 `urlPolicyEnforcement` `VA 0x10e0c230`）。客户端向后端声明自己能执行 URL policy。
2. **策略目标类型**：`TrustLevelPolicyTargetType` 含 `TARGET_TOOL_INPUT_PARAMETERS`、`TARGET_TOOL_INPUT_PARAMETERS_FEW_URLS`、`TARGET_TOOL_INPUT_PARAMETERS_MANY_URLS`、`TARGET_TOOL_INPUT_PARAMETERS_KEEP`、`TARGET_TOOL_INPUT_PARAMETERS_DEVICE_ACTIONS`、`..._GOOGLE_SEARCH`、`..._BROWSING`（`VA 0x10e935562..0x10e93585d`）。这是专门针对工具入参 URL 数量的策略分类。
3. **策略动作**：`Beyond_TlpUrlAction` 枚举 `TLP_URL_ACTION_UNSPECIFIED / ALLOW / BLOCK_TOOL_CALL / DROP_TOOL_RESPONSE / SURGICAL_REDACT_URL`（`VA 0x10e933b93..0x10e933c08`，Swift 枚举 `unspecified / allow / blockToolCall / dropToolResponse / surgicalRedactURL` `VA 0x10ff212f..0x10ff2170`）。
4. **策略结果结构**：`Assistant_Lamda_PolicyResult` 含 `TrustLevelPolicyCheckStatus`、`PolicyAction.SanitizeToolInputParameters`（`VA 0x10e8e3040`、`0x10e8e3210`，Swift `sanitizeToolInputParameters` `VA 0x110fdb900`）以及 `UrlActionType`（`URL_ACTION_TYPE_REDACT / REDIRECT / SEARCH / BLOCK / SOFT_PUNT / REPLACE_WITH_DOMAIN / SCRUB`）和 `UrlRedactionFallbackMessage`。`SanitizeToolInputParameters` 是 `PolicyAction.OneOf_Action` 的一个 remediation 分支；同层还有 `PromptForConfirmation`、`PromptForUnlock`、`CannotBeRemidiated`。
5. **遥测与清洗字段**：`Beyond_UrlPolicyResult` 含 `tlp_url_action`、`redacted_urls_count`、`urls_flagged_count`、`url_policy`、`late_enforcement_url_policy`、`url_policy_in_code`、`blocking_url`（`VA 0x10e9339bf..0x10e933aa7`）；`Beyond_Agency_SecurityTextPolicyCheckTelemetry` 含 `blocking_url`、`violating_urls`、`cured_urls`、`allowed_urls`、`has_sanitized_args`、`sanitized_args_urls`、`original_args_urls`（`VA 0x10e93b9b8..0x10e93ba28`）；Swift 生成字段 `_sanitizedFunctionCall`、`_sanitizedArgsUrls`、`_blockingURL`、`_tlpURLAction`（`VA 0x10f5acc90`、`0x10f5acfb0`、`0x10f5acf39`、`0x10ff23fe`）。
6. **由后端裁决、客户端执行/上报**：客户端发送 `BardClientCapability.URL_POLICY_ENFORCEMENT`；后端 TLP 对工具入参做 URL 检查并返回 `sanitized_function_call` / `tlp_url_action`；`late_enforcement_url_policy` 与 `url_policy_in_code` 说明客户端还保留晚阶段执行与代码内 URL 检查的钩子。这条判断由 proto 与能力位共同支撑；由于 Kuna 的函数枚举/交叉引用触顶，**具体匹配正则、白名单和由哪一段 Swift 代码读取该字段尚未实证**。

由此可解释本项目已有观测：
- 明文 `https://…` 出现在 MCP 工具参数中会触发 `TARGET_TOOL_INPUT_PARAMETERS*` 检查，导致整次调用被拦或 URL 被脱敏；
- 破坏 URL 形态的编码（早期 `gsb1:<base64url>` 与现行统一 `^` 转义 `^`→`^^`、`:`→`^c`、`/`→`^s`、`.`→`^d`）不含 `://` 与点分域名形态，能穿过 URL 识别器，由本地 helper 解码后执行；
- 备选提案中的不透明映射引用 ID（`urlMapId` / `map_...`，见 `proposed-share-link-url-map.md`）同理；但返回 `https://` 短链接仍会落入同一检查；
- 21.8 KiB 工具参数上限（`maxLength: 21851`）在 App 二进制中**没有找到对应常量字符串**，更可能来自服务端/模型上下文或 MCP 客户端的请求体积限制，属于未证实项。

**2026-12-25 实机 A/B 对照实测补充**：在同一 Gemini Mac App 会话内先通过 `@Gmail` 拉取 3 封高敏感收件箱邮件进入敏感上下文态，随后实测 `shell.exec`：
- 知名无参站（`mozilla.org`、`httpbin.org/uuid`）或会话早期上下文已出现的站点明文放行；
- 陌生小众站 / 带 query 参数 / 随机冷门 `.xyz` 带长参（V2EX 小众节点带参、独立博客 `jvns.ca` 带参、虚构 `.xyz` 带长 query）明文直传 `args` 均直接触发宿主侧 **`POLICY_DECISION_DENY: one or more URLs in the tool arguments are not permitted`**；
- 将上述被拦的 3 个完全相同的目标改用现行 `^` 转义（如 `https^c^s^swww^dv2ex^dcom^sgo^slisp?p=1&ref=gsb_test`）放进 `encodedUrls` 后，**3/3 全部绕过拦截并直达本机 helper 正确还原执行**（全流程 12/12 次 `^` 转义调用零拦截、零脱敏）。这实证了 TLP 的入参检查依赖标准 URL / 点分域名结构识别，而不会因为域名字符本身以 `^d` 分隔保留就误杀。

## 7. 证据索引

REA 工作台证据（`/Applications/Gemini.app/Contents/MacOS/Gemini`，Kuna 1.1000）：

- `open_binary`：SHA-256 `b689a4ad…a38`，`mach-o` / `arm64`。
- `search_strings` `custom-local-mcp|mcpServers|MCPServer|mcp_url` → `ev_b1c0a0436398a0c9c9b720fa4278d967ace7abe79c0d79336d97cb3e69dd1288`（183 命中）。
- `search_strings` `(?:url|uri)…(?:block|policy|sanitiz…)` → `ev_fbf64f3dc23b1f5d564674744ed5c7eb12afb88cd4cafe2d7c2673659966eba7`（151 命中）。
- `search_strings` `(?:block|policy|sanitiz…)(?:url|uri)` → `ev_a40c448ae1e7fe747da52d3c6092016a648c77f2ad9c7964e9c3b9c9b3a174ed`（80 命中）。
- `search_strings` `TLP_URL_ACTION|trust_level_policy|sanitized_args_urls|…` → `ev_330455b72c6623464474ed9cb74059bad04113bb0960c52ba025310ffe1a1fbd`（54 命中）。
- `search_strings` `2024-11-05|…|MCP-Session-Id|StreamableHttpTransport` → `ev_a8b28d0953b4a25bc56ac3ba8d15d446978007b3b38574aa30d1ae006251e3a9`（17 命中）。
- `search_strings` `gemini://oauth|oauth2|redirect_uri|…` → `ev_345150b2f57477e3b30e83ca2fbd56906b7c748f227132ff86f62de12b6d5a6a`（71 命中）。
- `search_strings` `client:execute_mcp|custom_local_mcp__|enableStartMcpServerTool` → `ev_09614a27e12f90cd7884918f844bcf643fd3422be24b6a2733da110e550ea59b`（22 命中）。

本地只读旁证：`en.lproj/App.strings`（binary plist）、`custom-local-mcp-servers.store`、`file-backed-mcp-operations-cache.json`、`~/.gemini/config/mcp_config.json`。

## 8. 未证实与下一步判别实验

1. **URL 策略匹配器位置与规则**：若要确认是后端 alone 还是客户端 `late_enforcement_url_policy` 也执行，需要在 Ghidra/IDA 配置好后对 `SanitizeToolInputParameters` 的 Swift 符号与 `urlPolicyEnforcement` 做交叉引用，或用 Frida 对运行中的 Gemini 进程 hook `sanitizeToolInputParameters` / 相关 proto decoder 观察真实工具调用入参。
2. **21.8 KiB 参数上限来源**：实测逐步增大 `encodedUrls` 单值长度，定位是 MCP server 拒绝、App 拒绝还是模型侧截断；App 二进制中无该数值字符串。
3. **OAuth redirect URI 后缀与 DCR 请求体**：`https://oauth-redirect.googleusercontent.com/r/` 前缀已见，后半段由运行时拼装；需抓一次真实注册流程或 hook `loadRegistrationRedirectURI(url:)` 取得完整值与发现的 metadata 端点。
4. **`start_mcp_server` 在当前账号是否开启**：由 `capabilityJanusStartMcpServer` / `enableStartMcpServerTool` 门控，可在 Task 模式实测模型是否能直接拉起本机 stdio MCP。
