import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// MARK: - Remote MCP Auto-Sync (Cloud MCP in Gemini Mac App -> Syncs to Gemini Web)

struct RemoteMcpSyncResult: Codable {
  let ok: Bool
  let status: String // "synced" | "up_to_date" | "error"
  let removed: Int
  let message: String
}

enum RemoteMcpSyncer {
  private static let localBridgeRowId = "tab_stop_item_row_gemini-shell-bridge"

  private static func isCustomMcpPopup(_ win: AXUIElement) -> Bool {
    AXSupport.findFirst(in: win, maxNodes: 120) { el in
      let id = AXSupport.axId(el)
      return id == "custom_mcp_app_link_tab"
        || id == "custom_mcp_url_text_field"
        || id == "custom_mcp_consent_checkbox"
        || id == "custom_mcp_review_save_button"
        || id == "custom_mcp_server_config_tab"
    } != nil
  }

  private static func findCustomMcpPopup(pid: pid_t) -> AXUIElement? {
    AXSupport.axWindows(pid: pid).first { isCustomMcpPopup($0) }
  }

  private static func findMainWindow(pid: pid_t) -> AXUIElement? {
    let wins = AXSupport.axWindows(pid: pid)
    // Fast path (<2ms): main Gemini window has `sidebar_toggle` directly inside its AXToolbar.
    for win in wins {
      if AXSupport.findSidebarToggle(in: win) != nil {
        return win
      }
    }
    for win in wins where !isCustomMcpPopup(win) {
      if AXSupport.findOutlineShallow(in: win) != nil {
        return win
      }
    }
    var best: AXUIElement?
    var bestArea: CGFloat = 0
    for win in wins where !isCustomMcpPopup(win) {
      if let fr = AXSupport.axFrame(win) {
        let area = fr.width * fr.height
        if area > bestArea {
          bestArea = area
          best = win
        }
      } else if best == nil {
        best = win
      }
    }
    return best
  }

  private static func findAddCustomButton(in win: AXUIElement) -> AXUIElement? {
    let lex = GeminiLexicon.shared.current
    var found: AXUIElement?
    AXSupport.walkWithInfo(root: win, maxNodes: 320, pruneOutline: true, pruneToolbar: true) { el, role, id in
      guard role == "AXButton" else { return true }
      if lex.customTabIds.contains(id) {
        found = el
        return false
      }
      if id.hasPrefix("tab_stop_")
          && !id.hasPrefix("tab_stop_item_row_")
          && !id.hasPrefix("tab_stop_back_header_") {
        let label = GeminiLexicon.normalize(AXSupport.axLabel(el))
        let help = GeminiLexicon.normalize(AXSupport.axHelp(el))
        if lex.customTabLabels.contains(label) || lex.customTabLabels.contains(help) {
          found = el
          return false
        }
      }
      return true
    }
    return found
  }

  private static func scrollSidebarToTop(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    allowForegroundFallback: Bool = false
  ) {
    guard let outline = AXSupport.findSidebarOutline(in: window) else {
      return
    }
    _ = AXSupport.scrollSidebarOutlineToTopSilently(window: window)
    usleep(80_000)
    guard allowForegroundFallback else { return }
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
    if let fr = AXSupport.axFrame(outline), fr.width > 40, fr.height > 40 {
      let pt = CGPoint(x: fr.minX + fr.width * 0.5, y: fr.minY + min(fr.height * 0.35, 160))
      // Positive scroll notches scroll upward toward the top of the sidebar where Customize/More live.
      AXSupport.scrollDownAt(pt, notches: 30, repeatCount: 5)
      usleep(140_000)
    }
  }

