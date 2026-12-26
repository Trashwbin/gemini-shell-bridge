import AppKit
import ApplicationServices
import Darwin

// GeminiShellBridge: unified LSUIElement companion app for gemini-shell-bridge.
// Modes:
//   GeminiShellBridge                        Double-click / open -a: activate running menubar panel or launch standalone
//   GeminiShellBridge helper <script.py>     Run and supervise bridge_helper.py under this app's TCC identity
//   GeminiShellBridge approver [--open-panel] Watch Gemini Mac App for tool-consent cards and click Allow
//   GeminiShellBridge prompt                 Trigger macOS Accessibility registration once and exit
//   GeminiShellBridge fda-prompt             Show floating Full Disk Access drag-and-drop setup card
//   GeminiShellBridge ax-prompt              Reset stale Accessibility entry & show floating drag-and-drop card
//   GeminiShellBridge sync-remote-mcp <url>  Auto-sync remote HTTP MCP URL to Gemini Mac & Web
//   GeminiShellBridge --check                Report Accessibility trust status and exit

setbuf(stderr, nil)

let GSBOpenPanelNotification = Notification.Name("com.gemini-shell-bridge.openPanel")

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

/// Process-wide singleton flock for the menubar approver process so `open -a GeminiShellBridge.app`
/// or `gsb panel` wakes the existing instance instead of spawning duplicates.
enum ApproverInstanceLock {
  private static var heldFd: Int32 = -1

  private static func lockPath() -> String {
    let dir: String
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dir = custom
    } else {
      dir = NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
    }
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir + "/approver.lock"
  }

  static func tryAcquire() -> Bool {
    if heldFd >= 0 { return true }
    let fd = open(lockPath(), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
      heldFd = fd
      return true
    }
    close(fd)
    return false
  }

  static func isAnotherInstanceRunning() -> Bool {
    let fd = open(lockPath(), O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
      _ = flock(fd, LOCK_UN)
      return false
    }
    return errno == EWOULDBLOCK || errno == EAGAIN
  }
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
  runApproverMode(openPanelOnLaunch: cliArgs.contains("--open-panel"))
case nil:
  // Standalone .app launch (Finder double-click / `open -a` / `gsb panel`):
  // If the menubar assistant is already running, ask it to reveal the 3-tab panel and exit cleanly.
  if ApproverInstanceLock.isAnotherInstanceRunning() {
    DistributedNotificationCenter.default().postNotificationName(
      GSBOpenPanelNotification,
      object: nil,
      userInfo: nil,
      deliverImmediately: true
    )
    usleep(80_000)
    exit(0)
  }
  // Otherwise launch standalone menubar assistant in safe default (respects saved auto-approve pref, defaults false).
  runApproverMode(openPanelOnLaunch: true, defaultAutoApproveIfUnset: false)
default:
  fputs(
    "usage: GeminiShellBridge [helper <script.py> | approver [--open-panel] | prompt | fda-prompt [--required] | ax-prompt [--required] | sync-remote-mcp <url> | --check]\n",
    stderr
  )
  exit(2)
}
