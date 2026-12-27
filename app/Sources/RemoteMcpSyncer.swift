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
    for win in wins where !isCustomMcpPopup(win) {
      if AXSupport.findFirst(in: win, maxNodes: 220, matching: { el in
        let id = AXSupport.axId(el)
        return id == "sidebar_toggle" || id == "customize_tab_connectors" || AXSupport.axRole(el) == "AXOutline"
      }) != nil {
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
    AXSupport.findFirst(in: win) { el in
      guard AXSupport.axRole(el) == "AXButton" else { return false }
      let id = AXSupport.axId(el)
      if id == "tab_stop_自定义" || id == "tab_stop_Custom" { return true }
      if id.hasPrefix("tab_stop_")
          && !id.hasPrefix("tab_stop_item_row_")
          && !id.hasPrefix("tab_stop_back_header_") {
        let label = AXSupport.axLabel(el)
        let help = AXSupport.axHelp(el)
        if label == "自定义" || label == "Custom" || help == "自定义" || help == "Custom" {
          return true
        }
      }
      return false
    }
  }

  private static func scrollSidebarToTop(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication
  ) {
    guard let outline = AXSupport.findSidebarOutline(in: window) else {
      return
    }
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
    _ = AXUIElementPerformAction(outline, "AXScrollToTop" as CFString)
    var rawParent: CFTypeRef?
    if AXUIElementCopyAttributeValue(outline, kAXParentAttribute as CFString, &rawParent) == .success,
       let parentRef = rawParent,
       CFGetTypeID(parentRef) == AXUIElementGetTypeID() {
      let parent = unsafeBitCast(parentRef, to: AXUIElement.self)
      if AXSupport.axRole(parent) == "AXScrollArea" {
        _ = AXUIElementPerformAction(parent, "AXScrollToTop" as CFString)
      }
    }
    if let fr = AXSupport.axFrame(outline), fr.width > 40, fr.height > 40 {
      let pt = CGPoint(x: fr.minX + fr.width * 0.5, y: fr.minY + min(fr.height * 0.35, 160))
      // Positive scroll notches scroll upward toward the top of the sidebar where Customize/More live.
      AXSupport.scrollDownAt(pt, notches: 30, repeatCount: 5)
      usleep(140_000)
    }
  }

  private static func activateSidebarButton(
    _ btn: AXUIElement,
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    waitCondition: () -> Bool
  ) -> Bool {
    _ = AXUIElementPerformAction(btn, "AXScrollToVisible" as CFString)
    usleep(80_000)
    _ = AXSupport.press(btn)
    if AXSupport.waitFor(timeout: 1.8, pollMs: 80, { waitCondition() ? true : nil }) != nil {
      return true
    }
    // Fallback: if SwiftUI ignored AXPress on a scrolled sidebar row, scroll sidebar to top and click directly.
    scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp)
    _ = AXUIElementPerformAction(btn, "AXScrollToVisible" as CFString)
    usleep(80_000)
    _ = AXSupport.press(btn)
    if AXSupport.waitFor(timeout: 1.5, pollMs: 80, { waitCondition() ? true : nil }) != nil {
      return true
    }
    if let fr = AXSupport.axFrame(btn),
       let winFr = AXSupport.axFrame(window),
       fr.width > 10, fr.height > 10,
       winFr.contains(CGPoint(x: fr.midX, y: fr.midY)) {
      AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
      AXSupport.clickPoint(CGPoint(x: fr.midX, y: fr.midY))
      return AXSupport.waitFor(timeout: 2.5, pollMs: 80, { waitCondition() ? true : nil }) != nil
    }
    return false
  }

  private static func ensureOnConnectorsPage(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    didExpandMore: inout Bool
  ) -> Bool {
    if let backBtn = AXSupport.findBackButton(in: window) {
      _ = AXSupport.press(backBtn)
      _ = AXSupport.waitFor(timeout: 3.0) { AXSupport.findBackButton(in: window) == nil ? true : nil }
    }

    if AXSupport.findById("customize_tab_connectors", in: window) == nil {
      if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findById("sidebar_toggle", in: window) {
        _ = AXSupport.press(toggle)
        _ = AXSupport.waitFor(timeout: 2.5) { AXSupport.isSidebarVisible(in: window) ? true : nil }
      }
      // Always scroll the sidebar back to top first so scrolled-off Customize / More rows become visible & clickable.
      scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp)

      var sideBtn = AXSupport.findSidebarCustomizeButton(in: window)
      if sideBtn == nil, let moreBtn = AXSupport.findSidebarMoreButton(in: window) {
        _ = activateSidebarButton(moreBtn, window: window, pid: pid, geminiApp: geminiApp) {
          AXSupport.findSidebarCustomizeButton(in: window) != nil
        }
        didExpandMore = true
        sideBtn = AXSupport.findSidebarCustomizeButton(in: window)
      }
      guard let btn = sideBtn else { return false }
      let opened = activateSidebarButton(btn, window: window, pid: pid, geminiApp: geminiApp) {
        AXSupport.findById("customize_tab_connectors", in: window) != nil
      }
      guard opened else { return false }
    }

    if findAddCustomButton(in: window) == nil
        && AXSupport.findById("customize_connectors_reset_mcp_button", in: window) == nil {
      if let tabBtn = AXSupport.findById("customize_tab_connectors", in: window) {
        _ = AXSupport.press(tabBtn)
      }
    }

    return AXSupport.waitFor(timeout: 5.0) {
      (findAddCustomButton(in: window) != nil
        || AXSupport.findById("customize_connectors_reset_mcp_button", in: window) != nil)
        ? true : nil
    } != nil
  }

  private static func hasMaterializedCustomRows(in window: AXUIElement, serverName: String) -> Bool {
    let customRows = AXSupport.findAll(in: window, maxNodes: 900) { el in
      guard AXSupport.axRole(el) == "AXButton" else { return false }
      let id = AXSupport.axId(el)
      guard id.hasPrefix("tab_stop_item_row_") else { return false }
      if id == localBridgeRowId || AXSupport.axLabel(el) == serverName { return true }
      let suffix = String(id.dropFirst("tab_stop_item_row_".count))
      return suffix.count >= 32 && suffix.allSatisfy { $0.isHexDigit }
    }
    return !customRows.isEmpty
  }

  private static func scrollConnectorsToBottom(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    serverName: String
  ) {
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
    let groups = AXSupport.findAll(in: window, maxNodes: 600) { AXSupport.axRole($0) == "AXOpaqueProviderGroup" }
    for g in groups {
      _ = AXUIElementPerformAction(g, "AXScrollToBottom" as CFString)
    }
    usleep(120_000)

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
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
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
    usleep(180_000)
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
    let directItems = AXSupport.findAll(in: moreBtn, maxNodes: 80) { AXSupport.axRole($0) == "AXMenuItem" }
    if let exact = directItems.first(where: { item in
      let t = AXSupport.axLabel(item).lowercased()
      return t.contains("删除") || t.contains("移除") || t.contains("delete") || t.contains("remove")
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
        let t = AXSupport.axLabel(item).lowercased()
        return t.contains("删除") || t.contains("移除") || t.contains("delete") || t.contains("remove")
      }) {
        return exact
      }
      if items.count == 1 { return items[0] }
    }
    return nil
  }

  private static func deleteCurrentDetailEntry(window: AXUIElement, pid: pid_t, geminiApp: NSRunningApplication) -> Bool {
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
    usleep(80_000)

    guard let moreBtn = AXSupport.findById("CustomizeAppDetails.MoreOptionsButton", in: window) else {
      return false
    }
    _ = AXSupport.press(moreBtn)

    guard let deleteItem = AXSupport.waitFor(timeout: 2.5, pollMs: 80, {
      findDeleteMenuItem(moreBtn: moreBtn, window: window)
    }) else {
      return false
    }
    _ = AXSupport.press(deleteItem)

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
    AXSupport.findFirst(in: popup, maxNodes: 80) { el in
      guard AXSupport.axRole(el) == "AXStaticText" else { return false }
      let t = AXSupport.axValueStr(el).lowercased()
      return t.contains("已关联此 mcp") || t.contains("already connected") || t.contains("already linked")
    } != nil
  }

  private static func dismissPopupIfPresent(pid: pid_t) {
    if let popup = findCustomMcpPopup(pid: pid) {
      if let cancelBtn = AXSupport.findById("custom_mcp_url_cancel_button", in: popup)
          ?? AXSupport.findById("custom_mcp_consent_cancel_button", in: popup)
          ?? AXSupport.findById("custom_mcp_review_cancel_button", in: popup) {
        _ = AXSupport.press(cancelBtn)
        _ = AXSupport.waitFor(timeout: 2.5) { findCustomMcpPopup(pid: pid) == nil ? true : nil }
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
      return RemoteMcpSyncResult(ok: false, status: "error", removed: 0, message: "remote MCP URL must start with https://")
    }
    guard AXIsProcessTrusted() else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "Accessibility permission not granted to GeminiShellBridge.app"
      )
    }
    guard let geminiPid = findGeminiPIDs().first,
          let geminiApp = NSRunningApplication(processIdentifier: geminiPid) else {
      return RemoteMcpSyncResult(ok: false, status: "error", removed: 0, message: "Gemini Mac App is not running")
    }
    guard UiAutomationLock.shared.acquire(timeout: 5.0) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "another UI automation task is currently running; please retry shortly"
      )
    }
    defer { UiAutomationLock.shared.release() }

    let previousFrontApp = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication }
    defer {
      if let prev = previousFrontApp, prev.processIdentifier != geminiPid, !prev.isTerminated {
        AXSupport.runOnMainSync { _ = prev.activate() }
      }
    }

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    func remaining() -> TimeInterval { max(1.0, deadline.timeIntervalSinceNow) }

    AXSupport.bringAppToFront(pid: geminiPid, window: nil, app: geminiApp)
    usleep(180_000)

    dismissPopupIfPresent(pid: geminiPid)

    guard let mainWin = AXSupport.waitFor(timeout: 3.0, { findMainWindow(pid: geminiPid) }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "Gemini main window not found (open a Gemini window first)"
      )
    }
    _ = AXUIElementPerformAction(mainWin, kAXRaiseAction as CFString)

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

    guard ensureOnConnectorsPage(window: mainWin, pid: geminiPid, geminiApp: geminiApp, didExpandMore: &didExpandMore) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "could not navigate to Gemini Customize -> Connected Apps page"
      )
    }

    // Safe transaction order: add & verify new URL FIRST before deleting any existing entry.
    // If the new URL fails health-check or handshake, existing working entries remain untouched.
    guard let addBtn = findAddCustomButton(in: mainWin) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "could not locate 'Custom' MCP add button"
      )
    }
    _ = AXSupport.press(addBtn)

    guard let popup = AXSupport.waitFor(timeout: min(5.0, remaining()), { findCustomMcpPopup(pid: geminiPid) }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "Connect to MCP server dialog did not open"
      )
    }

    if AXSupport.findById("custom_mcp_url_text_field", in: popup) == nil {
      guard let cloudTab = AXSupport.findById("custom_mcp_app_link_tab", in: popup) else {
        return RemoteMcpSyncResult(
          ok: false,
          status: "error",
          removed: 0,
          message: "Cloud MCP tab not found in dialog"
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
        message: "server URL text field did not appear"
      )
    }

    var nextReady = false
    var alreadyExists = false
    for _ in 0..<2 {
      pasteIntoTextField(urlField, window: popup, pid: geminiPid, geminiApp: geminiApp, text: targetUrl)
      if AXSupport.waitFor(timeout: 2.0, pollMs: 80, { () -> Bool? in
        guard let btn = AXSupport.findById("custom_mcp_url_next_button", in: popup) else { return nil }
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

    if alreadyExists {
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
      let note = removedCount > 0 ? "already up to date (removed \(removedCount) old)" : "already up to date"
      return RemoteMcpSyncResult(ok: true, status: "up_to_date", removed: removedCount, message: note)
    }

    guard nextReady, let nextBtn = AXSupport.findById("custom_mcp_url_next_button", in: popup) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "Continue button stayed disabled after filling URL"
      )
    }
    _ = AXSupport.press(nextBtn)

    guard let checkbox = AXSupport.waitFor(timeout: min(16.0, remaining()), pollMs: 120, {
      AXSupport.findById("custom_mcp_consent_checkbox", in: popup)
    }) else {
      return RemoteMcpSyncResult(
        ok: false,
        status: "error",
        removed: 0,
        message: "timed out waiting for Gemini to reach remote MCP URL (existing entries untouched)"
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
        message: "Connect button did not enable after checking consent"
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
        message: "timed out waiting for MCP tool discovery (existing entries untouched)"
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
        message: "clicked Save but MCP dialog did not close in time"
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

    let suffix = removedCount > 0 ? " (removed \(removedCount) old)" : ""
    return RemoteMcpSyncResult(
      ok: true,
      status: "synced",
      removed: removedCount,
      message: "synced \(serverName) to Gemini Mac & Web\(suffix)"
    )
    }
  }

  /// Discover all cloud/remote custom MCP connector display names from Gemini's
  /// Customize -> Connected Apps page, cache them in McpPreregisterStore, and restore
  /// the user's original Gemini view and frontmost app.
  static func discoverRemoteMcps(timeoutSeconds: TimeInterval = 20.0) -> (ok: Bool, names: [String], message: String) {
    return autoreleasepool {
    guard AXIsProcessTrusted() else {
      return (false, [], "Accessibility permission required to scan Gemini Connected Apps")
    }
    guard UiAutomationLock.shared.acquire(timeout: 5.0) else {
      return (false, [], "另一项 UI 同步任务正在运行，请稍后重试")
    }
    defer { UiAutomationLock.shared.release() }

    let prevFrontApp = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication }
    guard let geminiApp = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.google.GeminiMacOS"
    ).first else {
      return (false, [], "Gemini Mac App is not running")
    }
    let geminiPid = geminiApp.processIdentifier
    guard let mainWin = findMainWindow(pid: geminiPid) else {
      return (false, [], "Gemini main window not found")
    }

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    let savedState = AXSupport.captureCurrentView(window: mainWin)
    var didExpandMore = false
    defer {
      AXSupport.restoreView(
        window: mainWin,
        saved: savedState.view,
        didExpandSidebar: savedState.didExpandSidebar,
        didExpandMore: didExpandMore
      )
      if let prev = prevFrontApp, prev.processIdentifier != geminiPid {
        AXSupport.runOnMainSync { _ = prev.activate() }
      }
    }

    guard ensureOnConnectorsPage(window: mainWin, pid: geminiPid, geminiApp: geminiApp, didExpandMore: &didExpandMore) else {
      return (false, [], "failed to open Gemini Customize -> Connected Apps")
    }

    // Scroll custom apps list to materialize remote MCP rows (tab_stop_item_row_<32+hex>).
    AXSupport.bringAppToFront(pid: geminiPid, window: mainWin, app: geminiApp)
    let groups = AXSupport.findAll(in: mainWin, maxNodes: 600) { AXSupport.axRole($0) == "AXOpaqueProviderGroup" }
    for g in groups {
      _ = AXUIElementPerformAction(g, "AXScrollToBottom" as CFString)
    }
    usleep(140_000)

    var foundNames: [String] = []
    var seenLower = Set<String>()
    var remoteFingerprints: [String: String] = [:]

    func collectVisibleRemoteRows() {
      let rows = AXSupport.findAll(in: mainWin, maxNodes: 900) { el in
        guard AXSupport.axRole(el) == "AXButton" else { return false }
        let id = AXSupport.axId(el)
        guard id.hasPrefix("tab_stop_item_row_") else { return false }
        let suffix = String(id.dropFirst("tab_stop_item_row_".count))
        return suffix.count >= 32 && suffix.allSatisfy { $0.isHexDigit }
      }
      for row in rows {
        let lbl = AXSupport.axLabel(row).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lbl.isEmpty else { continue }
        let id = AXSupport.axId(row)
        let hexId = String(id.dropFirst("tab_stop_item_row_".count))
        let key = lbl.lowercased()
        if seenLower.insert(key).inserted {
          foundNames.append(lbl)
          remoteFingerprints[lbl] = "remote:\(hexId)"
        }
      }
    }

    collectVisibleRemoteRows()
    if let fr = AXSupport.axFrame(mainWin) {
      let scrollPt = CGPoint(x: fr.minX + fr.width * 0.65, y: fr.minY + fr.height * 0.65)
      for _ in 0..<5 {
        if Date() >= deadline { break }
        autoreleasepool {
          AXSupport.scrollDownAt(scrollPt, notches: -24, repeatCount: 3)
          usleep(160_000)
          collectVisibleRemoteRows()
        }
      }
    }

    foundNames.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    McpPreregisterStore.shared.setDiscoveredRemoteMcps(foundNames)
    McpPreregisterStore.shared.syncFingerprints(remoteFingerprints)
    return (true, foundNames, "发现 \(foundNames.count) 个远端 MCP")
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
