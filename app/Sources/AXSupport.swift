import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// MARK: - Heartbeat & Shared AX / Window / Gemini Sidebar Utilities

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

enum SavedGeminiView {
  case connectors
  case newChat
  case conversation(id: String)
  case unknown
}

struct AttentionConversationItem {
  let id: String
  let label: String
  let button: AXUIElement
}

enum AXSupport {
  static func axId(_ el: AXUIElement) -> String { attr(el, "AXIdentifier") }
  static func axRole(_ el: AXUIElement) -> String { attr(el, kAXRoleAttribute as String) }
  static func axTitle(_ el: AXUIElement) -> String { attr(el, kAXTitleAttribute as String) }
  static func axDesc(_ el: AXUIElement) -> String { attr(el, kAXDescriptionAttribute as String) }
  static func axValueStr(_ el: AXUIElement) -> String { attr(el, kAXValueAttribute as String) }
  static func axHelp(_ el: AXUIElement) -> String { attr(el, kAXHelpAttribute as String) }

  static func axLabel(_ el: AXUIElement) -> String {
    let t = axTitle(el).trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty { return t }
    return axDesc(el).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func axEnabled(_ el: AXUIElement) -> Bool {
    var val: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &val) == .success,
       let b = val as? Bool {
      return b
    }
    return true
  }

