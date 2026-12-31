import AppKit
import Foundation

// MARK: - Unified Hooks Tab View (MCP Pre-register + Compaction/Wake Automation + Activity Log)

final class HooksTabView: NSView {
  private enum SubView: Int {
    case preregister = 0
    case automation = 1
    case logs = 2
  }

  private let preregisterStore: McpPreregisterStore
  private let hooksStore: HooksConfigStore
  private let onBanner: (PanelBannerMessage) -> Void
  private let onOpenApproverLog: () -> Void

  private var subSegment: NSSegmentedControl!
  private var preregisterView: McpPreregisterTabView!
  private var automationView: NSView!
  private var logsView: NSView!

  // Automation sub-view controls
  private var masterSwitch: NSSwitch!
  private var reattachSwitch: NSSwitch!
  private var wakeSwitch: NSSwitch!
  private var maxTurnsPopup: NSPopUpButton!
  private let runtimeDot = HooksTabView.makeDot()
  private let runtimeSummaryLabel = NSTextField(wrappingLabelWithString: "")
  private let trippedDetailLabel = NSTextField(wrappingLabelWithString: "")
  private var pauseToggleBtn: NSButton!
  private var clearQueueBtn: NSButton!
  private var resetBreakersBtn: NSButton!

  // Logs sub-view controls
  private var logsStack: NSStackView!
  private let logsCountLabel = NSTextField(labelWithString: "")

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
        L10n.t("hooks.seg.logs"),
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
    logsView = buildLogsView()

    for sub in [preregisterView!, automationView!, logsView!] {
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

  private func buildAutomationView() -> NSView {
    let container = NSView()

    let (masterRow, mSw) = makeSwitchRow(
      title: L10n.t("hooks.master_enable"),
      subtitle: L10n.t("hooks.master_enable.subtitle"),
      action: #selector(onToggleMaster)
    )
    masterSwitch = mSw

    let (reattachRow, rSw) = makeSwitchRow(
      title: L10n.t("hooks.reattach_enable"),
      subtitle: L10n.t("hooks.reattach_enable.subtitle"),
      action: #selector(onToggleReattach)
    )
    reattachSwitch = rSw

    let (wakeRow, wSw) = makeSwitchRow(
      title: L10n.t("hooks.wake_enable"),
      subtitle: L10n.t("hooks.wake_enable.subtitle"),
      action: #selector(onToggleWake)
    )
    wakeSwitch = wSw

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

    let policyStack = NSStackView(views: [
      masterRow,
      Self.makeSeparator(),
      reattachRow,
      Self.makeSeparator(),
      wakeRow,
      Self.makeSeparator(),
      maxRow,
    ])
    policyStack.orientation = .vertical
    policyStack.alignment = .leading
    policyStack.spacing = 10
    for v in policyStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: policyStack.widthAnchor).isActive = true
    }
    let policyCard = makeGlassCard(content: policyStack)

    // Runtime & Kill Switch card
    let rtTitle = NSTextField(labelWithString: L10n.t("hooks.runtime.title"))
    rtTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    runtimeSummaryLabel.font = NSFont.systemFont(ofSize: 12)
    runtimeSummaryLabel.textColor = .secondaryLabelColor
    runtimeSummaryLabel.maximumNumberOfLines = 2
    runtimeSummaryLabel.lineBreakMode = .byWordWrapping
    runtimeSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let rtStatusRow = NSStackView(views: [runtimeDot, runtimeSummaryLabel])
    rtStatusRow.orientation = .horizontal
    rtStatusRow.alignment = .centerY
    rtStatusRow.spacing = 8

    trippedDetailLabel.font = NSFont.systemFont(ofSize: 11)
    trippedDetailLabel.textColor = .systemOrange
    trippedDetailLabel.maximumNumberOfLines = 3
    trippedDetailLabel.lineBreakMode = .byWordWrapping
    trippedDetailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    trippedDetailLabel.isHidden = true

    pauseToggleBtn = NSButton(title: L10n.t("hooks.action.pause"), target: self, action: #selector(onTogglePause))
    pauseToggleBtn.bezelStyle = .rounded
    pauseToggleBtn.controlSize = .small

    clearQueueBtn = NSButton(title: L10n.t("hooks.action.clear_queue"), target: self, action: #selector(onClearQueue))
    clearQueueBtn.bezelStyle = .rounded
    clearQueueBtn.controlSize = .small

    resetBreakersBtn = NSButton(title: L10n.t("hooks.action.reset_breakers"), target: self, action: #selector(onResetBreakers))
    resetBreakersBtn.bezelStyle = .rounded
    resetBreakersBtn.controlSize = .small

    let btnRow = NSStackView(views: [pauseToggleBtn, clearQueueBtn, resetBreakersBtn, Self.makeFlexSpacer()])
    btnRow.orientation = .horizontal
    btnRow.alignment = .centerY
    btnRow.spacing = 8

    let rtStack = NSStackView(views: [rtTitle, rtStatusRow, trippedDetailLabel, Self.makeSeparator(), btnRow])
    rtStack.orientation = .vertical
    rtStack.alignment = .leading
    rtStack.spacing = 8
    for v in rtStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: rtStack.widthAnchor).isActive = true
    }
    let rtCard = makeGlassCard(content: rtStack)

    let vSpacer = NSView()
    vSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
    vSpacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    policyCard.setContentHuggingPriority(.required, for: .vertical)
    rtCard.setContentHuggingPriority(.required, for: .vertical)

    let mainStack = NSStackView(views: [policyCard, rtCard, vSpacer])
    mainStack.orientation = .vertical
    mainStack.alignment = .leading
    mainStack.spacing = 12
    mainStack.translatesAutoresizingMaskIntoConstraints = false

    container.addSubview(mainStack)
    NSLayoutConstraint.activate([
      mainStack.topAnchor.constraint(equalTo: container.topAnchor),
      mainStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      mainStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      mainStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      policyCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      rtCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
    ])
    return container
  }

