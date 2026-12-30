import Foundation

// MARK: - MCP Pre-Registration Config & Per-Conversation Epoch Store

enum McpPreregisterMode: String, Codable {
  case everySend = "every_send"
  case onSend = "on_send"
  case prefill = "prefill"

  var usesSendInterceptor: Bool {
    self == .everySend || self == .onSend
  }
}

struct McpPreregisterEntry: Codable, Equatable {
  var name: String
  var enabled: Bool
  var epoch: Int

  init(name: String, enabled: Bool = true, epoch: Int = 1) {
    self.name = name
    self.enabled = enabled
    self.epoch = max(1, epoch)
  }
}

struct McpPreregisterConfig: Codable {
  var version: Int
  var enabled: Bool
  var mode: McpPreregisterMode
  var mcps: [McpPreregisterEntry]
  var conversations: [String: [String: Int]]
  var conversationUpdatedAt: [String: Double]
  var discoveredRemoteMcps: [String]
  var fingerprints: [String: String]

  enum CodingKeys: String, CodingKey {
    case version
    case enabled
    case mode
    case mcps
    case conversations
    case conversationUpdatedAt = "conversation_updated_at"
    case discoveredRemoteMcps = "discovered_remote_mcps"
    case fingerprints
  }

  init(
    version: Int = 1,
    enabled: Bool = true,
    mode: McpPreregisterMode = .everySend,
    mcps: [McpPreregisterEntry] = [McpPreregisterEntry(name: "Gemini Shell Bridge", enabled: true, epoch: 1)],
    conversations: [String: [String: Int]] = [:],
    conversationUpdatedAt: [String: Double] = [:],
    discoveredRemoteMcps: [String] = [],
    fingerprints: [String: String] = [:]
  ) {
    self.version = version
    self.enabled = enabled
    self.mode = mode
    self.mcps = mcps
    self.conversations = conversations
    self.conversationUpdatedAt = conversationUpdatedAt
    self.discoveredRemoteMcps = discoveredRemoteMcps
    self.fingerprints = fingerprints
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    if let rawMode = try c.decodeIfPresent(String.self, forKey: .mode),
       let parsed = McpPreregisterMode(rawValue: rawMode) {
      mode = parsed
    } else {
      mode = .everySend
    }
    let rawMcps = try c.decodeIfPresent([McpPreregisterEntry].self, forKey: .mcps)
      ?? [McpPreregisterEntry(name: "Gemini Shell Bridge", enabled: true, epoch: 1)]
    var seen = Set<String>()
    var deduped: [McpPreregisterEntry] = []
    for entry in rawMcps {
      let clean = McpPreregisterStore.cleanMcpName(entry.name)
      guard !clean.isEmpty else { continue }
      if seen.insert(clean.lowercased()).inserted {
        deduped.append(McpPreregisterEntry(name: clean, enabled: entry.enabled, epoch: entry.epoch))
      }
    }
    mcps = deduped
    conversations = try c.decodeIfPresent([String: [String: Int]].self, forKey: .conversations) ?? [:]
    conversationUpdatedAt = try c.decodeIfPresent([String: Double].self, forKey: .conversationUpdatedAt) ?? [:]
    discoveredRemoteMcps = try c.decodeIfPresent([String].self, forKey: .discoveredRemoteMcps) ?? []
    fingerprints = try c.decodeIfPresent([String: String].self, forKey: .fingerprints) ?? [:]
  }
}

final class McpPreregisterStore {
  static let shared = McpPreregisterStore()
  static let configDidChangeNotification = Notification.Name("com.gemini-shell-bridge.preregisterConfigDidChange")
  private static let maxTrackedConversations = 500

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

    // Cap stored conversations by most-recent timestamp so the file stays compact.
    if config.conversations.count > Self.maxTrackedConversations {
      let sortedKeys = config.conversations.keys.sorted { a, b in
        (config.conversationUpdatedAt[a] ?? 0) > (config.conversationUpdatedAt[b] ?? 0)
      }
      let keep = Set(sortedKeys.prefix(Self.maxTrackedConversations))
      config.conversations = config.conversations.filter { keep.contains($0.key) }
      config.conversationUpdatedAt = config.conversationUpdatedAt.filter { keep.contains($0.key) }
    }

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

