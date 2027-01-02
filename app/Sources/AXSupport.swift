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

enum GeminiAppState: Equatable {
  case running(pid: pid_t)
  case noWindow(pid: pid_t)
  case notRunning
  case notInstalled

  var isReady: Bool {
    if case .running = self { return true }
    return false
  }

  var pid: pid_t? {
    switch self {
    case .running(let p), .noWindow(let p): return p
    case .notRunning, .notInstalled: return nil
    }
  }

  var statusLabel: String {
    switch self {
    case .running: return L10n.t("ax.state.running")
    case .noWindow: return L10n.t("ax.state.no_window")
    case .notRunning: return L10n.t("ax.state.not_running")
    case .notInstalled: return L10n.t("ax.state.not_installed")
    }
  }

  var actionTitle: String? {
    switch self {
    case .running, .notInstalled: return nil
    case .noWindow: return L10n.t("ax.action.open_window")
    case .notRunning: return L10n.t("ax.action.open_gemini")
    }
  }

  var blockingMessage: String? {
    switch self {
    case .running: return nil
    case .noWindow: return L10n.t("ax.block.no_window")
    case .notRunning: return L10n.t("ax.block.not_running")
    case .notInstalled: return L10n.t("ax.block.not_installed")
    }
  }
}

enum SavedGeminiView: Equatable {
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

struct VisibleSidebarConversation {
  let id: String
  let rawLabel: String
  let isPinned: Bool
  let isSelected: Bool
}

struct SidebarAttentionSnapshot {
  let visibleIds: Set<String>
  let visibleItems: [VisibleSidebarConversation]
  let attentionItems: [AttentionConversationItem]
  let attentionIds: Set<String>
  let selectedId: String?
  let allVisiblePinned: Bool
}

/// Cross-process + in-process FIFO UI automation lock so CLI `gsb agent`, `sync-remote-mcp`,
/// menubar remote sync, remote discovery, SessionManager, and ApproverEngine
/// queue cleanly in order and never fight over Gemini's UI.
final class UiAutomationLock {
  static let shared = UiAutomationLock()

  private let lock = NSLock()
  private let lockFilePath: String
  private let queueDirPath: String
  private var localHolders = 0
  private var heldFd: Int32 = -1
  private var ticketSeq: UInt64 = 0
  private var _onLocalLockChange: ((Bool, String) -> Void)?

