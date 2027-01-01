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
  let skillPath: String
}

struct SubagentConfigInfo {
  let defaultModel: String
  let availableModels: [String]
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

  // Card 1: External AI Harnesses (shows top 3 registered/common + bottom arrow to expand/collapse)
  private let harnessSummaryLabel = NSTextField(labelWithString: L10n.t("common.checking"))
  private var installAllBtn: NSButton!
  private var skillMenuBtn: NSButton!
  private var copySnippetBtn: NSButton!
  private let harnessScroll = NSScrollView()
  private let harnessClip = FlippedClipView()
  private let harnessListStack = NSStackView()
  private var harnessScrollHeightConstraint: NSLayoutConstraint!
  private var expandArrowSep: NSBox!
  private var expandArrowBtn: NSButton!
  private var isHarnessesExpanded = false
  private let collapsedVisibleCount = 3

  // Card 2: Model, Cleanup & Anti-Disturbance Config
  private var modelPopup: NSPopUpButton!
  private var scanModelsBtn: NSButton!
  private var cleanupPopup: NSPopUpButton!
  private var autoGcSwitch: NSSwitch!
  private var idleLabel: NSTextField!
  private var idlePopup: NSPopUpButton!

  private var snapshot: SubagentSnapshot?
  private var isWorking = false
  private var isScanningModels = false
  private var didAutoScanModels = false
  private var fetchGeneration: UInt64 = 0
  private var isSyncingControls = false
  private var modelOptions: [(title: String, value: String)] = []

  private let cleanupOptions: [(title: String, value: String)] = [
    (L10n.t("subagent.cleanup.after_done"), "after_done"),
    (L10n.t("subagent.cleanup.30m"), "ttl:30m"),
    (L10n.t("subagent.cleanup.2h"), "ttl:2h"),
    (L10n.t("subagent.cleanup.keep"), "keep"),
  ]

  private let idleOptions: [(title: String, value: Int)] = [
    (L10n.t("subagent.idle.0"), 0),
    (L10n.t("subagent.idle.60"), 60),
    (L10n.t("subagent.idle.180"), 180),
    (L10n.t("subagent.idle.300"), 300),
    (L10n.t("subagent.idle.600"), 600),
  ]

