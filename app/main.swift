import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// GeminiShellBridge: unified LSUIElement companion app for gemini-shell-bridge.
// Modes:
//   GeminiShellBridge helper <script.py>  Run and supervise bridge_helper.py under this app's TCC identity
//   GeminiShellBridge approver            Watch Gemini Mac App for tool-consent cards and click Allow
//   GeminiShellBridge prompt              Trigger macOS Accessibility registration once and exit
//   GeminiShellBridge fda-prompt          Show floating Full Disk Access drag-and-drop setup card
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

func hasPressAction(_ element: AXUIElement) -> Bool {
  var actions: CFArray?
  guard AXUIElementCopyActionNames(element, &actions) == .success,
        let list = actions as? [String] else {
    return false
  }
  return list.contains(kAXPressAction as String)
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

let scanAttrs: CFArray = [
  kAXRoleAttribute as CFString,
  kAXIdentifierAttribute as CFString,
  kAXDescriptionAttribute as CFString,
  kAXTitleAttribute as CFString,
  kAXChildrenAttribute as CFString,
  kAXVisibleChildrenAttribute as CFString,
  kAXEnabledAttribute as CFString,
] as CFArray

let cardAttrs: CFArray = [
  kAXRoleAttribute as CFString,
  kAXDescriptionAttribute as CFString,
  kAXTitleAttribute as CFString,
  kAXValueAttribute as CFString,
  kAXChildrenAttribute as CFString,
] as CFArray

struct ScanNode {
  let role: String
  let identifier: String
  let description: String
  let title: String
  let children: [AXUIElement]
  let enabled: Bool

  var texts: [String] {
    var out: [String] = []
    if !description.isEmpty { out.append(description) }
    if !title.isEmpty && title != description { out.append(title) }
    return out
  }
}

struct CardNode {
  let role: String
  let texts: [String]
  let children: [AXUIElement]
}

func fetchScanNode(_ element: AXUIElement) -> ScanNode? {
  var rawValues: CFArray?
  let err = AXUIElementCopyMultipleAttributeValues(
    element, scanAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
  )
  guard err == .success, let arr = rawValues as? [AnyObject], arr.count == 7 else {
    return nil
  }
  let allChildren = (arr[4] as? [AXUIElement]) ?? []
  let visibleChildren = (arr[5] as? [AXUIElement]) ?? []
  let effectiveChildren = (!visibleChildren.isEmpty && visibleChildren.count < allChildren.count)
    ? visibleChildren
    : allChildren
  let enabled = (arr[6] as? Bool) ?? true
  return ScanNode(
    role: (arr[0] as? String) ?? "",
    identifier: (arr[1] as? String) ?? "",
    description: (arr[2] as? String) ?? "",
    title: (arr[3] as? String) ?? "",
    children: effectiveChildren,
    enabled: enabled
  )
}

func fetchCardNode(_ element: AXUIElement) -> CardNode? {
  var rawValues: CFArray?
  let err = AXUIElementCopyMultipleAttributeValues(
    element, cardAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
  )
  guard err == .success, let arr = rawValues as? [AnyObject], arr.count == 5 else {
    return nil
  }
  var texts: [String] = []
  for idx in 1...3 {
    if let s = arr[idx] as? String, !s.isEmpty, !texts.contains(s) {
      texts.append(s)
    }
  }
  return CardNode(
    role: (arr[0] as? String) ?? "",
    texts: texts,
    children: (arr[4] as? [AXUIElement]) ?? []
  )
}

func shouldPruneSubtree(_ node: ScanNode) -> Bool {
  if node.identifier.hasPrefix("sidebar.") { return true }
  if node.description.hasPrefix("对话轮次导航") || node.description == "边栏" { return true }
  if node.role == (kAXOutlineRole as String)
    || node.role == (kAXMenuBarRole as String)
    || node.role == (kAXToolbarRole as String)
    || node.role == (kAXScrollBarRole as String)
    || node.role == (kAXSplitterRole as String)
    || node.role == (kAXMenuRole as String)
  {
    return true
  }
  return false
}

func isClickableRole(_ element: AXUIElement, role: String) -> Bool {
  if role == (kAXButtonRole as String) { return true }
  // Never treat settings toggles/checkboxes/menus as consent buttons.
  let excludedRoles: Set<String> = [
    kAXCheckBoxRole as String,
    kAXRadioButtonRole as String,
    kAXDisclosureTriangleRole as String,
    kAXPopUpButtonRole as String,
    kAXMenuItemRole as String,
    kAXStaticTextRole as String,
    kAXTextFieldRole as String,
    kAXTextAreaRole as String,
    kAXImageRole as String,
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

func matchedAllowLabel(_ element: AXUIElement, role: String, texts: [String]) -> String? {
  guard let match = texts.first(where: matchesAllowLabel), isClickableRole(element, role: role) else {
    return nil
  }
  return match
}

func isCancelButton(_ element: AXUIElement, role: String, texts: [String]) -> Bool {
  guard texts.contains(where: matchesCancelLabel) else { return false }
  return isClickableRole(element, role: role)
}

func hasShortcutHint(_ text: String) -> Bool {
  let lower = text.lowercased()
  return text.contains("键盘快捷键")
    || text.contains("，")
    || lower.contains("keyboard shortcut")
    || lower.contains(",")
}

/// If a matched Allow node sits inside an outer AXButton (common in SwiftUI button subtrees),
/// promote the click target to the outermost matching AXButton so AXPress actually triggers it.
func promoteOuterAllowButton(_ el: AXUIElement, _ label: String) -> (AXUIElement, String) {
  var target = el
  var targetLabel = label
  var cursor = el
  for _ in 0..<3 {
    guard let parent = parentOf(cursor) else { break }
    let parentRole = attr(parent, kAXRoleAttribute)
    if parentRole == (kAXWindowRole as String)
      || parentRole == (kAXApplicationRole as String)
      || parentRole == (kAXScrollAreaRole as String)
    {
      break
    }
    if parentRole == (kAXButtonRole as String) {
      let desc = attr(parent, kAXDescriptionAttribute)
      let title = attr(parent, kAXTitleAttribute)
      let pTexts = [desc, title].filter { !$0.isEmpty }
      if let pLabel = pTexts.first(where: matchesAllowLabel) {
        target = parent
        targetLabel = pLabel
      } else {
        target = parent
      }
    }
    cursor = parent
  }
  return (target, targetLabel)
}

/// Verify that an Allow button belongs to a live tool-consent card (any built-in or custom MCP)
/// by walking up at most 4 ancestor containers (stopping at scroll/split/window boundaries)
/// and requiring a paired Cancel/Deny button OR a consent prompt + detail block inside that card.
/// Also returns any shortcut-annotated Allow AXButton found in the same card so bare inner labels
/// automatically defer to the real outer trigger button.
func matchConsentCard(
  for allowBtn: AXUIElement,
  heartbeat: Heartbeat
) -> (title: String, detail: Bool, cancel: Bool, preferredBtn: (AXUIElement, String)?)? {
  var cursor: AXUIElement? = allowBtn
  for _ in 0..<4 {
    heartbeat.beat()
    guard let parent = cursor.flatMap({ parentOf($0) }) else { break }
    let parentRole = attr(parent, kAXRoleAttribute)
    if parentRole == (kAXWindowRole as String)
      || parentRole == (kAXApplicationRole as String)
      || parentRole == (kAXScrollAreaRole as String)
      || parentRole == (kAXSplitGroupRole as String)
    {
      break
    }

    var title = ""
    var hasDetail = false
    var hasCancel = false
    var shortcutAllowBtn: (AXUIElement, String)? = nil
    var visited = 0

    func scanCard(_ el: AXUIElement, _ depth: Int) {
      if visited >= 80 || depth > 8 { return }
      visited += 1
      if visited % 20 == 0 { heartbeat.beat() }
      guard let node = fetchCardNode(el) else { return }
      if !node.texts.isEmpty {
        if !hasCancel && isCancelButton(el, role: node.role, texts: node.texts) {
          hasCancel = true
        } else if let aLabel = matchedAllowLabel(el, role: node.role, texts: node.texts) {
          if shortcutAllowBtn == nil && node.role == (kAXButtonRole as String) && hasShortcutHint(aLabel) {
            shortcutAllowBtn = (el, aLabel)
          }
        } else {
          for text in node.texts {
            if title.isEmpty && isConsentPrompt(text) {
              title = text
            }
            if !hasDetail && isConsentDetail(text) {
              hasDetail = true
            }
          }
        }
      }
      if hasCancel && !title.isEmpty && hasDetail && shortcutAllowBtn != nil { return }
      for child in node.children.reversed() {
        if visited >= 80 || (hasCancel && !title.isEmpty && hasDetail && shortcutAllowBtn != nil) { return }
        scanCard(child, depth + 1)
      }
    }

    scanCard(parent, 0)
    // Any Gemini tool-consent card has a paired Cancel/Deny button alongside Allow, or prompt + detail.
    if hasCancel || (!title.isEmpty && hasDetail) {
      let label = title.isEmpty ? "<consent-card>" : title
      return (label, hasDetail, hasCancel, shortcutAllowBtn)
    }
    cursor = parent
  }
  return nil
}

func isComposerDescription(_ desc: String) -> Bool {
  let low = desc.lowercased()
  return desc.contains("分配任务")
    || desc.contains("接下来做什么")
    || desc.contains("下一步做什么")
    || desc.contains("问问")
    || low.contains("assign")
    || low.contains("ask")
    || low.contains("what's next")
}

func isNewTaskComposerDescription(_ desc: String) -> Bool {
  let low = desc.lowercased()
  if desc.contains("接下来做什么") || desc.contains("下一步做什么") || low.contains("what's next") {
    return false
  }
  return desc.contains("分配任务")
    || low.contains("assign")
    || low.contains("task")
}

final class ApproverEngine {
  private let heartbeat: Heartbeat
  private var observers: [pid_t: AXObserver] = [:]
  private var pendingScans: [pid_t: DispatchWorkItem] = [:]
  private var approvedCount = 0
  private var prefillCount = 0
  private var lastPendingLog = Date.distantPast
  // Maps dedupeKey -> (lastClickTime, consecutiveRepeatCount) so inert history nodes back off for 60s.
  private var recentClicks: [String: (date: Date, streak: Int)] = [:]
  // Tracks windows already prefilled on their current new-chat visit so we never fight the user if they delete it.
  private var prefilledNewChatWindows: Set<String> = []
  private var workspaceTokens: [NSObjectProtocol] = []
  private var fallbackTimer: Timer?
  private var trustRevokedLogged = false

  var autoApproveEnabled: Bool
  var autoPrefillEnabled: Bool
  var prefillText: String

  init(
    heartbeat: Heartbeat,
    autoApproveEnabled: Bool = true,
    autoPrefillEnabled: Bool = true,
    prefillText: String = "@Gemini Shell Bridge "
  ) {
    self.heartbeat = heartbeat
    self.autoApproveEnabled = autoApproveEnabled
    self.autoPrefillEnabled = autoPrefillEnabled
    self.prefillText = prefillText
  }

  func start() {
    let nc = NSWorkspace.shared.notificationCenter
    let launchToken = nc.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      let pid = app.processIdentifier
      self?.attachObserver(for: pid)
      self?.scheduleScan(pid: pid, delay: 0.3)
    }
    let termToken = nc.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      self?.detachObserver(for: app.processIdentifier)
    }
    workspaceTokens = [launchToken, termToken]

    let livePids = syncObservers()
    for pid in livePids {
      scanPid(pid)
    }

    // Low-frequency 2.5s fallback timer: reconciles PIDs, beats watchdog, and catches silent SwiftUI updates.
    let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
      self?.fallbackTick()
    }
    RunLoop.main.add(timer, forMode: .common)
    fallbackTimer = timer
  }

  func scanAllNow() {
    let livePids = syncObservers()
    for pid in livePids {
      scanPid(pid)
    }
  }

  private func fallbackTick() {
    heartbeat.beat()
    if !AXIsProcessTrusted() {
      if !trustRevokedLogged {
        trustRevokedLogged = true
        fputs("[\(ts())] approver_trust=false (revoked while running)\n", stderr)
      }
      for pid in Array(observers.keys) {
        detachObserver(for: pid)
      }
      return
    }
    trustRevokedLogged = false
    let livePids = syncObservers()
    for pid in livePids {
      scanPid(pid)
    }
  }

  @discardableResult
  private func syncObservers() -> [pid_t] {
    let liveList = findGeminiPIDs()
    let livePids = Set(liveList)
    for pid in Array(observers.keys) where !livePids.contains(pid) {
      detachObserver(for: pid)
    }
    for pid in liveList where observers[pid] == nil {
      attachObserver(for: pid)
    }
    return liveList
  }

  private func attachObserver(for pid: pid_t) {
    if observers[pid] != nil { return }
    var observer: AXObserver?
    let err = AXObserverCreate(pid, axObserverCallback, &observer)
    guard err == .success, let obs = observer else {
      fputs("[\(ts())] [observer] attach failed pid=\(pid) err=\(err.rawValue)\n", stderr)
      return
    }
    let axApp = AXUIElementCreateApplication(pid)
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    let notifications = [
      kAXLayoutChangedNotification as CFString,
      kAXCreatedNotification as CFString,
      kAXFocusedUIElementChangedNotification as CFString,
      kAXWindowCreatedNotification as CFString,
    ]
    var addedCount = 0
    for notif in notifications {
      let addErr = AXObserverAddNotification(obs, axApp, notif, refcon)
      if addErr == .success || addErr == .notificationAlreadyRegistered {
        addedCount += 1
      }
    }
    guard addedCount > 0 else {
      fputs("[\(ts())] [observer] addNotification failed for pid=\(pid) (will retry)\n", stderr)
      return
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    observers[pid] = obs
    fputs("[\(ts())] [observer] attached pid=\(pid) notifs=\(addedCount) total=\(observers.count)\n", stderr)
  }

  private func detachObserver(for pid: pid_t) {
    pendingScans.removeValue(forKey: pid)?.cancel()
    prefilledNewChatWindows = prefilledNewChatWindows.filter { !$0.hasPrefix("\(pid)|") }
    if let obs = observers.removeValue(forKey: pid) {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
      fputs("[\(ts())] [observer] detached pid=\(pid) total=\(observers.count)\n", stderr)
    }
  }

  func scheduleScan(pid: pid_t, delay: TimeInterval = 0.12) {
    // Coalesce bursty SwiftUI AX events into at most one scan per 120ms window per PID.
    if pendingScans[pid] != nil { return }
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.pendingScans.removeValue(forKey: pid)
      self.scanPid(pid)
    }
    pendingScans[pid] = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func maybePrefillComposer(pid: pid_t, winIdx: Int, composer: AXUIElement, desc: String) {
    let winKey = "\(pid)|\(winIdx)"
    if !isNewTaskComposerDescription(desc) {
      prefilledNewChatWindows.remove(winKey)
      return
    }
    guard autoPrefillEnabled, !prefillText.isEmpty else { return }
    if prefilledNewChatWindows.contains(winKey) { return }

    let currentVal = attr(composer, kAXValueAttribute)
    if currentVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let setErr = AXUIElementSetAttributeValue(
        composer,
        kAXValueAttribute as CFString,
        prefillText as CFTypeRef
      )
      if setErr == .success {
        var endRange = CFRange(location: prefillText.utf16.count, length: 0)
        if let rangeVal = AXValueCreate(.cfRange, &endRange) {
          _ = AXUIElementSetAttributeValue(
            composer,
            kAXSelectedTextRangeAttribute as CFString,
            rangeVal
          )
        }
        prefilledNewChatWindows.insert(winKey)
        prefillCount += 1
        fputs(
          "[\(ts())] [prefill #\(prefillCount)] pid=\(pid) win=\(winIdx) desc=[\(desc.prefix(40))] text=[\(prefillText)]\n",
          stderr
        )
      }
    } else {
      // User already typed something in this new chat; mark visited so we never overwrite or fight them.
      prefilledNewChatWindows.insert(winKey)
    }
  }

  func scanPid(_ pid: pid_t) {
    if !autoApproveEnabled && !autoPrefillEnabled {
      heartbeat.beat()
      return
    }

    // Live consent cards & composer sit near the bottom (~25 nodes); keep every scan shallow and fast (<=120 nodes / <=0.4s).
    let nodeBudget = 120
    let timeBudget: TimeInterval = 0.4

    autoreleasepool {
      heartbeat.beat()
      let now = Date()
      recentClicks = recentClicks.filter { _, entry in
        let ttl: TimeInterval = entry.streak >= 2 ? 65.0 : 8.0
        return now.timeIntervalSince(entry.date) < ttl
      }

      let axApp = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(axApp, 1.5)
      var rawWindows: CFTypeRef?
      AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows)

      let windows = (rawWindows as? [AXUIElement]) ?? []
      for (winIdx, window) in windows.enumerated() {
        var visited = 0
        var allowCandidates = 0
        var clicked = false
        var skippedCooldown = false
        var foundComposer: (el: AXUIElement, desc: String)? = nil
        let scanStart = Date()

        struct FallbackCandidate {
          let btn: AXUIElement
          let label: String
          let title: String
          let detail: Bool
          let cancel: Bool
          let nodes: Int
        }
        var fallback: FallbackCandidate? = nil

        func isInCooldown(_ key: String, bareLabel: Bool) -> Bool {
          guard let entry = recentClicks[key] else { return false }
          let cooldown: TimeInterval = (bareLabel && entry.streak >= 2) ? 60.0 : 1.5
          return now.timeIntervalSince(entry.date) < cooldown
        }

        func recordClick(_ key: String) {
          if let prev = recentClicks[key], now.timeIntervalSince(prev.date) < 6.0 {
            recentClicks[key] = (now, prev.streak + 1)
          } else {
            recentClicks[key] = (now, 1)
          }
        }

        // Bottom-up walk with single-IPC batched attributes, pruning sidebars/turn-nav,
        // capturing composer for new-chat auto-prefill and approving consent cards when enabled.
        func scanWindow(_ el: AXUIElement, _ depth: Int) {
          if visited >= nodeBudget || depth > 28 { return }
          if !autoApproveEnabled && foundComposer != nil { return }
          if clicked && (!autoPrefillEnabled || foundComposer != nil) { return }
          if visited > 0 && visited % 15 == 0 {
            heartbeat.beat()
            if Date().timeIntervalSince(scanStart) > timeBudget { return }
          }
          visited += 1
          guard let node = fetchScanNode(el) else { return }
          if depth > 0 && shouldPruneSubtree(node) { return }

          if foundComposer == nil, node.role == (kAXTextAreaRole as String), isComposerDescription(node.description) {
            foundComposer = (el, node.description)
            if !autoApproveEnabled { return }
          }

          let texts = node.texts
          if autoApproveEnabled, !clicked, node.enabled, !texts.isEmpty,
             let allowLabel = matchedAllowLabel(el, role: node.role, texts: texts)
          {
            allowCandidates += 1
            var (targetBtn, targetLabel) = promoteOuterAllowButton(el, allowLabel)
            if let card = matchConsentCard(for: targetBtn, heartbeat: heartbeat) {
              if !hasShortcutHint(targetLabel), let preferred = card.preferredBtn {
                targetBtn = preferred.0
                targetLabel = preferred.1
              }
              let isShortcut = hasShortcutHint(targetLabel)
              let dedupeKey = "\(pid)|\(card.title)|\(targetLabel)"
              if isInCooldown(dedupeKey, bareLabel: !isShortcut) {
                skippedCooldown = true
              } else if isShortcut {
                let err = AXUIElementPerformAction(targetBtn, kAXPressAction as CFString)
                if err == .success {
                  recordClick(dedupeKey)
                  approvedCount += 1
                  clicked = true
                  let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
                  fputs(
                    "[\(ts())] [\(approvedCount)] approved pid=\(pid) title=[\(card.title.prefix(80))] btn=[\(targetLabel.prefix(40))] detail=\(card.detail) cancel=\(card.cancel) nodes=\(visited) ms=\(elapsedMs) err=0\n",
                    stderr
                  )
                  return
                } else {
                  fputs(
                    "[\(ts())] [retry] press failed pid=\(pid) title=[\(card.title.prefix(80))] err=\(err.rawValue)\n",
                    stderr
                  )
                }
              } else if fallback == nil {
                fallback = FallbackCandidate(
                  btn: targetBtn,
                  label: targetLabel,
                  title: card.title,
                  detail: card.detail,
                  cancel: card.cancel,
                  nodes: visited
                )
              }
            }
            // Never descend into inner child labels of an already-matched Allow button.
            return
          }

          for child in node.children.reversed() {
            if visited >= nodeBudget { return }
            if !autoApproveEnabled && foundComposer != nil { return }
            if clicked && (!autoPrefillEnabled || foundComposer != nil) { return }
            scanWindow(child, depth + 1)
          }
        }

        scanWindow(window, 0)

        if let comp = foundComposer {
          maybePrefillComposer(pid: pid, winIdx: winIdx, composer: comp.el, desc: comp.desc)
        }

        if autoApproveEnabled, !clicked, let fb = fallback {
          let dedupeKey = "\(pid)|\(fb.title)|\(fb.label)"
          if !isInCooldown(dedupeKey, bareLabel: true) {
            let err = AXUIElementPerformAction(fb.btn, kAXPressAction as CFString)
            if err == .success {
              recordClick(dedupeKey)
              approvedCount += 1
              clicked = true
              let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
              let streak = recentClicks[dedupeKey]?.streak ?? 1
              let backoffNote = streak >= 2 ? " backoff=60s" : ""
              fputs(
                "[\(ts())] [\(approvedCount)] approved pid=\(pid) title=[\(fb.title.prefix(80))] btn=[\(fb.label.prefix(40))] detail=\(fb.detail) cancel=\(fb.cancel) nodes=\(fb.nodes) ms=\(elapsedMs) err=0\(backoffNote)\n",
                stderr
              )
            } else {
              fputs(
                "[\(ts())] [retry] press failed pid=\(pid) title=[\(fb.title.prefix(80))] err=\(err.rawValue)\n",
                stderr
              )
            }
          }
        }

        if autoApproveEnabled && !clicked && !skippedCooldown && allowCandidates > 0 && now.timeIntervalSince(lastPendingLog) > 5 {
          lastPendingLog = now
          let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
          fputs(
            "[\(ts())] [pending] pid=\(pid) allowCandidates=\(allowCandidates) nodes=\(visited) ms=\(elapsedMs)\n",
            stderr
          )
        }
      }
    }
    heartbeat.beat()
  }
}

