import AppKit
import Foundation

// MARK: - Subagent Snapshot Models

struct SubagentHarnessInfo {
  let id: String
  let name: String
  let detected: Bool
  let mcpRegistered: Bool
  let skillInstalled: Bool
  let registered: Bool
  let mcpPath: String
}

struct SubagentConfigInfo {
  let defaultCleanup: String
  let autoGcEnabled: Bool
  let cleanupIdleSeconds: Int
  let defaultTimeoutMin: Int
}

struct SubagentSnapshot {
  let harnesses: [SubagentHarnessInfo]
  let universalSnippet: String
  let config: SubagentConfigInfo
}

// MARK: - Flipped Clip View (Matches McpPreregisterTabView)

private final class FlippedClipView: NSClipView {
  override var isFlipped: Bool { true }
}

// MARK: - Tab 5: Subagent Management

final class SubagentTabView: NSView {
  private weak var bridge: PreferencesPanelBridge?
  private let onBanner: (PanelBannerMessage) -> Void
  private let onOpenSessionManager: () -> Void

  // Card 1: External AI Harnesses (shows top 3 registered/common + bottom arrow to expand/collapse)
  private let harnessSummaryLabel = NSTextField(labelWithString: "检测中…")
  private var installAllBtn: NSButton!
  private var copySnippetBtn: NSButton!
  private let harnessScroll = NSScrollView()
  private let harnessClip = FlippedClipView()
  private let harnessListStack = NSStackView()
  private var harnessScrollHeightConstraint: NSLayoutConstraint!
  private var expandArrowSep: NSBox!
  private var expandArrowBtn: NSButton!
  private var isHarnessesExpanded = false
  private let collapsedVisibleCount = 3

  // Card 2: Cleanup & Anti-Disturbance Config
  private var cleanupPopup: NSPopUpButton!
  private var autoGcSwitch: NSSwitch!
  private var idlePopup: NSPopUpButton!

  private var snapshot: SubagentSnapshot?
  private var isWorking = false
  private var fetchGeneration: UInt64 = 0
  private var isSyncingControls = false

  private let cleanupOptions: [(title: String, value: String)] = [
    ("完成后立即清理 (after_done)", "after_done"),
    ("保留 30 分钟 (ttl:30m)", "ttl:30m"),
    ("保留 2 小时 (ttl:2h)", "ttl:2h"),
    ("永久保留 (keep)", "keep"),
  ]

  private let idleOptions: [(title: String, value: Int)] = [
    ("0 秒（不等待空闲）", 0),
    ("60 秒（1 分钟）", 60),
    ("180 秒（3 分钟）", 180),
    ("300 秒（5 分钟）", 300),
    ("600 秒（10 分钟）", 600),
  ]