  static func axBool(_ el: AXUIElement, _ key: String) -> Bool {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, key as CFString, &val) == .success else {
      return false
    }
    if let b = val as? Bool { return b }
    if let n = val as? NSNumber { return n.boolValue }
    return false
  }

  static func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    var val: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &val) == .success,
       let arr = val as? [AXUIElement] {
      return arr
    }
    return []
  }

  static func axFrame(_ el: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
          let pVal = posRef, let sVal = sizeRef,
          CFGetTypeID(pVal) == AXValueGetTypeID(),
          CFGetTypeID(sVal) == AXValueGetTypeID() else {
      return nil
    }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz),
          sz.width > 0, sz.height > 0 else {
      return nil
    }
    return CGRect(origin: pt, size: sz)
  }

  static func axWindows(pid: pid_t) -> [AXUIElement] {
    let appEl = AXUIElementCreateApplication(pid)
    var val: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &val) == .success,
       let arr = val as? [AXUIElement] {
      return arr
    }
    return []
  }

  @discardableResult
  static func press(_ el: AXUIElement) -> Bool {
    AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
  }

  static func walk(
    root: AXUIElement,
    maxNodes: Int = 1200,
    visit: (AXUIElement) -> Bool
  ) {
    var queue: [AXUIElement] = [root]
    var head = 0
    while head < queue.count && head < maxNodes {
      let cur = queue[head]
      head += 1
      if !visit(cur) { return }
      if axRole(cur) == "AXMenuBar" { continue }
      let kids = axChildren(cur)
      if !kids.isEmpty {
        queue.append(contentsOf: kids)
      }
    }
  }

  static func findFirst(
    in root: AXUIElement,
    maxNodes: Int = 1200,
    matching predicate: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    var found: AXUIElement?
    walk(root: root, maxNodes: maxNodes) { el in
      if predicate(el) {
        found = el
        return false
      }
      return true
    }
    return found
  }

  static func findAll(
    in root: AXUIElement,
    maxNodes: Int = 1200,
    matching predicate: (AXUIElement) -> Bool
  ) -> [AXUIElement] {
    var results: [AXUIElement] = []
    walk(root: root, maxNodes: maxNodes) { el in
      if predicate(el) { results.append(el) }
      return true
    }
    return results
  }

  static func findById(_ id: String, in root: AXUIElement) -> AXUIElement? {
    findFirst(in: root) { axId($0) == id }
  }

  static func waitFor<T>(
    timeout: TimeInterval,
    pollMs: UInt32 = 120,
    _ probe: () -> T?
  ) -> T? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let v = probe() { return v }
      usleep(pollMs * 1000)
    }
    return probe()
  }

  static func runOnMainSync<T>(_ body: () -> T) -> T {
    if Thread.isMainThread { return body() }
    return DispatchQueue.main.sync(execute: body)
  }

  static func sendKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
    guard let src = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
      return
    }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cghidEventTap)
    usleep(25_000)
    up.post(tap: .cghidEventTap)
  }

  static func clickPoint(_ pt: CGPoint) {
    guard let src = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
          let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) else {
      return
    }
    down.post(tap: .cghidEventTap)
    usleep(25_000)
    up.post(tap: .cghidEventTap)
  }

  static func scrollDownAt(_ pt: CGPoint, notches: Int32 = -12, repeatCount: Int = 3) {
    guard let src = CGEventSource(stateID: .hidSystemState) else { return }
    if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
      move.post(tap: .cghidEventTap)
      usleep(20_000)
    }
    for _ in 0..<repeatCount {
      if let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: notches, wheel2: 0, wheel3: 0) {
        ev.location = pt
        ev.post(tap: .cghidEventTap)
      }
      usleep(80_000)
    }
  }

  static func bringAppToFront(pid: pid_t, window: AXUIElement?, app: NSRunningApplication) {
    let appEl = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    _ = app.activate()
    if let win = window {
      _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    }
    // Under macOS 14+ Stage Manager, plain activate() from a background LSUIElement may not switch Stages;
    // wait briefly and nudge via LaunchServices open if still not frontmost.
    let deadline = Date().addingTimeInterval(0.6)
    while Date() < deadline {
      let frontPid = runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
      if frontPid == pid { return }
      usleep(50_000)
    }
    if let url = app.bundleURL {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      proc.arguments = ["-a", url.path]
      proc.standardOutput = FileHandle.nullDevice
      proc.standardError = FileHandle.nullDevice
      try? proc.run()
      proc.waitUntilExit()
      usleep(180_000)
      _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
      if let win = window {
        _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
      }
    }
  }

  // MARK: - Gemini Sidebar & Active View Helpers

  static func isConversationRowSelected(_ btn: AXUIElement) -> Bool {
    if axBool(btn, kAXSelectedAttribute as String)
        || axBool(btn, kAXValueAttribute as String)
        || axValueStr(btn) == "1" {
      return true
    }
    var cur: AXUIElement? = btn
    for _ in 0..<3 {
      guard let parent = cur.flatMap({ parentOf($0) }) else { break }
      let role = axRole(parent)
      if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
        if axBool(parent, kAXSelectedAttribute as String) { return true }
      }
      if role == "AXOutline" || role == "AXScrollArea" { break }
      cur = parent
    }
    return false
  }

  static func isSidebarVisible(in win: AXUIElement) -> Bool {
    guard let outline = findFirst(in: win, maxNodes: 300, matching: { axRole($0) == "AXOutline" }) else {
      return false
    }
    if let fr = axFrame(outline) {
      return fr.width > 40 && fr.height > 40
    }
    return true
  }

  static func findBackButton(in win: AXUIElement) -> AXUIElement? {
    findFirst(in: win) { el in
      axRole(el) == "AXButton" && axId(el).hasPrefix("tab_stop_back_header_")
    }
  }

  static func isOnConnectorsOrDetailPage(window: AXUIElement) -> Bool {
    findById("customize_tab_connectors", in: window) != nil
      || findBackButton(in: window) != nil
      || findById("customize_connectors_reset_mcp_button", in: window) != nil
  }

  static func findNewChatButton(in win: AXUIElement) -> AXUIElement? {
    if let exact = findFirst(in: win, maxNodes: 250, matching: { el in
      guard axRole(el) == "AXButton" else { return false }
      let label = axLabel(el)
      return label == "发起新对话" || label == "New chat" || label == "New Chat"
    }) {
      return exact
    }
    return findFirst(in: win, maxNodes: 250) { el in
      guard axRole(el) == "AXButton" else { return false }
      let label = axLabel(el)
      return label != "Gemini" && axHelp(el).contains("⇧⌘O")
    }
  }

  static func findSidebarCustomizeButton(in win: AXUIElement) -> AXUIElement? {
    guard let outline = findFirst(in: win, maxNodes: 300, matching: { axRole($0) == "AXOutline" }) else {
      return nil
    }
    return findFirst(in: outline, maxNodes: 200) { el in
      guard axRole(el) == "AXButton" else { return false }
      let label = axLabel(el)
      return label == "自定义" || label == "Customize"
    }
  }

  static func findSidebarMoreButton(in win: AXUIElement) -> AXUIElement? {
    guard let outline = findFirst(in: win, maxNodes: 300, matching: { axRole($0) == "AXOutline" }) else {
      return nil
    }
    return findFirst(in: outline, maxNodes: 200) { el in
      guard axRole(el) == "AXButton" else { return false }
      if axHelp(el).lowercased().contains("shows more items in the sidebar") { return true }
      let label = axLabel(el)
      return label == "更多" || label == "More"
    }
  }

  static func findSidebarLessButton(in win: AXUIElement) -> AXUIElement? {
    guard let outline = findFirst(in: win, maxNodes: 300, matching: { axRole($0) == "AXOutline" }) else {
      return nil
    }
    return findFirst(in: outline, maxNodes: 200) { el in
      guard axRole(el) == "AXButton" else { return false }
      let help = axHelp(el).lowercased()
      if help.contains("shows fewer") || help.contains("hide extra") { return true }
      let label = axLabel(el)
      return label == "收起" || label == "更少" || label == "Less" || label == "Show less"
    }
  }

  static func axVisibleRows(_ outline: AXUIElement) -> [AXUIElement] {
    var val: CFTypeRef?
    if AXUIElementCopyAttributeValue(outline, kAXVisibleRowsAttribute as CFString, &val) == .success,
       let rows = val as? [AXUIElement], !rows.isEmpty {
      return rows
    }
    if AXUIElementCopyAttributeValue(outline, kAXVisibleChildrenAttribute as CFString, &val) == .success,
       let kids = val as? [AXUIElement], !kids.isEmpty {
      return kids
    }
    return []
  }

  /// Shallow lookup for the sidebar AXOutline without ever descending into its rows (avoids virtual list churn).
  static func findOutlineShallow(in win: AXUIElement, maxDepth: Int = 6, maxNodes: Int = 80) -> AXUIElement? {
    var queue: [(el: AXUIElement, depth: Int)] = [(win, 0)]
    var head = 0
    while head < queue.count && head < maxNodes {
      let (cur, depth) = queue[head]
      head += 1
      let role = axRole(cur)
      if role == "AXOutline" { return cur }
      if role == "AXMenuBar" || role == "AXToolbar" || depth >= maxDepth { continue }
      for child in axChildren(cur) {
        queue.append((child, depth + 1))
      }
    }
    return nil
  }

  static func findNeedsAttentionBackgroundConversations(
    in window: AXUIElement,
    cooldowns: [String: Date],
    now: Date
  ) -> [AttentionConversationItem] {
    guard let outline = findOutlineShallow(in: window) else {
      return []
    }
    // Only inspect currently visible rows (never query full AXChildren on AXOutline, which forces
    // SwiftUI/AppKit virtualized outline views to re-materialize offscreen rows and jitter visually).
    let visibleRows = axVisibleRows(outline)
    var results: [AttentionConversationItem] = []
    for row in visibleRows {
      guard let btn = findFirst(in: row, maxNodes: 16, matching: { el in
        axRole(el) == "AXButton" && axId(el).hasPrefix("sidebar.conversation.")
      }) else {
        continue
      }
      let id = axId(btn)
      if let until = cooldowns[id], until > now { continue }
      if isConversationRowSelected(btn) { continue }
      let label = axLabel(btn)
      if isNeedsAttentionSidebarLabel(label) {
        results.append(AttentionConversationItem(id: id, label: label, button: btn))
      }
    }
    return results
  }

  static func captureActiveViewWithoutTogglingSidebar(window: AXUIElement) -> SavedGeminiView {
    let winTitle = axTitle(window).trimmingCharacters(in: .whitespacesAndNewlines)
    if let outline = findOutlineShallow(in: window) {
      let visibleRows = axVisibleRows(outline)
      var convButtons: [AXUIElement] = []
      for row in visibleRows {
        if let btn = findFirst(in: row, maxNodes: 16, matching: { el in
          axRole(el) == "AXButton" && axId(el).hasPrefix("sidebar.conversation.")
        }) {
          convButtons.append(btn)
        }
      }
      if let selected = convButtons.first(where: { isConversationRowSelected($0) }) {
        return .conversation(id: axId(selected))
      }
      if winTitle.hasPrefix("Gemini - ") {
        let suffix = String(winTitle.dropFirst("Gemini - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerSuffix = suffix.lowercased()
        if !suffix.isEmpty
            && suffix != "新对话"
            && lowerSuffix != "new chat"
            && suffix != "自定义"
            && lowerSuffix != "customize" {
          if let exact = convButtons.first(where: { axLabel($0) == suffix }) {
            return .conversation(id: axId(exact))
          }
          if let prefixed = convButtons.first(where: {
            let lbl = axLabel($0)
            return lbl.hasPrefix(suffix) || lbl.contains("“\(suffix)”")
          }) {
            return .conversation(id: axId(prefixed))
          }
        }
      }
    }
    let lowerTitle = winTitle.lowercased()
    if winTitle == "Gemini"
        || winTitle == "Gemini - 新对话"
        || lowerTitle == "gemini - new chat"
        || findById("chat-input-mode-ask", in: window) != nil
        || findById("chat-input-mode-assign", in: window) != nil {
      return .newChat
    }
    return .unknown
  }

  static func captureCurrentView(window: AXUIElement) -> (view: SavedGeminiView, didExpandSidebar: Bool) {
    if isOnConnectorsOrDetailPage(window: window) {
      return (.connectors, false)
    }
    var didExpandSidebar = false
    if !isSidebarVisible(in: window), let toggle = findById("sidebar_toggle", in: window) {
      _ = press(toggle)
      didExpandSidebar = true
      _ = waitFor(timeout: 2.0) { isSidebarVisible(in: window) ? true : nil }
    }
    return (captureActiveViewWithoutTogglingSidebar(window: window), didExpandSidebar)
  }

  static func restoreView(
    window: AXUIElement,
    saved: SavedGeminiView,
    didExpandSidebar: Bool,
    didExpandMore: Bool
  ) {
    if case .connectors = saved {
      if didExpandSidebar, isSidebarVisible(in: window), let toggle = findById("sidebar_toggle", in: window) {
        _ = press(toggle)
      }
      return
    }
    if let backBtn = findBackButton(in: window) {
      _ = press(backBtn)
      _ = waitFor(timeout: 2.0) { findBackButton(in: window) == nil ? true : nil }
    }
    if !isSidebarVisible(in: window), let toggle = findById("sidebar_toggle", in: window) {
      _ = press(toggle)
      _ = waitFor(timeout: 2.0) { isSidebarVisible(in: window) ? true : nil }
    }
    if didExpandMore, let lessBtn = findSidebarLessButton(in: window) {
      _ = press(lessBtn)
      usleep(120_000)
    }

    switch saved {
    case .conversation(let convId):
      if let convBtn = findById(convId, in: window) {
        _ = press(convBtn)
        _ = waitFor(timeout: 2.5) { findById("customize_tab_connectors", in: window) == nil ? true : nil }
      }
    case .newChat:
      if let newBtn = findNewChatButton(in: window) {
        _ = press(newBtn)
      }
      if waitFor(timeout: 1.8, { findById("customize_tab_connectors", in: window) == nil ? true : nil }) == nil {
        sendKeyCombo(keyCode: 31, flags: [.maskCommand, .maskShift])
        _ = waitFor(timeout: 2.0) { findById("customize_tab_connectors", in: window) == nil ? true : nil }
      }
    case .connectors, .unknown:
      break
    }

    if didExpandSidebar, isSidebarVisible(in: window), let toggle = findById("sidebar_toggle", in: window) {
      _ = press(toggle)
    }
  }

  /// Pure-background restore after millisecond background approval sweep (never steals focus).
  /// Verifies the target conversation actually switched back (tolerating SwiftUI's spurious -25200/-25205 AXPress codes).
  static func restoreActiveViewInBackground(window: AXUIElement, saved: SavedGeminiView) {
    func findVisibleConvBtn(_ convId: String) -> AXUIElement? {
      if let outline = findOutlineShallow(in: window) {
        for row in axVisibleRows(outline) {
          if let btn = findFirst(in: row, maxNodes: 16, matching: { axId($0) == convId }) {
            return btn
          }
        }
      }
      return findById(convId, in: window)
    }

    switch saved {
    case .conversation(let convId):
      for attempt in 0..<2 {
        if let convBtn = findVisibleConvBtn(convId) {
          _ = AXUIElementPerformAction(convBtn, kAXPressAction as CFString)
        }
        let restored = waitFor(timeout: 0.45, pollMs: 50) { () -> Bool? in
          guard let btn = findVisibleConvBtn(convId) else { return nil }
          return isConversationRowSelected(btn) ? true : nil
        }
        if restored != nil || attempt == 1 { break }
      }
    case .newChat:
      for attempt in 0..<2 {
        if let newBtn = findNewChatButton(in: window) {
          _ = AXUIElementPerformAction(newBtn, kAXPressAction as CFString)
        }
        let restored = waitFor(timeout: 0.45, pollMs: 50) { () -> Bool? in
          let t = axTitle(window).lowercased()
          if t == "gemini - 新对话" || t == "gemini - new chat" || t == "gemini" { return true }
          if findById("chat-input-mode-ask", in: window) != nil { return true }
          return nil
        }
        if restored != nil || attempt == 1 { break }
      }
    case .connectors, .unknown:
      break
    }
  }
}