  init(
    bridge: PreferencesPanelBridge,
    onBanner: @escaping (PanelBannerMessage) -> Void
  ) {
    self.bridge = bridge
    self.onBanner = onBanner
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
    let harnessTitle = NSTextField(labelWithString: L10n.t("subagent.harnesses.title"))
    harnessTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    harnessTitle.setContentHuggingPriority(.required, for: .horizontal)

    harnessSummaryLabel.font = NSFont.systemFont(ofSize: 11.5)
    harnessSummaryLabel.textColor = .secondaryLabelColor
    harnessSummaryLabel.lineBreakMode = .byTruncatingTail

    installAllBtn = NSButton(title: L10n.t("subagent.harnesses.install_all"), target: self, action: #selector(onInstallAll))
    installAllBtn.bezelStyle = .rounded
    installAllBtn.controlSize = .small
    installAllBtn.isHidden = true

    skillMenuBtn = NSButton(title: L10n.t("subagent.harnesses.skill"), target: self, action: #selector(onShowSkillMenu(_:)))
    skillMenuBtn.bezelStyle = .rounded
    skillMenuBtn.controlSize = .small
    let skillIconCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
    skillMenuBtn.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?
      .withSymbolConfiguration(skillIconCfg)
    skillMenuBtn.imagePosition = .imageLeading
    skillMenuBtn.toolTip = L10n.t("subagent.harnesses.skill_tooltip")

    copySnippetBtn = NSButton(title: L10n.t("subagent.harnesses.copy_snippet"), target: self, action: #selector(onCopySnippet))
    copySnippetBtn.bezelStyle = .rounded
    copySnippetBtn.controlSize = .small
    copySnippetBtn.toolTip = L10n.t("subagent.harnesses.copy_tooltip")

    let harnessHeader = NSStackView(views: [
      harnessTitle,
      harnessSummaryLabel,
      makeSpacer(),
      installAllBtn,
      skillMenuBtn,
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
    harnessStack.spacing = 8
    for v in harnessStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: harnessStack.widthAnchor).isActive = true
    }
    let harnessCard = makeGlassCard(
      content: harnessStack,
      padding: NSEdgeInsets(top: 12, left: 14, bottom: 8, right: 14)
    )

    // --- Card 2: Model, Cleanup & Anti-Disturbance ---
    let cfgTitle = NSTextField(labelWithString: L10n.t("subagent.cfg.title"))
    cfgTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    let modelLbl = NSTextField(labelWithString: L10n.t("subagent.cfg.default_model"))
    modelLbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    modelPopup.controlSize = .small
    modelPopup.addItem(withTitle: L10n.t("subagent.cfg.model_follow"))
    modelPopup.target = self
    modelPopup.action = #selector(onDefaultModelChanged)

    scanModelsBtn = NSButton(title: L10n.t("subagent.cfg.scan_models"), target: self, action: #selector(onScanModelsClicked))
    scanModelsBtn.bezelStyle = .rounded
    scanModelsBtn.controlSize = .small
    scanModelsBtn.toolTip = L10n.t("subagent.cfg.scan_models_tooltip")

    let modelRow = NSStackView(views: [modelLbl, makeSpacer(), modelPopup, scanModelsBtn])
    modelRow.orientation = .horizontal
    modelRow.alignment = .centerY
    modelRow.spacing = 6

    let cleanupLbl = NSTextField(labelWithString: L10n.t("subagent.cfg.default_cleanup"))
    cleanupLbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)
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

    let gcTitle = NSTextField(labelWithString: L10n.t("subagent.cfg.auto_gc"))
    gcTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    let gcSub = NSTextField(labelWithString: L10n.t("subagent.cfg.auto_gc_sub"))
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

    idleLabel = NSTextField(labelWithString: L10n.t("subagent.cfg.idle_threshold"))
    idleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    idlePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    idlePopup.controlSize = .small
    for opt in idleOptions {
      idlePopup.addItem(withTitle: opt.title)
    }
    idlePopup.target = self
    idlePopup.action = #selector(onIdleThresholdChanged)
    let idleRow = NSStackView(views: [idleLabel, makeSpacer(), idlePopup])
    idleRow.orientation = .horizontal
    idleRow.alignment = .centerY

    let cfgStack = NSStackView(views: [cfgTitle, makeSeparator(), modelRow, makeSeparator(), cleanupRow, makeSeparator(), gcRow, makeSeparator(), idleRow])
    cfgStack.orientation = .vertical
    cfgStack.alignment = .leading
    cfgStack.spacing = 10
    for v in cfgStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: cfgStack.widthAnchor).isActive = true
    }
    let cfgCard = makeGlassCard(content: cfgStack)

    let vSpacer = NSView()
    vSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
    vSpacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    for fixed in [harnessCard, cfgCard] {
      fixed.setContentHuggingPriority(.required, for: .vertical)
    }

    let mainStack = NSStackView(views: [harnessCard, cfgCard, vSpacer])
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
    ])

