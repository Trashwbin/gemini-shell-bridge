import AppKit
import ApplicationServices
import Darwin
import Security

// MARK: - Unified Floating Permission Drag-Card (Full Disk Access & Accessibility)

final class DraggableAppWell: NSView, NSDraggingSource {
  private let bundleURL: URL
  private let subtitle: String
  private let appIcon: NSImage
  private var mouseDownPoint: NSPoint?
  private var dragStarted = false

  init(
    frame: NSRect,
    bundleURL: URL,
    subtitle: String = L10n.t("perm.subtitle.fda")
  ) {
    self.bundleURL = bundleURL
    self.subtitle = subtitle
    let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
    icon.size = NSSize(width: 64, height: 64)
    self.appIcon = icon
    super.init(frame: frame)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) not supported")
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let box = bounds.insetBy(dx: 4, dy: 4)
    let path = NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12)
    NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
    path.fill()

    NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
    path.lineWidth = 1.5
    let pattern: [CGFloat] = [6, 4]
    path.setLineDash(pattern, count: pattern.count, phase: 0)
    path.stroke()

    let iconSize: CGFloat = 64
    let iconRect = NSRect(
      x: (bounds.width - iconSize) / 2,
      y: bounds.height - iconSize - 18,
      width: iconSize,
      height: iconSize
    )
    appIcon.draw(in: iconRect)

    let titleStyle = NSMutableParagraphStyle()
    titleStyle.alignment = .center
    let titleAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: titleStyle,
    ]
    let titleStr = bundleURL.lastPathComponent as NSString
    titleStr.draw(
      in: NSRect(x: 12, y: 34, width: bounds.width - 24, height: 20),
      withAttributes: titleAttrs
    )

    let subAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
      .foregroundColor: NSColor.secondaryLabelColor,
      .paragraphStyle: titleStyle,
    ]
    let subStr = subtitle as NSString
    subStr.draw(
      in: NSRect(x: 12, y: 12, width: bounds.width - 24, height: 18),
      withAttributes: subAttrs
    )
  }

  override func mouseDown(with event: NSEvent) {
    mouseDownPoint = convert(event.locationInWindow, from: nil)
    dragStarted = false
  }

  override func mouseDragged(with event: NSEvent) {
    guard !dragStarted else { return }
    let pt = convert(event.locationInWindow, from: nil)
    if let down = mouseDownPoint, hypot(pt.x - down.x, pt.y - down.y) < 3 {
      return
    }
    dragStarted = true
    let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
    let dragRect = NSRect(x: pt.x - 32, y: pt.y - 32, width: 64, height: 64)
    item.setDraggingFrame(dragRect, contents: appIcon)
    beginDraggingSession(with: [item], event: event, source: self)
  }

  override func mouseUp(with event: NSEvent) {
    mouseDownPoint = nil
    dragStarted = false
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    [.copy, .link]
  }
}

enum PermissionPromptKind {
  case fullDiskAccess
  case accessibility

  var windowTitle: String {
    switch self {
    case .fullDiskAccess: return L10n.t("perm.title.fda")
    case .accessibility: return L10n.t("perm.title.ax")
    }
  }

  var subtitle: String {
    switch self {
    case .fullDiskAccess: return L10n.t("perm.subtitle.fda")
    case .accessibility: return L10n.t("perm.subtitle.ax")
    }
  }

  var settingsURL: URL {
    switch self {
    case .fullDiskAccess:
      return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    case .accessibility:
      return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    }
  }
}

enum PermissionAuthState {
  private static let lock = NSLock()