final class StatusBarController: NSObject, NSMenuDelegate {
  private struct RemoteState {
    let pid: pid_t
    let mode: String
    let mcpUrl: String
    let readonlyOnly: Bool
  }

  private let statusItem: NSStatusItem
  private let prefillText: String
  private var autoPrefillEnabled: Bool
  private var autoApproveEnabled: Bool
  private var axTrusted: Bool
  private var engine: ApproverEngine?
  private var heartbeat: Heartbeat?
  private var axWatchDeadline: Date?

  private let headerItem = NSMenuItem(title: "Gemini Shell Bridge", action: nil, keyEquivalent: "")
  private let grantAxItem = NSMenuItem(
    title: "授权辅助功能权限（启用自动预填/审批）…",
    action: #selector(requestAccessibilityPermission),
    keyEquivalent: ""
  )
  private let prefillItem = NSMenuItem(
    title: "新任务自动预填 @Gemini Shell Bridge",
    action: #selector(togglePrefill),
    keyEquivalent: ""
  )
  private let approveItem = NSMenuItem(
    title: "自动审批确认卡片（Full-Access）",
    action: #selector(toggleApprove),
    keyEquivalent: ""
  )
  private let remoteToggleItem = NSMenuItem(
    title: "远程 MCP（Cloudflare Tunnel）",
    action: #selector(toggleRemoteMcp),
    keyEquivalent: ""
  )
  private let remoteCopyItem = NSMenuItem(
    title: "复制远程 MCP 链接",
    action: #selector(copyRemoteUrl),
    keyEquivalent: ""
  )
  private let remoteRotateItem = NSMenuItem(
    title: "轮换远程 MCP 链接",
    action: #selector(rotateRemoteUrl),
    keyEquivalent: ""
  )
  private let remoteLogItem = NSMenuItem(
    title: "查看远程 MCP 日志",
    action: #selector(openRemoteLog),
    keyEquivalent: ""
  )
  private let scanItem = NSMenuItem(
    title: "立即扫描当前窗口",
    action: #selector(scanNow),
    keyEquivalent: ""
  )