    renderPlaceholder()
  }

  private func updateExpandArrowIcon(hiddenCount: Int) {
    let symbolName = isHarnessesExpanded ? "chevron.up" : "chevron.down"
    let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    expandArrowBtn.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: isHarnessesExpanded ? L10n.t("common.collapse") : L10n.t("common.expand"))?
      .withSymbolConfiguration(cfg)
    expandArrowBtn.toolTip = isHarnessesExpanded ? L10n.t("common.collapse") : L10n.f("subagent.expand_more", hiddenCount)
  }

  private func renderPlaceholder() {
    clearStack(harnessListStack)
    harnessSummaryLabel.stringValue = L10n.t("common.checking")
    let loading = NSTextField(labelWithString: L10n.t("subagent.detecting"))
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
        if snap.config.availableModels.isEmpty,
           !self.didAutoScanModels,
           !self.isScanningModels,
           let b = self.bridge,
           b.axTrusted,
           b.geminiAppState.isReady {
          self.didAutoScanModels = true
          self.triggerModelScan(silent: true)
        }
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
    let gcOn = snapshot?.config.autoGcEnabled ?? true
    modelPopup.isEnabled = !isWorking && !isScanningModels && hasSnap
    scanModelsBtn.isEnabled = !isWorking && !isScanningModels
    scanModelsBtn.title = isScanningModels ? L10n.t("subagent.cfg.scanning_models") : L10n.t("subagent.cfg.scan_models")
    cleanupPopup.isEnabled = !isWorking && hasSnap
    autoGcSwitch.isEnabled = !isWorking && hasSnap
    idlePopup.isEnabled = !isWorking && hasSnap && gcOn
    idleLabel.textColor = gcOn ? .labelColor : .tertiaryLabelColor
    for view in harnessListStack.arrangedSubviews {
      if let row = view as? NSStackView {
        for sub in row.arrangedSubviews {
          if let btn = sub as? NSButton {
            btn.isEnabled = !isWorking
          }
        }
      }
    }
  }

  private func renderSnapshot(_ snap: SubagentSnapshot) {
    // 1. Harnesses: sort registered first, show top 3 when collapsed + clean bottom arrow to expand/collapse.
    clearStack(harnessListStack)
    let detected = snap.harnesses.filter(\.detected)
    let ordered = detected.filter(\.registered) + detected.filter { !$0.registered }
    let registeredCount = detected.filter(\.registered).count

    if ordered.isEmpty {
      harnessSummaryLabel.stringValue = L10n.t("subagent.not_detected")
      let empty = NSTextField(labelWithString: L10n.t("subagent.empty_detected"))
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      harnessListStack.addArrangedSubview(empty)
      harnessScrollHeightConstraint.constant = 22
      expandArrowSep.isHidden = true
      expandArrowBtn.isHidden = true
    } else {
      harnessSummaryLabel.stringValue = L10n.f("subagent.connected_ratio", registeredCount, ordered.count)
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
    var opts: [(title: String, value: String)] = [(L10n.t("subagent.cfg.model_follow"), "")]
    var seenModels = Set<String>()
    for m in snap.config.availableModels {
      let trimmed = m.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seenModels.insert(trimmed.lowercased()).inserted else { continue }
      opts.append((trimmed, trimmed))
    }
    let configuredModel = snap.config.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
    if !configuredModel.isEmpty && seenModels.insert(configuredModel.lowercased()).inserted {
      opts.append((configuredModel, configuredModel))
    }
    modelOptions = opts
    modelPopup.removeAllItems()
    for opt in opts {
      modelPopup.addItem(withTitle: opt.title)
    }
    if configuredModel.isEmpty {
      modelPopup.selectItem(at: 0)
    } else if let idx = opts.firstIndex(where: { $0.value.lowercased() == configuredModel.lowercased() }) {
      modelPopup.selectItem(at: idx)
    } else {
      modelPopup.selectItem(at: 0)
    }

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
    let isSharedSkillPath = h.skillPath.hasSuffix("/.agents/skills/gsb-agent/SKILL.md")
    if h.registered {
      dotColor = .systemGreen
      statusText = L10n.t("subagent.status.connected")
    } else if h.mcpRegistered || (h.skillInstalled && !isSharedSkillPath) {
      dotColor = .systemOrange
      statusText = h.mcpRegistered ? L10n.t("subagent.status.mcp_only") : L10n.t("subagent.status.skill_only")
    } else {
      dotColor = .tertiaryLabelColor
      statusText = L10n.t("subagent.status.not_connected")
    }

    let dot = makeDot(dotColor)
    let nameLbl = NSTextField(labelWithString: h.name)
    nameLbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)

    let statusLbl = NSTextField(labelWithString: statusText)
    statusLbl.font = NSFont.systemFont(ofSize: 11.5)
    statusLbl.textColor = .secondaryLabelColor

    let btn = NSButton(
      title: h.registered ? L10n.t("common.remove") : L10n.t("subagent.action.connect"),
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
    if isHarnessesExpanded && !isWorking {
      fetchSnapshot()
    }
  }

  private func resolveSkillFileURL() -> URL? {
    let fm = FileManager.default
    var candidates: [URL] = []
    if let res = Bundle.main.resourceURL {
      candidates.append(res.appendingPathComponent("runtime/skills/gsb-agent/SKILL.md"))
    }
    candidates.append(
      Bundle.main.bundleURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("skills/gsb-agent/SKILL.md")
    )
    candidates.append(
      fm.homeDirectoryForCurrentUser.appendingPathComponent(".agents/skills/gsb-agent/SKILL.md")
    )
    return candidates.first { fm.fileExists(atPath: $0.path) }
  }

  @objc private func onShowSkillMenu(_ sender: NSButton) {
    let menu = NSMenu()
    let copyItem = NSMenuItem(title: L10n.t("subagent.skill.copy"), action: #selector(onCopySkillContent), keyEquivalent: "")
    copyItem.target = self
    menu.addItem(copyItem)

    let openItem = NSMenuItem(title: L10n.t("subagent.skill.open"), action: #selector(onOpenSkillFile), keyEquivalent: "")
    openItem.target = self
    menu.addItem(openItem)

    let revealItem = NSMenuItem(title: L10n.t("subagent.skill.reveal"), action: #selector(onRevealSkillFolder), keyEquivalent: "")
    revealItem.target = self
    menu.addItem(revealItem)

    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
  }

  @objc private func onCopySkillContent() {
    guard let url = resolveSkillFileURL(),
          let text = try? String(contentsOf: url, encoding: .utf8),
          !text.isEmpty else {
      onBanner(PanelBannerMessage(level: .error, text: L10n.t("subagent.banner.skill_missing")))
      return
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    onBanner(PanelBannerMessage(level: .success, text: L10n.t("subagent.banner.skill_copied"), autoDismissSeconds: 4.0))
  }

  @objc private func onOpenSkillFile() {
    guard let url = resolveSkillFileURL() else {
      onBanner(PanelBannerMessage(level: .error, text: L10n.t("subagent.banner.skill_missing")))
      return
    }
    NSWorkspace.shared.open(url)
  }

  @objc private func onRevealSkillFolder() {
    guard let url = resolveSkillFileURL() else {
      onBanner(PanelBannerMessage(level: .error, text: L10n.t("subagent.banner.skill_missing")))
      return
    }
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }

  @objc private func onCopySnippet() {
    guard let snippet = snapshot?.universalSnippet, !snippet.isEmpty else { return }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(snippet, forType: .string)
    onBanner(PanelBannerMessage(level: .success, text: L10n.t("subagent.banner.snippet_copied"), autoDismissSeconds: 4.0))
  }

  @objc private func onInstallAll() {
    guard !isWorking, let bridge = bridge else { return }
    isWorking = true
    updateButtonsEnabled()
    onBanner(PanelBannerMessage(level: .info, text: L10n.t("subagent.banner.connecting_all")))
    bridge.setupSubagentHarnessFromPanel(client: "", remove: false) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: L10n.t("subagent.banner.connected_all"), autoDismissSeconds: 4.5))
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
    let displayName = snapshot?.harnesses.first(where: { $0.id == clientId })?.name ?? clientId

    isWorking = true
    updateButtonsEnabled()
    onBanner(PanelBannerMessage(level: .info, text: remove ? L10n.f("subagent.banner.removing", displayName) : L10n.f("subagent.banner.connecting", displayName)))
    bridge.setupSubagentHarnessFromPanel(client: clientId, remove: remove) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        let bannerText: String
        let hasExtraNote: Bool
        if remove {
          let base = L10n.f("subagent.banner.removed", displayName)
          if clientId == "gemini_app" {
            bannerText = "\(base) — \(L10n.t("subagent.banner.removed_gemini_note"))"
            hasExtraNote = true
          } else {
            bannerText = base
            hasExtraNote = false
          }
        } else {
          bannerText = L10n.f("subagent.banner.connected", displayName)
          hasExtraNote = false
        }
        self.onBanner(PanelBannerMessage(
          level: .success,
          text: bannerText,
          autoDismissSeconds: hasExtraNote ? 6.0 : 4.0
        ))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onDefaultModelChanged() {
    guard !isSyncingControls, !isWorking, let bridge = bridge else { return }
    let idx = modelPopup.indexOfSelectedItem
    guard idx >= 0 && idx < modelOptions.count else { return }
    let opt = modelOptions[idx]
    isWorking = true
    updateButtonsEnabled()
    bridge.updateSubagentConfigFromPanel(defaultModel: opt.value, defaultCleanup: nil, autoGcEnabled: nil, cleanupIdleSeconds: nil) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: L10n.f("subagent.banner.model_updated", opt.title), autoDismissSeconds: 3.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onScanModelsClicked() {
    guard !isWorking, !isScanningModels, let bridge = bridge else { return }
    guard bridge.axTrusted else {
      onBanner(PanelBannerMessage(level: .warning, text: L10n.t("subagent.banner.need_ax_scan"), action: .requestAccessibility))
      return
    }
    let gState = bridge.geminiAppState
    guard gState.isReady else {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: gState.blockingMessage ?? L10n.t("ax.block.not_running"),
        action: gState.actionTitle != nil ? .openGemini : nil
      ))
      return
    }
    triggerModelScan(silent: false)
  }

  private func triggerModelScan(silent: Bool) {
    guard !isScanningModels, let bridge = bridge else { return }
    isScanningModels = true
    updateButtonsEnabled()
    if !silent {
      onBanner(PanelBannerMessage(level: .info, text: L10n.t("subagent.banner.models_scanning")))
    }
    bridge.scanSubagentModelsFromPanel { [weak self] ok, models, _, msg in
      guard let self = self else { return }
      self.isScanningModels = false
      if !silent {
        if ok {
          self.onBanner(PanelBannerMessage(level: .success, text: L10n.f("subagent.banner.models_scanned", models.count), autoDismissSeconds: 3.5))
        } else {
          self.onBanner(PanelBannerMessage(level: .error, text: L10n.f("subagent.banner.models_scan_failed", msg)))
        }
      }
      self.fetchSnapshot()
    }
  }

  @objc private func onCleanupPolicyChanged() {
    guard !isSyncingControls, !isWorking, let bridge = bridge else { return }
    let idx = cleanupPopup.indexOfSelectedItem
    guard idx >= 0 && idx < cleanupOptions.count else { return }
    let opt = cleanupOptions[idx]
    isWorking = true
    updateButtonsEnabled()
    bridge.updateSubagentConfigFromPanel(defaultModel: nil, defaultCleanup: opt.value, autoGcEnabled: nil, cleanupIdleSeconds: nil) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: L10n.f("subagent.banner.cleanup_updated", opt.title), autoDismissSeconds: 3.0))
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
    bridge.updateSubagentConfigFromPanel(defaultModel: nil, defaultCleanup: nil, autoGcEnabled: enabled, cleanupIdleSeconds: nil) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: enabled ? L10n.t("subagent.banner.gc_on") : L10n.t("subagent.banner.gc_off"), autoDismissSeconds: 3.0))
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
    bridge.updateSubagentConfigFromPanel(defaultModel: nil, defaultCleanup: nil, autoGcEnabled: nil, cleanupIdleSeconds: secs) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: L10n.f("subagent.banner.idle_updated", secs), autoDismissSeconds: 3.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.fetchSnapshot()
    }
  }

}
