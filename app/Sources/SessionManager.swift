import AppKit
import ApplicationServices
import Foundation

// MARK: - Gemini Sidebar Session Management (Pure-AX Scan + Batch Delete)

enum GeminiSessionStatus: String, CaseIterable, Codable {
  case pinned
  case running
  case needsAttention
  case ready
  case idle

  var label: String {
    switch self {
    case .pinned: return L10n.t("sessions.filter.pinned")
    case .running: return L10n.t("sessions.filter.running")
    case .needsAttention: return L10n.t("sessions.filter.attention")
    case .ready: return L10n.t("sessions.filter.ready")
    case .idle: return L10n.t("sessions.filter.idle")
    }
  }
}

struct GeminiSessionItem: Identifiable, Equatable, Codable {
  let id: String              // "sidebar.conversation.c_..."
  let title: String           // Cleaned display title
  let rawLabel: String        // Raw AX label (preserved for tooltip/search)
  let status: GeminiSessionStatus
  let isPinned: Bool
  let isSelected: Bool
  let isGsbSubagent: Bool
  let gsbRole: String?
  let sidebarIndex: Int       // 0 = top of sidebar
  let scrollHint: Double      // Sidebar vertical AXScrollBar value (0.0...1.0)
}

struct SessionCacheSnapshot: Codable {
  let items: [GeminiSessionItem]
  let reachedEnd: Bool
  let lastScrollValue: Double
  let lastFullScanAt: Date?
  let lastUpdatedAt: Date
}

/// Global in-memory + disk-backed session list cache shared by SessionManagerTabView,
/// ApproverEngine (zero-cost incremental visible-row updates), Dynamic Island jumps, and GC.
final class SessionStore {
  static let shared = SessionStore()
  static let didUpdateNotification = Notification.Name("GSBSessionStoreDidUpdate")

  private let lock = NSLock()
  private let ioQueue = DispatchQueue(label: "com.gemini-shell-bridge.session-store.io", qos: .utility)
  private let cachePath: String
  private var items: [GeminiSessionItem] = []
  private var reachedEnd: Bool = true
  private var lastScrollValue: Double = 0.0
  private var lastFullScanAt: Date? = nil
  private var lastUpdatedAt: Date = .distantPast
  private var lastDiskWriteAt: Date = .distantPast
  private var cachedGsbRoles: [String: String] = [:]
  private var lastGsbRolesLoadAt: Date = .distantPast

