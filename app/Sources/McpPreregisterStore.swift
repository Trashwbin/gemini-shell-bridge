import Foundation

// MARK: - MCP Pre-Registration Config Store

enum McpPreregisterMode: String, Codable, Equatable {
  /// Prefill @MCP only in new Task Mode chats; long conversations self-heal via compaction re-attach.
  case smart = "smart"
  /// Prefill @MCP in every empty composer (both new chats and existing conversations).
  case always = "always"
}

struct McpPreregisterEntry: Codable, Equatable {
  var name: String
  var enabled: Bool

  init(name: String, enabled: Bool = true) {
    self.name = name
    self.enabled = enabled
  }
}

struct McpPreregisterConfig: Codable {
  var version: Int
  var enabled: Bool
  var mode: McpPreregisterMode
  var prefillShellSkill: Bool
  var mcps: [McpPreregisterEntry]
  var discoveredRemoteMcps: [String]

  enum CodingKeys: String, CodingKey {
    case version
    case enabled
    case mode
    case prefillShellSkill = "prefill_shell_skill"
    case mcps
    case discoveredRemoteMcps = "discovered_remote_mcps"
  }

  init(
    version: Int = 1,
    enabled: Bool = true,
    mode: McpPreregisterMode = .smart,
    prefillShellSkill: Bool = true,
    mcps: [McpPreregisterEntry] = [McpPreregisterEntry(name: "Gemini Shell Bridge", enabled: true)],
    discoveredRemoteMcps: [String] = []
  ) {
    self.version = version
    self.enabled = enabled
    self.mode = mode
    self.prefillShellSkill = prefillShellSkill
    self.mcps = mcps
    self.discoveredRemoteMcps = discoveredRemoteMcps
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    let rawMode = try c.decodeIfPresent(String.self, forKey: .mode)
    mode = rawMode.flatMap(McpPreregisterMode.init(rawValue:)) ?? .smart
    prefillShellSkill = try c.decodeIfPresent(Bool.self, forKey: .prefillShellSkill) ?? true
    let rawMcps = try c.decodeIfPresent([McpPreregisterEntry].self, forKey: .mcps)
      ?? [McpPreregisterEntry(name: "Gemini Shell Bridge", enabled: true)]
    var seen = Set<String>()
    var deduped: [McpPreregisterEntry] = []
    for entry in rawMcps {
      let clean = McpPreregisterStore.cleanMcpName(entry.name)
      guard !clean.isEmpty else { continue }
      if seen.insert(clean.lowercased()).inserted {
        deduped.append(McpPreregisterEntry(name: clean, enabled: entry.enabled))
      }
    }
    mcps = deduped
    discoveredRemoteMcps = try c.decodeIfPresent([String].self, forKey: .discoveredRemoteMcps) ?? []
  }
}

final class McpPreregisterStore {
  static let shared = McpPreregisterStore()
  static let configDidChangeNotification = Notification.Name("com.gemini-shell-bridge.preregisterConfigDidChange")

  private struct FileStatSignature: Equatable {
    let mtimeSec: Int
    let mtimeNsec: Int
    let inode: UInt64
    let size: Int64
  }

  private let lock = NSLock()
  private var config: McpPreregisterConfig
  private var lastLoadedStat: FileStatSignature?

  let fileURL: URL

  init(fileURL: URL? = nil, defaultEnabled: Bool? = nil) {
    if let explicit = fileURL {
      self.fileURL = explicit
    } else {
      let dataDir: URL
      if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
        dataDir = URL(fileURLWithPath: custom)
      } else {
        dataDir = URL(fileURLWithPath: NSHomeDirectory())
          .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
      }
      self.fileURL = dataDir.appendingPathComponent("mcp-preregister.json")
    }

