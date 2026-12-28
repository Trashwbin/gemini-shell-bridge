import AppKit
import ApplicationServices
import Darwin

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

  let width: CGFloat = 460
  let height: CGFloat = 236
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

  let well = DraggableAppWell(
    frame: NSRect(x: 18, y: 68, width: width - 36, height: 148),
    bundleURL: Bundle.main.bundleURL,
    subtitle: kind.subtitle
  )
  content.addSubview(well)

  let hintText = (kind == .accessibility)
    ? L10n.t("perm.hint.ax")
    : L10n.t("perm.hint.fda")
  let hint = NSTextField(wrappingLabelWithString: hintText)
  hint.font = NSFont.systemFont(ofSize: 11)
  hint.textColor = .tertiaryLabelColor
  hint.maximumNumberOfLines = 2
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