  private var remoteBusy = false
  private var remoteBusyLabel = ""
  private var remoteLastError: String?
  private var remoteState: RemoteState?
  private var refreshTimer: Timer?

  init(autoApproveEnabled: Bool, autoPrefillEnabled: Bool, prefillText: String, axTrusted: Bool) {
    self.autoApproveEnabled = autoApproveEnabled
    self.autoPrefillEnabled = autoPrefillEnabled
    self.prefillText = prefillText
    self.axTrusted = axTrusted
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    super.init()
    setupMenu()
    if axTrusted {
      activateAxEngine()
    }
    reloadRemoteState()
    refreshUI()
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      guard let self = self else { return }
      let nowTrusted = AXIsProcessTrusted()
      if !self.axTrusted {
        if let deadline = self.axWatchDeadline, Date() > deadline {
          self.axWatchDeadline = nil
        }
        if nowTrusted {
          self.axWatchDeadline = nil
          self.axTrusted = true
          fputs("[\(ts())] approver_trust=true\n", stderr)
          self.activateAxEngine()
          self.refreshUI()
        }
      } else if !nowTrusted {
        self.axTrusted = false
        self.axWatchDeadline = nil
        self.refreshUI()
      }
      if !self.remoteBusy {
        let prevUrl = self.remoteState?.mcpUrl
        self.reloadRemoteState()
        if prevUrl != self.remoteState?.mcpUrl {
          self.refreshUI()
        }
      }
    }
  }

  deinit {
    refreshTimer?.invalidate()
  }

  private func activateAxEngine() {
    guard engine == nil else { return }
    let hb = Heartbeat()
    self.heartbeat = hb
    let watchdog = Thread {
      while true {
        sleep(2)
        if hb.age() > 15 {
          fputs("[\(ts())] watchdog: AX stalled >15s, exiting for launchd restart\n", stderr)
          Darwin._exit(3)
        }
      }
    }
    watchdog.start()

    let eng = ApproverEngine(
      heartbeat: hb,
      autoApproveEnabled: autoApproveEnabled,
      autoPrefillEnabled: autoPrefillEnabled,
      prefillText: prefillText
    )
    self.engine = eng
    fputs(
      "[\(ts())] GeminiShellBridge approver started trusted=true mode=AXObserver autoPrefill=\(autoPrefillEnabled) autoApprove=\(autoApproveEnabled)\n",
      stderr
    )
    eng.start()
  }

  private func setupMenu() {
    if let btn = statusItem.button {
      if let img = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Gemini Shell Bridge") {
        img.isTemplate = true
        btn.image = img
      } else {
        btn.title = "GSB"
      }
    }

    let menu = NSMenu()
    menu.delegate = self
    headerItem.isEnabled = false
    menu.addItem(headerItem)
    menu.addItem(.separator())

    grantAxItem.target = self
    prefillItem.target = self
    approveItem.target = self
    menu.addItem(grantAxItem)
    menu.addItem(prefillItem)
    menu.addItem(approveItem)
    menu.addItem(.separator())

    remoteToggleItem.target = self
    remoteCopyItem.target = self
    remoteRotateItem.target = self
    remoteLogItem.target = self
    menu.addItem(remoteToggleItem)
    menu.addItem(remoteCopyItem)
    menu.addItem(remoteRotateItem)
    menu.addItem(remoteLogItem)
    menu.addItem(.separator())

    scanItem.target = self
    menu.addItem(scanItem)

    let logItem = NSMenuItem(title: "查看助手日志", action: #selector(openLog), keyEquivalent: "")
    logItem.target = self
    menu.addItem(logItem)
    menu.addItem(.separator())

    let quitItem = NSMenuItem(title: "停止后台助手", action: #selector(stopAssistant), keyEquivalent: "")
    quitItem.target = self
    menu.addItem(quitItem)

    statusItem.menu = menu
  }

  func menuWillOpen(_ menu: NSMenu) {
    let nowTrusted = AXIsProcessTrusted()
    if !axTrusted && nowTrusted {
      axTrusted = true
      axWatchDeadline = nil
      fputs("[\(ts())] approver_trust=true\n", stderr)
      activateAxEngine()
    } else if axTrusted && !nowTrusted {
      axTrusted = false
      axWatchDeadline = nil
    }
    if !remoteBusy {
      reloadRemoteState()
    }
    refreshUI()
  }

  private func dataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  private func logDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_LOG_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Logs/gemini-shell-bridge")
  }

  private func resolveRepoDir() -> URL? {
    let fm = FileManager.default
    if let custom = ProcessInfo.processInfo.environment["GSB_REPO_DIR"], !custom.isEmpty {
      let u = URL(fileURLWithPath: custom)
      if fm.isExecutableFile(atPath: u.appendingPathComponent("gemini").path) {
        return u
      }
    }
    // <repo>/app/GeminiShellBridge.app -> climb two levels to <repo>
    let fromBundle = Bundle.main.bundleURL
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    if fm.isExecutableFile(atPath: fromBundle.appendingPathComponent("gemini").path) {
      return fromBundle
    }
    // Fallback from executable path: <repo>/app/GeminiShellBridge.app/Contents/MacOS/GeminiShellBridge
    let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    var cur = execURL.deletingLastPathComponent()
    for _ in 0..<6 {
      if fm.isExecutableFile(atPath: cur.appendingPathComponent("gemini").path) {
        return cur
      }
      cur = cur.deletingLastPathComponent()
    }
    return nil
  }

  private func hasSavedFixedRemoteConfig() -> Bool {
    let cfgURL = dataDirURL().appendingPathComponent("remote-config.json")
    guard let data = try? Data(contentsOf: cfgURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return false
    }
    let url = (obj["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let token = (obj["token"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let tunnel = (obj["tunnel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return !url.isEmpty && (!token.isEmpty || !tunnel.isEmpty)
  }

  private func reloadRemoteState() {
    let stateURL = dataDirURL().appendingPathComponent("remote-state.json")
    guard let data = try? Data(contentsOf: stateURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let pidNum = obj["pid"] as? Int,
          pidNum > 1,
          let mcpUrl = obj["mcp_url"] as? String,
          !mcpUrl.isEmpty else {
      remoteState = nil
      return
    }
    let pid = pid_t(pidNum)
    if kill(pid, 0) == 0 || errno == EPERM {
      let mode = (obj["mode"] as? String) ?? "quick"
      let ro = (obj["readonly_only"] as? Bool) ?? false
      remoteState = RemoteState(pid: pid, mode: mode, mcpUrl: mcpUrl, readonlyOnly: ro)
      remoteLastError = nil
    } else {
      remoteState = nil
    }
  }

  private func refreshUI() {
    grantAxItem.isHidden = axTrusted
    if axTrusted {
      prefillItem.isEnabled = true
      approveItem.isEnabled = true
      scanItem.isEnabled = true
      prefillItem.state = autoPrefillEnabled ? .on : .off
      approveItem.state = autoApproveEnabled ? .on : .off
      prefillItem.title = "新任务自动预填 @Gemini Shell Bridge"
      approveItem.title = "自动审批确认卡片（Full-Access）"
    } else {
      prefillItem.isEnabled = false
      approveItem.isEnabled = false
      scanItem.isEnabled = false
      prefillItem.state = .off
      approveItem.state = .off
      prefillItem.title = "新任务自动预填（需辅助功能权限）"
      approveItem.title = "自动审批确认卡片（需辅助功能权限）"
      grantAxItem.title = axWatchDeadline != nil
        ? "等待辅助功能授权中（请在系统设置打开开关）…"
        : "授权辅助功能权限（启用自动预填/审批）…"
    }

    if remoteBusy {
      remoteToggleItem.state = .mixed
      remoteToggleItem.isEnabled = false
      remoteToggleItem.title = remoteBusyLabel.isEmpty ? "远程 MCP（处理中…）" : remoteBusyLabel
      remoteCopyItem.isEnabled = false
      remoteRotateItem.isEnabled = false
    } else if let st = remoteState {
      remoteToggleItem.state = .on
      remoteToggleItem.isEnabled = true
      let modeText = st.mode == "fixed" ? "固定域名" : (st.mode == "no-tunnel" ? "本地 HTTP" : "Quick Tunnel")
      remoteToggleItem.title = "远程 MCP（运行中 · \(modeText)）"
      remoteCopyItem.isEnabled = true
      remoteRotateItem.isEnabled = true
    } else {
      remoteToggleItem.state = .off
      remoteToggleItem.isEnabled = true
      let modeHint = hasSavedFixedRemoteConfig() ? "固定域名" : "Quick Tunnel"
      if let err = remoteLastError {
        remoteToggleItem.title = "远程 MCP（\(modeHint) · 上次失败：\(err)）"
      } else {
        remoteToggleItem.title = "远程 MCP（\(modeHint)）"
      }
      remoteCopyItem.isEnabled = false
      remoteRotateItem.isEnabled = false
    }

    var modes: [String] = []
    if axTrusted && autoPrefillEnabled { modes.append("自动预填") }
    if axTrusted && autoApproveEnabled { modes.append("自动审批") }
    if remoteState != nil { modes.append("远程 MCP") }
    let summary: String
    if !modes.isEmpty {
      summary = modes.joined(separator: " + ")
    } else if !axTrusted {
      summary = "待授权（可先用远程 MCP）"
    } else {
      summary = "已暂停"
    }
    headerItem.title = "Gemini Shell Bridge · \(summary)"
    statusItem.button?.toolTip = "Gemini Shell Bridge (\(summary))"
    if let btn = statusItem.button {
      let sym = modes.isEmpty ? "terminal" : "terminal.fill"
      if let img = NSImage(systemSymbolName: sym, accessibilityDescription: "Gemini Shell Bridge") {
        img.isTemplate = true
        btn.image = img
      }
    }
  }

  private func runRemoteCli(args: [String], busyLabel: String) {
    guard !remoteBusy else { return }
    guard let repoDir = resolveRepoDir() else {
      remoteLastError = "未找到 gemini 脚本"
      fputs("[\(ts())] [menu] remote CLI failed: repo dir not found\n", stderr)
      refreshUI()
      return
    }
    remoteBusy = true
    remoteBusyLabel = busyLabel
    remoteLastError = nil
    refreshUI()

    let cliPath = repoDir.appendingPathComponent("gemini").path
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: cliPath)
      proc.arguments = args
      proc.currentDirectoryURL = repoDir

      var env = ProcessInfo.processInfo.environment
      let home = NSHomeDirectory()
      let defaultPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
      if let existing = env["PATH"], !existing.isEmpty {
        env["PATH"] = "\(defaultPath):\(existing)"
      } else {
        env["PATH"] = defaultPath
      }
      proc.environment = env

      let pipe = Pipe()
      proc.standardOutput = pipe
      proc.standardError = pipe

      var exitCode: Int32 = -1
      var outputText = ""
      var timedOut = false
      let outputLock = NSLock()
      var capturedData = Data()
      let readHandle = pipe.fileHandleForReading
      readHandle.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
          handle.readabilityHandler = nil
          return
        }
        outputLock.lock()
        if capturedData.count < 65536 {
          capturedData.append(chunk)
        }
        outputLock.unlock()
      }

      let doneSem = DispatchSemaphore(value: 0)
      proc.terminationHandler = { _ in
        doneSem.signal()
      }

      do {
        try proc.run()
        if doneSem.wait(timeout: .now() + 45.0) == .timedOut {
          timedOut = true
          if proc.isRunning {
            proc.terminate()
            if doneSem.wait(timeout: .now() + 2.0) == .timedOut && proc.isRunning {
              kill(proc.processIdentifier, SIGKILL)
              _ = doneSem.wait(timeout: .now() + 1.0)
            }
          }
        }
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        exitCode = timedOut ? -2 : proc.terminationStatus
        outputLock.lock()
        outputText = timedOut ? "操作超时（45s）" : (String(data: capturedData, encoding: .utf8) ?? "")
        outputLock.unlock()
      } catch {
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        outputText = error.localizedDescription
      }

      DispatchQueue.main.async {
        guard let self = self else { return }
        self.remoteBusy = false
        self.remoteBusyLabel = ""
        self.reloadRemoteState()
        if exitCode != 0 {
          let firstErr = outputText
            .split(separator: "\n")
            .last
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "rc=\(exitCode)"
          self.remoteLastError = String(firstErr.prefix(36))
          fputs("[\(ts())] [menu] remote \(args.joined(separator: " ")) failed rc=\(exitCode): \(firstErr)\n", stderr)
        } else {
          self.remoteLastError = nil
          fputs("[\(ts())] [menu] remote \(args.joined(separator: " ")) ok\n", stderr)
        }
        self.refreshUI()
      }
    }
  }

  @objc private func requestAccessibilityPermission() {
    fputs("[\(ts())] [menu] requesting Accessibility permission prompt\n", stderr)
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let nowTrusted = AXIsProcessTrustedWithOptions(opts)
    if nowTrusted {
      axTrusted = true
      axWatchDeadline = nil
      fputs("[\(ts())] approver_trust=true\n", stderr)
      activateAxEngine()
      refreshUI()
      return
    }
    axWatchDeadline = Date().addingTimeInterval(120)
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
      NSWorkspace.shared.open(url)
    }
    refreshUI()
  }

  @objc private func togglePrefill() {
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    autoPrefillEnabled.toggle()
    engine?.autoPrefillEnabled = autoPrefillEnabled
    UserDefaults.standard.set(autoPrefillEnabled, forKey: "GSBAutoPrefillEnabled")
    fputs("[\(ts())] [menu] autoPrefill=\(autoPrefillEnabled)\n", stderr)
    refreshUI()
    if autoPrefillEnabled {
      engine?.scanAllNow()
    }
  }

  @objc private func toggleApprove() {
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    autoApproveEnabled.toggle()
    engine?.autoApproveEnabled = autoApproveEnabled
    UserDefaults.standard.set(autoApproveEnabled, forKey: "GSBAutoApproveEnabled")
    fputs("[\(ts())] [menu] autoApprove=\(autoApproveEnabled)\n", stderr)
    refreshUI()
    if autoApproveEnabled {
      engine?.scanAllNow()
    }
  }

  @objc private func toggleRemoteMcp() {
    reloadRemoteState()
    if remoteState != nil {
      runRemoteCli(args: ["remote", "stop"], busyLabel: "远程 MCP（正在停止…）")
    } else if hasSavedFixedRemoteConfig() {
      runRemoteCli(args: ["remote", "--fixed"], busyLabel: "远程 MCP（正在启动固定域名…）")
    } else {
      runRemoteCli(args: ["remote"], busyLabel: "远程 MCP（正在启动隧道…）")
    }
  }

  @objc private func copyRemoteUrl() {
    reloadRemoteState()
    guard let url = remoteState?.mcpUrl else {
      refreshUI()
      return
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(url, forType: .string)
    fputs("[\(ts())] [menu] copied remote MCP URL to clipboard\n", stderr)
  }

  @objc private func rotateRemoteUrl() {
    runRemoteCli(args: ["remote", "rotate"], busyLabel: "远程 MCP（正在轮换链接…）")
  }

  @objc private func openRemoteLog() {
    let logPath = logDirURL().appendingPathComponent("remote.log").path
    if !FileManager.default.fileExists(atPath: logPath) {
      FileManager.default.createFile(atPath: logPath, contents: Data())
    }
    NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
  }

  @objc private func scanNow() {
    engine?.scanAllNow()
  }

  @objc private func openLog() {
    let logPath = logDirURL().appendingPathComponent("approver.log").path
    NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
  }

  @objc private func stopAssistant() {
    fputs("[\(ts())] [menu] stopping com.gemini-shell-bridge.approver\n", stderr)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    proc.arguments = ["bootout", "gui/\(getuid())/com.gemini-shell-bridge.approver"]
    try? proc.run()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      NSApp.terminate(nil)
    }
  }
}

