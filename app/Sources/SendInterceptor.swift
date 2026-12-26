import AppKit
import ApplicationServices
import Carbon
import Darwin

// MARK: - Pre-Send Silent MCP Pre-Registration Interceptor (CGEventTap)

/// Intercepts Return key presses and left-clicks on Gemini's Submit button (`send_button`)
/// right before a user message is sent, prepending any un-registered (or epoch-outdated)
/// MCP `@mentions` without disturbing the user while typing.
///
/// Safety guards:
/// - Only active when `com.google.GeminiMacOS` is the frontmost application.
/// - Never intercepts Shift/Cmd/Opt/Ctrl+Return, IME composition (marked text),
///   `@mention` autocomplete popovers, empty drafts, or plain "Ask Gemini" new chats.
/// - Never interferes with conversations whose recorded per-MCP epochs already match config.
final class SendInterceptor {
  private let store: McpPreregisterStore
  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var isInjecting = false
  private var suppressLeftMouseUpUntil: Date = .distantPast
  private var active = false

  var isRunning: Bool { active }

  init(store: McpPreregisterStore = .shared) {
    self.store = store
  }

  @discardableResult
  func start() -> Bool {
    if active { return true }
    let mask: CGEventMask =
      (1 << CGEventType.keyDown.rawValue)
      | (1 << CGEventType.leftMouseDown.rawValue)
      | (1 << CGEventType.leftMouseUp.rawValue)

    let refcon = Unmanaged.passUnretained(self).toOpaque()
    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: sendInterceptorTapCallback,
      userInfo: refcon
    ) else {
      fputs(
        "[\(ts())] [preregister] CGEventTap unavailable (check Accessibility/Input Monitoring); falling back to empty-composer prefill\n",
        stderr
      )
      return false
    }

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    self.eventTap = tap
    self.runLoopSource = source
    self.active = true
    fputs("[\(ts())] [preregister] CGEventTap active (mode=on_send)\n", stderr)
    return true
  }

  func stop() {
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
    }
    if let src = runLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
    }
    runLoopSource = nil
    eventTap = nil
    active = false
  }

  deinit {
    stop()
  }

  fileprivate func handleEvent(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent
  ) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: true)
        fputs("[\(ts())] [preregister] re-enabled CGEventTap after disable event (\(type.rawValue))\n", stderr)
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .leftMouseUp {
      if Date() < suppressLeftMouseUpUntil {
        suppressLeftMouseUpUntil = .distantPast
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    // Fast-path exit (<0.02ms) when not in Gemini, injecting, or disabled.
    if isInjecting || ApproverEngine.externalUiBusy {
      return Unmanaged.passUnretained(event)
    }
    let snap = store.snapshot()
    guard snap.enabled, snap.mode == .onSend else {
      return Unmanaged.passUnretained(event)
    }
    guard let front = NSWorkspace.shared.frontmostApplication,
          front.bundleIdentifier == "com.google.GeminiMacOS" else {
      return Unmanaged.passUnretained(event)
    }
    let pid = front.processIdentifier

    if type == .keyDown {
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      guard keyCode == Int64(kVK_Return) || keyCode == Int64(kVK_ANSI_KeypadEnter) else {
        return Unmanaged.passUnretained(event)
      }
      // Allow Shift+Return (newline) and any modifier combos.
      let disallowedModifiers: CGEventFlags = [.maskShift, .maskCommand, .maskAlternate, .maskControl]
      if !event.flags.intersection(disallowedModifiers).isEmpty {
        return Unmanaged.passUnretained(event)
      }
      if tryInterceptReturn(pid: pid) {
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .leftMouseDown {
      if tryInterceptSendButtonClick(pid: pid, location: event.location) {
        suppressLeftMouseUpUntil = Date().addingTimeInterval(0.35)
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    return Unmanaged.passUnretained(event)
  }

  // MARK: - Return Key Interception

  private func tryInterceptReturn(pid: pid_t) -> Bool {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.25)

    var focusedRaw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRaw) == .success,
          let focusedObj = focusedRaw else {
      return false
    }
    let focused = unsafeBitCast(focusedObj, to: AXUIElement.self)
    guard AXSupport.axRole(focused) == (kAXTextAreaRole as String) else {
      return false
    }

    let desc = attr(focused, kAXDescriptionAttribute)
    guard shouldInterceptComposer(desc: desc) else {
      return false
    }

    // Never hijack Return while IME (Chinese/Japanese/Korean) has active marked composition text.
    if hasActiveMarkedText(focused) {
      return false
    }

    let draft = attr(focused, kAXValueAttribute)
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return false
    }

    guard let window = enclosingWindow(of: focused, fallbackApp: axApp) else {
      return false
    }

    // Never hijack Return while an @mention / skill autocomplete popover is open.
    if hasOpenAutocompletePopover(in: window, draft: draft) {
      return false
    }

    // Only intercept when Gemini's send_button is currently present & enabled (confirms Return will send).
    guard let sendBtn = findSendButton(in: window),
          AXSupport.axEnabled(sendBtn) else {
      return false
    }

    return dispatchSilentInjection(
      pid: pid,
      window: window,
      composer: focused,
      sendButton: sendBtn,
      draft: draft,
      trigger: "return"
    )
  }

  // MARK: - Submit Button Click Interception

  private func tryInterceptSendButtonClick(pid: pid_t, location: CGPoint) -> Bool {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.25)

    // Prefer direct window -> send_button frame hit-testing over AXUIElementCopyElementAtPosition,
    // because SwiftUI overlays often return an outer container/scrollview instead of send_button.
    var matchedWindow: AXUIElement? = nil
    var matchedSendBtn: AXUIElement? = nil
    for win in AXSupport.axWindows(pid: pid) {
      if let wf = AXSupport.axFrame(win), !wf.insetBy(dx: -4, dy: -4).contains(location) {
        continue
      }
      if let btn = findSendButton(in: win),
         AXSupport.axEnabled(btn),
         let bf = AXSupport.axFrame(btn),
         bf.insetBy(dx: -6, dy: -6).contains(location) {
        matchedWindow = win
        matchedSendBtn = btn
        break
      }
    }

    if matchedSendBtn == nil {
      var hitEl: AXUIElement?
      if AXUIElementCopyElementAtPosition(axApp, Float(location.x), Float(location.y), &hitEl) == .success,
         let startEl = hitEl,
         let btn = findEnclosingSendButton(from: startEl),
         AXSupport.axEnabled(btn),
         let win = enclosingWindow(of: btn, fallbackApp: axApp) {
        matchedWindow = win
        matchedSendBtn = btn
      }
    }

    guard let window = matchedWindow, let sendBtn = matchedSendBtn else {
      return false
    }

    guard let (composer, desc) = findActiveComposer(in: window) else {
      return false
    }
    guard shouldInterceptComposer(desc: desc) else {
      return false
    }

    let draft = attr(composer, kAXValueAttribute)
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return false
    }

    return dispatchSilentInjection(
      pid: pid,
      window: window,
      composer: composer,
      sendButton: sendBtn,
      draft: draft,
      trigger: "click"
    )
  }

  // MARK: - Shared Injection & Accounting

  private func dispatchSilentInjection(
    pid: pid_t,
    window: AXUIElement,
    composer: AXUIElement,
    sendButton: AXUIElement,
    draft: String,
    trigger: String
  ) -> Bool {
    let view = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    let convId: String?
    switch view {
    case .conversation(let id):
      convId = id
    case .newChat:
      convId = nil
    case .connectors, .unknown:
      // Unknown view: treat conservatively — only inject if composer explicitly says Assign task / What's next.
      convId = nil
    }

    let eval = store.evaluate(conversationId: convId, draftText: draft)

    // Record any MCPs the user typed manually into epoch accounting without modifying their message.
    if eval.missing.isEmpty {
      if !eval.manualMatches.isEmpty {
        if let cid = convId {
          store.markInjected(conversationId: cid, entries: eval.manualMatches)
          fputs(
            "[\(ts())] [preregister] recorded manual mention(s) conv=\(cid) mcps=[\(eval.manualMatches.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", "))]\n",
            stderr
          )
        } else {
          scheduleNewConversationAccounting(pid: pid, entries: eval.manualMatches)
        }
      }
      return false
    }

    let prefix = store.formatPrefix(for: eval.missing)
    let updatedDraft = prefix + draft
    let allEntriesToRecord = eval.missing + eval.manualMatches

    isInjecting = true
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      defer { self.isInjecting = false }

      let setErr = AXUIElementSetAttributeValue(
        composer,
        kAXValueAttribute as CFString,
        updatedDraft as CFTypeRef
      )
      guard setErr == .success else {
        fputs("[\(ts())] [preregister] failed to set composer AXValue err=\(setErr.rawValue); sending original\n", stderr)
        _ = AXSupport.press(sendButton)
        return
      }

      // Give SwiftUI a brief beat if send_button toggles enabled state after AXValue mutation.
      let readyBtn = AXSupport.waitFor(timeout: 0.45, pollMs: 25) { () -> AXUIElement? in
        if AXSupport.axEnabled(sendButton) { return sendButton }
        if let fresh = self.findSendButton(in: window),
           AXSupport.axEnabled(fresh) {
          return fresh
        }
        return nil
      } ?? sendButton

      let pressErr = AXUIElementPerformAction(readyBtn, kAXPressAction as CFString)
      let mcpSummary = eval.missing.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", ")
      fputs(
        "[\(ts())] [preregister] trigger=\(trigger) conv=\(convId ?? "<new-chat>") injected=[\(mcpSummary)] press_err=\(pressErr.rawValue)\n",
        stderr
      )

      if let cid = convId {
        self.store.markInjected(conversationId: cid, entries: allEntriesToRecord)
      } else {
        self.scheduleNewConversationAccounting(pid: pid, entries: allEntriesToRecord)
      }
    }

    return true
  }

  /// After sending the first message in a brand-new chat, poll briefly for the newly created
  /// sidebar conversation ID (`sidebar.conversation.c_<hex>`) and bind the injected MCP epochs to it.
  private func scheduleNewConversationAccounting(pid: pid_t, entries: [McpPreregisterEntry]) {
    let delays: [TimeInterval] = [0.8, 1.8, 3.2]
    var recorded = false
    for delay in delays {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self = self, !recorded else { return }
        guard let win = AXSupport.axWindows(pid: pid).first else { return }
        let view = AXSupport.captureActiveViewWithoutTogglingSidebar(window: win)
        if case .conversation(let newId) = view {
          recorded = true
          self.store.markInjected(conversationId: newId, entries: entries)
          fputs(
            "[\(ts())] [preregister] bound new conv=\(newId) mcps=[\(entries.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", "))]\n",
            stderr
          )
        }
      }
    }
  }

  // MARK: - AX Helpers

  /// Only intercept Task new-chat composers ("分配任务" / "Assign a task") and existing conversation
  /// follow-up composers ("接下来做什么" / "What's next"). Never hijack plain Chat ("问问 Gemini" / "Ask Gemini").
  private func shouldInterceptComposer(desc: String) -> Bool {
    if isNewTaskComposerDescription(desc) { return true }
    let low = desc.lowercased()
    return desc.contains("接下来做什么")
      || desc.contains("下一步做什么")
      || low.contains("what's next")
  }

  private func hasActiveMarkedText(_ element: AXUIElement) -> Bool {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, "AXMarkedTextRange" as CFString, &val)
    guard err == .success, let raw = val else { return false }
    if CFGetTypeID(raw) == AXValueGetTypeID() {
      let axVal = unsafeBitCast(raw, to: AXValue.self)
      var range = CFRange(location: 0, length: 0)
      if AXValueGetType(axVal) == .cfRange, AXValueGetValue(axVal, .cfRange, &range) {
        return range.length > 0
      }
    }
    return false
  }

  private func hasOpenAutocompletePopover(in window: AXUIElement, draft: String) -> Bool {
    // Fast check: only inspect for popovers if the draft contains '@' near the end.
    guard draft.contains("@") else { return false }
    let trimmedEnd = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasTrailingAtToken: Bool = {
      if let lastAt = trimmedEnd.lastIndex(of: "@") {
        let after = trimmedEnd[trimmedEnd.index(after: lastAt)...]
        return !after.contains("\n") && after.count <= 40
      }
      return false
    }()
    guard hasTrailingAtToken else { return false }
    return findInChatArea(in: window, maxNodes: 200, matching: { el in
      let role = AXSupport.axRole(el)
      return role == "AXPopover" || role == "AXMenu"
    }) != nil
  }

  private func findEnclosingSendButton(from el: AXUIElement) -> AXUIElement? {
    var cur: AXUIElement? = el
    for _ in 0..<4 {
      guard let node = cur else { break }
      if AXSupport.axId(node) == "send_button" { return node }
      if AXSupport.axRole(node) == (kAXButtonRole as String) {
        let desc = attr(node, kAXDescriptionAttribute)
        let title = attr(node, kAXTitleAttribute)
        if desc == "提交" || title == "提交" || desc.lowercased() == "submit" || title.lowercased() == "submit" {
          return node
        }
      }
      cur = parentOf(node)
    }
    return nil
  }

  private func enclosingWindow(of el: AXUIElement, fallbackApp: AXUIElement) -> AXUIElement? {
    var winRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRaw) == .success,
       let obj = winRaw {
      return unsafeBitCast(obj, to: AXUIElement.self)
    }
    var winsRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(fallbackApp, kAXWindowsAttribute as CFString, &winsRaw) == .success,
       let wins = winsRaw as? [AXUIElement],
       let first = wins.first {
      return first
    }
    return nil
  }

  /// Shallow BFS over chat content that prunes AXOutline / AXMenuBar / AXToolbar so we never
  /// trigger sidebar re-materialization jitter during send interception.
  private func findInChatArea(
    in root: AXUIElement,
    maxNodes: Int = 260,
    matching predicate: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    var queue: [AXUIElement] = [root]
    var head = 0
    while head < queue.count && head < maxNodes {
      let cur = queue[head]
      head += 1
      if head > 1 {
        let role = AXSupport.axRole(cur)
        if role == "AXOutline" || role == "AXMenuBar" || role == "AXToolbar" {
          continue
        }
        if predicate(cur) { return cur }
        if role == "AXStaticText" || role == "AXImage" { continue }
      }
      for child in AXSupport.axChildren(cur) {
        queue.append(child)
      }
    }
    return nil
  }

  private func findSendButton(in window: AXUIElement) -> AXUIElement? {
    findInChatArea(in: window, maxNodes: 260, matching: { el in
      AXSupport.axId(el) == "send_button"
    })
  }

  private func findActiveComposer(in window: AXUIElement) -> (AXUIElement, String)? {
    guard let el = findInChatArea(in: window, maxNodes: 260, matching: { node in
      guard AXSupport.axRole(node) == (kAXTextAreaRole as String) else { return false }
      return isComposerDescription(attr(node, kAXDescriptionAttribute))
    }) else {
      return nil
    }
    return (el, attr(el, kAXDescriptionAttribute))
  }
}

private func sendInterceptorTapCallback(
  proxy: CGEventTapProxy,
  type: CGEventType,
  event: CGEvent,
  userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  guard let userInfo = userInfo else {
    return Unmanaged.passUnretained(event)
  }
  let interceptor = Unmanaged<SendInterceptor>.fromOpaque(userInfo).takeUnretainedValue()
  return interceptor.handleEvent(proxy: proxy, type: type, event: event)
}
