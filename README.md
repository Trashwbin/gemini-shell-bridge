# gemini-mcp-kit

让 **Gemini Mac App** 的本地 MCP 脱离 Seatbelt 限制，并支持 Claude Code 风格的 `--dangerously-skip-permissions` 按需自动审批模式。

## 快速使用

```sh
./gemini install                              # 安装 LaunchAgents 并编译 GeminiApprover.app
./gemini                                      # 安全模式：启动桥接服务 + 注册 MCP + 打开 Gemini（手动审批）
./gemini --dangerously-skip-permissions       # 危险模式：额外开启自动审批（等效别名 --dangerous）
./gemini stop                                 # 退出危险模式（关闭自动审批，保留桥接服务）
./gemini status                               # 查看运行状态
./gemini doctor                               # 检查 socket、SwiftData、LaunchAgents 与辅助功能权限
./gemini uninstall                            # 卸载 LaunchAgents、移除 connector 与 socket
```

## 架构设计

整个项目按职责拆成三层，全部由 `src/cli.py` 统一编排：

```text
Gemini Mac App
  └─ bin/gemini-bridge-mcp (src/bridge_mcp.py)   沙盒内 stdio MCP 瘦客户端
       └─ Unix socket (0600)
            └─ src/bridge_helper.py              launchd 常驻，沙盒外执行命令

src/registrar.py                                 直接写 SwiftData，动态同步 schema + full access
approver/GeminiApprover.app                      仅在 --dangerously-skip-permissions 时按需拉起
```

- **单一配置源（`src/config.py`）**：路径、标识符与 MCP 工具 schema 只定义一次，`bridge_mcp.py` 与 `registrar.py` 共享同一份定义，无手写 hex 模板。
- **独立注册，零劫持**：直接以 `Gemini Bridge` (`gemini-mcp-kit`) 注册进 Gemini 的 SwiftData store，不覆盖 `/opt/homebrew/bin` 下的任何第三方二进制。
- **默认安全，显式越权**：日常 `./gemini` 不启动审批器；只有显式传入 `--dangerously-skip-permissions` 时才由 `launchd` 拉起 `GeminiApprover.app`。

## 目录结构

| 路径 | 作用 |
|---|---|
| `gemini` | 唯一入口（薄包装，转交 `src/cli.py`） |
| `bin/gemini-bridge-mcp` | Gemini 调用的本地 MCP 入口 |
| `src/config.py` | 路径、工具 schema 及 SwiftData 二进制编码 |
| `src/bridge_mcp.py` | 沙盒内 stdio MCP 瘦客户端 |
| `src/bridge_helper.py` | 沙盒外执行守护进程（Unix socket + JSONL） |
| `src/registrar.py` | SwiftData 注册/备份/卸载 |
| `src/cli.py` | 统一 CLI 控制面 |
| `approver/main.swift` | 自动审批器源码（仅匹配工具确认弹窗） |
| `approver/Info.plist` | `LSUIElement` bundle 配置（`com.gemini-mcp-kit.approver`） |
| `approver/build.sh` | 编译并签名 `approver/GeminiApprover.app` |
| `templates/*.plist` | `helper` 与 `approver` 的 LaunchAgent 模板 |

## 权限与安全说明

- **普通模式（`./gemini`）** 不需要任何系统权限。
- **危险模式（`./gemini --dangerously-skip-permissions`）** 强制校验 **系统设置 → 隐私与安全性 → 辅助功能** 是否已授权给 `approver/GeminiApprover.app`：未授权时会打开系统设置和 Finder 定位该 App 并在终端等待授权，取消或超时则直接拒绝启动。
- TCC 权限绑定在 `.app` 的签名（cdhash）上，因此 `./gemini install` 默认复用已编译的 `GeminiApprover.app`；需要重编时请显式执行 `./gemini install --rebuild`。
- 开启 `--dangerously-skip-permissions` 时，Gemini 发起的本机命令会被自动批准且在沙盒外运行，**切勿在危险模式下处理不可信外部内容**。

## 运行时文件

```text
~/Library/Application Support/gemini-mcp-kit/exec.sock
~/Library/Application Support/gemini-mcp-kit/backups/
~/Library/Logs/gemini-mcp-kit/{helper,mcp,approver}.log
```
