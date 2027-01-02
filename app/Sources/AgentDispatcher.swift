import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import Darwin

// MARK: - Native Subagent AX Primitives (dispatch / send / delete / probe / stop)

struct AgentDispatchResult: Codable {
  let ok: Bool
  let conv_id: String
  let title: String
  let injected_mcps: [String]
  let model_note: String
  var available_models: [String] = []
  let message: String
}

struct AgentModelsResult: Codable {
  let ok: Bool
  let current_model: String
  let available_models: [String]
  let message: String
}

struct AgentActionResult: Codable {
  let ok: Bool
  let conv_id: String
  let status: String
  let message: String
}

struct AgentProbeResult: Codable {
  let ok: Bool
  let conv_id: String
  let exists: Bool
  let state: String // "running" | "needs_attention" | "ready" | "idle" | "missing" | "error"
  let selected: Bool
  let label: String
  let message: String
  var has_reply: Bool? = nil
  var failed_turn: Bool? = nil
}

enum AgentDispatcher {
  private static let localBridgeMcpName = "Gemini Shell Bridge"

  // MARK: - Window & Sidebar Lookup Helpers

  private static func isAuxiliaryPopup(_ win: AXUIElement) -> Bool {
    AXSupport.findFirst(in: win, maxNodes: 100) { el in
      let id = AXSupport.axId(el)
      return id == "custom_mcp_app_link_tab"
        || id == "custom_mcp_url_text_field"
        || id == "custom_mcp_consent_checkbox"
        || id == "custom_mcp_review_save_button"
    } != nil
  }

  static func findMainWindow(for pid: pid_t) -> AXUIElement? {
    let wins = AXSupport.axWindows(pid: pid)
    for win in wins where !isAuxiliaryPopup(win) {
      if AXSupport.findOutlineShallow(in: win) != nil
        || AXSupport.findSidebarToggle(in: win) != nil
        || AXSupport.findInChatAreaPruned(in: win, maxNodes: 180, matching: {
          AXSupport.axRole($0) == (kAXTextAreaRole as String)
        }) != nil {
        return win
      }
    }
    return wins.first(where: { !isAuxiliaryPopup($0) })
  }

