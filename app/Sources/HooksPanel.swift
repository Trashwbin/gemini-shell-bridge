import AppKit
import Foundation

// MARK: - Unified Hooks Tab View (MCP Pre-register + Compaction/Wake)

final class HooksTabView: NSView {
  private enum SubView: Int {
    case preregister = 0
    case automation = 1
  }

  private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
  }

  private let preregisterStore: McpPreregisterStore
  private let hooksStore: HooksConfigStore
  private let onBanner: (PanelBannerMessage) -> Void
  private let onOpenApproverLog: () -> Void

  private var subSegment: NSSegmentedControl!
  private var preregisterView: McpPreregisterTabView!
  private var automationView: NSView!

  // Automation controls
  private var masterSwitch: NSSwitch!
  private var reattachSwitch: NSSwitch!
  private var wakeSwitch: NSSwitch!
  private var wakeMidTurnSwitch: NSSwitch!
  private var maxTurnsPopup: NSPopUpButton!

  // Emergency actions (appear only when non-zero) & Saved Info helper
  private var clearQueueBtn: NSButton!
  private var resetBreakersBtn: NSButton!
  private var savedInfoPreviewBox: NSView?
  private var savedInfoPreviewLabel: NSTextField!

  private var notificationTokens: [NSObjectProtocol] = []
  private var currentSubView: SubView = .preregister

  private static let maxTurnOptions = [3, 5, 8, 10, 15, 20]
  private static let savedInfoURLString = "https://gemini.google.com/saved-info"

  init(
    preregisterStore: McpPreregisterStore = .shared,
    hooksStore: HooksConfigStore = .shared,
    geminiStateProvider: @escaping () -> GeminiAppState,
    onBanner: @escaping (PanelBannerMessage) -> Void,
    onPreregisterChange: @escaping () -> Void,
    onRequestBringToFront: @escaping () -> Void,
    onOpenApproverLog: @escaping () -> Void
  ) {
    self.preregisterStore = preregisterStore
    self.hooksStore = hooksStore
    self.onBanner = onBanner
    self.onOpenApproverLog = onOpenApproverLog
    super.init(frame: .zero)

    self.preregisterView = McpPreregisterTabView(
      store: preregisterStore,
      geminiStateProvider: geminiStateProvider,
      onBanner: onBanner,
      onChange: onPreregisterChange,
      onRequestBringToFront: onRequestBringToFront
    )
    buildUI()
    observeNotifications()
    selectSubView(.preregister)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  deinit {
    let nc = NotificationCenter.default
    for token in notificationTokens {
      nc.removeObserver(token)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateSavedInfoPreviewAppearance()
  }

  private func updateSavedInfoPreviewAppearance() {
    guard let box = savedInfoPreviewBox else { return }
    effectiveAppearance.performAsCurrentDrawingAppearance {
      box.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
      box.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
    }
  }

  private static func makeSeparator() -> NSBox {
    let sep = NSBox()
    sep.boxType = .separator
    sep.translatesAutoresizingMaskIntoConstraints = false
    return sep
  }

  private static func makeFlexSpacer() -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.heightAnchor.constraint(equalToConstant: 1).isActive = true
    v.setContentHuggingPriority(.defaultLow, for: .horizontal)
    v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return v
  }

  private func makeSwitchRow(title: String, subtitle: String, action: Selector) -> (NSStackView, NSSwitch) {
    let titleLbl = NSTextField(labelWithString: title)
    titleLbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)

    let subLbl = NSTextField(wrappingLabelWithString: subtitle)
    subLbl.font = NSFont.systemFont(ofSize: 11)
    subLbl.textColor = .secondaryLabelColor
    subLbl.maximumNumberOfLines = 2
    subLbl.lineBreakMode = .byWordWrapping
    subLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let textStack = NSStackView(views: [titleLbl, subLbl])
    textStack.orientation = .vertical
    textStack.alignment = .leading
    textStack.spacing = 2

    let sw = NSSwitch()
    sw.controlSize = .small
    sw.target = self
    sw.action = action

    let row = NSStackView(views: [textStack, Self.makeFlexSpacer(), sw])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    return (row, sw)
  }

  private func buildUI() {
    subSegment = NSSegmentedControl(
      labels: [
        L10n.t("hooks.seg.preregister"),
        L10n.t("hooks.seg.automation"),
      ],
      trackingMode: .selectOne,
      target: self,
      action: #selector(onSubSegmentChanged(_:))
    )
    subSegment.controlSize = .regular
    subSegment.segmentDistribution = .fillEqually
    subSegment.selectedSegment = 0
    subSegment.translatesAutoresizingMaskIntoConstraints = false

    let contentHost = NSView()
    contentHost.translatesAutoresizingMaskIntoConstraints = false

    automationView = buildAutomationView()

    for sub in [preregisterView!, automationView!] {
      sub.translatesAutoresizingMaskIntoConstraints = false
      contentHost.addSubview(sub)
      NSLayoutConstraint.activate([
        sub.topAnchor.constraint(equalTo: contentHost.topAnchor),
        sub.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
        sub.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        sub.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
      ])
    }

    addSubview(subSegment)
    addSubview(contentHost)
    NSLayoutConstraint.activate([
      subSegment.topAnchor.constraint(equalTo: topAnchor),
      subSegment.leadingAnchor.constraint(equalTo: leadingAnchor),
      subSegment.trailingAnchor.constraint(equalTo: trailingAnchor),

      contentHost.topAnchor.constraint(equalTo: subSegment.bottomAnchor, constant: 10),
      contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
      contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
      contentHost.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  private func makeSectionCard(title: String, headerTrailing: [NSView] = [], rows: [NSView]) -> NSView {
    let headerLbl = NSTextField(labelWithString: title)
    headerLbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    headerLbl.textColor = .secondaryLabelColor

    let headerRow: NSView
    if headerTrailing.isEmpty {
      headerRow = headerLbl
    } else {
      headerLbl.lineBreakMode = .byTruncatingTail
      headerLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      for v in headerTrailing {
        v.setContentCompressionResistancePriority(.required, for: .horizontal)
      }
      let row = NSStackView(views: [headerLbl, Self.makeFlexSpacer()] + headerTrailing)
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 6
      row.translatesAutoresizingMaskIntoConstraints = false
      headerRow = row
    }

    var arranged: [NSView] = [headerRow]
    for (idx, row) in rows.enumerated() {
      if idx > 0 {
        arranged.append(Self.makeSeparator())
      }
      arranged.append(row)
    }
    let stack = NSStackView(views: arranged)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    for v in stack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    let card = makeGlassCard(content: stack)
    card.setContentHuggingPriority(.required, for: .vertical)
    card.setContentCompressionResistancePriority(.required, for: .vertical)
    return card
  }

  private func buildAutomationView() -> NSView {
    let container = NSView()

    // Section 1: General (master switch + consecutive wake limit + on-demand queue/limit actions)
    clearQueueBtn = NSButton(title: "", target: self, action: #selector(onClearQueue))
    clearQueueBtn.bezelStyle = .rounded
    clearQueueBtn.controlSize = .mini
    clearQueueBtn.isHidden = true

    resetBreakersBtn = NSButton(title: "", target: self, action: #selector(onResetBreakers))
    resetBreakersBtn.bezelStyle = .rounded
    resetBreakersBtn.controlSize = .mini
    resetBreakersBtn.isHidden = true

    let openLogBtn = NSButton(title: L10n.t("hooks.logs.open_approver"), target: self, action: #selector(onOpenLogClicked))
    openLogBtn.bezelStyle = .rounded
    openLogBtn.controlSize = .mini

    let (masterRow, mSw) = makeSwitchRow(
      title: L10n.t("hooks.master_enable"),
      subtitle: L10n.t("hooks.master_enable.subtitle"),
      action: #selector(onToggleMaster)
    )
    masterSwitch = mSw

    let maxTitle = NSTextField(labelWithString: L10n.t("hooks.max_auto_turns"))
    maxTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    let maxSub = NSTextField(wrappingLabelWithString: L10n.t("hooks.max_auto_turns.subtitle"))
    maxSub.font = NSFont.systemFont(ofSize: 11)
    maxSub.textColor = .secondaryLabelColor
    maxSub.maximumNumberOfLines = 2
    maxSub.lineBreakMode = .byWordWrapping
    maxSub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let maxTextStack = NSStackView(views: [maxTitle, maxSub])
    maxTextStack.orientation = .vertical
    maxTextStack.alignment = .leading
    maxTextStack.spacing = 2

    maxTurnsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    maxTurnsPopup.controlSize = .small
    for val in Self.maxTurnOptions {
      maxTurnsPopup.addItem(withTitle: L10n.f("hooks.turns_count", val))
      maxTurnsPopup.lastItem?.tag = val
    }
    maxTurnsPopup.target = self
    maxTurnsPopup.action = #selector(onMaxTurnsChanged)

    let maxRow = NSStackView(views: [maxTextStack, Self.makeFlexSpacer(), maxTurnsPopup])
    maxRow.orientation = .horizontal
    maxRow.alignment = .centerY
    maxRow.spacing = 10

    let generalCard = makeSectionCard(
      title: L10n.t("hooks.section.general"),
      headerTrailing: [clearQueueBtn, resetBreakersBtn, openLogBtn],
      rows: [masterRow, maxRow]
    )

    // Section 2: Compaction Re-attach
    let (reattachRow, rSw) = makeSwitchRow(
      title: L10n.t("hooks.reattach_enable"),
      subtitle: L10n.t("hooks.reattach_enable.subtitle"),
      action: #selector(onToggleReattach)
    )
    reattachSwitch = rSw

    let reattachCard = makeSectionCard(
      title: L10n.t("hooks.section.reattach"),
      rows: [reattachRow]
    )

    // Section 3: Background Wake
    let (wakeRow, wSw) = makeSwitchRow(
      title: L10n.t("hooks.wake_enable"),
      subtitle: L10n.t("hooks.wake_enable.subtitle"),
      action: #selector(onToggleWake)
    )
    wakeSwitch = wSw

    let (wakeMidTurnRow, wmSw) = makeSwitchRow(
      title: L10n.t("hooks.wake_mid_turn"),
      subtitle: L10n.t("hooks.wake_mid_turn.subtitle"),
      action: #selector(onToggleWakeMidTurn)
    )
    wakeMidTurnSwitch = wmSw

    let wakeCard = makeSectionCard(
      title: L10n.t("hooks.section.wake"),
      rows: [wakeRow, wakeMidTurnRow]
    )

    // Section 4: Gemini Saved Info helper (copy instruction & open browser)
    let savedInfoSub = NSTextField(wrappingLabelWithString: L10n.t("hooks.saved_info.subtitle"))
    savedInfoSub.font = NSFont.systemFont(ofSize: 11)
    savedInfoSub.textColor = .secondaryLabelColor
    savedInfoSub.maximumNumberOfLines = 3
    savedInfoSub.lineBreakMode = .byWordWrapping
    savedInfoSub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let previewBox = NSView()
    previewBox.wantsLayer = true
    previewBox.layer?.cornerRadius = 6
    previewBox.layer?.borderWidth = 0.5
    previewBox.translatesAutoresizingMaskIntoConstraints = false
    savedInfoPreviewBox = previewBox
    updateSavedInfoPreviewAppearance()

    savedInfoPreviewLabel = NSTextField(wrappingLabelWithString: L10n.t("hooks.saved_info.text"))
    savedInfoPreviewLabel.font = NSFont.systemFont(ofSize: 12)
    savedInfoPreviewLabel.textColor = .labelColor
    savedInfoPreviewLabel.isSelectable = true
    savedInfoPreviewLabel.maximumNumberOfLines = 0
    savedInfoPreviewLabel.lineBreakMode = .byWordWrapping
    savedInfoPreviewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    savedInfoPreviewLabel.translatesAutoresizingMaskIntoConstraints = false
    previewBox.addSubview(savedInfoPreviewLabel)
    NSLayoutConstraint.activate([
      savedInfoPreviewLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 8),
      savedInfoPreviewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 10),
      savedInfoPreviewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -10),
      savedInfoPreviewLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -8),
    ])

    let addSavedInfoBtn = NSButton(
      title: L10n.t("hooks.saved_info.action"),
      target: self,
      action: #selector(onCopyAndOpenSavedInfo)
    )
    addSavedInfoBtn.bezelStyle = .rounded
    addSavedInfoBtn.controlSize = .small

    let actionRow = NSStackView(views: [Self.makeFlexSpacer(), addSavedInfoBtn])
    actionRow.orientation = .horizontal
    actionRow.alignment = .centerY
    actionRow.translatesAutoresizingMaskIntoConstraints = false

    let savedInfoStack = NSStackView(views: [savedInfoSub, previewBox, actionRow])
    savedInfoStack.orientation = .vertical
    savedInfoStack.alignment = .leading
    savedInfoStack.spacing = 8
    for v in savedInfoStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: savedInfoStack.widthAnchor).isActive = true
    }

    let savedInfoCard = makeSectionCard(
      title: L10n.t("hooks.section.saved_info"),
      rows: [savedInfoStack]
    )

    container.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(generalCard)
    container.addSubview(savedInfoCard)
    container.addSubview(reattachCard)
    container.addSubview(wakeCard)
    NSLayoutConstraint.activate([
      generalCard.topAnchor.constraint(equalTo: container.topAnchor),
      generalCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      generalCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

      savedInfoCard.topAnchor.constraint(equalTo: generalCard.bottomAnchor, constant: 8),
      savedInfoCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      savedInfoCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

      reattachCard.topAnchor.constraint(equalTo: savedInfoCard.bottomAnchor, constant: 8),
      reattachCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      reattachCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

      wakeCard.topAnchor.constraint(equalTo: reattachCard.bottomAnchor, constant: 8),
      wakeCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      wakeCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      wakeCard.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])

    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let clip = FlippedClipView()
    clip.drawsBackground = false
    scroll.contentView = clip
    scroll.documentView = container

    NSLayoutConstraint.activate([
      container.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      container.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
      container.topAnchor.constraint(equalTo: clip.topAnchor),
    ])
    return scroll
  }

  private func observeNotifications() {
    let nc = NotificationCenter.default
    let t1 = nc.addObserver(forName: HookEventBus.stateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.reloadAutomation()
    }
    let t2 = nc.addObserver(forName: HooksConfigStore.configDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.reloadAutomation()
    }
    notificationTokens = [t1, t2]
  }

  private func selectSubView(_ sub: SubView) {
    currentSubView = sub
    subSegment.selectedSegment = sub.rawValue
    preregisterView.isHidden = (sub != .preregister)
    automationView.isHidden = (sub != .automation)
    reloadUI()
  }

  func reloadUI() {
    preregisterView.reloadUI()
    reloadAutomation()
  }

  private func reloadAutomation() {
    let cfg = hooksStore.snapshot()
    masterSwitch.state = cfg.hooksEnabled ? .on : .off
    reattachSwitch.state = cfg.reattachEnabled ? .on : .off
    reattachSwitch.isEnabled = cfg.hooksEnabled
    wakeSwitch.state = cfg.wakeEnabled ? .on : .off
    wakeSwitch.isEnabled = cfg.hooksEnabled
    wakeMidTurnSwitch.state = cfg.wakeAllowMidTurn ? .on : .off
    wakeMidTurnSwitch.isEnabled = cfg.hooksEnabled && cfg.wakeEnabled

    let curMax = cfg.maxConsecutiveAutoTurns
    if !maxTurnsPopup.itemArray.contains(where: { $0.tag == curMax }) {
      let options = Array(Set(Self.maxTurnOptions + [curMax])).sorted()
      maxTurnsPopup.removeAllItems()
      for val in options {
        maxTurnsPopup.addItem(withTitle: L10n.f("hooks.turns_count", val))
        maxTurnsPopup.lastItem?.tag = val
      }
    }
    maxTurnsPopup.selectItem(withTag: curMax)
    maxTurnsPopup.isEnabled = cfg.hooksEnabled

    let snap = HookEventBus.shared.runtimeSnapshot()
    if snap.pendingDeferredCount > 0 {
      clearQueueBtn.title = L10n.f("hooks.action.clear_queue", snap.pendingDeferredCount)
      clearQueueBtn.isHidden = false
    } else {
      clearQueueBtn.isHidden = true
    }

    if !snap.trippedConversations.isEmpty {
      resetBreakersBtn.title = L10n.f("hooks.action.reset_breakers", snap.trippedConversations.count)
      resetBreakersBtn.isHidden = false
    } else {
      resetBreakersBtn.isHidden = true
    }
  }

  // MARK: - Actions

  @objc private func onSubSegmentChanged(_ sender: NSSegmentedControl) {
    guard let sub = SubView(rawValue: sender.selectedSegment) else { return }
    selectSubView(sub)
  }

  @objc private func onToggleMaster() {
    hooksStore.setHooksEnabled(masterSwitch.state == .on)
  }

  @objc private func onToggleReattach() {
    hooksStore.setReattachEnabled(reattachSwitch.state == .on)
  }

  @objc private func onToggleWake() {
    hooksStore.setWakeEnabled(wakeSwitch.state == .on)
  }

  @objc private func onToggleWakeMidTurn() {
    hooksStore.setWakeAllowMidTurn(wakeMidTurnSwitch.state == .on)
  }

  @objc private func onMaxTurnsChanged() {
    guard let val = maxTurnsPopup.selectedItem?.tag, val > 0 else { return }
    hooksStore.setMaxConsecutiveAutoTurns(val)
  }

  @objc private func onClearQueue() {
    let cleared = HookEventBus.shared.clearPendingQueue()
    onBanner(PanelBannerMessage(
      level: .info,
      text: L10n.f("hooks.banner.cleared_queue", cleared),
      autoDismissSeconds: 3.5
    ))
  }

  @objc private func onResetBreakers() {
    let count = HookEventBus.shared.resetAllCircuitBreakers()
    onBanner(PanelBannerMessage(
      level: .success,
      text: L10n.f("hooks.banner.reset_breakers", count),
      autoDismissSeconds: 3.5
    ))
  }

  @objc private func onOpenLogClicked() {
    onOpenApproverLog()
  }

  @objc private func onCopyAndOpenSavedInfo() {
    let text = L10n.t("hooks.saved_info.text")
    let pb = NSPasteboard.general
    pb.clearContents()
    let copied = pb.setString(text, forType: .string)
    guard copied else {
      onBanner(PanelBannerMessage(
        level: .error,
        text: L10n.t("hooks.banner.saved_info_copy_failed"),
        autoDismissSeconds: 5.0
      ))
      return
    }
    let opened = URL(string: Self.savedInfoURLString).map { NSWorkspace.shared.open($0) } ?? false
    if opened {
      onBanner(PanelBannerMessage(
        level: .success,
        text: L10n.t("hooks.banner.saved_info_copied"),
        autoDismissSeconds: 4.5
      ))
    } else {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: L10n.t("hooks.banner.saved_info_open_failed"),
        autoDismissSeconds: 5.5
      ))
    }
  }
}
