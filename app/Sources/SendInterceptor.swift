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
/// - Yields whenever cross-process UI automation (`UiAutomationLock`) is active.
/// - Never intercepts Shift/Cmd/Opt/Ctrl+Return, IME composition (marked text),
///   `@mention` autocomplete popovers (even mid-draft), empty drafts, or plain "Ask Gemini" new chats.
/// - Never blocks `CFRunLoopGetMain()` with `usleep`; retries send via non-blocking `asyncAfter`.
final class SendInterceptor {
  private let store: McpPreregisterStore
  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var isInjecting = false
  private var suppressNextLeftMouseUp = false
  private var suppressLeftMouseUpDeadline: Date = .distantPast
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
      if suppressNextLeftMouseUp {
        suppressNextLeftMouseUp = false
        if Date() < suppressLeftMouseUpDeadline {
          suppressLeftMouseUpDeadline = .distantPast
          return nil
        }
        suppressLeftMouseUpDeadline = .distantPast
      }
      return Unmanaged.passUnretained(event)
    }

    // Ultra-fast zero-syscall exits for unrelated keys, non-Gemini apps, or in-flight injection.
    if isInjecting {
      return Unmanaged.passUnretained(event)
    }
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
    } else if type != .leftMouseDown {
      return Unmanaged.passUnretained(event)
    }

    guard let front = NSWorkspace.shared.frontmostApplication,
          front.bundleIdentifier == "com.google.GeminiMacOS" else {
      return Unmanaged.passUnretained(event)
    }
    if UiAutomationLock.shared.isBusy() {
      return Unmanaged.passUnretained(event)
    }
    let snap = store.snapshot()
    guard snap.enabled, snap.mode == .onSend else {
      return Unmanaged.passUnretained(event)
    }
    let pid = front.processIdentifier

    if type == .keyDown {
      if tryInterceptReturn(pid: pid) {
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .leftMouseDown {
      if tryInterceptSendButtonClick(pid: pid, location: event.location) {
        suppressNextLeftMouseUp = true
        suppressLeftMouseUpDeadline = Date().addingTimeInterval(2.0)
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    return Unmanaged.passUnretained(event)
  }

  // MARK: - Return Key Interception

  private func tryInterceptReturn(pid: pid_t) -> Bool {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.15)

    var focusedRaw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRaw) == .success,
          let focusedObj = focusedRaw else {
      return false
    }
    let focused = unsafeBitCast(focusedObj, to: AXUIElement.self)
    AXUIElementSetMessagingTimeout(focused, 0.15)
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
    AXUIElementSetMessagingTimeout(window, 0.15)

    // Never hijack Return while an @mention / skill autocomplete popover is open (including mid-draft).
    if hasOpenAutocompletePopover(in: window, composer: focused, draft: draft) {
      return false
    }

    // Only intercept when Gemini's send_button is currently present & enabled (confirms Return will send).
    guard let sendBtn = findSendButton(in: window),
          AXSupport.axEnabled(sendBtn) else {
      return false
    }

    return dispatchSilentInjection(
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
    AXUIElementSetMessagingTimeout(axApp, 0.15)

    // Step 1: Fast O(1) element-at-position probe first so clicks elsewhere in Gemini never pay BFS cost.
    var matchedWindow: AXUIElement? = nil
    var matchedSendBtn: AXUIElement? = nil
    var hitEl: AXUIElement?
    if AXUIElementCopyElementAtPosition(axApp, Float(location.x), Float(location.y), &hitEl) == .success,
       let startEl = hitEl {
      AXUIElementSetMessagingTimeout(startEl, 0.15)
      if let btn = findEnclosingSendButton(from: startEl),
         AXSupport.axEnabled(btn),
         let win = enclosingWindow(of: btn, fallbackApp: axApp) {
        AXUIElementSetMessagingTimeout(win, 0.15)
        matchedWindow = win
        matchedSendBtn = btn
      } else {
        // Step 2: SwiftUI hit-testing sometimes returns an outer container/scrollview instead of send_button.
        // Only pay the pruned BFS cost when the click actually lands in the lower half of the window
        // (where Gemini's composer submit button lives) and the hit element is a non-text container.
        let hitRole = AXSupport.axRole(startEl)
        let couldBeSwiftUIOverlay = hitRole == "AXGroup" || hitRole == "AXScrollArea"
          || hitRole == "AXImage" || hitRole == "AXButton" || hitRole == "AXUnknown"
        if couldBeSwiftUIOverlay,
           let win = enclosingWindow(of: startEl, fallbackApp: axApp) {
          AXUIElementSetMessagingTimeout(win, 0.15)
          if let wf = AXSupport.axFrame(win),
             location.y >= wf.minY + wf.height * 0.45,
             let btn = findSendButton(in: win),
             AXSupport.axEnabled(btn),
             let bf = AXSupport.axFrame(btn),
             bf.insetBy(dx: -6, dy: -6).contains(location) {
            matchedWindow = win
            matchedSendBtn = btn
          }
        }
      }
    }

    guard let window = matchedWindow, let sendBtn = matchedSendBtn else {
      return false
    }

    guard let (composer, desc) = findActiveComposer(in: window) else {
      return false
    }
    AXUIElementSetMessagingTimeout(composer, 0.15)
    guard shouldInterceptComposer(desc: desc) else {
      return false
    }

    let draft = attr(composer, kAXValueAttribute)
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return false
    }

    return dispatchSilentInjection(
      window: window,
      composer: composer,
      sendButton: sendBtn,
      draft: draft,
      trigger: "click"
    )
  }

  // MARK: - Shared Injection & Accounting (Non-Blocking on Main RunLoop)

  private func dispatchSilentInjection(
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
    case .newChat, .connectors, .unknown:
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
          let existingIds = AXSupport.collectVisibleConversationIds(in: window)
          scheduleNewConversationAccounting(
            window: window,
            existingIds: existingIds,
            entries: eval.manualMatches
          )
        }
      }
      return false
    }

    let prefix = store.formatPrefix(for: eval.missing)
    let updatedDraft = prefix + draft
    let allEntriesToRecord = eval.missing + eval.manualMatches
    let existingIdsBeforeSend: Set<String> = convId == nil
      ? AXSupport.collectVisibleConversationIds(in: window)
      : []

    isInjecting = true
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      AXUIElementSetMessagingTimeout(composer, 0.25)
      AXUIElementSetMessagingTimeout(window, 0.25)

      let setErr = AXUIElementSetAttributeValue(
        composer,
        kAXValueAttribute as CFString,
        updatedDraft as CFTypeRef
      )
      guard setErr == .success else {
        fputs("[\(ts())] [preregister] failed to set composer AXValue err=\(setErr.rawValue); sending original\n", stderr)
        _ = AXSupport.press(sendButton)
        self.isInjecting = false
        return
      }

      self.pressSendButtonAsync(
        window: window,
        composer: composer,
        initialButton: sendButton,
        convId: convId,
        existingIdsBeforeSend: existingIdsBeforeSend,
        missing: eval.missing,
        allEntriesToRecord: allEntriesToRecord,
        trigger: trigger,
        attempt: 0
      )
    }

    return true
  }

  /// Non-blocking retry loop on main queue so `CGEventTap` (attached to main RunLoop) is never stalled by `usleep`.
  private func pressSendButtonAsync(
    window: AXUIElement,
    composer: AXUIElement,
    initialButton: AXUIElement,
    convId: String?,
    existingIdsBeforeSend: Set<String>,
    missing: [McpPreregisterEntry],
    allEntriesToRecord: [McpPreregisterEntry],
    trigger: String,
    attempt: Int
  ) {
    let maxAttempts = 10
    let readyBtn: AXUIElement?
    if AXSupport.axEnabled(initialButton) {
      readyBtn = initialButton
    } else if let fresh = findSendButton(in: window), AXSupport.axEnabled(fresh) {
      readyBtn = fresh
    } else {
      readyBtn = nil
    }

    if readyBtn == nil && attempt < maxAttempts {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
        self?.pressSendButtonAsync(
          window: window,
          composer: composer,
          initialButton: initialButton,
          convId: convId,
          existingIdsBeforeSend: existingIdsBeforeSend,
          missing: missing,
          allEntriesToRecord: allEntriesToRecord,
          trigger: trigger,
          attempt: attempt + 1
        )
      }
      return
    }

    let targetBtn = readyBtn ?? initialButton
    AXUIElementSetMessagingTimeout(targetBtn, 0.25)
    let pressErr = AXUIElementPerformAction(targetBtn, kAXPressAction as CFString)
    isInjecting = false

    let mcpSummary = missing.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", ")
    fputs(
      "[\(ts())] [preregister] trigger=\(trigger) conv=\(convId ?? "<new-chat>") injected=[\(mcpSummary)] press_err=\(pressErr.rawValue)\n",
      stderr
    )

    // Verify send actually succeeded before committing epoch accounting (tolerate SwiftUI's spurious -25200/-25205
    // only if the composer clears shortly after).
    let hardFailure = pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205
    if hardFailure {
      return
    }

    let recordAfterVerify = { [weak self] in
      guard let self = self else { return }
      if let cid = convId {
        self.store.markInjected(conversationId: cid, entries: allEntriesToRecord)
      } else {
        self.scheduleNewConversationAccounting(
          window: window,
          existingIds: existingIdsBeforeSend,
          entries: allEntriesToRecord
        )
      }
    }

    if pressErr == .success {
      recordAfterVerify()
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        let remaining = attr(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if remaining.isEmpty {
          recordAfterVerify()
        }
      }
    }
  }

  /// After sending the first message in a brand-new chat, poll the exact target `window` for a newly
  /// created sidebar conversation ID that was NOT present in `existingIds` before send.
  private func scheduleNewConversationAccounting(
    window: AXUIElement,
    existingIds: Set<String>,
    entries: [McpPreregisterEntry]
  ) {
    let delays: [TimeInterval] = [0.8, 1.8, 3.2]
    var recorded = false
    for delay in delays {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self = self, !recorded else { return }
        AXUIElementSetMessagingTimeout(window, 0.25)
        let view = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
        if case .conversation(let newId) = view, !existingIds.contains(newId) {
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

  private func hasOpenAutocompletePopover(
    in window: AXUIElement,
    composer: AXUIElement,
    draft: String
  ) -> Bool {
    guard draft.contains("@") else { return false }

    // Inspect up to 40 UTF-16 code units before the current caret so mid-draft @mention popovers are caught too.
    let prefixBeforeCaret: String = {
      var selRaw: CFTypeRef?
      if AXUIElementCopyAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, &selRaw) == .success,
         let raw = selRaw,
         CFGetTypeID(raw) == AXValueGetTypeID() {
        let axVal = unsafeBitCast(raw, to: AXValue.self)
        var range = CFRange(location: 0, length: 0)
        if AXValueGetType(axVal) == .cfRange, AXValueGetValue(axVal, .cfRange, &range) {
          let utf16 = draft.utf16
          let caret = max(0, min(range.location, utf16.count))
          let startOffset = max(0, caret - 40)
          let startIdx = utf16.index(utf16.startIndex, offsetBy: startOffset)
          let endIdx = utf16.index(utf16.startIndex, offsetBy: caret)
          if let s = String(utf16[startIdx..<endIdx]) {
            return s
          }
        }
      }
      return String(draft.suffix(40))
    }()

    guard let lastAt = prefixBeforeCaret.lastIndex(of: "@") else { return false }
    let afterAt = prefixBeforeCaret[prefixBeforeCaret.index(after: lastAt)...]
    guard !afterAt.contains("\n") else { return false }

    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 200, matching: { el in
      let role = AXSupport.axRole(el)
      return role == "AXPopover" || role == "AXMenu"
    }) != nil
  }

  private func findEnclosingSendButton(from el: AXUIElement) -> AXUIElement? {
    var cur: AXUIElement? = el
    for _ in 0..<4 {
      guard let node = cur else { break }
      AXUIElementSetMessagingTimeout(node, 0.15)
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

  private func findSendButton(in window: AXUIElement) -> AXUIElement? {
    AXSupport.findInChatAreaPruned(in: window, maxNodes: 260, matching: { el in
      AXSupport.axId(el) == "send_button"
    })
  }

  private func findActiveComposer(in window: AXUIElement) -> (AXUIElement, String)? {
    guard let el = AXSupport.findInChatAreaPruned(in: window, maxNodes: 260, matching: { node in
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