  init(
    bridge: PreferencesPanelBridge,
    onBanner: @escaping (PanelBannerMessage) -> Void,
    onOpenSessionManager: @escaping () -> Void
  ) {
    self.bridge = bridge
    self.onBanner = onBanner
    self.onOpenSessionManager = onOpenSessionManager
    super.init(frame: .zero)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func makeDot(_ color: NSColor) -> NSView {
    let dot = NSView()
    dot.wantsLayer = true
    dot.layer?.cornerRadius = 4
    dot.layer?.backgroundColor = color.cgColor
    dot.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      dot.widthAnchor.constraint(equalToConstant: 8),
      dot.heightAnchor.constraint(equalToConstant: 8),
    ])
    return dot
  }

  private func makeSeparator() -> NSBox {
    let sep = NSBox()
    sep.boxType = .separator
    sep.translatesAutoresizingMaskIntoConstraints = false
    return sep
  }

  private func makeSpacer() -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.heightAnchor.constraint(equalToConstant: 1).isActive = true
    v.setContentHuggingPriority(.defaultLow, for: .horizontal)
    v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return v
  }

  private func configureInternalScroll(_ scroll: NSScrollView, clip: FlippedClipView, docStack: NSStackView) {
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    scroll.backgroundColor = .clear
    scroll.translatesAutoresizingMaskIntoConstraints = false

    clip.drawsBackground = false
    clip.backgroundColor = .clear
    scroll.contentView = clip

    docStack.orientation = .vertical
    docStack.alignment = .leading
    docStack.spacing = 7
    docStack.translatesAutoresizingMaskIntoConstraints = false
    scroll.documentView = docStack

    NSLayoutConstraint.activate([
      docStack.topAnchor.constraint(equalTo: clip.topAnchor),
      docStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      docStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
      docStack.widthAnchor.constraint(equalTo: clip.widthAnchor),
    ])
  }

  private func buildUI() {
    // --- Card 1: External AI Harnesses ---
    let harnessTitle = NSTextField(labelWithString: "外部 AI 工具接入")
    harnessTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    harnessTitle.setContentHuggingPriority(.required, for: .horizontal)

    harnessSummaryLabel.font = NSFont.systemFont(ofSize: 11.5)
    harnessSummaryLabel.textColor = .secondaryLabelColor
    harnessSummaryLabel.lineBreakMode = .byTruncatingTail

    installAllBtn = NSButton(title: "一键接入", target: self, action: #selector(onInstallAll))
    installAllBtn.bezelStyle = .rounded
    installAllBtn.controlSize = .small
    installAllBtn.isHidden = true

    copySnippetBtn = NSButton(title: "复制通用配置", target: self, action: #selector(onCopySnippet))
    copySnippetBtn.bezelStyle = .rounded
    copySnippetBtn.controlSize = .small
    copySnippetBtn.toolTip = "复制标准 stdio MCP JSON 配置，可粘贴到任意支持 MCP 的客户端"

    let harnessHeader = NSStackView(views: [
      harnessTitle,
      harnessSummaryLabel,
      makeSpacer(),
      installAllBtn,
      copySnippetBtn,
    ])
    harnessHeader.orientation = .horizontal
    harnessHeader.alignment = .centerY
    harnessHeader.spacing = 6

    configureInternalScroll(harnessScroll, clip: harnessClip, docStack: harnessListStack)
    harnessScrollHeightConstraint = harnessScroll.heightAnchor.constraint(equalToConstant: 26)
    harnessScrollHeightConstraint.isActive = true

    expandArrowSep = makeSeparator()
    expandArrowSep.isHidden = true

    expandArrowBtn = NSButton(title: "", target: self, action: #selector(onToggleHarnessesExpanded))
    expandArrowBtn.isBordered = false
    expandArrowBtn.setButtonType(.momentaryChange)
    expandArrowBtn.imagePosition = .imageOnly
    expandArrowBtn.contentTintColor = .secondaryLabelColor
    expandArrowBtn.translatesAutoresizingMaskIntoConstraints = false
    expandArrowBtn.heightAnchor.constraint(equalToConstant: 18).isActive = true
    expandArrowBtn.isHidden = true
    updateExpandArrowIcon(hiddenCount: 0)

    let harnessStack = NSStackView(views: [
      harnessHeader,
      makeSeparator(),
      harnessScroll,
      expandArrowSep,
      expandArrowBtn,
    ])
    harnessStack.orientation = .vertical
    harnessStack.alignment = .leading
    harnessStack.spacing = 7
    for v in harnessStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: harnessStack.widthAnchor).isActive = true
    }
    let harnessCard = makeGlassCard(
      content: harnessStack,
      padding: NSEdgeInsets(top: 10, left: 14, bottom: 8, right: 14)
    )

    // --- Card 2: Cleanup & Anti-Disturbance ---
    let cfgTitle = NSTextField(labelWithString: "后台回收与防打扰")
    cfgTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    let cleanupLbl = NSTextField(labelWithString: "默认清理策略")
    cleanupLbl.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    cleanupPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    cleanupPopup.controlSize = .small
    for opt in cleanupOptions {
      cleanupPopup.addItem(withTitle: opt.title)
    }
    cleanupPopup.target = self
    cleanupPopup.action = #selector(onCleanupPolicyChanged)
    let cleanupRow = NSStackView(views: [cleanupLbl, makeSpacer(), cleanupPopup])
    cleanupRow.orientation = .horizontal
    cleanupRow.alignment = .centerY

    let gcTitle = NSTextField(labelWithString: "后台自动回收过期会话")
    gcTitle.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    let gcSub = NSTextField(labelWithString: "仅在用户离开且 Gemini 处于后台时静默回收，不抢焦点")
    gcSub.font = NSFont.systemFont(ofSize: 11)
    gcSub.textColor = .secondaryLabelColor
    let gcText = NSStackView(views: [gcTitle, gcSub])
    gcText.orientation = .vertical
    gcText.alignment = .leading
    gcText.spacing = 2

    autoGcSwitch = NSSwitch()
    autoGcSwitch.controlSize = .small
    autoGcSwitch.target = self
    autoGcSwitch.action = #selector(onAutoGcToggled)
    let gcRow = NSStackView(views: [gcText, makeSpacer(), autoGcSwitch])
    gcRow.orientation = .horizontal
    gcRow.alignment = .centerY

    let idleLbl = NSTextField(labelWithString: "防打扰空闲阈值")
    idleLbl.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    idlePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    idlePopup.controlSize = .small
    for opt in idleOptions {
      idlePopup.addItem(withTitle: opt.title)
    }
    idlePopup.target = self
    idlePopup.action = #selector(onIdleThresholdChanged)
    let idleRow = NSStackView(views: [idleLbl, makeSpacer(), idlePopup])
    idleRow.orientation = .horizontal
    idleRow.alignment = .centerY

    let cfgStack = NSStackView(views: [cfgTitle, makeSeparator(), cleanupRow, makeSeparator(), gcRow, makeSeparator(), idleRow])
    cfgStack.orientation = .vertical
    cfgStack.alignment = .leading
    cfgStack.spacing = 8
    for v in cfgStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: cfgStack.widthAnchor).isActive = true
    }
    let cfgCard = makeGlassCard(content: cfgStack)

    // --- Footer Row (Matches GeneralTabView & RemoteMcpTabView) ---
    let footerLabel = NSTextField(labelWithString: "子代理会话可在「会话管理」中筛选查看与清理")
    footerLabel.font = NSFont.systemFont(ofSize: 11)
    footerLabel.textColor = .secondaryLabelColor
    footerLabel.lineBreakMode = .byTruncatingTail
    footerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let tasksDirBtn = NSButton(title: "任务日志", target: self, action: #selector(onOpenTasksDirectory))
    tasksDirBtn.bezelStyle = .rounded
    tasksDirBtn.controlSize = .small
    tasksDirBtn.toolTip = "在访达中打开 ~/.gsb/tasks 任务结果目录"

    let openSessionsBtn = NSButton(title: "前往会话管理", target: self, action: #selector(onOpenSessions))
    openSessionsBtn.bezelStyle = .rounded
    openSessionsBtn.controlSize = .small
    openSessionsBtn.toolTip = "跳转到「会话管理」并自动筛选 GSB 子任务"

    let footerRow = NSStackView(views: [footerLabel, makeSpacer(), tasksDirBtn, openSessionsBtn])
    footerRow.orientation = .horizontal
    footerRow.alignment = .centerY
    footerRow.spacing = 8
    footerRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)

    let vSpacer = NSView()
    vSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
    vSpacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    for fixed in [harnessCard, cfgCard, footerRow] {
      fixed.setContentHuggingPriority(.required, for: .vertical)
    }

    let mainStack = NSStackView(views: [harnessCard, cfgCard, vSpacer, footerRow])
    mainStack.orientation = .vertical
    mainStack.distribution = .fill
    mainStack.alignment = .leading
    mainStack.spacing = 12
    mainStack.translatesAutoresizingMaskIntoConstraints = false

    addSubview(mainStack)
    NSLayoutConstraint.activate([
      mainStack.topAnchor.constraint(equalTo: topAnchor),
      mainStack.leadingAnchor.constraint(equalTo: leadingAnchor),
      mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
      mainStack.bottomAnchor.constraint(equalTo: bottomAnchor),

      harnessCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      cfgCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      footerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
    ])

    renderPlaceholder()
  }

  private func updateExpandArrowIcon(hiddenCount: Int) {
    let symbolName = isHarnessesExpanded ? "chevron.up" : "chevron.down"
    let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    expandArrowBtn.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: isHarnessesExpanded ? "收起" : "展开")?
      .withSymbolConfiguration(cfg)
    expandArrowBtn.toolTip = isHarnessesExpanded ? "收起" : "展开其余 \(hiddenCount) 项"
  }

  private func renderPlaceholder() {
    clearStack(harnessListStack)
    harnessSummaryLabel.stringValue = "检测中…"
    let loading = NSTextField(labelWithString: "正在检测本机 AI 工具…")
    loading.font = NSFont.systemFont(ofSize: 12)
    loading.textColor = .secondaryLabelColor
    harnessListStack.addArrangedSubview(loading)
    harnessScrollHeightConstraint.constant = 22
    expandArrowSep.isHidden = true
    expandArrowBtn.isHidden = true
  }

  private func clearStack(_ stack: NSStackView) {
    for v in stack.arrangedSubviews {
      stack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }
  }

  func reloadUI(refreshAsync: Bool = false) {
    if let snap = snapshot {
      renderSnapshot(snap)
    }
    updateButtonsEnabled()
    if refreshAsync {
      fetchSnapshot()
    }
  }

  private func fetchSnapshot() {
    guard let bridge = bridge else { return }
    fetchGeneration &+= 1
    let gen = fetchGeneration
    bridge.fetchSubagentSnapshot { [weak self] snap in
      guard let self = self, self.fetchGeneration == gen else { return }
      if let snap = snap {
        self.snapshot = snap
        self.renderSnapshot(snap)
      }
      self.updateButtonsEnabled()
    }
  }

  private func updateButtonsEnabled() {
    let hasSnap = snapshot != nil
    copySnippetBtn.isEnabled = !isWorking && hasSnap
    if let snap = snapshot {
      let detected = snap.harnesses.filter(\.detected)
      let detectedUnregistered = detected.contains { !$0.registered }
      installAllBtn.isHidden = !detectedUnregistered
      installAllBtn.isEnabled = !isWorking && detectedUnregistered
    } else {
      installAllBtn.isHidden = true
    }
    cleanupPopup.isEnabled = !isWorking && hasSnap
    autoGcSwitch.isEnabled = !isWorking && hasSnap
    idlePopup.isEnabled = !isWorking && hasSnap
  }

  private func renderSnapshot(_ snap: SubagentSnapshot) {
    // 1. Harnesses: sort registered first, show top 3 when collapsed + clean bottom arrow to expand/collapse.
    clearStack(harnessListStack)
    let detected = snap.harnesses.filter(\.detected)
    let ordered = detected.filter(\.registered) + detected.filter { !$0.registered }
    let registeredCount = detected.filter(\.registered).count

    if ordered.isEmpty {
      harnessSummaryLabel.stringValue = "未检测到"
      let empty = NSTextField(labelWithString: "本机未检测到常见 AI 编程工具，可点右上角「复制通用配置」手动接入。")
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      harnessListStack.addArrangedSubview(empty)
      harnessScrollHeightConstraint.constant = 22
      expandArrowSep.isHidden = true
      expandArrowBtn.isHidden = true
    } else {
      harnessSummaryLabel.stringValue = "已接入 \(registeredCount)/\(ordered.count)"
      let canCollapse = ordered.count > collapsedVisibleCount
      let visibleItems = (isHarnessesExpanded || !canCollapse)
        ? ordered
        : Array(ordered.prefix(collapsedVisibleCount))

      for (idx, h) in visibleItems.enumerated() {
        if idx > 0 {
          let sep = makeSeparator()
          harnessListStack.addArrangedSubview(sep)
          sep.widthAnchor.constraint(equalTo: harnessListStack.widthAnchor).isActive = true
        }
        let row = makeHarnessRow(h)
        harnessListStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: harnessListStack.widthAnchor).isActive = true
      }

      // Compute tight row height (each row ~22pt + 15pt separator/spacing); cap expanded height at 220pt so Card 2 & footer stay visible.
      let naturalHeight = CGFloat(visibleItems.count) * 22.0 + CGFloat(max(0, visibleItems.count - 1)) * 15.0
      harnessScrollHeightConstraint.constant = min(naturalHeight, isHarnessesExpanded ? 220.0 : naturalHeight)

      expandArrowSep.isHidden = !canCollapse
      expandArrowBtn.isHidden = !canCollapse
      if canCollapse {
        updateExpandArrowIcon(hiddenCount: ordered.count - collapsedVisibleCount)
      }
    }

    // 2. Config controls
    isSyncingControls = true
    if let idx = cleanupOptions.firstIndex(where: { $0.value == snap.config.defaultCleanup }) {
      cleanupPopup.selectItem(at: idx)
    } else {
      cleanupPopup.selectItem(at: 1)
    }
    autoGcSwitch.state = snap.config.autoGcEnabled ? .on : .off
    if let idx = idleOptions.firstIndex(where: { $0.value == snap.config.cleanupIdleSeconds }) {
      idlePopup.selectItem(at: idx)
    } else {
      let closestIdx = idleOptions.enumerated().min(by: {
        abs($0.element.value - snap.config.cleanupIdleSeconds) < abs($1.element.value - snap.config.cleanupIdleSeconds)
      })?.offset ?? 2
      idlePopup.selectItem(at: closestIdx)
    }
    isSyncingControls = false
  }

  private func makeHarnessRow(_ h: SubagentHarnessInfo) -> NSStackView {
    let dotColor: NSColor
    let statusText: String
    if h.registered {
      dotColor = .systemGreen
      statusText = "已接入"
    } else if h.mcpRegistered || h.skillInstalled {
      dotColor = .systemOrange
      statusText = h.mcpRegistered ? "仅 MCP" : "仅 Skill"
    } else {
      dotColor = .tertiaryLabelColor
      statusText = "未接入"
    }

    let dot = makeDot(dotColor)
    let nameLbl = NSTextField(labelWithString: h.name)
    nameLbl.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)

    let statusLbl = NSTextField(labelWithString: statusText)
    statusLbl.font = NSFont.systemFont(ofSize: 11.5)
    statusLbl.textColor = .secondaryLabelColor

    let btn = NSButton(
      title: h.registered ? "移除" : "接入",
      target: self,
      action: #selector(onToggleHarness(_:))
    )
    btn.bezelStyle = .rounded
    btn.controlSize = .small
    btn.identifier = NSUserInterfaceItemIdentifier("\(h.registered ? "remove" : "install"):\(h.id)")
    btn.isEnabled = !isWorking

    let row = NSStackView(views: [dot, nameLbl, makeSpacer(), statusLbl, btn])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
  }

  // MARK: - Actions

  @objc private func onToggleHarnessesExpanded() {
    isHarnessesExpanded.toggle()
    if let snap = snapshot {
      renderSnapshot(snap)
    }
    if isHarnessesExpanded {
      fetchSnapshot()
    }
  }

  @objc private func onCopySnippet() {
    guard let snippet = snapshot?.universalSnippet, !snippet.isEmpty else { return }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(snippet, forType: .string)
    onBanner(PanelBannerMessage(level: .success, text: "已复制通用 MCP JSON 配置，可粘贴到任意工具的 MCP 配置中", autoDismissSeconds: 4.0))
  }

  @objc private func onInstallAll() {
    guard !isWorking, let bridge = bridge else { return }
    isWorking = true
    updateButtonsEnabled()
    onBanner(PanelBannerMessage(level: .info, text: "正在为已检测到的 AI 工具接入 gsb-agent…"))
    bridge.setupSubagentHarnessFromPanel(client: "", remove: false) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: "已为所有检测到的 AI 工具接入 gsb-agent（重启对应工具生效）", autoDismissSeconds: 4.5))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onToggleHarness(_ sender: NSButton) {
    guard !isWorking, let bridge = bridge, let rawId = sender.identifier?.rawValue else { return }
    let parts = rawId.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { return }
    let remove = (parts[0] == "remove")
    let clientId = parts[1]

    isWorking = true
    updateButtonsEnabled()
    onBanner(PanelBannerMessage(level: .info, text: remove ? "正在移除 \(clientId) 接入…" : "正在接入 \(clientId)…"))
    bridge.setupSubagentHarnessFromPanel(client: clientId, remove: remove) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(
          level: .success,
          text: remove ? "已移除 \(clientId) 的 gsb-agent 接入" : "已接入 \(clientId)（重启该工具生效）",
          autoDismissSeconds: 4.0
        ))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onCleanupPolicyChanged() {
    guard !isSyncingControls, !isWorking, let bridge = bridge else { return }
    let idx = cleanupPopup.indexOfSelectedItem
    guard idx >= 0 && idx < cleanupOptions.count else { return }
    let val = cleanupOptions[idx].value
    isWorking = true
    updateButtonsEnabled()
    bridge.updateSubagentConfigFromPanel(defaultCleanup: val, autoGcEnabled: nil, cleanupIdleSeconds: nil) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: "已更新默认清理策略：\(val)", autoDismissSeconds: 3.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onAutoGcToggled() {
    guard !isSyncingControls, !isWorking, let bridge = bridge else { return }
    let enabled = autoGcSwitch.state == .on
    isWorking = true
    updateButtonsEnabled()
    bridge.updateSubagentConfigFromPanel(defaultCleanup: nil, autoGcEnabled: enabled, cleanupIdleSeconds: nil) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: enabled ? "已开启后台自动回收" : "已关闭后台自动回收", autoDismissSeconds: 3.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onIdleThresholdChanged() {
    guard !isSyncingControls, !isWorking, let bridge = bridge else { return }
    let idx = idlePopup.indexOfSelectedItem
    guard idx >= 0 && idx < idleOptions.count else { return }
    let secs = idleOptions[idx].value
    isWorking = true
    updateButtonsEnabled()
    bridge.updateSubagentConfigFromPanel(defaultCleanup: nil, autoGcEnabled: nil, cleanupIdleSeconds: secs) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: "已更新防打扰空闲阈值：\(secs) 秒", autoDismissSeconds: 3.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onOpenTasksDirectory() {
    bridge?.openSubagentTasksDirectoryFromPanel()
  }

  @objc private func onOpenSessions() {
    onOpenSessionManager()
  }
}
