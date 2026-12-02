import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// GeminiShellBridge: unified LSUIElement companion app for gemini-shell-bridge.
// Modes:
//   GeminiShellBridge helper <script.py>  Run and supervise bridge_helper.py under this app's TCC identity
//   GeminiShellBridge approver            Watch Gemini Mac App for tool-consent cards and click Allow
//   GeminiShellBridge prompt              Trigger macOS Accessibility registration once and exit
//   GeminiShellBridge --check             Report Accessibility trust status and exit

setbuf(stderr, nil)

let tsLock = NSLock()
let tsFormatter: DateFormatter = {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss"
  return f
}()

func ts() -> String {
  tsLock.lock()
  defer { tsLock.unlock() }
  return tsFormatter.string(from: Date())
}

// MARK: - Helper supervisor mode (inherits GeminiShellBridge.app TCC identity)

func resolvePython3() -> String {
  var candidates: [String] = []
  if let envPy = ProcessInfo.processInfo.environment["GSB_PYTHON"], !envPy.isEmpty {
    candidates.append(envPy)
  }
  candidates.append(contentsOf: [
    "/opt/homebrew/bin/python3",
    "/usr/local/bin/python3",
    "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
    "/usr/bin/python3",
  ])
  for path in candidates {
    if FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
  }
  return "/usr/bin/python3"
}

func runHelperMode(scriptPath: String) -> Never {
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: resolvePython3())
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
  do {
    try proc.run()
    fputs("[\(ts())] GeminiShellBridge helper started child_pid=\(proc.processIdentifier)\n", stderr)
    withExtendedLifetime(sigSources) {
      proc.waitUntilExit()
    }
    exit(proc.terminationStatus)
  } catch {
    fputs("[\(ts())] ERROR: failed to launch helper script (\(scriptPath)): \(error)\n", stderr)
    exit(1)
  }
}

// MARK: - Approver mode (uses GeminiShellBridge.app Accessibility TCC grant)

final class Heartbeat {
  private let lock = NSLock()
  private var last = Date()

  func beat() {
    lock.lock()
    last = Date()
    lock.unlock()
  }

  func age() -> TimeInterval {
    lock.lock()
    let delta = Date().timeIntervalSince(last)
    lock.unlock()
    return delta
  }
}

func attr(_ element: AXUIElement, _ key: String) -> String {
  var value: CFTypeRef?
  AXUIElementCopyAttributeValue(element, key as CFString, &value)
  return (value as? String) ?? ""
}

func parentOf(_ element: AXUIElement) -> AXUIElement? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
        let raw = value,
        CFGetTypeID(raw) == AXUIElementGetTypeID() else {
    return nil
  }
  return (raw as! AXUIElement)
}

func elementTexts(_ element: AXUIElement) -> [String] {
  var result: [String] = []
  for key in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
    let v = attr(element, key)
    if !v.isEmpty && !result.contains(v) {
      result.append(v)
    }
  }
  return result
}

func elementText(_ element: AXUIElement) -> String {
  return elementTexts(element).first ?? ""
}

func hasPressAction(_ element: AXUIElement) -> Bool {
  var actions: CFArray?
  guard AXUIElementCopyActionNames(element, &actions) == .success,
        let list = actions as? [String] else {
    return false
  }
  return list.contains(kAXPressAction as String)
}

