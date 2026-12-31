import AppKit
import ApplicationServices
import Foundation
import SQLite3

// MARK: - Gemini Custom MCP Discovery (Local SwiftData + Cached Remote Connectors)

struct DiscoveredMcpItem: Equatable {
  enum Kind {
    case local
    case remote
  }

  let name: String
  let kind: Kind
}

enum McpDiscoveryScanner {
  private static let localStorePath =
    NSHomeDirectory() + "/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store"
  private static let ioQueue = DispatchQueue(label: "com.gemini-shell-bridge.discovery-io", qos: .utility)

  private static func dataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  /// Scan only Gemini Mac App's own custom MCPs (safe to run on background `ioQueue`):
  /// - Local: non-bundled entries in Gemini's SwiftData store (`custom-local-mcp-servers.store`)
  /// - Remote: cached cloud connectors from Gemini's Connected Apps + local GSB remote tunnel if configured
  static func scanGeminiCustomMcps(
    store: McpPreregisterStore = .shared
  ) -> (local: [DiscoveredMcpItem], remote: [DiscoveredMcpItem]) {
    var localItems: [DiscoveredMcpItem] = []
    var remoteItems: [DiscoveredMcpItem] = []
    var seenLocal = Set<String>()
    var seenRemote = Set<String>()

    func appendLocal(_ name: String) {
      let clean = McpPreregisterStore.cleanMcpName(name)
      guard !clean.isEmpty else { return }
      if seenLocal.insert(clean.lowercased()).inserted {
        localItems.append(DiscoveredMcpItem(name: clean, kind: .local))
      }
    }

    func appendRemote(_ name: String) {
      let clean = McpPreregisterStore.cleanMcpName(name)
      guard !clean.isEmpty else { return }
      if seenRemote.insert(clean.lowercased()).inserted {
        remoteItems.append(DiscoveredMcpItem(name: clean, kind: .remote))
      }
    }

    let localRes = readGeminiLocalStoreNames(path: localStorePath)
    if localRes.ok {
      for name in localRes.names {
        appendLocal(name)
      }
    }

    let snap = store.snapshot()
    for name in snap.discoveredRemoteMcps {
      appendRemote(name)
    }

    let remoteStateURL = dataDirURL().appendingPathComponent("remote-state.json")
    let remoteCfgURL = dataDirURL().appendingPathComponent("remote-config.json")
    if FileManager.default.fileExists(atPath: remoteStateURL.path)
        || FileManager.default.fileExists(atPath: remoteCfgURL.path) {
      appendRemote("Gemini Shell Bridge Remote")
    }

    return (localItems, remoteItems)
  }

  static func scanGeminiCustomMcpsAsync(
    store: McpPreregisterStore = .shared,
    completion: @escaping (_ local: [DiscoveredMcpItem], _ remote: [DiscoveredMcpItem]) -> Void
  ) {
    ioQueue.async {
      let res = scanGeminiCustomMcps(store: store)
      DispatchQueue.main.async {
        completion(res.local, res.remote)
      }
    }
  }

