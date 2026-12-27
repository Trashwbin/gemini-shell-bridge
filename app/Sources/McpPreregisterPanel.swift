import AppKit
import ApplicationServices
import CryptoKit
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
  private static let mtimeLock = NSLock()
  private static var lastCheckedStoreMtime: Date?
  private static var isSyncingLocal = false

  private static func dataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  /// Zero-overhead mtime-gated watcher: when Gemini's local MCP store changes (e.g. after `gsb install`
  /// updates tool schemas/commands), automatically sync fingerprints on a background serial queue
  /// and bump epochs on changed MCPs. Only updates `lastCheckedStoreMtime` when SQLite read succeeds.
  static func syncLocalFingerprintsIfChanged(store: McpPreregisterStore = .shared, force: Bool = false) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: localStorePath) else { return }
    let attrs = try? fm.attributesOfItem(atPath: localStorePath)
    let walAttrs = try? fm.attributesOfItem(atPath: localStorePath + "-wal")
    let mainMtime = attrs?[.modificationDate] as? Date ?? .distantPast
    let walMtime = walAttrs?[.modificationDate] as? Date ?? .distantPast
    let newest = max(mainMtime, walMtime)

    mtimeLock.lock()
    if isSyncingLocal || (!force && lastCheckedStoreMtime != nil && newest <= lastCheckedStoreMtime!) {
      mtimeLock.unlock()
      return
    }
    isSyncingLocal = true
    mtimeLock.unlock()

    ioQueue.async {
      defer {
        mtimeLock.lock()
        isSyncingLocal = false
        mtimeLock.unlock()
      }
      let res = readGeminiLocalStoreRows(path: localStorePath)
      guard res.ok else { return }
      mtimeLock.lock()
      lastCheckedStoreMtime = newest
      mtimeLock.unlock()
      var fps: [String: String] = [:]
      for row in res.rows {
        fps[row.name] = row.fingerprint
      }
      store.syncFingerprints(fps)
    }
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

    let localRes = readGeminiLocalStoreRows(path: localStorePath)
    if localRes.ok {
      var localFps: [String: String] = [:]
      for row in localRes.rows {
        appendLocal(row.name)
        localFps[row.name] = row.fingerprint
      }
      store.syncFingerprints(localFps)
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

  private static func readGeminiLocalStoreRows(
    path: String
  ) -> (ok: Bool, rows: [(name: String, fingerprint: String)]) {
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
      SELECT ZNAME, ZID, ZCOMMAND, ZSUPPORTEDOPERATIONSDATA
        FROM ZPERSISTENTCUSTOMLOCALMCPSERVER
       WHERE COALESCE(ZISBUNDLED, 0) = 0
       ORDER BY Z_PK ASC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
      return (false, [])
    }
    defer { sqlite3_finalize(s) }

    var results: [(String, String)] = []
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
        let cmdStr: String = {
          if let ptr = sqlite3_column_text(s, 2) {
            return String(cString: ptr)
          }
          return ""
        }()
        var payload = Data("local|\(idStr)|\(cmdStr)|".utf8)
        if let blob = sqlite3_column_blob(s, 3) {
          let len = Int(sqlite3_column_bytes(s, 3))
          if len > 0 {
            payload.append(Data(bytes: blob, count: len))
          }
        }
        let digest = SHA256.hash(data: payload).prefix(8).map { String(format: "%02x", $0) }.joined()
        let picked = !nameStr.isEmpty ? nameStr : idStr
        if !picked.isEmpty {
          results.append((picked, "local:\(digest)"))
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
  private let isTapActiveProvider: () -> Bool
  private let geminiStateProvider: () -> GeminiAppState
  private let onBanner: (PanelBannerMessage) -> Void
  private let onRequestBringToFront: () -> Void

  private var enabledSwitch: NSSwitch!
  private var modeSegment: NSSegmentedControl!
  private var scanRemoteButton: NSButton!
  private var listStack: NSStackView!
  private var customNameField: NSTextField!
  private var footerStatusLabel: NSTextField!

  private var isScanningRemote = false
  private var cachedLocalItems: [DiscoveredMcpItem] = []
  private var cachedRemoteItems: [DiscoveredMcpItem] = []
  private var scanGeneration: Int = 0

  init(
    store: McpPreregisterStore = .shared,
    isTapActiveProvider: @escaping () -> Bool,
    geminiStateProvider: @escaping () -> GeminiAppState,
    onBanner: @escaping (PanelBannerMessage) -> Void,
    onChange: @escaping () -> Void,
    onRequestBringToFront: @escaping () -> Void
  ) {
    self.store = store
    self.isTapActiveProvider = isTapActiveProvider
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
    // Top card: enable switch + mode segment
    let enableLabel = NSTextField(labelWithString: "自动预注册")
    enableLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)

    enabledSwitch = NSSwitch()
    enabledSwitch.controlSize = .small
    enabledSwitch.target = self
    enabledSwitch.action = #selector(toggleGlobalEnabled)

    modeSegment = NSSegmentedControl(
      labels: ["每次发送", "仅首次", "空框预填"],
      trackingMode: .selectOne,
      target: self,
      action: #selector(onChangePreregisterMode)
    )
    modeSegment.controlSize = .small

    let topSpacer = NSView()
    topSpacer.translatesAutoresizingMaskIntoConstraints = false
    topSpacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
    topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let topRow = NSStackView(views: [enableLabel, enabledSwitch, topSpacer, modeSegment])
    topRow.orientation = .horizontal
    topRow.alignment = .centerY
    topRow.spacing = 8
    topRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    topRow.translatesAutoresizingMaskIntoConstraints = false
    let topCard = makeGlassCard(content: topRow)

    // Middle glass card: section header + single scan button + transparent scroll list
    let listTitle = NSTextField(labelWithString: "Gemini 自定义 MCP")
    listTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    listTitle.textColor = .secondaryLabelColor

    scanRemoteButton = NSButton(title: "扫描远端", target: self, action: #selector(scanRemoteMcps))
    scanRemoteButton.bezelStyle = .rounded
    scanRemoteButton.controlSize = .small
    scanRemoteButton.toolTip = "从 Gemini「自定义 → 关联应用」拉取远端 MCP 列表"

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

    let listCardContent = NSView()
    listCardContent.translatesAutoresizingMaskIntoConstraints = false
    listCardContent.addSubview(listHeaderRow)
    listCardContent.addSubview(listSep)
    listCardContent.addSubview(scroll)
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
      scroll.bottomAnchor.constraint(equalTo: listCardContent.bottomAnchor),
    ])
    let listCard = makeGlassCard(content: listCardContent)

    // Manual add row
    customNameField = NSTextField(string: "")
    customNameField.placeholderString = "手动添加 MCP 名称"
    customNameField.controlSize = .regular
    customNameField.translatesAutoresizingMaskIntoConstraints = false

    let addBtn = NSButton(title: "添加", target: self, action: #selector(addManualMcp))
    addBtn.bezelStyle = .rounded

    let addRow = NSStackView(views: [customNameField, addBtn])
    addRow.orientation = .horizontal
    addRow.alignment = .centerY
    addRow.spacing = 8
    addRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    addRow.setContentHuggingPriority(.defaultHigh, for: .vertical)
    addRow.setContentCompressionResistancePriority(.required, for: .vertical)
    addRow.translatesAutoresizingMaskIntoConstraints = false

    // Compact footer: status only
    footerStatusLabel = NSTextField(labelWithString: "")
    footerStatusLabel.font = NSFont.systemFont(ofSize: 11)
    footerStatusLabel.textColor = .secondaryLabelColor
    footerStatusLabel.lineBreakMode = .byTruncatingTail
    footerStatusLabel.setContentHuggingPriority(.defaultHigh, for: .vertical)
    footerStatusLabel.setContentCompressionResistancePriority(.required, for: .vertical)
    footerStatusLabel.translatesAutoresizingMaskIntoConstraints = false

    topCard.setContentHuggingPriority(.defaultHigh, for: .vertical)
    topCard.setContentCompressionResistancePriority(.required, for: .vertical)
    listCard.setContentHuggingPriority(.defaultLow, for: .vertical)
    listCard.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

    addSubview(topCard)
    addSubview(listCard)
    addSubview(addRow)
    addSubview(footerStatusLabel)
    NSLayoutConstraint.activate([
      topCard.topAnchor.constraint(equalTo: topAnchor),
      topCard.leadingAnchor.constraint(equalTo: leadingAnchor),
      topCard.trailingAnchor.constraint(equalTo: trailingAnchor),

      listCard.topAnchor.constraint(equalTo: topCard.bottomAnchor, constant: 12),
      listCard.leadingAnchor.constraint(equalTo: leadingAnchor),
      listCard.trailingAnchor.constraint(equalTo: trailingAnchor),

      addRow.topAnchor.constraint(equalTo: listCard.bottomAnchor, constant: 12),
      addRow.leadingAnchor.constraint(equalTo: leadingAnchor),
      addRow.trailingAnchor.constraint(equalTo: trailingAnchor),

      footerStatusLabel.topAnchor.constraint(equalTo: addRow.bottomAnchor, constant: 10),
      footerStatusLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
      footerStatusLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
      footerStatusLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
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
    switch snap.mode {
    case .everySend: modeSegment.selectedSegment = 0
    case .onSend: modeSegment.selectedSegment = 1
    case .prefill: modeSegment.selectedSegment = 2
    }
    modeSegment.isEnabled = snap.enabled

    scanRemoteButton.isEnabled = !isScanningRemote
    scanRemoteButton.title = isScanningRemote ? "扫描中…" : "扫描远端"

    if !snap.enabled {
      footerStatusLabel.stringValue = "已暂停"
    } else if snap.mode.usesSendInterceptor && !isTapActiveProvider() {
      footerStatusLabel.stringValue = "空框预填回退 · \(snap.conversations.count) 个会话"
    } else if snap.mode == .everySend {
      footerStatusLabel.stringValue = "每次发送末尾自动附带（防压缩掉挂载）"
    } else {
      footerStatusLabel.stringValue = "已记录 \(snap.conversations.count) 个会话"
    }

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
        delBtn.toolTip = "移除"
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

    addSectionHeader("本地")
    if local.isEmpty {
      let empty = NSTextField(labelWithString: "未检测到 Gemini 本地自定义 MCP")
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      listStack.addArrangedSubview(empty)
    } else {
      for item in local {
        addRow(name: item.name, entry: configuredMap[item.name.lowercased()], allowDelete: false)
      }
    }

    addSectionHeader("远端")
    if remote.isEmpty {
      let empty = NSTextField(labelWithString: "点击右上角「扫描远端」获取列表")
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      listStack.addArrangedSubview(empty)
    } else {
      for item in remote {
        addRow(name: item.name, entry: configuredMap[item.name.lowercased()], allowDelete: false)
      }
    }

    if !customOnly.isEmpty {
      addSectionHeader("其他")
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

  @objc private func onChangePreregisterMode() {
    let mode: McpPreregisterMode
    switch modeSegment.selectedSegment {
    case 0: mode = .everySend
    case 1: mode = .onSend
    default: mode = .prefill
    }
    store.setMode(mode)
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
    onBanner(PanelBannerMessage(level: .success, text: "已删除 \(name)", action: nil, autoDismissSeconds: 3.5))
    onChange()
    reloadUI()
  }

  @objc private func addManualMcp() {
    let cleaned = McpPreregisterStore.cleanMcpName(customNameField.stringValue)
    guard !cleaned.isEmpty else { return }
    store.addOrEnableMcp(name: cleaned)
    customNameField.stringValue = ""
    onBanner(PanelBannerMessage(level: .success, text: "已添加 \(cleaned)", action: nil, autoDismissSeconds: 3.5))
    onChange()
    reloadUI()
  }

  @objc private func scanRemoteMcps() {
    guard !isScanningRemote else { return }
    guard AXIsProcessTrusted() else {
      onBanner(PanelBannerMessage(level: .warning, text: "需要辅助功能权限才能扫描远端 MCP", action: .requestAccessibility))
      return
    }
    let geminiState = geminiStateProvider()
    if !geminiState.isReady {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: geminiState.blockingMessage ?? "Gemini 桌面端未运行",
        action: geminiState.actionTitle != nil ? .openGemini : nil
      ))
      return
    }
    isScanningRemote = true
    onBanner(PanelBannerMessage(level: .info, text: "正在扫描远端 MCP…", action: nil))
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
          self.onBanner(PanelBannerMessage(level: .error, text: "扫描失败：\(result.message)", action: action))
        }
        self.onChange()
        self.reloadUI()
        self.onRequestBringToFront()
      }
    }
  }
}