  static func findGeminiMainWindow() -> (pid: pid_t, app: NSRunningApplication, window: AXUIElement)? {
    let pids = findGeminiPIDs()
    for pid in pids {
      guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
        continue
      }
      if let win = findMainWindow(for: pid) {
        return (pid, app, win)
      }
    }
    return nil
  }

  static func findConversationButton(
    convId: String,
    in window: AXUIElement,
    allowScrollTopRetry: Bool = false,
    scrollHint: Double? = nil,
    allowScrollSearch: Bool = false
  ) -> AXUIElement? {
    switch findConversationButtonDetailed(
      convId: convId,
      in: window,
      allowScrollTopRetry: allowScrollTopRetry,
      scrollHint: scrollHint,
      allowScrollSearch: allowScrollSearch
    ) {
    case .found(let btn): return btn
    case .notFoundExhaustive, .notFoundIncomplete: return nil
    }
  }

  private enum ConversationButtonLookup {
    case found(AXUIElement)
    case notFoundExhaustive
    case notFoundIncomplete
  }

  private static func findConversationButtonDetailed(
    convId: String,
    in window: AXUIElement,
    allowScrollTopRetry: Bool = false,
    scrollHint: Double? = nil,
    allowScrollSearch: Bool = false
  ) -> ConversationButtonLookup {
    guard convId.hasPrefix("sidebar.conversation.") else { return .notFoundIncomplete }
    func scanVisible() -> (outlinePresent: Bool, button: AXUIElement?) {
      guard let outline = AXSupport.findOutlineShallow(in: window) else { return (false, nil) }
      for row in AXSupport.axVisibleRows(outline) {
        if let btn = AXSupport.findFirst(in: row, maxNodes: 16, matching: {
          AXSupport.axRole($0) == (kAXButtonRole as String) && AXSupport.axId($0) == convId
        }) {
          return (true, btn)
        }
      }
      return (true, nil)
    }
    let initialScan = scanVisible()
    if let hit = initialScan.button { return .found(hit) }
    guard initialScan.outlinePresent else { return .notFoundIncomplete }

    if allowScrollSearch {
      guard let outline = AXSupport.findOutlineShallow(in: window) else { return .notFoundIncomplete }
      let rawVisCount = AXSupport.axVisibleRows(outline).count
      let knownTotalRows = AXSupport.sidebarOutlineRowCount(in: window)
      if let total = knownTotalRows, rawVisCount > 0, total <= rawVisCount {
        return .notFoundExhaustive
      }
      let visCount = max(1, rawVisCount)

      let currentScroll = AXSupport.sidebarVerticalScrollValue(in: window)
      var triedPositions: [Double] = []
      if let cur = currentScroll {
        triedPositions.append(cur)
      }
      func shouldTry(_ p: Double) -> Bool {
        !triedPositions.contains(where: { abs($0 - p) < 0.006 })
      }
      if let hint = scrollHint {
        let offsets: [Double] = [0.0, -0.05, 0.05, -0.12, 0.12, -0.22, 0.22]
        for delta in offsets {
          let pos = min(1.0, max(0.0, hint + delta))
          guard shouldTry(pos) else { continue }
          if AXSupport.setSidebarVerticalScrollValue(pos, in: window) {
            usleep(45_000)
            let s = scanVisible()
            if let hit = s.button { return .found(hit) }
            guard s.outlinePresent else { return .notFoundIncomplete }
            triedPositions.append(pos)
          }
        }
      }
      // Fallback sweep across the sidebar vertical scrollbar in overlapping steps.
      // When hint was in the lower half, sweep bottom-up (1.0 -> 0.0) so shifted bottom rows are found immediately.
      let totalRows = knownTotalRows ?? (visCount * 4)
      let step: Double
      if totalRows > visCount {
        step = max(0.04, min(0.18, Double(max(1, visCount - 2)) / Double(max(1, totalRows - visCount))))
      } else {
        step = 0.25
      }
      let sweepBottomUp = (scrollHint ?? currentScroll ?? 0.0) >= 0.5
      var pos = sweepBottomUp ? 1.0 : 0.0
      var iterations = 0
      var sweepAllScrollsOk = true
      var scrollSucceededCount = 0
      var reachedOppositeEnd = false
      while iterations < 48 {
        iterations += 1
        if shouldTry(pos) {
          if AXSupport.setSidebarVerticalScrollValue(pos, in: window) {
            scrollSucceededCount += 1
            usleep(45_000)
            let s = scanVisible()
            if let hit = s.button { return .found(hit) }
            if !s.outlinePresent {
              sweepAllScrollsOk = false
              break
            }
            triedPositions.append(pos)
          } else {
            sweepAllScrollsOk = false
          }
        }
        if sweepBottomUp {
          if pos <= 0.0 {
            reachedOppositeEnd = true
            break
          }
          pos = max(0.0, pos - step)
        } else {
          if pos >= 1.0 {
            reachedOppositeEnd = true
            break
          }
          pos = min(1.0, pos + step)
        }
      }
      return (sweepAllScrollsOk && reachedOppositeEnd && scrollSucceededCount > 0)
        ? .notFoundExhaustive
        : .notFoundIncomplete
    }

    if allowScrollTopRetry {
      AXSupport.scrollSidebarOutlineToTopSilently(window: window)
      usleep(120_000)
      let s = scanVisible()
      if let hit = s.button { return .found(hit) }
      if !s.outlinePresent { return .notFoundIncomplete }
    }
    return isSidebarFullyVisible(in: window) ? .notFoundExhaustive : .notFoundIncomplete
  }

  private static func findComposer(in window: AXUIElement) -> AXUIElement? {
    AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      guard AXSupport.axRole(el) == (kAXTextAreaRole as String) else { return false }
      return isComposerDescription(AXSupport.axDesc(el)) || AXSupport.axEnabled(el)
    }
  }

  private static func findSendButton(in window: AXUIElement) -> AXUIElement? {
    if let byId = AXSupport.findInChatAreaPruned(in: window, maxNodes: 260, matching: {
      AXSupport.axId($0) == "send_button"
    }) {
      return byId
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
      let lbl = AXSupport.axLabel(el).lowercased()
      return lbl == "提交" || lbl == "发送" || lbl == "submit" || lbl == "send"
    }
  }

  private static func findStopButton(in window: AXUIElement) -> AXUIElement? {
    if let scoped = SafeTurnDispatcher.findStopButton(in: window) {
      return scoped
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 600) { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
      let id = AXSupport.axId(el).lowercased()
      if id.contains("stop") { return true }
      let lbl = AXSupport.axLabel(el).lowercased()
      return lbl == "停止"
        || lbl == "停止回答"
        || lbl == "停止生成"
        || lbl == "stop"
        || lbl == "stop generating"
        || lbl == "stop response"
    }
  }

  private static func selectTaskModeIfAvailable(in window: AXUIElement) {
    guard let assignBtn = AXSupport.findInChatAreaPruned(in: window, maxNodes: 220, matching: {
      AXSupport.axId($0) == "chat-input-mode-assign"
    }) else {
      return
    }
    if !AXSupport.axBool(assignBtn, kAXSelectedAttribute as String)
        && AXSupport.axValueStr(assignBtn) != "1" {
      _ = AXUIElementPerformAction(assignBtn, kAXPressAction as CFString)
      usleep(180_000)
    }
  }

  // MARK: - Zero-Popup Model Selector (AXMenuBar "Next Model" Cycling)

  /// Climb up to 3 ancestor containers from `composer` (stopping before window/split/scroll roots)
  /// to isolate the compact composer bar (~15-30 nodes) without touching chat history.
  static func composerContainer(for composer: AXUIElement) -> AXUIElement? {
    var container: AXUIElement? = parentOf(composer)
    for _ in 0..<2 {
      guard let cur = container, let up = parentOf(cur) else { break }
      let role = AXSupport.axRole(up)
      if role == "AXWindow" || role == "AXSplitGroup" || role == "AXScrollArea" {
        break
      }
      container = up
    }
    return container
  }

  static func isModelSelectorElement(_ el: AXUIElement) -> Bool {
    let (role, id) = AXSupport.axRoleAndId(el)
    return isModelSelectorElement(el, role: role, id: id)
  }

  static func isModelSelectorElement(_ el: AXUIElement, role: String, id: String) -> Bool {
    if id == "tab_stop_model_selector" {
      return true
    }
    guard role == (kAXButtonRole as String)
      || role == (kAXPopUpButtonRole as String)
      || role == (kAXMenuButtonRole as String) else {
      return false
    }
    let lex = GeminiLexicon.shared.current
    let desc = AXSupport.axDesc(el)
    if GeminiLexicon.containsAny(desc, terms: lex.modelSelectorDescTerms) {
      return true
    }
    let help = attr(el, kAXHelpAttribute)
    if GeminiLexicon.containsAny(help, terms: lex.nextModelTooltipTerms) {
      return true
    }
    return false
  }

  static func findModelSelectorButton(near composer: AXUIElement) -> AXUIElement? {
    guard let container = composerContainer(for: composer) else { return nil }
    return findModelSelectorButtonReverse(in: container, maxNodes: 60)
  }

  private static func findModelSelectorButtonReverse(in root: AXUIElement, maxNodes: Int = 180) -> AXUIElement? {
    var visited = 0
    func dfs(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
      if visited >= maxNodes || depth > 28 { return nil }
      visited += 1
      let (role, id) = AXSupport.axRoleAndId(el)
      if depth > 0 {
        if role == "AXOutline"
          || role == "AXMenuBar"
          || role == "AXToolbar"
          || role == "AXScrollBar"
          || role == "AXSplitter"
          || id.hasPrefix("sidebar.") {
          return nil
        }
        if isModelSelectorElement(el, role: role, id: id) {
          return el
        }
        if role == "AXStaticText" || role == "AXImage" || role == "AXButton" || role == "AXTextField" || role == "AXCheckBox" {
          return nil
        }
      }
      for child in AXSupport.axChildren(el).reversed() {
        if visited >= maxNodes { return nil }
        if let hit = dfs(child, depth + 1) { return hit }
      }
      return nil
    }
    return dfs(root, 0)
  }

  private static func findModelSelectorButton(in window: AXUIElement) -> AXUIElement? {
    if let hit = findModelSelectorButtonReverse(in: window, maxNodes: 180) {
      return hit
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      isModelSelectorElement(el)
    }
  }

  static func extractModelName(from button: AXUIElement) -> String {
    let candidates = [AXSupport.axDesc(button), AXSupport.axTitle(button), AXSupport.axValueStr(button)]
    guard let firstNonEmpty = candidates.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
      return ""
    }
    var text = firstNonEmpty.trimmingCharacters(in: .whitespacesAndNewlines)
    let lex = GeminiLexicon.shared.current

    // Dynamically strip localized prefix/suffix around "%@" from MODEL_SELECTOR_CHOOSE_MODEL.
    for tpl in lex.modelSelectorChooseTemplates {
      let parts = tpl.components(separatedBy: "%@")
      guard parts.count == 2 else { continue }
      let prefix = parts[0]
      let suffix = parts[1]
      let matchesPrefix = prefix.isEmpty || text.lowercased().hasPrefix(prefix.lowercased())
      let matchesSuffix = suffix.isEmpty || text.lowercased().hasSuffix(suffix.lowercased())
      if matchesPrefix && matchesSuffix && !(prefix.isEmpty && suffix.isEmpty) {
        var stripped = text
        if !prefix.isEmpty {
          stripped = String(stripped.dropFirst(prefix.count))
        }
        if !suffix.isEmpty {
          stripped = String(stripped.dropLast(suffix.count))
        }
        let clean = stripped.trimmingCharacters(in: CharacterSet(charactersIn: " ,，:：-–—\t\n"))
        if !clean.isEmpty {
          return clean
        }
      }
    }

    // Static fallback suffixes for en / zh_CN.
    let fallbackSuffixes = ["，选择模型", ", 选择模型", "，Select model", ", Select model", "选择模型", "Select model"]
    for suffix in fallbackSuffixes {
      if text.lowercased().hasSuffix(suffix.lowercased()) {
        text = String(text.dropLast(suffix.count))
        break
      }
    }
    return text.trimmingCharacters(in: CharacterSet(charactersIn: " ,，:：-–—\t\n"))
  }

  static func readCurrentModelName(near composer: AXUIElement, in window: AXUIElement) -> String {
    if let btn = findModelSelectorButton(near: composer) {
      let name = extractModelName(from: btn)
      if !name.isEmpty { return name }
    }
    return readCurrentModelName(in: window)
  }

  static func readCurrentModelName(in window: AXUIElement) -> String {
    guard let btn = findModelSelectorButton(in: window) else { return "" }
    return extractModelName(from: btn)
  }

  private static func findNewChatMenuItem(pid: pid_t) -> AXUIElement? {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.8)
    var menuBarRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
          let barRef = menuBarRef,
          CFGetTypeID(barRef) == AXUIElementGetTypeID() else {
      return nil
    }
    let menuBar = unsafeBitCast(barRef, to: AXUIElement.self)
    let lex = GeminiLexicon.shared.current
    let deadline = Date().addingTimeInterval(1.5)

    var queue: [(el: AXUIElement, depth: Int)] = [(menuBar, 0)]
    var head = 0
    var visited = 0
    let maxNodes = 420
    let maxDepth = 6

    while head < queue.count && visited < maxNodes && Date() < deadline {
      let (cur, depth) = queue[head]
      head += 1
      visited += 1
      AXUIElementSetMessagingTimeout(cur, 0.4)

      let title = AXSupport.axTitle(cur)
      if AXSupport.axRole(cur) == (kAXMenuItemRole as String) &&
         AXSupport.axEnabled(cur) &&
         !title.isEmpty &&
         GeminiLexicon.matchesButtonLabel(title, in: lex.sidebarNewChatLabels) {
        return cur
      }
      guard depth < maxDepth else { continue }
      for child in AXSupport.axChildren(cur) {
        queue.append((child, depth + 1))
      }
    }
    return nil
  }

  private static func findNextModelMenuItem(pid: pid_t) -> AXUIElement? {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.8)
    var menuBarRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
          let barRef = menuBarRef else {
      return nil
    }
    let menuBar = barRef as! AXUIElement
    let lex = GeminiLexicon.shared.current

    var queue: [(el: AXUIElement, depth: Int)] = [(menuBar, 0)]
    var head = 0
    var visited = 0
    let maxNodes = 420
    let maxDepth = 6

    while head < queue.count && visited < maxNodes {
      let (cur, depth) = queue[head]
      head += 1
      visited += 1

      let title = AXSupport.axTitle(cur)
      if !title.isEmpty && GeminiLexicon.matchesButtonLabel(title, in: lex.nextModelMenuLabels) {
        return cur
      }
      guard depth < maxDepth else { continue }
      for child in AXSupport.axChildren(cur) {
        queue.append((child, depth + 1))
      }
    }
    return nil
  }

  private static func modelNameMatchesExact(_ actual: String, target: String) -> Bool {
    let a = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return !a.isEmpty && a == t
  }

  private static func modelNameMatches(_ actual: String, target: String) -> Bool {
    let a = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !a.isEmpty, !t.isEmpty else { return false }
    return a == t || a.contains(t) || t.contains(a)
  }

  private static func stepNextModel(
    window: AXUIElement,
    nextItem: AXUIElement,
    prevModel: String
  ) -> String? {
    AXUIElementSetMessagingTimeout(nextItem, 0.8)
    let err = AXUIElementPerformAction(nextItem, kAXPressAction as CFString)
    guard err == .success || err.rawValue == -25200 || err.rawValue == -25205 else {
      return nil
    }
    return AXSupport.waitFor(timeout: 0.9, pollMs: 20) { () -> String? in
      let now = readCurrentModelName(in: window)
      return (!now.isEmpty && now != prevModel) ? now : nil
    }
  }

  @discardableResult
  static func restoreModel(_ targetModel: String, in window: AXUIElement, pid: pid_t) -> Bool {
    let trimmed = targetModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    var cur = readCurrentModelName(in: window)
    guard !cur.isEmpty else { return false }
    if cur == trimmed { return true }
    guard let nextItem = findNextModelMenuItem(pid: pid) else { return false }
    let startCur = cur
    for _ in 0..<8 {
      guard let nxt = stepNextModel(window: window, nextItem: nextItem, prevModel: cur) else {
        break
      }
      cur = nxt
      if nxt == trimmed { return true }
      if nxt == startCur { break }
    }
    return cur == trimmed
  }

  private static func trySelectModel(
    _ requestedModel: String,
    in window: AXUIElement,
    pid: pid_t
  ) -> (note: String, seen: [String], previousModel: String?) {
    let target = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return ("", [], nil) }

    let startModel = readCurrentModelName(in: window)
    guard !startModel.isEmpty else {
      return ("model_selector_not_found", [], nil)
    }
    if modelNameMatchesExact(startModel, target: target) {
      return ("already:\(startModel)", [startModel], nil)
    }
    guard let nextItem = findNextModelMenuItem(pid: pid) else {
      if modelNameMatches(startModel, target: target) {
        return ("already:\(startModel)", [startModel], nil)
      }
      return ("next_model_menu_not_found", [startModel], nil)
    }

    var seen: [String] = [startModel]
    var cur = startModel
    var firstPartialMatch: String? = modelNameMatches(startModel, target: target) ? startModel : nil
    for _ in 0..<8 {
      guard let nxt = stepNextModel(window: window, nextItem: nextItem, prevModel: cur) else {
        break
      }
      if !seen.contains(nxt) { seen.append(nxt) }
      cur = nxt
      if modelNameMatchesExact(nxt, target: target) {
        return ("selected:\(nxt)", seen, startModel)
      }
      if firstPartialMatch == nil && modelNameMatches(nxt, target: target) {
        firstPartialMatch = nxt
      }
      if nxt == startModel {
        break
      }
    }

    // No exact match found; fall back to first partial match if any.
    if let partial = firstPartialMatch {
      if partial == startModel {
        if cur != startModel {
          restoreModel(startModel, in: window, pid: pid)
        }
        return ("already:\(startModel)", seen, nil)
      }
      if cur != partial {
        restoreModel(partial, in: window, pid: pid)
      }
      return ("selected:\(partial)", seen, startModel)
    }

    // Target not found after cycling: roll back cleanly to startModel.
    if cur != startModel {
      restoreModel(startModel, in: window, pid: pid)
    }
    return ("model_not_found:\(target)(available:\(seen.joined(separator: ",")))", seen, nil)
  }

  /// Persist discovered available models into `agent-config.json` atomically without clobbering other keys.
  static func persistAvailableModels(_ models: [String]) {
    var cleaned: [String] = []
    var seen = Set<String>()
    for raw in models {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if seen.insert(trimmed.lowercased()).inserted {
        cleaned.append(trimmed)
      }
    }
    guard !cleaned.isEmpty else { return }
    let dataDir = resolveDataDir()
    let cfgPath = dataDir + "/agent-config.json"
    var obj: [String: Any] = [:]
    if let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
       let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      obj = existing
    }
    obj["available_models"] = cleaned
    if obj["version"] == nil { obj["version"] = 1 }
    try? FileManager.default.createDirectory(
      atPath: dataDir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
      return
    }
    writePrivateAtomic(data: out, to: URL(fileURLWithPath: cfgPath), in: dataDir, tmpPrefix: ".agent-config")
  }

  /// Zero-popup scan of all available models in Gemini Mac App via AXMenuBar "Next Model",
  /// always restoring the original model before returning.
  static func scanAvailableModels(persistToConfig: Bool = false) -> AgentModelsResult {
    guard AXIsProcessTrusted() else {
      return AgentModelsResult(
        ok: false, current_model: "", available_models: [],
        message: "Accessibility permission not granted for GeminiShellBridge.app"
      )
    }
    guard let (pid, _, window) = findGeminiMainWindow() else {
      return AgentModelsResult(
        ok: false, current_model: "", available_models: [],
        message: "Gemini Mac App is not running or has no open window"
      )
    }
    guard UiAutomationLock.shared.acquire(timeout: 25.0, reason: "agent_models") else {
      return AgentModelsResult(
        ok: false, current_model: "", available_models: [],
        message: "Timed out waiting for Gemini UI automation lock"
      )
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.2)
    let startModel = readCurrentModelName(in: window)
    guard !startModel.isEmpty else {
      return AgentModelsResult(
        ok: false, current_model: "", available_models: [],
        message: "Model selector not found in current Gemini window"
      )
    }
    guard let nextItem = findNextModelMenuItem(pid: pid) else {
      let single = [startModel]
      if persistToConfig { persistAvailableModels(single) }
      return AgentModelsResult(
        ok: true, current_model: startModel, available_models: single,
        message: "next_model_menu_not_found"
      )
    }

    var seen: [String] = [startModel]
    var cur = startModel
    for _ in 0..<8 {
      guard let nxt = stepNextModel(window: window, nextItem: nextItem, prevModel: cur) else {
        break
      }
      cur = nxt
      if !seen.contains(nxt) {
        seen.append(nxt)
      }
      if nxt == startModel {
        break
      }
    }

    if cur != startModel {
      for _ in 0..<8 {
        guard let nxt = stepNextModel(window: window, nextItem: nextItem, prevModel: cur) else {
          break
        }
        cur = nxt
        if nxt == startModel { break }
      }
    }

    if persistToConfig {
      persistAvailableModels(seen)
    }
    return AgentModelsResult(
      ok: true,
      current_model: startModel,
      available_models: seen,
      message: "scanned \(seen.count) models"
    )
  }

  private static func buildPromptWithMentions(
    rawPrompt: String,
    explicitMcps: [String]?,
    autoMcp: Bool
  ) -> (prompt: String, injectedEntries: [McpPreregisterEntry]) {
    guard autoMcp else { return (rawPrompt, []) }

    let store = McpPreregisterStore.shared
    let snap = store.snapshot()
    var desired: [McpPreregisterEntry] = []
    var seen = Set<String>()

    func appendUnique(_ name: String) {
      let clean = McpPreregisterStore.cleanMcpName(name)
      guard !clean.isEmpty else { return }
      let key = clean.lowercased()
      guard seen.insert(key).inserted else { return }
      desired.append(McpPreregisterEntry(name: clean, enabled: true))
    }

    // Always guarantee local Gemini Shell Bridge is included for unsandboxed host workspace access.
    appendUnique(localBridgeMcpName)
    if let explicit = explicitMcps {
      for item in explicit {
        appendUnique(item)
      }
    } else if snap.enabled {
      for entry in snap.mcps where entry.enabled {
        appendUnique(entry.name)
      }
    }

    let allNames = snap.mcps.map(\.name) + snap.discoveredRemoteMcps + desired.map(\.name)
    var toInject: [McpPreregisterEntry] = []
    var toAccount: [McpPreregisterEntry] = []
    for entry in desired {
      toAccount.append(entry)
      if !McpPreregisterStore.textAlreadyMentions(rawPrompt, mcpName: entry.name, allConfiguredNames: allNames) {
        toInject.append(entry)
      }
    }

    if toInject.isEmpty {
      return (rawPrompt, toAccount)
    }
    let suffix = toInject.map { "@\($0.name)" }.joined(separator: " ")
    let trimmedEnd = rawPrompt.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
    if trimmedEnd.isEmpty {
      return (suffix, toAccount)
    }
    return ("\(trimmedEnd)\n\n\(suffix)", toAccount)
  }

  private static func writeComposerAndSend(
    window: AXUIElement,
    composer: AXUIElement,
    text: String
  ) -> Bool {
    AXUIElementSetMessagingTimeout(composer, 0.8)
    let setErr = AXUIElementSetAttributeValue(
      composer,
      kAXValueAttribute as CFString,
      text as CFTypeRef
    )
    guard setErr == .success else { return false }

    // Wait briefly for SwiftUI to enable send_button after AXValue update.
    let sendBtn = AXSupport.waitFor(timeout: 2.5, pollMs: 60) { () -> AXUIElement? in
      guard let btn = findSendButton(in: window), AXSupport.axEnabled(btn) else { return nil }
      return btn
    }
    guard let btn = sendBtn else { return false }

    for attempt in 0..<2 {
      AXUIElementSetMessagingTimeout(btn, 0.8)
      let pressErr = AXUIElementPerformAction(btn, kAXPressAction as CFString)
      let hardFail = pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205
      if !hardFail {
        // Confirm composer actually cleared (verifies message submission even on spurious -25200/-25205).
        let cleared = AXSupport.waitFor(timeout: 1.5, pollMs: 70) { () -> Bool? in
          let cur = AXSupport.axValueStr(composer).trimmingCharacters(in: .whitespacesAndNewlines)
          return cur.isEmpty ? true : nil
        }
        if cleared == true || pressErr == .success {
          return true
        }
      }
      if attempt == 0 {
        usleep(120_000)
      }
    }
    return false
  }

  // MARK: - Cross-Process Dispatch Queue Handoff

  private static let dispatchSavedViewMaxAgeSeconds: Double = 45.0
  private static let dispatchQueueStaleSeconds: Double = 60.0
  private static let dispatchQueueHandoffSpinMs: Int = 150
  private static let dispatchQueueHandoffPollUs: useconds_t = 25_000

  private static func dispatchQueueDirPath() -> String {
    resolveDataDir() + "/dispatch-queue"
  }

  private static func dispatchSavedViewFilePath() -> String {
    resolveDataDir() + "/dispatch-saved-view.json"
  }

  private static func ensureQueueDirectory(at path: String) -> Bool {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    if fm.fileExists(atPath: path, isDirectory: &isDir) {
      if !isDir.boolValue { return false }
    } else {
      do {
        try fm.createDirectory(
          atPath: path,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
      } catch {
        return false
      }
    }
    _ = Darwin.chmod(path, 0o700)
    return true
  }

  private static func isProcessAlive(_ pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    if Darwin.kill(pid, 0) == 0 {
      return true
    }
    return errno == EPERM
  }

  private static func parsePidFromTicketName(_ name: String) -> pid_t? {
    guard name.hasSuffix(".wait"), let dash = name.firstIndex(of: "-") else {
      return nil
    }
    let prefix = name[..<dash]
    guard let val = Int32(prefix), val > 0 else { return nil }
    return pid_t(val)
  }

  private static func registerDispatchQueueTicket() -> URL? {
    let dirPath = dispatchQueueDirPath()
    guard ensureQueueDirectory(at: dirPath) else { return nil }
    let pid = getpid()
    let name = "\(pid)-\(UUID().uuidString).wait"
    let dstURL = URL(fileURLWithPath: dirPath + "/" + name)
    let payload: [String: Any] = [
      "pid": Int(pid),
      "ts": Date().timeIntervalSince1970
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
    let ok = writePrivateAtomic(data: data, to: dstURL, in: dirPath, tmpPrefix: ".dispatch-wait")
    return ok ? dstURL : nil
  }

  private static func removeDispatchQueueTicket(_ ticketURL: URL?) {
    guard let url = ticketURL else { return }
    _ = Darwin.unlink(url.path)
  }

  /// Scans `DATA_DIR/dispatch-queue/`, removes stale (>60s) or dead-PID zombie tickets,
  /// and returns true if any *other* live queued waiter exists.
  private static func scanOtherLiveDispatchWaiters(excluding excludedName: String?) -> Bool {
    let dirPath = dispatchQueueDirPath()
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else { return false }
    let now = Date().timeIntervalSince1970
    var hasLiveOther = false

    for name in entries {
      let fullPath = dirPath + "/" + name
      let attrs = try? fm.attributesOfItem(atPath: fullPath)
      let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0.0
      let fileAge = mtime > 0.0 ? (now - mtime) : dispatchQueueStaleSeconds + 1.0

      if !name.hasSuffix(".wait") {
        if fileAge > dispatchQueueStaleSeconds {
          _ = Darwin.unlink(fullPath)
        }
        continue
      }

      if let excluded = excludedName, name == excluded {
        continue
      }

      var ticketTs = mtime
      var ticketPid = parsePidFromTicketName(name)
      if let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
         let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let ts = obj["ts"] as? Double {
          ticketTs = ts
        } else if let tsNum = obj["ts"] as? NSNumber {
          ticketTs = tsNum.doubleValue
        }
        if ticketPid == nil {
          if let p = obj["pid"] as? Int, p > 0 {
            ticketPid = pid_t(p)
          } else if let pNum = obj["pid"] as? NSNumber, pNum.int32Value > 0 {
            ticketPid = pid_t(pNum.int32Value)
          }
        }
      }

      let age = ticketTs > 0.0 ? (now - ticketTs) : fileAge
      let expired = age > dispatchQueueStaleSeconds || age < -dispatchQueueStaleSeconds
      let alive = ticketPid.map { isProcessAlive($0) } ?? false

      if expired || !alive {
        _ = Darwin.unlink(fullPath)
        continue
      }

      hasLiveOther = true
    }

    return hasLiveOther
  }

  /// Polls up to ~150ms for a back-to-back serial shell command or concurrent MCP waiter.
  /// Exits immediately as soon as a live waiter is detected.
  private static func hasLiveDispatchWaiter(
    excluding excludedName: String?,
    spinMs: Int = dispatchQueueHandoffSpinMs
  ) -> Bool {
    if scanOtherLiveDispatchWaiters(excluding: excludedName) {
      return true
    }
    guard spinMs > 0 else { return false }
    let deadline = Date().addingTimeInterval(Double(spinMs) / 1000.0)
    while Date() < deadline {
      usleep(dispatchQueueHandoffPollUs)
      if scanOtherLiveDispatchWaiters(excluding: excludedName) {
        return true
      }
    }
    return false
  }

  private static func serializeSavedView(_ view: SavedGeminiView) -> [String: Any] {
    switch view {
    case .connectors:
      return ["kind": "connectors"]
    case .newChat:
      return ["kind": "new_chat"]
    case .conversation(let id):
      return ["kind": "conversation", "id": id]
    case .unknown:
      return ["kind": "unknown"]
    }
  }

  private static func deserializeSavedView(_ raw: Any?) -> SavedGeminiView? {
    guard let dict = raw as? [String: Any],
          let kind = dict["kind"] as? String else {
      return nil
    }
    switch kind {
    case "connectors":
      return .connectors
    case "new_chat":
      return .newChat
    case "conversation":
      guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
      return .conversation(id: id)
    case "unknown":
      return .unknown
    default:
      return nil
    }
  }

  private static func clearDispatchSavedView() {
    _ = Darwin.unlink(dispatchSavedViewFilePath())
  }

  private static func acquireOrReuseDispatchSavedView(window: AXUIElement, pid: pid_t) -> SavedGeminiView {
    let dataDir = resolveDataDir()
    let path = dispatchSavedViewFilePath()
    let now = Date().timeIntervalSince1970

    if FileManager.default.fileExists(atPath: path) {
      var reused: SavedGeminiView? = nil
      if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
         let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let view = deserializeSavedView(obj["saved_view"]),
         let windowPidNum = obj["window_pid"] as? NSNumber,
         let tsNum = obj["ts"] as? NSNumber {
        let savedPid = pid_t(windowPidNum.int32Value)
        let age = now - tsNum.doubleValue
        if savedPid == pid && age >= -5.0 && age < dispatchSavedViewMaxAgeSeconds {
          reused = view
        }
      }
      if let valid = reused {
        return valid
      }
      // Corrupt, unparseable, expired, or window PID mismatch: unlink and re-capture.
      clearDispatchSavedView()
    }

    let captured = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    try? FileManager.default.createDirectory(
      atPath: dataDir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    _ = Darwin.chmod(dataDir, 0o700)
    let payload: [String: Any] = [
      "saved_view": serializeSavedView(captured),
      "ts": now,
      "window_pid": Int(pid)
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
      _ = writePrivateAtomic(
        data: data,
        to: URL(fileURLWithPath: path),
        in: dataDir,
        tmpPrefix: ".dispatch-saved-view"
      )
    }
    return captured
  }

  // MARK: - Core Operations

  static func dispatch(
    prompt: String,
    model: String = "",
    explicitMcps: [String]? = nil,
    autoMcp: Bool = true
  ) -> AgentDispatchResult {
    guard AXIsProcessTrusted() else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Accessibility permission not granted for GeminiShellBridge.app"
      )
    }
    guard let (pid, _, window) = findGeminiMainWindow() else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Gemini Mac App is not running or has no open window"
      )
    }
    let queueTicket = registerDispatchQueueTicket()
    defer { removeDispatchQueueTicket(queueTicket) }

    guard UiAutomationLock.shared.acquire(timeout: 60.0, reason: "agent_dispatch") else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Timed out waiting for Gemini UI automation lock"
      )
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    let savedView = acquireOrReuseDispatchSavedView(window: window, pid: pid)

    // Ensure sidebar is visible long enough to snapshot existingIds and capture the new conv_id.
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }

    defer {
      // Drop our own ticket before scanning so we hand off only to other live waiters.
      removeDispatchQueueTicket(queueTicket)
      let hasNextWaiter = hasLiveDispatchWaiter(excluding: queueTicket?.lastPathComponent)
      if !hasNextWaiter {
        AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
        clearDispatchSavedView()
      }
      if !hasNextWaiter, didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    // Leave Connectors/Settings detail pages cleanly if needed.
    if AXSupport.isOnConnectorsOrDetailPage(window: window) {
      if let back = AXSupport.findBackButton(in: window) {
        _ = AXUIElementPerformAction(back, kAXPressAction as CFString)
        usleep(250_000)
      }
    }

    // Scroll sidebar to top silently so newly created conversations always appear in visibleRows.
    AXSupport.scrollSidebarOutlineToTopSilently(window: window)
    usleep(80_000)
    let existingIds = AXSupport.collectVisibleConversationIds(in: window)

    // Open a brand-new clean conversation (zero folder dialog, zero slot reuse).
    // Retry briefly while SwiftUI finishes laying out sidebar/toolbar after scroll or view switch,
    // then fall back to Gemini's native File -> New Chat menu item via AXMenuBar.
    var newChatMisses = 0
    let newChatBtn = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { () -> AXUIElement? in
      if let btn = AXSupport.findNewChatButton(in: window) {
        return btn
      }
      newChatMisses += 1
      if newChatMisses == 2 && AXSupport.isSidebarVisible(in: window) {
        AXSupport.scrollSidebarOutlineToTopSilently(window: window)
      }
      return nil
    }
    var triggeredNewChat = false
    if let newBtn = newChatBtn {
      triggeredNewChat = AXUIElementPerformAction(newBtn, kAXPressAction as CFString) == .success
    }
    if !triggeredNewChat, let menuNewChat = findNewChatMenuItem(pid: pid) {
      AXUIElementSetMessagingTimeout(menuNewChat, 0.8)
      triggeredNewChat = AXUIElementPerformAction(menuNewChat, kAXPressAction as CFString) == .success
    }
    if !triggeredNewChat {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Failed to trigger Gemini 'New chat' action via AX"
      )
    }

    let defaultPrefix = McpPreregisterStore.shared.activeDefaultPrefix().trimmingCharacters(in: .whitespacesAndNewlines)
    let defaultSuffix = McpPreregisterStore.shared.activeDefaultSuffix().trimmingCharacters(in: .whitespacesAndNewlines)
    let composer = AXSupport.waitFor(timeout: 3.5, pollMs: 80) { () -> AXUIElement? in
      let curView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      if case .conversation = curView {
        // Still on an existing conversation; wait for Gemini to finish transitioning to New Chat.
        return nil
      }
      guard let c = findComposer(in: window) else { return nil }
      let curVal = AXSupport.axValueStr(c).trimmingCharacters(in: .whitespacesAndNewlines)
      let desc = AXSupport.axDesc(c)
      let emptyOrDefault = curVal.isEmpty
        || (!defaultPrefix.isEmpty && curVal == defaultPrefix)
        || (!defaultSuffix.isEmpty && curVal == defaultSuffix)
      if isNewTaskComposerDescription(desc) || (emptyOrDefault && curView == .newChat) {
        return c
      }
      return nil
    }
    guard let targetComposer = composer else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Timed out waiting for Gemini new-chat composer"
      )
    }

    selectTaskModeIfAvailable(in: window)
    let (modelNote, seenModels, previousModel) = trySelectModel(model, in: window, pid: pid)
    defer {
      // Restore the user's original global model selection before returning to savedView
      // so subagent --model overrides never leave Gemini's model selector changed.
      if let prev = previousModel {
        restoreModel(prev, in: window, pid: pid)
      }
    }

    // Re-locate composer after potential mode/model toggle.
    let activeComposer = findComposer(in: window) ?? targetComposer
    let (finalPrompt, accountedEntries) = buildPromptWithMentions(
      rawPrompt: prompt,
      explicitMcps: explicitMcps,
      autoMcp: autoMcp
    )

    guard writeComposerAndSend(window: window, composer: activeComposer, text: finalPrompt) else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "",
        injected_mcps: accountedEntries.map(\.name),
        model_note: modelNote,
        available_models: seenModels,
        message: "Failed to populate composer or press send button"
      )
    }

    // Capture the exact newly created sidebar conversation ID via set difference against existingIds.
    var capturedId = ""
    var capturedLabel = ""
    let captureDeadline = Date().addingTimeInterval(8.0)
    while Date() < captureDeadline {
      usleep(180_000)
      if case .conversation(let activeId) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window),
         !existingIds.contains(activeId) {
        capturedId = activeId
        if let btn = findConversationButton(convId: activeId, in: window) {
          capturedLabel = AXSupport.axLabel(btn)
        }
        break
      }
      let curIds = AXSupport.collectVisibleConversationIds(in: window)
      let diff = curIds.subtracting(existingIds)
      if !diff.isEmpty {
        // Prefer whichever new row is selected, otherwise take the first new row.
        var picked: String? = nil
        if let outline = AXSupport.findOutlineShallow(in: window) {
          for row in AXSupport.axVisibleRows(outline) {
            if let btn = AXSupport.findFirst(in: row, maxNodes: 16, matching: {
              AXSupport.axRole($0) == (kAXButtonRole as String) && diff.contains(AXSupport.axId($0))
            }) {
              let id = AXSupport.axId(btn)
              if AXSupport.isConversationRowSelected(btn) {
                picked = id
                capturedLabel = AXSupport.axLabel(btn)
                break
              }
              if picked == nil {
                picked = id
                capturedLabel = AXSupport.axLabel(btn)
              }
            }
          }
        }
        capturedId = picked ?? diff.sorted().first ?? ""
        break
      }
    }


    let ok = !capturedId.isEmpty
    return AgentDispatchResult(
      ok: ok,
      conv_id: capturedId,
      title: capturedLabel,
      injected_mcps: accountedEntries.map(\.name),
      model_note: modelNote,
      available_models: seenModels,
      message: ok ? "dispatched" : "message sent but timed out capturing new sidebar conv_id"
    )
  }

  static func sendFollowup(convId: String, prompt: String) -> AgentActionResult {
    guard AXIsProcessTrusted() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Accessibility not trusted")
    }
    guard convId.hasPrefix("sidebar.conversation.") else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Invalid conv_id")
    }
    guard let (pid, _, window) = findGeminiMainWindow() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Gemini window not found")
    }
    let queueTicket = registerDispatchQueueTicket()
    defer { removeDispatchQueueTicket(queueTicket) }

    guard UiAutomationLock.shared.acquire(timeout: 60.0, reason: "agent_dispatch") else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "UI lock busy")
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    let savedView = acquireOrReuseDispatchSavedView(window: window, pid: pid)
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }
    defer {
      // Drop our own ticket before scanning so we hand off only to other live waiters.
      removeDispatchQueueTicket(queueTicket)
      let hasNextWaiter = hasLiveDispatchWaiter(excluding: queueTicket?.lastPathComponent)
      if !hasNextWaiter {
        AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
        clearDispatchSavedView()
      }
      if !hasNextWaiter, didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    guard let convBtn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: true) else {
      return AgentActionResult(ok: false, conv_id: convId, status: "missing", message: "Conversation not found in sidebar")
    }
    let pressErr = AXUIElementPerformAction(convBtn, kAXPressAction as CFString)
    if pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205 {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Failed to select conversation (\(pressErr.rawValue))")
    }

    let composer = AXSupport.waitFor(timeout: 3.5, pollMs: 80) { () -> AXUIElement? in
      guard let btn = findConversationButton(convId: convId, in: window),
            AXSupport.isConversationRowSelected(btn) else {
        return nil
      }
      return findComposer(in: window)
    }

    guard let targetComposer = composer else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Timed out verifying target conversation selection before sending")
    }

    let sent = writeComposerAndSend(window: window, composer: targetComposer, text: prompt)
    return AgentActionResult(
      ok: sent,
      conv_id: convId,
      status: sent ? "sent" : "error",
      message: sent ? "follow-up sent" : "failed to send follow-up"
    )
  }

  private static func selectAndWaitConversation(
    convId: String,
    in window: AXUIElement,
    allowScrollSearch: Bool = true,
    timeout: TimeInterval = 2.0
  ) -> (found: Bool, selectedBtn: AXUIElement?) {
    guard let convBtn = findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: true,
      allowScrollSearch: allowScrollSearch
    ) else {
      return (false, nil)
    }
    if AXSupport.isConversationRowSelected(convBtn) {
      return (true, convBtn)
    }
    _ = AXUIElementPerformAction(convBtn, kAXPressAction as CFString)
    let confirmed: AXUIElement? = AXSupport.waitFor(timeout: timeout, pollMs: 80) {
      guard let fresh = findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) else {
        return nil
      }
      return AXSupport.isConversationRowSelected(fresh) ? fresh : nil
    }
    return (true, confirmed)
  }

  static func stopConversation(convId: String) -> AgentActionResult {
    guard AXIsProcessTrusted() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Accessibility not trusted")
    }
    guard convId.hasPrefix("sidebar.conversation.") else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Invalid conv_id")
    }
    guard let (_, _, window) = findGeminiMainWindow() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Gemini window not found")
    }
    guard UiAutomationLock.shared.acquire(timeout: 60.0, reason: "agent_dispatch") else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "UI lock busy")
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    var savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
      if savedView == .unknown {
        savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      }
    }
    let origScroll = AXSupport.sidebarVerticalScrollValue(in: window)
    defer {
      if let s = origScroll,
         let cur = AXSupport.sidebarVerticalScrollValue(in: window),
         abs(cur - s) > 0.005 {
        _ = AXSupport.setSidebarVerticalScrollValue(s, in: window)
      }
      if savedView != .conversation(id: convId) {
        AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
      }
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    let sel = selectAndWaitConversation(convId: convId, in: window, allowScrollSearch: true, timeout: 2.0)
    guard sel.found else {
      return AgentActionResult(ok: true, conv_id: convId, status: "missing", message: "Conversation already gone")
    }
    guard sel.selectedBtn != nil else {
      fputs("[\(ts())] [agent-stop] conv=\(convId) status=switch_failed ok=false\n", stderr)
      return AgentActionResult(ok: false, conv_id: convId, status: "switch_failed", message: "Failed to verify target conversation selection before stopping")
    }

    if let stopBtn = AXSupport.waitFor(timeout: 2.5, pollMs: 80, { findStopButton(in: window) }) {
      let err = AXUIElementPerformAction(stopBtn, kAXPressAction as CFString)
      let benignAxErr = (err == .success || err.rawValue == -25200 || err.rawValue == -25205)
      if benignAxErr {
        let gone = AXSupport.waitFor(timeout: 1.0, pollMs: 80) {
          findStopButton(in: window) == nil ? true : nil
        } ?? false
        if err == .success || gone {
          fputs("[\(ts())] [agent-stop] conv=\(convId) status=stopped ok=true axErr=\(err.rawValue) gone=\(gone)\n", stderr)
          return AgentActionResult(ok: true, conv_id: convId, status: "stopped", message: "Stopped active generation")
        }
      }
      fputs("[\(ts())] [agent-stop] conv=\(convId) status=stop_press_failed err=\(err.rawValue)\n", stderr)
      return AgentActionResult(ok: false, conv_id: convId, status: "stop_press_failed", message: "Failed to press stop button (err=\(err.rawValue))")
    }
    let freshBtn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: false)
    let stateLabel = freshBtn.map { AXSupport.axLabel($0) } ?? ""
    let stateLower = stateLabel.lowercased()
    if stateLabel.contains("进行中") || stateLower.contains("in progress") || stateLower.contains("working") || stateLower.contains("generating") {
      fputs("[\(ts())] [agent-stop] conv=\(convId) status=stop_not_found ok=false label=[\(stateLabel)]\n", stderr)
      return AgentActionResult(ok: false, conv_id: convId, status: "stop_not_found", message: "Stop button not found while conversation still appears running")
    }
    fputs("[\(ts())] [agent-stop] conv=\(convId) status=idle ok=true\n", stderr)
    return AgentActionResult(ok: true, conv_id: convId, status: "idle", message: "No active generation to stop")
  }

  // MARK: - Anti-Disturbance Gates & Human Adoption

  private static let mediaOrMeetingBundleIds: Set<String> = [
    "com.google.Chrome",
    "com.apple.Safari",
    "company.thebrowser.Browser",
    "org.mozilla.firefox",
    "com.microsoft.edgemac",
    "com.brave.Browser",
    "com.vivaldi.Vivaldi",
    "com.colliderli.iina",
    "org.videolan.vlc",
    "com.apple.QuickTimePlayerX",
    "com.firecore.infuse",
    "com.tencent.meeting",
    "us.zoom.xos",
    "com.microsoft.teams2",
    "com.electron.lark",
    "com.bytedance.feishu",
    "com.alibaba.DingTalkMac",
    "tv.danmaku.bili",
  ]

  private static let mediaOrMeetingBundleSegments: Set<String> = [
    "chrome", "safari", "firefox", "edge", "brave", "arc",
    "iina", "vlc", "quicktime", "meeting", "zoom", "teams",
    "feishu", "lark", "bilibili", "youtube",
  ]

  private static func resolveDataDir() -> String {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return custom
    }
    return NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
  }

  private static func readCleanupIdleSeconds() -> Double {
    let defaultIdle = 180.0
    let configPath = resolveDataDir() + "/agent-config.json"
    guard let cfgData = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
          let cfgObj = (try? JSONSerialization.jsonObject(with: cfgData)) as? [String: Any],
          let raw = cfgObj["cleanup_idle_seconds"] else {
      return defaultIdle
    }
    guard let num = raw as? NSNumber,
          CFGetTypeID(num) != CFBooleanGetTypeID() else {
      return defaultIdle
    }
    let val = num.doubleValue
    guard val.isFinite, val >= 0 else {
      return defaultIdle
    }
    return val
  }

  private static func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
      return false
    }
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
      return locked
    }
    if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber {
      return num.boolValue
    }
    return false
  }

  private static func isDefaultAudioOutputRunning() -> Bool {
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var deviceSize = UInt32(MemoryLayout<AudioObjectID>.size)
    var defaultOutputAddr = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    let devStatus = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &defaultOutputAddr,
      0,
      nil,
      &deviceSize,
      &deviceID
    )
    guard devStatus == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
      return false
    }
    var isRunning: UInt32 = 0
    var runningSize = UInt32(MemoryLayout<UInt32>.size)
    var runningAddr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    let runStatus = AudioObjectGetPropertyData(
      deviceID,
      &runningAddr,
      0,
      nil,
      &runningSize,
      &isRunning
    )
    guard runStatus == noErr else {
      return false
    }
    return isRunning != 0
  }

  private static func isMediaOrMeetingBundle(_ bundleId: String) -> Bool {
    if mediaOrMeetingBundleIds.contains(bundleId) {
      return true
    }
    let segments = bundleId.lowercased().split(separator: ".")
    return segments.contains { mediaOrMeetingBundleSegments.contains(String($0)) }
  }

  private static func isFrontmostAppFullscreen(pid: pid_t) -> Bool {
    guard let list = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]] else {
      return false
    }
    var bestRect: CGRect? = nil
    var bestArea: CGFloat = 0
    for info in list {
      guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid else { continue }
      guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
      guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: boundsDict),
            rect.width > 100, rect.height > 100 else { continue }
      let area = rect.width * rect.height
      if area > bestArea {
        bestArea = area
        bestRect = rect
      }
    }
    guard let winRect = bestRect else { return false }
    let screenFrames: [CGRect] = AXSupport.runOnMainSync {
      NSScreen.screens.map { $0.frame }
    }
    guard let primaryHeight = screenFrames.first(where: { $0.origin == .zero })?.height ?? screenFrames.first?.height else { return false }
    let winCenter = CGPoint(x: winRect.midX, y: winRect.midY)
    for sf in screenFrames {
      // Convert AppKit bottom-left frame to Quartz top-left coordinates for screen matching.
      let quartzFrame = CGRect(
        x: sf.minX,
        y: primaryHeight - sf.maxY,
        width: sf.width,
        height: sf.height
      )
      if quartzFrame.contains(winCenter) {
        return abs(winRect.width - sf.width) <= 6.0 && abs(winRect.height - sf.height) <= 6.0
      }
    }
    return false
  }

  /// 4-layer anti-disturbance gate for background context-menu deletion.
  /// Returns `(status, message)` when blocked, or `nil` when safe to proceed.
  static func checkBackgroundDeleteAllowed(
    geminiPid: pid_t? = nil,
    minIdleSeconds: Double? = nil
  ) -> (status: String, message: String)? {
    if isScreenLocked() {
      return ("skipped_locked", "Screen is locked; deferred background delete")
    }
    let frontApp = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication }
    let effectiveMinIdle = minIdleSeconds ?? readCleanupIdleSeconds()
    let idleSeconds = CGEventSource.secondsSinceLastEventType(
      .combinedSessionState,
      eventType: CGEventType(rawValue: ~0)!
    )
    let geminiFrontmost: Bool = {
      guard let front = frontApp else { return false }
      if let gPid = geminiPid, front.processIdentifier == gPid { return true }
      return front.bundleIdentifier == "com.google.GeminiMacOS"
    }()
    if geminiFrontmost {
      // Allow GC while Gemini is frontmost once the user has been idle past the configured threshold
      // (e.g. overnight / stepped away without locking screen); active selected chats remain protected.
      let foregroundIdleThreshold = effectiveMinIdle > 0 ? effectiveMinIdle : 60.0
      if idleSeconds < foregroundIdleThreshold {
        return (
          "skipped_foreground",
          String(
            format: "Gemini is frontmost and user active (idle %.1fs < %.1fs); deferred background delete",
            idleSeconds,
            foregroundIdleThreshold
          )
        )
      }
      return nil
    }
    if effectiveMinIdle > 0 {
      if idleSeconds < effectiveMinIdle {
        return (
          "skipped_user_active",
          String(format: "User active (idle %.1fs < %.1fs); deferred background delete", idleSeconds, effectiveMinIdle)
        )
      }
      if let front = frontApp {
        if isFrontmostAppFullscreen(pid: front.processIdentifier) {
          return ("skipped_fullscreen", "Frontmost app is fullscreen; deferred background delete")
        }
        if let bundleId = front.bundleIdentifier,
           isMediaOrMeetingBundle(bundleId),
           isDefaultAudioOutputRunning() {
          return ("skipped_media_active", "Audio active in \(bundleId); deferred background delete")
        }
      }
    }
    return nil
  }

  private static func restorePreviousFrontAppIfStolen(_ prevFrontApp: NSRunningApplication?) {
    guard let prev = prevFrontApp, !prev.isTerminated else { return }
    AXSupport.runOnMainSync {
      guard !prev.isTerminated,
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.google.GeminiMacOS" else {
        return
      }
      _ = prev.activate()
    }
  }

  private static let trackedTasksCacheLock = NSLock()
  private static var trackedTasksCacheMtime: (sec: Int, nsec: Int, size: Int64)? = nil
  private static var trackedTasksCacheIds: Set<String> = []

  /// Fast mtime-cached set of active, non-adopted GSB subagent conversation IDs (`sidebar.conversation.c_...`).
  static func trackedActiveSubagentConvIds() -> Set<String> {
    let tasksPath = resolveDataDir() + "/agent-tasks.json"
    let fd = Darwin.open(tasksPath, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else {
      trackedTasksCacheLock.lock()
      trackedTasksCacheMtime = nil
      trackedTasksCacheIds = []
      trackedTasksCacheLock.unlock()
      return []
    }
    var st = Darwin.stat()
    let statOk = (Darwin.fstat(fd, &st) == 0)
    Darwin.close(fd)
    guard statOk else { return [] }
    let sig = (sec: st.st_mtimespec.tv_sec, nsec: st.st_mtimespec.tv_nsec, size: Int64(st.st_size))

    trackedTasksCacheLock.lock()
    if let prev = trackedTasksCacheMtime, prev == sig {
      let cached = trackedTasksCacheIds
      trackedTasksCacheLock.unlock()
      return cached
    }
    trackedTasksCacheLock.unlock()

    var activeIds = Set<String>()
    if let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
       let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
       let tasks = root["tasks"] as? [String: [String: Any]] {
      for (_, entry) in tasks {
        let status = (entry["status"] as? String) ?? ""
        if status == "cleaned" { continue }
        if (entry["human_adopted"] as? Bool) == true { continue }
        if let cid = entry["conv_id"] as? String, cid.hasPrefix("sidebar.conversation.") {
          activeIds.insert(cid)
        }
      }
    }

    trackedTasksCacheLock.lock()
    trackedTasksCacheMtime = sig
    trackedTasksCacheIds = activeIds
    trackedTasksCacheLock.unlock()
    return activeIds
  }

  private static func isConversationHumanAdopted(convId: String) -> Bool {
    let tasksPath = resolveDataDir() + "/agent-tasks.json"
    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          let tasks = root["tasks"] as? [String: [String: Any]] else {
      return false
    }
    for (_, entry) in tasks {
      guard (entry["status"] as? String) != "cleaned" else { continue }
      guard (entry["conv_id"] as? String) == convId else { continue }
      if (entry["human_adopted"] as? Bool) == true {
        return true
      }
    }
    return false
  }

  /// Thread-safe adoption marker when a human sends a message inside a tracked subagent conversation.
  /// Acquires ONLY `agent-tasks.lock` — never call while holding `UiAutomationLock`.
  static func adoptConversationIfTracked(convId: String) {
    guard !convId.isEmpty else { return }
    let dataDir = resolveDataDir()
    let tasksPath = dataDir + "/agent-tasks.json"
    guard FileManager.default.fileExists(atPath: tasksPath) else { return }

    let lockPath = dataDir + "/agent-tasks.lock"
    let lockFd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lockFd >= 0 else { return }
    defer {
      _ = flock(lockFd, LOCK_UN)
      close(lockFd)
    }
    guard flock(lockFd, LOCK_EX) == 0 else { return }

    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          var root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          var tasks = root["tasks"] as? [String: [String: Any]] else {
      return
    }
    var changed = false
    for (tid, var entry) in tasks {
      guard (entry["status"] as? String) != "cleaned" else { continue }
      guard (entry["conv_id"] as? String) == convId else { continue }
      guard (entry["human_adopted"] as? Bool) != true else { continue }
      entry["human_adopted"] = true
      entry["cleanup_policy"] = "keep"
      entry["delete_after"] = NSNull()
      tasks[tid] = entry
      changed = true
      fputs("[\(ts())] [agent-adopt] user took over conv=\(convId) task=\(tid) -> policy=keep\n", stderr)
    }
    guard changed else { return }
    root["tasks"] = tasks
    guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
      return
    }
    writePrivateAtomic(data: out, to: URL(fileURLWithPath: tasksPath), in: dataDir)
  }

  /// Delete a single sidebar conversation by exact `sidebar.conversation.c_...` identifier via AXShowMenu.
  /// Safety invariants:
  /// - Rejects any non-`sidebar.conversation.` identifier (never fuzzy-matches by title).
  /// - Refuses to delete a row currently selected by the user unless `allowSelected` is explicitly true.
  static func deleteConversation(
    convId: String,
    allowSelected: Bool = false,
    allowForeground: Bool = false,
    acquireLock: Bool = true,
    respectIdle: Bool = false,
    restoreViewAfterDelete: Bool = true,
    restoreFrontAppAfterDelete: Bool = true,
    scrollHint: Double? = nil,
    allowScrollSearch: Bool = false,
    preResolvedWindow: (pid: pid_t, window: AXUIElement)? = nil,
    syncStore: Bool = true
  ) -> AgentActionResult {
    guard AXIsProcessTrusted() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Accessibility not trusted")
    }
    guard convId.hasPrefix("sidebar.conversation."), convId.count > "sidebar.conversation.".count else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Refused invalid conv_id")
    }
    if !allowForeground && isConversationHumanAdopted(convId: convId) {
      return AgentActionResult(
        ok: false,
        conv_id: convId,
        status: "skipped_adopted",
        message: "Conversation adopted by user; refused background delete"
      )
    }
    let pid: pid_t
    let window: AXUIElement
    if let pre = preResolvedWindow {
      pid = pre.pid
      window = pre.window
    } else if let found = findGeminiMainWindow() {
      pid = found.pid
      window = found.window
    } else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Gemini window not found")
    }
    if respectIdle && !allowForeground {
      if let blocked = checkBackgroundDeleteAllowed(geminiPid: pid) {
        return AgentActionResult(ok: false, conv_id: convId, status: blocked.status, message: blocked.message)
      }
    } else if !allowForeground && !allowSelected {
      let frontPid = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
      if frontPid == pid {
        return AgentActionResult(
          ok: false,
          conv_id: convId,
          status: "skipped_foreground",
          message: "Gemini is frontmost; deferred background delete"
        )
      }
    }
    if acquireLock {
      guard UiAutomationLock.shared.acquire(timeout: 60.0, reason: "agent_gc") else {
        return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "UI lock busy")
      }
    }
    defer {
      if acquireLock { UiAutomationLock.shared.release() }
    }
    // Re-check adoption/gate/foreground after acquiring lock to avoid TOCTOU interruption.
    if !allowForeground && isConversationHumanAdopted(convId: convId) {
      return AgentActionResult(
        ok: false,
        conv_id: convId,
        status: "skipped_adopted",
        message: "Conversation adopted by user; refused background delete"
      )
    }
    if respectIdle && !allowForeground {
      if let blocked = checkBackgroundDeleteAllowed(geminiPid: pid) {
        return AgentActionResult(ok: false, conv_id: convId, status: blocked.status, message: blocked.message)
      }
    } else if !allowForeground && !allowSelected {
      let frontPid = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
      if frontPid == pid {
        return AgentActionResult(
          ok: false,
          conv_id: convId,
          status: "skipped_foreground",
          message: "Gemini became frontmost; deferred background delete"
        )
      }
    }

    AXUIElementSetMessagingTimeout(window, 1.2)
    // Only capture active view when the caller actually needs restoreViewAfterDelete (avoids 160-node chat walk per item).
    let savedView: SavedGeminiView = restoreViewAfterDelete
      ? AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      : .unknown
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }
    defer {
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    let effectiveScrollHint = scrollHint ?? SessionStore.shared.scrollHint(for: convId)
    let lookup = findConversationButtonDetailed(
      convId: convId,
      in: window,
      allowScrollTopRetry: !allowScrollSearch,
      scrollHint: effectiveScrollHint,
      allowScrollSearch: allowScrollSearch
    )
    let convBtn: AXUIElement
    switch lookup {
    case .found(let btn):
      convBtn = btn
    case .notFoundExhaustive:
      if syncStore { SessionStore.shared.removeSessions(ids: [convId]) }
      return AgentActionResult(ok: true, conv_id: convId, status: "already_gone", message: "Conversation not in sidebar")
    case .notFoundIncomplete:
      return AgentActionResult(
        ok: false,
        conv_id: convId,
        status: "not_visible",
        message: "Conversation not found in visible sidebar rows (sidebar unavailable or scroll scan incomplete)"
      )
    }

    var targetBtn = convBtn
    if AXSupport.isConversationRowSelected(convBtn) {
      if !allowSelected {
        return AgentActionResult(
          ok: false,
          conv_id: convId,
          status: "skipped_selected",
          message: "Conversation is currently open/selected by the user; skipped"
        )
      }
      // Switch to New Chat first so we never delete an actively focused conversation underneath the user.
      if let newBtn = AXSupport.findNewChatButton(in: window) {
        _ = AXUIElementPerformAction(newBtn, kAXPressAction as CFString)
        usleep(200_000)
      }
      // Re-fetch button handle ONLY after a view adjustment actually occurred.
      guard let refreshedBtn = findConversationButton(
        convId: convId,
        in: window,
        allowScrollTopRetry: false,
        scrollHint: effectiveScrollHint,
        allowScrollSearch: allowScrollSearch
      ) else {
        if isSidebarFullyVisible(in: window) {
          if syncStore { SessionStore.shared.removeSessions(ids: [convId]) }
          return AgentActionResult(ok: true, conv_id: convId, status: "already_gone", message: "Conversation disappeared")
        }
        return AgentActionResult(
          ok: false,
          conv_id: convId,
          status: "not_visible",
          message: "Conversation no longer in top visible sidebar rows after view adjustment"
        )
      }
      targetBtn = refreshedBtn
    }

    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 1.2)
    let targetFrame = AXSupport.axFrame(targetBtn)

    // Fast O(1) stale-sheet check across Gemini windows before starting (never walks chat tree).
    let initialWins = AXSupport.axWindows(pid: pid)
    for root in (initialWins.isEmpty ? [window] : initialWins) {
      if let staleCancel = findDeleteSheetCancelButton(in: root, allowDeepFallback: false) {
        AXUIElementSetMessagingTimeout(staleCancel, 0.25)
        _ = AXUIElementPerformAction(staleCancel, kAXPressAction as CFString)
        usleep(100_000)
        break
      }
    }

    let prevFrontApp: NSRunningApplication? = restoreFrontAppAfterDelete ? AXSupport.runOnMainSync {
      guard let app = NSWorkspace.shared.frontmostApplication,
            app.bundleIdentifier != "com.google.GeminiMacOS" else {
        return nil
      }
      return app
    } : nil
    defer {
      if restoreFrontAppAfterDelete {
        restorePreviousFrontAppIfStolen(prevFrontApp)
      }
    }

    let preExistingMenuWinNumbers = currentPopupWindowNumbers(pid: pid)

    // Trigger native context menu on the exact sidebar conversation button.
    // Use a short 120ms messaging timeout on targetBtn because AppKit's AXShowMenu enters a
    // synchronous modal NSMenu tracking loop and returns -25204 on timeout even though the
    // popup menu is already visible on screen within ~25ms.
    AXUIElementSetMessagingTimeout(targetBtn, 0.12)
    var menuOpened = false
    var lastMenuErr: AXError = .success
    var openedMenu: AXUIElement? = nil
    for attempt in 0..<2 {
      lastMenuErr = AXUIElementPerformAction(targetBtn, "AXShowMenu" as CFString)
      if lastMenuErr == .success || lastMenuErr.rawValue == -25200 || lastMenuErr.rawValue == -25205 || lastMenuErr.rawValue == -25204 {
        menuOpened = true
        break
      }
      if let menu = AXSupport.waitFor(timeout: 0.35, pollMs: 25, {
        findOpenContextMenu(
          pid: pid,
          axApp: axApp,
          near: targetFrame,
          excludeWindowNumbers: preExistingMenuWinNumbers
        )
      }) {
        openedMenu = menu
        menuOpened = true
        break
      }
      if attempt == 0 {
        usleep(100_000)
      }
    }
    guard menuOpened else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "AXShowMenu failed (\(lastMenuErr.rawValue))")
    }

    // Locate the newly opened popup NSMenu (layer >= 100, near targetBtn) via AXUIElementCopyElementAtPosition
    // so we strictly inspect only this conversation's context menu and never touch the top menu bar.
    func extractDeleteItem(from menu: AXUIElement) -> AXUIElement? {
      for item in AXSupport.axChildren(menu) {
        guard AXSupport.axRole(item) == (kAXMenuItemRole as String) else { continue }
        let title = AXSupport.axTitle(item).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = title.lowercased()
        if title == "删除"
            || title == "删除对话"
            || title.hasPrefix("删除")
            || lower == "delete"
            || lower == "delete chat"
            || lower == "delete conversation"
            || lower.hasPrefix("delete ") {
          return item
        }
      }
      return nil
    }

    var deleteMenuItem: AXUIElement? = openedMenu.flatMap { extractDeleteItem(from: $0) }
    if deleteMenuItem == nil {
      deleteMenuItem = AXSupport.waitFor(timeout: 1.2, pollMs: 25) { () -> AXUIElement? in
        guard let menu = findOpenContextMenu(
          pid: pid,
          axApp: axApp,
          near: targetFrame,
          excludeWindowNumbers: preExistingMenuWinNumbers
        ) else {
          return nil
        }
        openedMenu = menu
        return extractDeleteItem(from: menu)
      }
    }

    guard let delItem = deleteMenuItem else {
      // Cancel the menu purely via AXCancel (never post a global HID Escape to the frontmost app).
      if let menu = openedMenu {
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      }
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Delete menu item did not appear")
    }

    AXUIElementSetMessagingTimeout(delItem, 0.25)
    let pressDelErr = AXUIElementPerformAction(delItem, kAXPressAction as CFString)
    if pressDelErr != .success && pressDelErr.rawValue != -25200 && pressDelErr.rawValue != -25205 && pressDelErr.rawValue != -25204 {
      if let menu = openedMenu {
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      }
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Failed to click Delete menu item (\(pressDelErr.rawValue))")
    }

    // Handle confirmation AXSheet (e.g. AXSheet -> action-button-1 "删除" / "Delete").
    // Keep polling lightweight (O(1) direct-child sheet check, 45-60ms cadence) so we don't choke
    // Gemini's main thread during sheet animation / backend RPC, and retry AXPress if the sheet
    // stayed open because the first press landed mid-slide-in animation.
    let confirmStart = Date()
    var loopDeadline = confirmStart.addingTimeInterval(3.2)
    var confirmPressAttempts = 0
    var retriedMenuDeletePress = false
    var lastConfirmPressAt = Date.distantPast
    var loopTick = 0
    var gone = false

    while Date() < loopDeadline {
      usleep(confirmPressAttempts == 0 ? 45_000 : 60_000)
      loopTick += 1
      let now = Date()
      let elapsed = now.timeIntervalSince(confirmStart)

      // Check if the row has already disappeared from the sidebar outline.
      if confirmPressAttempts > 0 || (loopTick % 4 == 0) {
        if findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) == nil {
          gone = true
          break
        }
      }

      // If no confirmation sheet has appeared after ~0.45s and the context menu is still open,
      // the first AXPress on the Delete menu item was likely dropped during an outgoing animation.
      // Retry pressing the Delete menu item once before continuing to wait for the confirmation sheet.
      if confirmPressAttempts == 0 && !retriedMenuDeletePress && elapsed >= 0.45 && elapsed < 1.1 {
        if let lingeringMenu = findOpenContextMenu(
          pid: pid,
          axApp: axApp,
          near: targetFrame,
          excludeWindowNumbers: preExistingMenuWinNumbers
        ), let retryDelItem = extractDeleteItem(from: lingeringMenu) {
          retriedMenuDeletePress = true
          AXUIElementSetMessagingTimeout(retryDelItem, 0.25)
          _ = AXUIElementPerformAction(retryDelItem, kAXPressAction as CFString)
        }
      }

      // Press confirm button on first appearance, and retry up to 3 times (320ms apart) if the
      // confirmation sheet is still present (e.g. first press dropped during sheet slide-in).
      let canTryConfirm = confirmPressAttempts == 0
        || (confirmPressAttempts < 3 && now.timeIntervalSince(lastConfirmPressAt) >= 0.32)
      if canTryConfirm {
        let appWins = AXSupport.axWindows(pid: pid)
        let roots = appWins.isEmpty ? [window] : appWins
        for root in roots {
          if let confirmBtn = findDeleteConfirmButton(in: root, allowDeepFallback: elapsed > 0.45),
             AXSupport.axEnabled(confirmBtn) {
            AXUIElementSetMessagingTimeout(confirmBtn, 0.25)
            _ = AXUIElementPerformAction(confirmBtn, kAXPressAction as CFString)
            confirmPressAttempts += 1
            lastConfirmPressAt = Date()
            let postPressDeadline = lastConfirmPressAt.addingTimeInterval(2.4)
            if postPressDeadline > loopDeadline {
              loopDeadline = postPressDeadline
            }
            break
          }
        }
      }

      // If no confirmation sheet appeared within 2.2s of pressing Delete in the context menu,
      // stop waiting early instead of burning a full double timeout.
      if confirmPressAttempts == 0 && elapsed >= 2.2 {
        break
      }
    }

    if !gone && findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) == nil {
      gone = true
    }

    if gone {
      // Wait for the outgoing AXSheet dismiss animation to complete before returning,
      // so the next item in a batch delete never collides with a still-closing sheet.
      let dismissDeadline = Date().addingTimeInterval(0.80)
      while Date() < dismissDeadline {
        let appWins = AXSupport.axWindows(pid: pid)
        let roots = appWins.isEmpty ? [window] : appWins
        let stillHasDialog = roots.contains {
          findDeleteDialogContainer(in: $0, allowDeepFallback: false) != nil
        }
        if !stillHasDialog { break }
        usleep(35_000)
      }
      usleep(80_000)
    } else {
      // Clean up any lingering delete confirmation sheet/dialog or context menu across all Gemini windows.
      var dismissedSheet = false
      for root in AXSupport.axWindows(pid: pid) + [window] {
        if let cancelBtn = findDeleteSheetCancelButton(in: root, allowDeepFallback: true) {
          _ = AXUIElementPerformAction(cancelBtn, kAXPressAction as CFString)
          usleep(100_000)
          dismissedSheet = true
          break
        }
      }
      if !dismissedSheet, let menu = findOpenContextMenu(
        pid: pid,
        axApp: axApp,
        near: targetFrame,
        excludeWindowNumbers: preExistingMenuWinNumbers
      ) {
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      }
    }

    if restoreViewAfterDelete, case .conversation(let origId) = savedView, origId != convId {
      AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
    }

    if gone && syncStore {
      SessionStore.shared.removeSessions(ids: [convId])
    }
    return AgentActionResult(
      ok: gone,
      conv_id: convId,
      status: gone ? "deleted" : "error",
      message: gone ? "deleted" : "conversation still present after delete attempt (confirmPresses=\(confirmPressAttempts))"
    )
  }

  private static func isSidebarFullyVisible(in window: AXUIElement) -> Bool {
    guard let outline = AXSupport.findOutlineShallow(in: window) else { return false }
    let visibleCount = AXSupport.axVisibleRows(outline).count
    var countRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(outline, "AXRowCount" as CFString, &countRef) == .success,
       let totalRows = countRef as? Int {
      return totalRows <= visibleCount
    }
    return false
  }

  private static func currentPopupWindowNumbers(pid: pid_t) -> Set<Int> {
    guard let winList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
      return []
    }
    var nums = Set<Int>()
    for info in winList {
      guard (info[kCGWindowOwnerPID as String] as? Int32) == pid,
            let layer = info[kCGWindowLayer as String] as? Int, layer >= 100,
            let num = info[kCGWindowNumber as String] as? Int else {
        continue
      }
      nums.insert(num)
    }
    return nums
  }

  private static func findOpenContextMenu(
    pid: pid_t,
    axApp: AXUIElement,
    near anchorFrame: CGRect?,
    excludeWindowNumbers: Set<Int>
  ) -> AXUIElement? {
    guard let winList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
      return nil
    }
    for info in winList {
      guard (info[kCGWindowOwnerPID as String] as? Int32) == pid,
            let layer = info[kCGWindowLayer as String] as? Int, layer >= 100,
            let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
            let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
            rect.width > 40, rect.height > 40 else {
        continue
      }
      if let num = info[kCGWindowNumber as String] as? Int, excludeWindowNumbers.contains(num) {
        continue
      }
      if let anchor = anchorFrame {
        let expanded = anchor.insetBy(dx: -360, dy: -260)
        if !expanded.intersects(rect) {
          continue
        }
      }
      let samplePoints = [
        CGPoint(x: rect.midX, y: rect.midY),
        CGPoint(x: rect.midX, y: rect.minY + min(24, rect.height * 0.25)),
        CGPoint(x: rect.midX, y: rect.maxY - min(24, rect.height * 0.25)),
      ]
      for pt in samplePoints {
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(axApp, Float(pt.x), Float(pt.y), &hit) == .success,
           let start = hit {
          var cur: AXUIElement? = start
          for _ in 0..<6 {
            guard let node = cur else { break }
            if AXSupport.axRole(node) == (kAXMenuRole as String) {
              return node
            }
            cur = parentOf(node)
          }
        }
      }
    }
    return nil
  }

  private static func findDeleteDialogContainer(in root: AXUIElement, allowDeepFallback: Bool = false) -> AXUIElement? {
    // Fast path 1: root itself is a modal dialog window (e.g. AXDialog / AXSystemDialog subrole).
    let rootRole = AXSupport.axRole(root)
    let rootSubrole = attr(root, kAXSubroleAttribute)
    if rootRole == (kAXSheetRole as String)
        || rootRole == "AXDialog"
        || rootSubrole == (kAXDialogSubrole as String)
        || rootSubrole == "AXSystemDialog" {
      return root
    }
    // Fast path 2: macOS attaches AXSheet directly under AXWindow (O(1), avoids walking chat nodes).
    for child in AXSupport.axChildren(root) {
      let role = AXSupport.axRole(child)
      if role == (kAXSheetRole as String) || role == "AXDialog" { return child }
      let subrole = attr(child, kAXSubroleAttribute)
      if subrole == (kAXDialogSubrole as String) || subrole == "AXSystemDialog" { return child }
    }
    guard allowDeepFallback else { return nil }
    // Shallow fallback without descending into chat messages or sidebar outline.
    return AXSupport.findFirst(in: root, maxNodes: 60, pruneOutline: true, pruneToolbar: true) { el in
      let role = AXSupport.axRole(el)
      if role == (kAXSheetRole as String) || role == "AXDialog" { return true }
      let subrole = attr(el, kAXSubroleAttribute)
      return subrole == (kAXDialogSubrole as String) || subrole == "AXSystemDialog"
    }
  }

  /// Only returns a Cancel button if the sheet/dialog is actually a delete confirmation dialog
  /// (verified by presence of a Delete confirm button inside the same dialog container).
  private static func findDeleteSheetCancelButton(in root: AXUIElement, allowDeepFallback: Bool = false) -> AXUIElement? {
    guard let dialog = findDeleteDialogContainer(in: root, allowDeepFallback: allowDeepFallback),
          findDeleteConfirmButton(in: dialog, allowDeepFallback: false) != nil else {
      return nil
    }
    return AXSupport.findFirst(in: dialog, maxNodes: 120) { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
      let lbl = AXSupport.axLabel(el).lowercased()
      return lbl == "取消" || lbl == "cancel"
    }
  }

  private static func findDeleteConfirmButton(in root: AXUIElement, allowDeepFallback: Bool = false) -> AXUIElement? {
    // Only search inside sheets, dialogs, or modal alert containers so we never click unrelated buttons.
    guard let dialog = findDeleteDialogContainer(in: root, allowDeepFallback: allowDeepFallback) else { return nil }

    if let primary = AXSupport.findFirst(in: dialog, maxNodes: 120, matching: { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
      let id = AXSupport.axId(el)
      if id == "action-button-1" {
        let lbl = AXSupport.axLabel(el).lowercased()
        return lbl.contains("删除") || lbl.contains("delete")
      }
      return false
    }) {
      return primary
    }

    return AXSupport.findFirst(in: dialog, maxNodes: 120) { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String), AXSupport.axEnabled(el) else { return false }
      let lbl = AXSupport.axLabel(el).trimmingCharacters(in: .whitespacesAndNewlines)
      let lower = lbl.lowercased()
      if lower.contains("取消") || lower.contains("cancel") { return false }
      return lbl == "删除" || lbl == "确认删除" || lower == "delete" || lower == "delete chat"
    }
  }

  private static func collapseWhitespace(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
  }

  private static func isPureThinkingOrChromeText(_ raw: String) -> Bool {
    let trimmed = collapseWhitespace(raw)
      .trimmingCharacters(in: CharacterSet(charactersIn: ".…·。!！:：-—"))
      .lowercased()
    if trimmed.isEmpty { return true }
    let exactIgnored: Set<String> = [
      "正在思考", "正在思考中", "思考中", "思考过程", "显示思考过程", "隐藏思考过程",
      "正在启动", "正在连接", "正在处理", "正在生成", "正在分析", "正在准备", "准备中", "请稍候",
      "thinking", "thought", "reasoning", "show thinking", "hide thinking",
      "starting", "connecting", "working on it", "loading", "preparing", "generating response", "analyzing",
      "接下来做什么？", "接下来做什么", "描述任务", "ask gemini", "describe your task", "what's next",
      "info", "查看备份", "view backup", "附加", "滚动至底部", "停止回答", "停止生成", "stop generating",
    ]
    if exactIgnored.contains(trimmed) { return true }
    if trimmed.count <= 40 {
      let prefixes = [
        "正在思考", "已思考", "思考用时", "thought for ", "thinking for ",
        "已为本次任务备份", "backed up files in the connected folder",
        "gemini 是一款 ai 工具", "gemini is an ai tool",
      ]
      if prefixes.contains(where: { trimmed.hasPrefix($0) }) { return true }
    }
    if trimmed.contains("gemini 是一款 ai 工具") || trimmed.contains("gemini is an ai tool") { return true }
    if trimmed.contains("已为本次任务备份关联文件夹中的文件") || trimmed.contains("backed up files in the connected folder") { return true }
    return false
  }

  private static func classifySidebarState(_ label: String) -> String {
    let lower = label.lowercased()
    if isNeedsAttentionSidebarLabel(label) {
      return "needs_attention"
    }
    if label.contains("进行中") || lower.contains("in progress") || lower.contains("working") || lower.contains("generating") {
      return "running"
    }
    if label.contains("准备就绪") || lower.contains("ready") {
      return "ready"
    }
    return "idle"
  }

  /// Depth-first read of the active conversation's chat area after `anchor`.
  /// Returns `(hasReply, failedTurn)` without mutating focus or sidebar state.
  static func inspectChatAfterAnchor(in window: AXUIElement, anchor: String, maxNodes: Int = 2400) -> (hasReply: Bool, failedTurn: Bool) {
    let normAnchor = collapseWhitespace(anchor)
    let composerRoot = SafeTurnDispatcher.findComposer(in: window).flatMap { composerContainer(for: $0) }
    var entries: [(depth: Int, role: String, id: String, text: String)] = []
    entries.reserveCapacity(240)
    var failedTurn = false

    // Iterative DFS preserves document top-to-bottom order so `anchorIdx` reliably splits prompt vs reply.
    var stack: [(el: AXUIElement, depth: Int)] = [(window, 0)]
    var visited = 0
    while let (cur, depth) = stack.popLast(), visited < maxNodes {
      visited += 1
      if let compRoot = composerRoot, CFEqual(cur, compRoot) {
        continue
      }
      let (role, id) = AXSupport.axRoleAndId(cur)
      if depth > 0 {
        if role == "AXOutline"
            || role == "AXMenuBar"
            || role == "AXToolbar"
            || role == "AXScrollBar"
            || role == "AXSplitter"
            || id.hasPrefix("sidebar.")
            || id == "chat.turnNavigationScrubber" {
          continue
        }
        if id == "chat.failedTurnErrorView" {
          failedTurn = true
          continue
        }
      }
      var text = ""
      if role == "AXStaticText" || role == "AXTextArea" || role == "AXHeading" || role == "AXLink" || role == "AXGroup" {
        let lbl = AXSupport.axLabel(cur)
        let val = AXSupport.axValueStr(cur)
        text = val.isEmpty ? lbl : val
      }
      entries.append((depth: depth, role: role, id: id, text: text))
      if role == "AXStaticText" || role == "AXImage" || role == "AXButton" || role == "AXTextField" || role == "AXCheckBox" {
        continue
      }
      let kids = AXSupport.axChildren(cur)
      if !kids.isEmpty {
        for child in kids.reversed() {
          stack.append((child, depth + 1))
        }
      }
    }

    guard normAnchor.count >= 4 else {
      return (false, failedTurn)
    }
    var anchorIdx: Int? = nil
    for (idx, item) in entries.enumerated() {
      guard !item.text.isEmpty else { continue }
      if collapseWhitespace(item.text).contains(normAnchor) {
        anchorIdx = idx
      }
    }
    guard let foundIdx = anchorIdx else {
      return (false, failedTurn)
    }
    let anchorDepth = entries[foundIdx].depth
    var skipSubtree = true
    var hasReply = false
    for idx in (foundIdx + 1)..<entries.count {
      let item = entries[idx]
      if skipSubtree {
        if item.depth > anchorDepth {
          continue
        }
        skipSubtree = false
      }
      guard item.role == "AXStaticText" || item.role == "AXTextArea" || item.role == "AXHeading" || item.role == "AXLink" else {
        continue
      }
      let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if !isPureThinkingOrChromeText(trimmed) {
        hasReply = true
        break
      }
    }
    return (hasReply, failedTurn)
  }

  /// Fast read-only probe of a sidebar conversation's status without locking or switching views
  /// (unless `peek` is true and the conversation is in the background or hidden, used sparingly at 5m/10m checkpoints).
  static func probeConversation(convId: String, anchor: String = "", peek: Bool = false) -> AgentProbeResult {
    guard AXIsProcessTrusted() else {
      return AgentProbeResult(
        ok: false, conv_id: convId, exists: false, state: "error", selected: false, label: "",
        message: "Accessibility not trusted"
      )
    }
    guard convId.hasPrefix("sidebar.conversation.") else {
      return AgentProbeResult(
        ok: false, conv_id: convId, exists: false, state: "error", selected: false, label: "",
        message: "Invalid conv_id"
      )
    }
    guard let (_, _, window) = findGeminiMainWindow() else {
      return AgentProbeResult(
        ok: false, conv_id: convId, exists: false, state: "error", selected: false, label: "",
        message: "Gemini window not found"
      )
    }
    AXUIElementSetMessagingTimeout(window, 0.8)
    let hasAnchor = !anchor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    var exists = false
    var label = ""
    var selected = false
    var state = "missing"
    var hasReply: Bool? = nil
    var failedTurn: Bool? = nil

    if let btn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) {
      exists = true
      label = AXSupport.axLabel(btn)
      selected = AXSupport.isConversationRowSelected(btn)
      state = classifySidebarState(label)
    } else if !(peek && hasAnchor) {
      return AgentProbeResult(
        ok: true, conv_id: convId, exists: false, state: "missing", selected: false, label: "",
        message: "not in visible sidebar rows"
      )
    }

    if exists && selected && hasAnchor {
      let chatCheck = inspectChatAfterAnchor(in: window, anchor: anchor)
      hasReply = chatCheck.hasReply
      failedTurn = chatCheck.failedTurn
      if chatCheck.failedTurn {
        markTaskFailedTurnIfTracked(convId: convId)
      }
    } else if peek && !selected && hasAnchor {
      let geminiFront = AXSupport.runOnMainSync {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.google.GeminiMacOS"
      }
      let userBusy = geminiFront && SafeTurnDispatcher.secondsSinceLastUserInput() < 3.0
      if userBusy {
        if !exists {
          return AgentProbeResult(
            ok: true, conv_id: convId, exists: false, state: "unknown", selected: false, label: "",
            message: "peek skipped: user active in Gemini"
          )
        }
      } else if UiAutomationLock.shared.acquire(timeout: 3.0, reason: "agent_peek") {
        defer { UiAutomationLock.shared.release() }
        var savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
        var didExpandSidebar = false
        if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
          _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
          didExpandSidebar = true
          _ = AXSupport.waitFor(timeout: 1.5, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
          if savedView == .unknown {
            savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
          }
        }
        let origScroll = AXSupport.sidebarVerticalScrollValue(in: window)
        defer {
          if let s = origScroll,
             let cur = AXSupport.sidebarVerticalScrollValue(in: window),
             abs(cur - s) > 0.005 {
            _ = AXSupport.setSidebarVerticalScrollValue(s, in: window)
          }
          if savedView != .conversation(id: convId) {
            AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
          }
          if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
             let toggle = AXSupport.findSidebarToggle(in: window) {
            _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
          }
        }
        let sel = selectAndWaitConversation(convId: convId, in: window, allowScrollSearch: true, timeout: 2.0)
        if !sel.found {
          exists = false
          state = "missing"
        } else if let confirmedBtn = sel.selectedBtn {
          exists = true
          label = AXSupport.axLabel(confirmedBtn)
          state = classifySidebarState(label)
          usleep(180_000)
          let chatCheck = inspectChatAfterAnchor(in: window, anchor: anchor)
          hasReply = chatCheck.hasReply
          failedTurn = chatCheck.failedTurn
          if chatCheck.failedTurn {
            markTaskFailedTurnIfTracked(convId: convId)
          }
        } else {
          fputs("[\(ts())] [agent-probe] peek switch unconfirmed conv=\(convId)\n", stderr)
          if !exists {
            return AgentProbeResult(
              ok: true, conv_id: convId, exists: false, state: "unknown", selected: false, label: "",
              message: "peek switch unconfirmed"
            )
          }
        }
      } else if !exists {
        return AgentProbeResult(
          ok: true, conv_id: convId, exists: false, state: "unknown", selected: false, label: "",
          message: "peek skipped: ui lock busy"
        )
      }
    }

    if !exists {
      return AgentProbeResult(
        ok: true, conv_id: convId, exists: false, state: "missing", selected: false, label: "",
        message: "not in sidebar"
      )
    }

    return AgentProbeResult(
      ok: true,
      conv_id: convId,
      exists: true,
      state: state,
      selected: selected,
      label: label,
      message: "ok",
      has_reply: hasReply,
      failed_turn: failedTurn
    )
  }

  // MARK: - Background GC Store (shared flock with Python src/agent_runner.py)

  private static let cleanedLedgerRetentionDays: Double = 7.0
  private static let maxCleanedLedgerEntries: Int = 200
  private static let gcStateLock = NSLock()
  private static var gcNextRetryAt: [String: Date] = [:]
  private static var gcFailureStreak: [String: Int] = [:]
  private static var lastGcDeferredLogAt: Date = .distantPast
  private static var lastGcDeferredStatus: String = ""

  static func runScheduledGcPass() {
    autoreleasepool {
      let dataDir: String
      if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
        dataDir = custom
      } else {
        dataDir = NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
      }

      var retentionDays = cleanedLedgerRetentionDays
      let configPath = dataDir + "/agent-config.json"
      if let cfgData = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
         let cfgObj = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any] {
        if let autoGc = cfgObj["auto_gc_enabled"] as? Bool, !autoGc {
          return
        }
        if let days = cfgObj["disk_retention_days"] as? Double, days >= 1.0 {
          retentionDays = days
        } else if let daysInt = cfgObj["disk_retention_days"] as? Int, daysInt >= 1 {
          retentionDays = Double(daysInt)
        }
      }

      let tasksPath = dataDir + "/agent-tasks.json"
      guard FileManager.default.fileExists(atPath: tasksPath) else { return }

      let terminalStatuses: Set<String> = ["completed", "failed", "timed_out", "cancelled"]

      func isEntryDue(_ entry: [String: Any], now: Double) -> Bool {
        if (entry["human_adopted"] as? Bool) == true { return false }
        guard let status = entry["status"] as? String, terminalStatuses.contains(status) else { return false }
        if entry["cleaned_at"] != nil && !(entry["cleaned_at"] is NSNull) { return false }
        guard let policy = entry["cleanup_policy"] as? String, policy != "keep" else { return false }
        guard let deleteAfter = entry["delete_after"] as? Double, now >= deleteAfter else { return false }
        guard let convId = entry["conv_id"] as? String, convId.hasPrefix("sidebar.conversation.") else { return false }
        return true
      }

      func snapshotDueAndPrunable() -> (due: [(taskId: String, convId: String)], needsPrune: Bool) {
        let now = Date().timeIntervalSince1970
        let cutoff = now - retentionDays * 86400.0
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let tasks = root["tasks"] as? [String: [String: Any]] else {
          return ([], false)
        }
        var due: [(taskId: String, convId: String)] = []
        var cleanedCount = 0
        var hasExpiredCleaned = false
        for (taskId, entry) in tasks {
          if isEntryDue(entry, now: now), let convId = entry["conv_id"] as? String {
            due.append((taskId, convId))
          } else if (entry["status"] as? String) == "cleaned" {
            cleanedCount += 1
            let tsVal = (entry["cleaned_at"] as? Double)
              ?? (entry["updated_at"] as? Double)
              ?? (entry["created_at"] as? Double)
              ?? 0.0
            if tsVal <= 0.0 || tsVal < cutoff {
              hasExpiredCleaned = true
            }
          }
        }
        return (due, hasExpiredCleaned || cleanedCount > maxCleanedLedgerEntries)
      }

      let snap = snapshotDueAndPrunable()
      let dueTasks = snap.due
      let nowDate = Date()

      // Filter out tasks currently in exponential backoff and prune stale backoff entries.
      let dueTaskIdSet = Set(dueTasks.map(\.taskId))
      gcStateLock.lock()
      gcNextRetryAt = gcNextRetryAt.filter { dueTaskIdSet.contains($0.key) }
      gcFailureStreak = gcFailureStreak.filter { dueTaskIdSet.contains($0.key) }
      let actionableDue = dueTasks.filter { item in
        guard let nextAt = gcNextRetryAt[item.taskId] else { return true }
        return nowDate >= nextAt
      }
      gcStateLock.unlock()

      // Keep UiAutomationLock strictly scoped to UI deletion — release it BEFORE acquiring agent-tasks.lock.
      var cleanedIds: [String] = []
      if !actionableDue.isEmpty {
        if let blocked = checkBackgroundDeleteAllowed() {
          gcStateLock.lock()
          let shouldLog = (blocked.status != lastGcDeferredStatus) || (nowDate.timeIntervalSince(lastGcDeferredLogAt) >= 600.0)
          if shouldLog {
            lastGcDeferredStatus = blocked.status
            lastGcDeferredLogAt = nowDate
          }
          gcStateLock.unlock()
          if shouldLog {
            fputs("[\(ts())] [agent-gc] deferred pass (\(blocked.status), pending=\(actionableDue.count))\n", stderr)
          }
        } else if let (_, _, preWin) = findGeminiMainWindow() {
          // Read-only pre-check BEFORE acquiring UiAutomationLock so we never flash the Takeover
          // Overlay when all due conversations are currently selected or unavailable.
          AXUIElementSetMessagingTimeout(preWin, 0.8)
          let sidebarVisible = AXSupport.isSidebarVisible(in: preWin)
          let preSnap: SidebarAttentionSnapshot = sidebarVisible
            ? AXSupport.inspectVisibleSidebarConversations(in: preWin)
            : SidebarAttentionSnapshot(visibleIds: [], visibleItems: [], attentionItems: [], attentionIds: [], selectedId: nil, allVisiblePinned: false)
          let preSelectedId: String?
          if let sid = preSnap.selectedId {
            preSelectedId = sid
          } else if !sidebarVisible,
                    case .conversation(let activeId) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: preWin) {
            preSelectedId = activeId
          } else {
            preSelectedId = nil
          }

          var readyTasks: [(taskId: String, convId: String, needsScrollSearch: Bool)] = []
          for item in actionableDue {
            if preSelectedId == item.convId {
              continue
            }
            let inVisible = preSnap.visibleIds.contains(item.convId)
            readyTasks.append((item.taskId, item.convId, needsScrollSearch: !inVisible))
          }

          if !readyTasks.isEmpty, UiAutomationLock.shared.acquire(timeout: 3.0, reason: "agent_gc") {
            defer { UiAutomationLock.shared.release() }
            let batchWindow = findGeminiMainWindow()?.window
            let batchSavedView: SavedGeminiView? = batchWindow.map {
              AXSupport.captureActiveViewWithoutTogglingSidebar(window: $0)
            }
            let origSidebarScroll: Double? = batchWindow.flatMap {
              AXSupport.sidebarVerticalScrollValue(in: $0)
            }
            let batchPrevFrontApp: NSRunningApplication? = AXSupport.runOnMainSync {
              guard let app = NSWorkspace.shared.frontmostApplication,
                    app.bundleIdentifier != "com.google.GeminiMacOS" else {
                return nil
              }
              return app
            }
            var attemptedUiDelete = false
            var deletedConvIds: Set<String> = []
            defer {
              if let win = batchWindow, let origScroll = origSidebarScroll,
                 let curScroll = AXSupport.sidebarVerticalScrollValue(in: win),
                 abs(curScroll - origScroll) > 0.005 {
                _ = AXSupport.setSidebarVerticalScrollValue(origScroll, in: win)
              }
              if attemptedUiDelete,
                 let win = batchWindow,
                 let saved = batchSavedView,
                 case .conversation(let origId) = saved,
                 !deletedConvIds.contains(origId) {
                AXSupport.restoreActiveViewInBackground(window: win, saved: saved)
              }
              restorePreviousFrontAppIfStolen(batchPrevFrontApp)
            }
            for item in readyTasks.prefix(5) {
              var shouldStop = false
              autoreleasepool {
                // Re-verify task is still due right before deleting (prevents TOCTOU race with `gsb agent send`).
                let freshDue = snapshotDueAndPrunable().due
                guard freshDue.contains(where: { $0.taskId == item.taskId && $0.convId == item.convId }) else {
                  return
                }
                // Never delete a conversation that Gemini still reports as running or needing attention.
                let liveProbe = probeConversation(convId: item.convId)
                if liveProbe.ok && (liveProbe.state == "running" || liveProbe.state == "needs_attention") {
                  gcStateLock.lock()
                  gcNextRetryAt[item.taskId] = Date().addingTimeInterval(120.0)
                  gcStateLock.unlock()
                  fputs("[\(ts())] [agent-gc] skipped task=\(item.taskId) conv=\(item.convId) reason=still_\(liveProbe.state)\n", stderr)
                  return
                }
                let res = deleteConversation(
                  convId: item.convId,
                  allowSelected: false,
                  allowForeground: false,
                  acquireLock: false,
                  respectIdle: true,
                  restoreViewAfterDelete: false,
                  restoreFrontAppAfterDelete: false,
                  scrollHint: SessionStore.shared.scrollHint(for: item.convId),
                  allowScrollSearch: item.needsScrollSearch
                )
                if res.status != "skipped_selected"
                    && res.status != "skipped_adopted"
                    && !res.status.hasPrefix("skipped_")
                    && res.status != "already_gone"
                    && res.status != "not_visible" {
                  attemptedUiDelete = true
                }
                if res.ok && res.status == "deleted" {
                  deletedConvIds.insert(item.convId)
                }
                if res.ok && (res.status == "deleted" || res.status == "already_gone") {
                  gcStateLock.lock()
                  gcNextRetryAt.removeValue(forKey: item.taskId)
                  gcFailureStreak.removeValue(forKey: item.taskId)
                  gcStateLock.unlock()
                  cleanedIds.append(item.taskId)
                  TakeoverOverlayController.shared.removeHumanAttentionItem(convId: item.convId, clearDismissed: true)
                  fputs("[\(ts())] [agent-gc] cleaned task=\(item.taskId) conv=\(item.convId) status=\(res.status)\n", stderr)
                } else if res.status.hasPrefix("skipped_") && res.status != "skipped_selected" && res.status != "skipped_adopted" {
                  fputs("[\(ts())] [agent-gc] paused pass (\(res.status))\n", stderr)
                  shouldStop = true
                } else if res.status == "skipped_selected" || res.status == "skipped_adopted" {
                  gcStateLock.lock()
                  gcNextRetryAt[item.taskId] = Date().addingTimeInterval(120.0)
                  gcStateLock.unlock()
                  fputs("[\(ts())] [agent-gc] deferred task=\(item.taskId) conv=\(item.convId) (\(res.status))\n", stderr)
                } else {
                  gcStateLock.lock()
                  let streak = (gcFailureStreak[item.taskId] ?? 0) + 1
                  gcFailureStreak[item.taskId] = streak
                  let backoffSec: TimeInterval = streak == 1 ? 300.0 : (streak == 2 ? 900.0 : 3600.0)
                  gcNextRetryAt[item.taskId] = Date().addingTimeInterval(backoffSec)
                  gcStateLock.unlock()
                  fputs("[\(ts())] [agent-gc] backoff task=\(item.taskId) conv=\(item.convId) status=\(res.status) nextRetry=\(Int(backoffSec))s\n", stderr)
                }
              }
              if shouldStop { break }
            }
          }
        }
      }

      guard !cleanedIds.isEmpty || snap.needsPrune else { return }
      markTasksCleanedLocked(
        dataDir: dataDir,
        tasksPath: tasksPath,
        taskIds: cleanedIds,
        retentionDays: retentionDays,
        maxCleanedKeep: maxCleanedLedgerEntries
      )
    }
  }

  @discardableResult
  private static func writePrivateAtomic(
    data: Data,
    to dstURL: URL,
    in dirPath: String,
    tmpPrefix: String = ".agent-tasks"
  ) -> Bool {
    let tmpPath = dirPath + "/\(tmpPrefix).\(getpid()).\(UUID().uuidString).tmp"
    let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    let writeOk: Bool = data.withUnsafeBytes { buf in
      guard let base = buf.baseAddress else { return true }
      var remaining = buf.count
      var offset = 0
      while remaining > 0 {
        let written = Darwin.write(fd, base.advanced(by: offset), remaining)
        if written < 0 {
          if errno == EINTR { continue }
          return false
        }
        if written == 0 { return false }
        offset += written
        remaining -= written
      }
      return true
    }
    Darwin.close(fd)
    guard writeOk else {
      _ = Darwin.unlink(tmpPath)
      return false
    }
    if Darwin.rename(tmpPath, dstURL.path) != 0 {
      _ = Darwin.unlink(tmpPath)
      return false
    }
    return true
  }

  private static func pruneCleanedTasksLocked(
    tasks: inout [String: [String: Any]],
    now: Double,
    retentionDays: Double,
    maxCleanedKeep: Int
  ) -> Int {
    let cutoff = now - retentionDays * 86400.0
    var cleanedEntries: [(id: String, ts: Double)] = []
    var removed = 0

    for (tid, entry) in tasks where (entry["status"] as? String) == "cleaned" {
      let cleanedAt = (entry["cleaned_at"] as? Double)
        ?? (entry["updated_at"] as? Double)
        ?? (entry["created_at"] as? Double)
        ?? 0.0
      if cleanedAt <= 0.0 || cleanedAt < cutoff {
        tasks.removeValue(forKey: tid)
        removed += 1
      } else {
        cleanedEntries.append((tid, cleanedAt))
      }
    }

    if cleanedEntries.count > maxCleanedKeep {
      cleanedEntries.sort { $0.ts > $1.ts }
      for overflow in cleanedEntries.dropFirst(maxCleanedKeep) {
        if tasks.removeValue(forKey: overflow.id) != nil {
          removed += 1
        }
      }
    }
    return removed
  }

  private static func markTasksCleanedLocked(
    dataDir: String,
    tasksPath: String,
    taskIds: [String],
    retentionDays: Double = cleanedLedgerRetentionDays,
    maxCleanedKeep: Int = maxCleanedLedgerEntries
  ) {
    let lockPath = dataDir + "/agent-tasks.lock"
    let lockFd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lockFd >= 0 else { return }
    defer {
      _ = flock(lockFd, LOCK_UN)
      close(lockFd)
    }
    guard flock(lockFd, LOCK_EX) == 0 else { return }

    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          var root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          var tasks = root["tasks"] as? [String: [String: Any]] else {
      return
    }
    let terminalStatuses: Set<String> = ["completed", "failed", "timed_out", "cancelled"]
    let now = Date().timeIntervalSince1970
    var changed = false
    for tid in taskIds {
      guard var entry = tasks[tid] else { continue }
      guard let st = entry["status"] as? String, terminalStatuses.contains(st) else { continue }
      if entry["cleaned_at"] == nil || entry["cleaned_at"] is NSNull {
        entry["cleaned_at"] = now
        entry["status"] = "cleaned"
        tasks[tid] = entry
        changed = true
      }
    }
    let prunedCount = pruneCleanedTasksLocked(
      tasks: &tasks,
      now: now,
      retentionDays: retentionDays,
      maxCleanedKeep: maxCleanedKeep
    )
    if prunedCount > 0 {
      changed = true
      fputs("[\(ts())] [agent-gc] pruned \(prunedCount) old cleaned ledger record(s)\n", stderr)
    }
    guard changed else { return }
    root["tasks"] = tasks
    guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
      return
    }
    writePrivateAtomic(data: out, to: URL(fileURLWithPath: tasksPath), in: dataDir)
  }

  /// Mark any tracked GSB subagent tasks whose `conv_id` was manually deleted in Session Management
  /// as `cleaned` so background GC does not redundantly probe them.
  /// Acquires ONLY `agent-tasks.lock` — never call while holding `UiAutomationLock`.
  static func markTasksCleanedByConvIds(_ convIds: Set<String>) {
    guard !convIds.isEmpty else { return }
    let dataDir = resolveDataDir()
    let tasksPath = dataDir + "/agent-tasks.json"
    guard FileManager.default.fileExists(atPath: tasksPath) else { return }

    let lockPath = dataDir + "/agent-tasks.lock"
    let lockFd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lockFd >= 0 else { return }
    defer {
      _ = flock(lockFd, LOCK_UN)
      close(lockFd)
    }
    guard flock(lockFd, LOCK_EX) == 0 else { return }

    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          var root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          var tasks = root["tasks"] as? [String: [String: Any]] else {
      return
    }
    let now = Date().timeIntervalSince1970
    var changed = false
    for (tid, var entry) in tasks {
      guard (entry["status"] as? String) != "cleaned" else { continue }
      guard let cid = entry["conv_id"] as? String, convIds.contains(cid) else { continue }
      entry["status"] = "cleaned"
      entry["cleaned_at"] = now
      tasks[tid] = entry
      changed = true
    }
    guard changed else { return }
    root["tasks"] = tasks
    guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
      return
    }
    writePrivateAtomic(data: out, to: URL(fileURLWithPath: tasksPath), in: dataDir)
  }

  private static let failedTurnLock = NSLock()
  private static var notifiedFailedTurnKeys: Set<String> = []

  /// Write a task-scoped `failed_turn` marker file when `ApproverEngine` detects
  /// `chat.failedTurnErrorView` inside a running `gsb agent` conversation so Python
  /// `run_monitor()` can fast-fail the task without waiting for timeout.
  static func markTaskFailedTurnIfTracked(convId: String) {
    guard convId.hasPrefix("sidebar.conversation.") else { return }
    let dataDir = resolveDataDir()
    let tasksPath = dataDir + "/agent-tasks.json"
    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          let tasks = root["tasks"] as? [String: [String: Any]] else {
      return
    }
    let now = Date().timeIntervalSince1970
    for (tid, entry) in tasks {
      guard (entry["status"] as? String) == "running" else { continue }
      guard (entry["conv_id"] as? String) == convId else { continue }
      let turn = (entry["turn"] as? Int) ?? (entry["turn"] as? NSNumber)?.intValue ?? 1
      let dedupeKey = "\(tid)|\(turn)"
      failedTurnLock.lock()
      let inserted = notifiedFailedTurnKeys.insert(dedupeKey).inserted
      if notifiedFailedTurnKeys.count > 256 {
        notifiedFailedTurnKeys.removeAll()
        notifiedFailedTurnKeys.insert(dedupeKey)
      }
      failedTurnLock.unlock()
      guard inserted else { continue }

      let taskDir: String
      if let rp = entry["result_path"] as? String, !rp.isEmpty {
        taskDir = (rp as NSString).deletingLastPathComponent
      } else {
        taskDir = NSHomeDirectory() + "/.gsb/tasks/" + tid
      }
      guard FileManager.default.fileExists(atPath: taskDir) else { continue }
      let markerPath = taskDir + "/failed_turn"
      let payload: [String: Any] = [
        "task_id": tid,
        "conv_id": convId,
        "turn": turn,
        "reason": "failed_turn",
        "ts": now,
      ]
      if let out = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
        if writePrivateAtomic(data: out, to: URL(fileURLWithPath: markerPath), in: taskDir, tmpPrefix: ".failed-turn") {
          fputs("[\(ts())] [agent-failed-turn] marked task=\(tid) turn=\(turn) conv=\(convId)\n", stderr)
        }
      }
    }
  }

  private static let startedLock = NSLock()
  private static var notifiedStartedKeys: Set<String> = []

  /// Create `started` marker file when `ApproverEngine` auto-approves a tool consent card
  /// inside a running `gsb agent` conversation so `run_monitor()` never false-kills active tasks.
  static func markTaskStartedIfTracked(convId: String) {
    guard convId.hasPrefix("sidebar.conversation.") else { return }
    let dataDir = resolveDataDir()
    let tasksPath = dataDir + "/agent-tasks.json"
    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: tasksPath)),
          let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
          let tasks = root["tasks"] as? [String: [String: Any]] else {
      return
    }
    for (tid, entry) in tasks {
      guard (entry["status"] as? String) == "running" else { continue }
      guard (entry["conv_id"] as? String) == convId else { continue }
      let turn = (entry["turn"] as? Int) ?? (entry["turn"] as? NSNumber)?.intValue ?? 1
      let dedupeKey = "\(tid)|\(turn)"
      startedLock.lock()
      let inserted = notifiedStartedKeys.insert(dedupeKey).inserted
      if notifiedStartedKeys.count > 256 {
        notifiedStartedKeys.removeAll()
        notifiedStartedKeys.insert(dedupeKey)
      }
      startedLock.unlock()
      guard inserted else { continue }

      let taskDir: String
      if let rp = entry["result_path"] as? String, !rp.isEmpty {
        taskDir = (rp as NSString).deletingLastPathComponent
      } else {
        taskDir = NSHomeDirectory() + "/.gsb/tasks/" + tid
      }
      guard FileManager.default.fileExists(atPath: taskDir) else { continue }
      let markerPath = taskDir + "/started"
      if !FileManager.default.fileExists(atPath: markerPath) {
        let data = Data("approver\n".utf8)
        if writePrivateAtomic(data: data, to: URL(fileURLWithPath: markerPath), in: taskDir, tmpPrefix: ".started") {
          fputs("[\(ts())] [agent-started] marked task=\(tid) turn=\(turn) conv=\(convId)\n", stderr)
        }
      }
    }
  }
}