  private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
  }

  private func buildLogsView() -> NSView {
    let container = NSView()

    let titleLbl = NSTextField(labelWithString: L10n.t("hooks.logs.title"))
    titleLbl.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    logsCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    logsCountLabel.textColor = .secondaryLabelColor

    let openLogBtn = NSButton(title: L10n.t("hooks.logs.open_approver"), target: self, action: #selector(onOpenLogClicked))
    openLogBtn.bezelStyle = .rounded
    openLogBtn.controlSize = .small

    let hdrRow = NSStackView(views: [titleLbl, logsCountLabel, Self.makeFlexSpacer(), openLogBtn])
    hdrRow.orientation = .horizontal
    hdrRow.alignment = .centerY
    hdrRow.spacing = 8
    hdrRow.translatesAutoresizingMaskIntoConstraints = false

    logsStack = NSStackView()
    logsStack.orientation = .vertical
    logsStack.alignment = .leading
    logsStack.spacing = 6
    logsStack.edgeInsets = NSEdgeInsets(top: 6, left: 2, bottom: 6, right: 2)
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
    let cardContent = NSView()
    cardContent.translatesAutoresizingMaskIntoConstraints = false
    cardContent.addSubview(hdrRow)
    cardContent.addSubview(sep)
    cardContent.addSubview(scroll)
    NSLayoutConstraint.activate([
      hdrRow.topAnchor.constraint(equalTo: cardContent.topAnchor),
      hdrRow.leadingAnchor.constraint(equalTo: cardContent.leadingAnchor),
      hdrRow.trailingAnchor.constraint(equalTo: cardContent.trailingAnchor),

      sep.topAnchor.constraint(equalTo: hdrRow.bottomAnchor, constant: 8),
      sep.leadingAnchor.constraint(equalTo: cardContent.leadingAnchor),
      sep.trailingAnchor.constraint(equalTo: cardContent.trailingAnchor),

      scroll.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 8),
      scroll.leadingAnchor.constraint(equalTo: cardContent.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: cardContent.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: cardContent.bottomAnchor),
    ])

    let card = makeGlassCard(content: cardContent)
    container.addSubview(card)
    NSLayoutConstraint.activate([
      card.topAnchor.constraint(equalTo: container.topAnchor),
      card.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      card.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      card.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    return container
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
    logsView.isHidden = (sub != .logs)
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

    if let idx = Self.maxTurnOptions.firstIndex(of: cfg.maxConsecutiveAutoTurns) {
      maxTurnsPopup.selectItem(at: idx)
    } else {
      maxTurnsPopup.selectItem(withTag: HooksConfig.defaultMaxConsecutiveAutoTurns)
    }
    maxTurnsPopup.isEnabled = cfg.hooksEnabled

    let snap = HookEventBus.shared.runtimeSnapshot()
    if !cfg.hooksEnabled {
      runtimeDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
      runtimeSummaryLabel.stringValue = L10n.t("hooks.runtime.disabled")
    } else if snap.isPaused {
      runtimeDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      runtimeSummaryLabel.stringValue = L10n.f("hooks.runtime.paused", snap.pendingDeferredCount)
    } else if !snap.trippedConversations.isEmpty {
      runtimeDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      runtimeSummaryLabel.stringValue = L10n.f(
        "hooks.runtime.summary_tripped",
        snap.pendingDeferredCount,
        snap.trippedConversations.count
      )
    } else if snap.pendingDeferredCount > 0 {
      runtimeDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
      runtimeSummaryLabel.stringValue = L10n.f("hooks.runtime.pending", snap.pendingDeferredCount)
    } else {
      runtimeDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
      runtimeSummaryLabel.stringValue = L10n.t("hooks.runtime.idle")
    }

    if snap.trippedConversations.isEmpty {
      trippedDetailLabel.isHidden = true
      trippedDetailLabel.stringValue = ""
    } else {
      let summary = snap.trippedConversations.prefix(3).map { item -> String in
        let shortId = Self.shortConvId(item.convId)
        if item.cooldownRemainingSeconds > 0 {
          return "\(shortId) (\(item.consecutiveAutoDispatches)/\(item.maxAllowed), \(item.cooldownRemainingSeconds)s)"
        }
        return "\(shortId) (\(item.consecutiveAutoDispatches)/\(item.maxAllowed))"
      }.joined(separator: " · ")
      trippedDetailLabel.stringValue = L10n.f("hooks.runtime.tripped_detail", summary)
      trippedDetailLabel.isHidden = false
    }

    pauseToggleBtn.title = snap.isPaused ? L10n.t("hooks.action.resume") : L10n.t("hooks.action.pause")
    clearQueueBtn.isEnabled = snap.pendingDeferredCount > 0
    resetBreakersBtn.isEnabled = !snap.trippedConversations.isEmpty

    rebuildLogsList(snap.recentLogs)
  }

  private static func shortConvId(_ convId: String) -> String {
    let stripped = convId.replacingOccurrences(of: "sidebar.conversation.", with: "")
    if stripped.count <= 12 { return stripped }
    return String(stripped.prefix(12)) + "…"
  }

  private func rebuildLogsList(_ logs: [HookAuditEntry]) {
    for v in logsStack.arrangedSubviews {
      logsStack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }
    logsCountLabel.stringValue = logs.isEmpty ? "" : "(\(logs.count))"

    if logs.isEmpty {
      let empty = NSTextField(labelWithString: L10n.t("hooks.logs.empty"))
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      logsStack.addArrangedSubview(empty)
      return
    }

    for entry in logs {
      let dot = Self.makeDot()
      switch entry.status {
      case "sent":
        dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
      case "queued":
        dot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
      case "manual":
        dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      default:
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
      }

      let timeStr = Self.timeFormatter.string(from: Date(timeIntervalSince1970: entry.ts))
      let timeLbl = NSTextField(labelWithString: timeStr)
      timeLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      timeLbl.textColor = .tertiaryLabelColor
      timeLbl.setContentHuggingPriority(.required, for: .horizontal)

      let kindText = (entry.kind == CompactionReattachHook.kind) ? "reattach" : entry.kind
      let metaLbl = NSTextField(labelWithString: "\(kindText) · \(Self.shortConvId(entry.convId))")
      metaLbl.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
      metaLbl.textColor = .labelColor
      metaLbl.setContentHuggingPriority(.required, for: .horizontal)

      let detailLbl = NSTextField(labelWithString: "\(entry.status) (\(entry.reason))")
      detailLbl.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
      detailLbl.textColor = (entry.status == "failed") ? .systemRed : .secondaryLabelColor
      detailLbl.lineBreakMode = .byTruncatingTail
      detailLbl.toolTip = "\(entry.convId) · \(entry.kind) · \(entry.status): \(entry.reason)"
      detailLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

      let row = NSStackView(views: [dot, timeLbl, metaLbl, detailLbl, Self.makeFlexSpacer()])
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 6
      row.translatesAutoresizingMaskIntoConstraints = false
      logsStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: logsStack.widthAnchor, constant: -4).isActive = true
    }
  }

  // MARK: - Actions

  @objc private func onSubSegmentChanged(_ sender: NSSegmentedControl) {
    guard let sub = SubView(rawValue: sender.selectedSegment) else { return }
    selectSubView(sub)
  }

  @objc private func onToggleMaster() {
    hooksStore.setHooksEnabled(masterSwitch.state == .on)
    reloadAutomationAndLogs()
  }

  @objc private func onToggleReattach() {
    hooksStore.setReattachEnabled(reattachSwitch.state == .on)
    reloadAutomationAndLogs()
  }

  @objc private func onToggleWake() {
    hooksStore.setWakeEnabled(wakeSwitch.state == .on)
    reloadAutomationAndLogs()
  }

  @objc private func onMaxTurnsChanged() {
    guard let val = maxTurnsPopup.selectedItem?.tag, val > 0 else { return }
    hooksStore.setMaxConsecutiveAutoTurns(val)
    reloadAutomationAndLogs()
  }

  @objc private func onTogglePause() {
    let nextPaused = !HookEventBus.shared.runtimeSnapshot().isPaused
    HookEventBus.shared.setPaused(nextPaused)
    onBanner(PanelBannerMessage(
      level: nextPaused ? .warning : .success,
      text: nextPaused ? L10n.t("hooks.banner.paused") : L10n.t("hooks.banner.resumed"),
      autoDismissSeconds: 3.0
    ))
    reloadAutomationAndLogs()
  }

  @objc private func onClearQueue() {
    let cleared = HookEventBus.shared.clearPendingQueue()
    onBanner(PanelBannerMessage(
      level: .info,
      text: L10n.f("hooks.banner.cleared_queue", cleared),
      autoDismissSeconds: 3.5
    ))
    reloadAutomationAndLogs()
  }

  @objc private func onResetBreakers() {
    let count = HookEventBus.shared.resetAllCircuitBreakers()
    onBanner(PanelBannerMessage(
      level: .success,
      text: L10n.f("hooks.banner.reset_breakers", count),
      autoDismissSeconds: 3.5
    ))
    reloadAutomationAndLogs()
  }

  @objc private func onOpenLogClicked() {
    onOpenApproverLog()
  }
}
