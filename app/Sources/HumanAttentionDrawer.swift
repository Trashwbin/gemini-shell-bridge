import AppKit
import Foundation

// MARK: - Human Attention Pending Model & Dynamic Island Expanded Drawer

struct HumanAttentionItem: Equatable {
  let convId: String
  let title: String
  let reasonKey: String     // L10n key e.g. "attention.reason.question" / "attention.reason.confirm"
  let detail: String        // short snippet for tooltip
  let detectedAt: Date
  let scrollHint: Double?

  var reasonLabel: String {
    L10n.t(reasonKey)
  }
}

private final class HumanAttentionRowView: NSView {
  private let item: HumanAttentionItem
  private let onSelect: (String) -> Void
  private let onDismiss: (String) -> Void
  private var trackingArea: NSTrackingArea?
  private var isHovered = false

  private let dotView = NSView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let badgeLabel = NSTextField(labelWithString: "")
  private let badgeBg = NSView()
  private let dismissBtn = NSButton()

  init(
    item: HumanAttentionItem,
    onSelect: @escaping (String) -> Void,
    onDismiss: @escaping (String) -> Void
  ) {
    self.item = item
    self.onSelect = onSelect
    self.onDismiss = onDismiss
    super.init(frame: .zero)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.cornerCurve = .continuous
    layer?.backgroundColor = NSColor.clear.cgColor
    translatesAutoresizingMaskIntoConstraints = false

    let tip = item.detail.isEmpty ? item.title : "\(item.title)\n\(item.detail)"
    toolTip = tip

    dotView.wantsLayer = true
    dotView.layer?.cornerRadius = 3
    dotView.layer?.backgroundColor = NSColor(red: 1.0, green: 0.72, blue: 0.25, alpha: 0.95).cgColor
    dotView.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.stringValue = item.title
    titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    titleLabel.textColor = NSColor.white.withAlphaComponent(0.94)
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.maximumNumberOfLines = 1
    titleLabel.usesSingleLineMode = true
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    badgeBg.wantsLayer = true
    badgeBg.layer?.cornerRadius = 6
    badgeBg.layer?.cornerCurve = .continuous
    badgeBg.layer?.backgroundColor = NSColor(red: 1.0, green: 0.70, blue: 0.24, alpha: 0.18).cgColor
    badgeBg.translatesAutoresizingMaskIntoConstraints = false

    badgeLabel.stringValue = item.reasonLabel
    badgeLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    badgeLabel.textColor = NSColor(red: 1.0, green: 0.82, blue: 0.48, alpha: 0.96)
    badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
    badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    badgeLabel.translatesAutoresizingMaskIntoConstraints = false
    badgeBg.addSubview(badgeLabel)

    dismissBtn.isBordered = false
    dismissBtn.bezelStyle = .regularSquare
    dismissBtn.title = ""
    if let sym = NSImage(systemSymbolName: "xmark", accessibilityDescription: L10n.t("attention.dismiss")) {
      let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
      dismissBtn.image = sym.withSymbolConfiguration(cfg)
    }
    dismissBtn.contentTintColor = NSColor.white.withAlphaComponent(0.45)
    dismissBtn.toolTip = L10n.t("attention.dismiss_tooltip")
    dismissBtn.target = self
    dismissBtn.action = #selector(handleDismiss)
    dismissBtn.translatesAutoresizingMaskIntoConstraints = false

    addSubview(dotView)
    addSubview(titleLabel)
    addSubview(badgeBg)
    addSubview(dismissBtn)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 34),

      dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
      dotView.widthAnchor.constraint(equalToConstant: 6),
      dotView.heightAnchor.constraint(equalToConstant: 6),

      titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
      titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeBg.leadingAnchor, constant: -8),

      badgeBg.trailingAnchor.constraint(equalTo: dismissBtn.leadingAnchor, constant: -6),
      badgeBg.centerYAnchor.constraint(equalTo: centerYAnchor),
      badgeBg.heightAnchor.constraint(equalToConstant: 19),

      badgeLabel.leadingAnchor.constraint(equalTo: badgeBg.leadingAnchor, constant: 6),
      badgeLabel.trailingAnchor.constraint(equalTo: badgeBg.trailingAnchor, constant: -6),
      badgeLabel.centerYAnchor.constraint(equalTo: badgeBg.centerYAnchor),

      dismissBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
      dismissBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
      dismissBtn.widthAnchor.constraint(equalToConstant: 20),
      dismissBtn.heightAnchor.constraint(equalToConstant: 20),
    ])
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let existing = trackingArea {
      removeTrackingArea(existing)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(bounds, cursor: .pointingHand)
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
    dismissBtn.contentTintColor = NSColor.white.withAlphaComponent(0.82)
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    layer?.backgroundColor = NSColor.clear.cgColor
    dismissBtn.contentTintColor = NSColor.white.withAlphaComponent(0.45)
  }

  override func mouseUp(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    guard bounds.contains(pt) else { return }
    if dismissBtn.frame.contains(pt) {
      return
    }
    onSelect(item.convId)
  }

  @objc private func handleDismiss() {
    onDismiss(item.convId)
  }
}

final class HumanAttentionDrawerView: NSView {
  private let stack = NSStackView()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    wantsLayer = true
    layer?.backgroundColor = NSColor(red: 0.055, green: 0.062, blue: 0.088, alpha: 0.96).cgColor
    layer?.cornerRadius = 14
    layer?.cornerCurve = .continuous
    layer?.borderWidth = 1.0
    layer?.borderColor = NSColor(red: 1.0, green: 0.72, blue: 0.25, alpha: 0.36).cgColor

    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 2
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)

    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
    ])
  }

  func configure(
    items: [HumanAttentionItem],
    onSelect: @escaping (String) -> Void,
    onDismiss: @escaping (String) -> Void
  ) {
    for v in stack.arrangedSubviews {
      stack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }
    let visible = Array(items.prefix(6))
    for item in visible {
      let row = HumanAttentionRowView(item: item, onSelect: onSelect, onDismiss: onDismiss)
      stack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
  }

  static func preferredHeight(for itemCount: Int) -> CGFloat {
    let n = max(1, min(6, itemCount))
    return 12.0 + CGFloat(n) * 34.0 + CGFloat(max(0, n - 1)) * 2.0
  }
}