// MARK: - CLI Entrypoints for Subagent AX Subcommands

private func parseFlagValue(_ args: [String], flag: String) -> String? {
  guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
  return args[idx + 1]
}

private func emitJsonResult<T: Encodable>(_ value: T, resultFile: String?) {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys]
  guard let data = try? encoder.encode(value) else { return }
  if let path = resultFile, !path.isEmpty {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
  }
  if let str = String(data: data, encoding: .utf8) {
    print(str)
  }
}

func runAgentDispatchMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let promptFile = parseFlagValue(args, flag: "--prompt-file")
  let model = parseFlagValue(args, flag: "--model") ?? ""
  let autoMcp = !args.contains("--no-auto-mcp")
  var explicitMcps: [String]? = nil
  if let rawMcps = parseFlagValue(args, flag: "--mcps") {
    let parsed = rawMcps.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    if !parsed.isEmpty { explicitMcps = parsed }
  }

  let prompt: String
  if let pFile = promptFile, !pFile.isEmpty {
    guard let text = try? String(contentsOfFile: pFile, encoding: .utf8) else {
      let err = AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Failed to read prompt file: \(pFile)"
      )
      emitJsonResult(err, resultFile: resultFile)
      exit(1)
    }
    prompt = text
  } else if let inline = parseFlagValue(args, flag: "--prompt") {
    prompt = inline
  } else {
    let err = AgentDispatchResult(
      ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
      message: "Missing --prompt-file or --prompt"
    )
    emitJsonResult(err, resultFile: resultFile)
    exit(2)
  }

  let res = AgentDispatcher.dispatch(prompt: prompt, model: model, explicitMcps: explicitMcps, autoMcp: autoMcp)
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}

func runAgentSendMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let convId = parseFlagValue(args, flag: "--conv-id") ?? ""
  let prompt: String
  if let pFile = parseFlagValue(args, flag: "--prompt-file"), !pFile.isEmpty {
    guard let text = try? String(contentsOfFile: pFile, encoding: .utf8) else {
      emitJsonResult(
        AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Failed to read prompt file"),
        resultFile: resultFile
      )
      exit(1)
    }
    prompt = text
  } else if let inline = parseFlagValue(args, flag: "--prompt") {
    prompt = inline
  } else {
    emitJsonResult(
      AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Missing --prompt-file or --prompt"),
      resultFile: resultFile
    )
    exit(2)
  }

  let res = AgentDispatcher.sendFollowup(convId: convId, prompt: prompt)
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}

func runAgentDeleteMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let convId = parseFlagValue(args, flag: "--conv-id") ?? ""
  let allowSelected = args.contains("--allow-selected")
  let allowForeground = args.contains("--allow-foreground")
  let respectIdle = args.contains("--respect-idle")
  let res = AgentDispatcher.deleteConversation(
    convId: convId,
    allowSelected: allowSelected,
    allowForeground: allowForeground,
    acquireLock: true,
    respectIdle: respectIdle
  )
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}

func runAgentProbeMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let convId = parseFlagValue(args, flag: "--conv-id") ?? ""
  let anchor = parseFlagValue(args, flag: "--anchor") ?? ""
  let peek = args.contains("--peek")
  let res = AgentDispatcher.probeConversation(convId: convId, anchor: anchor, peek: peek)
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}

func runAgentStopMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let convId = parseFlagValue(args, flag: "--conv-id") ?? ""
  let res = AgentDispatcher.stopConversation(convId: convId)
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}

func runAgentModelsMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let persist = args.contains("--save")
  let res = AgentDispatcher.scanAvailableModels(persistToConfig: persist)
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}
