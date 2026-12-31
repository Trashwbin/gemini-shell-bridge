import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// MARK: - Safe Turn Delivery Kernel

/// Pure safe turn-delivery kernel extracted from `CompactionReattachManager`.
///
/// Responsible ONLY for delivering a normalized message to an exact `sidebar.conversation.c_...`
/// conversation without disturbing the user or triggering mid-turn steers:
/// - Strict lock order: `UiAutomationLock -> fallbackLock -> SafeTurnDispatcher.lock`.
/// - Lockless read-only pre-check (Connectors page, turn-in-flight detection, 350ms settle,
///   attachments, active draft / 3s typing / IME guards) before acquiring `UiAutomationLock`.
/// - Three-path routing: active chat, collapsed-sidebar selected row, background switch & restore.
/// - Plain-text draft save & restore for background deliveries.
/// - Per-`conv_id` one-shot `@MCP` fallback prefill / idle-safe append + `HumanAttentionDrawer` TTL.
final class SafeTurnDispatcher {
  static let shared = SafeTurnDispatcher()

  static let localBridgeMcpName = "Gemini Shell Bridge"
  static let activeTypingGraceSeconds: TimeInterval = 3.0
  static let connectorsIdleGraceSeconds: TimeInterval = 10.0
  static let retryBackoffSeconds: TimeInterval = 1.5
  static let turnInFlightRetryBackoffSeconds: TimeInterval = 0.5
  static let backgroundTurnInFlightRetryBackoffSeconds: TimeInterval = 2.5
  static let collapsedSidebarDeferBackoffSeconds: TimeInterval = 5.0
  static let turnIdleSettleUsec: useconds_t = 350_000
  static let fallbackStateTtlSeconds: TimeInterval = 86400.0
  static let attentionTtlSeconds: TimeInterval = 1800.0

  enum FallbackPrefillOutcome {
    case injected
    case alreadyPresent
    case deferred
  }

  struct DeliveryRequest {
    let convId: String
    let source: String
    let messageText: String
    let mentionNames: [String]
    let allowBackgroundSwitch: Bool
    let fallbackPrefill: Bool
    let pulseReason: String
    let attentionReasonKey: String
    let attentionDetailPrefix: String
    let ackedQueued: Bool
    let lastReason: String
    var allowMidTurnDelivery: Bool = false
  }

  enum DeliveryOutcome {
    case sent(mode: String)
    case deferred(reason: String, detail: String, backoffSeconds: TimeInterval, isTurnInFlight: Bool)
    case manual(reason: String)
    case failed(reason: String, title: String?)
  }

  private let lock = NSLock()
  private let fallbackLock = NSLock()
  private var pendingFallbackPrefillConvs: [String: Double] = [:]
  private var fallbackInjectedConvs: [String: Double] = [:]
  private var attentionAtByConv: [String: Double] = [:]

  private init() {}

  // MARK: - Mention Helpers

  static func buildMentions(
    store: McpPreregisterStore,
    extraMentions: [String] = [],
    includeAllEnabledPreregistered: Bool = true
  ) -> (mentions: String, entries: [McpPreregisterEntry]) {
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

    for extra in extraMentions {
      appendUnique(extra)
    }
    if includeAllEnabledPreregistered {
      appendUnique(localBridgeMcpName)
      if snap.enabled {
        for entry in snap.mcps where entry.enabled {
          appendUnique(entry.name)
        }
        if snap.prefillShellSkill, let skillName = GeminiSkillSyncer.installedSkillName() {
          appendUnique(skillName)
        }
      }
    }

    let mentions = desired.map { "@\($0.name)" }.joined(separator: " ")
    return (mentions, desired)
  }

  static func appendMissingMentions(
    to message: String,
    mentionNames: [String],
    preregisterStore: McpPreregisterStore
  ) -> String {
    guard !mentionNames.isEmpty else { return message }
    let snap = preregisterStore.snapshot()
    let allNames = snap.mcps.map(\.name) + snap.discoveredRemoteMcps + mentionNames + [localBridgeMcpName]
    var toAppend: [String] = []
    var seen = Set<String>()
    for raw in mentionNames {
      let clean = McpPreregisterStore.cleanMcpName(raw)
      guard !clean.isEmpty else { continue }
      let key = clean.lowercased()
      guard seen.insert(key).inserted else { continue }
      if !McpPreregisterStore.textAlreadyMentions(message, mcpName: clean, allConfiguredNames: allNames) {
        toAppend.append("@\(clean)")
      }
    }
    guard !toAppend.isEmpty else { return message }
    let suffix = toAppend.joined(separator: " ")
    let endsWithSpace = message.last?.isWhitespace == true || message.last?.isNewline == true
    return endsWithSpace ? (message + suffix) : (message + " " + suffix)
  }

  // MARK: - Per-Conversation Fallback Prefill & Attention State

  func markPendingFallbackPrefill(convId: String) {
    let now = Date().timeIntervalSince1970
    lock.lock()
    pendingFallbackPrefillConvs[convId] = now
    fallbackInjectedConvs.removeValue(forKey: convId)
    lock.unlock()
  }

  func clearFallbackPrefill(convId: String) {
    lock.lock()
    pendingFallbackPrefillConvs.removeValue(forKey: convId)
    fallbackInjectedConvs.removeValue(forKey: convId)
    attentionAtByConv.removeValue(forKey: convId)
    lock.unlock()
  }

