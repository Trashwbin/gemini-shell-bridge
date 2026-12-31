import AppKit
import Foundation

// MARK: - Unified Hooks Tab View (MCP Pre-register + Compaction/Wake)

final class HooksTabView: NSView {
  private enum SubView: Int {
    case preregister = 0
    case automation = 1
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

  // Recent activity card (single-column list; queue/limit actions appear only when non-zero)
  private var clearQueueBtn: NSButton!
  private var resetBreakersBtn: NSButton!
  private var logsStack: NSStackView!

  private var notificationTokens: [NSObjectProtocol] = []
  private var currentSubView: SubView = .preregister

  private static let maxTurnOptions = [3, 5, 8, 10, 15, 20]
  private static let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
  }()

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

  private static func makeDot() -> NSView {
    let dot = NSView()
    dot.wantsLayer = true
    dot.layer?.cornerRadius = 4
    dot.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      dot.widthAnchor.constraint(equalToConstant: 8),
      dot.heightAnchor.constraint(equalToConstant: 8),
    ])
    return dot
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

  private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
  }

  private func makeSectionCard(title: String, rows: [NSView]) -> NSView {
    let headerLbl = NSTextField(labelWithString: title)
    headerLbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    headerLbl.textColor = .secondaryLabelColor

    var arranged: [NSView] = [headerLbl]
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

    // Section 1: General (master switch + consecutive wake limit)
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

    // Section 4: Recent Activity (single-column clean list)
    let logsTitle = NSTextField(labelWithString: L10n.t("hooks.logs.title"))
    logsTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    clearQueueBtn = NSButton(title: "", target: self, action: #selector(onClearQueue))
    clearQueueBtn.bezelStyle = .rounded
    clearQueueBtn.controlSize = .small
    clearQueueBtn.isHidden = true

    resetBreakersBtn = NSButton(title: "", target: self, action: #selector(onResetBreakers))
    resetBreakersBtn.bezelStyle = .rounded
    resetBreakersBtn.controlSize = .small
    resetBreakersBtn.isHidden = true

    let openLogBtn = NSButton(title: L10n.t("hooks.logs.open_approver"), target: self, action: #selector(onOpenLogClicked))
    openLogBtn.bezelStyle = .rounded
    openLogBtn.controlSize = .small

    let logsHeader = NSStackView(views: [logsTitle, Self.makeFlexSpacer(), clearQueueBtn, resetBreakersBtn, openLogBtn])
    logsHeader.orientation = .horizontal
    logsHeader.alignment = .centerY
    logsHeader.spacing = 6
    logsHeader.translatesAutoresizingMaskIntoConstraints = false

    logsStack = NSStackView()
    logsStack.orientation = .vertical
    logsStack.alignment = .leading
    logsStack.spacing = 6
    logsStack.edgeInsets = NSEdgeInsets(top: 4, left: 2, bottom: 4, right: 2)
    logsStack.translatesAutoresizingMaskIntoConstraints = false

    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let clip = FlippedClipView()
    clip.drawsBackground = false
    scroll.contentView = clip
    scroll.documentView = logsStack
    NSLayoutConstraint.activate([
      logsStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      logsStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
      logsStack.topAnchor.constraint(equalTo: clip.topAnchor),
    ])

    let sep = Self.makeSeparator()
    let logsCardContent = NSView()
    logsCardContent.translatesAutoresizingMaskIntoConstraints = false
    logsCardContent.addSubview(logsHeader)
    logsCardContent.addSubview(sep)
    logsCardContent.addSubview(scroll)
    NSLayoutConstraint.activate([
      logsHeader.topAnchor.constraint(equalTo: logsCardContent.topAnchor),
      logsHeader.leadingAnchor.constraint(equalTo: logsCardContent.leadingAnchor),
      logsHeader.trailingAnchor.constraint(equalTo: logsCardContent.trailingAnchor),

      sep.topAnchor.constraint(equalTo: logsHeader.bottomAnchor, constant: 8),
      sep.leadingAnchor.constraint(equalTo: logsCardContent.leadingAnchor),
      sep.trailingAnchor.constraint(equalTo: logsCardContent.trailingAnchor),

      scroll.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 8),
      scroll.leadingAnchor.constraint(equalTo: logsCardContent.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: logsCardContent.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: logsCardContent.bottomAnchor),
    ])
    let logsCard = makeGlassCard(content: logsCardContent)
    logsCard.setContentHuggingPriority(.defaultLow, for: .vertical)
    logsCard.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

    container.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(generalCard)
    container.addSubview(reattachCard)
    container.addSubview(wakeCard)
    container.addSubview(logsCard)
    NSLayoutConstraint.activate([
      generalCard.topAnchor.constraint(equalTo: container.topAnchor),
      generalCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      generalCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

      reattachCard.topAnchor.constraint(equalTo: generalCard.bottomAnchor, constant: 8),
      reattachCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      reattachCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

      wakeCard.topAnchor.constraint(equalTo: reattachCard.bottomAnchor, constant: 8),
      wakeCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      wakeCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

      logsCard.topAnchor.constraint(equalTo: wakeCard.bottomAnchor, constant: 10),
      logsCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      logsCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      logsCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
      logsCard.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])

    let outerScroll = NSScrollView()
    outerScroll.hasVerticalScroller = true
    outerScroll.autohidesScrollers = true
    outerScroll.borderType = .noBorder
    outerScroll.drawsBackground = false
    outerScroll.translatesAutoresizingMaskIntoConstraints = false

    let outerClip = FlippedClipView()
    outerClip.drawsBackground = false
    outerScroll.contentView = outerClip
    outerScroll.documentView = container
    NSLayoutConstraint.activate([
      container.topAnchor.constraint(equalTo: outerClip.topAnchor),
      container.leadingAnchor.constraint(equalTo: outerClip.leadingAnchor),
      container.trailingAnchor.constraint(equalTo: outerClip.trailingAnchor),
      container.heightAnchor.constraint(greaterThanOrEqualTo: outerClip.heightAnchor),
    ])
    return outerScroll
  }

  private func observeNotifications() {
    let nc = NotificationCenter.default
    let t1 = nc.addObserver(forName: HookEventBus.stateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.reloadAutomationAndLogs()
    }
    let t2 = nc.addObserver(forName: HooksConfigStore.configDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.reloadAutomationAndLogs()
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
    reloadAutomationAndLogs()
  }

  private func reloadAutomationAndLogs() {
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

    rebuildLogsList(snap.recentLogs)
  }

  private static func localizedKind(_ kind: String) -> String {
    if kind == CompactionReattachHook.kind {
      return L10n.t("hooks.kind.reattach")
    }
    if kind == "wake" {
      return L10n.t("hooks.kind.wake")
    }
    return kind
  }

  private static func localizedOutcome(status: String, reason: String) -> (text: String, color: NSColor) {
    switch status {
    case "sent":
      return (L10n.t("hooks.status.sent"), .systemGreen)
    case "queued":
      return (L10n.t("hooks.status.queued"), .controlAccentColor)
    case "manual":
      return (L10n.t("hooks.status.manual"), .systemOrange)
    default:
      if reason == "hook_disabled_by_user" || reason == "paused_by_user" {
        return (L10n.t("hooks.status.disabled"), .tertiaryLabelColor)
      }
      if reason == "circuit_breaker_tripped" {
        return (L10n.t("hooks.status.tripped"), .systemOrange)
      }
      if reason == "expired" || reason.hasPrefix("expired(") || reason == "stale_event" {
        return (L10n.t("hooks.status.expired"), .secondaryLabelColor)
      }
      if reason == "cancelled_by_user" {
        return (L10n.t("hooks.status.cancelled"), .secondaryLabelColor)
      }
      return (L10n.t("hooks.status.failed"), .systemRed)
    }
  }

  private func rebuildLogsList(_ logs: [HookAuditEntry]) {
    for v in logsStack.arrangedSubviews {
      logsStack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }

    if logs.isEmpty {
      let empty = NSTextField(labelWithString: L10n.t("hooks.logs.empty"))
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      logsStack.addArrangedSubview(empty)
      return
    }

    for entry in logs {
      let outcome = Self.localizedOutcome(status: entry.status, reason: entry.reason)
      let dot = Self.makeDot()
      dot.layer?.backgroundColor = outcome.color.cgColor

      let summaryLbl = NSTextField(
        labelWithString: "\(Self.localizedKind(entry.kind)) · \(outcome.text)"
      )
      summaryLbl.font = NSFont.systemFont(ofSize: 12, weight: .regular)
      summaryLbl.textColor = .labelColor
      summaryLbl.lineBreakMode = .byTruncatingTail
      summaryLbl.toolTip = "\(entry.convId) · \(entry.kind) · \(entry.status) (\(entry.reason))"
      summaryLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

      let timeStr = Self.timeFormatter.string(from: Date(timeIntervalSince1970: entry.ts))
      let timeLbl = NSTextField(labelWithString: timeStr)
      timeLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      timeLbl.textColor = .tertiaryLabelColor
      timeLbl.setContentHuggingPriority(.required, for: .horizontal)

      let row = NSStackView(views: [dot, summaryLbl, Self.makeFlexSpacer(), timeLbl])
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 8
      row.translatesAutoresizingMaskIntoConstraints = false
      logsStack.addArrangedSubview(row)
      let widthConstraint = row.widthAnchor.constraint(equalTo: logsStack.widthAnchor, constant: -4)
      widthConstraint.priority = .defaultHigh
      widthConstraint.isActive = true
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
}