  private static func stateFileURL() -> URL {
    let dir: URL
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dir = URL(fileURLWithPath: custom)
    } else {
      dir = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
    }
    return dir.appendingPathComponent("auth-state.json")
  }

  static func currentAppVersion() -> String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
  }

  static func currentCodeSignatureCdhash() -> String {
    var selfCode: SecCode?
    guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let code = selfCode else {
      return ""
    }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let sCode = staticCode else {
      return ""
    }
    var infoRef: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
    guard SecCodeCopySigningInformation(sCode, flags, &infoRef) == errSecSuccess,
          let info = infoRef as? [String: Any],
          let uniqueData = info[kSecCodeInfoUnique as String] as? Data,
          !uniqueData.isEmpty else {
      return ""
    }
    return uniqueData.map { String(format: "%02x", $0) }.joined()
  }

  private static func readStateUnlocked() -> [String: String] {
    let url = stateFileURL()
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
      return [:]
    }
    return obj
  }

  private static func writeStateUnlocked(_ state: [String: String]) {
    let url = stateFileURL()
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) else {
      return
    }
    let tmpURL = dir.appendingPathComponent(".auth-state.\(getpid()).\(UUID().uuidString).tmp")
    let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    var ok = false
    defer {
      Darwin.close(fd)
      if !ok { try? FileManager.default.removeItem(at: tmpURL) }
    }
    let wroteAll = data.withUnsafeBytes { rawBuf -> Bool in
      guard let base = rawBuf.baseAddress else { return false }
      var written = 0
      while written < data.count {
        let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
        if n <= 0 { return false }
        written += n
      }
      return true
    }
    if wroteAll && Darwin.rename(tmpURL.path, url.path) == 0 {
      ok = true
    }
  }

  static func recordAuthorized(kind: PermissionPromptKind) {
    let ver = currentAppVersion()
    let cdhash = currentCodeSignatureCdhash()
    lock.lock()
    defer { lock.unlock() }
    var state = readStateUnlocked()
    switch kind {
    case .accessibility:
      if state["last_ax_version"] == ver && state["last_ax_cdhash"] == cdhash && state["last_reset_ax_cdhash"] == nil {
        return
      }
      state["last_ax_version"] = ver
      state["last_ax_cdhash"] = cdhash
      state.removeValue(forKey: "last_reset_ax_cdhash")
    case .fullDiskAccess:
      if state["last_fda_version"] == ver && state["last_fda_cdhash"] == cdhash {
        return
      }
      state["last_fda_version"] = ver
      state["last_fda_cdhash"] = cdhash
    }
    writeStateUnlocked(state)
  }

  /// Returns a localized upgrade notice when a previously authorized version/signature differs from current.
  static func upgradeNotice(for kind: PermissionPromptKind) -> String? {
    let curVer = currentAppVersion()
    let curHash = currentCodeSignatureCdhash()
    lock.lock()
    let state = readStateUnlocked()
    lock.unlock()

    let prevVer: String?
    let prevHash: String?
    switch kind {
    case .accessibility:
      prevVer = state["last_ax_version"]
      prevHash = state["last_ax_cdhash"]
    case .fullDiskAccess:
      prevVer = state["last_fda_version"]
      prevHash = state["last_fda_cdhash"]
    }

    if let oldVer = prevVer, !oldVer.isEmpty, oldVer != curVer {
      return (kind == .accessibility)
        ? L10n.f("perm.upgrade.ax_version", oldVer, curVer)
        : L10n.f("perm.upgrade.fda_version", oldVer, curVer)
    }
    if let oldHash = prevHash, !oldHash.isEmpty, !curHash.isEmpty, oldHash != curHash {
      return (kind == .accessibility)
        ? L10n.t("perm.upgrade.ax_sig")
        : L10n.t("perm.upgrade.fda_sig")
    }
    return nil
  }

  /// Called on app startup when AXIsProcessTrusted() == false: if this build differs from the last
  /// authorized version/cdhash (e.g. DMG drag-and-drop overwrite), auto-reset stale Accessibility TCC entries once.
  @discardableResult
  static func autoResetStaleAccessibilityIfUpgraded() -> Bool {
    let curVer = currentAppVersion()
    let curHash = currentCodeSignatureCdhash()
    let resetKey = !curHash.isEmpty ? curHash : curVer

    lock.lock()
    var state = readStateUnlocked()
    let prevVer = state["last_ax_version"] ?? ""
    let prevHash = state["last_ax_cdhash"] ?? ""
    let alreadyReset = state["last_reset_ax_cdhash"] == resetKey
    let versionChanged = !prevVer.isEmpty && prevVer != curVer
    let hashChanged = !prevHash.isEmpty && !curHash.isEmpty && prevHash != curHash
    guard (versionChanged || hashChanged) && !alreadyReset else {
      lock.unlock()
      return false
    }
    state["last_reset_ax_cdhash"] = resetKey
    writeStateUnlocked(state)
    lock.unlock()

    resetAccessibilityTCCEntry()
    fputs("[\(ts())] [tcc] detected upgrade (\(prevVer) -> \(curVer)) with invalid AX grant; auto-reset stale Accessibility entry\n", stderr)
    return true
  }
}

func resetAccessibilityTCCEntry() {
  let bundleId = Bundle.main.bundleIdentifier ?? "com.gemini-shell-bridge.app"
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
  proc.arguments = ["reset", "Accessibility", bundleId]
  proc.standardOutput = FileHandle.nullDevice
  proc.standardError = FileHandle.nullDevice
  try? proc.run()
  proc.waitUntilExit()
}

final class PermissionPromptController: NSObject, NSWindowDelegate {
  static let userDismissExitCode: Int32 = 10
  private let settingsURL: URL
  weak var window: NSWindow?

  init(settingsURL: URL) {
    self.settingsURL = settingsURL
    super.init()
  }

  @objc func openSettings() {
    NSWorkspace.shared.open(settingsURL)
  }

  @objc func skipClicked() {
    window?.orderOut(nil)
    exit(Self.userDismissExitCode)
  }