  var onLocalLockChange: ((Bool, String) -> Void)? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _onLocalLockChange
    }
    set {
      lock.lock()
      _onLocalLockChange = newValue
      lock.unlock()
    }
  }

  /// Zero-syscall in-memory check for local process lock ownership.
  var isLocallyHeld: Bool {
    lock.lock()
    defer { lock.unlock() }
    return localHolders > 0
  }

  private init() {
    let dir: String
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dir = custom
    } else {
      dir = NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
    }
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    self.lockFilePath = dir + "/ui-automation.lock"
    self.queueDirPath = dir + "/ui-automation-queue"
    try? FileManager.default.createDirectory(
      atPath: self.queueDirPath,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.queueDirPath)
  }

  private func nextTicketName() -> String {
    lock.lock()
    ticketSeq &+= 1
    let seq = ticketSeq
    lock.unlock()
    let nowNs = clock_gettime_nsec_np(CLOCK_REALTIME)
    return String(format: "%019llu-%06d-%06llu.ticket", nowNs, getpid(), seq)
  }

  private func isTicketAlive(_ filename: String, nowNs: UInt64) -> Bool {
    guard filename.hasSuffix(".ticket") else { return false }
    let base = String(filename.dropLast(".ticket".count))
    let parts = base.split(separator: "-")
    guard parts.count >= 2,
          let tsVal = UInt64(parts[0]),
          let pidVal = Int32(parts[1]) else {
      return false
    }
    // Support both nanosecond (19-digit) and legacy millisecond (13-digit) ticket timestamps.
    let tsNs = tsVal > 1_000_000_000_000_000 ? tsVal : tsVal &* 1_000_000
    // Prune stale tickets older than 180s or belonging to dead processes so crashes never deadlock the queue.
    if nowNs > tsNs && (nowNs - tsNs) > 180_000_000_000 {
      return false
    }
    if pidVal > 1 && kill(pidVal, 0) != 0 && errno == ESRCH {
      return false
    }
    return true
  }

  private func liveQueueTickets() -> [String] {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: queueDirPath), !entries.isEmpty else {
      return []
    }
    let nowNs = clock_gettime_nsec_np(CLOCK_REALTIME)
    var alive: [String] = []
    for name in entries where name.hasSuffix(".ticket") {
      if isTicketAlive(name, nowNs: nowNs) {
        alive.append(name)
      } else {
        try? fm.removeItem(atPath: queueDirPath + "/" + name)
      }
    }
    alive.sort()
    return alive
  }

  /// Non-blocking check for whether another foreground/agent operation is currently queued waiting for the lock.
  func hasOtherWaiters() -> Bool {
    !liveQueueTickets().isEmpty
  }

  /// Acquire exclusive cross-process UI automation ownership in FIFO order (waits up to `timeout` seconds).
  /// Pass `enqueue: false` for low-priority opportunistic polls (`bg_sweep`) that should yield to queued tasks.
  func acquire(timeout: TimeInterval = 5.0, reason: String = "", enqueue: Bool = true) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var myTicketName: String? = nil
    var myTicketPath: String? = nil

    if enqueue {
      let name = nextTicketName()
      let path = queueDirPath + "/" + name
      let payload = "\(getpid()) \(reason)\n"
      if FileManager.default.createFile(atPath: path, contents: Data(payload.utf8), attributes: [.posixPermissions: 0o600]) {
        myTicketName = name
        myTicketPath = path
      }
    }

    defer {
      if let path = myTicketPath {
        try? FileManager.default.removeItem(atPath: path)
      }
    }

    var queuedLogged = false
    while true {
      let tickets = liveQueueTickets()
      let myTurn: Bool
      if let mine = myTicketName {
        myTurn = tickets.isEmpty || tickets.first == mine
      } else {
        // Non-enqueued opportunistic callers only proceed when no queued waiter is ahead of them.
        myTurn = tickets.isEmpty
      }

      if myTurn {
        lock.lock()
        if localHolders == 0 {
          let fd = open(lockFilePath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
          if fd >= 0 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
              heldFd = fd
              localHolders = 1
              let cb = _onLocalLockChange
              lock.unlock()
              if let path = myTicketPath {
                try? FileManager.default.removeItem(atPath: path)
                myTicketPath = nil
              }
              cb?(true, reason)
              let payload = reason.isEmpty ? "active" : "active:\(reason)"
              DistributedNotificationCenter.default().postNotificationName(
                GSBTakeoverStateNotification,
                object: payload,
                userInfo: nil,
                deliverImmediately: true
              )
              return true
            }
            close(fd)
          }
        }
        lock.unlock()
      }

      if enqueue && !queuedLogged {
        queuedLogged = true
        fputs("[\(ts())] [ui-lock] queued reason=\(reason) waiters=\(tickets.count)\n", stderr)
      }
      if Date() >= deadline { return false }
      usleep(25_000)
    }
  }

  func release() {
    lock.lock()
    guard localHolders > 0 else {
      lock.unlock()
      return
    }
    localHolders -= 1
    var released = false
    if localHolders == 0 && heldFd >= 0 {
      _ = flock(heldFd, LOCK_UN)
      close(heldFd)
      heldFd = -1
      released = true
    }
    let cb = released ? _onLocalLockChange : nil
    lock.unlock()
    cb?(false, "")
    if released {
      DistributedNotificationCenter.default().postNotificationName(
        GSBTakeoverStateNotification,
        object: "idle",
        userInfo: nil,
        deliverImmediately: true
      )
    }
  }

  /// Non-blocking check used by ApproverEngine to yield whenever another
  /// thread or external CLI process (`gsb agent`, `sync-remote-mcp`) currently owns Gemini UI automation.
  func isBusy() -> Bool {
    lock.lock()
    if localHolders > 0 {
      lock.unlock()
      return true
    }
    lock.unlock()

    let fd = open(lockFilePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 { return false }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
      _ = flock(fd, LOCK_UN)
      return false
    }
    return errno == EWOULDBLOCK || errno == EAGAIN
  }
}