func walk(_ element: AXUIElement, _ depth: Int, _ out: inout [AXUIElement], _ limit: Int, _ maxDepth: Int = 28) {
  if out.count >= limit { return }
  out.append(element)
  if depth >= maxDepth { return }
  var children: CFTypeRef?
  AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
  if let list = children as? [AXUIElement] {
    // Walk bottom-up so newest consent cards at the bottom of long chats are never truncated by limit.
    for child in list.reversed() {
      if out.count >= limit { return }
      walk(child, depth + 1, &out, limit, maxDepth)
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
  if text.isEmpty || text.count > 260 { return false }
  // Ignore already-resolved history rows such as "Run shell.exec? · 允许".
  if text.contains(" · ") { return false }
  let lower = text.lowercased()
  return text.hasSuffix("?")
    || text.hasSuffix("？")
    || lower.hasPrefix("run ")
    || lower.hasPrefix("allow ")
    || lower.hasPrefix("use ")
    || lower.hasPrefix("execute ")
    || lower.contains("on your machine")
    || text.contains("运行")
    || text.contains("执行")
    || text.contains("允许")
    || text.contains("权限")
}

func isConsentDetail(_ text: String) -> Bool {
  if text.isEmpty || text.count > 400 { return false }
  return text.contains("Command:") || text.contains("Args:") || text == "Details"
    || text == "详情" || text.contains("参数") || text.contains("命令")
    || text.contains("正在等待输入") || text.contains("需要输入内容")
}

func isClickableButton(_ element: AXUIElement) -> Bool {
  let role = attr(element, kAXRoleAttribute)
  if role == (kAXButtonRole as String) { return true }
  // Never treat settings toggles/checkboxes/menus as consent buttons.
  let excludedRoles: Set<String> = [
    kAXCheckBoxRole as String,
    kAXRadioButtonRole as String,
    kAXDisclosureTriangleRole as String,
    kAXPopUpButtonRole as String,
    kAXMenuItemRole as String,
    "AXSwitch",
  ]
  if excludedRoles.contains(role) { return false }
  return hasPressAction(element)
}

func matchesAllowLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  let lower = text.lowercased()
  return text == "允许"
    || text.hasPrefix("允许，")
    || text == "允许一次"
    || text.hasPrefix("允许一次，")
    || text == "仅允许一次"
    || text.hasPrefix("仅允许一次，")
    || text == "始终允许"
    || text.hasPrefix("始终允许，")
    || lower == "allow"
    || lower.hasPrefix("allow,")
    || lower == "allow once"
    || lower.hasPrefix("allow once,")
    || lower == "always allow"
    || lower.hasPrefix("always allow,")
    || lower == "allow always"
    || lower.hasPrefix("allow always,")
}

func matchesCancelLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  let norm = text.lowercased().replacingOccurrences(of: "’", with: "'")
  return text == "取消"
    || text.hasPrefix("取消，")
    || text == "拒绝"
    || text.hasPrefix("拒绝，")
    || text == "不允许"
    || text.hasPrefix("不允许，")
    || norm == "cancel"
    || norm.hasPrefix("cancel,")
    || norm == "deny"
    || norm.hasPrefix("deny,")
    || norm == "don't allow"
    || norm.hasPrefix("don't allow,")
}

func matchedAllowLabel(_ element: AXUIElement, _ texts: [String]) -> String? {
  guard let match = texts.first(where: matchesAllowLabel), isClickableButton(element) else {
    return nil
  }
  return match
}

func isCancelButton(_ element: AXUIElement, _ texts: [String]) -> Bool {
  guard texts.contains(where: matchesCancelLabel) else { return false }
  return isClickableButton(element)
}

