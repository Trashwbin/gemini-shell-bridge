import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation

// MARK: - Gemini Mac App Skill Auto-Sync (Customize -> Skills via AX)

struct GeminiSkillSpec {
  let name: String
  let description: String
  let instructions: String
  let sha256: String
  let sourceURL: URL
}

struct GeminiSkillLocalState {
  let installed: Bool
  let upToDate: Bool
  let syncedAt: String?
  let skillName: String
}

struct GeminiSkillSyncResult: Codable {
  let ok: Bool
  let status: String // "synced" | "up_to_date" | "error"
  let message: String
}

enum GeminiSkillSyncer {
  static let defaultSkillName = "gsb"

  static func isValidSkillName(_ skillName: String) -> Bool {
    guard !skillName.isEmpty, skillName != ".", skillName != "..", !skillName.contains("..") else {
      return false
    }
    return skillName.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
  }

  private static func dataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  static func stateFileURL(for skillName: String = defaultSkillName) -> URL {
    switch skillName {
    case defaultSkillName:
      return dataDirURL().appendingPathComponent("gemini-skill-state.json")
    case "gsb-agent":
      return dataDirURL().appendingPathComponent("gemini-agent-skill-state.json")
    default:
      let safeName = isValidSkillName(skillName) ? skillName : "invalid"
      return dataDirURL().appendingPathComponent("gemini-skill-\(safeName)-state.json")
    }
  }

  static func resolveSkillFileURL(skillName: String = defaultSkillName) -> URL? {
    guard isValidSkillName(skillName) else { return nil }
    let fm = FileManager.default
    var candidates: [URL] = []
    if let res = Bundle.main.resourceURL {
      candidates.append(res.appendingPathComponent("runtime/skills/\(skillName)/SKILL.md"))
    }
    if let custom = ProcessInfo.processInfo.environment["GSB_REPO_DIR"], !custom.isEmpty {
      candidates.append(URL(fileURLWithPath: custom).appendingPathComponent("skills/\(skillName)/SKILL.md"))
    }
    candidates.append(
      Bundle.main.bundleURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("skills/\(skillName)/SKILL.md")
    )
    return candidates.first { fm.fileExists(atPath: $0.path) }
  }

  static func loadBundledSkillSpec(skillName: String = defaultSkillName) -> GeminiSkillSpec? {
    guard isValidSkillName(skillName),
          let url = resolveSkillFileURL(skillName: skillName),
          let raw = try? String(contentsOf: url, encoding: .utf8),
          !raw.isEmpty else {
      return nil
    }
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    var name = skillName
    var description = ""
    var instructions = normalized.trimmingCharacters(in: .whitespacesAndNewlines)

    if normalized.hasPrefix("---\n") {
      let afterOpen = normalized.dropFirst(4)
      if let closeRange = afterOpen.range(of: "\n---\n") ?? afterOpen.range(of: "\n---") {
        let frontmatter = String(afterOpen[..<closeRange.lowerBound])
        let body = String(afterOpen[closeRange.upperBound...])
        instructions = body.trimmingCharacters(in: .whitespacesAndNewlines)
        for line in frontmatter.split(separator: "\n", omittingEmptySubsequences: false) {
          let trimmed = line.trimmingCharacters(in: .whitespaces)
          if trimmed.hasPrefix("name:") {
            let val = stripYamlQuotes(String(trimmed.dropFirst("name:".count)))
            if !val.isEmpty { name = val }
          } else if trimmed.hasPrefix("description:") {
            let val = stripYamlQuotes(String(trimmed.dropFirst("description:".count)))
            if !val.isEmpty { description = val }
          }
        }
      }
    }

    let canonical = "\(name)\n\(description)\n\(instructions)"
    let digest = SHA256.hash(data: Data(canonical.utf8))
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    return GeminiSkillSpec(
      name: name,
      description: description,
      instructions: instructions,
      sha256: hex,
      sourceURL: url
    )
  }

