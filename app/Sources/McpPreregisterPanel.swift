import AppKit
import ApplicationServices
import Foundation
import SQLite3

// MARK: - Local & Remote MCP Discovery

struct DiscoveredMcpItem: Equatable {
  enum Kind: String {
    case local = "本地"
    case remote = "远端"
  }

  let name: String
  let kind: Kind
  let source: String
}

enum McpDiscoveryScanner {
  private static func dataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  static func scanLocalAndCached(store: McpPreregisterStore = .shared) -> (local: [DiscoveredMcpItem], remote: [DiscoveredMcpItem]) {
    var localItems: [DiscoveredMcpItem] = []
    var remoteItems: [DiscoveredMcpItem] = []
    var seenLocal = Set<String>()
    var seenRemote = Set<String>()

    func appendLocal(_ name: String, source: String) {
      let clean = McpPreregisterStore.cleanMcpName(name)
      guard !clean.isEmpty else { return }
      let key = clean.lowercased()
      if seenLocal.insert(key).inserted {
        localItems.append(DiscoveredMcpItem(name: clean, kind: .local, source: source))
      }
    }

    func appendRemote(_ name: String, source: String) {
      let clean = McpPreregisterStore.cleanMcpName(name)
      guard !clean.isEmpty else { return }
      let key = clean.lowercased()
      if seenRemote.insert(key).inserted {
        remoteItems.append(DiscoveredMcpItem(name: clean, kind: .remote, source: source))
      }
    }

    // 1. Gemini Mac App local SwiftData store (custom non-bundled local MCP servers).
    let storePath = NSHomeDirectory() + "/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store"
    for name in readGeminiLocalStoreNames(path: storePath) {
      appendLocal(name, source: "Gemini 本地")
    }

    // 2. ~/.gemini/config/mcp_config.json (project/global CLI MCP servers).
    let mcpCfgPath = NSHomeDirectory() + "/.gemini/config/mcp_config.json"
    for (name, isRemote) in readMcpConfigJsonEntries(path: mcpCfgPath) {
      if isRemote {
        appendRemote(name, source: "mcp_config.json")
      } else {
        appendLocal(name, source: "mcp_config.json")
      }
    }

    // 3. Cached remote Cloud MCP connectors discovered from Gemini's Connected Apps UI.
    let snap = store.snapshot()
    for name in snap.discoveredRemoteMcps {
      appendRemote(name, source: "Gemini 远端")
    }

    // 4. Local remote tunnel bridge (always offer as a quick remote candidate if configured or running).
    let remoteStateURL = dataDirURL().appendingPathComponent("remote-state.json")
    let remoteCfgURL = dataDirURL().appendingPathComponent("remote-config.json")
    if FileManager.default.fileExists(atPath: remoteStateURL.path)
        || FileManager.default.fileExists(atPath: remoteCfgURL.path) {
      appendRemote("Gemini Shell Bridge Remote", source: "GSB 隧道")
    }

    return (localItems, remoteItems)
  }