  private static func readGeminiLocalStoreNames(
    path: String
  ) -> (ok: Bool, names: [String]) {
    guard FileManager.default.fileExists(atPath: path) else { return (false, []) }
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
    guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let handle = db else {
      if let d = db { sqlite3_close(d) }
      return (false, [])
    }
    defer { sqlite3_close(handle) }
    sqlite3_busy_timeout(handle, 150)

    let sql = """
      SELECT ZNAME, ZID
        FROM ZPERSISTENTCUSTOMLOCALMCPSERVER
       WHERE COALESCE(ZISBUNDLED, 0) = 0
       ORDER BY Z_PK ASC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
      return (false, [])
    }
    defer { sqlite3_finalize(s) }

    var results: [String] = []
    var stepRc: Int32 = SQLITE_OK
    while true {
      stepRc = sqlite3_step(s)
      if stepRc == SQLITE_ROW {
        let nameStr: String = {
          if let ptr = sqlite3_column_text(s, 0) {
            return String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
          }
          return ""
        }()
        let idStr: String = {
          if let ptr = sqlite3_column_text(s, 1) {
            return String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
          }
          return ""
        }()
        let picked = !nameStr.isEmpty ? nameStr : idStr
        if !picked.isEmpty {
          results.append(picked)
        }
      } else {
        break
      }
    }
    if stepRc != SQLITE_DONE {
      return (false, [])
    }
    return (true, results)
  }
}

// MARK: - Embeddable MCP Pre-Registration Tab View

final class McpPreregisterTabView: NSView {
  private let store: McpPreregisterStore
  private let onChange: () -> Void
  private let geminiStateProvider: () -> GeminiAppState
  private let onBanner: (PanelBannerMessage) -> Void
  private let onRequestBringToFront: () -> Void

  private var enabledSwitch: NSSwitch!
  private var modeSegment: NSSegmentedControl!
  private var modeDescLabel: NSTextField!
  private var shellSkillSwitch: NSSwitch!
  private var shellSkillDescLabel: NSTextField!
  private var scanRemoteButton: NSButton!
  private var listStack: NSStackView!
  private var customNameField: NSTextField!

  private var isScanningRemote = false
  private var cachedLocalItems: [DiscoveredMcpItem] = []
  private var cachedRemoteItems: [DiscoveredMcpItem] = []
  private var scanGeneration: Int = 0

  init(
    store: McpPreregisterStore = .shared,
    geminiStateProvider: @escaping () -> GeminiAppState,
    onBanner: @escaping (PanelBannerMessage) -> Void,
    onChange: @escaping () -> Void,
    onRequestBringToFront: @escaping () -> Void
  ) {
    self.store = store
    self.geminiStateProvider = geminiStateProvider
    self.onBanner = onBanner
    self.onChange = onChange
    self.onRequestBringToFront = onRequestBringToFront
    super.init(frame: .zero)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    // Top card: enable switch + prefill mode selector
    let enableLabel = NSTextField(labelWithString: L10n.t("prereg.auto_enable"))
    enableLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)

    enabledSwitch = NSSwitch()
    enabledSwitch.controlSize = .small
    enabledSwitch.target = self
    enabledSwitch.action = #selector(toggleGlobalEnabled)
    enabledSwitch.toolTip = L10n.t("prereg.prefill_tooltip")

    let topSpacer = NSView()
    topSpacer.translatesAutoresizingMaskIntoConstraints = false
    topSpacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
    topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let enableRow = NSStackView(views: [enableLabel, topSpacer, enabledSwitch])
    enableRow.orientation = .horizontal
    enableRow.alignment = .centerY
    enableRow.spacing = 8
    enableRow.translatesAutoresizingMaskIntoConstraints = false

    let modeLabel = NSTextField(labelWithString: L10n.t("prereg.mode_label"))
    modeLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)

    modeSegment = NSSegmentedControl(
      labels: [L10n.t("prereg.mode.smart"), L10n.t("prereg.mode.always")],
      trackingMode: .selectOne,
      target: self,
      action: #selector(modeSegmentChanged(_:))
    )
    modeSegment.controlSize = .small
    modeSegment.selectedSegment = 0

    let modeSpacer = NSView()
    modeSpacer.translatesAutoresizingMaskIntoConstraints = false
    modeSpacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
    modeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let modeRow = NSStackView(views: [modeLabel, modeSpacer, modeSegment])
    modeRow.orientation = .horizontal
    modeRow.alignment = .centerY
    modeRow.spacing = 8
    modeRow.translatesAutoresizingMaskIntoConstraints = false

    modeDescLabel = NSTextField(wrappingLabelWithString: L10n.t("prereg.mode.smart_desc"))
    modeDescLabel.font = NSFont.systemFont(ofSize: 11)
    modeDescLabel.textColor = .secondaryLabelColor
    modeDescLabel.maximumNumberOfLines = 2
    modeDescLabel.lineBreakMode = .byWordWrapping
    modeDescLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    modeDescLabel.translatesAutoresizingMaskIntoConstraints = false

    let shellSkillLabel = NSTextField(labelWithString: L10n.t("prereg.prefill_shell_skill"))
    shellSkillLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)

    shellSkillSwitch = NSSwitch()
    shellSkillSwitch.controlSize = .small
    shellSkillSwitch.target = self
    shellSkillSwitch.action = #selector(togglePrefillShellSkill)

    let shellSkillSpacer = NSView()
    shellSkillSpacer.translatesAutoresizingMaskIntoConstraints = false
    shellSkillSpacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
    shellSkillSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let shellSkillRow = NSStackView(views: [shellSkillLabel, shellSkillSpacer, shellSkillSwitch])
    shellSkillRow.orientation = .horizontal
    shellSkillRow.alignment = .centerY
    shellSkillRow.spacing = 8
    shellSkillRow.translatesAutoresizingMaskIntoConstraints = false

    shellSkillDescLabel = NSTextField(wrappingLabelWithString: L10n.t("prereg.prefill_shell_skill_desc"))
    shellSkillDescLabel.font = NSFont.systemFont(ofSize: 11)
    shellSkillDescLabel.textColor = .secondaryLabelColor
    shellSkillDescLabel.maximumNumberOfLines = 2
    shellSkillDescLabel.lineBreakMode = .byWordWrapping
    shellSkillDescLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    shellSkillDescLabel.translatesAutoresizingMaskIntoConstraints = false

    let modeSep = makeSeparator()
    let skillSep = makeSeparator()
    let topStack = NSStackView(views: [enableRow, modeSep, modeRow, modeDescLabel, skillSep, shellSkillRow, shellSkillDescLabel])
    topStack.orientation = .vertical
    topStack.alignment = .leading
    topStack.spacing = 8
    topStack.setCustomSpacing(4, after: modeRow)
    topStack.setCustomSpacing(4, after: shellSkillRow)
    topStack.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    topStack.translatesAutoresizingMaskIntoConstraints = false
    for v in topStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: topStack.widthAnchor).isActive = true
    }
    let topCard = makeGlassCard(content: topStack)

    // Middle glass card: section header + single scan button + transparent scroll list
    let listTitle = NSTextField(labelWithString: L10n.t("prereg.list_title"))
    listTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    scanRemoteButton = NSButton(title: L10n.t("prereg.scan_remote"), target: self, action: #selector(scanRemoteMcps))
    scanRemoteButton.bezelStyle = .rounded
    scanRemoteButton.controlSize = .small
    scanRemoteButton.toolTip = L10n.t("prereg.scan_remote_tooltip")

    let hdrSpacer = NSView()
    hdrSpacer.translatesAutoresizingMaskIntoConstraints = false
    hdrSpacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
    hdrSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let listHeaderRow = NSStackView(views: [listTitle, hdrSpacer, scanRemoteButton])
    listHeaderRow.orientation = .horizontal
    listHeaderRow.alignment = .centerY
    listHeaderRow.translatesAutoresizingMaskIntoConstraints = false

    // Unified single list
    listStack = NSStackView()
    listStack.orientation = .vertical
    listStack.alignment = .leading
    listStack.spacing = 6
    listStack.edgeInsets = NSEdgeInsets(top: 6, left: 2, bottom: 6, right: 2)
    listStack.translatesAutoresizingMaskIntoConstraints = false

    let scroll = makeScrollContainer(documentStack: listStack)

    let listSep = makeSeparator()
    listHeaderRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    listHeaderRow.setContentHuggingPriority(.defaultHigh, for: .vertical)
    listHeaderRow.setContentCompressionResistancePriority(.required, for: .vertical)
    listSep.setContentHuggingPriority(.required, for: .vertical)
    scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
    scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

    let addSep = makeSeparator()
    addSep.setContentHuggingPriority(.required, for: .vertical)

    customNameField = NSTextField(string: "")
    customNameField.placeholderString = L10n.t("prereg.manual_placeholder")
    customNameField.controlSize = .small
    customNameField.translatesAutoresizingMaskIntoConstraints = false

    let addBtn = NSButton(title: L10n.t("common.add"), target: self, action: #selector(addManualMcp))
    addBtn.bezelStyle = .rounded
    addBtn.controlSize = .small

    let addRow = NSStackView(views: [customNameField, addBtn])
    addRow.orientation = .horizontal
    addRow.alignment = .centerY
    addRow.spacing = 8
    addRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    addRow.setContentHuggingPriority(.defaultHigh, for: .vertical)
    addRow.setContentCompressionResistancePriority(.required, for: .vertical)
    addRow.translatesAutoresizingMaskIntoConstraints = false

    let listCardContent = NSView()
    listCardContent.translatesAutoresizingMaskIntoConstraints = false
    listCardContent.addSubview(listHeaderRow)
    listCardContent.addSubview(listSep)
    listCardContent.addSubview(scroll)
    listCardContent.addSubview(addSep)
    listCardContent.addSubview(addRow)
    NSLayoutConstraint.activate([
      listHeaderRow.topAnchor.constraint(equalTo: listCardContent.topAnchor),
      listHeaderRow.leadingAnchor.constraint(equalTo: listCardContent.leadingAnchor),
      listHeaderRow.trailingAnchor.constraint(equalTo: listCardContent.trailingAnchor),

      listSep.topAnchor.constraint(equalTo: listHeaderRow.bottomAnchor, constant: 8),
      listSep.leadingAnchor.constraint(equalTo: listCardContent.leadingAnchor),
      listSep.trailingAnchor.constraint(equalTo: listCardContent.trailingAnchor),

      scroll.topAnchor.constraint(equalTo: listSep.bottomAnchor, constant: 8),
      scroll.leadingAnchor.constraint(equalTo: listCardContent.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: listCardContent.trailingAnchor),

      addSep.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
      addSep.leadingAnchor.constraint(equalTo: listCardContent.leadingAnchor),
      addSep.trailingAnchor.constraint(equalTo: listCardContent.trailingAnchor),

      addRow.topAnchor.constraint(equalTo: addSep.bottomAnchor, constant: 8),
      addRow.leadingAnchor.constraint(equalTo: listCardContent.leadingAnchor),
      addRow.trailingAnchor.constraint(equalTo: listCardContent.trailingAnchor),
      addRow.bottomAnchor.constraint(equalTo: listCardContent.bottomAnchor),
    ])
    let listCard = makeGlassCard(content: listCardContent)

    topCard.setContentHuggingPriority(.defaultHigh, for: .vertical)
    topCard.setContentCompressionResistancePriority(.required, for: .vertical)
    listCard.setContentHuggingPriority(.defaultLow, for: .vertical)
    listCard.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

    addSubview(topCard)
    addSubview(listCard)
    NSLayoutConstraint.activate([
      topCard.topAnchor.constraint(equalTo: topAnchor),
      topCard.leadingAnchor.constraint(equalTo: leadingAnchor),
      topCard.trailingAnchor.constraint(equalTo: trailingAnchor),

      listCard.topAnchor.constraint(equalTo: topCard.bottomAnchor, constant: 12),
      listCard.leadingAnchor.constraint(equalTo: leadingAnchor),
      listCard.trailingAnchor.constraint(equalTo: trailingAnchor),
      listCard.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  private func makeSeparator() -> NSBox {
    let sep = NSBox()
    sep.boxType = .separator
    sep.translatesAutoresizingMaskIntoConstraints = false
    return sep
  }

  private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
  }

  private func makeScrollContainer(documentStack: NSStackView) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let clip = FlippedClipView()
    clip.drawsBackground = false
    scroll.contentView = clip
    scroll.documentView = documentStack

    NSLayoutConstraint.activate([
      documentStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      documentStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
      documentStack.topAnchor.constraint(equalTo: clip.topAnchor),
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 190),
    ])
    return scroll
  }

  // MARK: - Render Unified List

  func reloadUI() {
    let snap = store.snapshot()
    enabledSwitch.state = snap.enabled ? .on : .off
    modeSegment.selectedSegment = (snap.mode == .always) ? 1 : 0
    modeSegment.isEnabled = snap.enabled
    modeDescLabel.stringValue = (snap.mode == .always)
      ? L10n.t("prereg.mode.always_desc")
      : L10n.t("prereg.mode.smart_desc")
    modeDescLabel.textColor = snap.enabled ? .secondaryLabelColor : .tertiaryLabelColor

    let skillInstalled = GeminiSkillSyncer.installedSkillName() != nil
    shellSkillSwitch.state = snap.prefillShellSkill ? .on : .off
    shellSkillSwitch.isEnabled = snap.enabled
    shellSkillDescLabel.stringValue = skillInstalled
      ? L10n.t("prereg.prefill_shell_skill_desc")
      : L10n.t("prereg.prefill_shell_skill_not_synced")
    shellSkillDescLabel.textColor = snap.enabled
      ? (skillInstalled ? .secondaryLabelColor : .systemOrange)
      : .tertiaryLabelColor

    scanRemoteButton.isEnabled = !isScanningRemote
    scanRemoteButton.title = isScanningRemote ? L10n.t("prereg.scanning") : L10n.t("prereg.scan_remote")

    // Render immediately from cached discovery to keep main thread lock-free, then refresh async.
    rebuildUnifiedList(snap: snap, local: cachedLocalItems, remote: cachedRemoteItems)
    scanGeneration &+= 1
    let gen = scanGeneration
    McpDiscoveryScanner.scanGeminiCustomMcpsAsync(store: store) { [weak self] local, remote in
      guard let self = self, self.scanGeneration == gen else { return }
      let changed = (local != self.cachedLocalItems) || (remote != self.cachedRemoteItems)
      self.cachedLocalItems = local
      self.cachedRemoteItems = remote
      if changed {
        self.rebuildUnifiedList(snap: self.store.snapshot(), local: local, remote: remote)
      }
    }
  }

  private func rebuildUnifiedList(
    snap: McpPreregisterConfig,
    local: [DiscoveredMcpItem],
    remote: [DiscoveredMcpItem]
  ) {
    for view in listStack.arrangedSubviews {
      listStack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }

    let configuredMap: [String: McpPreregisterEntry] = Dictionary(
      snap.mcps.map { ($0.name.lowercased(), $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let discoveredKeys = Set(
      local.map { $0.name.lowercased() } + remote.map { $0.name.lowercased() }
    )
    let customOnly = snap.mcps.filter { !discoveredKeys.contains($0.name.lowercased()) }

    func addSectionHeader(_ title: String) {
      if !listStack.arrangedSubviews.isEmpty {
        let gap = NSView()
        gap.translatesAutoresizingMaskIntoConstraints = false
        gap.heightAnchor.constraint(equalToConstant: 4).isActive = true
        listStack.addArrangedSubview(gap)
      }
      let lbl = NSTextField(labelWithString: title)
      lbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
      lbl.textColor = .tertiaryLabelColor
      listStack.addArrangedSubview(lbl)
    }

    func addRow(name: String, entry: McpPreregisterEntry?, allowDelete: Bool) {
      let isOn = entry?.enabled ?? false
      let check = NSButton(checkboxWithTitle: name, target: self, action: #selector(toggleMcpRow(_:)))
      check.state = isOn ? .on : .off
      check.identifier = NSUserInterfaceItemIdentifier(name)
      check.font = NSFont.systemFont(ofSize: 13, weight: isOn ? .medium : .regular)
      check.alignment = .left
      check.setContentHuggingPriority(.defaultLow, for: .horizontal)
      check.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      check.translatesAutoresizingMaskIntoConstraints = false
      check.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true

      var rowViews: [NSView] = [check]

      if allowDelete {
        let delBtn = NSButton(title: "×", target: self, action: #selector(deleteCustomRow(_:)))
        delBtn.bezelStyle = .rounded
        delBtn.controlSize = .small
        delBtn.identifier = NSUserInterfaceItemIdentifier(name)
        delBtn.toolTip = L10n.t("common.remove")
        delBtn.setContentHuggingPriority(.required, for: .horizontal)
        delBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        rowViews.append(delBtn)
      }

      let row = NSStackView(views: rowViews)
      row.orientation = .horizontal
      row.distribution = .fill
      row.alignment = .centerY
      row.spacing = 6
      row.translatesAutoresizingMaskIntoConstraints = false
      listStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -8).isActive = true
    }

    addSectionHeader(L10n.t("prereg.section.local"))
    if local.isEmpty {
      let empty = NSTextField(labelWithString: L10n.t("prereg.empty.local"))
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      listStack.addArrangedSubview(empty)
    } else {
      for item in local {
        addRow(name: item.name, entry: configuredMap[item.name.lowercased()], allowDelete: false)
      }
    }

    addSectionHeader(L10n.t("prereg.section.remote"))
    if remote.isEmpty {
      let empty = NSTextField(labelWithString: L10n.t("prereg.empty.remote"))
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      listStack.addArrangedSubview(empty)
    } else {
      for item in remote {
        addRow(name: item.name, entry: configuredMap[item.name.lowercased()], allowDelete: false)
      }
    }

    if !customOnly.isEmpty {
      addSectionHeader(L10n.t("prereg.section.other"))
      for entry in customOnly {
        addRow(name: entry.name, entry: entry, allowDelete: true)
      }
    }
  }

  // MARK: - Actions

  @objc private func toggleGlobalEnabled() {
    store.setEnabled(enabledSwitch.state == .on)
    onChange()
    reloadUI()
  }

  @objc private func modeSegmentChanged(_ sender: NSSegmentedControl) {
    let mode: McpPreregisterMode = (sender.selectedSegment == 1) ? .always : .smart
    store.setMode(mode)
    onChange()
    reloadUI()
  }

  @objc private func togglePrefillShellSkill() {
    store.setPrefillShellSkill(shellSkillSwitch.state == .on)
    onChange()
    reloadUI()
  }

  @objc private func toggleMcpRow(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.setMcpEnabled(name: name, enabled: sender.state == .on)
    onChange()
    reloadUI()
  }

  @objc private func deleteCustomRow(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.removeMcp(name: name)
    onBanner(PanelBannerMessage(level: .success, text: L10n.f("prereg.removed_item", name), action: nil, autoDismissSeconds: 3.5))
    onChange()
    reloadUI()
  }

  @objc private func addManualMcp() {
    let cleaned = McpPreregisterStore.cleanMcpName(customNameField.stringValue)
    guard !cleaned.isEmpty else { return }
    store.addOrEnableMcp(name: cleaned)
    customNameField.stringValue = ""
    onBanner(PanelBannerMessage(level: .success, text: L10n.f("prereg.added_item", cleaned), action: nil, autoDismissSeconds: 3.5))
    onChange()
    reloadUI()
  }

  @objc private func scanRemoteMcps() {
    guard !isScanningRemote else { return }
    guard AXIsProcessTrusted() else {
      onBanner(PanelBannerMessage(level: .warning, text: L10n.t("prereg.need_ax_scan"), action: .requestAccessibility))
      return
    }
    let geminiState = geminiStateProvider()
    if !geminiState.isReady {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: geminiState.blockingMessage ?? L10n.t("ax.block.not_running"),
        action: geminiState.actionTitle != nil ? .openGemini : nil
      ))
      return
    }
    isScanningRemote = true
    onBanner(PanelBannerMessage(level: .info, text: L10n.t("prereg.scanning_banner"), action: nil))
    reloadUI()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = RemoteMcpSyncer.discoverRemoteMcps()
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isScanningRemote = false
        if result.ok {
          self.onBanner(PanelBannerMessage(level: .success, text: result.message, action: nil, autoDismissSeconds: 4.0))
        } else {
          let action: PanelBannerAction? = !self.geminiStateProvider().isReady ? .openGemini : nil
          self.onBanner(PanelBannerMessage(level: .error, text: L10n.f("prereg.scan_failed", result.message), action: action))
        }
        self.onChange()
        self.reloadUI()
        self.onRequestBringToFront()
      }
    }
  }
}