func axObserverCallback(
  _ observer: AXObserver,
  _ element: AXUIElement,
  _ notification: CFString,
  _ refcon: UnsafeMutableRawPointer?
) {
  guard let refcon = refcon else { return }
  let engine = Unmanaged<ApproverEngine>.fromOpaque(refcon).takeUnretainedValue()
  var pid: pid_t = 0
  if AXUIElementGetPid(element, &pid) == .success, pid > 0 {
    engine.scheduleScan(pid: pid)
  }
}

func runApproverMode() -> Never {
  let trusted = AXIsProcessTrusted()
  fputs("[\(ts())] approver_trust=\(trusted)\n", stderr)

  let defaults = UserDefaults.standard
  let autoPrefill = defaults.object(forKey: "GSBAutoPrefillEnabled") as? Bool ?? true
  let autoApprove = defaults.object(forKey: "GSBAutoApproveEnabled") as? Bool ?? true
  let prefix = ProcessInfo.processInfo.environment["GSB_AUTO_PREFIX"]
    ?? defaults.string(forKey: "GSBAutoPrefillText")
    ?? "@Gemini Shell Bridge "

  if !trusted {
    fputs(
      "[\(ts())] GeminiShellBridge menubar started in degraded mode (trusted=false; remote MCP ready, click menu bar to grant Accessibility)\n",
      stderr
    )
  }

  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)

  let statusBar = StatusBarController(
    autoApproveEnabled: autoApprove,
    autoPrefillEnabled: autoPrefill,
    prefillText: prefix,
    axTrusted: trusted
  )

  withExtendedLifetime(statusBar) {
    app.run()
  }
  exit(0)
}