    self.config = McpPreregisterConfig(enabled: defaultEnabled ?? true)
    loadFromDiskLocked(createIfMissing: true)
  }

  private func currentFileStat() -> FileStatSignature? {
    let fd = Darwin.open(fileURL.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var st = Darwin.stat()
    guard Darwin.fstat(fd, &st) == 0 else { return nil }
    return FileStatSignature(
      mtimeSec: st.st_mtimespec.tv_sec,
      mtimeNsec: st.st_mtimespec.tv_nsec,
      inode: UInt64(st.st_ino),
      size: Int64(st.st_size)
    )
  }

  private func loadFromDiskLocked(createIfMissing: Bool) {
    let fm = FileManager.default
    if fm.fileExists(atPath: fileURL.path) {
      do {
        let data = try Data(contentsOf: fileURL)
        let decoded = try JSONDecoder().decode(McpPreregisterConfig.self, from: data)
        self.config = decoded
        self.lastLoadedStat = currentFileStat()
      } catch {
        // Never overwrite an existing config file on decode/read error.
        fputs("[\(ts())] [preregister] warning: failed to decode \(fileURL.path): \(error); preserving file on disk\n", stderr)
      }
      return
    }
    if createIfMissing {
      saveToDiskLocked()
    }
  }

  @discardableResult
  private func reloadIfChangedLocked() -> Bool {
    guard let cur = currentFileStat() else { return false }
    if let prev = lastLoadedStat, cur == prev { return false }
    loadFromDiskLocked(createIfMissing: false)
    return true
  }

  private func notifyConfigChanged() {
    NotificationCenter.default.post(name: Self.configDidChangeNotification, object: self)
  }

  private func saveToDiskLocked() {
    let fm = FileManager.default
    let dir = fileURL.deletingLastPathComponent()
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(config) else { return }
    let tmpURL = dir.appendingPathComponent(".mcp-preregister.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp")
    do {
      try data.write(to: tmpURL, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
      if fm.fileExists(atPath: fileURL.path) {
        _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
      } else {
        try fm.moveItem(at: tmpURL, to: fileURL)
      }
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
      lastLoadedStat = currentFileStat()
    } catch {
      try? fm.removeItem(at: tmpURL)
    }
  }

  // MARK: - Snapshot & Mutations

  func snapshot() -> McpPreregisterConfig {
    lock.lock()
    defer { lock.unlock() }
    reloadIfChangedLocked()
    return config
  }

  var isEnabled: Bool {
    snapshot().enabled
  }

  func setEnabled(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.enabled = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  var mode: McpPreregisterMode {
    snapshot().mode
  }

  func setMode(_ mode: McpPreregisterMode) {
    lock.lock()
    reloadIfChangedLocked()
    config.mode = mode
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  var prefillShellSkill: Bool {
    snapshot().prefillShellSkill
  }

  func setPrefillShellSkill(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.prefillShellSkill = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setMcpEnabled(name: String, enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    let trimmed = Self.cleanMcpName(name)
    guard !trimmed.isEmpty else {
      lock.unlock()
      return
    }
    var changed = false
    if let idx = config.mcps.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
      config.mcps[idx].enabled = enabled
      saveToDiskLocked()
      changed = true
    } else if enabled {
      config.mcps.append(McpPreregisterEntry(name: trimmed, enabled: true))
      saveToDiskLocked()
      changed = true
    }
    lock.unlock()
    if changed {
      notifyConfigChanged()
    }
  }

  func addOrEnableMcp(name: String) {
    lock.lock()
    reloadIfChangedLocked()
    let trimmed = Self.cleanMcpName(name)
    guard !trimmed.isEmpty else {
      lock.unlock()
      return
    }
    if let idx = config.mcps.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
      config.mcps[idx].enabled = true
    } else {
      config.mcps.append(McpPreregisterEntry(name: trimmed, enabled: true))
    }
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func removeMcp(name: String) {
    lock.lock()
    reloadIfChangedLocked()
    let trimmed = Self.cleanMcpName(name)
    config.mcps.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setDiscoveredRemoteMcps(_ names: [String]) {
    lock.lock()
    defer { lock.unlock() }
    reloadIfChangedLocked()
    var seen = Set<String>()
    var cleaned: [String] = []
    for raw in names {
      let c = Self.cleanMcpName(raw)
      guard !c.isEmpty else { continue }
      let key = c.lowercased()
      if seen.insert(key).inserted {
        cleaned.append(c)
      }
    }
    config.discoveredRemoteMcps = cleaned.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    saveToDiskLocked()
    fputs("[\(ts())] [preregister] cached \(cleaned.count) discovered remote MCP(s)\n", stderr)
  }

  // MARK: - Mention Helpers

  static func cleanMcpName(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasPrefix("@") {
      s.removeFirst()
      s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return s
  }

  /// Strip Markdown fenced code blocks (```...```) and inline code spans (`...`) so mentions quoted
  /// inside code formatting never suppress real MCP pre-registration.
  static func stripMarkdownCode(_ text: String) -> String {
    guard text.contains("`") else { return text }
    var out = ""
    out.reserveCapacity(text.count)
    var i = text.startIndex
    let end = text.endIndex

    while i < end {
      if text[i] != "`" {
        out.append(text[i])
        i = text.index(after: i)
        continue
      }

      // Count opening backtick run length.
      var runEnd = i
      var tickCount = 0
      while runEnd < end && text[runEnd] == "`" {
        tickCount += 1
        runEnd = text.index(after: runEnd)
      }

      if tickCount >= 3 {
        // Fenced code block: consume through the matching closing fence (>= tickCount backticks) or EOF.
        var j = runEnd
        var foundClose = false
        while j < end {
          if text[j] == "`" {
            var closeEnd = j
            var closeCount = 0
            while closeEnd < end && text[closeEnd] == "`" {
              closeCount += 1
              closeEnd = text.index(after: closeEnd)
            }
            if closeCount >= tickCount {
              i = closeEnd
              foundClose = true
              break
            }
            j = closeEnd
          } else {
            j = text.index(after: j)
          }
        }
        out.append(" ")
        if !foundClose {
          i = end
        }
      } else {
        // Inline code span (1 or 2 backticks): find matching exact-length closing backticks before a blank line.
        var j = runEnd
        var foundClose = false
        while j < end {
          if text[j] == "\n" {
            let nextIdx = text.index(after: j)
            if nextIdx < end && text[nextIdx] == "\n" {
              break
            }
            j = nextIdx
          } else if text[j] == "`" {
            var closeEnd = j
            var closeCount = 0
            while closeEnd < end && text[closeEnd] == "`" {
              closeCount += 1
              closeEnd = text.index(after: closeEnd)
            }
            if closeCount == tickCount {
              i = closeEnd
              foundClose = true
              break
            }
            j = closeEnd
          } else {
            j = text.index(after: j)
          }
        }
        if foundClose {
          out.append(" ")
        } else {
          // Unmatched stray backticks: preserve literally so later text is not swallowed.
          out.append(contentsOf: text[i..<runEnd])
          i = runEnd
        }
      }
    }
    return out
  }

  /// Check whether `text` already mentions `mcpName`, enforcing both left and right token boundaries
  /// and avoiding false positives when a longer configured MCP name shares `mcpName` as a prefix
  /// (e.g., "@Gemini Shell Bridge Remote" or "@My MCP Pro").
  static func textAlreadyMentions(
    _ text: String,
    mcpName: String,
    allConfiguredNames: [String] = []
  ) -> Bool {
    let lowerText = stripMarkdownCode(text).lowercased()
    let lowerName = cleanMcpName(mcpName).lowercased()
    guard !lowerName.isEmpty else { return false }

    func isWordChar(_ c: Character) -> Bool {
      c.isLetter || c.isNumber || c == "_" || c == "-"
    }

    var longerPrefixes: [String] = []
    for other in allConfiguredNames {
      let o = cleanMcpName(other).lowercased()
      if o.count > lowerName.count && o.hasPrefix(lowerName) {
        longerPrefixes.append("@" + o)
      }
    }
    if !lowerName.contains("remote") {
      let implicitRemote = "@" + lowerName + " remote"
      if !longerPrefixes.contains(implicitRemote) {
        longerPrefixes.append(implicitRemote)
      }
    }

    func hasStandaloneToken(_ token: String, checkLongerPrefixes: Bool) -> Bool {
      var searchStart = lowerText.startIndex
      while let range = lowerText.range(of: token, range: searchStart..<lowerText.endIndex) {
        // Left boundary check prevents email addresses like dev@linear.app from matching @linear.
        let leftOk: Bool
        if range.lowerBound == lowerText.startIndex {
          leftOk = true
        } else {
          let prev = lowerText[lowerText.index(before: range.lowerBound)]
          leftOk = !isWordChar(prev) && prev != "."
        }

        let afterIdx = range.upperBound
        let rightOk: Bool
        if afterIdx == lowerText.endIndex {
          rightOk = true
        } else {
          let nextChar = lowerText[afterIdx]
          rightOk = !isWordChar(nextChar) && nextChar != "."
        }

        if leftOk && rightOk {
          if checkLongerPrefixes {
            let tailSlice = lowerText[range.lowerBound...]
            let shadowedByLonger = longerPrefixes.contains { longer in
              guard tailSlice.hasPrefix(longer) else { return false }
              let endIdx = lowerText.index(range.lowerBound, offsetBy: longer.count)
              if endIdx == lowerText.endIndex { return true }
              let c = lowerText[endIdx]
              return !isWordChar(c) && c != "."
            }
            if shadowedByLonger {
              searchStart = range.upperBound
              continue
            }
          }
          return true
        }
        searchStart = range.upperBound
      }
      return false
    }

    if hasStandaloneToken("@" + lowerName, checkLongerPrefixes: true) {
      return true
    }
    // Also recognize explicit @server-id mention for our local bridge (require leading '@' so
    // filesystem paths like /Users/.../gemini-shell-bridge never suppress MCP pre-registration).
    if lowerName == "gemini shell bridge",
       hasStandaloneToken("@gemini-shell-bridge", checkLongerPrefixes: false) {
      return true
    }
    return false
  }

  func formatPrefix(for entries: [McpPreregisterEntry]) -> String {
    guard !entries.isEmpty else { return "" }
    return entries.map { "@\(Self.cleanMcpName($0.name))" }.joined(separator: " ") + " "
  }

  private func activeMentionTokens(for snap: McpPreregisterConfig) -> [String] {
    guard snap.enabled else { return [] }
    var tokens: [String] = []
    var seen = Set<String>()
    for entry in snap.mcps where entry.enabled {
      let clean = Self.cleanMcpName(entry.name)
      guard !clean.isEmpty else { continue }
      if seen.insert(clean.lowercased()).inserted {
        tokens.append("@\(clean)")
      }
    }
    if snap.prefillShellSkill, let skillName = GeminiSkillSyncer.installedSkillName() {
      let cleanSkill = Self.cleanMcpName(skillName)
      if !cleanSkill.isEmpty && seen.insert(cleanSkill.lowercased()).inserted {
        tokens.append("@\(cleanSkill)")
      }
    }
    return tokens
  }

  func activeDefaultPrefix() -> String {
    let tokens = activeMentionTokens(for: snapshot())
    guard !tokens.isEmpty else { return "" }
    return tokens.joined(separator: " ") + " "
  }

  /// Leading-space suffix form (`" @MCP1 @MCP2"`) for prefill mode with caret placed at index 0,
  /// so the user's message text naturally stays at the front and the caret never touches `@`.
  func activeDefaultSuffix() -> String {
    let tokens = activeMentionTokens(for: snapshot())
    guard !tokens.isEmpty else { return "" }
    return " " + tokens.joined(separator: " ")
  }
}

// MARK: - Conversation Mode Store (tracks Task vs Ask mode at new-chat send time)

enum GeminiChatMode: String, Codable, Equatable {
  case task = "task"
  case ask = "ask"
}

final class ConversationModeStore {
  static let shared = ConversationModeStore()

  private struct Payload: Codable {
    var version: Int = 1
    var taskConvIds: [String] = []
    var askConvIds: [String] = []

    enum CodingKeys: String, CodingKey {
      case version
      case taskConvIds = "task_conv_ids"
      case askConvIds = "ask_conv_ids"
    }
  }

  private static let maxIdsPerList = 500
  private let lock = NSLock()
  private let fileURL: URL
  private var taskOrder: [String] = []
  private var askOrder: [String] = []
  private var taskSet: Set<String> = []
  private var askSet: Set<String> = []

  init(fileURL: URL? = nil) {
    if let explicit = fileURL {
      self.fileURL = explicit
    } else {
      let dataDir: URL
      if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
        dataDir = URL(fileURLWithPath: custom)
      } else {
        dataDir = URL(fileURLWithPath: NSHomeDirectory())
          .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
      }
      self.fileURL = dataDir.appendingPathComponent("conversation-modes.json")
    }
    loadFromDiskLocked()
  }

  private static func dedupeKeepingLast(_ ids: [String], excluding: Set<String> = []) -> [String] {
    var seen = excluding
    var rev: [String] = []
    for id in ids.reversed() {
      guard id.hasPrefix("sidebar.conversation."), seen.insert(id).inserted else { continue }
      rev.append(id)
    }
    return Array(rev.reversed().suffix(Self.maxIdsPerList))
  }

  private func loadFromDiskLocked() {
    let fm = FileManager.default
    guard fm.fileExists(atPath: fileURL.path) else { return }
    do {
      let data = try Data(contentsOf: fileURL)
      let decoded = try JSONDecoder().decode(Payload.self, from: data)
      // Preserve existing `mode(for:)` precedence (ask wins over task if a corrupted file lists both),
      // and dedupe keeping the newest occurrence so order arrays and sets stay strictly consistent.
      let cleanAsk = Self.dedupeKeepingLast(decoded.askConvIds)
      let cleanAskSet = Set(cleanAsk)
      let cleanTask = Self.dedupeKeepingLast(decoded.taskConvIds, excluding: cleanAskSet)
      askOrder = cleanAsk
      askSet = cleanAskSet
      taskOrder = cleanTask
      taskSet = Set(cleanTask)
    } catch {
      fputs("[\(ts())] [mode-tag] warning: failed to decode \(fileURL.path): \(error)\n", stderr)
    }
  }

  private func saveToDiskLocked() {
    let fm = FileManager.default
    let dir = fileURL.deletingLastPathComponent()
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let payload = Payload(version: 1, taskConvIds: taskOrder, askConvIds: askOrder)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(payload) else { return }
    let tmpURL = dir.appendingPathComponent(".conversation-modes.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp")
    do {
      try data.write(to: tmpURL, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
      if fm.fileExists(atPath: fileURL.path) {
        _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
      } else {
        try fm.moveItem(at: tmpURL, to: fileURL)
      }
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    } catch {
      try? fm.removeItem(at: tmpURL)
    }
  }

  func mode(for convId: String) -> GeminiChatMode? {
    lock.lock()
    defer { lock.unlock() }
    if askSet.contains(convId) { return .ask }
    if taskSet.contains(convId) { return .task }
    return nil
  }

  func record(convId: String, mode: GeminiChatMode) {
    guard convId.hasPrefix("sidebar.conversation.") else { return }
    lock.lock()
    defer { lock.unlock() }
    switch mode {
    case .task:
      if taskSet.contains(convId) && !askSet.contains(convId) { return }
      if askSet.remove(convId) != nil {
        askOrder.removeAll { $0 == convId }
      }
      taskOrder.append(convId)
      taskSet.insert(convId)
      if taskOrder.count > Self.maxIdsPerList {
        let excess = taskOrder.count - Self.maxIdsPerList
        let dropped = Array(taskOrder.prefix(excess))
        taskOrder.removeFirst(excess)
        for id in dropped { taskSet.remove(id) }
      }
    case .ask:
      if askSet.contains(convId) && !taskSet.contains(convId) { return }
      if taskSet.remove(convId) != nil {
        taskOrder.removeAll { $0 == convId }
      }
      askOrder.append(convId)
      askSet.insert(convId)
      if askOrder.count > Self.maxIdsPerList {
        let excess = askOrder.count - Self.maxIdsPerList
        let dropped = Array(askOrder.prefix(excess))
        askOrder.removeFirst(excess)
        for id in dropped { askSet.remove(id) }
      }
    }
    saveToDiskLocked()
  }
}