enum AXSupport {
  static func geminiAppURL() -> URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.GeminiMacOS")
  }

  private static func hasAnyNormalWindow(pid: pid_t) -> Bool {
    if let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
      for info in list {
        guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid else {
          continue
        }
        guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
        if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
           let rect = CGRect(dictionaryRepresentation: boundsDict),
           rect.width >= 200, rect.height >= 160 {
          return true
        }
      }
    }
    if AXIsProcessTrusted() {
      return !axWindows(pid: pid).isEmpty
    }
    return false
  }

  /// Unified Gemini Mac App readiness check used by StatusBarController, PreferencesPanel, and RemoteMcpSyncer.
  static func checkGeminiAppState() -> GeminiAppState {
    if let pid = findGeminiPIDs().first {
      return hasAnyNormalWindow(pid: pid) ? .running(pid: pid) : .noWindow(pid: pid)
    }
    return geminiAppURL() != nil ? .notRunning : .notInstalled
  }

  /// Launch Gemini Mac App or reopen its main window if running without any open windows.
  static func launchOrOpenGeminiApp(completion: ((Bool) -> Void)? = nil) {
    guard let url = geminiAppURL() else {
      DispatchQueue.main.async { completion?(false) }
      return
    }
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = true
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, err in
      DispatchQueue.main.async {
        completion?(app != nil && err == nil)
      }
    }
  }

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

  @_silgen_name("_AXUIElementGetWindow")
  private static func axElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

  /// Returns the stable WindowServer CGWindowID for an AX window when available.
  static func axWindowID(_ window: AXUIElement) -> CGWindowID? {
    var wid: CGWindowID = 0
    guard axElementGetWindow(window, &wid) == .success, wid != 0 else {
      return nil
    }
    return wid
  }

  @discardableResult
  static func press(_ el: AXUIElement) -> Bool {
    AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
  }

  private static let roleIdAttrKeys: CFArray = [
    kAXRoleAttribute as CFString,
    "AXIdentifier" as CFString
  ] as CFArray

  /// Fetch Role + Identifier in a single Mach IPC round-trip WITHOUT touching kAXChildrenAttribute.
  /// Pruning MUST happen before calling `axChildren` so SwiftUI virtualized containers (e.g. AXOutline)
  /// never materialize offscreen rows.
  static func axRoleAndId(_ el: AXUIElement) -> (role: String, id: String) {
    var valuesRef: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, roleIdAttrKeys, [], &valuesRef)
    guard err == .success, let arr = valuesRef as? [Any], arr.count == 2 else {
      return (axRole(el), axId(el))
    }
    let role = (arr[0] as? String) ?? ""
    let id = (arr[1] as? String) ?? ""
    return (role, id)
  }

  /// Breadth-first AX traversal using batched multi-attribute IPC.
  /// Prunes `AXOutline` and leaf roles BEFORE fetching children so SwiftUI never materializes offscreen rows.
  static func walk(
    root: AXUIElement,
    maxNodes: Int = 1200,
    pruneOutline: Bool = true,
    pruneToolbar: Bool = false,
    visit: (AXUIElement) -> Bool
  ) {
    walkWithInfo(root: root, maxNodes: maxNodes, pruneOutline: pruneOutline, pruneToolbar: pruneToolbar) { el, _, _ in
      visit(el)
    }
  }

  /// Batched BFS exposing pre-fetched `(element, role, id)` so predicates incur zero extra IPC.
  static func walkWithInfo(
    root: AXUIElement,
    maxNodes: Int = 1200,
    pruneOutline: Bool = true,
    pruneToolbar: Bool = false,
    pruneCells: Bool = false,
    visit: (AXUIElement, String, String) -> Bool
  ) {
    var queue: [AXUIElement] = [root]
    var head = 0
    while head < queue.count && head < maxNodes {
      let cur = queue[head]
      head += 1
      let (role, id) = axRoleAndId(cur)
      if !visit(cur, role, id) { return }
      if role == "AXMenuBar" || role == "AXScrollBar" || role == "AXSplitter" { continue }
      if role == "AXStaticText" || role == "AXImage" || role == "AXButton" || role == "AXTextField" || role == "AXCheckBox" { continue }
      if pruneOutline && role == "AXOutline" { continue }
      if pruneToolbar && role == "AXToolbar" { continue }
      if pruneCells && (role == "AXCell" || role == "AXWebArea") { continue }
      let kids = axChildren(cur)
      if !kids.isEmpty {
        queue.append(contentsOf: kids)
      }
    }
  }

  static func findFirst(
    in root: AXUIElement,
    maxNodes: Int = 1200,
    pruneOutline: Bool = true,
    pruneToolbar: Bool = false,
    matching predicate: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    var found: AXUIElement?
    walk(root: root, maxNodes: maxNodes, pruneOutline: pruneOutline, pruneToolbar: pruneToolbar) { el in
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
    pruneOutline: Bool = true,
    pruneToolbar: Bool = false,
    matching predicate: (AXUIElement) -> Bool
  ) -> [AXUIElement] {
    var results: [AXUIElement] = []
    walk(root: root, maxNodes: maxNodes, pruneOutline: pruneOutline, pruneToolbar: pruneToolbar) { el in
      if predicate(el) { results.append(el) }
      return true
    }
    return results
  }

  static func findById(
    _ targetId: String,
    in root: AXUIElement,
    maxNodes: Int = 1200,
    pruneOutline: Bool = true,
    pruneToolbar: Bool = false,
    pruneCells: Bool = false
  ) -> AXUIElement? {
    var found: AXUIElement?
    walkWithInfo(root: root, maxNodes: maxNodes, pruneOutline: pruneOutline, pruneToolbar: pruneToolbar, pruneCells: pruneCells) { el, _, id in
      if id == targetId {
        found = el
        return false
      }
      return true
    }
    return found
  }

  /// Single-pass lookup matching any identifier in `targetIds` without scanning the window multiple times.
  static func findAnyById(
    _ targetIds: Set<String>,
    in root: AXUIElement,
    maxNodes: Int = 600,
    pruneOutline: Bool = true,
    pruneToolbar: Bool = true,
    pruneCells: Bool = false
  ) -> (id: String, element: AXUIElement)? {
    var found: (String, AXUIElement)?
    walkWithInfo(root: root, maxNodes: maxNodes, pruneOutline: pruneOutline, pruneToolbar: pruneToolbar, pruneCells: pruneCells) { el, _, id in
      if !id.isEmpty && targetIds.contains(id) {
        found = (id, el)
        return false
      }
      return true
    }
    return found
  }

  /// Direct AXToolbar-first lookup for `sidebar_toggle` (<2ms; never enters AXSplitGroup or chat scroll area).
  static func findSidebarToggle(in win: AXUIElement) -> AXUIElement? {
    for child in axChildren(win) {
      let (role, id) = axRoleAndId(child)
      if id == "sidebar_toggle" { return child }
      if role == "AXToolbar" {
        if let hit = findById("sidebar_toggle", in: child, maxNodes: 40, pruneOutline: true, pruneToolbar: false) {
          return hit
        }
      }
    }
    return findById("sidebar_toggle", in: win, maxNodes: 60, pruneOutline: true, pruneToolbar: false, pruneCells: true)
  }

  static func waitFor<T>(
    timeout: TimeInterval,
    pollMs: UInt32 = 120,
    _ probe: () -> T?
  ) -> T? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let v = autoreleasepool(invoking: probe) { return v }
      usleep(pollMs * 1000)
    }
    return autoreleasepool(invoking: probe)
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

  /// Pure-AX vertical scroll by setting `kAXValueAttribute` (0.0 = top, 1.0 = bottom) on vertical AXScrollBars.
  /// When `excludeSidebar` is true, skips any scrollbar whose parent AXScrollArea owns an AXOutline (the sidebar).
  /// Returns true if at least one vertical scrollbar accepted the value without activating the window.
  @discardableResult
  static func setVerticalScrollBarValue(
    in root: AXUIElement,
    value: Double,
    maxNodes: Int = 260,
    excludeSidebar: Bool = true
  ) -> Bool {
    var changed = false
    walkWithInfo(root: root, maxNodes: maxNodes, pruneOutline: true, pruneToolbar: true) { el, role, _ in
      if role == "AXScrollBar" {
        let orientation = attr(el, kAXOrientationAttribute as String)
        if orientation != "AXHorizontalOrientation" {
          if excludeSidebar, let parent = parentOf(el) {
            let isSidebarScrollArea = axChildren(parent).contains { axRole($0) == "AXOutline" }
            if isSidebarScrollArea { return true }
          }
          if AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, NSNumber(value: value)) == .success {
            changed = true
          }
        }
      }
      return true
    }
    return changed
  }

  /// Capture the topmost normal desktop app window (e.g. Chrome) excluding our own panel and Gemini.
  /// Used to restore Stage Manager's active stage cleanly if a foreground fallback had to activate Gemini.
  static func captureUnderlyingNormalApp(excluding pids: Set<pid_t>) -> NSRunningApplication? {
    guard let list = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]] else {
      return nil
    }
    for info in list {
      guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32,
            !pids.contains(ownerPid) else {
        continue
      }
      guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
      if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
      if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
         let rect = CGRect(dictionaryRepresentation: boundsDict),
         rect.width >= 200, rect.height >= 160 {
        if let app = NSRunningApplication(processIdentifier: ownerPid),
           !app.isTerminated,
           app.activationPolicy == .regular {
          return app
        }
      }
    }
    return nil
  }

  /// If a foreground fallback activated Gemini, restore the underlying normal app (Stage Manager stage)
  /// first and then the previous frontmost app (e.g. our GSB preferences panel).
  static func restorePreviousFrontApp(
    geminiPid: pid_t,
    previousFrontApp: NSRunningApplication?,
    underlyingApp: NSRunningApplication?
  ) {
    let curFrontPid = runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    guard curFrontPid == geminiPid else { return }
    if let under = underlyingApp,
       under.processIdentifier != geminiPid,
       under.processIdentifier != previousFrontApp?.processIdentifier,
       !under.isTerminated {
      runOnMainSync { _ = under.activate() }
      usleep(60_000)
    }
    if let prev = previousFrontApp, prev.processIdentifier != geminiPid, !prev.isTerminated {
      runOnMainSync { _ = prev.activate() }
    }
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

  private static func hasVisibleOnScreenMainWindow(pid: pid_t) -> Bool {
    guard let list = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]] else {
      return false
    }
    for info in list {
      guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid else {
        continue
      }
      guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
      if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
      if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
         let rect = CGRect(dictionaryRepresentation: boundsDict),
         rect.width >= 360, rect.height >= 280 {
        return true
      }
    }
    return false
  }

  static func bringAppToFront(
    pid: pid_t,
    window: AXUIElement?,
    app: NSRunningApplication,
    requireKeyboardFocus: Bool = false
  ) {
    let alreadyVisible = hasVisibleOnScreenMainWindow(pid: pid)
    // Under macOS 14+ Stage Manager with multiple displays, calling `app.activate()`,
    // setting `kAXFrontmostAttribute`, OR even `kAXRaiseAction` on a window sitting on a
    // secondary display causes WindowManager to animate/pull that window onto the primary
    // display's active Stage. When the window is already visible on-screen and we only need
    // AX actions or pointer scroll events (not keyboard input), do not touch window focus at all.
    if alreadyVisible && !requireKeyboardFocus {
      return
    }

    let appEl = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    _ = app.activate()
    if let win = window {
      _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
      _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    }
    let deadline = Date().addingTimeInterval(0.45)
    while Date() < deadline {
      let frontPid = runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
      if frontPid == pid { return }
      usleep(45_000)
    }
    if alreadyVisible {
      if let win = window {
        _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
      }
      return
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
    guard let outline = findSidebarOutline(in: win) else {
      return false
    }
    if let fr = axFrame(outline) {
      return fr.width > 40 && fr.height > 40
    }
    return true
  }

  static func findBackButton(in win: AXUIElement) -> AXUIElement? {
    var found: AXUIElement?
    walkWithInfo(root: win, maxNodes: 220, pruneOutline: true, pruneToolbar: true, pruneCells: true) { el, role, id in
      if role == "AXButton" && id.hasPrefix("tab_stop_back_header_") {
        found = el
        return false
      }
      return true
    }
    return found
  }

  static func isOnSkillEditorPage(window: AXUIElement) -> Bool {
    findInChatAreaPruned(in: window, maxNodes: 150, matching: { el in
      axId(el) == "skill_editor.save_button"
    }) != nil
  }

  static func isOnConnectorsOrDetailPage(window: AXUIElement) -> Bool {
    findInChatAreaPruned(in: window, maxNodes: 150, matching: { el in
      let id = axId(el)
      if id == "customize_tab_connectors"
          || id == "customize_tab_skills"
          || id == "customize_connectors_reset_mcp_button"
          || id == "skill_editor.save_button" {
        return true
      }
      if id.hasPrefix("tab_stop_back_header_") && axRole(el) == "AXButton" {
        return true
      }
      return false
    }) != nil
  }

  static func findInVisibleSidebarRows(
    in win: AXUIElement,
    matching predicate: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    guard let outline = findOutlineShallow(in: win) else { return nil }
    for row in axVisibleRows(outline) {
      if let hit = findFirst(in: row, maxNodes: 16, matching: predicate) {
        return hit
      }
    }
    return nil
  }

  static func findNewChatButton(in win: AXUIElement) -> AXUIElement? {
    let newChatLabels = GeminiLexicon.shared.current.sidebarNewChatLabels
    let matchExact: (AXUIElement) -> Bool = { el in
      guard axRole(el) == "AXButton" else { return false }
      return newChatLabels.contains(GeminiLexicon.normalize(axLabel(el)))
    }
    if let exact = findFirst(in: win, maxNodes: 250, matching: matchExact) {
      return exact
    }
    let matchShortcut: (AXUIElement) -> Bool = { el in
      guard axRole(el) == "AXButton" else { return false }
      let label = axLabel(el)
      return label != "Gemini" && axHelp(el).contains("⇧⌘O")
    }
    if let byHelp = findFirst(in: win, maxNodes: 250, matching: matchShortcut) {
      return byHelp
    }
    return findInVisibleSidebarRows(in: win, matching: matchExact)
      ?? findInVisibleSidebarRows(in: win, matching: matchShortcut)
  }

  static func findSidebarCustomizeButton(in win: AXUIElement) -> AXUIElement? {
    let customizeLabels = GeminiLexicon.shared.current.sidebarCustomizeLabels
    return findInVisibleSidebarRows(in: win) { el in
      guard axRole(el) == "AXButton" else { return false }
      return customizeLabels.contains(GeminiLexicon.normalize(axLabel(el)))
    }
  }

  static func findSidebarMoreButton(in win: AXUIElement) -> AXUIElement? {
    let moreLabels = GeminiLexicon.shared.current.sidebarMoreLabels
    return findInVisibleSidebarRows(in: win) { el in
      guard axRole(el) == "AXButton" else { return false }
      if axHelp(el).lowercased().contains("shows more items in the sidebar") { return true }
      return moreLabels.contains(GeminiLexicon.normalize(axLabel(el)))
    }
  }

  static func findSidebarLessButton(in win: AXUIElement) -> AXUIElement? {
    let lessLabels = GeminiLexicon.shared.current.sidebarLessLabels
    return findInVisibleSidebarRows(in: win) { el in
      guard axRole(el) == "AXButton" else { return false }
      let help = axHelp(el).lowercased()
      if help.contains("shows fewer") || help.contains("hide extra") { return true }
      return lessLabels.contains(GeminiLexicon.normalize(axLabel(el)))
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
  static func findSidebarOutline(in win: AXUIElement) -> AXUIElement? {
    findOutlineShallow(in: win)
  }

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

  /// Inspect currently visible sidebar conversation rows without materializing offscreen rows.
  /// Returns all visible conversation IDs, all visible IDs carrying a "needs attention" badge,
  /// the selected conversation ID (if any), and non-selected attention items ready for background sweep.
  static func inspectVisibleSidebarConversations(in window: AXUIElement) -> SidebarAttentionSnapshot {
    guard let outline = findOutlineShallow(in: window) else {
      return SidebarAttentionSnapshot(visibleIds: [], visibleItems: [], attentionItems: [], attentionIds: [], selectedId: nil, allVisiblePinned: false)
    }
    let visibleRows = axVisibleRows(outline)
    var visibleIds = Set<String>()
    var visibleItems: [VisibleSidebarConversation] = []
    var pinnedIds = Set<String>()
    var attentionIds = Set<String>()
    var attentionItems: [AttentionConversationItem] = []
    var selectedId: String? = nil

    for row in visibleRows {
      guard let btn = findFirst(in: row, maxNodes: 16, matching: { el in
        axRole(el) == "AXButton" && axId(el).hasPrefix("sidebar.conversation.")
      }) else {
        continue
      }
      let id = axId(btn)
      let isNewInPass = visibleIds.insert(id).inserted
      let selected = isConversationRowSelected(btn)
      if selected {
        selectedId = id
      }
      let label = axLabel(btn)
      let isPinned = SessionManager.rowHasPinCue(row: row, button: btn, rawLabel: label)
      if isPinned {
        pinnedIds.insert(id)
      }
      if isNewInPass {
        visibleItems.append(VisibleSidebarConversation(id: id, rawLabel: label, isPinned: isPinned, isSelected: selected))
      }
      if isNeedsAttentionSidebarLabel(label) {
        attentionIds.insert(id)
        if !selected {
          attentionItems.append(AttentionConversationItem(id: id, label: label, button: btn))
        }
      }
    }
    let pinnedCount = pinnedIds.count
    let mostlyPinned = !visibleIds.isEmpty && (
      pinnedCount == visibleIds.count || (pinnedCount >= 4 && pinnedCount >= visibleIds.count - 2)
    )
    return SidebarAttentionSnapshot(
      visibleIds: visibleIds,
      visibleItems: visibleItems,
      attentionItems: attentionItems,
      attentionIds: attentionIds,
      selectedId: selectedId,
      allVisiblePinned: mostlyPinned
    )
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
      let lex = GeminiLexicon.shared.current
      if winTitle.hasPrefix("Gemini - ") {
        let suffix = String(winTitle.dropFirst("Gemini - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        let normSuffix = GeminiLexicon.normalize(suffix)
        if !suffix.isEmpty
            && !lex.sidebarNewChatLabels.contains(normSuffix)
            && !lex.sidebarCustomizeLabels.contains(normSuffix) {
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
    if isNewChatWindowTitle(winTitle)
        || findInChatAreaPruned(in: window, maxNodes: 160, matching: { el in
          let id = axId(el)
          return id == "chat-input-mode-ask" || id == "chat-input-mode-assign"
        }) != nil {
      return .newChat
    }
    return .unknown
  }

  /// Returns true when a Gemini window title represents a blank / new chat view.
  static func isNewChatWindowTitle(_ winTitle: String) -> Bool {
    if winTitle == "Gemini" { return true }
    guard winTitle.hasPrefix("Gemini - ") else { return false }
    let suffix = GeminiLexicon.normalize(String(winTitle.dropFirst("Gemini - ".count)))
    return GeminiLexicon.shared.current.sidebarNewChatLabels.contains(suffix)
  }

  static func captureCurrentView(window: AXUIElement) -> (view: SavedGeminiView, didExpandSidebar: Bool) {
    // Fast path: check currently visible sidebar selection first (~20ms) so we avoid walking
    // into a heavy chat message list just to check whether we're on the Connectors page.
    if let outline = findOutlineShallow(in: window) {
      let visible: Bool
      if let fr = axFrame(outline) { visible = fr.width > 40 && fr.height > 40 } else { visible = true }
      if visible {
        for row in axVisibleRows(outline) {
          if let btn = findFirst(in: row, maxNodes: 16, matching: { el in
            axRole(el) == "AXButton" && axId(el).hasPrefix("sidebar.conversation.")
          }), isConversationRowSelected(btn) {
            return (.conversation(id: axId(btn)), false)
          }
        }
      }
    }
    if isOnConnectorsOrDetailPage(window: window) {
      return (.connectors, false)
    }
    var didExpandSidebar = false
    if !isSidebarVisible(in: window), let toggle = findSidebarToggle(in: window) {
      _ = press(toggle)
      didExpandSidebar = true
      _ = waitFor(timeout: 2.0, pollMs: 60) { isSidebarVisible(in: window) ? true : nil }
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
      if didExpandSidebar, isSidebarVisible(in: window), let toggle = findSidebarToggle(in: window) {
        _ = press(toggle)
      }
      return
    }
    if let backBtn = findBackButton(in: window) {
      _ = press(backBtn)
      _ = waitFor(timeout: 1.8, pollMs: 60) { findBackButton(in: window) == nil ? true : nil }
    }
    if !isSidebarVisible(in: window), let toggle = findSidebarToggle(in: window) {
      _ = press(toggle)
      _ = waitFor(timeout: 1.8, pollMs: 60) { isSidebarVisible(in: window) ? true : nil }
    }
    if didExpandMore, let lessBtn = findSidebarLessButton(in: window) {
      _ = press(lessBtn)
      usleep(80_000)
    }

    let connectorsGone: () -> Bool? = {
      findById("customize_tab_connectors", in: window, maxNodes: 120, pruneOutline: true, pruneToolbar: true, pruneCells: true) == nil ? true : nil
    }
    switch saved {
    case .conversation(let convId):
      var convBtn = findInVisibleSidebarRows(in: window, matching: { axId($0) == convId })
      if convBtn == nil {
        scrollSidebarOutlineToTopSilently(window: window)
        usleep(80_000)
        convBtn = findInVisibleSidebarRows(in: window, matching: { axId($0) == convId })
      }
      if let convBtn {
        _ = press(convBtn)
        // Verify via sidebar selection state (<2ms/poll) instead of walking into the newly loaded heavy chat view.
        _ = waitFor(timeout: 1.2, pollMs: 50) { () -> Bool? in
          if isConversationRowSelected(convBtn) { return true }
          if let fresh = findInVisibleSidebarRows(in: window, matching: { axId($0) == convId }),
             isConversationRowSelected(fresh) {
            return true
          }
          return nil
        }
      }
    case .newChat:
      if let newBtn = findNewChatButton(in: window) {
        _ = press(newBtn)
      }
      let newChatLabels = GeminiLexicon.shared.current.sidebarNewChatLabels
      let newChatReady: () -> Bool? = {
        let t = axTitle(window).trimmingCharacters(in: .whitespacesAndNewlines)
        if t == "Gemini" { return true }
        if t.hasPrefix("Gemini - "), newChatLabels.contains(GeminiLexicon.normalize(String(t.dropFirst("Gemini - ".count)))) { return true }
        return connectorsGone()
      }
      if waitFor(timeout: 1.2, pollMs: 60, newChatReady) == nil {
        var winPid: pid_t = 0
        AXUIElementGetPid(window, &winPid)
        let frontPid = runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        if winPid > 0 && frontPid == winPid {
          sendKeyCombo(keyCode: 31, flags: [.maskCommand, .maskShift])
          _ = waitFor(timeout: 1.5, pollMs: 60, newChatReady)
        }
      }
    case .connectors, .unknown:
      break
    }

    if didExpandSidebar, isSidebarVisible(in: window), let toggle = findSidebarToggle(in: window) {
      _ = press(toggle)
    }
  }

  static func collectVisibleConversationIds(in window: AXUIElement) -> Set<String> {
    guard let outline = findOutlineShallow(in: window) else { return [] }
    var ids = Set<String>()
    for row in axVisibleRows(outline) {
      if let btn = findFirst(in: row, maxNodes: 16, matching: { el in
        axRole(el) == "AXButton" && axId(el).hasPrefix("sidebar.conversation.")
      }) {
        ids.insert(axId(btn))
      }
    }
    return ids
  }

  /// Shallow BFS over chat content that prunes AXOutline / AXMenuBar / AXToolbar BEFORE fetching children.
  static func findInChatAreaPruned(
    in root: AXUIElement,
    maxNodes: Int = 260,
    matching predicate: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    var queue: [AXUIElement] = [root]
    var head = 0
    while head < queue.count && head < maxNodes {
      let cur = queue[head]
      head += 1
      let (role, id) = axRoleAndId(cur)
      if head > 1 {
        if role == "AXOutline"
            || role == "AXMenuBar"
            || role == "AXToolbar"
            || role == "AXScrollBar"
            || role == "AXSplitter"
            || id.hasPrefix("sidebar.") {
          continue
        }
        if predicate(cur) { return cur }
        if role == "AXStaticText" || role == "AXImage" || role == "AXButton" || role == "AXTextField" || role == "AXCheckBox" { continue }
      }
      let kids = axChildren(cur)
      if !kids.isEmpty {
        queue.append(contentsOf: kids)
      }
    }
    return nil
  }

  /// Trigger Gemini's native View -> Reload menu item purely via AX (never steals focus)
  /// so cloud/mobile/web conversations sync immediately into the background Mac App sidebar.
  @discardableResult
  static func triggerMenuReloadInBackground(pid: pid_t) -> Bool {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.8)
    var mbRaw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &mbRaw) == .success,
          let mbObj = mbRaw,
          CFGetTypeID(mbObj) == AXUIElementGetTypeID() else {
      return false
    }
    let lex = GeminiLexicon.shared.current
    let menuBar = unsafeBitCast(mbObj, to: AXUIElement.self)
    for barItem in axChildren(menuBar) {
      let barTitle = axTitle(barItem)
      if barTitle == "Apple" || lex.helpMenuLabels.contains(GeminiLexicon.normalize(barTitle)) { continue }
      for submenu in axChildren(barItem) {
        for mi in axChildren(submenu) {
          let title = GeminiLexicon.normalize(axTitle(mi))
          if lex.reloadMenuLabels.contains(title) {
            guard axEnabled(mi) else { return false }
            let err = AXUIElementPerformAction(mi, kAXPressAction as CFString)
            return err == .success || err.rawValue == -25200 || err.rawValue == -25205
          }
        }
      }
    }
    return false
  }

  /// Pure-AX scroll of the sidebar outline to the top without activating the app or moving the cursor.
  @discardableResult
  static func scrollSidebarOutlineToTopSilently(window: AXUIElement) -> Bool {
    guard let outline = findOutlineShallow(in: window) else { return false }
    var ok = AXUIElementPerformAction(outline, "AXScrollToTop" as CFString) == .success
    if let parent = parentOf(outline), axRole(parent) == "AXScrollArea" {
      if AXUIElementPerformAction(parent, "AXScrollToTop" as CFString) == .success { ok = true }
      if setVerticalScrollBarValue(in: parent, value: 0.0, maxNodes: 24, excludeSidebar: false) { ok = true }
    }
    return ok
  }

  /// Locate the vertical AXScrollBar inside the sidebar's AXScrollArea.
  static func findSidebarVerticalScrollBar(in window: AXUIElement) -> AXUIElement? {
    guard let outline = findOutlineShallow(in: window),
          let parent = parentOf(outline),
          axRole(parent) == "AXScrollArea" else {
      return nil
    }
    var found: AXUIElement?
    walkWithInfo(root: parent, maxNodes: 24, pruneOutline: true, pruneToolbar: true) { el, role, _ in
      if role == "AXScrollBar" {
        let orientation = attr(el, kAXOrientationAttribute as String)
        if orientation != "AXHorizontalOrientation" {
          found = el
          return false
        }
      }
      return true
    }
    return found
  }

  /// Read the current vertical scroll position (0.0 = top, 1.0 = bottom) of the sidebar.
  static func sidebarVerticalScrollValue(in window: AXUIElement) -> Double? {
    guard let bar = findSidebarVerticalScrollBar(in: window) else { return nil }
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(bar, kAXValueAttribute as CFString, &raw) == .success,
          let num = raw as? NSNumber else {
      return nil
    }
    let val = num.doubleValue
    return val.isFinite ? min(max(val, 0.0), 1.0) : nil
  }

  /// Pure-AX scroll of the sidebar vertical scrollbar to `value` (0.0 = top, 1.0 = bottom).
  @discardableResult
  static func setSidebarVerticalScrollValue(_ value: Double, in window: AXUIElement) -> Bool {
    let clamped = min(max(value, 0.0), 1.0)
    guard let bar = findSidebarVerticalScrollBar(in: window) else {
      return clamped <= 0.001 ? scrollSidebarOutlineToTopSilently(window: window) : false
    }
    return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: clamped)) == .success
  }

  /// Return the screen-coordinate frame (Quartz top-left) of the sidebar's scroll viewport.
  static func sidebarScrollAreaFrame(in window: AXUIElement) -> CGRect? {
    guard let outline = findOutlineShallow(in: window) else { return nil }
    if let parent = parentOf(outline), axRole(parent) == "AXScrollArea", let fr = axFrame(parent) {
      return fr
    }
    return axFrame(outline)
  }

  /// Inspect currently visible sidebar rows to find the 0-based index of the first conversation row.
  /// Used to auto-calibrate how many top navigation rows ("发起新对话"..."笔记本") sit above "全部".
  static func firstVisibleConversationRowIndex(in window: AXUIElement) -> (firstConvIdx: Int?, visibleRowCount: Int) {
    guard let outline = findOutlineShallow(in: window) else { return (nil, 0) }
    let rows = axVisibleRows(outline)
    for (idx, row) in rows.enumerated() {
      let hasConv = findFirst(in: row, maxNodes: 16, matching: { el in
        axRole(el) == "AXButton" && axId(el).hasPrefix("sidebar.conversation.")
      }) != nil
      if hasConv {
        return (idx, rows.count)
      }
    }
    return (nil, rows.count)
  }

  /// Estimate visible-to-total height ratio from the sidebar vertical scrollbar's thumb (`AXValueIndicator`).
  static func sidebarScrollBarThumbRatio(in window: AXUIElement) -> Double? {
    guard let bar = findSidebarVerticalScrollBar(in: window),
          let barFrame = axFrame(bar), barFrame.height > 10 else {
      return nil
    }
    for child in axChildren(bar) {
      if axRole(child) == "AXValueIndicator", let thumbFrame = axFrame(child), thumbFrame.height > 0 {
        let ratio = Double(thumbFrame.height / barFrame.height)
        if ratio.isFinite && ratio > 0.01 && ratio < 0.99 {
          return ratio
        }
      }
    }
    return nil
  }

  /// Read total row count reported by the sidebar AXOutline (if available).
  static func sidebarOutlineRowCount(in window: AXUIElement) -> Int? {
    guard let outline = findOutlineShallow(in: window) else { return nil }
    var countRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(outline, "AXRowCount" as CFString, &countRef) == .success,
       let total = countRef as? Int, total >= 0 {
      return total
    }
    return nil
  }

  static func isGenericNewChatTitle(_ title: String) -> Bool {
    var low = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if low.hasPrefix("gemini - ") {
      low = String(low.dropFirst("gemini - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return low.isEmpty || low == "gemini" || low == "new chat" || low == "新对话" || low == "新建对话"
  }

  /// Pure-background restore after millisecond background approval sweep (never steals focus).
  /// Verifies the target conversation actually switched back (tolerating SwiftUI's spurious -25200/-25205 AXPress codes).
  static func restoreActiveViewInBackground(window: AXUIElement, saved: SavedGeminiView) {
    func findVisibleConvBtn(_ convId: String) -> AXUIElement? {
      guard let outline = findOutlineShallow(in: window) else { return nil }
      for row in axVisibleRows(outline) {
        if let btn = findFirst(in: row, maxNodes: 16, matching: { axId($0) == convId }) {
          return btn
        }
      }
      return nil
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
      let newChatLabels = GeminiLexicon.shared.current.sidebarNewChatLabels
      for attempt in 0..<2 {
        if let newBtn = findInChatAreaPruned(in: window, maxNodes: 160, matching: { el in
          guard axRole(el) == "AXButton" else { return false }
          let norm = GeminiLexicon.normalize(axLabel(el))
          if norm == "gemini" { return false }
          return newChatLabels.contains(norm)
        }) {
          _ = AXUIElementPerformAction(newBtn, kAXPressAction as CFString)
        }
        let restored = waitFor(timeout: 0.45, pollMs: 50) { () -> Bool? in
          let t = axTitle(window).trimmingCharacters(in: .whitespacesAndNewlines)
          if t == "Gemini" { return true }
          if t.hasPrefix("Gemini - "), newChatLabels.contains(GeminiLexicon.normalize(String(t.dropFirst("Gemini - ".count)))) { return true }
          if findInChatAreaPruned(in: window, maxNodes: 200, matching: { axId($0) == "chat-input-mode-ask" }) != nil {
            return true
          }
          return nil
        }
        if restored != nil || attempt == 1 { break }
      }
    case .connectors, .unknown:
      break
    }
  }
}