  private static func activateSidebarButton(
    _ initialBtn: AXUIElement,
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    refindButton: () -> AXUIElement?,
    waitCondition: () -> Bool
  ) -> Bool {
    _ = AXUIElementPerformAction(initialBtn, "AXScrollToVisible" as CFString)
    usleep(80_000)
    _ = AXSupport.press(initialBtn)
    if AXSupport.waitFor(timeout: 1.8, pollMs: 80, { waitCondition() ? true : nil }) != nil {
      return true
    }
    // Silent retry: scroll sidebar to top via pure AX and re-resolve button before resorting to foreground events.
    scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp, allowForegroundFallback: false)
    let retryBtn = refindButton() ?? initialBtn
    _ = AXUIElementPerformAction(retryBtn, "AXScrollToVisible" as CFString)
    usleep(80_000)
    _ = AXSupport.press(retryBtn)
    if AXSupport.waitFor(timeout: 1.5, pollMs: 80, { waitCondition() ? true : nil }) != nil {
      return true
    }
    // Foreground fallback: keep secondary-display windows in place (avoid requireKeyboardFocus under Stage Manager).
    scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp, allowForegroundFallback: true)
    let fgBtn = refindButton() ?? retryBtn
    _ = AXUIElementPerformAction(fgBtn, "AXScrollToVisible" as CFString)
    usleep(60_000)
    if let fr = AXSupport.axFrame(fgBtn),
       let winFr = AXSupport.axFrame(window),
       fr.width > 10, fr.height > 10,
       winFr.contains(CGPoint(x: fr.midX, y: fr.midY)) {
      AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
      AXSupport.clickPoint(CGPoint(x: fr.midX, y: fr.midY))
      return AXSupport.waitFor(timeout: 2.5, pollMs: 80, { waitCondition() ? true : nil }) != nil
    }
    _ = AXSupport.press(fgBtn)
    return AXSupport.waitFor(timeout: 2.0, pollMs: 80, { waitCondition() ? true : nil }) != nil
  }

  private static func ensureOnConnectorsPage(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    didExpandMore: inout Bool,
    knownNotOnConnectors: Bool = false
  ) -> Bool {
    let lex = GeminiLexicon.shared.current
    var connectorsPageIds: Set<String> = [
      "customize_tab_connectors",
      "customize_connectors_reset_mcp_button"
    ]
    connectorsPageIds.formUnion(lex.customTabIds)
    var hit: (id: String, element: AXUIElement)? = nil
    if !knownNotOnConnectors {
      if let backBtn = AXSupport.findBackButton(in: window) {
        _ = AXSupport.press(backBtn)
        _ = AXSupport.waitFor(timeout: 2.5, pollMs: 60) { AXSupport.findBackButton(in: window) == nil ? true : nil }
      }
      hit = AXSupport.findAnyById(connectorsPageIds, in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true)
    }
    if hit == nil {
      if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXSupport.press(toggle)
        _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { AXSupport.isSidebarVisible(in: window) ? true : nil }
      }
      // Check visible sidebar rows first; try silent AX scroll to top before any foreground fallback.
      var sideBtn = AXSupport.findSidebarCustomizeButton(in: window)
      var moreBtn = sideBtn == nil ? AXSupport.findSidebarMoreButton(in: window) : nil
      if sideBtn == nil && moreBtn == nil {
        scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp, allowForegroundFallback: false)
        sideBtn = AXSupport.findSidebarCustomizeButton(in: window)
        moreBtn = sideBtn == nil ? AXSupport.findSidebarMoreButton(in: window) : nil
      }
      if sideBtn == nil && moreBtn == nil {
        scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp, allowForegroundFallback: true)
        sideBtn = AXSupport.findSidebarCustomizeButton(in: window)
        moreBtn = sideBtn == nil ? AXSupport.findSidebarMoreButton(in: window) : nil
      }
      if sideBtn == nil, let mb = moreBtn {
        _ = activateSidebarButton(
          mb,
          window: window,
          pid: pid,
          geminiApp: geminiApp,
          refindButton: { AXSupport.findSidebarMoreButton(in: window) }
        ) {
          AXSupport.findSidebarCustomizeButton(in: window) != nil
        }
        didExpandMore = true
        sideBtn = AXSupport.findSidebarCustomizeButton(in: window)
      }
      guard let btn = sideBtn else { return false }
      let opened = activateSidebarButton(
        btn,
        window: window,
        pid: pid,
        geminiApp: geminiApp,
        refindButton: { AXSupport.findSidebarCustomizeButton(in: window) }
      ) {
        AXSupport.findAnyById(connectorsPageIds, in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true) != nil
      }
      guard opened else { return false }
      hit = AXSupport.findAnyById(connectorsPageIds, in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true)
    }

    var readyIds: Set<String> = ["customize_connectors_reset_mcp_button"]
    readyIds.formUnion(lex.customTabIds)
    if let h = hit, readyIds.contains(h.id) {
      return true
    }
    if let tabBtn = (hit?.id == "customize_tab_connectors" ? hit?.element : nil)
        ?? AXSupport.findById("customize_tab_connectors", in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true) {
      _ = AXSupport.press(tabBtn)
    }

    return AXSupport.waitFor(timeout: 4.0, pollMs: 60) {
      (AXSupport.findAnyById(readyIds, in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true) != nil
        || findAddCustomButton(in: window) != nil)
        ? true : nil
    } != nil
  }

  private static func hasMaterializedCustomRows(in window: AXUIElement, serverName: String) -> Bool {
    var found = false
    AXSupport.walkWithInfo(root: window, maxNodes: 550, pruneOutline: true, pruneToolbar: true) { el, role, id in
      guard role == "AXButton", id.hasPrefix("tab_stop_item_row_") else { return true }
      if id == localBridgeRowId || AXSupport.axLabel(el) == serverName {
        found = true
        return false
      }
      let suffix = String(id.dropFirst("tab_stop_item_row_".count))
      if suffix.count >= 32 && suffix.allSatisfy({ $0.isHexDigit }) {
        found = true
        return false
      }
      return true
    }
    return found
  }

  /// Pure-AX scroll of the Connectors page without touching window focus or moving the mouse.
  @discardableResult
  private static func scrollConnectorsSilently(in window: AXUIElement, steps: [Double]) -> Bool {
    var providerGroups: [AXUIElement] = []
    AXSupport.walkWithInfo(root: window, maxNodes: 350, pruneOutline: true, pruneToolbar: true) { el, role, _ in
      if role == "AXOpaqueProviderGroup" { providerGroups.append(el) }
      return true
    }
    for g in providerGroups {
      _ = AXUIElementPerformAction(g, "AXScrollToBottom" as CFString)
    }
    var changed = false
    for step in steps {
      if AXSupport.setVerticalScrollBarValue(in: window, value: step, maxNodes: 260) {
        changed = true
      }
      usleep(80_000)
    }
    return changed
  }

  private static func scrollConnectorsToBottom(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    serverName: String
  ) {
    // 1. Silent-first: pure-AX AXScrollToBottom + vertical AXScrollBar -> 1.0.
    _ = scrollConnectorsSilently(in: window, steps: [1.0])
    usleep(60_000)
    if hasMaterializedCustomRows(in: window, serverName: serverName) {
      return
    }

    // 2. Fallback: bring window forward and scroll via HID wheel events.
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
    if let fr = AXSupport.axFrame(window) {
      let scrollPt = CGPoint(x: fr.minX + fr.width * 0.65, y: fr.minY + fr.height * 0.65)
      for attempt in 0..<6 {
        AXSupport.scrollDownAt(scrollPt, notches: -24, repeatCount: 3)
        usleep(160_000)
        if attempt >= 1 && hasMaterializedCustomRows(in: window, serverName: serverName) {
          AXSupport.scrollDownAt(scrollPt, notches: -16, repeatCount: 2)
          usleep(140_000)
          break
        }
      }
    }
  }

  private static func pasteIntoTextField(
    _ field: AXUIElement,
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    text: String
  ) {
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp, requireKeyboardFocus: true)
    usleep(80_000)

    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    if let fr = AXSupport.axFrame(field) {
      AXSupport.clickPoint(CGPoint(x: fr.midX, y: fr.midY))
    }
    usleep(100_000)

    let savedClipboard = AXSupport.runOnMainSync {
      NSPasteboard.general.string(forType: .string)
    }
    defer {
      AXSupport.runOnMainSync {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let prev = savedClipboard { pb.setString(prev, forType: .string) }
      }
    }

    AXSupport.sendKeyCombo(keyCode: 0, flags: .maskCommand) // Cmd+A
    usleep(50_000)
    AXSupport.sendKeyCombo(keyCode: 51, flags: []) // Delete
    usleep(50_000)

    AXSupport.runOnMainSync {
      let pb = NSPasteboard.general
      pb.clearContents()
      pb.setString(text, forType: .string)
    }
    usleep(40_000)

    // Cmd+V bypasses IME completely and immediately updates SwiftUI @State bindings.
    AXSupport.sendKeyCombo(keyCode: 9, flags: .maskCommand) // Cmd+V
    usleep(160_000)
  }

  /// Try pure-AX kAXValueAttribute write first (zero clipboard touch, zero focus steal / Stage Manager jump);
  /// returns true if SwiftUI enabled the Next button or showed the already-connected notice.
  private static func tryFillUrlViaAX(
    _ field: AXUIElement,
    popup: AXUIElement,
    text: String
  ) -> (nextReady: Bool, alreadyExists: Bool) {
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let err = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFTypeRef)
    guard err == .success else { return (false, false) }
    let matched = AXSupport.waitFor(timeout: 0.55, pollMs: 60) { () -> String? in
      if let btn = AXSupport.findById("custom_mcp_url_next_button", in: popup, maxNodes: 100, pruneOutline: true, pruneToolbar: true),
         AXSupport.axEnabled(btn) {
        return "next"
      }
      if hasAlreadyConnectedNotice(in: popup) {
        return "exists"
      }
      return nil
    }
    if matched == "next" { return (true, false) }
    if matched == "exists" { return (false, true) }
    return (false, false)
  }

  private static func extractDetailUrl(in window: AXUIElement) -> String? {
    var urlFound: String?
    AXSupport.walk(root: window, maxNodes: 500) { el in
      let role = AXSupport.axRole(el)
      if role == "AXLink" || role == "AXStaticText" {
        for candidate in [AXSupport.axValueStr(el), AXSupport.axTitle(el), AXSupport.axDesc(el)] {
          if let range = candidate.range(of: "https://") ?? candidate.range(of: "http://") {
            let tail = String(candidate[range.lowerBound...])
            let trimmed = tail.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? tail
            if trimmed.contains("/mcp") || trimmed.count > 12 {
              urlFound = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".,;)"))
              return false
            }
          }
        }
      }
      return true
    }
    return urlFound
  }

  private static func findDeleteMenuItem(moreBtn: AXUIElement, window: AXUIElement) -> AXUIElement? {
    let deleteTerms = GeminiLexicon.shared.current.deleteMenuTerms
    let directItems = AXSupport.findAll(in: moreBtn, maxNodes: 80) { AXSupport.axRole($0) == "AXMenuItem" }
    if let exact = directItems.first(where: { item in
      GeminiLexicon.containsAny(AXSupport.axLabel(item), terms: deleteTerms)
    }) {
      return exact
    }
    if directItems.count == 1 { return directItems[0] }

    if let menu = AXSupport.findFirst(in: window, maxNodes: 400, matching: { el in
      AXSupport.axRole(el) == "AXMenu"
        && (AXSupport.axTitle(el) == "more_horiz" || AXSupport.axLabel(el) == "more_horiz")
    }) {
      let items = AXSupport.findAll(in: menu, maxNodes: 40) { AXSupport.axRole($0) == "AXMenuItem" }
      if let exact = items.first(where: { item in
        GeminiLexicon.containsAny(AXSupport.axLabel(item), terms: deleteTerms)
      }) {
        return exact
      }
      if items.count == 1 { return items[0] }
    }
    return nil
  }

  private static func deleteCurrentDetailEntry(window: AXUIElement, pid: pid_t, geminiApp: NSRunningApplication) -> Bool {
    guard let moreBtn = AXSupport.findById("CustomizeAppDetails.MoreOptionsButton", in: window) else {
      return false
    }
    // Silent-first: press MoreOptionsButton without focusing Gemini.
    _ = AXSupport.press(moreBtn)
    var deleteItem = AXSupport.waitFor(timeout: 1.8, pollMs: 80) {
      findDeleteMenuItem(moreBtn: moreBtn, window: window)
    }
    // Fallback: bring window forward and retry if background menu didn't materialize.
    if deleteItem == nil {
      AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
      usleep(80_000)
      _ = AXSupport.press(moreBtn)
      deleteItem = AXSupport.waitFor(timeout: 2.0, pollMs: 80) {
        findDeleteMenuItem(moreBtn: moreBtn, window: window)
      }
    }
    guard let item = deleteItem else {
      return false
    }
    _ = AXSupport.press(item)

    guard let confirmBtn = AXSupport.waitFor(timeout: 3.5, pollMs: 100, { () -> AXUIElement? in
      guard let sheet = AXSupport.findFirst(in: window, maxNodes: 400, matching: { AXSupport.axRole($0) == "AXSheet" }) else {
        return nil
      }
      return AXSupport.findById("action-button-1", in: sheet)
    }) else {
      return false
    }
    _ = AXSupport.press(confirmBtn)

    _ = AXSupport.waitFor(timeout: 8.0, pollMs: 150) {
      AXSupport.findById("CustomizeAppDetails.MoreOptionsButton", in: window) == nil ? true : nil
    }
    usleep(250_000)
    return true
  }

  private static func hasAlreadyConnectedNotice(in popup: AXUIElement) -> Bool {
    let notices = GeminiLexicon.shared.current.alreadyConnectedNotices
    return AXSupport.findFirst(in: popup, maxNodes: 100) { el in
      guard AXSupport.axRole(el) == "AXStaticText" else { return false }
      for candidate in [AXSupport.axValueStr(el), AXSupport.axTitle(el), AXSupport.axDesc(el)] {
        if GeminiLexicon.containsAny(candidate, terms: notices) {
          return true
        }
      }
      return false
    } != nil
  }

  private static func dismissPopupIfPresent(pid: pid_t) {
    if let popup = findCustomMcpPopup(pid: pid) {
      let cancelIds: Set<String> = [
        "custom_mcp_url_cancel_button",
        "custom_mcp_consent_cancel_button",
        "custom_mcp_review_cancel_button"
      ]
      if let hit = AXSupport.findAnyById(cancelIds, in: popup, maxNodes: 120, pruneOutline: true, pruneToolbar: true) {
        _ = AXSupport.press(hit.element)
        _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { findCustomMcpPopup(pid: pid) == nil ? true : nil }
      }
    }
  }

  /// Remove stale same-name remote entries whose URL != targetUrl (keeping at most one matching entry).
  private static func cleanupStaleRemoteEntries(
    mainWin: AXUIElement,
    geminiPid: pid_t,
    geminiApp: NSRunningApplication,
    targetUrl: String,
    serverName: String,
    deadline: Date,
    didExpandMore: inout Bool
  ) -> Int {
    var removedCount = 0
    var keptRowId: String?
    var inspectedIds = Set<String>()

    for _ in 0..<10 {
      if Date() >= deadline { break }
      var shouldStop = false
      autoreleasepool {
      scrollConnectorsToBottom(window: mainWin, pid: geminiPid, geminiApp: geminiApp, serverName: serverName)

      let matchingRows = AXSupport.findAll(in: mainWin, maxNodes: 800) { el in
        guard AXSupport.axRole(el) == "AXButton" else { return false }
        let id = AXSupport.axId(el)
        guard id.hasPrefix("tab_stop_item_row_"), id != localBridgeRowId else { return false }
        if inspectedIds.contains(id) { return false }
        return AXSupport.axLabel(el) == serverName
      }
      guard let row = matchingRows.first else {
        shouldStop = true
        return
      }
      let rowId = AXSupport.axId(row)
      _ = AXSupport.press(row)

      guard AXSupport.waitFor(timeout: 4.0, { AXSupport.findById("CustomizeAppDetails.MoreOptionsButton", in: mainWin) }) != nil else {
        inspectedIds.insert(rowId)
        _ = ensureOnConnectorsPage(window: mainWin, pid: geminiPid, geminiApp: geminiApp, didExpandMore: &didExpandMore)
        return
      }

      let currentUrl = extractDetailUrl(in: mainWin)
      let hasValidUrl = currentUrl.map { u in
        let low = u.lowercased()
        return low.hasPrefix("https://") || low.hasPrefix("http://")
      } ?? false
      if !hasValidUrl {
        // Never delete when URL cannot be reliably extracted (prevents accidentally deleting the new entry).
        inspectedIds.insert(rowId)
        if let backBtn = AXSupport.findBackButton(in: mainWin) {
          _ = AXSupport.press(backBtn)
          _ = AXSupport.waitFor(timeout: 3.0) { AXSupport.findBackButton(in: mainWin) == nil ? true : nil }
        }
      } else if currentUrl == targetUrl && keptRowId == nil {
        if let connectBtn = AXSupport.findById("CustomizeAppDetails.ConnectButton", in: mainWin) {
          _ = AXSupport.press(connectBtn)
          _ = AXSupport.waitFor(timeout: 5.0) { AXSupport.findById("CustomizeAppDetails.DisconnectButton", in: mainWin) }
        }
        keptRowId = rowId
        inspectedIds.insert(rowId)
        if let backBtn = AXSupport.findBackButton(in: mainWin) {
          _ = AXSupport.press(backBtn)
          _ = AXSupport.waitFor(timeout: 3.0) { AXSupport.findBackButton(in: mainWin) == nil ? true : nil }
        }
      } else {
        if deleteCurrentDetailEntry(window: mainWin, pid: geminiPid, geminiApp: geminiApp) {
          removedCount += 1
        } else {
          inspectedIds.insert(rowId)
          if let backBtn = AXSupport.findBackButton(in: mainWin) {
            _ = AXSupport.press(backBtn)
            _ = AXSupport.waitFor(timeout: 3.0) { AXSupport.findBackButton(in: mainWin) == nil ? true : nil }
          }
        }
      }
      }
      if shouldStop { break }
    }
    return removedCount
  }

  static func sync(
    targetUrl rawUrl: String,
    serverName: String = "Gemini Shell Bridge Remote",
    timeoutSeconds: TimeInterval = 55.0
  ) -> RemoteMcpSyncResult {
    return autoreleasepool {
    let targetUrl = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard targetUrl.lowercased().hasPrefix("https://") else {
      return RemoteMcpSyncResult(ok: false, status: "error", removed: 0, message: L10n.t("sync.err.https_required"))
    }
    guard AXIsProcessTrusted() else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.need_ax")
      )
    }
    let geminiState = AXSupport.checkGeminiAppState()
    guard case .running(let geminiPid) = geminiState,
          let geminiApp = NSRunningApplication(processIdentifier: geminiPid) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: geminiState.blockingMessage ?? L10n.t("ax.block.not_running")
      )
    }
    guard UiAutomationLock.shared.acquire(timeout: 5.0, reason: "sync_remote") else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.busy")
      )
    }
    defer { UiAutomationLock.shared.release() }

    let selfPid = ProcessInfo.processInfo.processIdentifier
    let previousFrontApp = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication }
    let previousUnderlyingApp = previousFrontApp?.processIdentifier == selfPid
      ? AXSupport.captureUnderlyingNormalApp(excluding: [selfPid, geminiPid])
      : nil
    defer {
      AXSupport.restorePreviousFrontApp(
        geminiPid: geminiPid,
        previousFrontApp: previousFrontApp,
        underlyingApp: previousUnderlyingApp
      )
    }

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    func remaining() -> TimeInterval { max(1.0, deadline.timeIntervalSinceNow) }

    let existingWin = findMainWindow(pid: geminiPid)
    dismissPopupIfPresent(pid: geminiPid)

    guard let mainWin = existingWin ?? AXSupport.waitFor(timeout: 3.0, { findMainWindow(pid: geminiPid) }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("ax.block.no_window")
      )
    }

    let (savedView, didExpandSidebar) = AXSupport.captureCurrentView(window: mainWin)
    var didExpandMore = false
    defer {
      dismissPopupIfPresent(pid: geminiPid)
      AXSupport.restoreView(
        window: mainWin,
        saved: savedView,
        didExpandSidebar: didExpandSidebar,
        didExpandMore: didExpandMore
      )
    }

    let knownNotOnConnectors: Bool
    if case .connectors = savedView { knownNotOnConnectors = false } else if case .unknown = savedView { knownNotOnConnectors = false } else { knownNotOnConnectors = true }
    guard ensureOnConnectorsPage(window: mainWin, pid: geminiPid, geminiApp: geminiApp, didExpandMore: &didExpandMore, knownNotOnConnectors: knownNotOnConnectors) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.open_customize")
      )
    }

    // Safe transaction order: add & verify new URL FIRST before deleting any existing entry.
    // If the new URL fails health-check or handshake, existing working entries remain untouched.
    guard let addBtn = findAddCustomButton(in: mainWin) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.no_add_btn")
      )
    }
    _ = AXSupport.press(addBtn)

    guard let popup = AXSupport.waitFor(timeout: min(5.0, remaining()), { findCustomMcpPopup(pid: geminiPid) }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.no_connect_modal")
      )
    }

    if AXSupport.findById("custom_mcp_url_text_field", in: popup) == nil {
      guard let cloudTab = AXSupport.findById("custom_mcp_app_link_tab", in: popup) else {
        return RemoteMcpSyncResult(
          ok: false,
          status: "error",
          removed: 0,
          message: L10n.t("sync.err.no_remote_tab")
        )
      }
      _ = AXSupport.press(cloudTab)
    }

    guard let urlField = AXSupport.waitFor(timeout: min(4.0, remaining()), {
      AXSupport.findById("custom_mcp_url_text_field", in: popup)
    }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.no_url_input")
      )
    }

    // Prefer pure-AX value write (zero clipboard mutation, zero focus/Stage Manager disruption).
    var (nextReady, alreadyExists) = tryFillUrlViaAX(urlField, popup: popup, text: targetUrl)
    if !nextReady && !alreadyExists {
      for _ in 0..<2 {
        pasteIntoTextField(urlField, window: popup, pid: geminiPid, geminiApp: geminiApp, text: targetUrl)
        if AXSupport.waitFor(timeout: 2.0, pollMs: 70, { () -> Bool? in
          guard let btn = AXSupport.findById("custom_mcp_url_next_button", in: popup, maxNodes: 100, pruneOutline: true, pruneToolbar: true) else { return nil }
          return AXSupport.axEnabled(btn) ? true : nil
        }) != nil {
          nextReady = true
          break
        }
        if hasAlreadyConnectedNotice(in: popup) {
          alreadyExists = true
          break
        }
      }
    }

    func finishAlreadyConnected() -> RemoteMcpSyncResult {
      dismissPopupIfPresent(pid: geminiPid)
      // Ensure the existing matching entry is connected and clean up any other stale duplicates.
      let removedCount = cleanupStaleRemoteEntries(
        mainWin: mainWin,
        geminiPid: geminiPid,
        geminiApp: geminiApp,
        targetUrl: targetUrl,
        serverName: serverName,
        deadline: deadline,
        didExpandMore: &didExpandMore
      )
      let note = removedCount > 0 ? L10n.f("sync.up_to_date_cleaned", removedCount) : L10n.t("sync.up_to_date")
      return RemoteMcpSyncResult(ok: true, status: "up_to_date", removed: removedCount, message: note)
    }

    if alreadyExists {
      return finishAlreadyConnected()
    }

    guard nextReady, let nextBtn = AXSupport.findById("custom_mcp_url_next_button", in: popup) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.continue_disabled")
      )
    }
    _ = AXSupport.press(nextBtn)

    enum PostNextOutcome {
      case consent(AXUIElement)
      case alreadyConnected
    }
    let postNext = AXSupport.waitFor(timeout: min(16.0, remaining()), pollMs: 120) { () -> PostNextOutcome? in
      if let cb = AXSupport.findById("custom_mcp_consent_checkbox", in: popup) {
        return .consent(cb)
      }
      if hasAlreadyConnectedNotice(in: popup) {
        return .alreadyConnected
      }
      return nil
    }
    let checkbox: AXUIElement
    switch postNext {
    case .consent(let cb):
      checkbox = cb
    case .alreadyConnected:
      return finishAlreadyConnected()
    case nil:
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.connect_timeout")
      )
    }
    _ = AXSupport.press(checkbox)

    guard let allowBtn = AXSupport.waitFor(timeout: 3.0, pollMs: 80, { () -> AXUIElement? in
      guard let btn = AXSupport.findById("custom_mcp_consent_allow_button", in: popup),
            AXSupport.axEnabled(btn) else {
        return nil
      }
      return btn
    }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.connect_disabled")
      )
    }
    _ = AXSupport.press(allowBtn)

    guard let saveBtn = AXSupport.waitFor(timeout: min(16.0, remaining()), pollMs: 150, { () -> AXUIElement? in
      guard let btn = AXSupport.findById("custom_mcp_review_save_button", in: popup),
            AXSupport.axEnabled(btn) else {
        return nil
      }
      return btn
    }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.discover_timeout")
      )
    }
    _ = AXSupport.press(saveBtn)

    let closed = AXSupport.waitFor(timeout: min(10.0, remaining()), pollMs: 150) {
      findCustomMcpPopup(pid: geminiPid) == nil ? true : nil
    } != nil
    if !closed {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: L10n.t("sync.err.modal_not_closed")
      )
    }

    // New URL is confirmed live & saved — now safely remove any stale older entries within shared budget.
    let removedCount = cleanupStaleRemoteEntries(
      mainWin: mainWin,
      geminiPid: geminiPid,
      geminiApp: geminiApp,
      targetUrl: targetUrl,
      serverName: serverName,
      deadline: deadline,
      didExpandMore: &didExpandMore
    )

    // New URL is confirmed live & saved — bump epoch for configured remote MCP so existing
    // conversations lazily re-register the new connector ID on their next message.
    _ = McpPreregisterStore.shared.bumpEpochIfConfigured(name: serverName)

    let msg = removedCount > 0 ? L10n.f("sync.synced_cleaned", serverName, removedCount) : L10n.f("sync.synced", serverName)
    return RemoteMcpSyncResult(
      ok: true,
      status: "synced",
      removed: removedCount,
      message: msg
    )
    }
  }

  /// Discover all cloud/remote custom MCP connector display names from Gemini's
  /// Customize -> Connected Apps page, cache them in McpPreregisterStore, and restore
  /// the user's original Gemini view and frontmost app.
  static func discoverRemoteMcps(timeoutSeconds: TimeInterval = 20.0) -> (ok: Bool, names: [String], message: String) {
    return autoreleasepool {
    let t0 = CFAbsoluteTimeGetCurrent()
    guard AXIsProcessTrusted() else {
      return (false, [], L10n.t("prereg.need_ax_scan"))
    }
    let geminiState = AXSupport.checkGeminiAppState()
    guard case .running(let geminiPid) = geminiState,
          let geminiApp = NSRunningApplication(processIdentifier: geminiPid) else {
      return (false, [], geminiState.blockingMessage ?? L10n.t("ax.block.not_running"))
    }
    guard UiAutomationLock.shared.acquire(timeout: 5.0, reason: "discover_remote") else {
      return (false, [], L10n.t("sync.err.busy"))
    }
    defer { UiAutomationLock.shared.release() }

    let selfPid = ProcessInfo.processInfo.processIdentifier
    let prevFrontApp = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication }
    let prevUnderlyingApp = prevFrontApp?.processIdentifier == selfPid
      ? AXSupport.captureUnderlyingNormalApp(excluding: [selfPid, geminiPid])
      : nil
    guard let mainWin = findMainWindow(pid: geminiPid) else {
      return (false, [], L10n.t("ax.block.no_window"))
    }

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    let savedState = AXSupport.captureCurrentView(window: mainWin)
    var didExpandMore = false
    var scrollMode = "ax-silent"
    defer {
      AXSupport.restoreView(
        window: mainWin,
        saved: savedState.view,
        didExpandSidebar: savedState.didExpandSidebar,
        didExpandMore: didExpandMore
      )
      AXSupport.restorePreviousFrontApp(
        geminiPid: geminiPid,
        previousFrontApp: prevFrontApp,
        underlyingApp: prevUnderlyingApp
      )
      let totalMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
      fputs("[discover] total=\(totalMs)ms mode=\(scrollMode)\n", stderr)
    }

    let knownNotOnConnectors: Bool
    if case .connectors = savedState.view { knownNotOnConnectors = false } else if case .unknown = savedState.view { knownNotOnConnectors = false } else { knownNotOnConnectors = true }
    guard ensureOnConnectorsPage(window: mainWin, pid: geminiPid, geminiApp: geminiApp, didExpandMore: &didExpandMore, knownNotOnConnectors: knownNotOnConnectors) else {
      return (false, [], L10n.t("sync.err.open_customize"))
    }

    let axApp = AXUIElementCreateApplication(geminiPid)
    AXUIElementSetMessagingTimeout(axApp, 1.2)

    var foundNames: [String] = []
    var seenLower = Set<String>()
    var remoteFingerprints: [String: String] = [:]

    func collectVisibleRemoteRows() -> Int {
      var added = 0
      AXSupport.walkWithInfo(root: mainWin, maxNodes: 600, pruneOutline: true, pruneToolbar: true) { el, role, id in
        guard role == "AXButton", id.hasPrefix("tab_stop_item_row_") else { return true }
        let suffix = String(id.dropFirst("tab_stop_item_row_".count))
        guard suffix.count >= 32 && suffix.allSatisfy({ $0.isHexDigit }) else { return true }
        let lbl = AXSupport.axLabel(el).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lbl.isEmpty else { return true }
        let key = lbl.lowercased()
        if seenLower.insert(key).inserted {
          foundNames.append(lbl)
          remoteFingerprints[lbl] = "remote:\(suffix)"
          added += 1
        }
        return true
      }
      return added
    }

    // 1. Silent-first: pure-AX AXScrollToBottom + vertical AXScrollBar sweep (zero focus/Stage Manager disruption).
    var providerGroups: [AXUIElement] = []
    AXSupport.walkWithInfo(root: mainWin, maxNodes: 350, pruneOutline: true, pruneToolbar: true) { el, role, _ in
      if role == "AXOpaqueProviderGroup" { providerGroups.append(el) }
      return true
    }
    for g in providerGroups {
      _ = AXUIElementPerformAction(g, "AXScrollToBottom" as CFString)
    }
    usleep(100_000)
    _ = collectVisibleRemoteRows()

    var didScrollBar = false
    for frac in [0.35, 0.7, 1.0] {
      if Date() >= deadline { break }
      if AXSupport.setVerticalScrollBarValue(in: mainWin, value: frac, maxNodes: 260) {
        didScrollBar = true
        usleep(80_000)
        _ = collectVisibleRemoteRows()
      } else if !didScrollBar {
        break
      }
    }

    // 2. Fallback: only if pure-AX couldn't scroll AND found nothing, bring window forward and scroll via HID wheel.
    if foundNames.isEmpty && !didScrollBar {
      scrollMode = "hid-fallback"
      AXSupport.bringAppToFront(pid: geminiPid, window: mainWin, app: geminiApp)
      if let fr = AXSupport.axFrame(mainWin) {
        let scrollPt = CGPoint(x: fr.minX + fr.width * 0.65, y: fr.minY + fr.height * 0.65)
        var staleRounds = 0
        for _ in 0..<5 {
          if Date() >= deadline { break }
          var added = 0
          autoreleasepool {
            AXSupport.scrollDownAt(scrollPt, notches: -24, repeatCount: 2)
            usleep(100_000)
            added = collectVisibleRemoteRows()
          }
          if added == 0 {
            staleRounds += 1
            if (!foundNames.isEmpty && staleRounds >= 1) || staleRounds >= 2 {
              break
            }
          } else {
            staleRounds = 0
          }
        }
      }
    }

    foundNames.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    McpPreregisterStore.shared.setDiscoveredRemoteMcps(foundNames)
    McpPreregisterStore.shared.syncFingerprints(remoteFingerprints)
    return (true, foundNames, L10n.f("sync.discovered", foundNames.count))
    }
  }
}