  var mode: McpPreregisterMode {
    snapshot().mode
  }

  func setEnabled(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.enabled = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setMode(_ mode: McpPreregisterMode) {
    lock.lock()
    reloadIfChangedLocked()
    config.mode = mode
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
      config.mcps.append(McpPreregisterEntry(name: trimmed, enabled: true, epoch: 1))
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
      config.mcps.append(McpPreregisterEntry(name: trimmed, enabled: true, epoch: 1))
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

  /// Increment epoch for a configured MCP (e.g. after remote URL rotate/re-sync) so existing
  /// conversations lazily re-register the new connector on their next turn.
  @discardableResult
  func bumpEpochIfConfigured(name: String) -> Int? {
    lock.lock()
    reloadIfChangedLocked()
    let trimmed = Self.cleanMcpName(name)
    guard let idx = config.mcps.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
      lock.unlock()
      return nil
    }
    config.mcps[idx].epoch += 1
    let newEpoch = config.mcps[idx].epoch
    let mcpName = config.mcps[idx].name
    saveToDiskLocked()
    lock.unlock()
    fputs("[\(ts())] [preregister] bumped epoch name=[\(mcpName)] epoch=\(newEpoch)\n", stderr)
    notifyConfigChanged()
    return newEpoch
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

  /// Sync observed MCP fingerprints (`name -> hash/connectorId`).
  /// First observation records the baseline without bumping; any subsequent change automatically
  /// increments the matching MCP's epoch so existing conversations lazily re-register.
  func syncFingerprints(_ observed: [String: String]) {
    guard !observed.isEmpty else { return }
    lock.lock()
    reloadIfChangedLocked()

    var dirty = false
    var observedKeys = Set<String>()
    var sawRemote = false
    var sawLocal = false
    for (rawName, fp) in observed {
      let clean = Self.cleanMcpName(rawName)
      guard !clean.isEmpty, !fp.isEmpty else { continue }
      let key = clean.lowercased()
      observedKeys.insert(key)
      if fp.hasPrefix("remote:") {
        sawRemote = true
      } else {
        sawLocal = true
      }
      if let prev = config.fingerprints[key] {
        if prev != fp {
          config.fingerprints[key] = fp
          dirty = true
          if let idx = config.mcps.firstIndex(where: { $0.name.lowercased() == key }) {
            config.mcps[idx].epoch += 1
            fputs(
              "[\(ts())] [preregister] auto-detected MCP change name=[\(config.mcps[idx].name)] epoch=\(config.mcps[idx].epoch)\n",
              stderr
            )
          }
        }
      } else {
        config.fingerprints[key] = fp
        dirty = true
      }
    }

    // Prune stale keys within the observed scope (local vs remote) so fingerprints never grow unbounded.
    let staleKeys = config.fingerprints.compactMap { key, val -> String? in
      guard !observedKeys.contains(key) else { return nil }
      let isRemote = val.hasPrefix("remote:")
      if isRemote && sawRemote { return key }
      if !isRemote && sawLocal { return key }
      return nil
    }
    for stale in staleKeys {
      config.fingerprints.removeValue(forKey: stale)
      dirty = true
    }

    if dirty {
      saveToDiskLocked()
    }
    lock.unlock()
    if dirty {
      notifyConfigChanged()
    }
  }

  // MARK: - Mention / Diff / Accounting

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

  /// Lightweight pre-check used by ApproverEngine to populate SendButtonGeometryCache.
  /// Returns true if pre-registration is enabled and at least one enabled MCP is missing or outdated
  /// for `conversationId` (always true for nil/new-chat when any MCP is enabled).
  func needsInjection(conversationId: String?) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    reloadIfChangedLocked()
    guard config.enabled else { return false }
    let enabledMcps = config.mcps.filter(\.enabled)
    guard !enabledMcps.isEmpty else { return false }
    if config.mode == .everySend {
      return true
    }
    guard let cid = conversationId, !cid.isEmpty else { return true }
    let convMap = config.conversations[cid] ?? [:]
    return enabledMcps.contains { (convMap[$0.name] ?? 0) < $0.epoch }
  }

  /// Compute which enabled MCPs still need pre-registration for `conversationId` given current draft `text`.
  /// Also returns MCPs the user already typed manually so callers can record them into epoch accounting.
  func evaluate(
    conversationId: String?,
    draftText: String
  ) -> (missing: [McpPreregisterEntry], manualMatches: [McpPreregisterEntry]) {
    lock.lock()
    defer { lock.unlock() }
    reloadIfChangedLocked()
    guard config.enabled else { return ([], []) }

    let convMap = conversationId.flatMap { config.conversations[$0] } ?? [:]
    let allNames = config.mcps.map(\.name) + config.discoveredRemoteMcps
    let alwaysInject = (config.mode == .everySend)
    var missing: [McpPreregisterEntry] = []
    var manualMatches: [McpPreregisterEntry] = []

    for entry in config.mcps where entry.enabled {
      let recordedEpoch = convMap[entry.name] ?? 0
      let mentionedInDraft = Self.textAlreadyMentions(
        draftText,
        mcpName: entry.name,
        allConfiguredNames: allNames
      )
      if mentionedInDraft {
        if recordedEpoch < entry.epoch {
          manualMatches.append(entry)
        }
        continue
      }
      if alwaysInject || recordedEpoch < entry.epoch {
        missing.append(entry)
      }
    }
    return (missing, manualMatches)
  }

  func formatPrefix(for entries: [McpPreregisterEntry]) -> String {
    guard !entries.isEmpty else { return "" }
    return entries.map { "@\(Self.cleanMcpName($0.name))" }.joined(separator: " ") + " "
  }

  /// Append missing `@MCP` mentions cleanly to the end of `draft` so Gemini's conversation
  /// timeline/summary shows the user's actual message text first.
  func appendMentions(to draft: String, entries: [McpPreregisterEntry]) -> String {
    guard !entries.isEmpty else { return draft }
    let mentions = entries.map { "@\(Self.cleanMcpName($0.name))" }.joined(separator: " ")
    guard let lastChar = draft.last else { return mentions }
    if lastChar.isWhitespace {
      return draft + mentions
    }
    return draft + " " + mentions
  }

  func activeDefaultPrefix() -> String {
    let snap = snapshot()
    guard snap.enabled else { return "" }
    return formatPrefix(for: snap.mcps.filter(\.enabled))
  }

  /// Leading-space suffix form (`" @MCP1 @MCP2"`) for prefill mode with caret placed at index 0,
  /// so the user's message text naturally stays at the front and the caret never touches `@`.
  func activeDefaultSuffix() -> String {
    let snap = snapshot()
    guard snap.enabled else { return "" }
    let enabled = snap.mcps.filter(\.enabled)
    guard !enabled.isEmpty else { return "" }
    return " " + enabled.map { "@\(Self.cleanMcpName($0.name))" }.joined(separator: " ")
  }

  func markInjected(conversationId: String, entries: [McpPreregisterEntry]) {
    guard !conversationId.isEmpty, !entries.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    reloadIfChangedLocked()
    var convMap = config.conversations[conversationId] ?? [:]
    var changed = false
    for entry in entries {
      let prev = convMap[entry.name] ?? 0
      if prev < entry.epoch {
        convMap[entry.name] = entry.epoch
        changed = true
      }
    }
    if changed {
      config.conversations[conversationId] = convMap
      config.conversationUpdatedAt[conversationId] = Date().timeIntervalSince1970
      saveToDiskLocked()
    }
  }

  /// Clear recorded MCP registration epochs for a single conversation (e.g. after context compaction)
  /// so the next message in this conversation re-attaches all enabled MCPs.
  @discardableResult
  func invalidateConversation(_ conversationId: String) -> Bool {
    guard !conversationId.isEmpty else { return false }
    lock.lock()
    reloadIfChangedLocked()
    let removedConv = config.conversations.removeValue(forKey: conversationId) != nil
    let removedTs = config.conversationUpdatedAt.removeValue(forKey: conversationId) != nil
    let changed = removedConv || removedTs
    if changed {
      saveToDiskLocked()
    }
    lock.unlock()
    if changed {
      fputs("[\(ts())] [preregister] invalidated conv=\(conversationId)\n", stderr)
      notifyConfigChanged()
    }
    return changed
  }
}
