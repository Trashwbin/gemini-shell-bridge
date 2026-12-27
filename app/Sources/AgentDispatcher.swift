import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// MARK: - Native Subagent AX Primitives (dispatch / send / delete / probe / stop)

struct AgentDispatchResult: Codable {
  let ok: Bool
  let conv_id: String
  let title: String
  let injected_mcps: [String]
  let model_note: String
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
        || AXSupport.findById("sidebar_toggle", in: win) != nil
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

  private static func findConversationButton(
    convId: String,
    in window: AXUIElement,
    allowScrollTopRetry: Bool = false
  ) -> AXUIElement? {
    guard convId.hasPrefix("sidebar.conversation.") else { return nil }
    func scanVisible() -> AXUIElement? {
      guard let outline = AXSupport.findOutlineShallow(in: window) else { return nil }
      for row in AXSupport.axVisibleRows(outline) {
        if let btn = AXSupport.findFirst(in: row, maxNodes: 16, matching: {
          AXSupport.axRole($0) == (kAXButtonRole as String) && AXSupport.axId($0) == convId
        }) {
          return btn
        }
      }
      return nil
    }
    if let hit = scanVisible() { return hit }
    if allowScrollTopRetry {
      AXSupport.scrollSidebarOutlineToTopSilently(window: window)
      usleep(120_000)
      if let hit = scanVisible() { return hit }
    }
    return nil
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
    AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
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

  private static func trySelectModel(_ requestedModel: String, in window: AXUIElement, pid: pid_t) -> String {
    let target = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return "" }
    let targetLower = target.lowercased()

    // Find Gemini's model picker button near the composer.
    let pickerBtn = AXSupport.findInChatAreaPruned(in: window, maxNodes: 280) { el in
      let role = AXSupport.axRole(el)
      guard role == (kAXButtonRole as String) || role == (kAXPopUpButtonRole as String) else {
        return false
      }
      let id = AXSupport.axId(el).lowercased()
      if id.contains("model") || id.contains("mode-picker") || id.contains("mode_picker") {
        return true
      }
      let desc = AXSupport.axDesc(el).lowercased()
      let title = AXSupport.axTitle(el).lowercased()
      let combined = "\(desc) \(title)"
      return combined.contains("模式选择器")
        || combined.contains("model picker")
        || combined.contains("select model")
        || combined.contains("neon")
        || combined.contains("hydrogen")
        || combined.contains("carbon")
        || combined.contains("2.5 pro")
        || combined.contains("2.5 flash")
        || combined.contains("gemini 3")
    }

    guard let picker = pickerBtn else {
      return "model_picker_not_found"
    }
    let currentLabel = "\(AXSupport.axDesc(picker)) \(AXSupport.axTitle(picker))".lowercased()
    if currentLabel.contains(targetLower) {
      return "already:\(target)"
    }

    let pressErr = AXUIElementPerformAction(picker, kAXPressAction as CFString)
    if pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205 {
      return "picker_press_failed:\(pressErr.rawValue)"
    }

    let axApp = AXUIElementCreateApplication(pid)
    let matchedItem = AXSupport.waitFor(timeout: 1.5, pollMs: 80) { () -> AXUIElement? in
      // Prefer explicit popup/popover/menu containers and prune AXOutline so we never click sidebar chats.
      if let menu = findOpenContextMenu(pid: pid, axApp: axApp, near: AXSupport.axFrame(picker), excludeWindowNumbers: []) {
        for item in AXSupport.axChildren(menu) {
          guard AXSupport.axRole(item) == (kAXMenuItemRole as String) else { continue }
          let lbl = "\(AXSupport.axTitle(item)) \(AXSupport.axDesc(item))".lowercased()
          if !lbl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lbl.contains(targetLower) {
            return item
          }
        }
      }
      if let pop = AXSupport.findInChatAreaPruned(in: window, maxNodes: 300, matching: { el in
        let r = AXSupport.axRole(el)
        return r == "AXPopover" || r == (kAXMenuRole as String)
      }) {
        if let item = AXSupport.findFirst(in: pop, maxNodes: 150, matching: { el in
          let role = AXSupport.axRole(el)
          guard role == (kAXMenuItemRole as String) || role == (kAXButtonRole as String) else {
            return false
          }
          if el == picker || AXSupport.axId(el).hasPrefix("sidebar.") { return false }
          let lbl = "\(AXSupport.axTitle(el)) \(AXSupport.axDesc(el))".lowercased()
          return !lbl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lbl.contains(targetLower)
        }) {
          return item
        }
      }
      return nil
    }

    if let item = matchedItem {
      _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
      usleep(160_000)
      return "selected:\(target)"
    }

    // Dismiss popover/menu cleanly if target model was not found.
    _ = AXUIElementPerformAction(picker, kAXPressAction as CFString)
    usleep(80_000)
    return "model_option_not_found:\(target)"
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
      let epoch = snap.mcps.first(where: { $0.name.lowercased() == key })?.epoch ?? 1
      desired.append(McpPreregisterEntry(name: clean, enabled: true, epoch: epoch))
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
    let prefix = toInject.map { "@\($0.name)" }.joined(separator: " ")
    return ("\(prefix)\n\(rawPrompt)", toAccount)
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
    guard UiAutomationLock.shared.acquire(timeout: 20.0) else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Timed out waiting for Gemini UI automation lock"
      )
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)

    // Ensure sidebar is visible long enough to snapshot existingIds and capture the new conv_id.
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findById("sidebar_toggle", in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }

    defer {
      AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findById("sidebar_toggle", in: window) {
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
    if let newBtn = AXSupport.findNewChatButton(in: window) {
      _ = AXUIElementPerformAction(newBtn, kAXPressAction as CFString)
    } else {
      return AgentDispatchResult(
        ok: false, conv_id: "", title: "", injected_mcps: [], model_note: "",
        message: "Could not locate Gemini 'New chat' button via AX"
      )
    }

    let defaultPrefix = McpPreregisterStore.shared.activeDefaultPrefix().trimmingCharacters(in: .whitespacesAndNewlines)
    let composer = AXSupport.waitFor(timeout: 3.5, pollMs: 80) { () -> AXUIElement? in
      let curView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      if case .conversation = curView {
        // Still on an existing conversation; wait for Gemini to finish transitioning to New Chat.
        return nil
      }
      guard let c = findComposer(in: window) else { return nil }
      let curVal = AXSupport.axValueStr(c).trimmingCharacters(in: .whitespacesAndNewlines)
      let desc = AXSupport.axDesc(c)
      let emptyOrDefault = curVal.isEmpty || (!defaultPrefix.isEmpty && curVal == defaultPrefix)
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
    let modelNote = trySelectModel(model, in: window, pid: pid)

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

    if !capturedId.isEmpty && !accountedEntries.isEmpty {
      McpPreregisterStore.shared.markInjected(conversationId: capturedId, entries: accountedEntries)
    }

    let ok = !capturedId.isEmpty
    return AgentDispatchResult(
      ok: ok,
      conv_id: capturedId,
      title: capturedLabel,
      injected_mcps: accountedEntries.map(\.name),
      model_note: modelNote,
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
    guard let (_, _, window) = findGeminiMainWindow() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Gemini window not found")
    }
    guard UiAutomationLock.shared.acquire(timeout: 20.0) else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "UI lock busy")
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findById("sidebar_toggle", in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }
    defer {
      AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findById("sidebar_toggle", in: window) {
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
    guard UiAutomationLock.shared.acquire(timeout: 15.0) else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "UI lock busy")
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findById("sidebar_toggle", in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }
    defer {
      AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findById("sidebar_toggle", in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    guard let convBtn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: true) else {
      return AgentActionResult(ok: true, conv_id: convId, status: "missing", message: "Conversation already gone")
    }
    _ = AXUIElementPerformAction(convBtn, kAXPressAction as CFString)
    usleep(300_000)

    if let stopBtn = AXSupport.waitFor(timeout: 1.0, pollMs: 80, { findStopButton(in: window) }) {
      _ = AXUIElementPerformAction(stopBtn, kAXPressAction as CFString)
      usleep(200_000)
      return AgentActionResult(ok: true, conv_id: convId, status: "stopped", message: "Stopped active generation")
    }
    return AgentActionResult(ok: true, conv_id: convId, status: "idle", message: "No active generation to stop")
  }

  /// Delete a single sidebar conversation by exact `sidebar.conversation.c_...` identifier via AXShowMenu.
  /// Safety invariants:
  /// - Rejects any non-`sidebar.conversation.` identifier (never fuzzy-matches by title).
  /// - Refuses to delete a row currently selected by the user unless `allowSelected` is explicitly true.
  static func deleteConversation(
    convId: String,
    allowSelected: Bool = false,
    allowForeground: Bool = false,
    acquireLock: Bool = true
  ) -> AgentActionResult {
    guard AXIsProcessTrusted() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Accessibility not trusted")
    }
    guard convId.hasPrefix("sidebar.conversation."), convId.count > "sidebar.conversation.".count else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Refused invalid conv_id")
    }
    guard let (pid, _, window) = findGeminiMainWindow() else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Gemini window not found")
    }
    if !allowForeground && !allowSelected {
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
      guard UiAutomationLock.shared.acquire(timeout: 15.0) else {
        return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "UI lock busy")
      }
    }
    defer {
      if acquireLock { UiAutomationLock.shared.release() }
    }
    // Re-check foreground after acquiring lock to avoid TOCTOU interruption.
    if !allowForeground && !allowSelected {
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

    AXUIElementSetMessagingTimeout(window, 1.5)
    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findById("sidebar_toggle", in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }
    defer {
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findById("sidebar_toggle", in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    guard let convBtn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: true) else {
      if isSidebarFullyVisible(in: window) {
        return AgentActionResult(ok: true, conv_id: convId, status: "already_gone", message: "Conversation not in sidebar")
      }
      return AgentActionResult(
        ok: false,
        conv_id: convId,
        status: "not_visible",
        message: "Conversation not found in top visible sidebar rows (may be scrolled below viewport)"
      )
    }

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
        usleep(250_000)
      }
    }

    // Re-fetch button handle after any view adjustment.
    guard let targetBtn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) else {
      if isSidebarFullyVisible(in: window) {
        return AgentActionResult(ok: true, conv_id: convId, status: "already_gone", message: "Conversation disappeared")
      }
      return AgentActionResult(
        ok: false,
        conv_id: convId,
        status: "not_visible",
        message: "Conversation no longer in top visible sidebar rows after view adjustment"
      )
    }

    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 1.5)
    let targetFrame = AXSupport.axFrame(targetBtn)

    // Dismiss any stale *delete confirmation* sheet/dialog across all Gemini windows before starting
    // (never dismiss unrelated user dialogs).
    for root in AXSupport.axWindows(pid: pid) + [window] {
      if let staleCancel = findDeleteSheetCancelButton(in: root) {
        _ = AXUIElementPerformAction(staleCancel, kAXPressAction as CFString)
        usleep(180_000)
        break
      }
    }

    let preExistingMenuWinNumbers = currentPopupWindowNumbers(pid: pid)

    // Trigger native context menu on the exact sidebar conversation button (retry once on transient -25204).
    var menuOpened = false
    var lastMenuErr: AXError = .success
    for attempt in 0..<2 {
      lastMenuErr = AXUIElementPerformAction(targetBtn, "AXShowMenu" as CFString)
      if lastMenuErr == .success || lastMenuErr.rawValue == -25200 || lastMenuErr.rawValue == -25205 {
        menuOpened = true
        break
      }
      if findOpenContextMenu(
        pid: pid,
        axApp: axApp,
        near: targetFrame,
        excludeWindowNumbers: preExistingMenuWinNumbers
      ) != nil {
        menuOpened = true
        break
      }
      if attempt == 0 {
        usleep(220_000)
      }
    }
    guard menuOpened else {
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "AXShowMenu failed (\(lastMenuErr.rawValue))")
    }

    // Locate the newly opened popup NSMenu (layer >= 100, near targetBtn) via AXUIElementCopyElementAtPosition
    // so we strictly inspect only this conversation's context menu and never touch the top menu bar.
    var openedMenu: AXUIElement? = nil
    let deleteMenuItem = AXSupport.waitFor(timeout: 2.0, pollMs: 70) { () -> AXUIElement? in
      guard let menu = findOpenContextMenu(
        pid: pid,
        axApp: axApp,
        near: targetFrame,
        excludeWindowNumbers: preExistingMenuWinNumbers
      ) else {
        return nil
      }
      openedMenu = menu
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

    guard let delItem = deleteMenuItem else {
      // Cancel the menu purely via AXCancel (never post a global HID Escape to the frontmost app).
      if let menu = openedMenu {
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      }
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Delete menu item did not appear")
    }

    let pressDelErr = AXUIElementPerformAction(delItem, kAXPressAction as CFString)
    if pressDelErr != .success && pressDelErr.rawValue != -25200 && pressDelErr.rawValue != -25205 {
      if let menu = openedMenu {
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      }
      return AgentActionResult(ok: false, conv_id: convId, status: "error", message: "Failed to click Delete menu item (\(pressDelErr.rawValue))")
    }

    // Handle confirmation AXSheet (e.g. AXSheet -> action-button-1 "删除" / "Delete").
    let confirmDeadline = Date().addingTimeInterval(2.5)
    var confirmedSheet = false
    while Date() < confirmDeadline {
      usleep(90_000)
      if findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) == nil {
        break
      }
      if !confirmedSheet {
        let roots = AXSupport.axWindows(pid: pid) + [window]
        for root in roots {
          if let confirmBtn = findDeleteConfirmButton(in: root) {
            _ = AXUIElementPerformAction(confirmBtn, kAXPressAction as CFString)
            confirmedSheet = true
            break
          }
        }
      }
    }

    let gone = AXSupport.waitFor(timeout: 2.5, pollMs: 100) { () -> Bool? in
      findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) == nil ? true : nil
    } ?? false

    if !gone {
      // Clean up any lingering delete confirmation sheet/dialog or context menu across all Gemini windows.
      var dismissedSheet = false
      for root in AXSupport.axWindows(pid: pid) + [window] {
        if let cancelBtn = findDeleteSheetCancelButton(in: root) {
          _ = AXUIElementPerformAction(cancelBtn, kAXPressAction as CFString)
          usleep(120_000)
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

    if case .conversation(let origId) = savedView, origId != convId {
      AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
    }

    return AgentActionResult(
      ok: gone,
      conv_id: convId,
      status: gone ? "deleted" : "error",
      message: gone ? "deleted" : "conversation still present after delete attempt"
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

  private static func findDeleteDialogContainer(in root: AXUIElement) -> AXUIElement? {
    // Check if root itself is a modal dialog window (e.g. AXDialog / AXSystemDialog subrole).
    let rootRole = AXSupport.axRole(root)
    let rootSubrole = attr(root, kAXSubroleAttribute)
    if rootRole == (kAXSheetRole as String)
        || rootRole == "AXDialog"
        || rootSubrole == (kAXDialogSubrole as String)
        || rootSubrole == "AXSystemDialog" {
      return root
    }
    return AXSupport.findFirst(in: root, maxNodes: 350) { el in
      let role = AXSupport.axRole(el)
      if role == (kAXSheetRole as String) || role == "AXDialog" { return true }
      let subrole = attr(el, kAXSubroleAttribute)
      return subrole == (kAXDialogSubrole as String) || subrole == "AXSystemDialog"
    }
  }

  /// Only returns a Cancel button if the sheet/dialog is actually a delete confirmation dialog
  /// (verified by presence of a Delete confirm button inside the same dialog container).
  private static func findDeleteSheetCancelButton(in root: AXUIElement) -> AXUIElement? {
    guard let dialog = findDeleteDialogContainer(in: root),
          findDeleteConfirmButton(in: dialog) != nil else {
      return nil
    }
    return AXSupport.findFirst(in: dialog, maxNodes: 120) { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
      let lbl = AXSupport.axLabel(el).lowercased()
      return lbl == "取消" || lbl == "cancel"
    }
  }

  private static func findDeleteConfirmButton(in root: AXUIElement) -> AXUIElement? {
    // Only search inside sheets, dialogs, or modal alert containers so we never click unrelated buttons.
    guard let dialog = findDeleteDialogContainer(in: root) else { return nil }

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

  /// Fast read-only probe of a sidebar conversation's status without locking or switching views.
  static func probeConversation(convId: String) -> AgentProbeResult {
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
    guard let btn = findConversationButton(convId: convId, in: window, allowScrollTopRetry: false) else {
      return AgentProbeResult(
        ok: true, conv_id: convId, exists: false, state: "missing", selected: false, label: "",
        message: "not in visible sidebar rows"
      )
    }
    let label = AXSupport.axLabel(btn)
    let lower = label.lowercased()
    let selected = AXSupport.isConversationRowSelected(btn)
    let state: String
    if isNeedsAttentionSidebarLabel(label) {
      state = "needs_attention"
    } else if label.contains("进行中") || lower.contains("in progress") || lower.contains("working") || lower.contains("generating") {
      state = "running"
    } else if label.contains("准备就绪") || lower.contains("ready") {
      state = "ready"
    } else {
      state = "idle"
    }
    return AgentProbeResult(
      ok: true,
      conv_id: convId,
      exists: true,
      state: state,
      selected: selected,
      label: label,
      message: "ok"
    )
  }

  // MARK: - Background GC Store (shared flock with Python src/agent_runner.py)

  private static let cleanedLedgerRetentionDays: Double = 7.0
  private static let maxCleanedLedgerEntries: Int = 200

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

      // Keep UiAutomationLock strictly scoped to UI deletion — release it BEFORE acquiring agent-tasks.lock.
      var cleanedIds: [String] = []
      if !dueTasks.isEmpty, UiAutomationLock.shared.acquire(timeout: 3.0) {
        defer { UiAutomationLock.shared.release() }
        for item in dueTasks.prefix(5) {
          var shouldStop = false
          autoreleasepool {
            // Re-verify task is still due right before deleting (prevents TOCTOU race with `gsb agent send`).
            let freshDue = snapshotDueAndPrunable().due
            guard freshDue.contains(where: { $0.taskId == item.taskId && $0.convId == item.convId }) else {
              return
            }
            let res = deleteConversation(convId: item.convId, allowSelected: false, allowForeground: false, acquireLock: false)
            if res.ok && (res.status == "deleted" || res.status == "already_gone") {
              cleanedIds.append(item.taskId)
              fputs("[\(ts())] [agent-gc] cleaned task=\(item.taskId) conv=\(item.convId) status=\(res.status)\n", stderr)
            } else if res.status == "skipped_foreground" {
              fputs("[\(ts())] [agent-gc] paused pass (Gemini became frontmost)\n", stderr)
              shouldStop = true
            } else if res.status == "skipped_selected" {
              fputs("[\(ts())] [agent-gc] deferred task=\(item.taskId) conv=\(item.convId) (currently selected)\n", stderr)
            }
          }
          if shouldStop { break }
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

  private static func writePrivateAtomic(data: Data, to dstURL: URL, in dirPath: String) {
    let tmpPath = dirPath + "/.agent-tasks.\(getpid()).\(UUID().uuidString).tmp"
    let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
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
      return
    }
    if Darwin.rename(tmpPath, dstURL.path) != 0 {
      _ = Darwin.unlink(tmpPath)
    }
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
  let res = AgentDispatcher.deleteConversation(
    convId: convId,
    allowSelected: allowSelected,
    allowForeground: allowForeground,
    acquireLock: true
  )
  emitJsonResult(res, resultFile: resultFile)
  exit(res.ok ? 0 : 1)
}

func runAgentProbeMode(args: [String]) -> Never {
  let resultFile = parseFlagValue(args, flag: "--result-file")
  let convId = parseFlagValue(args, flag: "--conv-id") ?? ""
  let res = AgentDispatcher.probeConversation(convId: convId)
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
