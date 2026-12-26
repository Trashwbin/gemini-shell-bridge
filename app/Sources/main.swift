import AppKit
import ApplicationServices
import Darwin

// GeminiShellBridge: unified LSUIElement companion app for gemini-shell-bridge.
// Modes:
//   GeminiShellBridge helper <script.py>     Run and supervise bridge_helper.py under this app's TCC identity
//   GeminiShellBridge approver               Watch Gemini Mac App for tool-consent cards and click Allow
//   GeminiShellBridge prompt                 Trigger macOS Accessibility registration once and exit
//   GeminiShellBridge fda-prompt             Show floating Full Disk Access drag-and-drop setup card
//   GeminiShellBridge ax-prompt              Reset stale Accessibility entry & show floating drag-and-drop card
//   GeminiShellBridge sync-remote-mcp <url>  Auto-sync remote HTTP MCP URL to Gemini Mac & Web
//   GeminiShellBridge --check                Report Accessibility trust status and exit

setbuf(stderr, nil)

private let tsLock = NSLock()
private let tsFormatter: DateFormatter = {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss"
  return f
}()

func ts() -> String {
  tsLock.lock()
  defer { tsLock.unlock() }
  return tsFormatter.string(from: Date())
}

// MARK: - Entrypoint dispatch

let cliArgs = Array(CommandLine.arguments.dropFirst())

if cliArgs.contains("--check") {
  let trusted = AXIsProcessTrusted()
  print(trusted ? "trusted" : "untrusted")
  exit(trusted ? 0 : 1)
}

switch cliArgs.first {
case "helper":
  guard cliArgs.count >= 2 else {
    fputs("usage: GeminiShellBridge helper <bridge_helper.py>\n", stderr)
    exit(2)
  }
  runHelperMode(scriptPath: cliArgs[1])
case "prompt":
  let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
  let ok = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
  exit(ok ? 0 : 1)
case "fda-prompt":
  runPermissionPromptMode(kind: .fullDiskAccess, required: cliArgs.contains("--required"))
case "ax-prompt":
  runPermissionPromptMode(kind: .accessibility, required: cliArgs.contains("--required"))
case "sync-remote-mcp":
  runSyncRemoteMcpMode(args: Array(cliArgs.dropFirst()))
case "approver":
  runApproverMode()
case nil:
  // Never silently start approver on bare app launch (e.g. macOS "Quit & Reopen" after TCC change or Finder launch).
  exit(0)
default:
  fputs(
    "usage: GeminiShellBridge [helper <script.py> | approver | prompt | fda-prompt [--required] | ax-prompt [--required] | sync-remote-mcp <url> | --check]\n",
    stderr
  )
  exit(2)
}