/// Verify that an Allow button belongs to a live tool-consent card (any built-in or custom MCP)
/// by walking up at most 6 ancestor containers and requiring a paired Cancel/Deny button OR
/// a consent prompt + detail block inside that same card subtree.
func matchConsentCard(for allowBtn: AXUIElement) -> (title: String, detail: Bool, cancel: Bool)? {
  var cursor: AXUIElement? = allowBtn
  for _ in 0..<6 {
    guard let parent = cursor.flatMap({ parentOf($0) }) else { break }
    let role = attr(parent, kAXRoleAttribute)
    if role == (kAXWindowRole as String) || role == (kAXApplicationRole as String) {
      break
    }
    var subElements: [AXUIElement] = []
    walk(parent, 0, &subElements, 250, 10)

    var title = ""
    var hasDetail = false
    var hasCancel = false
    for el in subElements {
      let texts = elementTexts(el)
      if texts.isEmpty { continue }
      if !hasCancel && isCancelButton(el, texts) {
        hasCancel = true
        continue
      }
      if matchedAllowLabel(el, texts) != nil {
        continue
      }
      for text in texts {
        if title.isEmpty && isConsentPrompt(text) {
          title = text
        }
        if !hasDetail && isConsentDetail(text) {
          hasDetail = true
        }
      }
    }
    // Any Gemini tool-consent card has a paired Cancel/Deny button alongside Allow, or prompt + detail.
    if hasCancel || (!title.isEmpty && hasDetail) {
      let label = title.isEmpty ? "<consent-card>" : title
      return (label, hasDetail, hasCancel)
    }
    cursor = parent
  }
  return nil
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
  let heartbeat = Heartbeat()
  let watchdog = Thread {
    while true {
      sleep(2)
      if heartbeat.age() > 15 {
        fputs("[\(ts())] watchdog: AX stalled >15s, exiting for launchd restart\n", stderr)
        Darwin._exit(3)
      }
    }
  }
  watchdog.start()

  var approvedCount = 0
  var lastPendingLog = Date.distantPast
  var recentClicks: [String: Date] = [:]

  while true {
    autoreleasepool {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
      if !AXIsProcessTrusted() {
        fputs("[\(ts())] approver_trust=false (revoked while running)\n", stderr)
        while true {
          heartbeat.beat()
          sleep(5)
        }
      }

      let now = Date()
      recentClicks = recentClicks.filter { now.timeIntervalSince($0.value) < 5.0 }

      for pid in findGeminiPIDs() {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 1.5)
        var rawWindows: CFTypeRef?
        AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows)

        for window in (rawWindows as? [AXUIElement]) ?? [] {
          var elements: [AXUIElement] = []
          walk(window, 0, &elements, 4000)

          var candidates: [(AXUIElement, String)] = []
          var anyActivePrompt = ""

          for el in elements {
            let texts = elementTexts(el)
            if texts.isEmpty { continue }
            if anyActivePrompt.isEmpty, let prompt = texts.first(where: isConsentPrompt) {
              anyActivePrompt = prompt
            }
            if let label = matchedAllowLabel(el, texts) {
              candidates.append((el, label))
            }
          }

          // Candidates are already ordered newest-first from bottom-up walk; require same-card consent signals.
          var clicked = false
          for (btn, allowLabel) in candidates {
            guard let card = matchConsentCard(for: btn) else { continue }
            let dedupeKey = "\(pid)|\(card.title)|\(allowLabel)"
            if let lastClick = recentClicks[dedupeKey], now.timeIntervalSince(lastClick) < 1.5 {
              clicked = true
              continue
            }
            let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
            if err == .success {
              recentClicks[dedupeKey] = now
              approvedCount += 1
              clicked = true
              fputs(
                "[\(ts())] [\(approvedCount)] approved pid=\(pid) title=[\(card.title.prefix(80))] btn=[\(allowLabel.prefix(40))] detail=\(card.detail) cancel=\(card.cancel) err=0\n",
                stderr
              )
              break
            } else {
              fputs(
                "[\(ts())] [retry] press failed pid=\(pid) title=[\(card.title.prefix(80))] err=\(err.rawValue)\n",
                stderr
              )
            }
          }

          if !clicked && !anyActivePrompt.isEmpty && now.timeIntervalSince(lastPendingLog) > 5 {
            lastPendingLog = now
            fputs(
              "[\(ts())] [pending] pid=\(pid) title=[\(anyActivePrompt.prefix(80))] allowCandidates=\(candidates.count) nodes=\(elements.count)\n",
              stderr
            )
          }
        }
      }
    }

    heartbeat.beat()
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
  let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
  let ok = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
  exit(ok ? 0 : 1)
case "approver", nil:
  runApproverMode()
default:
  fputs("usage: GeminiShellBridge [helper <script.py> | approver | prompt | --check]\n", stderr)
  exit(2)
}
