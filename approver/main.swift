import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// GeminiApprover: on-demand auto-approver for `--dangerously-skip-permissions` mode.
// Watches Gemini Mac App windows for tool-consent cards and clicks Allow.

setbuf(stderr, nil)

func ts() -> String {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss"
  return f.string(from: Date())
}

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

  // Primary: live window list from CoreGraphics (always reflects restarted apps without a RunLoop).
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

  // Fallback: direct bundle lookup.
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

// `--check`: report Accessibility trust status and exit without polling.
if CommandLine.arguments.contains("--check") {
  let trusted = AXIsProcessTrusted()
  print(trusted ? "trusted" : "untrusted")
  exit(trusted ? 0 : 1)
}

let trusted = AXIsProcessTrusted()
fputs("[\(ts())] approver_trust=\(trusted)\n", stderr)

if !trusted {
  // Stay idle without spamming prompts; cli.py restarts us every 2s to pick up a fresh TCC token.
  while true {
    sleep(60)
  }
}

fputs("[\(ts())] GeminiApprover started trusted=true\n", stderr)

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
  // Pump RunLoop briefly so AppKit/Cocoa state stays fresh.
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
        // Prefer the last matching Allow button in the window (newest consent card at bottom of chat).
        if isAllowButton(el, text) {
          allowButton = el
          allowLabel = text
        }
      }

      // Require multiple signals: recognized prompt + (detail metadata OR paired Cancel button) + Allow control.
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
