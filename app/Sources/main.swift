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
//   GeminiShellBridge agent-dispatch         Dispatch a new clean subagent task via AX
//   GeminiShellBridge agent-send             Send a follow-up to an existing subagent conversation
//   GeminiShellBridge agent-delete           Delete a tracked subagent conversation via AXShowMenu [--respect-idle]
//   GeminiShellBridge agent-probe            Read-only probe of a sidebar conversation's status
//   GeminiShellBridge agent-stop             Stop an active subagent generation
//   GeminiShellBridge ax-dump                Dump Gemini Mac App AX tree as JSON for offline scanner tests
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

  private static func writePidLocked(fd: Int32) {
    _ = ftruncate(fd, 0)
    let text = "\(getpid())\n"
    text.withCString { ptr in
      _ = pwrite(fd, ptr, strlen(ptr), 0)
    }
  }

  private static func readHolderPid() -> pid_t? {
    guard let raw = try? String(contentsOfFile: lockPath(), encoding: .utf8) else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let num = Int32(trimmed), num > 1, num != getpid() else { return nil }
    return pid_t(num)
  }

  static func tryAcquire() -> Bool {
    if heldFd >= 0 { return true }
    let fd = open(lockPath(), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
      heldFd = fd
      writePidLocked(fd: fd)
      return true
    }
    close(fd)
    return false
  }

  /// Acquire lock; when `takeover` is true (launchd-managed approver), gracefully signal any
  /// standalone user-launched instance holding the lock so launchd never enters a KeepAlive respawn loop.
  static func acquireWithTakeoverIfNeeded(takeover: Bool) -> Bool {
    if tryAcquire() { return true }
    guard takeover else { return false }
    if let oldPid = readHolderPid() {
      fputs("[\(ts())] [approver] taking over lock from existing standalone pid=\(oldPid)\n", stderr)
      _ = kill(oldPid, SIGTERM)
      let deadline = Date().addingTimeInterval(2.5)
      while Date() < deadline {
        usleep(80_000)
        if tryAcquire() {
          return true
        }
      }
    }
    return tryAcquire()
  }

  static func isAnotherInstanceRunning() -> Bool {
    let fd = open(lockPath(), O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    if flock(fd, LOCK_SH | LOCK_NB) == 0 {
      _ = flock(fd, LOCK_UN)
      return false
    }
    return errno == EWOULDBLOCK || errno == EAGAIN
  }
}

// MARK: - Entrypoint dispatch

let cliArgs = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }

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
case "sync-skill":
  let syncArgs = Array(cliArgs.dropFirst())
  var skillName = GeminiSkillSyncer.defaultSkillName
  var resultFilePath: String? = nil
  var idx = 0
  while idx < syncArgs.count {
    let arg = syncArgs[idx]
    if arg == "--skill", idx + 1 < syncArgs.count {
      skillName = syncArgs[idx + 1]
      idx += 2
    } else if arg == "--result-file", idx + 1 < syncArgs.count {
      resultFilePath = syncArgs[idx + 1]
      idx += 2
    } else {
      idx += 1
    }
  }
  if !GeminiSkillSyncer.isValidSkillName(skillName) {
    let errRes = GeminiSkillSyncResult(ok: false, status: "error", message: "Invalid skill name: \(skillName)")
    if let data = try? JSONEncoder().encode(errRes) {
      if let path = resultFilePath {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
      }
      if let s = String(data: data, encoding: .utf8) {
        print(s)
      }
    }
    fputs("error: invalid skill name: \(skillName)\n", stderr)
    exit(2)
  }
  let res = GeminiSkillSyncer.syncToGeminiApp(skillName: skillName)
  if let data = try? JSONEncoder().encode(res) {
    if let path = resultFilePath {
      try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    if let s = String(data: data, encoding: .utf8) {
      print(s)
    }
  }
  exit(res.ok ? 0 : 1)
case "discover-remote-mcps":
  runDiscoverRemoteMcpsMode(args: Array(cliArgs.dropFirst()))
case "agent-dispatch":
  runAgentDispatchMode(args: Array(cliArgs.dropFirst()))
case "agent-send":
  runAgentSendMode(args: Array(cliArgs.dropFirst()))
case "agent-delete":
  runAgentDeleteMode(args: Array(cliArgs.dropFirst()))
case "agent-probe":
  runAgentProbeMode(args: Array(cliArgs.dropFirst()))
case "agent-stop":
  runAgentStopMode(args: Array(cliArgs.dropFirst()))
case "agent-models":
  runAgentModelsMode(args: Array(cliArgs.dropFirst()))
case "ax-dump":
  runAxDumpMode(args: Array(cliArgs.dropFirst()))
case "approver":
  let isLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "com.gemini-shell-bridge.approver"
  runApproverMode(
    openPanelOnLaunch: cliArgs.contains("--open-panel"),
    takeoverExisting: true,
    isLaunchdManaged: isLaunchd
  )
case "--background":
  // Silent standalone relaunch (e.g. watchdog self-recovery): exit quietly if another instance already took over.
  if ApproverInstanceLock.isAnotherInstanceRunning() {
    exit(0)
  }
  runApproverMode(openPanelOnLaunch: false, defaultAutoApproveIfUnset: false)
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
    "usage: GeminiShellBridge [helper <script.py> | approver [--open-panel] | prompt | fda-prompt [--required] | ax-prompt [--required] | sync-remote-mcp <url> | sync-skill [--skill <name>] | discover-remote-mcps | agent-dispatch | agent-send | agent-delete | agent-probe | agent-stop | agent-models | ax-dump | --check]\n",
    stderr
  )
  exit(2)
}