  func windowWillClose(_ notification: Notification) {
    exit(Self.userDismissExitCode)
  }
}

func runPermissionPromptMode(kind: PermissionPromptKind, required: Bool) -> Never {
  if kind == .accessibility {
    resetAccessibilityTCCEntry()
  }

  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)

  let controller = PermissionPromptController(settingsURL: kind.settingsURL)
  controller.openSettings()

  let upgradeNotice = PermissionAuthState.upgradeNotice(for: kind)
  let width: CGFloat = 468
  let height: CGFloat = upgradeNotice != nil ? 304 : 252
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: width, height: height),
    styleMask: [.titled, .closable],
    backing: .buffered,
    defer: false
  )
  window.title = kind.windowTitle
  window.level = .floating
  window.isReleasedWhenClosed = false
  window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  window.delegate = controller
  controller.window = window

  if let screen = NSScreen.main?.visibleFrame {
    let x = screen.minX + max(24, (screen.width - width) * 0.18)
    let y = screen.minY + (screen.height - height) * 0.62
    window.setFrameOrigin(NSPoint(x: x, y: y))
  } else {
    window.center()
  }

  let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

  let wellTopMargin: CGFloat = upgradeNotice != nil ? 70 : 18
  let wellHeight: CGFloat = 148
  let wellY: CGFloat = height - wellTopMargin - wellHeight

  if let notice = upgradeNotice {
    let bannerBox = NSView(frame: NSRect(x: 18, y: height - 58, width: width - 36, height: 42))
    bannerBox.wantsLayer = true
    bannerBox.layer?.cornerRadius = 8
    bannerBox.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
    bannerBox.layer?.borderWidth = 0.75
    bannerBox.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.45).cgColor

    let noticeLbl = NSTextField(wrappingLabelWithString: notice)
    noticeLbl.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    noticeLbl.textColor = .labelColor
    noticeLbl.maximumNumberOfLines = 2
    noticeLbl.lineBreakMode = .byWordWrapping
    noticeLbl.translatesAutoresizingMaskIntoConstraints = false
    bannerBox.addSubview(noticeLbl)
    NSLayoutConstraint.activate([
      noticeLbl.leadingAnchor.constraint(equalTo: bannerBox.leadingAnchor, constant: 10),
      noticeLbl.trailingAnchor.constraint(equalTo: bannerBox.trailingAnchor, constant: -10),
      noticeLbl.centerYAnchor.constraint(equalTo: bannerBox.centerYAnchor),
    ])
    content.addSubview(bannerBox)
  }

  let well = DraggableAppWell(
    frame: NSRect(x: 18, y: wellY, width: width - 36, height: wellHeight),
    bundleURL: Bundle.main.bundleURL,
    subtitle: kind.subtitle
  )
  content.addSubview(well)

  let hintText = (kind == .accessibility)
    ? L10n.t("perm.hint.ax")
    : L10n.t("perm.hint.fda")
  let hint = NSTextField(wrappingLabelWithString: hintText)
  hint.font = NSFont.systemFont(ofSize: 11)
  hint.textColor = .secondaryLabelColor
  hint.maximumNumberOfLines = 3
  hint.lineBreakMode = .byWordWrapping
  hint.translatesAutoresizingMaskIntoConstraints = false

  let openBtn = NSButton(title: L10n.t("perm.open_settings"), target: controller, action: #selector(PermissionPromptController.openSettings))
  openBtn.bezelStyle = .rounded
  openBtn.setContentHuggingPriority(.required, for: .horizontal)
  openBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
  openBtn.translatesAutoresizingMaskIntoConstraints = false

  let dismissTitle = required ? L10n.t("common.cancel") : L10n.t("common.skip")
  let skipBtn = NSButton(title: dismissTitle, target: controller, action: #selector(PermissionPromptController.skipClicked))
  skipBtn.bezelStyle = .rounded
  skipBtn.keyEquivalent = "\u{1b}"
  skipBtn.setContentHuggingPriority(.required, for: .horizontal)
  skipBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
  skipBtn.translatesAutoresizingMaskIntoConstraints = false

  let footer = NSStackView(views: [hint, openBtn, skipBtn])
  footer.orientation = .horizontal
  footer.alignment = .centerY
  footer.spacing = 8
  footer.translatesAutoresizingMaskIntoConstraints = false
  content.addSubview(footer)
  NSLayoutConstraint.activate([
    footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
    footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
    footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
  ])

  var axTimer: Timer?
  if kind == .accessibility {
    axTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
      if AXIsProcessTrusted() {
        PermissionAuthState.recordAuthorized(kind: .accessibility)
        window.orderOut(nil)
        exit(0)
      }
    }
  }

  window.contentView = content
  window.makeKeyAndOrderFront(nil)
  app.activate()

  withExtendedLifetime((window, controller, axTimer)) {
    app.run()
  }
  exit(0)
}
