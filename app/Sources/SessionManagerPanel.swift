import AppKit
import ApplicationServices
import Foundation

// MARK: - Embeddable Session Management Tab View

final class SessionManagerTabView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
  private enum FilterKind: Int, CaseIterable {
    case all = 0
    case idle = 1
    case ready = 2
    case running = 3
    case needsAttention = 4
    case pinned = 5
    case gsbSubagent = 6

    var title: String {
      switch self {
      case .all: return L10n.t("sessions.filter.all")
      case .idle: return L10n.t("sessions.filter.idle")
      case .ready: return L10n.t("sessions.filter.ready")
      case .running: return L10n.t("sessions.filter.running")
      case .needsAttention: return L10n.t("sessions.filter.attention")
      case .pinned: return L10n.t("sessions.filter.pinned")
      case .gsbSubagent: return L10n.t("sessions.filter.subagent")
      }
    }

    func matches(_ item: GeminiSessionItem) -> Bool {
      switch self {
      case .all: return true
      case .idle: return !item.isPinned && item.status == .idle
      case .ready: return item.status == .ready
      case .running: return item.status == .running
      case .needsAttention: return item.status == .needsAttention
      case .pinned: return item.isPinned
      case .gsbSubagent: return item.isGsbSubagent
      }
    }
  }

  private let geminiStateProvider: () -> GeminiAppState
  private let onBanner: (PanelBannerMessage) -> Void
  private let onRequestBringToFront: () -> Void

  // Top controls
  private var searchField: NSSearchField!
  private var sortButton: NSButton!
  private var scanButton: NSButton!
  private var filterPopup: NSPopUpButton!
  private var summaryLabel: NSTextField!
  private var loadMoreButton: NSButton!

  // List table
  private var tableView: NSTableView!
  private var emptyLabel: NSTextField!

  // Bottom bar
  private var selectAllButton: NSButton!
  private var clearSelectionButton: NSButton!
  private var deleteButton: NSButton!
  private var deleteProgressLabel: NSTextField!
  private var stopDeleteButton: NSButton!

  // State
  private var allItems: [GeminiSessionItem] = []
  private var filteredItems: [GeminiSessionItem] = []
  private var selectedIds = Set<String>()
  private var currentFilter: FilterKind = .all
  private var oldestFirst: Bool = true
  private var isScanning: Bool = false
  private var isDeleting: Bool = false
  private var reachedEnd: Bool = true
  private var lastScrollValue: Double = 0.0
  private var hasScannedOnce: Bool = false
  private var lastFullScanAt: Date? = nil
  private var lastUpdatedAt: Date = .distantPast
  private var storeObserver: NSObjectProtocol? = nil

  private let cancelLock = NSLock()
  private var _cancelDeleteRequested = false

  private var cancelDeleteRequested: Bool {
    get {
      cancelLock.lock()
      defer { cancelLock.unlock() }
      return _cancelDeleteRequested
    }
    set {
      cancelLock.lock()
      _cancelDeleteRequested = newValue
      cancelLock.unlock()
    }
  }

  init(
    geminiStateProvider: @escaping () -> GeminiAppState,
    onBanner: @escaping (PanelBannerMessage) -> Void,
    onRequestBringToFront: @escaping () -> Void
  ) {
    self.geminiStateProvider = geminiStateProvider
    self.onBanner = onBanner
    self.onRequestBringToFront = onRequestBringToFront
    super.init(frame: .zero)
    buildUI()
    syncFromGlobalStore()
    storeObserver = NotificationCenter.default.addObserver(
      forName: SessionStore.didUpdateNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self, !self.isScanning, !self.isDeleting else { return }
      self.syncFromGlobalStore()
    }
  }

  deinit {
    if let obs = storeObserver {
      NotificationCenter.default.removeObserver(obs)
      storeObserver = nil
    }
  }

  private func syncFromGlobalStore() {
    let snap = SessionStore.shared.snapshot()
    if !snap.items.isEmpty || snap.lastFullScanAt != nil {
      allItems = snap.items
      reachedEnd = snap.reachedEnd
      lastScrollValue = snap.lastScrollValue
      lastFullScanAt = snap.lastFullScanAt
      lastUpdatedAt = snap.lastUpdatedAt
      hasScannedOnce = true
      let validIds = Set(snap.items.map(\.id))
      selectedIds = selectedIds.intersection(validIds)
    }
    reloadUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    // Top control card: Row 1 (search + sort + scan) & Row 2 (filter + summary + optional load more)
    searchField = NSSearchField()
    searchField.placeholderString = L10n.t("sessions.search_placeholder")
    searchField.controlSize = .small
    searchField.delegate = self
    searchField.sendsSearchStringImmediately = true
    searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
    searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    searchField.translatesAutoresizingMaskIntoConstraints = false

    sortButton = NSButton(title: L10n.t("sessions.sort.oldest"), target: self, action: #selector(onToggleSort))
    sortButton.bezelStyle = .rounded
    sortButton.controlSize = .small
    sortButton.toolTip = L10n.t("sessions.sort.tooltip")
    sortButton.setContentHuggingPriority(.required, for: .horizontal)
    sortButton.setContentCompressionResistancePriority(.required, for: .horizontal)

    scanButton = NSButton(title: L10n.t("sessions.scan"), target: self, action: #selector(onScanSessions))
    scanButton.bezelStyle = .rounded
    scanButton.controlSize = .small
    scanButton.keyEquivalent = "r"
    scanButton.keyEquivalentModifierMask = [.command]
    scanButton.setContentHuggingPriority(.required, for: .horizontal)
    scanButton.setContentCompressionResistancePriority(.required, for: .horizontal)

    let topRow1 = NSStackView(views: [searchField, sortButton, scanButton])
    topRow1.orientation = .horizontal
    topRow1.alignment = .centerY
    topRow1.spacing = 6
    topRow1.translatesAutoresizingMaskIntoConstraints = false

    filterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    filterPopup.controlSize = .small
    filterPopup.font = NSFont.systemFont(ofSize: 11.5)
    filterPopup.target = self
    filterPopup.action = #selector(onFilterChanged)
    filterPopup.setContentHuggingPriority(.required, for: .horizontal)
    filterPopup.setContentCompressionResistancePriority(.required, for: .horizontal)

    summaryLabel = NSTextField(labelWithString: L10n.t("sessions.not_scanned"))
    summaryLabel.font = NSFont.systemFont(ofSize: 11)
    summaryLabel.textColor = .secondaryLabelColor
    summaryLabel.lineBreakMode = .byTruncatingTail
    summaryLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    loadMoreButton = NSButton(title: L10n.t("sessions.load_more"), target: self, action: #selector(onLoadMoreSessions))
    loadMoreButton.bezelStyle = .rounded
    loadMoreButton.controlSize = .small
    loadMoreButton.isHidden = true
    loadMoreButton.setContentHuggingPriority(.required, for: .horizontal)
    loadMoreButton.setContentCompressionResistancePriority(.required, for: .horizontal)

    let topRow2 = NSStackView(views: [filterPopup, summaryLabel, makeSpacer(), loadMoreButton])
    topRow2.orientation = .horizontal
    topRow2.alignment = .centerY
    topRow2.spacing = 8
    topRow2.translatesAutoresizingMaskIntoConstraints = false

    let topStack = NSStackView(views: [topRow1, topRow2])
    topStack.orientation = .vertical
    topStack.alignment = .leading
    topStack.spacing = 8
    topStack.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    topRow1.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    topRow2.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    topStack.translatesAutoresizingMaskIntoConstraints = false
    topRow1.widthAnchor.constraint(equalTo: topStack.widthAnchor).isActive = true
    topRow2.widthAnchor.constraint(equalTo: topStack.widthAnchor).isActive = true
    let topCard = makeGlassCard(
      content: topStack,
      padding: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
    )

    // Middle glass card: NSTableView inside transparent NSScrollView
    tableView = NSTableView()
    tableView.headerView = nil
    tableView.usesAutomaticRowHeights = false
    tableView.rowHeight = 36
    tableView.intercellSpacing = NSSize(width: 0, height: 2)
    tableView.backgroundColor = .clear
    tableView.selectionHighlightStyle = .none
    tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    tableView.dataSource = self
    tableView.delegate = self

    let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("session_col"))
    col.resizingMask = .autoresizingMask
    tableView.addTableColumn(col)

    let scrollView = NSScrollView()
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    scrollView.drawsBackground = false
    scrollView.documentView = tableView
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    emptyLabel = NSTextField(wrappingLabelWithString: L10n.t("sessions.empty.initial"))
    emptyLabel.font = NSFont.systemFont(ofSize: 12)
    emptyLabel.textColor = .secondaryLabelColor
    emptyLabel.alignment = .center
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false

    let listContainer = NSView()
    listContainer.translatesAutoresizingMaskIntoConstraints = false
    listContainer.addSubview(scrollView)
    listContainer.addSubview(emptyLabel)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: listContainer.topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor),
      listContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),

      emptyLabel.centerXAnchor.constraint(equalTo: listContainer.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: listContainer.centerYAnchor),
      emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: listContainer.leadingAnchor, constant: 20),
      emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: listContainer.trailingAnchor, constant: -20),
    ])

    let listCard = makeGlassCard(
      content: listContainer,
      padding: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
    )

    // Bottom action bar
    selectAllButton = NSButton(title: L10n.t("sessions.select_all"), target: self, action: #selector(onSelectAllVisible))
    selectAllButton.bezelStyle = .rounded
    selectAllButton.controlSize = .small
    selectAllButton.toolTip = L10n.t("sessions.select_all.tooltip")

    clearSelectionButton = NSButton(title: L10n.t("sessions.clear_selection"), target: self, action: #selector(onClearSelection))
    clearSelectionButton.bezelStyle = .rounded
    clearSelectionButton.controlSize = .small

    deleteProgressLabel = NSTextField(labelWithString: "")
    deleteProgressLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    deleteProgressLabel.textColor = .secondaryLabelColor
    deleteProgressLabel.isHidden = true

    stopDeleteButton = NSButton(title: L10n.t("common.stop"), target: self, action: #selector(onStopDelete))
    stopDeleteButton.bezelStyle = .rounded
    stopDeleteButton.controlSize = .small
    stopDeleteButton.isHidden = true

    deleteButton = NSButton(title: L10n.t("sessions.delete_selected"), target: self, action: #selector(onDeleteSelected))
    deleteButton.bezelStyle = .rounded
    deleteButton.controlSize = .small
    deleteButton.contentTintColor = .systemRed

    let footerRow = NSStackView(views: [
      selectAllButton,
      clearSelectionButton,
      makeSpacer(),
      deleteProgressLabel,
      stopDeleteButton,
      deleteButton,
    ])
    footerRow.orientation = .horizontal
    footerRow.alignment = .centerY
    footerRow.spacing = 8
    footerRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    footerRow.setContentHuggingPriority(.defaultHigh, for: .vertical)
    footerRow.setContentCompressionResistancePriority(.required, for: .vertical)
    footerRow.translatesAutoresizingMaskIntoConstraints = false

    topCard.setContentHuggingPriority(.defaultHigh, for: .vertical)
    topCard.setContentCompressionResistancePriority(.required, for: .vertical)
    listCard.setContentHuggingPriority(.defaultLow, for: .vertical)
    listCard.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    listContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
    scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)

    addSubview(topCard)
    addSubview(listCard)
    addSubview(footerRow)
    NSLayoutConstraint.activate([
      topCard.topAnchor.constraint(equalTo: topAnchor),
      topCard.leadingAnchor.constraint(equalTo: leadingAnchor),
      topCard.trailingAnchor.constraint(equalTo: trailingAnchor),

      listCard.topAnchor.constraint(equalTo: topCard.bottomAnchor, constant: 12),
      listCard.leadingAnchor.constraint(equalTo: leadingAnchor),
      listCard.trailingAnchor.constraint(equalTo: trailingAnchor),

      footerRow.topAnchor.constraint(equalTo: listCard.bottomAnchor, constant: 12),
      footerRow.leadingAnchor.constraint(equalTo: leadingAnchor),
      footerRow.trailingAnchor.constraint(equalTo: trailingAnchor),
      footerRow.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  private func makeSpacer() -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.heightAnchor.constraint(equalToConstant: 1).isActive = true
    v.setContentHuggingPriority(.defaultLow, for: .horizontal)
    v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return v
  }

  // MARK: - Filtering, Sorting & UI Refresh

  func reloadUI() {
    rebuildFilterPopup()
    applyFilterAndSort()
    updateControlsState()
    tableView.reloadData()
  }

  private func rebuildFilterPopup() {
    filterPopup.removeAllItems()
    for kind in FilterKind.allCases {
      let count = allItems.reduce(0) { $0 + (kind.matches($1) ? 1 : 0) }
      let title = allItems.isEmpty ? kind.title : "\(kind.title) (\(count))"
      filterPopup.addItem(withTitle: title)
      filterPopup.lastItem?.tag = kind.rawValue
    }
    filterPopup.selectItem(withTag: currentFilter.rawValue)
  }

  private func applyFilterAndSort() {
    let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var list = allItems.filter { item in
      guard currentFilter.matches(item) else { return false }
      if !query.isEmpty {
        return item.title.lowercased().contains(query)
          || item.rawLabel.lowercased().contains(query)
          || (item.gsbRole?.lowercased().contains(query) ?? false)
      }
      return true
    }

    if oldestFirst {
      // Default reverse order: oldest non-pinned history at top; pinned chats stay at bottom to avoid accidental bulk deletion.
      list.sort { lhs, rhs in
        if lhs.isPinned != rhs.isPinned {
          return !lhs.isPinned && rhs.isPinned
        }
        return lhs.sidebarIndex > rhs.sidebarIndex
      }
    } else {
      // Native Gemini sidebar order: pinned first, then most recently updated.
      list.sort { lhs, rhs in
        lhs.sidebarIndex < rhs.sidebarIndex
      }
    }

    filteredItems = list
    emptyLabel.isHidden = !filteredItems.isEmpty
    if filteredItems.isEmpty {
      if isScanning {
        emptyLabel.stringValue = L10n.t("sessions.empty.scanning")
      } else if !hasScannedOnce {
        emptyLabel.stringValue = L10n.t("sessions.empty.initial")
      } else if allItems.isEmpty {
        emptyLabel.stringValue = L10n.t("sessions.empty.none_found")
      } else {
        emptyLabel.stringValue = L10n.t("sessions.empty.no_match")
      }
    }
  }

  private func updateControlsState() {
    let busy = isScanning || isDeleting
    scanButton.isEnabled = !busy
    scanButton.title = isScanning ? L10n.t("sessions.scanning") : L10n.t("sessions.scan")
    sortButton.title = oldestFirst ? L10n.t("sessions.sort.oldest") : L10n.t("sessions.sort.newest")
    sortButton.isEnabled = !isDeleting
    filterPopup.isEnabled = !isDeleting
    searchField.isEnabled = !isDeleting

    loadMoreButton.isHidden = reachedEnd || allItems.isEmpty || busy

    if isScanning {
      summaryLabel.stringValue = allItems.isEmpty ? L10n.t("sessions.summary.scanning") : L10n.f("sessions.summary.scanned_partial", allItems.count)
    } else if !hasScannedOnce {
      summaryLabel.stringValue = L10n.t("sessions.not_scanned_yet")
    } else {
      let suffix = reachedEnd ? "" : L10n.t("sessions.summary.more_suffix")
      let freshNote = formatCacheAgeNote()
      if selectedIds.isEmpty {
        summaryLabel.stringValue = L10n.f("sessions.summary.total_shown", allItems.count, filteredItems.count, suffix, freshNote)
      } else {
        summaryLabel.stringValue = L10n.f("sessions.summary.total_selected", allItems.count, selectedIds.count, suffix, freshNote)
      }
    }

    selectAllButton.isEnabled = !busy && !filteredItems.isEmpty
    clearSelectionButton.isHidden = selectedIds.isEmpty || isDeleting
    clearSelectionButton.isEnabled = !busy

    deleteButton.isHidden = isDeleting
    deleteButton.isEnabled = !busy && !selectedIds.isEmpty
    deleteButton.title = selectedIds.isEmpty ? L10n.t("sessions.delete_selected") : L10n.f("sessions.delete_selected_count", selectedIds.count)

    deleteProgressLabel.isHidden = !isDeleting
    stopDeleteButton.isHidden = !isDeleting
    stopDeleteButton.isEnabled = isDeleting && !cancelDeleteRequested
  }

  private func formatCacheAgeNote() -> String {
    let ref = lastFullScanAt ?? (lastUpdatedAt > .distantPast ? lastUpdatedAt : nil)
    guard let date = ref else { return "" }
    let sec = max(0, Int(Date().timeIntervalSince(date)))
    let prefix = lastFullScanAt != nil ? L10n.t("sessions.fresh.synced_prefix") : L10n.t("sessions.fresh.cache_prefix")
    if sec < 60 {
      return prefix + L10n.t("sessions.fresh.just_now")
    } else if sec < 3600 {
      return prefix + L10n.f("sessions.fresh.mins_ago", sec / 60)
    } else if sec < 86400 {
      return prefix + L10n.f("sessions.fresh.hours_ago", sec / 3600)
    }
    return prefix + L10n.f("sessions.fresh.days_ago", sec / 86400)
  }

  // MARK: - NSTableViewDataSource & NSTableViewDelegate

  func numberOfRows(in tableView: NSTableView) -> Int {
    filteredItems.count
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard row >= 0 && row < filteredItems.count else { return nil }
    let item = filteredItems[row]
    let cellId = NSUserInterfaceItemIdentifier("SessionRowCellView")
    let cell: SessionRowCellView
    if let reused = tableView.makeView(withIdentifier: cellId, owner: self) as? SessionRowCellView {
      cell = reused
    } else {
      cell = SessionRowCellView()
      cell.identifier = cellId
    }
    cell.configure(
      item: item,
      checked: selectedIds.contains(item.id),
      disabled: isDeleting,
      onToggle: { [weak self] isOn in
        guard let self = self, !self.isDeleting else { return }
        if isOn {
          self.selectedIds.insert(item.id)
        } else {
          self.selectedIds.remove(item.id)
        }
        self.updateControlsState()
      },
      onOpen: { [weak self] in
        self?.openSessionInGemini(item)
      }
    )
    return cell
  }

  // MARK: - NSSearchFieldDelegate

  func controlTextDidChange(_ obj: Notification) {
    applyFilterAndSort()
    updateControlsState()
    tableView.reloadData()
  }

  // MARK: - Actions

  @objc private func onToggleSort() {
    oldestFirst.toggle()
    applyFilterAndSort()
    updateControlsState()
    tableView.reloadData()
  }

  @objc private func onFilterChanged() {
    if let tag = filterPopup.selectedItem?.tag, let kind = FilterKind(rawValue: tag) {
      currentFilter = kind
    }
    applyFilterAndSort()
    updateControlsState()
    tableView.reloadData()
  }

  @objc private func onSelectAllVisible() {
    guard !isScanning && !isDeleting else { return }
    var added = 0
    var skippedProtected = 0
    for item in filteredItems {
      // Protect pinned & running chats from accidental one-click select-all (unless user explicitly filtered to that category).
      if item.isPinned && currentFilter != .pinned {
        skippedProtected += 1
        continue
      }
      if item.status == .running && currentFilter != .running {
        skippedProtected += 1
        continue
      }
      if selectedIds.insert(item.id).inserted {
        added += 1
      }
    }
    if added == 0 && skippedProtected > 0 {
      onBanner(PanelBannerMessage(
        level: .info,
        text: L10n.f("sessions.skipped_protected", skippedProtected),
        autoDismissSeconds: 3.5
      ))
    }
    updateControlsState()
    tableView.reloadData()
  }

  @objc private func onClearSelection() {
    selectedIds.removeAll()
    updateControlsState()
    tableView.reloadData()
  }

  private func checkPrerequisites(actionName: String) -> Bool {
    guard AXIsProcessTrusted() else {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: L10n.f("sessions.need_ax_action", actionName),
        action: .requestAccessibility
      ))
      return false
    }
    let state = geminiStateProvider()
    if !state.isReady {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: state.blockingMessage ?? L10n.t("ax.block.not_running"),
        action: state.actionTitle != nil ? .openGemini : nil
      ))
      return false
    }
    return true
  }

  @objc private func onScanSessions() {
    runScan(continueFromPrevious: false)
  }

  @objc private func onLoadMoreSessions() {
    runScan(continueFromPrevious: true)
  }

  private func runScan(
    continueFromPrevious: Bool,
    silentSuccessBanner: Bool = false,
    keepExistingWhileScanning: Bool = false
  ) {
    guard !isScanning && !isDeleting else { return }
    guard checkPrerequisites(actionName: L10n.t("sessions.action.scan")) else { return }

    isScanning = true
    let startScroll: Double? = continueFromPrevious ? lastScrollValue : nil
    let baseItems: [GeminiSessionItem] = continueFromPrevious ? allItems : []
    if !continueFromPrevious {
      if !keepExistingWhileScanning {
        allItems = []
      }
      selectedIds.removeAll()
      reachedEnd = true
      lastScrollValue = 0.0
    }
    reloadUI()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = SessionManager.scanSessions(
        maxItems: SessionManager.defaultMaxItems,
        maxDuration: SessionManager.defaultMaxDuration,
        continueFromScroll: startScroll,
        existingItems: baseItems,
        restoreScrollToTop: keepExistingWhileScanning,
        onProgress: { partialItems, _ in
          DispatchQueue.main.async {
            guard let self = self, self.isScanning else { return }
            if !keepExistingWhileScanning {
              self.allItems = partialItems
              self.hasScannedOnce = true
              self.rebuildFilterPopup()
              self.applyFilterAndSort()
              self.updateControlsState()
              self.tableView.reloadData()
            } else {
              self.summaryLabel.stringValue = L10n.f("sessions.syncing_list_count", partialItems.count)
            }
          }
        }
      )

      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isScanning = false
        self.hasScannedOnce = true
        if result.ok {
          self.allItems = result.items
          self.reachedEnd = result.reachedEnd
          self.lastScrollValue = result.lastScrollValue
          self.lastFullScanAt = Date()
          self.lastUpdatedAt = Date()
          if !silentSuccessBanner {
            let sec = String(format: "%.1f", Double(result.elapsedMs) / 1000.0)
            let msg = result.reachedEnd
              ? L10n.f("sessions.scanned_done", result.items.count, sec)
              : L10n.f("sessions.scanned_more", result.items.count, sec)
            self.onBanner(PanelBannerMessage(level: .success, text: msg, autoDismissSeconds: 3.5))
          }
        } else {
          let action: PanelBannerAction? = !self.geminiStateProvider().isReady ? .openGemini : nil
          self.onBanner(PanelBannerMessage(level: .error, text: result.message, action: action))
        }
        self.reloadUI()
      }
    }
  }

  @objc private func onDeleteSelected() {
    guard !isScanning && !isDeleting else { return }
    guard checkPrerequisites(actionName: L10n.t("sessions.action.delete")) else { return }

    let targets = allItems.filter { selectedIds.contains($0.id) }
    guard !targets.isEmpty else { return }

    let pinnedCount = targets.filter(\.isPinned).count
    let runningCount = targets.filter { $0.status == .running }.count
    let selectedOpenCount = targets.filter(\.isSelected).count

    var notes: [String] = [L10n.t("sessions.delete.note_irreversible")]
    if pinnedCount > 0 {
      notes.append(L10n.f("sessions.delete.note_pinned", pinnedCount))
    }
    if runningCount > 0 {
      notes.append(L10n.f("sessions.delete.note_running", runningCount))
    }
    if selectedOpenCount > 0 {
      notes.append(L10n.t("sessions.delete.note_active"))
    }

    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = L10n.f("sessions.delete.confirm_title", targets.count)
    alert.informativeText = notes.joined(separator: "\n")
    let delBtn = alert.addButton(withTitle: L10n.t("sessions.delete.confirm_btn"))
    delBtn.hasDestructiveAction = true
    alert.addButton(withTitle: L10n.t("common.cancel"))

    let beginDeletion: () -> Void = { [weak self] in
      self?.startBatchDeletion(targets: targets)
    }

    if let win = self.window {
      alert.beginSheetModal(for: win) { response in
        if response == .alertFirstButtonReturn {
          beginDeletion()
        }
      }
    } else if alert.runModal() == .alertFirstButtonReturn {
      beginDeletion()
    }
  }

  private func startBatchDeletion(targets: [GeminiSessionItem]) {
    isDeleting = true
    cancelDeleteRequested = false
    deleteProgressLabel.stringValue = L10n.f("sessions.delete.preparing", targets.count)
    updateControlsState()
    tableView.reloadData()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = SessionManager.deleteSessions(
        items: targets,
        rescanAfterDelete: true,
        shouldCancel: { [weak self] in
          self?.cancelDeleteRequested ?? true
        },
        onProgress: { completed, total, _, deletedId in
          DispatchQueue.main.async {
            guard let self = self else { return }
            self.deleteProgressLabel.stringValue = L10n.f("sessions.delete.progress", completed, total)
            if let removedId = deletedId {
              self.selectedIds.remove(removedId)
              self.allItems.removeAll { $0.id == removedId }
              self.rebuildFilterPopup()
              self.applyFilterAndSort()
              self.tableView.reloadData()
            }
            self.updateControlsState()
          }
        },
        onRescanStart: {
          DispatchQueue.main.async {
            guard let self = self else { return }
            self.deleteProgressLabel.stringValue = L10n.t("sessions.delete.syncing")
            self.stopDeleteButton.isEnabled = false
          }
        }
      )

      DispatchQueue.main.async {
        guard let self = self else { return }
        self.isDeleting = false
        self.cancelDeleteRequested = false
        if let scan = result.refreshedScan, scan.ok {
          self.allItems = scan.items
          self.reachedEnd = scan.reachedEnd
          self.lastScrollValue = scan.lastScrollValue
          self.lastFullScanAt = Date()
          self.lastUpdatedAt = Date()
          self.hasScannedOnce = true
          self.selectedIds.removeAll()
        } else if !result.deletedIds.isEmpty {
          self.selectedIds.subtract(result.deletedIds)
          self.allItems.removeAll { result.deletedIds.contains($0.id) }
        }
        let level: PanelBannerLevel = result.failedIds.isEmpty ? .success : .warning
        self.onBanner(PanelBannerMessage(level: level, text: result.message, autoDismissSeconds: 4.5))
        self.reloadUI()
        self.onRequestBringToFront()
      }
    }
  }

  @objc private func onStopDelete() {
    cancelDeleteRequested = true
    deleteProgressLabel.stringValue = L10n.t("sessions.delete.stopping")
    updateControlsState()
  }

  private func openSessionInGemini(_ item: GeminiSessionItem) {
    guard !isScanning && !isDeleting else { return }
    guard checkPrerequisites(actionName: L10n.t("sessions.action.open")) else { return }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let ok = SessionManager.openSession(item)
      if !ok {
        DispatchQueue.main.async {
          self?.onBanner(PanelBannerMessage(
            level: .warning,
            text: L10n.t("sessions.open_not_found"),
            autoDismissSeconds: 3.5
          ))
        }
      }
    }
  }
}

