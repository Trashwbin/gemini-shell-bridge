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

  /// Zero-overhead mtime-gated watcher: when Gemini's local MCP store changes (e.g. after `./gemini install`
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

// MARK: - Minimal Native MCP Pre-Registration Manager Panel

final class McpPreregisterPanelController: NSObject, NSWindowDelegate {
  private let store: McpPreregisterStore
  private let onChange: () -> Void
  private let isTapActiveProvider: () -> Bool

  private var window: NSWindow?
  private var enabledSwitch: NSSwitch!
  private var modeSegment: NSSegmentedControl!
  private var scanRemoteButton: NSButton!
  private var listStack: NSStackView!
  private var customNameField: NSTextField!
  private var footerStatusLabel: NSTextField!

  private var isScanningRemote = false
  private var noticeText: String?
  private var cachedLocalItems: [DiscoveredMcpItem] = []
  private var cachedRemoteItems: [DiscoveredMcpItem] = []
  private var scanGeneration: Int = 0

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
      contentRect: NSRect(x: 0, y: 0, width: 420, height: 440),
      styleMask: [.titled, .closable, .resizable, .utilityWindow],
      backing: .buffered,
      defer: false
    )
    win.title = "MCP 预注册"
    win.minSize = NSSize(width: 380, height: 360)
    win.isFloatingPanel = false
    win.isReleasedWhenClosed = false
    win.center()
    win.delegate = self

    let root = NSView(frame: win.contentRect(forFrameRect: win.frame))
    win.contentView = root

    // Top bar: enable switch + mode segment
    let enableLabel = NSTextField(labelWithString: "自动预注册")
    enableLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    enabledSwitch = NSSwitch()
    enabledSwitch.controlSize = .small
    enabledSwitch.target = self
    enabledSwitch.action = #selector(toggleGlobalEnabled)

    modeSegment = NSSegmentedControl(
      labels: ["发送时注入", "空框预填"],
      trackingMode: .selectOne,
      target: self,
      action: #selector(changeMode)
    )
    modeSegment.controlSize = .small

    let topRow = NSStackView(views: [enableLabel, enabledSwitch, NSView(), modeSegment])
    topRow.orientation = .horizontal
    topRow.alignment = .centerY
    topRow.spacing = 8
    topRow.translatesAutoresizingMaskIntoConstraints = false

    // Section header + single scan button
    let listTitle = NSTextField(labelWithString: "Gemini 自定义 MCP")
    listTitle.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    listTitle.textColor = .secondaryLabelColor

    scanRemoteButton = NSButton(title: "扫描远端", target: self, action: #selector(scanRemoteMcps))
    scanRemoteButton.bezelStyle = .rounded
    scanRemoteButton.controlSize = .small
    scanRemoteButton.toolTip = "从 Gemini「自定义 → 关联应用」拉取远端 MCP 列表"

    let listHeaderRow = NSStackView(views: [listTitle, NSView(), scanRemoteButton])
    listHeaderRow.orientation = .horizontal
    listHeaderRow.alignment = .centerY
    listHeaderRow.translatesAutoresizingMaskIntoConstraints = false

    // Unified single list
    listStack = NSStackView()
    listStack.orientation = .vertical
    listStack.alignment = .leading
    listStack.spacing = 6
    listStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
    listStack.translatesAutoresizingMaskIntoConstraints = false

    let scroll = makeScrollContainer(documentStack: listStack)

    // Manual add row
    customNameField = NSTextField(string: "")
    customNameField.placeholderString = "手动添加 MCP 名称"
    customNameField.controlSize = .regular
    customNameField.translatesAutoresizingMaskIntoConstraints = false

    let addBtn = NSButton(title: "添加", target: self, action: #selector(addManualMcp))
    addBtn.bezelStyle = .rounded
    addBtn.keyEquivalent = "\r"

    let addRow = NSStackView(views: [customNameField, addBtn])
    addRow.orientation = .horizontal
    addRow.alignment = .centerY
    addRow.spacing = 8
    addRow.translatesAutoresizingMaskIntoConstraints = false

    // Compact footer: status only (epoch/versioning is handled automatically via fingerprints)
    footerStatusLabel = NSTextField(labelWithString: "")
    footerStatusLabel.font = NSFont.systemFont(ofSize: 11)
    footerStatusLabel.textColor = .secondaryLabelColor
    footerStatusLabel.lineBreakMode = .byTruncatingTail
    footerStatusLabel.translatesAutoresizingMaskIntoConstraints = false

    let footerRow = NSStackView(views: [footerStatusLabel, NSView()])
    footerRow.orientation = .horizontal
    footerRow.alignment = .centerY
    footerRow.translatesAutoresizingMaskIntoConstraints = false

    let mainStack = NSStackView(views: [
      topRow,
      makeSeparator(),
      listHeaderRow,
      scroll,
      addRow,
      footerRow,
    ])
    mainStack.orientation = .vertical
    mainStack.alignment = .leading
    mainStack.spacing = 10
    mainStack.translatesAutoresizingMaskIntoConstraints = false

    root.addSubview(mainStack)
    NSLayoutConstraint.activate([
      mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
      mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),

      topRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      listHeaderRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      scroll.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      addRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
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

  private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
  }

  private func makeScrollContainer(documentStack: NSStackView) -> NSScrollView {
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
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 210),
    ])
    return scroll
  }

  // MARK: - Render Unified List

  func reloadUI() {
    guard window != nil else { return }
    let snap = store.snapshot()
    enabledSwitch.state = snap.enabled ? .on : .off
    modeSegment.selectedSegment = snap.mode == .onSend ? 0 : 1
    modeSegment.isEnabled = snap.enabled

    scanRemoteButton.isEnabled = !isScanningRemote && AXIsProcessTrusted()
    scanRemoteButton.title = isScanningRemote ? "扫描中…" : "扫描远端"

    if let notice = noticeText, !notice.isEmpty {
      footerStatusLabel.stringValue = notice
    } else if !snap.enabled {
      footerStatusLabel.stringValue = "已暂停"
    } else if snap.mode == .onSend && !isTapActiveProvider() {
      footerStatusLabel.stringValue = "空框预填回退 · \(snap.conversations.count) 个会话"
    } else {
      footerStatusLabel.stringValue = "已记录 \(snap.conversations.count) 个会话"
    }

    // Render immediately from cached discovery to keep main thread lock-free, then refresh async.
    rebuildUnifiedList(snap: snap, local: cachedLocalItems, remote: cachedRemoteItems)
    scanGeneration &+= 1
    let gen = scanGeneration
    McpDiscoveryScanner.scanGeminiCustomMcpsAsync(store: store) { [weak self] local, remote in
      guard let self = self, self.window != nil, self.scanGeneration == gen else { return }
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

      var rowViews: [NSView] = [check, NSView()]

      if allowDelete {
        let delBtn = NSButton(title: "×", target: self, action: #selector(deleteCustomRow(_:)))
        delBtn.bezelStyle = .rounded
        delBtn.controlSize = .small
        delBtn.identifier = NSUserInterfaceItemIdentifier(name)
        delBtn.toolTip = "移除"
        rowViews.append(delBtn)
      }

      let row = NSStackView(views: rowViews)
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 6
      row.translatesAutoresizingMaskIntoConstraints = false
      listStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -24).isActive = true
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
    noticeText = nil
    onChange()
    reloadUI()
  }

  @objc private func changeMode() {
    let mode: McpPreregisterMode = modeSegment.selectedSegment == 0 ? .onSend : .prefill
    store.setMode(mode)
    noticeText = nil
    onChange()
    reloadUI()
  }

  @objc private func toggleMcpRow(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.setMcpEnabled(name: name, enabled: sender.state == .on)
    noticeText = nil
    onChange()
    reloadUI()
  }

  @objc private func deleteCustomRow(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, !name.isEmpty else { return }
    store.removeMcp(name: name)
    noticeText = "已删除 \(name)"
    onChange()
    reloadUI()
  }

  @objc private func addManualMcp() {
    let cleaned = McpPreregisterStore.cleanMcpName(customNameField.stringValue)
    guard !cleaned.isEmpty else { return }
    store.addOrEnableMcp(name: cleaned)
    customNameField.stringValue = ""
    noticeText = "已添加 \(cleaned)"
    onChange()
    reloadUI()
  }

  @objc private func scanRemoteMcps() {
    guard !isScanningRemote else { return }
    isScanningRemote = true
    noticeText = "正在扫描远端 MCP…"
    reloadUI()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = RemoteMcpSyncer.discoverRemoteMcps()
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isScanningRemote = false
        self.noticeText = result.ok ? result.message : "扫描失败：\(result.message)"
        self.onChange()
        self.reloadUI()
        NSApp.activate()
        self.window?.makeKeyAndOrderFront(nil)
      }
    }
  }
}