func runSyncRemoteMcpMode(args: [String]) -> Never {
  var targetUrl: String?
  var serverName = "Gemini Shell Bridge Remote"
  var resultFile: String?
  var timeoutSec: TimeInterval = 55.0

  var i = 0
  while i < args.count {
    let a = args[i]
    if a == "--name", i + 1 < args.count {
      serverName = args[i + 1]
      i += 2
    } else if a == "--result-file", i + 1 < args.count {
      resultFile = args[i + 1]
      i += 2
    } else if a == "--timeout", i + 1 < args.count, let v = Double(args[i + 1]), v >= 5 {
      timeoutSec = v
      i += 2
    } else if !a.hasPrefix("-"), targetUrl == nil {
      targetUrl = a
      i += 1
    } else {
      i += 1
    }
  }

  guard let url = targetUrl, !url.isEmpty else {
    fputs("usage: GeminiShellBridge sync-remote-mcp <https-url> [--name <name>] [--result-file <path>]\n", stderr)
    exit(2)
  }

  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)

  var finalResult = RemoteMcpSyncResult(ok: false, status: "error", removed: 0, message: "aborted")
  DispatchQueue.global(qos: .userInitiated).async {
    autoreleasepool {
    finalResult = RemoteMcpSyncer.sync(
      targetUrl: url,
      serverName: serverName,
      timeoutSeconds: timeoutSec
    )
    if let rf = resultFile, let data = try? JSONEncoder().encode(finalResult) {
      let rfURL = URL(fileURLWithPath: rf)
      try? data.write(to: rfURL, options: .atomic)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rf)
    }
    if finalResult.ok {
      print("\(finalResult.status): \(finalResult.message)")
    } else {
      fputs("error: \(finalResult.message)\n", stderr)
    }
    }
    DispatchQueue.main.async {
      NSApp.terminate(nil)
    }
  }

  app.run()
  exit(finalResult.ok ? 0 : 1)
}

func runDiscoverRemoteMcpsMode(args: [String]) -> Never {
  var timeoutSec: TimeInterval = 20.0
  var i = 0
  while i < args.count {
    if args[i] == "--timeout", i + 1 < args.count, let v = Double(args[i + 1]), v >= 5 {
      timeoutSec = v
      i += 2
    } else {
      i += 1
    }
  }

  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)

  var ok = false
  DispatchQueue.global(qos: .userInitiated).async {
    autoreleasepool {
      let res = RemoteMcpSyncer.discoverRemoteMcps(timeoutSeconds: timeoutSec)
      ok = res.ok
      if res.ok {
        print("\(res.message): \(res.names.joined(separator: ", "))")
      } else {
        fputs("error: \(res.message)\n", stderr)
      }
    }
    DispatchQueue.main.async {
      NSApp.terminate(nil)
    }
  }

  app.run()
  exit(ok ? 0 : 1)
}