// MARK: - Floating Full Disk Access drag-card mode (no Finder needed)

final class DraggableAppWell: NSView, NSDraggingSource {
  private let bundleURL: URL
  private let appIcon: NSImage
  private var mouseDownPoint: NSPoint?
  private var dragStarted = false

  init(frame: NSRect, bundleURL: URL) {
    self.bundleURL = bundleURL
    let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
    icon.size = NSSize(width: 64, height: 64)
    self.appIcon = icon
    super.init(frame: frame)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) not supported")
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let box = bounds.insetBy(dx: 4, dy: 4)
    let path = NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12)
    NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
    path.fill()

    NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
    path.lineWidth = 1.5
    let pattern: [CGFloat] = [6, 4]
    path.setLineDash(pattern, count: pattern.count, phase: 0)
    path.stroke()

    let iconSize: CGFloat = 64
    let iconRect = NSRect(
      x: (bounds.width - iconSize) / 2,
      y: bounds.height - iconSize - 18,
      width: iconSize,
      height: iconSize
    )
    appIcon.draw(in: iconRect)

    let titleStyle = NSMutableParagraphStyle()
    titleStyle.alignment = .center
    let titleAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: titleStyle,
    ]
    let titleStr = bundleURL.lastPathComponent as NSString
    titleStr.draw(
      in: NSRect(x: 12, y: 34, width: bounds.width - 24, height: 20),
      withAttributes: titleAttrs
    )

    let subAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
      .foregroundColor: NSColor.secondaryLabelColor,
      .paragraphStyle: titleStyle,
    ]
    let subStr = "按住图标，直接拖进右侧「完全磁盘访问权限」列表" as NSString
    subStr.draw(
      in: NSRect(x: 12, y: 12, width: bounds.width - 24, height: 18),
      withAttributes: subAttrs
    )
  }

  override func mouseDown(with event: NSEvent) {
    mouseDownPoint = convert(event.locationInWindow, from: nil)
    dragStarted = false
  }

  override func mouseDragged(with event: NSEvent) {
    guard !dragStarted else { return }
    let pt = convert(event.locationInWindow, from: nil)
    if let down = mouseDownPoint, hypot(pt.x - down.x, pt.y - down.y) < 3 {
      return
    }
    dragStarted = true
    let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
    let dragRect = NSRect(x: pt.x - 32, y: pt.y - 32, width: 64, height: 64)
    item.setDraggingFrame(dragRect, contents: appIcon)
    beginDraggingSession(with: [item], event: event, source: self)
  }

  override func mouseUp(with event: NSEvent) {
    mouseDownPoint = nil
    dragStarted = false
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    return [.copy, .link]
  }
}