  func pruneExpiredState(now: Double = Date().timeIntervalSince1970) {
    var staleIds: [String] = []
    lock.lock()
    if !pendingFallbackPrefillConvs.isEmpty {
      pendingFallbackPrefillConvs = pendingFallbackPrefillConvs.filter { (now - $0.value) < Self.fallbackStateTtlSeconds }
    }
    if !fallbackInjectedConvs.isEmpty {
      fallbackInjectedConvs = fallbackInjectedConvs.filter { (now - $0.value) < Self.fallbackStateTtlSeconds }
    }
    if !attentionAtByConv.isEmpty {
      for (cid, upsertAt) in attentionAtByConv {
        if (now - upsertAt) > Self.attentionTtlSeconds {
          attentionAtByConv.removeValue(forKey: cid)
          pendingFallbackPrefillConvs.removeValue(forKey: cid)
          fallbackInjectedConvs.removeValue(forKey: cid)
          staleIds.append(cid)
        }
      }
    }
    lock.unlock()

    for cid in staleIds {
      lock.lock()
      let stillAbsent = attentionAtByConv[cid] == nil
      lock.unlock()
      if stillAbsent {
        TakeoverOverlayController.shared.removeHumanAttentionItem(convId: cid, clearDismissed: true)
      }
    }
  }

  /// Lightweight TTL pruning called on the 2s fallback cadence so `HookEventBus.hasPendingWork()` stays idle.
  func pruneStaleAttentionIfNeeded() {
    lock.lock()
    let hasAnyState = !attentionAtByConv.isEmpty || !pendingFallbackPrefillConvs.isEmpty || !fallbackInjectedConvs.isEmpty
    lock.unlock()
    guard hasAnyState else { return }
    pruneExpiredState()
  }

  func upsertAttention(
    convId: String,
    title: String,
    reasonKey: String = "attention.reason.reattach_draft",
    detail: String,
    scrollHint: Double?
  ) {
    lock.lock()
    attentionAtByConv[convId] = Date().timeIntervalSince1970
    lock.unlock()
    TakeoverOverlayController.shared.upsertHumanAttentionItem(
      convId: convId,
      title: title,
      reasonKey: reasonKey,
      detail: detail,
      scrollHint: scrollHint
    )
  }

  func notifyQueuedTerminalFailure(
    convId: String,
    reason: String,
    reasonKey: String = "attention.reason.reattach_draft",
    detailPrefix: String = "Auto re-attach failed",
    fallbackPrefill: Bool = true,
    window: AXUIElement? = nil,
    title: String? = nil
  ) {
    if fallbackPrefill {
      markPendingFallbackPrefill(convId: convId)
    }
    let resolvedTitle: String
    if let t = title, !t.isEmpty {
      resolvedTitle = t
    } else if let win = window {
      resolvedTitle = Self.resolveDisplayTitle(for: convId, in: win)
    } else if let cached = SessionStore.shared.title(for: convId), !cached.isEmpty {
      resolvedTitle = cached
    } else {
      resolvedTitle = convId.replacingOccurrences(of: "sidebar.conversation.", with: "")
    }
    upsertAttention(
      convId: convId,
      title: resolvedTitle,
      reasonKey: reasonKey,
      detail: "\(detailPrefix) (\(reason))",
      scrollHint: SessionStore.shared.scrollHint(for: convId)
    )
  }

  /// One-shot `@MCP` fallback in the composer when automated delivery could not send.
  @discardableResult
  func applyFallbackPrefillIfNeeded(
    convId: String,
    composer: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool
  ) -> Bool {
    return applyFallbackPrefillDetailed(
      convId: convId,
      composer: composer,
      preregisterStore: preregisterStore,
      geminiFrontmost: geminiFrontmost,
      holdingUiLock: false
    ) == .injected
  }

