import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// GeminiShellBridge: unified LSUIElement companion app for gemini-shell-bridge.
// Modes:
//   GeminiShellBridge helper <script.py>  Run and supervise bridge_helper.py under this app's TCC identity
//   GeminiShellBridge approver            Watch Gemini Mac App for tool-consent cards and click Allow
//   GeminiShellBridge --check             Report Accessibility trust status and exit

setbuf(stderr, nil)

func ts() -> String {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss"
  return f.string(from: Date())
}

// MARK: - Helper supervisor mode (inherits GeminiShellBridge.app Full Disk Access TCC grant)

func runHelperMode(scriptPath: String) -> Never {
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
  proc.arguments = ["-I", scriptPath]

  // Forward SIGTERM / SIGINT to the child python helper for clean socket teardown.
  let sigSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    src.setEventHandler {
      if proc.isRunning {
        kill(proc.processIdentifier, sig)
      }
    }
    src.resume()
    return src
  }
  _ = sigSources

  do {
    try proc.run()
    fputs("[\(ts())] GeminiShellBridge helper started child_pid=\(proc.processIdentifier)\n", stderr)
    proc.waitUntilExit()
    exit(proc.terminationStatus)
  } catch {
    fputs("[\(ts())] ERROR: failed to launch helper script (\(scriptPath)): \(error)\n", stderr)
    exit(1)
  }
}

// MARK: - Approver mode (uses GeminiShellBridge.app Accessibility TCC grant)

func attr(_ element: AXUIElement, _ key: String) -> String {
  var value: CFTypeRef?
  AXUIElementCopyAttributeValue(element, key as CFString, &value)
  return (value as? String) ?? ""
}

func elementText(_ element: AXUIElement) -> String {
  for key in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
    let v = attr(element, key)
    if !v.isEmpty { return v }
  }
  return ""
}

func hasPressAction(_ element: AXUIElement) -> Bool {
  var actions: CFArray?
  guard AXUIElementCopyActionNames(element, &actions) == .success,
        let list = actions as? [String] else {
    return false
  }
  return list.contains(kAXPressAction as String)
}

func walk(_ element: AXUIElement, _ depth: Int, _ out: inout [AXUIElement], _ limit: Int) {
  if out.count >= limit { return }
  out.append(element)
  if depth >= 28 { return }
  var children: CFTypeRef?
  AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
  if let list = children as? [AXUIElement] {
    for child in list {
      if out.count >= limit { return }
      walk(child, depth + 1, &out, limit)
    }
  }
}

/// Discover live Gemini Mac App PIDs directly from WindowServer (never relies on stale NSWorkspace cache).
func findGeminiPIDs() -> [pid_t] {
  var pids = Set<pid_t>()

  if let infoList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] {
    for info in infoList {
      guard let owner = info[kCGWindowOwnerName as String] as? String,
            owner == "Gemini",
            let pid = info[kCGWindowOwnerPID as String] as? Int32 else {
        continue
      }
      if let app = NSRunningApplication(processIdentifier: pid),
         app.bundleIdentifier == "com.google.GeminiMacOS",
         !app.isTerminated {
        pids.insert(pid)
      }
    }
  }

  for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS") {
    if !app.isTerminated {
      pids.insert(app.processIdentifier)
    }
  }

  return Array(pids)
}

func isConsentPrompt(_ text: String) -> Bool {
  if text.isEmpty || text.count > 220 { return false }
  let lower = text.lowercased()
  return text.hasPrefix("Run exec?")
    || text.hasPrefix("Run shell.exec?")
    || (text.hasPrefix("Run ") && text.hasSuffix("?"))
    || lower.contains("run shell.exec")
    || lower.contains("run shell.")
    || lower.contains("run exec")
    || (lower.hasPrefix("allow ") && lower.contains("on your machine"))
    || text.contains("需要运行一个需要网络访问权限")
    || text.contains("允许运行")
}

func isConsentDetail(_ text: String) -> Bool {
  if text.isEmpty || text.count > 400 { return false }
  return text.contains("Command:") || text.contains("Args:") || text == "Details"
    || text.contains("正在等待输入") || text.contains("需要输入内容")
}