final class FDAPromptController: NSObject, NSWindowDelegate {
  static let userDismissExitCode: Int32 = 10
  private let fdaURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
  weak var window: NSWindow?

  @objc func openSettings() {
    NSWorkspace.shared.open(fdaURL)
  }

  @objc func skipClicked() {
    window?.orderOut(nil)
    exit(Self.userDismissExitCode)
  }

  func windowWillClose(_ notification: Notification) {
    exit(Self.userDismissExitCode)
  }
}

func runFDAPromptMode(required: Bool) -> Never {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)

  let controller = FDAPromptController()
  controller.openSettings()

  let width: CGFloat = 380
  let height: CGFloat = 232
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: width, height: height),
    styleMask: [.titled, .closable],
    backing: .buffered,
    defer: false
  )
  window.title = "Gemini Shell Bridge — 完全磁盘访问"
  window.level = .floating
  window.isReleasedWhenClosed = false
  window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  window.delegate = controller
  controller.window = window

  if let screen = NSScreen.main?.visibleFrame {
    let x = screen.minX + max(24, (screen.width - width) * 0.18)
    let y = screen.minY + (screen.height - height) * 0.62
    window.setFrameOrigin(NSPoint(x: x, y: y))
  } else {
    window.center()
  }

  let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

  let well = DraggableAppWell(
    frame: NSRect(x: 18, y: 66, width: width - 36, height: 146),
    bundleURL: Bundle.main.bundleURL
  )
  content.addSubview(well)

  let hint = NSTextField(labelWithString: "授权生效后本窗口会自动关闭")
  hint.font = NSFont.systemFont(ofSize: 11)
  hint.textColor = .tertiaryLabelColor
  hint.frame = NSRect(x: 20, y: 24, width: 170, height: 16)
  content.addSubview(hint)

  let openBtn = NSButton(title: "打开设置", target: controller, action: #selector(FDAPromptController.openSettings))
  openBtn.bezelStyle = .rounded
  openBtn.frame = NSRect(x: width - 178, y: 16, width: 84, height: 30)
  content.addSubview(openBtn)

  let dismissTitle = required ? "取消" : "跳过"
  let skipBtn = NSButton(title: dismissTitle, target: controller, action: #selector(FDAPromptController.skipClicked))
  skipBtn.bezelStyle = .rounded
  skipBtn.keyEquivalent = "\u{1b}"
  skipBtn.frame = NSRect(x: width - 88, y: 16, width: 70, height: 30)
  content.addSubview(skipBtn)

  window.contentView = content
  window.makeKeyAndOrderFront(nil)
  app.activate(ignoringOtherApps: true)

  withExtendedLifetime((window, controller)) {
    app.run()
  }
  exit(0)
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
case "fda-prompt":
  runFDAPromptMode(required: args.contains("--required"))
case "approver":
  runApproverMode()
case nil:
  // Never silently start approver on bare app launch (e.g. macOS "Quit & Reopen" after TCC change or Finder launch).
  exit(0)
default:
  fputs("usage: GeminiShellBridge [helper <script.py> | approver | prompt | fda-prompt [--required] | --check]\n", stderr)
  exit(2)
}