  func applyFallbackPrefillDetailed(
    convId: String,
    composer: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    holdingUiLock: Bool
  ) -> FallbackPrefillOutcome {
    fallbackLock.lock()
    defer { fallbackLock.unlock() }

    if !holdingUiLock && UiAutomationLock.shared.isBusy() {
      return .deferred
    }

    lock.lock()
    let isPending = pendingFallbackPrefillConvs[convId] != nil
    let alreadyDone = fallbackInjectedConvs[convId] != nil
    lock.unlock()
    if alreadyDone { return .alreadyPresent }
    guard isPending else { return .deferred }

    let (mentions, entries) = Self.buildMentions(store: preregisterStore, includeAllEnabledPreregistered: true)
    let mentionNames = entries.map(\.name)
    guard !mentions.isEmpty, !mentionNames.isEmpty else { return .deferred }
    let targetSuffix = " " + mentions

    let currentVal = AXSupport.axValueStr(composer)
    let trimmedVal = currentVal.trimmingCharacters(in: .whitespacesAndNewlines)

    // Case A: Composer text is empty (e.g. image-only attachment or cleared draft) -> prefill with caret at 0.
    if trimmedVal.isEmpty {
      let setErr = AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, targetSuffix as CFTypeRef)
      guard setErr == .success else { return .deferred }
      var zeroRange = CFRange(location: 0, length: 0)
      if let rangeVal = AXValueCreate(.cfRange, &zeroRange) {
        _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, rangeVal)
      }
      lock.lock()
      fallbackInjectedConvs[convId] = Date().timeIntervalSince1970
      lock.unlock()
      fputs("[\(ts())] [dispatcher] fallback prefill (empty) conv=\(convId) text=[\(targetSuffix)]\n", stderr)
      return .injected
    }

    let appended = Self.appendMissingMentions(
      to: currentVal,
      mentionNames: mentionNames,
      preregisterStore: preregisterStore
    )
    if appended == currentVal {
      lock.lock()
      fallbackInjectedConvs[convId] = Date().timeIntervalSince1970
      lock.unlock()
      return .alreadyPresent
    }

    // Case B: User already typed text -> wait for keyboard idle (>= 3s) and no active IME composition.
    if (geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds)
        || Self.hasActiveMarkedText(composer) {
      return .deferred
    }

    var savedRange: CFRange? = nil
    var rawRange: CFTypeRef?
    if AXUIElementCopyAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, &rawRange) == .success,
       let rangeObj = rawRange,
       CFGetTypeID(rangeObj) == AXValueGetTypeID() {
      let axVal = unsafeBitCast(rangeObj, to: AXValue.self)
      var r = CFRange(location: 0, length: 0)
      if AXValueGetType(axVal) == .cfRange && AXValueGetValue(axVal, .cfRange, &r) {
        savedRange = r
      }
    }

    // Re-verify right before writing so a keystroke or IME composition that started mid-check is never clobbered.
    if (geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds)
        || Self.hasActiveMarkedText(composer)
        || AXSupport.axValueStr(composer) != currentVal {
      return .deferred
    }

    let setErr = AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, appended as CFTypeRef)
    guard setErr == .success else { return .deferred }

    if var r = savedRange {
      let maxLen = appended.utf16.count
      if r.location >= 0 && r.length >= 0 && (r.location + r.length) <= maxLen,
         let rangeVal = AXValueCreate(.cfRange, &r) {
        _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, rangeVal)
      }
    }

    lock.lock()
    fallbackInjectedConvs[convId] = Date().timeIntervalSince1970
    lock.unlock()
    let addedSuffix = appended.dropFirst(currentVal.count)
    fputs("[\(ts())] [dispatcher] fallback append (draft) conv=\(convId) suffix=[\(addedSuffix)]\n", stderr)
    return .injected
  }

  // MARK: - AX Inspection Helpers

  private static func secondsSinceLastKeyInput() -> TimeInterval {
    let keyDown = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    let keyUp = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyUp)
    let best = min(keyDown.isFinite && keyDown >= 0 ? keyDown : .greatestFiniteMagnitude,
                   keyUp.isFinite && keyUp >= 0 ? keyUp : .greatestFiniteMagnitude)
    return best == .greatestFiniteMagnitude ? 999.0 : best
  }

  private static func secondsSinceLastUserInput() -> TimeInterval {
    let types: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .scrollWheel]
    var best = TimeInterval.greatestFiniteMagnitude
    for t in types {
      let dt = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: t)
      if dt.isFinite && dt >= 0 && dt < best {
        best = dt
      }
    }
    return best == .greatestFiniteMagnitude ? 999.0 : best
  }

  private static func hasNonEmptyEditableField(in window: AXUIElement) -> Bool {
    AXSupport.findInChatAreaPruned(in: window, maxNodes: 180) { el in
      let role = AXSupport.axRole(el)
      guard role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) else {
        return false
      }
      guard AXSupport.axEnabled(el) else { return false }
      return !AXSupport.axValueStr(el).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    } != nil
  }

  private static func shouldDeferOnConnectorsPage(
    window: AXUIElement,
    geminiFrontmost: Bool,
    allowBackgroundSwitch: Bool
  ) -> Bool {
    guard AXSupport.isOnConnectorsOrDetailPage(window: window) else { return false }
    if !allowBackgroundSwitch { return true }
    if AXSupport.isOnSkillEditorPage(window: window) { return true }
    if hasNonEmptyEditableField(in: window) { return true }
    if geminiFrontmost && secondsSinceLastUserInput() < connectorsIdleGraceSeconds { return true }
    return false
  }

  private static func hasActiveMarkedText(_ composer: AXUIElement) -> Bool {
    var rawMarked: CFTypeRef?
    guard AXUIElementCopyAttributeValue(composer, "AXMarkedTextRange" as CFString, &rawMarked) == .success,
          let obj = rawMarked,
          CFGetTypeID(obj) == AXValueGetTypeID() else {
      return false
    }
    let axVal = unsafeBitCast(obj, to: AXValue.self)
    var range = CFRange(location: 0, length: 0)
    return AXValueGetType(axVal) == .cfRange && AXValueGetValue(axVal, .cfRange, &range) && range.length > 0
  }

  private static func findComposer(in window: AXUIElement) -> AXUIElement? {
    AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      guard AXSupport.axRole(el) == (kAXTextAreaRole as String) else { return false }
      return isComposerDescription(AXSupport.axDesc(el)) || AXSupport.axEnabled(el)
    }
  }

  private static func findSendButton(in window: AXUIElement, composer: AXUIElement? = nil) -> AXUIElement? {
    let resolvedComposer = composer ?? findComposer(in: window)
    if let comp = resolvedComposer, let container = AgentDispatcher.composerContainer(for: comp) {
      var byId: AXUIElement? = nil
      var byLabel: AXUIElement? = nil
      AXSupport.walkWithInfo(root: container, maxNodes: 90, pruneOutline: true, pruneToolbar: true, pruneCells: true) { el, role, id in
        if id == "send_button" && !isStopButtonElement(el) {
          byId = el
          return false
        }
        if byLabel == nil, role == (kAXButtonRole as String), !isStopButtonElement(el) {
          let lbl = AXSupport.axLabel(el).lowercased()
          if lbl == "提交" || lbl == "发送" || lbl == "submit" || lbl == "send" {
            byLabel = el
          }
        }
        return true
      }
      return byId ?? byLabel
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      AXSupport.axId(el) == "send_button" && !isStopButtonElement(el)
    }
  }

  private static func isStopButtonElement(_ el: AXUIElement) -> Bool {
    guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
    guard AXSupport.axEnabled(el) else { return false }
    let id = AXSupport.axId(el).lowercased()
    if !id.isEmpty && !id.hasPrefix("tab_stop_") && id.contains("stop") {
      return true
    }
    let lbl = AXSupport.axLabel(el).lowercased()
    return lbl == "停止" || lbl == "停止回答" || lbl == "停止生成"
      || lbl == "停止回應" || lbl == "停止產生"
      || lbl == "stop" || lbl == "stop generating" || lbl == "stop response"
  }

  static func findStopButton(in window: AXUIElement, composer: AXUIElement? = nil) -> AXUIElement? {
    let resolvedComposer = composer ?? findComposer(in: window)
    if let comp = resolvedComposer, let container = AgentDispatcher.composerContainer(for: comp) {
      var found: AXUIElement? = nil
      AXSupport.walkWithInfo(root: container, maxNodes: 90, pruneOutline: true, pruneToolbar: true, pruneCells: true) { el, _, _ in
        if isStopButtonElement(el) {
          found = el
          return false
        }
        return true
      }
      return found
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      isStopButtonElement(el)
    }
  }

  private static func isConversationGenerating(
    convId: String,
    in window: AXUIElement,
    isActive: Bool,
    composer: AXUIElement? = nil
  ) -> Bool {
    if isActive, findStopButton(in: window, composer: composer) != nil {
      return true
    }
    if let btn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: false,
      allowScrollSearch: false
    ), isWorkingSidebarLabel(AXSupport.axLabel(btn)) {
      return true
    }
    return false
  }

  private static func composerHasAttachments(_ composer: AXUIElement) -> Bool {
    var container: AXUIElement? = parentOf(composer)
    for _ in 0..<2 {
      guard let cur = container, let up = parentOf(cur) else { break }
      let role = AXSupport.axRole(up)
      if role == "AXWindow" || role == "AXSplitGroup" || role == "AXScrollArea" {
        break
      }
      container = up
    }
    guard let root = container else { return false }

    let ignoredIds: Set<String> = [
      "send_button",
      "tab_stop_model_selector",
      "chat-input-mode-ask",
      "chat-input-mode-assign",
    ]
    let nonAttachmentTerms = [
      "folder", "文件夹", "workspace", "工作区",
      "model", "模型", "mode", "connector", "mcp", "skill",
      "gemini shell bridge", "keenable",
    ]
    let attachKeywords = [
      "remove attachment", "delete attachment", "移除附件", "删除附件",
      "attachment", "附件", "thumbnail", "preview", "预览",
      "uploaded", "已上传",
    ]

    var foundAttachment = false
    AXSupport.walkWithInfo(root: root, maxNodes: 90, pruneOutline: true, pruneToolbar: true, pruneCells: true) { el, role, id in
      if ignoredIds.contains(id) { return true }
      if role == (kAXTextAreaRole as String) { return true }
      let lowerId = id.lowercased()
      let combined = "\(AXSupport.axLabel(el)) \(AXSupport.axDesc(el)) \(AXSupport.axHelp(el))".lowercased()
      if nonAttachmentTerms.contains(where: { lowerId.contains($0) || combined.contains($0) }) {
        return true
      }
      if lowerId.contains("attachment") || lowerId.contains("thumbnail") || lowerId.contains("preview") {
        fputs("[\(ts())] [dispatcher] attachment detected via id=[\(id)] role=\(role) label=[\(AXSupport.axLabel(el))]\n", stderr)
        foundAttachment = true
        return false
      }
      if role == (kAXImageRole as String) {
        if let frame = AXSupport.axFrame(el), frame.width >= 40, frame.height >= 40 {
          fputs("[\(ts())] [dispatcher] attachment detected via image id=[\(id)] frame=\(Int(frame.width))x\(Int(frame.height))\n", stderr)
          foundAttachment = true
          return false
        }
      }
      if role == (kAXButtonRole as String) {
        if attachKeywords.contains(where: { combined.contains($0) }) {
          let isAddButton = combined.contains("add ") || combined.contains("添加") || combined.contains("upload") || combined.contains("上传文件")
          if !isAddButton {
            fputs("[\(ts())] [dispatcher] attachment detected via btn id=[\(id)] text=[\(combined)]\n", stderr)
            foundAttachment = true
            return false
          }
        }
      }
      return true
    }
    return foundAttachment
  }

  private static func writeComposerAndSend(
    window: AXUIElement,
    composer: AXUIElement,
    text: String,
    restoreOnFailure: String? = nil
  ) -> Bool {
    AXUIElementSetMessagingTimeout(composer, 0.8)
    guard AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, text as CFTypeRef) == .success else {
      return false
    }

    let restoreComposer = {
      let fallbackVal = restoreOnFailure ?? ""
      let target = Self.findComposer(in: window) ?? composer
      _ = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, fallbackVal as CFTypeRef)
    }

    guard let sendBtn = AXSupport.waitFor(timeout: 2.5, pollMs: 60, { () -> AXUIElement? in
      guard let btn = findSendButton(in: window, composer: composer), AXSupport.axEnabled(btn) else { return nil }
      return btn
    }) else {
      restoreComposer()
      return false
    }

    for attempt in 0..<2 {
      AXUIElementSetMessagingTimeout(sendBtn, 0.8)
      let pressErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
      let hardFail = pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205
      if !hardFail {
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
    restoreComposer()
    return false
  }

  static func resolveDisplayTitle(for convId: String, in window: AXUIElement) -> String {
    if let cached = SessionStore.shared.title(for: convId), !cached.isEmpty {
      return cached
    }
    if let btn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: false,
      allowScrollSearch: false
    ) {
      let cleaned = SessionManager.cleanDisplayTitle(from: AXSupport.axLabel(btn))
      if !cleaned.isEmpty {
        return cleaned
      }
    }
    return convId.replacingOccurrences(of: "sidebar.conversation.", with: "")
  }

  // MARK: - Core Delivery Entrypoint

  func deliver(
    request: DeliveryRequest,
    livePids: [pid_t],
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    onBeforeUnlockSent: ((String) -> Void)? = nil
  ) -> DeliveryOutcome {
    let convId = request.convId
    guard AXIsProcessTrusted() else {
      fputs("[\(ts())] [dispatcher] skipped conv=\(convId) reason=ax_untrusted\n", stderr)
      return .failed(reason: "ax_untrusted", title: nil)
    }

    var resolvedWindow: AXUIElement? = nil
    for pid in livePids {
      if let win = AgentDispatcher.findMainWindow(for: pid) {
        resolvedWindow = win
        break
      }
    }
    if resolvedWindow == nil, let found = AgentDispatcher.findGeminiMainWindow() {
      resolvedWindow = found.window
    }
    guard let window = resolvedWindow else {
      fputs("[\(ts())] [dispatcher] skipped conv=\(convId) reason=no_gemini_window\n", stderr)
      return .failed(reason: "no_gemini_window", title: nil)
    }

    AXUIElementSetMessagingTimeout(window, 1.5)

    let defaultPrefix = preregisterStore.activeDefaultPrefix().trimmingCharacters(in: .whitespacesAndNewlines)
    let defaultSuffix = preregisterStore.activeDefaultSuffix().trimmingCharacters(in: .whitespacesAndNewlines)
    var didSettleActiveInPreCheck = false

    // Lockless read-only pre-check BEFORE acquiring UiAutomationLock so deferred/skipped
    // deliveries never flash the Takeover Overlay.
    if !UiAutomationLock.shared.isBusy() {
      if Self.shouldDeferOnConnectorsPage(window: window, geminiFrontmost: geminiFrontmost, allowBackgroundSwitch: request.allowBackgroundSwitch) {
        return .deferred(reason: "on_connectors_page", detail: "", backoffSeconds: Self.retryBackoffSeconds, isTurnInFlight: false)
      }
      let preSavedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      let preIsActive: Bool
      if case .conversation(let preActiveId) = preSavedView, preActiveId == convId {
        preIsActive = true
      } else {
        preIsActive = false
      }
      // When the sidebar is collapsed, avoid expanding it while the user is actively typing/composing
      // (or when background switching is disallowed and the visible chat is busy).
      if preSavedView == .unknown && !AXSupport.isSidebarVisible(in: window) {
        let recentlyTyped = geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds
        let visComposer = Self.findComposer(in: window)
        let hasIme = visComposer.map { Self.hasActiveMarkedText($0) } ?? false
        if recentlyTyped || hasIme {
          return .deferred(
            reason: "user_editing_active_chat",
            detail: "collapsedSidebar=true recentKey=\(recentlyTyped) ime=\(hasIme)",
            backoffSeconds: Self.collapsedSidebarDeferBackoffSeconds,
            isTurnInFlight: false
          )
        }
        if !request.allowMidTurnDelivery && !request.allowBackgroundSwitch,
           Self.findStopButton(in: window, composer: visComposer) != nil {
          return .deferred(
            reason: "turn_in_flight",
            detail: "collapsedSidebar=true",
            backoffSeconds: Self.collapsedSidebarDeferBackoffSeconds,
            isTurnInFlight: true
          )
        }
      }
      var preComposer = preIsActive ? Self.findComposer(in: window) : nil
      if !request.allowMidTurnDelivery {
        if Self.isConversationGenerating(convId: convId, in: window, isActive: preIsActive, composer: preComposer) {
          return .deferred(
            reason: "turn_in_flight",
            detail: "",
            backoffSeconds: Self.turnInFlightRetryBackoffSeconds,
            isTurnInFlight: true
          )
        }
        if preIsActive && (request.ackedQueued || request.lastReason == "turn_in_flight") {
          usleep(Self.turnIdleSettleUsec)
          preComposer = Self.findComposer(in: window)
          if Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: preComposer) {
            return .deferred(
              reason: "turn_in_flight",
              detail: "",
              backoffSeconds: Self.turnInFlightRetryBackoffSeconds,
              isTurnInFlight: true
            )
          }
          didSettleActiveInPreCheck = true
        }
      }
      if preIsActive, let preComposer = preComposer {
        if let guardOutcome = checkActiveComposerGuards(
          request: request,
          window: window,
          composer: preComposer,
          preregisterStore: preregisterStore,
          geminiFrontmost: geminiFrontmost,
          defaultPrefix: defaultPrefix,
          defaultSuffix: defaultSuffix,
          holdingUiLock: false
        ) {
          return guardOutcome
        }
      }
    }

    guard UiAutomationLock.shared.acquire(timeout: 8.0, reason: request.pulseReason, enqueue: true) else {
      return .deferred(reason: "ui_lock_busy", detail: "", backoffSeconds: Self.retryBackoffSeconds, isTurnInFlight: false)
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    if Self.shouldDeferOnConnectorsPage(window: window, geminiFrontmost: geminiFrontmost, allowBackgroundSwitch: request.allowBackgroundSwitch) {
      return .deferred(reason: "on_connectors_page", detail: "", backoffSeconds: Self.retryBackoffSeconds, isTurnInFlight: false)
    }

    var savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    let isTargetCurrentlyActive: Bool
    if case .conversation(let activeId) = savedView, activeId == convId {
      isTargetCurrentlyActive = true
    } else {
      isTargetCurrentlyActive = false
    }

    // Path 1: Target conversation is already active.
    if isTargetCurrentlyActive {
      return deliverToActiveConversation(
        request: request,
        window: window,
        preregisterStore: preregisterStore,
        geminiFrontmost: geminiFrontmost,
        defaultPrefix: defaultPrefix,
        defaultSuffix: defaultSuffix,
        didSettleInPreCheck: didSettleActiveInPreCheck,
        onBeforeUnlockSent: onBeforeUnlockSent
      )
    }

    // Path 2: Background target (or collapsed sidebar / idle Connectors page where savedView == .unknown).
    if AXSupport.isOnConnectorsOrDetailPage(window: window) {
      for _ in 0..<2 {
        guard AXSupport.isOnConnectorsOrDetailPage(window: window),
              let backBtn = AXSupport.findBackButton(in: window) else {
          break
        }
        _ = AXSupport.press(backBtn)
        _ = AXSupport.waitFor(timeout: 1.5, pollMs: 60) { () -> Bool? in
          !AXSupport.isOnConnectorsOrDetailPage(window: window) ? true : nil
        }
      }
      if AXSupport.isOnConnectorsOrDetailPage(window: window) {
        return .deferred(
          reason: "on_connectors_page",
          detail: "back_nav_incomplete",
          backoffSeconds: Self.retryBackoffSeconds,
          isTurnInFlight: false
        )
      }
    }
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
      if savedView == .unknown {
        savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      }
    }

    let bumpCollapsedBackoff: (DeliveryOutcome) -> DeliveryOutcome = { outcome in
      guard didExpandSidebar else { return outcome }
      if case .deferred(let reason, let detail, let backoff, let isTurnInFlight) = outcome {
        return .deferred(
          reason: reason,
          detail: detail,
          backoffSeconds: max(backoff, Self.collapsedSidebarDeferBackoffSeconds),
          isTurnInFlight: isTurnInFlight
        )
      }
      return outcome
    }

    var switchedView = false
    defer {
      if switchedView {
        AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
      }
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    guard let convBtn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: true,
      scrollHint: SessionStore.shared.scrollHint(for: convId),
      allowScrollSearch: true
    ) else {
      fputs("[\(ts())] [dispatcher] failed conv=\(convId) reason=conv_not_found_in_sidebar\n", stderr)
      return .failed(reason: "conv_not_found_in_sidebar", title: nil)
    }
    let convRawLabel = AXSupport.axLabel(convBtn)
    if !request.allowMidTurnDelivery && isWorkingSidebarLabel(convRawLabel) {
      return bumpCollapsedBackoff(.deferred(
        reason: "turn_in_flight",
        detail: "",
        backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds,
        isTurnInFlight: true
      ))
    }

    // Collapsed sidebar where target row is already selected -> route through active-chat guards.
    if AXSupport.isConversationRowSelected(convBtn) {
      return bumpCollapsedBackoff(deliverToActiveConversation(
        request: request,
        window: window,
        preregisterStore: preregisterStore,
        geminiFrontmost: geminiFrontmost,
        defaultPrefix: defaultPrefix,
        defaultSuffix: defaultSuffix,
        didSettleInPreCheck: false,
        onBeforeUnlockSent: onBeforeUnlockSent
      ))
    }

    let convDisplayTitle = SessionManager.cleanDisplayTitle(from: convRawLabel)
    guard request.allowBackgroundSwitch else {
      return bumpCollapsedBackoff(.deferred(
        reason: "background_switch_disallowed",
        detail: "",
        backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds,
        isTurnInFlight: false
      ))
    }

    let pressErr = AXUIElementPerformAction(convBtn, kAXPressAction as CFString)
    if pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205 {
      fputs("[\(ts())] [dispatcher] failed conv=\(convId) reason=select_conv_err(\(pressErr.rawValue))\n", stderr)
      return .failed(reason: "select_conv_err(\(pressErr.rawValue))", title: convDisplayTitle)
    }
    switchedView = true

    guard let composer = AXSupport.waitFor(timeout: 3.5, pollMs: 80, { () -> AXUIElement? in
      guard let btn = AgentDispatcher.findConversationButton(convId: convId, in: window),
            AXSupport.isConversationRowSelected(btn) else {
        return nil
      }
      return Self.findComposer(in: window)
    }) else {
      fputs("[\(ts())] [dispatcher] failed conv=\(convId) reason=target_composer_timeout\n", stderr)
      return .failed(reason: "target_composer_timeout", title: convDisplayTitle)
    }

    if !request.allowMidTurnDelivery {
      if Self.findStopButton(in: window, composer: composer) != nil {
        return bumpCollapsedBackoff(.deferred(
          reason: "turn_in_flight",
          detail: "",
          backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds,
          isTurnInFlight: true
        ))
      }
      if request.ackedQueued || request.lastReason == "turn_in_flight" {
        usleep(Self.turnIdleSettleUsec)
        if Self.findStopButton(in: window, composer: composer) != nil {
          return bumpCollapsedBackoff(.deferred(
            reason: "turn_in_flight",
            detail: "",
            backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds,
            isTurnInFlight: true
          ))
        }
      }
    }

    if Self.composerHasAttachments(composer) {
      if request.fallbackPrefill {
        markPendingFallbackPrefill(convId: convId)
      }
      upsertAttention(
        convId: convId,
        title: convDisplayTitle,
        reasonKey: request.attentionReasonKey,
        detail: "Draft has attachments",
        scrollHint: SessionStore.shared.scrollHint(for: convId)
      )
      fputs("[\(ts())] [dispatcher] skipped (bg) conv=\(convId) reason=draft_has_attachments\n", stderr)
      return .manual(reason: "draft_has_attachments")
    }

    // Preserve plain-text draft in background conversations across the send.
    let rawDraft = AXSupport.axValueStr(composer)
    let trimmedDraft = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    let savedPlainDraft: String? = (!trimmedDraft.isEmpty && trimmedDraft != defaultPrefix && trimmedDraft != defaultSuffix) ? rawDraft : nil

    let sent = Self.writeComposerAndSend(
      window: window,
      composer: composer,
      text: request.messageText,
      restoreOnFailure: savedPlainDraft
    )
    if sent {
      onBeforeUnlockSent?("sent_bg")
      if let draftToRestore = savedPlainDraft {
        usleep(120_000)
        let restoreComposer = Self.findComposer(in: window) ?? composer
        _ = AXUIElementSetAttributeValue(
          restoreComposer,
          kAXValueAttribute as CFString,
          draftToRestore as CFTypeRef
        )
      }
      clearFallbackPrefill(convId: convId)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: convId, clearDismissed: true)
      TakeoverOverlayController.shared.triggerPulse(duration: 2.0, reason: request.pulseReason)
      fputs(
        "[\(ts())] [dispatcher] sent (bg) conv=\(convId) source=\(request.source) restoredDraft=\(savedPlainDraft != nil) mentions=\(request.mentionNames)\n",
        stderr
      )
      return .sent(mode: "sent_bg")
    } else {
      if request.allowMidTurnDelivery && Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: composer) {
        fputs("[\(ts())] [dispatcher] deferred (bg) conv=\(convId) reason=turn_in_flight detail=mid_turn_send_unavailable\n", stderr)
        return bumpCollapsedBackoff(.deferred(
          reason: "turn_in_flight",
          detail: "mid_turn_send_unavailable",
          backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds,
          isTurnInFlight: true
        ))
      }
      if request.fallbackPrefill {
        markPendingFallbackPrefill(convId: convId)
      }
      fputs("[\(ts())] [dispatcher] failed (bg) conv=\(convId) reason=send_failed\n", stderr)
      return .failed(reason: "send_failed", title: convDisplayTitle)
    }
  }

  private func checkActiveComposerGuards(
    request: DeliveryRequest,
    window: AXUIElement,
    composer: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    defaultPrefix: String,
    defaultSuffix: String,
    holdingUiLock: Bool
  ) -> DeliveryOutcome? {
    let convId = request.convId
    if Self.composerHasAttachments(composer) {
      if request.fallbackPrefill && !holdingUiLock {
        // Keep lockless pre-check strictly read-only; acquire UiAutomationLock before mutating composer.
        return nil
      }
      if request.fallbackPrefill {
        markPendingFallbackPrefill(convId: convId)
        _ = applyFallbackPrefillDetailed(
          convId: convId,
          composer: composer,
          preregisterStore: preregisterStore,
          geminiFrontmost: geminiFrontmost,
          holdingUiLock: holdingUiLock
        )
      }
      upsertAttention(
        convId: convId,
        title: Self.resolveDisplayTitle(for: convId, in: window),
        reasonKey: request.attentionReasonKey,
        detail: "Draft has attachments",
        scrollHint: SessionStore.shared.scrollHint(for: convId)
      )
      fputs("[\(ts())] [dispatcher] skipped conv=\(convId) reason=active_draft_has_attachments\n", stderr)
      return .manual(reason: "draft_has_attachments")
    }

    let curDraft = AXSupport.axValueStr(composer).trimmingCharacters(in: .whitespacesAndNewlines)
    let hasMeaningfulDraft = !curDraft.isEmpty && curDraft != defaultPrefix && curDraft != defaultSuffix
    let recentlyTyped = geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds
    let hasIme = Self.hasActiveMarkedText(composer)

    if hasMeaningfulDraft && !recentlyTyped && !hasIme {
      if request.fallbackPrefill {
        if !holdingUiLock {
          // Keep lockless pre-check strictly read-only; acquire UiAutomationLock before mutating composer.
          return nil
        }
        markPendingFallbackPrefill(convId: convId)
        let outcome = applyFallbackPrefillDetailed(
          convId: convId,
          composer: composer,
          preregisterStore: preregisterStore,
          geminiFrontmost: geminiFrontmost,
          holdingUiLock: holdingUiLock
        )
        let detail: String
        let receiptReason: String
        switch outcome {
        case .injected:
          detail = "Appended @MCP to draft"
          receiptReason = "draft_appended"
        case .alreadyPresent:
          detail = "Draft ready with @MCP"
          receiptReason = "draft_ready"
        case .deferred:
          detail = "Pending manual @MCP"
          receiptReason = "draft_pending"
        }
        upsertAttention(
          convId: convId,
          title: Self.resolveDisplayTitle(for: convId, in: window),
          reasonKey: request.attentionReasonKey,
          detail: detail,
          scrollHint: SessionStore.shared.scrollHint(for: convId)
        )
        fputs("[\(ts())] [dispatcher] skipped conv=\(convId) reason=active_draft_appended outcome=\(outcome)\n", stderr)
        return .manual(reason: receiptReason)
      }
      // Non-fallback hook (e.g. wake) with an idle user draft -> wait for the user to finish/clear draft.
      return .deferred(
        reason: "user_editing_active_chat",
        detail: "hasDraft=true recentKey=false ime=false",
        backoffSeconds: Self.retryBackoffSeconds,
        isTurnInFlight: false
      )
    }

    if hasMeaningfulDraft || recentlyTyped || hasIme {
      return .deferred(
        reason: "user_editing_active_chat",
        detail: "hasDraft=\(hasMeaningfulDraft) recentKey=\(recentlyTyped) ime=\(hasIme)",
        backoffSeconds: Self.retryBackoffSeconds,
        isTurnInFlight: false
      )
    }

    return nil
  }

  private func deliverToActiveConversation(
    request: DeliveryRequest,
    window: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    defaultPrefix: String,
    defaultSuffix: String,
    didSettleInPreCheck: Bool,
    onBeforeUnlockSent: ((String) -> Void)? = nil
  ) -> DeliveryOutcome {
    let convId = request.convId
    if !request.allowMidTurnDelivery {
      let initialComposer = Self.findComposer(in: window)
      if Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: initialComposer) {
        return .deferred(
          reason: "turn_in_flight",
          detail: "",
          backoffSeconds: Self.turnInFlightRetryBackoffSeconds,
          isTurnInFlight: true
        )
      }
      if !didSettleInPreCheck && (request.ackedQueued || request.lastReason == "turn_in_flight") {
        usleep(Self.turnIdleSettleUsec)
        let settledComposer = Self.findComposer(in: window)
        if Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: settledComposer) {
          return .deferred(
            reason: "turn_in_flight",
            detail: "",
            backoffSeconds: Self.turnInFlightRetryBackoffSeconds,
            isTurnInFlight: true
          )
        }
      }
    }
    guard let composer = Self.findComposer(in: window) else {
      fputs("[\(ts())] [dispatcher] failed conv=\(convId) reason=composer_not_found\n", stderr)
      return .failed(reason: "composer_not_found", title: nil)
    }

    if let guardOutcome = checkActiveComposerGuards(
      request: request,
      window: window,
      composer: composer,
      preregisterStore: preregisterStore,
      geminiFrontmost: geminiFrontmost,
      defaultPrefix: defaultPrefix,
      defaultSuffix: defaultSuffix,
      holdingUiLock: true
    ) {
      return guardOutcome
    }

    let sent = Self.writeComposerAndSend(window: window, composer: composer, text: request.messageText)
    if sent {
      onBeforeUnlockSent?("sent_active")
      clearFallbackPrefill(convId: convId)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: convId, clearDismissed: true)
      TakeoverOverlayController.shared.triggerPulse(duration: 2.0, reason: request.pulseReason)
      fputs(
        "[\(ts())] [dispatcher] sent (active) conv=\(convId) source=\(request.source) mentions=\(request.mentionNames)\n",
        stderr
      )
      return .sent(mode: "sent_active")
    } else {
      if request.allowMidTurnDelivery && Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: composer) {
        fputs("[\(ts())] [dispatcher] deferred (active) conv=\(convId) reason=turn_in_flight detail=mid_turn_send_unavailable\n", stderr)
        return .deferred(
          reason: "turn_in_flight",
          detail: "mid_turn_send_unavailable",
          backoffSeconds: Self.turnInFlightRetryBackoffSeconds,
          isTurnInFlight: true
        )
      }
      if request.fallbackPrefill {
        markPendingFallbackPrefill(convId: convId)
      }
      fputs("[\(ts())] [dispatcher] failed (active) conv=\(convId) reason=send_failed\n", stderr)
      return .failed(reason: "send_failed", title: nil)
    }
  }
}