  private init() {
    let dataDir: String
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dataDir = custom
    } else {
      dataDir = NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
    }
    self.cachePath = dataDir + "/session-cache.json"
    loadFromDiskLocked()
  }

  func snapshot() -> SessionCacheSnapshot {
    lock.lock()
    defer { lock.unlock() }
    return SessionCacheSnapshot(
      items: items,
      reachedEnd: reachedEnd,
      lastScrollValue: lastScrollValue,
      lastFullScanAt: lastFullScanAt,
      lastUpdatedAt: lastUpdatedAt
    )
  }

  func scrollHint(for convId: String) -> Double? {
    lock.lock()
    defer { lock.unlock() }
    return items.first(where: { $0.id == convId })?.scrollHint
  }

  func title(for convId: String) -> String? {
    lock.lock()
    let raw = items.first(where: { $0.id == convId })?.title
      .trimmingCharacters(in: .whitespacesAndNewlines)
    lock.unlock()
    guard let raw = raw, !raw.isEmpty else { return nil }
    let cleaned = SessionManager.cleanDisplayTitle(from: raw)
    return (cleaned.isEmpty || cleaned == L10n.t("sessions.untitled")) ? nil : cleaned
  }

  func cachedConversationIds() -> Set<String> {
    lock.lock()
    defer { lock.unlock() }
    return Set(items.map(\.id))
  }

  func replaceFromFullScan(_ result: SessionScanResult) {
    guard result.ok else { return }
    let now = Date()
    let snap: SessionCacheSnapshot
    lock.lock()
    items = result.items
    reachedEnd = result.reachedEnd
    lastScrollValue = result.lastScrollValue
    lastFullScanAt = now
    lastUpdatedAt = now
    lastDiskWriteAt = now
    snap = SessionCacheSnapshot(
      items: items,
      reachedEnd: reachedEnd,
      lastScrollValue: lastScrollValue,
      lastFullScanAt: lastFullScanAt,
      lastUpdatedAt: lastUpdatedAt
    )
    lock.unlock()
    persistToDisk(snap)
    notifyDidUpdate()
  }

  func mergeVisibleConversations(_ visible: [VisibleSidebarConversation], scrollValue: Double?) {
    guard !visible.isEmpty else { return }
    let now = Date()
    let roles: [String: String]
    lock.lock()
    let needRolesReload = now.timeIntervalSince(lastGsbRolesLoadAt) >= 15.0
    let prevRoles = cachedGsbRoles
    lock.unlock()
    if needRolesReload {
      let fresh = SessionManager.loadGsbTaskRolesByConvId()
      lock.lock()
      cachedGsbRoles = fresh
      lastGsbRolesLoadAt = now
      lock.unlock()
      roles = fresh
    } else {
      roles = prevRoles
    }

    var snapToPersist: SessionCacheSnapshot? = nil
    var changed = false

    lock.lock()
    var indexById: [String: Int] = [:]
    for (idx, it) in items.enumerated() {
      indexById[it.id] = idx
    }
    let selectedVisibleId = visible.first(where: { $0.isSelected })?.id
    if let selId = selectedVisibleId {
      for i in items.indices where items[i].isSelected && items[i].id != selId {
        let old = items[i]
        items[i] = GeminiSessionItem(
          id: old.id, title: old.title, rawLabel: old.rawLabel,
          status: old.status, isPinned: old.isPinned, isSelected: false,
          isGsbSubagent: old.isGsbSubagent, gsbRole: old.gsbRole,
          sidebarIndex: old.sidebarIndex, scrollHint: old.scrollHint
        )
        changed = true
      }
    }

    var newPinned: [GeminiSessionItem] = []
    var newRegular: [GeminiSessionItem] = []
    var pinStateChanged = false
    let hint = scrollValue ?? 0.0
    let knownMcpTokens = SessionManager.knownMcpMentionTokens()

    for v in visible {
      let title = SessionManager.cleanDisplayTitle(from: v.rawLabel, knownMcpTokens: knownMcpTokens)
      let status = SessionManager.classifyStatus(rawLabel: v.rawLabel, isPinned: v.isPinned)
      let roleRaw = roles[v.id]
      let isGsb = roleRaw != nil
      let gsbRole = (roleRaw?.isEmpty == false) ? roleRaw : nil
      if let idx = indexById[v.id] {
        let old = items[idx]
        let updated = GeminiSessionItem(
          id: old.id,
          title: title,
          rawLabel: v.rawLabel,
          status: status,
          isPinned: v.isPinned,
          isSelected: v.isSelected,
          isGsbSubagent: isGsb,
          gsbRole: gsbRole,
          sidebarIndex: old.sidebarIndex,
          scrollHint: scrollValue ?? old.scrollHint
        )
        if updated != old {
          if old.isPinned != updated.isPinned {
            pinStateChanged = true
          }
          items[idx] = updated
          changed = true
        }
      } else {
        let created = GeminiSessionItem(
          id: v.id,
          title: title,
          rawLabel: v.rawLabel,
          status: status,
          isPinned: v.isPinned,
          isSelected: v.isSelected,
          isGsbSubagent: isGsb,
          gsbRole: gsbRole,
          sidebarIndex: 0,
          scrollHint: hint
        )
        if v.isPinned {
          newPinned.append(created)
        } else {
          newRegular.append(created)
        }
        changed = true
      }
    }

    if pinStateChanged {
      items = items.filter(\.isPinned) + items.filter { !$0.isPinned }
    }
    if !newPinned.isEmpty || !newRegular.isEmpty {
      if !newPinned.isEmpty {
        items.insert(contentsOf: newPinned, at: 0)
      }
      if !newRegular.isEmpty {
        let insertAt = items.firstIndex(where: { !$0.isPinned }) ?? items.count
        items.insert(contentsOf: newRegular, at: insertAt)
      }
    }
    if pinStateChanged || !newPinned.isEmpty || !newRegular.isEmpty {
      normalizeIndicesLocked()
    }

    if changed {
      lastUpdatedAt = now
      if now.timeIntervalSince(lastDiskWriteAt) >= 10.0 {
        lastDiskWriteAt = now
        snapToPersist = SessionCacheSnapshot(
          items: items,
          reachedEnd: reachedEnd,
          lastScrollValue: lastScrollValue,
          lastFullScanAt: lastFullScanAt,
          lastUpdatedAt: lastUpdatedAt
        )
      }
    }
    lock.unlock()

    if let snap = snapToPersist {
      persistToDisk(snap)
    }
    if changed {
      notifyDidUpdate()
    }
  }

  func removeSessions(ids: Set<String>) {
    guard !ids.isEmpty else { return }
    let now = Date()
    var snapToPersist: SessionCacheSnapshot? = nil
    lock.lock()
    let before = items.count
    items.removeAll { ids.contains($0.id) }
    let removed = items.count != before
    if removed {
      normalizeIndicesLocked()
      lastUpdatedAt = now
      lastDiskWriteAt = now
      snapToPersist = SessionCacheSnapshot(
        items: items,
        reachedEnd: reachedEnd,
        lastScrollValue: lastScrollValue,
        lastFullScanAt: lastFullScanAt,
        lastUpdatedAt: lastUpdatedAt
      )
    }
    lock.unlock()
    if let snap = snapToPersist {
      persistToDisk(snap)
      notifyDidUpdate()
    }
  }

  private func normalizeIndicesLocked() {
    for i in items.indices where items[i].sidebarIndex != i {
      let old = items[i]
      items[i] = GeminiSessionItem(
        id: old.id, title: old.title, rawLabel: old.rawLabel,
        status: old.status, isPinned: old.isPinned, isSelected: old.isSelected,
        isGsbSubagent: old.isGsbSubagent, gsbRole: old.gsbRole,
        sidebarIndex: i, scrollHint: old.scrollHint
      )
    }
  }

  private func loadFromDiskLocked() {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: cachePath)) else { return }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    guard let snap = try? decoder.decode(SessionCacheSnapshot.self, from: data) else { return }
    items = snap.items
    reachedEnd = snap.reachedEnd
    lastScrollValue = snap.lastScrollValue
    lastFullScanAt = snap.lastFullScanAt
    lastUpdatedAt = snap.lastUpdatedAt
  }

  private func persistToDisk(_ snap: SessionCacheSnapshot) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard let data = try? encoder.encode(snap) else { return }
    let targetPath = cachePath
    ioQueue.async {
      let dir = (targetPath as NSString).deletingLastPathComponent
      try? FileManager.default.createDirectory(
        atPath: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      let tmpPath = "\(dir)/.session-cache.\(getpid()).\(UUID().uuidString).tmp"
      let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { return }
      var writeOk = true
      data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var written = 0
        while written < rawBuf.count {
          let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
          if n <= 0 {
            writeOk = false
            break
          }
          written += n
        }
      }
      _ = Darwin.close(fd)
      if writeOk {
        if Darwin.rename(tmpPath, targetPath) != 0 {
          _ = Darwin.unlink(tmpPath)
        }
      } else {
        _ = Darwin.unlink(tmpPath)
      }
    }
  }

  private func notifyDidUpdate() {
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: SessionStore.didUpdateNotification, object: nil)
    }
  }
}