func isClickableControl(_ element: AXUIElement) -> Bool {
  let role = attr(element, kAXRoleAttribute)
  if role == (kAXButtonRole as String) { return true }
  return hasPressAction(element)
}

func isAllowButton(_ element: AXUIElement, _ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  guard isClickableControl(element) else { return false }
  return text.contains("允许，键盘快捷键") || text == "允许" || text == "Allow" || text.hasPrefix("Allow")
}

func isCancelButton(_ element: AXUIElement, _ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  guard isClickableControl(element) else { return false }
  return text.contains("取消，键盘快捷键") || text == "取消" || text == "Cancel" || text.hasPrefix("Cancel")
}

func runApproverMode() -> Never {
  let trusted = AXIsProcessTrusted()
  fputs("[\(ts())] approver_trust=\(trusted)\n", stderr)

  if !trusted {
    // Stay idle without spamming prompts; cli.py restarts us every 2s to pick up a fresh TCC token.
    while true {
      sleep(60)
    }
  }

  fputs("[\(ts())] GeminiShellBridge approver started trusted=true\n", stderr)

  // Watchdog: exit if Accessibility IPC stalls for >15s; launchd KeepAlive restarts it cleanly.
  var lastBeat = Date()
  let watchdog = Thread {
    while true {
      sleep(2)
      if Date().timeIntervalSince(lastBeat) > 15 {
        fputs("[\(ts())] watchdog: AX stalled >15s, exiting for launchd restart\n", stderr)
        exit(3)
      }
    }
  }
  watchdog.start()

  var approvedCount = 0
  var lastPendingLog = Date.distantPast

  while true {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

    for pid in findGeminiPIDs() {
      let axApp = AXUIElementCreateApplication(pid)
      var rawWindows: CFTypeRef?
      AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows)

      for window in (rawWindows as? [AXUIElement]) ?? [] {
        var elements: [AXUIElement] = []
        walk(window, 0, &elements, 4000)

        var consentTitle = ""
        var hasDetail = false
        var hasCancel = false
        var allowButton: AXUIElement?
        var allowLabel = ""

        for el in elements {
          let text = elementText(el)
          if text.isEmpty { continue }
          if consentTitle.isEmpty && isConsentPrompt(text) {
            consentTitle = text
          }
          if !hasDetail && isConsentDetail(text) {
            hasDetail = true
          }
          if !hasCancel && isCancelButton(el, text) {
            hasCancel = true
          }
          if isAllowButton(el, text) {
            allowButton = el
            allowLabel = text
          }
        }

        if !consentTitle.isEmpty && (hasDetail || hasCancel), let btn = allowButton {
          let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
          approvedCount += 1
          fputs(
            "[\(ts())] [\(approvedCount)] approved pid=\(pid) title=[\(consentTitle.prefix(80))] btn=[\(allowLabel.prefix(40))] detail=\(hasDetail) cancel=\(hasCancel) err=\(err.rawValue)\n",
            stderr
          )
        } else if !consentTitle.isEmpty && Date().timeIntervalSince(lastPendingLog) > 5 {
          lastPendingLog = Date()
          fputs(
            "[\(ts())] [pending] pid=\(pid) title=[\(consentTitle.prefix(80))] detail=\(hasDetail) cancel=\(hasCancel) hasAllow=\(allowButton != nil) nodes=\(elements.count)\n",
            stderr
          )
        }
      }
    }

    lastBeat = Date()
    usleep(250_000)
  }
}

// MARK: - Entrypoint dispatch

let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--check") {
  let trusted = AXIsProcessTrusted()
  print(trusted ? "trusted" : "untrusted")
  exit(trusted ? 0 : 1)
}

switch args.first {
case "helper":
  guard args.count >= 2 else {
    fputs("usage: GeminiShellBridge helper <bridge_helper.py>\n", stderr)
    exit(2)
  }
  runHelperMode(scriptPath: args[1])
case "prompt":
  // Trigger macOS once under GeminiShellBridge.app's own bundle identity so it appears in
  // System Settings -> Privacy & Security -> Accessibility automatically.
  let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
  let ok = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
  exit(ok ? 0 : 1)
case "approver", nil:
  runApproverMode()
default:
  fputs("usage: GeminiShellBridge [helper <script.py> | approver | prompt | --check]\n", stderr)
  exit(2)
}
