# gemini-shell-bridge

让 **Gemini Mac App** 脱离本地 MCP 的 Seatbelt 沙盒限制，获得完整的本机控制能力。

## 原理与能力

| 技术手段 | 解决什么限制 | 带来的能力 |
|---|---|---|
| **沙盒外桥接**（stdio MCP → Unix Socket → LaunchAgent） | 官方本地 MCP 缺少 `mach-lookup`，无法连 LaunchServices / Mach 服务 | 无沙盒本机 Shell，可直接驱动桌面控制（`cua-driver`）、浏览器（`ego-browser`）、读写 `Desktop`/`Documents`/`Downloads` |
| **SwiftData 注入**（`registrar.py`） | 免手工改 UI 配置 | 自动注册 `Gemini Shell Bridge` 并开启文件与网络 Full Access |
| **伴生应用合一**（`GeminiShellBridge.app`） | 裸 Python 进程没有独立的 macOS TCC 身份 | 统一权限身份，按需授予「辅助功能」即可 |
| **按需自动审批**（Accessibility API） | 工具调用每次都需人工点允许 | 支持 `--dangerously-skip-permissions` 完全访问模式，全程自动执行（默认安全模式关闭） |
| **`/tmp` 双写兜底**（`stdin` + `returnFiles`） | 宿主会丢弃 MCP 返回的 `image` block、大输出截断 | 图片/PDF/二进制输出自动落盘 `/tmp/gemini-shell-bridge/media/`，配合 `view_file` 直接看图操作 |

## 前置条件

- macOS + **Gemini Mac App**（至少打开过一次以初始化本地配置库）
- Xcode Command Line Tools（`xcode-select --install`，用于编译 `GeminiShellBridge.app`）
- **仅完全访问模式需要**：在 **系统设置 → 隐私与安全性 → 辅助功能** 中启用自动注册的 `GeminiShellBridge.app`

## 使用

```sh
./gemini install                              # 编译 GeminiShellBridge.app 并安装后台服务
./gemini                                      # 安全模式启动（无沙盒 Shell，手动点允许）
./gemini --dangerously-skip-permissions       # 完全访问模式启动（自动批准所有工具调用）
./gemini stop                                 # 关闭自动审批，退回安全模式
./gemini doctor                               # 检查运行状态与权限
./gemini uninstall                            # 卸载服务、socket 与配置记录
```

> 开启 `--dangerously-skip-permissions` 时会以当前用户权限自动执行本机命令，请勿在该模式下处理不可信的外部内容。