struct SessionScanResult {
  let ok: Bool
  let items: [GeminiSessionItem]
  let totalRowsHint: Int?
  let reachedEnd: Bool
  let lastScrollValue: Double
  let elapsedMs: Int
  let message: String
}

struct SessionBatchDeleteResult {
  let total: Int
  let deletedIds: Set<String>
  let failedIds: [String]
  let cancelled: Bool
  let message: String
  let refreshedScan: SessionScanResult?
}

enum SessionManager {
  static let defaultMaxItems: Int = 300
  static let defaultMaxDuration: TimeInterval = 12.0

  // MARK: - GSB Task Ledger Lookup (Read-Only)

  static func loadGsbTaskRolesByConvId() -> [String: String] {
    let dataDir: String
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dataDir = custom
    } else {
      dataDir = NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
    }
    let tasksPath = dataDir + "/agent-tasks.json"
    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          let tasks = root["tasks"] as? [String: [String: Any]] else {
      return [:]
    }
    var map: [String: String] = [:]
    for (_, entry) in tasks {
      guard let convId = entry["conv_id"] as? String,
            convId.hasPrefix("sidebar.conversation.") else {
        continue
      }
      let role = (entry["role"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if map[convId] == nil || !role.isEmpty {
        map[convId] = role
      }
    }
    return map
  }

  // MARK: - Row Parsing Helpers

  private static func detectSectionHeaderState(in row: AXUIElement) -> Bool? {
    var result: Bool? = nil
    AXSupport.walk(root: row, maxNodes: 16, pruneOutline: false, pruneToolbar: true) { el in
      let role = AXSupport.axRole(el)
      guard role == (kAXStaticTextRole as String) || role == (kAXButtonRole as String) else {
        return true
      }
      let txt = (AXSupport.axValueStr(el).isEmpty ? AXSupport.axLabel(el) : AXSupport.axValueStr(el))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !txt.isEmpty && txt.count <= 24 else { return true }
      let low = txt.lowercased()
      if txt == "置顶" || txt == "已置顶" || low == "pinned" || low == "pinned chats" {
        result = true
        return false
      }
      if txt == "最近" || txt == "历史" || txt == "对话" || txt == "近期对话"
          || low == "recent" || low == "recents" || low == "chats" || low == "history" {
        result = false
        return false
      }
      return true
    }
    return result
  }

  static func rowHasPinCue(row: AXUIElement, button: AXUIElement, rawLabel: String) -> Bool {
    let lowerLabel = rawLabel.lowercased()
    if rawLabel.contains("置顶") || rawLabel.contains("已固定") || rawLabel.contains("取消固定") || lowerLabel.contains("pinned") {
      return true
    }
    let help = AXSupport.axHelp(button).lowercased()
    if help.contains("置顶") || help.contains("已固定") || help.contains("取消固定") || help.contains("pinned") || help.contains("unpin") {
      return true
    }
    var found = false
    AXSupport.walk(root: row, maxNodes: 20, pruneOutline: false, pruneToolbar: true) { el in
      if CFEqual(el, button) { return true }
      let role = AXSupport.axRole(el)
      // Only inspect pin icon images and secondary action buttons (never conversation title static text).
      if role == (kAXImageRole as String) || role == (kAXButtonRole as String) {
        let id = AXSupport.axId(el).lowercased()
        let desc = AXSupport.axDesc(el).lowercased()
        let title = AXSupport.axTitle(el).lowercased()
        let helpStr = AXSupport.axHelp(el).lowercased()
        if id.contains("pin")
            || desc.contains("pin") || desc.contains("置顶") || desc.contains("已固定") || desc.contains("取消固定") || (role == (kAXImageRole as String) && desc.contains("固定"))
            || title.contains("置顶") || title.contains("已固定") || title.contains("取消固定")
            || helpStr.contains("pin") || helpStr.contains("置顶") || helpStr.contains("固定") {
          found = true
          return false
        }
      }
      return true
    }
    return found
  }

  static func knownMcpMentionTokens() -> [String] {
    let snap = McpPreregisterStore.shared.snapshot()
    var knownNames = Set<String>(["Gemini Shell Bridge", "Gemini Shell Bridge Remote", "gemini-shell-bridge", "gsb"])
    for entry in snap.mcps {
      let clean = McpPreregisterStore.cleanMcpName(entry.name)
      if !clean.isEmpty { knownNames.insert(clean) }
    }
    for name in snap.discoveredRemoteMcps {
      let clean = McpPreregisterStore.cleanMcpName(name)
      if !clean.isEmpty { knownNames.insert(clean) }
    }
    return knownNames
      .map { "@" + $0 }
      .sorted { $0.count > $1.count }
  }

  static func cleanDisplayTitle(from rawLabel: String, knownMcpTokens: [String]? = nil) -> String {
    // Collapse newlines, tabs, and repeated whitespace into a single space so titles never wrap across lines.
    var text = rawLabel
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    guard !text.isEmpty else { return L10n.t("sessions.untitled") }

    // Strip common trailing status annotations Gemini appends to AX sidebar accessibility labels.
    let suffixes = [
      "，需要注意", ", 需要注意", " · 需要注意", " 需要注意",
      "，需要批准", ", 需要批准", " · 需要批准", " 需要批准",
      "，等待批准", ", 等待批准", " · 等待批准", " 等待批准",
      "，进行中", ", 进行中", " · 进行中", " 进行中",
      "，准备就绪", ", 准备就绪", " · 准备就绪", " 准备就绪",
      "，已固定", ", 已固定", " · 已固定", " 已固定",
      "，已置顶", ", 已置顶", " · 已置顶", " 已置顶",
      "，置顶", ", 置顶", " · 置顶", " 置顶",
      ", needs attention", " · needs attention", " - needs attention",
      ", needs approval", " · needs approval",
      ", waiting for approval", " · waiting for approval",
      ", action required", " · action required",
      ", in progress", " · in progress", " - in progress",
      ", working", " · working",
      ", generating", " · generating",
      ", ready", " · ready", " - ready",
      ", pinned", " · pinned",
    ]
    let prefixes = [
      "已固定，", "已固定,", "已固定：", "已固定:", "已固定 ·", "已固定 ",
      "已置顶，", "已置顶,", "已置顶：", "已置顶:", "已置顶 ·", "已置顶 ",
      "pinned,", "pinned:", "pinned ·",
    ]
    var changed = true
    while changed {
      changed = false
      let lower = text.lowercased()
      for suffix in suffixes {
        if lower.hasSuffix(suffix.lowercased()) {
          text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
          changed = true
          break
        }
      }
      if changed { continue }
      for prefix in prefixes {
        if lower.hasPrefix(prefix.lowercased()) {
          let rest = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
          if !rest.isEmpty {
            text = rest
            changed = true
            break
          }
        }
      }
    }
    // Strip wrapping Chinese/English quotes if Gemini formats as “标题”
    if text.hasPrefix("“") && text.hasSuffix("”") && text.count >= 3 {
      text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Strip leading @MCP mentions (e.g. legacy dispatched chats or manual @-prefixed prompts)
    // so the actual task role or conversation topic is shown first.
    let beforeMentionStrip = text
    let sortedTokens = knownMcpTokens ?? knownMcpMentionTokens()

    var stripped = true
    while stripped {
      stripped = false
      for token in sortedTokens {
        guard let range = text.range(of: token, options: [.anchored, .caseInsensitive]) else { continue }
        let afterIdx = range.upperBound
        if afterIdx == text.endIndex {
          text = ""
          stripped = true
          break
        }
        let nextChar = text[afterIdx]
        if nextChar.isWhitespace || nextChar == "," || nextChar == "，" || nextChar == ":" || nextChar == "：" || nextChar == "·" {
          text = String(text[afterIdx...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：·")))
          stripped = true
          break
        }
      }
    }
    if text.isEmpty {
      text = beforeMentionStrip
    }
    return text.isEmpty ? L10n.t("sessions.untitled") : text
  }

  static func classifyStatus(rawLabel: String, isPinned: Bool) -> GeminiSessionStatus {
    let lower = rawLabel.lowercased()
    if isNeedsAttentionSidebarLabel(rawLabel) {
      return .needsAttention
    }
    if rawLabel.contains("进行中")
        || lower.contains("in progress")
        || lower.contains("working")
        || lower.contains("generating") {
      return .running
    }
    if rawLabel.contains("准备就绪") || lower.contains("ready") {
      return .ready
    }
    if isPinned {
      return .pinned
    }
    return .idle
  }

  // MARK: - Pure-Background Sidebar Scan

  /// Scan Gemini's sidebar conversations purely in the background via AX (no window activation).
  /// - Supports incremental stepping across virtualized AXOutline rows with automatic deduplication.
  /// - When `continueFromScroll` is provided, resumes downward from that scroll position and merges
  ///   into `existingItems` so users with >300 conversations can load older batches on demand.
  static func scanSessions(
    maxItems: Int = defaultMaxItems,
    maxDuration: TimeInterval = defaultMaxDuration,
    continueFromScroll: Double? = nil,
    existingItems: [GeminiSessionItem] = [],
    restoreScrollToTop: Bool = false,
    acquireLock: Bool = true,
    onProgress: ((_ items: [GeminiSessionItem], _ totalRowsHint: Int?) -> Void)? = nil
  ) -> SessionScanResult {
    let startTime = Date()
    guard AXIsProcessTrusted() else {
      return SessionScanResult(
        ok: false, items: existingItems, totalRowsHint: nil, reachedEnd: false,
        lastScrollValue: continueFromScroll ?? 0.0, elapsedMs: 0,
        message: L10n.t("sessions.mgr.need_ax_scan")
      )
    }
    guard let (_, _, window) = AgentDispatcher.findGeminiMainWindow() else {
      return SessionScanResult(
        ok: false, items: existingItems, totalRowsHint: nil, reachedEnd: false,
        lastScrollValue: continueFromScroll ?? 0.0, elapsedMs: 0,
        message: L10n.t("sessions.mgr.no_window")
      )
    }
    if acquireLock {
      guard UiAutomationLock.shared.acquire(timeout: 10.0, reason: "session_scan") else {
        return SessionScanResult(
          ok: false, items: existingItems, totalRowsHint: nil, reachedEnd: false,
          lastScrollValue: continueFromScroll ?? 0.0, elapsedMs: 0,
          message: L10n.t("sessions.mgr.busy")
        )
      }
    }
    defer {
      if acquireLock { UiAutomationLock.shared.release() }
    }

    AXUIElementSetMessagingTimeout(window, 1.2)
    let gsbRoles = loadGsbTaskRolesByConvId()

    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }

    let originalScrollValue = AXSupport.sidebarVerticalScrollValue(in: window)
    defer {
      if restoreScrollToTop {
        AXSupport.scrollSidebarOutlineToTopSilently(window: window)
      } else if let orig = originalScrollValue {
        AXSupport.setSidebarVerticalScrollValue(orig, in: window)
      }
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    guard let initialOutline = AXSupport.findOutlineShallow(in: window) else {
      return SessionScanResult(
        ok: false, items: existingItems, totalRowsHint: nil, reachedEnd: false,
        lastScrollValue: continueFromScroll ?? 0.0,
        elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000),
        message: L10n.t("sessions.mgr.no_sidebar")
      )
    }

    var items = existingItems
    var seenIds = Set(existingItems.map(\.id))
    let targetCap = existingItems.count + max(20, maxItems)
    var inPinnedSection = false

    let hasScrollBar = AXSupport.findSidebarVerticalScrollBar(in: window) != nil
    var curScroll = continueFromScroll ?? 0.0
    if curScroll <= 0.001 {
      AXSupport.scrollSidebarOutlineToTopSilently(window: window)
      usleep(60_000)
    } else if hasScrollBar {
      AXSupport.setSidebarVerticalScrollValue(curScroll, in: window)
      usleep(70_000)
    }

    let deadline = startTime.addingTimeInterval(max(2.0, maxDuration))
    var totalRowsHint = AXSupport.sidebarOutlineRowCount(in: window)
    var reachedEnd = !hasScrollBar
    var stalledAtBottomCount = 0

    func collectCurrentScreen(scrollPos: Double) -> Int {
      guard let outline = AXSupport.findOutlineShallow(in: window) else { return 0 }
      let rows = AXSupport.axVisibleRows(outline)
      var added = 0
      for row in rows {
        if let btn = AXSupport.findFirst(in: row, maxNodes: 16, matching: { el in
          AXSupport.axRole(el) == (kAXButtonRole as String) && AXSupport.axId(el).hasPrefix("sidebar.conversation.")
        }) {
          let convId = AXSupport.axId(btn)
          guard !convId.isEmpty, seenIds.insert(convId).inserted else { continue }
          let rawLabel = AXSupport.axLabel(btn)
          let isPinned = inPinnedSection || rowHasPinCue(row: row, button: btn, rawLabel: rawLabel)
          let status = classifyStatus(rawLabel: rawLabel, isPinned: isPinned)
          let title = cleanDisplayTitle(from: rawLabel)
          let isSelected = AXSupport.isConversationRowSelected(btn)
          let role = gsbRoles[convId]
          let item = GeminiSessionItem(
            id: convId,
            title: title,
            rawLabel: rawLabel,
            status: status,
            isPinned: isPinned,
            isSelected: isSelected,
            isGsbSubagent: role != nil,
            gsbRole: (role?.isEmpty == false) ? role : nil,
            sidebarIndex: items.count,
            scrollHint: scrollPos
          )
          items.append(item)
          added += 1
          if items.count >= targetCap { break }
        } else if let sectionPinned = detectSectionHeaderState(in: row) {
          inPinnedSection = sectionPinned
        }
      }
      return added
    }

    _ = initialOutline // silence unused warning while ensuring outline exists
    var steps = 0
    while steps < 120 {
      steps += 1
      let added = autoreleasepool { collectCurrentScreen(scrollPos: curScroll) }
      totalRowsHint = AXSupport.sidebarOutlineRowCount(in: window) ?? totalRowsHint
      if added > 0 || steps == 1 {
        onProgress?(items, totalRowsHint)
      }

      if items.count >= targetCap {
        reachedEnd = !hasScrollBar || curScroll >= 0.999
        break
      }
      if Date() >= deadline {
        reachedEnd = false
        break
      }
      if !hasScrollBar {
        reachedEnd = true
        break
      }

      if curScroll >= 0.999 {
        // Check once more if Gemini lazy-loaded older rows at the bottom.
        if added == 0 {
          stalledAtBottomCount += 1
          if stalledAtBottomCount >= 2 {
            reachedEnd = true
            break
          }
          usleep(90_000)
          continue
        } else {
          stalledAtBottomCount = 0
          // After lazy-loading, actual scrollbar position may have shifted upward slightly.
          if let actual = AXSupport.sidebarVerticalScrollValue(in: window), actual < 0.98 {
            curScroll = actual
          } else {
            usleep(80_000)
            continue
          }
        }
      }

      let visCount = AXSupport.findOutlineShallow(in: window).map { max(1, AXSupport.axVisibleRows($0).count) } ?? 14
      let total = max(totalRowsHint ?? (visCount * 3), visCount + 1)
      let step = max(0.025, min(0.18, Double(max(1, visCount - 2)) / Double(max(1, total - visCount))))
      let nextScroll = min(1.0, curScroll + step)
      if !AXSupport.setSidebarVerticalScrollValue(nextScroll, in: window) {
        reachedEnd = true
        break
      }
      curScroll = nextScroll
      usleep(60_000)
    }

    let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
    fputs("[\(ts())] [session-scan] scanned=\(items.count) totalHint=\(totalRowsHint ?? -1) reachedEnd=\(reachedEnd) elapsed=\(elapsedMs)ms\n", stderr)
    let result = SessionScanResult(
      ok: true,
      items: items,
      totalRowsHint: totalRowsHint,
      reachedEnd: reachedEnd,
      lastScrollValue: curScroll,
      elapsedMs: elapsedMs,
      message: L10n.f("sessions.mgr.scanned", items.count)
    )
    SessionStore.shared.replaceFromFullScan(result)
    return result
  }

  // MARK: - Batch Delete (Single Lock, Bottom-Up Scroll Efficiency, Live Notch Progress)

  static func deleteSessions(
    items: [GeminiSessionItem],
    rescanAfterDelete: Bool = true,
    shouldCancel: @escaping () -> Bool,
    onProgress: @escaping (_ completed: Int, _ total: Int, _ currentTitle: String, _ lastDeletedId: String?) -> Void,
    onRescanStart: (() -> Void)? = nil
  ) -> SessionBatchDeleteResult {
    let total = items.count
    guard total > 0 else {
      return SessionBatchDeleteResult(total: 0, deletedIds: [], failedIds: [], cancelled: false, message: L10n.t("sessions.mgr.none_selected"), refreshedScan: nil)
    }
    guard AXIsProcessTrusted() else {
      return SessionBatchDeleteResult(total: total, deletedIds: [], failedIds: items.map(\.id), cancelled: false, message: L10n.t("sessions.mgr.need_ax"), refreshedScan: nil)
    }
    guard let (geminiPid, _, window) = AgentDispatcher.findGeminiMainWindow() else {
      return SessionBatchDeleteResult(total: total, deletedIds: [], failedIds: items.map(\.id), cancelled: false, message: L10n.t("sessions.mgr.no_window"), refreshedScan: nil)
    }

    let prevFrontApp: NSRunningApplication? = AXSupport.runOnMainSync {
      guard let app = NSWorkspace.shared.frontmostApplication,
            app.bundleIdentifier != "com.google.GeminiMacOS" else {
        return nil
      }
      return app
    }

    var deletedIds = Set<String>()
    var failedIds: [String] = []
    var wasCancelled = false
    var refreshedScan: SessionScanResult? = nil

    // Scope UiAutomationLock strictly to UI operations; release before touching agent-tasks.lock.
    var holdsLock = UiAutomationLock.shared.acquire(timeout: 45.0, reason: "session_delete")
    guard holdsLock else {
      return SessionBatchDeleteResult(
        total: total, deletedIds: [], failedIds: items.map(\.id), cancelled: false,
        message: L10n.t("sessions.mgr.busy"),
        refreshedScan: nil
      )
    }

    do {
      defer {
        if holdsLock {
          UiAutomationLock.shared.release()
          holdsLock = false
        }
      }
      AXUIElementSetMessagingTimeout(window, 1.5)
      let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)

      var didExpandSidebar = false
      if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
        didExpandSidebar = true
        _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { AXSupport.isSidebarVisible(in: window) ? true : nil }
      }
      defer {
        if holdsLock {
          AXSupport.scrollSidebarOutlineToTopSilently(window: window)
          if case .conversation(let origId) = savedView, !deletedIds.contains(origId) {
            AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
          }
          if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
             let toggle = AXSupport.findSidebarToggle(in: window) {
            _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
          }
        }
        if let prev = prevFrontApp, !prev.isTerminated {
          AXSupport.runOnMainSync {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == geminiPid {
              _ = prev.activate()
            }
          }
        }
      }

      // Delete bottom-up (largest scrollHint first) so earlier deletions barely shift upper rows.
      let ordered = items.sorted { lhs, rhs in
        if abs(lhs.scrollHint - rhs.scrollHint) > 0.001 {
          return lhs.scrollHint > rhs.scrollHint
        }
        return lhs.sidebarIndex > rhs.sidebarIndex
      }

      var transientRetryItems: [GeminiSessionItem] = []

      for (idx, item) in ordered.enumerated() {
        if shouldCancel() {
          wasCancelled = true
          break
        }
        TakeoverOverlayController.shared.updateStatusText(L10n.f("sessions.mgr.deleting_progress", idx + 1, total))
        onProgress(idx, total, item.title, nil)

        let itemStart = Date()
        let res = autoreleasepool {
          AgentDispatcher.deleteConversation(
            convId: item.id,
            allowSelected: true,
            allowForeground: true,
            acquireLock: false,
            respectIdle: false,
            restoreViewAfterDelete: false,
            restoreFrontAppAfterDelete: false,
            scrollHint: item.scrollHint,
            allowScrollSearch: true,
            preResolvedWindow: (geminiPid, window),
            syncStore: false
          )
        }
        let itemMs = Int(Date().timeIntervalSince(itemStart) * 1000)
        if res.ok && (res.status == "deleted" || res.status == "already_gone") {
          deletedIds.insert(item.id)
          onProgress(idx + 1, total, item.title, item.id)
          fputs("[\(ts())] [session-delete] deleted \(idx + 1)/\(total) conv=\(item.id) status=\(res.status) elapsed=\(itemMs)ms\n", stderr)
        } else {
          failedIds.append(item.id)
          if res.message.contains("confirmPresses=0")
              || res.message.contains("Delete menu item did not appear")
              || res.message.contains("AXShowMenu failed") {
            transientRetryItems.append(item)
          }
          onProgress(idx + 1, total, item.title, nil)
          fputs("[\(ts())] [session-delete] failed \(idx + 1)/\(total) conv=\(item.id) status=\(res.status) elapsed=\(itemMs)ms msg=\(res.message)\n", stderr)
        }

        // Cooperative yield: if an Agent / CLI task queued up during this deletion, release the lock
        // between items so it executes right away instead of timing out, then re-acquire and resume.
        if idx + 1 < ordered.count && !shouldCancel() && UiAutomationLock.shared.hasOtherWaiters() {
          fputs("[\(ts())] [session-delete] yielding UI lock to queued waiter after \(idx + 1)/\(total)\n", stderr)
          UiAutomationLock.shared.release()
          holdsLock = false
          usleep(180_000)
          if shouldCancel() {
            wasCancelled = true
            break
          }
          holdsLock = UiAutomationLock.shared.acquire(timeout: 90.0, reason: "session_delete")
          if !holdsLock {
            for rem in ordered[(idx + 1)...] {
              failedIds.append(rem.id)
            }
            break
          }
          if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
            _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
            _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { AXSupport.isSidebarVisible(in: window) ? true : nil }
          }
        } else if idx + 1 < ordered.count {
          usleep(120_000)
        }
      }

      // Automatic second pass for transient AX menu/sheet misses (e.g. swallowed AXPress during rapid batch deletes).
      if !transientRetryItems.isEmpty && !shouldCancel() && holdsLock {
        fputs("[\(ts())] [session-delete] retrying \(transientRetryItems.count) transient failure(s) after settle\n", stderr)
        usleep(500_000)
        for (rIdx, item) in transientRetryItems.enumerated() {
          if shouldCancel() {
            wasCancelled = true
            break
          }
          TakeoverOverlayController.shared.updateStatusText(
            L10n.f("sessions.mgr.deleting_progress", deletedIds.count + 1, total)
          )
          let retryStart = Date()
          let res = autoreleasepool {
            AgentDispatcher.deleteConversation(
              convId: item.id,
              allowSelected: true,
              allowForeground: true,
              acquireLock: false,
              respectIdle: false,
              restoreViewAfterDelete: false,
              restoreFrontAppAfterDelete: false,
              scrollHint: item.scrollHint,
              allowScrollSearch: true,
              preResolvedWindow: (geminiPid, window),
              syncStore: false
            )
          }
          let retryMs = Int(Date().timeIntervalSince(retryStart) * 1000)
          if res.ok && (res.status == "deleted" || res.status == "already_gone") {
            deletedIds.insert(item.id)
            failedIds.removeAll { $0 == item.id }
            onProgress(deletedIds.count, total, item.title, item.id)
            fputs("[\(ts())] [session-delete] retry-ok \(rIdx + 1)/\(transientRetryItems.count) conv=\(item.id) status=\(res.status) elapsed=\(retryMs)ms\n", stderr)
          } else {
            fputs("[\(ts())] [session-delete] retry-failed \(rIdx + 1)/\(transientRetryItems.count) conv=\(item.id) status=\(res.status) elapsed=\(retryMs)ms msg=\(res.message)\n", stderr)
          }
          if rIdx + 1 < transientRetryItems.count {
            usleep(150_000)
          }
        }
      }

      // Only run a post-delete full rescan when some deletions failed (self-heal stale UI state).
      // When every deletion succeeded cleanly, SessionStore deducts deletedIds directly in O(1).
      if rescanAfterDelete && holdsLock && !failedIds.isEmpty {
        TakeoverOverlayController.shared.updateStatusText(L10n.t("sessions.mgr.syncing_list"))
        onRescanStart?()
        refreshedScan = scanSessions(
          maxItems: defaultMaxItems,
          maxDuration: defaultMaxDuration,
          continueFromScroll: nil,
          existingItems: [],
          restoreScrollToTop: true,
          acquireLock: false,
          onProgress: nil
        )
      }
    }

    // Sync GSB subagent ledger, Dynamic Island attention list & global session cache AFTER releasing UiAutomationLock (strict lock ordering).
    if !deletedIds.isEmpty {
      for cid in deletedIds {
        TakeoverOverlayController.shared.removeHumanAttentionItem(convId: cid, clearDismissed: true)
      }
      AgentDispatcher.markTasksCleanedByConvIds(deletedIds)
      if refreshedScan?.ok != true {
        SessionStore.shared.removeSessions(ids: deletedIds)
      }
    }

    let summary: String
    if wasCancelled {
      summary = L10n.f("sessions.mgr.stopped_summary", deletedIds.count)
    } else if failedIds.isEmpty {
      summary = L10n.f("sessions.mgr.deleted_summary", deletedIds.count)
    } else {
      summary = L10n.f("sessions.mgr.partial_summary", deletedIds.count, failedIds.count)
    }
    return SessionBatchDeleteResult(
      total: total,
      deletedIds: deletedIds,
      failedIds: failedIds,
      cancelled: wasCancelled,
      message: summary,
      refreshedScan: refreshedScan
    )
  }

  // MARK: - Open Session in Gemini

  static func openSession(_ item: GeminiSessionItem) -> Bool {
    openSession(convId: item.id, scrollHint: item.scrollHint)
  }

  @discardableResult
  static func openSession(convId: String, scrollHint: Double? = nil) -> Bool {
    guard AXIsProcessTrusted(),
          let (pid, app, window) = AgentDispatcher.findGeminiMainWindow() else {
      return false
    }
    // Activate Gemini immediately so the user sees instant feedback rather than waiting on lock/scroll.
    AXSupport.runOnMainSync { _ = app.activate() }
    guard UiAutomationLock.shared.acquire(timeout: 15.0, reason: "session_open") else {
      return false
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.2)
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }
    let effectiveScrollHint = scrollHint ?? SessionStore.shared.scrollHint(for: convId)
    guard let btn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: effectiveScrollHint == nil,
      scrollHint: effectiveScrollHint,
      allowScrollSearch: true
    ) else {
      return false
    }
    _ = AXUIElementPerformAction(btn, kAXPressAction as CFString)
    let frontPid = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    if frontPid != pid {
      AXSupport.bringAppToFront(pid: pid, window: window, app: app, requireKeyboardFocus: true)
    }
    return true
  }
}