// MARK: - Custom Session Table Row Cell View

private final class SessionRowCellView: NSTableCellView {
  private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private let titleLabel = NSTextField(labelWithString: "")
  private let badgesStack = NSStackView()
  private let rowHitButton = NSButton(title: "", target: nil, action: nil)
  private let openButton = NSButton(title: "↗", target: nil, action: nil)

  private var onToggle: ((Bool) -> Void)?
  private var onOpen: (() -> Void)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    checkbox.target = self
    checkbox.action = #selector(onCheckChanged)
    checkbox.setContentHuggingPriority(.required, for: .horizontal)
    checkbox.setContentCompressionResistancePriority(.required, for: .horizontal)
    checkbox.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
    titleLabel.textColor = .labelColor
    titleLabel.usesSingleLineMode = true
    titleLabel.maximumNumberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.cell?.truncatesLastVisibleLine = true
    titleLabel.cell?.isScrollable = false
    titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    titleLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    badgesStack.orientation = .horizontal
    badgesStack.alignment = .centerY
    badgesStack.spacing = 4
    badgesStack.setContentHuggingPriority(.required, for: .horizontal)
    badgesStack.setContentCompressionResistancePriority(.required, for: .horizontal)
    badgesStack.translatesAutoresizingMaskIntoConstraints = false