  private static func stripYamlQuotes(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
      if s.count >= 2 {
        s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return s
  }

  static func readLocalState(skillName: String = defaultSkillName) -> GeminiSkillLocalState {
    let bundled = loadBundledSkillSpec(skillName: skillName)
    let expectedSha = bundled?.sha256 ?? ""
    let targetURL = stateFileURL(for: skillName)
    guard let data = try? Data(contentsOf: targetURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let installed = obj["installed"] as? Bool,
          installed else {
      return GeminiSkillLocalState(
        installed: false,
        upToDate: false,
        syncedAt: nil,
        skillName: bundled?.name ?? skillName
      )
    }
    let savedSha = (obj["content_sha"] as? String) ?? ""
    let syncedAt = obj["synced_at"] as? String
    let savedName = (obj["name"] as? String) ?? (bundled?.name ?? skillName)
    let upToDate = !expectedSha.isEmpty && savedSha == expectedSha
    return GeminiSkillLocalState(
      installed: true,
      upToDate: upToDate,
      syncedAt: syncedAt,
      skillName: savedName
    )
  }

  /// Fast local-only check (no SKILL.md hashing) returning the synced skill name if installed.
  static func installedSkillName(skillName: String = defaultSkillName) -> String? {
    let targetURL = stateFileURL(for: skillName)
    guard let data = try? Data(contentsOf: targetURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let installed = obj["installed"] as? Bool,
          installed else {
      return nil
    }
    let raw = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return raw.isEmpty ? skillName : raw
  }

  private static func saveLocalState(spec: GeminiSkillSpec, skillName: String) {
    let iso = ISO8601DateFormatter().string(from: Date())
    let payload: [String: Any] = [
      "name": spec.name,
      "installed": true,
      "content_sha": spec.sha256,
      "synced_at": iso,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
      return
    }
    let fm = FileManager.default
    let targetURL = stateFileURL(for: skillName)
    let dir = targetURL.deletingLastPathComponent()
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmpURL = dir.appendingPathComponent(".gemini-skill-state.\(getpid()).\(UUID().uuidString).tmp")
    let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    var ok = false
    defer {
      Darwin.close(fd)
      if !ok { try? fm.removeItem(at: tmpURL) }
    }
    let wrote: Bool = data.withUnsafeBytes { buf in
      guard let base = buf.baseAddress else { return false }
      var off = 0
      while off < data.count {
        let n = Darwin.write(fd, base.advanced(by: off), data.count - off)
        if n <= 0 { return false }
        off += n
      }
      return true
    }
    if wrote, Darwin.rename(tmpURL.path, targetURL.path) == 0 {
      ok = true
    }
  }

  // MARK: - AX Navigation Helpers

  private static func findMainWindow(pid: pid_t) -> AXUIElement? {
    let wins = AXSupport.axWindows(pid: pid)
    for win in wins {
      if AXSupport.findSidebarToggle(in: win) != nil { return win }
    }
    for win in wins {
      if AXSupport.findOutlineShallow(in: win) != nil { return win }
    }
    return wins.first
  }

  private static func scrollSidebarToTop(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    allowForegroundFallback: Bool
  ) {
    guard let outline = AXSupport.findSidebarOutline(in: window) else { return }
    _ = AXSupport.scrollSidebarOutlineToTopSilently(window: window)
    usleep(80_000)
    guard allowForegroundFallback else { return }
    AXSupport.bringAppToFront(pid: pid, window: window, app: geminiApp)
    if let fr = AXSupport.axFrame(outline), fr.width > 40, fr.height > 40 {
      let pt = CGPoint(x: fr.minX + fr.width * 0.5, y: fr.minY + min(fr.height * 0.35, 160))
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
    scrollSidebarToTop(window: window, pid: pid, geminiApp: geminiApp, allowForegroundFallback: false)
    let retryBtn = refindButton() ?? initialBtn
    _ = AXUIElementPerformAction(retryBtn, "AXScrollToVisible" as CFString)
    usleep(80_000)
    _ = AXSupport.press(retryBtn)
    if AXSupport.waitFor(timeout: 1.5, pollMs: 80, { waitCondition() ? true : nil }) != nil {
      return true
    }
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

  private static func findSkillsCreateButton(in window: AXUIElement) -> AXUIElement? {
    var found: AXUIElement?
    AXSupport.walkWithInfo(root: window, maxNodes: 420, pruneOutline: true, pruneToolbar: true) { el, role, id in
      guard role == "AXButton" else { return true }
      let lowId = id.lowercased()
      if id == "tab_stop_创建" || lowId == "tab_stop_create" || lowId == "customize_skills_create_button" {
        found = el
        return false
      }
      if id.hasPrefix("tab_stop_")
          && !id.hasPrefix("tab_stop_item_row_")
          && !id.hasPrefix("tab_stop_back_header_") {
        let lbl = GeminiLexicon.normalize(AXSupport.axLabel(el))
        if lbl == "创建" || lbl == "create" || lbl == "new skill" || lbl == "新建" {
          found = el
          return false
        }
      }
      return true
    }
    return found
  }

  private static func ensureOnSkillsPage(
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication,
    didExpandMore: inout Bool
  ) -> Bool {
    if let backBtn = findSkillEditorBackButton(in: window) ?? AXSupport.findBackButton(in: window) {
      _ = AXSupport.press(backBtn)
      usleep(250_000)
    }

    var skillsTab = AXSupport.findById("customize_tab_skills", in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true)
    if skillsTab == nil {
      if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXSupport.press(toggle)
        _ = AXSupport.waitFor(timeout: 2.0, pollMs: 60) { AXSupport.isSidebarVisible(in: window) ? true : nil }
      }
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
        AXSupport.findById("customize_tab_skills", in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true) != nil
      }
      guard opened else { return false }
      skillsTab = AXSupport.findById("customize_tab_skills", in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: false, pruneCells: true)
    }

    guard let tabBtn = skillsTab else { return false }
    _ = AXSupport.press(tabBtn)

    let ready = AXSupport.waitFor(timeout: 4.5, pollMs: 80) {
      findSkillsCreateButton(in: window) != nil ? true : nil
    } != nil
    guard ready else { return false }
    // Wait briefly for existing skill rows to finish rendering so we don't race into duplicate creation.
    _ = AXSupport.waitFor(timeout: 1.5, pollMs: 100) { () -> Bool? in
      var hasRow = false
      AXSupport.walkWithInfo(root: window, maxNodes: 420, pruneOutline: true, pruneToolbar: true) { _, role, id in
        if role == "AXButton" && id.hasPrefix("tab_stop_item_row_") {
          hasRow = true
          return false
        }
        return true
      }
      return hasRow ? true : nil
    }
    usleep(180_000)
    return true
  }

  private static func findExistingSkillRow(named skillName: String, in window: AXUIElement) -> AXUIElement? {
    let target = GeminiLexicon.normalize(skillName)
    var found: AXUIElement?
    AXSupport.walkWithInfo(root: window, maxNodes: 600, pruneOutline: true, pruneToolbar: true) { el, role, id in
      guard role == "AXButton", id.hasPrefix("tab_stop_item_row_") else { return true }
      let lbl = GeminiLexicon.normalize(AXSupport.axLabel(el))
      if lbl == target
          || lbl.hasPrefix(target + ",")
          || lbl.hasPrefix(target + "、")
          || lbl.hasPrefix(target + "\n") {
        found = el
        return false
      }
      return true
    }
    return found
  }

  private static func findManualCreateButton(in popover: AXUIElement) -> AXUIElement? {
    let buttons = AXSupport.findAll(in: popover, maxNodes: 80, pruneOutline: true, pruneToolbar: true) {
      AXSupport.axRole($0) == "AXButton"
    }
    let manualTerms = ["手动创建", "编写指令", "create manually", "manual", "write instructions"]
    if let matched = buttons.first(where: { btn in
      GeminiLexicon.containsAny(AXSupport.axLabel(btn), terms: manualTerms)
    }) {
      return matched
    }
    // Standard order in Gemini Skills Create popover: [0]=Create with Gemini, [1]=Create manually, [2]=Upload skill
    if buttons.count >= 2 {
      return buttons[1]
    }
    return nil
  }

  private static func findInstructionsTextArea(in window: AXUIElement) -> AXUIElement? {
    if let scrollArea = AXSupport.findById("skill_editor.instructions_input", in: window, maxNodes: 420, pruneOutline: true, pruneToolbar: true) {
      if AXSupport.axRole(scrollArea) == "AXTextArea" {
        return scrollArea
      }
      if let ta = AXSupport.findFirst(in: scrollArea, maxNodes: 40, pruneOutline: true, pruneToolbar: true, matching: {
        AXSupport.axRole($0) == "AXTextArea"
      }) {
        return ta
      }
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 350, matching: {
      AXSupport.axRole($0) == "AXTextArea"
    })
  }

  private static func findSkillEditorBackButton(in window: AXUIElement) -> AXUIElement? {
    var found: AXUIElement?
    AXSupport.walkWithInfo(root: window, maxNodes: 240, pruneOutline: true, pruneToolbar: false, pruneCells: true) { el, role, id in
      guard role == "AXButton", !id.hasPrefix("sidebar.") else { return true }
      let lbl = GeminiLexicon.normalize(AXSupport.axLabel(el))
      if lbl.contains("返回") && lbl.contains("skill") {
        found = el
        return false
      }
      if lbl.contains("back") && lbl.contains("skill") {
        found = el
        return false
      }
      return true
    }
    return found
  }

  private static func isSaveButtonSaved(_ btn: AXUIElement) -> Bool {
    let lbl = GeminiLexicon.normalize(AXSupport.axLabel(btn))
    return lbl == "已保存" || lbl == "saved"
  }

  private static func findSkillEditorErrorText(in window: AXUIElement) -> String? {
    let errorTerms = [
      "安全审查", "未通过", "无法保存", "无法创建", "保存失败", "违反", "不符合", "上传失败",
      "safety review", "safety check", "failed to save", "could not save",
      "couldn't save", "unable to save", "cannot save", "violates", "not allowed"
    ]
    var found: String?
    AXSupport.walkWithInfo(root: window, maxNodes: 260, pruneOutline: true, pruneToolbar: true) { el, role, id in
      if id == "skill_editor.instructions_input" || id == "skill_editor.name_input" || id == "skill_editor.description_input" {
        return true
      }
      guard role == "AXStaticText" || role == "AXSheet" || role == "AXDialog" else { return true }
      let raw = AXSupport.axLabel(el).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty, raw.count <= 240 else { return true }
      if GeminiLexicon.containsAny(raw, terms: errorTerms) {
        found = raw
        return false
      }
      return true
    }
    return found
  }

  private static func pasteIntoField(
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
    usleep(90_000)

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
    usleep(45_000)
    AXSupport.sendKeyCombo(keyCode: 51, flags: []) // Delete
    usleep(45_000)

    AXSupport.runOnMainSync {
      let pb = NSPasteboard.general
      pb.clearContents()
      pb.setString(text, forType: .string)
    }
    usleep(40_000)

    AXSupport.sendKeyCombo(keyCode: 9, flags: .maskCommand) // Cmd+V
    usleep(160_000)
  }

  private static func setFieldValue(
    _ field: AXUIElement,
    targetValue: String,
    window: AXUIElement,
    pid: pid_t,
    geminiApp: NSRunningApplication
  ) -> Bool {
    let cur = AXSupport.axValueStr(field).trimmingCharacters(in: .whitespacesAndNewlines)
    let want = targetValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if cur == want {
      return true
    }
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let err = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, targetValue as CFTypeRef)
    if err == .success {
      usleep(90_000)
      let after = AXSupport.axValueStr(field).trimmingCharacters(in: .whitespacesAndNewlines)
      if after == want {
        return true
      }
    }
    pasteIntoField(field, window: window, pid: pid, geminiApp: geminiApp, text: targetValue)
    let afterPaste = AXSupport.axValueStr(field).trimmingCharacters(in: .whitespacesAndNewlines)
    return afterPaste == want
  }

  // MARK: - Main Sync Entrypoint

  static func syncToGeminiApp(skillName: String = defaultSkillName, timeoutSeconds: TimeInterval = 40.0) -> GeminiSkillSyncResult {
    return autoreleasepool {
      guard isValidSkillName(skillName) else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: "Invalid skill name: \(skillName)")
      }
      guard let spec = loadBundledSkillSpec(skillName: skillName) else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("general.skill_missing"))
      }
      guard AXIsProcessTrusted() else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("sync.err.need_ax"))
      }
      let geminiState = AXSupport.checkGeminiAppState()
      guard case .running(let geminiPid) = geminiState,
            let geminiApp = NSRunningApplication(processIdentifier: geminiPid) else {
        return GeminiSkillSyncResult(
          ok: false,
          status: "error",
          message: geminiState.blockingMessage ?? L10n.t("ax.block.not_running")
        )
      }
      guard UiAutomationLock.shared.acquire(timeout: 5.0, reason: "sync_gemini_skill") else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("sync.err.busy"))
      }
      defer { UiAutomationLock.shared.release() }

      let selfPid = ProcessInfo.processInfo.processIdentifier
      let prevFrontApp = AXSupport.runOnMainSync { NSWorkspace.shared.frontmostApplication }
      let prevUnderlyingApp = prevFrontApp?.processIdentifier == selfPid
        ? AXSupport.captureUnderlyingNormalApp(excluding: [selfPid, geminiPid])
        : nil
      defer {
        AXSupport.restorePreviousFrontApp(
          geminiPid: geminiPid,
          previousFrontApp: prevFrontApp,
          underlyingApp: prevUnderlyingApp
        )
      }

      guard let mainWin = findMainWindow(pid: geminiPid) else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("ax.block.no_window"))
      }

      let deadline = Date().addingTimeInterval(timeoutSeconds)
      func remaining() -> TimeInterval { max(1.0, deadline.timeIntervalSinceNow) }

      let (savedView, didExpandSidebar) = AXSupport.captureCurrentView(window: mainWin)
      var didExpandMore = false
      defer {
        if let backBtn = findSkillEditorBackButton(in: mainWin) {
          _ = AXSupport.press(backBtn)
          usleep(220_000)
        }
        AXSupport.restoreView(
          window: mainWin,
          saved: savedView,
          didExpandSidebar: didExpandSidebar,
          didExpandMore: didExpandMore
        )
      }

      guard ensureOnSkillsPage(window: mainWin, pid: geminiPid, geminiApp: geminiApp, didExpandMore: &didExpandMore) else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.open_skills"))
      }

      let isUpdatingExisting: Bool
      if let existingRow = findExistingSkillRow(named: spec.name, in: mainWin) {
        isUpdatingExisting = true
        _ = AXSupport.press(existingRow)
      } else {
        isUpdatingExisting = false
        guard let createBtn = findSkillsCreateButton(in: mainWin) else {
          return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.no_create_btn"))
        }
        _ = AXSupport.press(createBtn)
        guard let popover = AXSupport.waitFor(timeout: min(4.0, remaining()), pollMs: 80, {
          AXSupport.findFirst(in: mainWin, maxNodes: 350, pruneOutline: true, pruneToolbar: true) {
            AXSupport.axRole($0) == "AXPopover"
          }
        }) else {
          return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.no_create_menu"))
        }
        guard let manualBtn = findManualCreateButton(in: popover) else {
          return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.no_manual_btn"))
        }
        _ = AXSupport.press(manualBtn)
      }

      guard let nameField = AXSupport.waitFor(timeout: min(5.0, remaining()), pollMs: 80, {
        AXSupport.findById("skill_editor.name_input", in: mainWin, maxNodes: 420, pruneOutline: true, pruneToolbar: true)
      }),
      let descField = AXSupport.findById("skill_editor.description_input", in: mainWin, maxNodes: 420, pruneOutline: true, pruneToolbar: true),
      let instrArea = findInstructionsTextArea(in: mainWin),
      let saveBtn = AXSupport.findById("skill_editor.save_button", in: mainWin, maxNodes: 420, pruneOutline: true, pruneToolbar: true) else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.editor_not_ready"))
      }

      // If updating an existing skill whose 3 fields already match verbatim, skip redundant save.
      let curName = AXSupport.axValueStr(nameField).trimmingCharacters(in: .whitespacesAndNewlines)
      let curDesc = AXSupport.axValueStr(descField).trimmingCharacters(in: .whitespacesAndNewlines)
      let curInstr = AXSupport.axValueStr(instrArea).trimmingCharacters(in: .whitespacesAndNewlines)
      if isUpdatingExisting && GeminiLexicon.normalize(curName) != GeminiLexicon.normalize(spec.name) {
        fputs("[\(ts())] [skill-sync] refusing to overwrite mismatched skill row name=[\(curName)] expected=[\(spec.name)]\n", stderr)
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.editor_not_ready"))
      }
      if isUpdatingExisting
          && curName == spec.name.trimmingCharacters(in: .whitespacesAndNewlines)
          && curDesc == spec.description.trimmingCharacters(in: .whitespacesAndNewlines)
          && curInstr == spec.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
          && isSaveButtonSaved(saveBtn) {
        saveLocalState(spec: spec, skillName: skillName)
        fputs("[\(ts())] [skill-sync] \(spec.name) already up to date in Gemini Mac App\n", stderr)
        return GeminiSkillSyncResult(ok: true, status: "up_to_date", message: L10n.t("general.skill_up_to_date"))
      }

      var okName = setFieldValue(nameField, targetValue: spec.name, window: mainWin, pid: geminiPid, geminiApp: geminiApp)
      var okDesc = setFieldValue(descField, targetValue: spec.description, window: mainWin, pid: geminiPid, geminiApp: geminiApp)
      var okInstr = setFieldValue(instrArea, targetValue: spec.instructions, window: mainWin, pid: geminiPid, geminiApp: geminiApp)

      // Ensure SwiftUI @State noticed the edits and enabled the Save button; if not, paste fields once and re-verify.
      var readySaveBtn = AXSupport.waitFor(timeout: 1.5, pollMs: 80) { () -> AXUIElement? in
        guard let b = AXSupport.findById("skill_editor.save_button", in: mainWin, maxNodes: 420, pruneOutline: true, pruneToolbar: true),
              AXSupport.axEnabled(b), !isSaveButtonSaved(b) else {
          return nil
        }
        return b
      }
      if readySaveBtn == nil || !(okName && okDesc && okInstr) {
        pasteIntoField(nameField, window: mainWin, pid: geminiPid, geminiApp: geminiApp, text: spec.name)
        pasteIntoField(descField, window: mainWin, pid: geminiPid, geminiApp: geminiApp, text: spec.description)
        pasteIntoField(instrArea, window: mainWin, pid: geminiPid, geminiApp: geminiApp, text: spec.instructions)
        okName = AXSupport.axValueStr(nameField).trimmingCharacters(in: .whitespacesAndNewlines)
          == spec.name.trimmingCharacters(in: .whitespacesAndNewlines)
        okDesc = AXSupport.axValueStr(descField).trimmingCharacters(in: .whitespacesAndNewlines)
          == spec.description.trimmingCharacters(in: .whitespacesAndNewlines)
        okInstr = AXSupport.axValueStr(instrArea).trimmingCharacters(in: .whitespacesAndNewlines)
          == spec.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        readySaveBtn = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { () -> AXUIElement? in
          guard let b = AXSupport.findById("skill_editor.save_button", in: mainWin, maxNodes: 420, pruneOutline: true, pruneToolbar: true),
                AXSupport.axEnabled(b), !isSaveButtonSaved(b) else {
            return nil
          }
          return b
        }
      }

      guard okName && okDesc && okInstr, let btnToPress = readySaveBtn else {
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.save_disabled"))
      }

      _ = AXSupport.press(btnToPress)

      enum SaveOutcome {
        case saved
        case failed(String)
      }
      let outcome = AXSupport.waitFor(timeout: min(20.0, remaining()), pollMs: 350) { () -> SaveOutcome? in
        if let errText = findSkillEditorErrorText(in: mainWin) {
          return .failed(errText)
        }
        if let b = AXSupport.findById("skill_editor.save_button", in: mainWin, maxNodes: 300, pruneOutline: true, pruneToolbar: true) {
          return isSaveButtonSaved(b) ? .saved : nil
        }
        // Only treat missing save button as dismissed if the editor itself is gone and the Skills list is back.
        if AXSupport.findById("skill_editor.name_input", in: mainWin, maxNodes: 200, pruneOutline: true, pruneToolbar: true) == nil
            && findSkillsCreateButton(in: mainWin) != nil {
          return .saved
        }
        return nil
      }

      switch outcome {
      case .failed(let errText):
        fputs("[\(ts())] [skill-sync] save rejected by Gemini: \(errText)\n", stderr)
        return GeminiSkillSyncResult(ok: false, status: "error", message: errText)
      case nil:
        if let errText = findSkillEditorErrorText(in: mainWin) {
          fputs("[\(ts())] [skill-sync] save rejected by Gemini: \(errText)\n", stderr)
          return GeminiSkillSyncResult(ok: false, status: "error", message: errText)
        }
        let btnState = AXSupport.findById("skill_editor.save_button", in: mainWin, maxNodes: 420, pruneOutline: true, pruneToolbar: true).map {
          "label=\(AXSupport.axLabel($0)) enabled=\(AXSupport.axEnabled($0))"
        } ?? "missing"
        fputs("[\(ts())] [skill-sync] save timeout (save_button: \(btnState))\n", stderr)
        return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.save_timeout"))
      case .saved:
        break
      }

      if let backBtn = findSkillEditorBackButton(in: mainWin) {
        _ = AXSupport.press(backBtn)
        let verified = AXSupport.waitFor(timeout: min(4.0, remaining()), pollMs: 100) { () -> Bool? in
          findExistingSkillRow(named: spec.name, in: mainWin) != nil ? true : nil
        } ?? false
        if !verified {
          fputs("[\(ts())] [skill-sync] post-save row verification failed for \(spec.name)\n", stderr)
          return GeminiSkillSyncResult(ok: false, status: "error", message: L10n.t("skill.err.save_timeout"))
        }
      }

      saveLocalState(spec: spec, skillName: skillName)
      fputs("[\(ts())] [skill-sync] synced \(spec.name) into Gemini Mac App (existing=\(isUpdatingExisting))\n", stderr)
      return GeminiSkillSyncResult(ok: true, status: "synced", message: L10n.t("general.skill_installed_ok"))
    }
  }
}