  private static func readGeminiLocalStoreNames(path: String) -> [String] {
    guard FileManager.default.fileExists(atPath: path) else { return [] }
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
    guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let handle = db else {
      if let d = db { sqlite3_close(d) }
      return []
    }
    defer { sqlite3_close(handle) }
    sqlite3_busy_timeout(handle, 500)

    let sql = """
      SELECT ZNAME, ZID
        FROM ZPERSISTENTCUSTOMLOCALMCPSERVER
       WHERE COALESCE(ZISBUNDLED, 0) = 0
       ORDER BY Z_PK ASC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
      return []
    }
    defer { sqlite3_finalize(s) }

    var results: [String] = []
    while sqlite3_step(s) == SQLITE_ROW {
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
    }
    return results
  }

  private static func readMcpConfigJsonEntries(path: String) -> [(name: String, isRemote: Bool)] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return []
    }
    let servers = (root["mcpServers"] as? [String: Any]) ?? root
    var entries: [(String, Bool)] = []
    for key in servers.keys.sorted() {
      guard let def = servers[key] as? [String: Any] else { continue }
      let hasUrl = (def["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      let hasServerUrl = (def["serverUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      entries.append((key, hasUrl || hasServerUrl))
    }
    return entries
  }
}

// MARK: - Native Menu-Bar Floating Manager Panel

final class McpPreregisterPanelController: NSObject, NSWindowDelegate {
  private let store: McpPreregisterStore
  private let onChange: () -> Void
  private let isTapActiveProvider: () -> Bool

  private var window: NSWindow?
  private var enabledCheck: NSButton!
  private var modeSegment: NSSegmentedControl!
  private var statusLabel: NSTextField!
  private var scanRemoteButton: NSButton!
  private var configuredStack: NSStackView!
  private var discoveredStack: NSStackView!
  private var customNameField: NSTextField!

  private var isScanningRemote = false
  private var lastScanNotice: String?

  init(
    store: McpPreregisterStore = .shared,
    isTapActiveProvider: @escaping () -> Bool,
    onChange: @escaping () -> Void
  ) {
    self.store = store
    self.isTapActiveProvider = isTapActiveProvider
    self.onChange = onChange
    super.init()
  }

  func show() {
    if window == nil {
      buildWindow()
    }
    reloadUI()
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  private func buildWindow() {
    let win = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
      styleMask: [.titled, .closable, .resizable, .utilityWindow],
      backing: .buffered,
      defer: false
    )
    win.title = "MCP 自动预注册管理"
    win.minSize = NSSize(width: 460, height: 480)
    win.isFloatingPanel = false
    win.isReleasedWhenClosed = false
    win.center()
    win.delegate = self

    let root = NSView(frame: win.contentRect(forFrameRect: win.frame))
    root.translatesAutoresizingMaskIntoConstraints = false
    win.contentView = root

    // Header & controls
    let titleLabel = NSTextField(labelWithString: "MCP 自动预注册管理（Epoch 模型）")
    titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    enabledCheck = NSButton(checkboxWithTitle: "启用自动预注册", target: self, action: #selector(toggleGlobalEnabled))
    enabledCheck.translatesAutoresizingMaskIntoConstraints = false

    modeSegment = NSSegmentedControl(
      labels: ["发送前静默注入（推荐）", "新任务空框提前预填"],
      trackingMode: .selectOne,
      target: self,
      action: #selector(changeMode)
    )
    modeSegment.translatesAutoresizingMaskIntoConstraints = false

    statusLabel = NSTextField(labelWithString: "")
    statusLabel.font = NSFont.systemFont(ofSize: 11.5)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.lineBreakMode = .byTruncatingTail
    statusLabel.translatesAutoresizingMaskIntoConstraints = false

    let bumpAllBtn = NSButton(title: "升级全部 Epoch", target: self, action: #selector(bumpAllEpochs))
    bumpAllBtn.bezelStyle = .rounded
    bumpAllBtn.controlSize = .small
    bumpAllBtn.translatesAutoresizingMaskIntoConstraints = false

    let headerTop = NSStackView(views: [titleLabel, NSView(), enabledCheck])
    headerTop.orientation = .horizontal
    headerTop.alignment = .centerY
    headerTop.translatesAutoresizingMaskIntoConstraints = false

    let modeRow = NSStackView(views: [modeSegment, NSView(), bumpAllBtn])
    modeRow.orientation = .horizontal
    modeRow.alignment = .centerY
    modeRow.translatesAutoresizingMaskIntoConstraints = false

    // Section 1: Configured pre-registered MCPs
    let cfgHeader = NSTextField(labelWithString: "已加入预注册列表（按会话 ID + Epoch 自动记账）")
    cfgHeader.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    cfgHeader.translatesAutoresizingMaskIntoConstraints = false

    configuredStack = makeVerticalStack()
    let cfgScroll = makeScrollContainer(documentStack: configuredStack, minHeight: 130)

    // Section 2: Discovered local & remote MCPs
    let discHeader = NSTextField(labelWithString: "扫描发现的 MCP（一键 +/- 加入或移出预注册）")
    discHeader.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    discHeader.translatesAutoresizingMaskIntoConstraints = false

    let refreshLocalBtn = NSButton(title: "刷新本地", target: self, action: #selector(refreshLocal))
    refreshLocalBtn.bezelStyle = .rounded
    refreshLocalBtn.controlSize = .small

    scanRemoteButton = NSButton(title: "扫描 Gemini 远端", target: self, action: #selector(scanRemoteMcps))
    scanRemoteButton.bezelStyle = .rounded
    scanRemoteButton.controlSize = .small

    let discHeaderRow = NSStackView(views: [discHeader, NSView(), refreshLocalBtn, scanRemoteButton])
    discHeaderRow.orientation = .horizontal
    discHeaderRow.alignment = .centerY
    discHeaderRow.spacing = 6
    discHeaderRow.translatesAutoresizingMaskIntoConstraints = false

    discoveredStack = makeVerticalStack()
    let discScroll = makeScrollContainer(documentStack: discoveredStack, minHeight: 190)

    // Footer: manual add + open config
    customNameField = NSTextField(string: "")
    customNameField.placeholderString = "手动输入 MCP 显示名（如 Keenable Web Search）"
    customNameField.translatesAutoresizingMaskIntoConstraints = false

    let addBtn = NSButton(title: "+ 添加", target: self, action: #selector(addManualMcp))
    addBtn.bezelStyle = .rounded
    addBtn.keyEquivalent = "\r"

    let openJsonBtn = NSButton(title: "打开配置 JSON", target: self, action: #selector(openConfigJson))
    openJsonBtn.bezelStyle = .rounded

    let footerRow = NSStackView(views: [customNameField, addBtn, openJsonBtn])
    footerRow.orientation = .horizontal
    footerRow.alignment = .centerY
    footerRow.spacing = 8
    footerRow.translatesAutoresizingMaskIntoConstraints = false

    let mainStack = NSStackView(views: [
      headerTop,
      modeRow,
      statusLabel,
      makeSeparator(),
      cfgHeader,
      cfgScroll,
      discHeaderRow,
      discScroll,
      makeSeparator(),
      footerRow,
    ])
    mainStack.orientation = .vertical
    mainStack.alignment = .leading
    mainStack.spacing = 10
    mainStack.translatesAutoresizingMaskIntoConstraints = false

    root.addSubview(mainStack)
    NSLayoutConstraint.activate([
      mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
      mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

      headerTop.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      modeRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      statusLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      cfgScroll.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      cfgScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
      discHeaderRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      discScroll.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      discScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
      footerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
    ])

    self.window = win
  }

  private func makeSeparator() -> NSBox {
    let sep = NSBox()
    sep.boxType = .separator
    sep.translatesAutoresizingMaskIntoConstraints = false
    return sep
  }

  private func makeVerticalStack() -> NSStackView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
  }

  private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
  }

  private func makeScrollContainer(documentStack: NSStackView, minHeight: CGFloat) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .bezelBorder
    scroll.drawsBackground = true
    scroll.backgroundColor = NSColor.controlBackgroundColor
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let clip = FlippedClipView()
    clip.drawsBackground = false
    scroll.contentView = clip
    scroll.documentView = documentStack

    NSLayoutConstraint.activate([
      documentStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      documentStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
      documentStack.topAnchor.constraint(equalTo: clip.topAnchor),
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),
    ])
    return scroll
  }

  // MARK: - Reload UI

  func reloadUI() {
    guard window != nil else { return }
    let snap = store.snapshot()
    enabledCheck.state = snap.enabled ? .on : .off
    modeSegment.selectedSegment = snap.mode == .onSend ? 0 : 1

    let tapStatus = isTapActiveProvider() ? "EventTap 已激活" : "空框预填回退"
    var statusParts = [
      "当前状态：\(snap.enabled ? tapStatus : "已暂停")",
      "已记账 \(snap.conversations.count) 个会话",
    ]
    if let notice = lastScanNotice, !notice.isEmpty {
      statusParts.append(notice)
    }
    statusLabel.stringValue = statusParts.joined(separator: "  ·  ")

    scanRemoteButton.isEnabled = !isScanningRemote && AXIsProcessTrusted()
    scanRemoteButton.title = isScanningRemote ? "扫描远端中…" : "扫描 Gemini 远端"

    let discovered = McpDiscoveryScanner.scanLocalAndCached(store: store)
    let remoteSet = Set(discovered.remote.map { $0.name.lowercased() })
    let localSet = Set(discovered.local.map { $0.name.lowercased() })

    rebuildConfiguredRows(snap: snap, localSet: localSet, remoteSet: remoteSet)
    rebuildDiscoveredRows(snap: snap, local: discovered.local, remote: discovered.remote)
  }

  private func clearStack(_ stack: NSStackView) {
    for view in stack.arrangedSubviews {
      stack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
  }

  private func rebuildConfiguredRows(
    snap: McpPreregisterConfig,
    localSet: Set<String>,
    remoteSet: Set<String>
  ) {
    clearStack(configuredStack)
    if snap.mcps.isEmpty {
      let empty = NSTextField(labelWithString: "暂无已配置的预注册 MCP，请从下方扫描列表中点「+ 加入」或手动添加。")
      empty.font = NSFont.systemFont(ofSize: 12)
      empty.textColor = .secondaryLabelColor
      configuredStack.addArrangedSubview(empty)
      return
    }

    for entry in snap.mcps {
      let key = entry.name.lowercased()
      let tagText: String
      if remoteSet.contains(key) || key.contains("remote") {
        tagText = "远端"
      } else if localSet.contains(key) {
        tagText = "本地"
      } else {
        tagText = "自定义"
      }

      let check = NSButton(checkboxWithTitle: "@\(entry.name)", target: self, action: #selector(toggleEntryEnabled(_:)))
      check.state = entry.enabled ? .on : .off
      check.identifier = NSUserInterfaceItemIdentifier(entry.name)
      check.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)

      let badge = NSTextField(labelWithString: "[\(tagText) · v\(entry.epoch)]")
      badge.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
      badge.textColor = .secondaryLabelColor

      let bumpBtn = NSButton(title: "v+1", target: self, action: #selector(bumpSingleEpoch(_:)))
      bumpBtn.bezelStyle = .rounded
      bumpBtn.controlSize = .small
      bumpBtn.toolTip = "升级该 MCP 的 Epoch，老会话下轮发消息将自动重新预注册"
      bumpBtn.identifier = NSUserInterfaceItemIdentifier(entry.name)

      let removeBtn = NSButton(title: "−", target: self, action: #selector(removeEntry(_:)))
      removeBtn.bezelStyle = .rounded
      removeBtn.controlSize = .small
      removeBtn.toolTip = "从预注册列表中移除"
      removeBtn.identifier = NSUserInterfaceItemIdentifier(entry.name)

      let row = NSStackView(views: [check, badge, NSView(), bumpBtn, removeBtn])
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 6
      row.translatesAutoresizingMaskIntoConstraints = false
      configuredStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: configuredStack.widthAnchor, constant: -20).isActive = true
    }
  }

  private func rebuildDiscoveredRows(
    snap: McpPreregisterConfig,
    local: [DiscoveredMcpItem],
    remote: [DiscoveredMcpItem]
  ) {
    clearStack(discoveredStack)
    let configuredMap: [String: McpPreregisterEntry] = Dictionary(
      uniqueKeysWithValues: snap.mcps.map { ($0.name.lowercased(), $0) }
    )

    func appendSection(title: String, items: [DiscoveredMcpItem], emptyHint: String) {
      let hdr = NSTextField(labelWithString: title)
      hdr.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
      hdr.textColor = .secondaryLabelColor
      discoveredStack.addArrangedSubview(hdr)

      if items.isEmpty {
        let hint = NSTextField(labelWithString: emptyHint)
        hint.font = NSFont.systemFont(ofSize: 11.5)
        hint.textColor = .tertiaryLabelColor
        discoveredStack.addArrangedSubview(hint)
        return
      }

      for item in items {
        let key = item.name.lowercased()
        let existing = configuredMap[key]
        let isAdded = existing != nil

        let nameLabel = NSTextField(labelWithString: "@\(item.name)")
        nameLabel.font = NSFont.systemFont(ofSize: 12.5)
        nameLabel.lineBreakMode = .byTruncatingTail

        let srcLabel = NSTextField(labelWithString: "(\(item.source))")
        srcLabel.font = NSFont.systemFont(ofSize: 11)
        srcLabel.textColor = .secondaryLabelColor

        let actionBtn: NSButton
        if isAdded {
          actionBtn = NSButton(title: "− 移出", target: self, action: #selector(removeEntry(_:)))
        } else {
          actionBtn = NSButton(title: "+ 加入", target: self, action: #selector(addDiscoveredEntry(_:)))
        }
        actionBtn.bezelStyle = .rounded
        actionBtn.controlSize = .small
        actionBtn.identifier = NSUserInterfaceItemIdentifier(item.name)

        let row = NSStackView(views: [nameLabel, srcLabel, NSView(), actionBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        discoveredStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: discoveredStack.widthAnchor, constant: -20).isActive = true
      }
    }

    appendSection(
      title: "本地 MCP（自动读取 Gemini 本地库 & mcp_config.json）",
      items: local,
      emptyHint: "未检测到自定义本地 MCP。"
    )

    let spacer = NSView()
    spacer.translatesAutoresizingMaskIntoConstraints = false
    spacer.heightAnchor.constraint(equalToConstant: 4).isActive = true
    discoveredStack.addArrangedSubview(spacer)

    appendSection(
      title: "远端 MCP（来自 Gemini 关联应用扫描缓存 & 隧道配置）",
      items: remote,
      emptyHint: "暂未缓存远端 MCP，请点击右上角「扫描 Gemini 远端」拉取列表。"
    )
  }

  // MARK: - Actions

  @objc private func toggleGlobalEnabled() {
    store.setEnabled(enabledCheck.state == .on)
    onChange()
    reloadUI()
  }

  @objc private func changeMode() {
    let mode: McpPreregisterMode = modeSegment.selectedSegment == 0 ? .onSend : .prefill
    store.setMode(mode)
    onChange()
    reloadUI()
  }

  @objc private func bumpAllEpochs() {
    store.bumpAllEpochs()
    lastScanNotice = "已升级全部 Epoch"
    onChange()
    reloadUI()
  }

  @objc private func toggleEntryEnabled(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.toggleMcp(name: name)
    onChange()
    reloadUI()
  }

  @objc private func bumpSingleEpoch(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    if let v = store.bumpEpochIfConfigured(name: name) {
      lastScanNotice = "@\(name) 已升至 v\(v)"
    }
    onChange()
    reloadUI()
  }

  @objc private func addDiscoveredEntry(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.addOrEnableMcp(name: name)
    lastScanNotice = "已加入 @\(name)"
    onChange()
    reloadUI()
  }

  @objc private func removeEntry(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.removeMcp(name: name)
    lastScanNotice = "已移出 @\(name)"
    onChange()
    reloadUI()
  }

  @objc private func addManualMcp() {
    let cleaned = McpPreregisterStore.cleanMcpName(customNameField.stringValue)
    guard !cleaned.isEmpty else { return }
    store.addOrEnableMcp(name: cleaned)
    customNameField.stringValue = ""
    lastScanNotice = "已添加 @\(cleaned)"
    onChange()
    reloadUI()
  }

  @objc private func refreshLocal() {
    lastScanNotice = "已刷新本地 MCP"
    reloadUI()
  }

  @objc private func scanRemoteMcps() {
    guard !isScanningRemote else { return }
    isScanningRemote = true
    lastScanNotice = "正在扫描 Gemini 关联应用中的远端 MCP…"
    reloadUI()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = RemoteMcpSyncer.discoverRemoteMcps()
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isScanningRemote = false
        self.lastScanNotice = result.ok ? result.message : "扫描失败：\(result.message)"
        self.onChange()
        self.reloadUI()
        NSApp.activate()
        self.window?.makeKeyAndOrderFront(nil)
      }
    }
  }

  @objc private func openConfigJson() {
    _ = store.snapshot()
    NSWorkspace.shared.open(store.fileURL)
  }
}