    rowHitButton.isBordered = false
    rowHitButton.setButtonType(.momentaryChange)
    rowHitButton.title = ""
    rowHitButton.target = self
    rowHitButton.action = #selector(onRowClicked)
    rowHitButton.translatesAutoresizingMaskIntoConstraints = false

    openButton.bezelStyle = .inline
    openButton.isBordered = false
    openButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    openButton.contentTintColor = .secondaryLabelColor
    openButton.toolTip = L10n.t("sessions.open_tooltip")
    openButton.target = self
    openButton.action = #selector(onOpenClicked)
    openButton.setContentHuggingPriority(.required, for: .horizontal)
    openButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    openButton.translatesAutoresizingMaskIntoConstraints = false

    // Stack order: titleLabel & badgesStack below rowHitButton; checkbox & openButton above rowHitButton
    addSubview(titleLabel)
    addSubview(badgesStack)
    addSubview(rowHitButton)
    addSubview(checkbox)
    addSubview(openButton)

    NSLayoutConstraint.activate([
      checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),

      openButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      openButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      openButton.widthAnchor.constraint(equalToConstant: 20),

      badgesStack.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -6),
      badgesStack.centerYAnchor.constraint(equalTo: centerYAnchor),

      titleLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 6),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgesStack.leadingAnchor, constant: -8),
      titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

      rowHitButton.topAnchor.constraint(equalTo: topAnchor),
      rowHitButton.bottomAnchor.constraint(equalTo: bottomAnchor),
      rowHitButton.leadingAnchor.constraint(equalTo: leadingAnchor),
      rowHitButton.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -2),
    ])
  }

  func configure(
    item: GeminiSessionItem,
    checked: Bool,
    disabled: Bool,
    onToggle: @escaping (Bool) -> Void,
    onOpen: @escaping () -> Void
  ) {
    self.onToggle = onToggle
    self.onOpen = onOpen

    checkbox.state = checked ? .on : .off
    checkbox.isEnabled = !disabled
    rowHitButton.isEnabled = !disabled
    openButton.isEnabled = !disabled

    let tip = item.rawLabel.isEmpty ? item.title : item.rawLabel
    titleLabel.stringValue = item.title
    titleLabel.font = NSFont.systemFont(ofSize: 13, weight: checked ? .medium : .regular)
    titleLabel.toolTip = tip
    rowHitButton.toolTip = tip

    for v in badgesStack.arrangedSubviews {
      badgesStack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }

    if item.isPinned {
      badgesStack.addArrangedSubview(makeBadge(L10n.t("sessions.filter.pinned"), color: .systemYellow))
    }
    switch item.status {
    case .running:
      badgesStack.addArrangedSubview(makeBadge(L10n.t("sessions.filter.running"), color: .systemBlue))
    case .needsAttention:
      badgesStack.addArrangedSubview(makeBadge(L10n.t("sessions.filter.attention"), color: .systemOrange))
    case .ready:
      badgesStack.addArrangedSubview(makeBadge(L10n.t("sessions.filter.ready"), color: .systemGreen))
    case .pinned, .idle:
      break
    }
    if item.isGsbSubagent {
      badgesStack.addArrangedSubview(makeBadge("GSB", color: .systemPurple))
    }
    if item.isSelected {
      badgesStack.addArrangedSubview(makeBadge(L10n.t("sessions.badge.current"), color: .secondaryLabelColor))
    }
  }

  private func makeBadge(_ text: String, color: NSColor) -> NSView {
    let lbl = NSTextField(labelWithString: text)
    lbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
    lbl.textColor = color
    lbl.translatesAutoresizingMaskIntoConstraints = false

    let pill = NSView()
    pill.wantsLayer = true
    pill.layer?.cornerRadius = 5
    pill.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
    pill.translatesAutoresizingMaskIntoConstraints = false
    pill.addSubview(lbl)
    NSLayoutConstraint.activate([
      lbl.topAnchor.constraint(equalTo: pill.topAnchor, constant: 1.5),
      lbl.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -1.5),
      lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 5),
      lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -5),
    ])
    return pill
  }

  @objc private func onCheckChanged() {
    let isOn = checkbox.state == .on
    titleLabel.font = NSFont.systemFont(ofSize: 13, weight: isOn ? .medium : .regular)
    onToggle?(isOn)
  }

  @objc private func onRowClicked() {
    let newState: NSControl.StateValue = (checkbox.state == .on) ? .off : .on
    checkbox.state = newState
    let isOn = newState == .on
    titleLabel.font = NSFont.systemFont(ofSize: 13, weight: isOn ? .medium : .regular)
    onToggle?(isOn)
  }

  @objc private func onOpenClicked() {
    onOpen?()
  }
}
