import AppKit
import ApplicationServices
import Darwin

// MARK: - Approver Engine (Off-Main-Thread AX Work Queue + Attention State Machine + Auto-Prefill)

final class ApproverEngine {
  // Coordinates with RemoteMcpSyncer (both in-process and external CLI process via flock)
  // so background approval never fights an in-progress remote sync or discovery.
  static var externalUiBusy: Bool {
    UiAutomationLock.shared.isBusy()
  }

  private enum BgAttentionPhase {
    case approvedCooldown(until: Date)
    case hydrating(streak: Int, nextRetryAt: Date)
    case renderedBackoff(streak: Int, nextRetryAt: Date)
    case parkedHumanInput(signature: String, parkedAt: Date, nextProbeAt: Date)

    var nextEligibleAt: Date {
      switch self {
      case .approvedCooldown(let until): return until
      case .hydrating(_, let next): return next
      case .renderedBackoff(_, let next): return next
      case .parkedHumanInput(_, _, let next): return next
      }
    }
  }

  private struct WindowScanOutcome {
    let clicked: Bool
    let skippedCooldown: Bool
    let skippedCooldownSeconds: TimeInterval
    let composer: AXUIElement?
    let sendButton: AXUIElement?
    let sendButtonEnabled: Bool
    let modelSelectorButton: AXUIElement?
    let classification: AttentionPageClassification
    let hasFailedTurnError: Bool
  }

  private struct ExecutableIdentity: Equatable {
    let device: dev_t
    let inode: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64
  }

  private let heartbeat: Heartbeat
  let preregisterStore: McpPreregisterStore
  private let initialExecutableIdentity: ExecutableIdentity? = ApproverEngine.captureExecutableIdentity()
  private let axWorkQueue = DispatchQueue(label: "com.gemini-shell-bridge.ax-work", qos: .userInitiated)
  private let bgSweepQueue = DispatchQueue(label: "com.gemini-shell-bridge.bg-sweep", qos: .utility)
  private let hookQueue = DispatchQueue(label: "com.gemini-shell-bridge.hooks", qos: .userInitiated)
  private let stateLock = NSLock()

  // All mutable state below is guarded by `stateLock` (or strictly owned by `axWorkQueue` as noted).
  private var observers: [pid_t: AXObserver] = [:]
  private var pendingScans: [pid_t: DispatchWorkItem] = [:]
  private var approvedCount = 0
  private var prefillCount = 0
  private var lastPendingLog = Date.distantPast
  private var lastBgSweep = Date.distantPast
  private var geminiFrontmost = false
  private var frontGeminiPid: pid_t = 0
  private var lastBgCloudReload = Date.distantPast
  private var lastRemotePeekScroll = Date.distantPast
  private var lastPeekHintMtime: Double = 0
  private var peekCountForHint: Int = 0
  private var lastHiddenSidebarPeek = Date.distantPast
  private var lastHiddenPeekHintMtime: Double = 0
  private var hiddenPeekCountForHint: Int = 0
  private var lastKnownSidebarScroll: Double? = nil
  private var lastManualSidebarScrollAt = Date.distantPast
  private var lastSidebarAutoRestAt = Date.distantPast
  private var cachedSidebarNavRowsToSkip: Int = 8
  private var cachedOptimalSidebarScroll: Double? = nil
  private var cachedSidebarViewportHeight: CGFloat = 0
  private var pinnedCrowdsTop: Bool = false
  private var lastAgentGc = Date.distantPast
  private var lastSeenRemoteHintMtime: Double = 0
  private var pendingHintReload = false
  private var activeRemoteHintUntil = Date.distantPast
  private let remoteHintPath: String
  private var _isSweepingBg = false
  private var _isScanningAx = false
  private var stopped = false

  private var isSweepingBg: Bool {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _isSweepingBg
    }
    set {
      stateLock.lock()
      _isSweepingBg = newValue
      stateLock.unlock()
    }
  }

  // Per-conversation background attention state machine (guarded by stateLock).
  private var bgAttentionState: [String: BgAttentionPhase] = [:]
  // Maps dedupeKey -> (lastClickTime, consecutiveRepeatCount) so inert history nodes back off for 60s (guarded by stateLock).
  private var recentClicks: [String: (date: Date, streak: Int)] = [:]
  // Tracks per-window prefill state for new Task Mode chats (guarded by stateLock).
  // Prevents re-filling if the user manually clears the prefill, while re-filling after sends or chat switches.
  private var prefillWindowState: [String: (viewKey: String, didPrefill: Bool, sawUserTextSincePrefill: Bool)] = [:]
  private struct PendingNewChatMode {
    var mode: GeminiChatMode
    var knownIds: Set<String>
    var snapshotTs: Date
    var updatedTs: Date
    var sawUserInput: Bool
  }

  // Tracks mode selected in New Chat so the newly created conversation ID can be tagged on send (guarded by stateLock).
  private var pendingNewChatModeByWindow: [String: PendingNewChatMode] = [:]
  // Sidebar-driven two-phase Model Guard state (guarded by stateLock).
  private var modelGuardPrevSidebarStatus: [String: String] = [:]
  private var modelGuardRunningModel: [String: String] = [:]
  private var modelGuardPendingRestore: [String: String] = [:]
  private var modelGuardRestoreWorkItem: DispatchWorkItem? = nil
  private var modelGuardRestoreTargetConvId: String? = nil
  // Independent per-conversation sidebar status tracker for HookEventBus circuit-breaker recovery (guarded by stateLock).
  private var hookBusPrevSidebarStatus: [String: String] = [:]
  private var hookBusLastActiveConvIdByWindow: [String: String] = [:]
  private var hookBusLastActiveTitleByWindow: [String: String] = [:]
  private var hookBusCollapsedPrevGenerating: [String: Bool] = [:]
  private static let maxSidebarStatusCacheEntries = 500
  private static let hookAttentionReasonKeys: Set<String> = [
    "attention.reason.reattach_draft",
    "attention.reason.hook_wake",
  ]

  private var workspaceTokens: [NSObjectProtocol] = []
  private var fallbackTimer: Timer?
  private var hookTimer: DispatchSourceTimer?
  private var trustRevokedLogged = false
  private var executableInvalidLogged = false
  private var observerRetryState: [pid_t: (failures: Int, nextRetryAt: Date, lastError: Int32)] = [:]
  private var observerBrokenPids: Set<pid_t> = []

  private var _autoApproveEnabled: Bool
  var autoApproveEnabled: Bool {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _autoApproveEnabled
    }
    set {
      stateLock.lock()
      _autoApproveEnabled = newValue
      stateLock.unlock()
    }
  }

  private var _modelGuardEnabled: Bool
  var modelGuardEnabled: Bool {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _modelGuardEnabled
    }
    set {
      stateLock.lock()
      _modelGuardEnabled = newValue
      stateLock.unlock()
      if !newValue {
        resetModelGuardState(reason: "disabled")
      }
    }
  }

  var autoPrefillEnabled: Bool {
    get { preregisterStore.isEnabled }
    set {
      preregisterStore.setEnabled(newValue)
      refreshPrefillState()
    }
  }

  init(
    heartbeat: Heartbeat,
    preregisterStore: McpPreregisterStore = .shared,
    autoApproveEnabled: Bool = true,
    modelGuardEnabled: Bool = true
  ) {
    self.heartbeat = heartbeat
    self.preregisterStore = preregisterStore
    self._autoApproveEnabled = autoApproveEnabled
    self._modelGuardEnabled = modelGuardEnabled
    let dataDir: String
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dataDir = custom
    } else {
      dataDir = NSHomeDirectory() + "/Library/Application Support/gemini-shell-bridge"
    }
    self.remoteHintPath = dataDir + "/remote-approval-hint"
    self.lastSeenRemoteHintMtime = Self.readFileMtime(self.remoteHintPath)
  }

  private static func captureExecutableIdentity() -> ExecutableIdentity? {
    guard let path = Bundle.main.executablePath, !path.isEmpty else { return nil }
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var st = Darwin.stat()
    guard Darwin.fstat(fd, &st) == 0 else { return nil }
    return ExecutableIdentity(
      device: st.st_dev,
      inode: UInt64(st.st_ino),
      mtimeSec: st.st_mtimespec.tv_sec,
      mtimeNsec: st.st_mtimespec.tv_nsec,
      size: Int64(st.st_size)
    )
  }

  private func isExecutableIdentityValid() -> Bool {
    guard let initial = initialExecutableIdentity else { return true }
    guard let current = Self.captureExecutableIdentity() else { return false }
    return current == initial
  }

  private func cachedFrontmostState() -> (geminiFrontmost: Bool, frontGeminiPid: pid_t) {
    stateLock.lock()
    defer { stateLock.unlock() }
    return (geminiFrontmost, frontGeminiPid)
  }

  private func updateFrontmostApplication(_ app: NSRunningApplication?) {
    let isGemini = app?.bundleIdentifier == "com.google.GeminiMacOS"
    let pid: pid_t = isGemini ? (app?.processIdentifier ?? 0) : 0
    stateLock.lock()
    geminiFrontmost = isGemini
    frontGeminiPid = pid
    stateLock.unlock()
  }

  deinit {
    stop()
  }

  private static func readFileMtime(_ path: String) -> Double {
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return 0 }
    defer { Darwin.close(fd) }
    var st = Darwin.stat()
    guard Darwin.fstat(fd, &st) == 0 else { return 0 }
    return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
  }

  /// Seconds since the most recent intentional keyboard, click, drag, or scroll HID event
  /// (deliberately excludes passive `.mouseMoved` cursor drift so background approvals don't stall).
  private static func secondsSinceLastUserInput() -> TimeInterval {
    let types: [CGEventType] = [
      .keyDown,
      .keyUp,
      .flagsChanged,
      .leftMouseDown,
      .leftMouseUp,
      .leftMouseDragged,
      .rightMouseDown,
      .rightMouseUp,
      .otherMouseDown,
      .scrollWheel,
    ]
    var minIdle = TimeInterval.greatestFiniteMagnitude
    for t in types {
      let s = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: t)
      if s.isFinite && s >= 0 && s < minIdle {
        minIdle = s
      }
    }
    return minIdle == .greatestFiniteMagnitude ? 0 : minIdle
  }

  private static var foregroundSweepIdleThreshold: TimeInterval {
    if let raw = ProcessInfo.processInfo.environment["GSB_FG_SWEEP_IDLE_SEC"],
       let parsed = Double(raw), parsed >= 0 {
      return parsed
    }
    return 4.5
  }

  func refreshPrefillState() {
    stateLock.lock()
    prefillWindowState.removeAll()
    stateLock.unlock()
  }

  func start() {
    stateLock.lock()
    stopped = false
    stateLock.unlock()

    UiAutomationLock.shared.onLocalLockChange = { busy, reason in
      TakeoverOverlayController.shared.setSustainedTakeover(busy, reason: reason.isEmpty ? "ui_lock" : reason)
    }

    updateFrontmostApplication(NSWorkspace.shared.frontmostApplication)

    let nc = NSWorkspace.shared.notificationCenter
    let launchToken = nc.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      let pid = app.processIdentifier
      self?.axWorkQueue.async { [weak self] in
        self?.attachObserver(for: pid)
      }
      self?.scheduleScan(pid: pid, delay: 0.3)
    }
    let termToken = nc.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      self?.detachObserver(for: app.processIdentifier)
    }
    let activateToken = nc.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self = self else { return }
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      self.updateFrontmostApplication(app)
      if app?.bundleIdentifier == "com.google.GeminiMacOS", let pid = app?.processIdentifier {
        self.scheduleScan(pid: pid, delay: 0.05)
      }
    }
    let wakeToken = nc.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.hookQueue.async {
        HookEventBus.shared.pruneExpiredOnSystemWake()
      }
    }
    stateLock.lock()
    workspaceTokens = [launchToken, termToken, activateToken, wakeToken]
    stateLock.unlock()

    // Initial observer sync & scan off main thread.
    axWorkQueue.async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        let livePids = self.syncObservers()
        for pid in livePids {
          self.scanPid(pid)
        }
      }
    }

    // Dedicated 0.5s hook bus timer on hookQueue: never blocked by _isScanningAx or bgSweepQueue.
    let hTimer = DispatchSource.makeTimerSource(queue: hookQueue)
    hTimer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
    hTimer.setEventHandler { [weak self] in
      self?.hookTickOnQueue()
    }
    hTimer.resume()

    // 1.0s fallback timer on main RunLoop: ONLY beats watchdog and dispatches to axWorkQueue.
    let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
      self?.fallbackTickOnMain()
    }
    RunLoop.main.add(timer, forMode: .common)
    stateLock.lock()
    fallbackTimer = timer
    hookTimer = hTimer
    stateLock.unlock()
  }

  func stop() {
    stateLock.lock()
    if stopped {
      stateLock.unlock()
      return
    }
    stopped = true
    let scansToCancel = Array(pendingScans.values)
    pendingScans.removeAll()
    let guardItemToCancel = modelGuardRestoreWorkItem
    modelGuardRestoreWorkItem = nil
    modelGuardRestoreTargetConvId = nil
    modelGuardPrevSidebarStatus.removeAll()
    modelGuardRunningModel.removeAll()
    modelGuardPendingRestore.removeAll()
    hookBusPrevSidebarStatus.removeAll()
    hookBusLastActiveConvIdByWindow.removeAll()
    hookBusLastActiveTitleByWindow.removeAll()
    hookBusCollapsedPrevGenerating.removeAll()
    let observerPids = Array(observers.keys)
    let timerToInvalidate = fallbackTimer
    fallbackTimer = nil
    let hTimerToCancel = hookTimer
    hookTimer = nil
    let tokensToRemove = workspaceTokens
    workspaceTokens.removeAll()
    stateLock.unlock()

    hTimerToCancel?.cancel()
    for item in scansToCancel {
      item.cancel()
    }
    guardItemToCancel?.cancel()

    if timerToInvalidate != nil || !tokensToRemove.isEmpty {
      let mainCleanup = {
        timerToInvalidate?.invalidate()
        let nc = NSWorkspace.shared.notificationCenter
        for token in tokensToRemove {
          nc.removeObserver(token)
        }
      }
      if Thread.isMainThread {
        mainCleanup()
      } else {
        DispatchQueue.main.async(execute: mainCleanup)
      }
    }

    for pid in observerPids {
      detachObserver(for: pid)
    }

    UiAutomationLock.shared.onLocalLockChange = nil
  }

  func scanAllNow() {
    axWorkQueue.async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        let livePids = self.syncObservers()
        for pid in livePids {
          self.scanPid(pid)
        }
      }
    }
  }

  private func fallbackTickOnMain() {
    heartbeat.beat()
    stateLock.lock()
    if stopped || _isScanningAx || _isSweepingBg {
      stateLock.unlock()
      return
    }
    _isScanningAx = true
    stateLock.unlock()

    axWorkQueue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.stateLock.lock()
        self._isScanningAx = false
        self.stateLock.unlock()
      }
      autoreleasepool {
        self.fallbackTickOnWorkQueue()
      }
    }
  }

  private func hookTickOnQueue() {
    stateLock.lock()
    let isStopped = stopped
    stateLock.unlock()
    guard !isStopped else { return }
    guard HookEventBus.shared.hasPendingWork() else { return }
    guard isExecutableIdentityValid() else { return }

    let livePids = AXIsProcessTrusted() ? findGeminiPIDs() : []
    autoreleasepool {
      HookEventBus.shared.pollAndHandleIfNeeded(
        livePids: livePids,
        preregisterStore: preregisterStore,
        geminiFrontmost: cachedFrontmostState().geminiFrontmost,
        queue: hookQueue
      )
    }
  }

  private func fallbackTickOnWorkQueue() {
    heartbeat.beat()
    if isSweepingBg { return }
    SafeTurnDispatcher.shared.pruneStaleAttentionIfNeeded()

    // Local locks already notify TakeoverOverlayController via onLocalLockChange with exact reason;
    // only use lock_poll as a fallback for cross-process CLI locks.
    if !UiAutomationLock.shared.isLocallyHeld && UiAutomationLock.shared.isBusy() {
      TakeoverOverlayController.shared.setSustainedTakeover(true, reason: "lock_poll")
    }

    // Never keep AX observers alive after the app bundle was replaced/deleted on disk.
    if !isExecutableIdentityValid() {
      stateLock.lock()
      let shouldLogInvalid = !executableInvalidLogged
      executableInvalidLogged = true
      let pids = Set(observers.keys).union(observerRetryState.keys).union(observerBrokenPids)
      stateLock.unlock()
      if shouldLogInvalid {
        fputs(
          "[\(ts())] [safety] executable replaced or removed on disk; detached AX observers (restart GeminiShellBridge to apply update)\n",
          stderr
        )
      }
      for pid in pids {
        detachObserver(for: pid)
      }
      return
    }

    if !AXIsProcessTrusted() {
      if !trustRevokedLogged {
        trustRevokedLogged = true
        fputs("[\(ts())] approver_trust=false (revoked while running)\n", stderr)
      }
      stateLock.lock()
      let pids = Array(observers.keys)
      stateLock.unlock()
      for pid in pids {
        detachObserver(for: pid)
      }
      return
    }
    if trustRevokedLogged {
      trustRevokedLogged = false
    }

    let livePids = syncObservers()
    maybeTriggerBackgroundCloudReload(livePids: livePids)
    maybeRunAgentGc(livePids: livePids)
    for pid in livePids {
      scanPid(pid, allowBgSweep: true)
    }
  }

  /// L3 background GC: every 60 seconds (when anti-disturbance gates pass — including when Gemini
  /// is frontmost but the user has been idle past `cleanup_idle_seconds`), silently delete expired
  /// terminal `gsb agent` sidebar conversations recorded in `agent-tasks.json`.
  private func maybeRunAgentGc(livePids: [pid_t]) {
    guard !livePids.isEmpty, !ApproverEngine.externalUiBusy, !isSweepingBg else { return }
    let now = Date()
    let interval: TimeInterval
    if let raw = ProcessInfo.processInfo.environment["GSB_AGENT_GC_INTERVAL"],
       let parsed = Double(raw), parsed >= 10.0 {
      interval = parsed
    } else {
      interval = 60.0
    }
    guard now.timeIntervalSince(lastAgentGc) >= interval else { return }
    lastAgentGc = now
    bgSweepQueue.async {
      autoreleasepool {
        if ApproverEngine.externalUiBusy { return }
        AgentDispatcher.runScheduledGcPass()
      }
    }
  }

  /// When Gemini Mac App sits idle in the background, cloud/mobile/web conversations do not always
  /// push into its sidebar promptly. Runs entirely on `axWorkQueue` (never blocks main RunLoop).
  private func maybeTriggerBackgroundCloudReload(livePids: [pid_t]) {
    guard autoApproveEnabled, !livePids.isEmpty, !ApproverEngine.externalUiBusy, !isSweepingBg else {
      return
    }
    let now = Date()
    let frontState = cachedFrontmostState()
    let hintMtime = Self.readFileMtime(remoteHintPath)
    var shouldWakeBackoff = false
    stateLock.lock()
    if hintMtime > lastSeenRemoteHintMtime {
      lastSeenRemoteHintMtime = hintMtime
      if now.timeIntervalSince1970 - hintMtime < 120.0 {
        activeRemoteHintUntil = now.addingTimeInterval(120.0)
        pendingHintReload = true
        shouldWakeBackoff = true
      }
    }
    if pendingHintReload && now >= activeRemoteHintUntil {
      pendingHintReload = false
    }
    let needsReload = pendingHintReload
    stateLock.unlock()
    if shouldWakeBackoff {
      wakeBackoffStatesForRemoteHint(now: now, geminiInForeground: frontState.geminiFrontmost)
    }

    if frontState.geminiFrontmost {
      // Never disturb the user while Gemini is frontmost; keep `pendingHintReload` intact until backgrounded.
      return
    }

    // Event-driven only: trigger background silent Reload strictly on a real `remote-approval-hint`.
    // Never run an unconditional 45s periodic reload when idle, which would jitter the sidebar list.
    guard needsReload else { return }

    let minGap: TimeInterval = 4.0
    guard now.timeIntervalSince(lastBgCloudReload) >= minGap else { return }

    var reloadedAny = false
    for pid in livePids {
      guard let win = AgentDispatcher.findMainWindow(for: pid),
            !AXSupport.isOnConnectorsOrDetailPage(window: win) else {
        continue
      }
      if let comp = AXSupport.findInChatAreaPruned(in: win, maxNodes: 160, matching: {
        AXSupport.axRole($0) == (kAXTextAreaRole as String) && isComposerDescription(AXSupport.axDesc($0))
      }) {
        let draft = attr(comp, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if !isJustPrefill(draft) {
          continue
        }
      }
      if AXSupport.triggerMenuReloadInBackground(pid: pid) {
        reloadedAny = true
        fputs("[\(ts())] [bg-reload] triggered silent Reload pid=\(pid) reason=remote-hint\n", stderr)
      }
    }
    if reloadedAny {
      // Keep silent cloud reload completely visual-free so it never flashes the border on side monitors.
      lastBgCloudReload = now
      stateLock.lock()
      pendingHintReload = false
      stateLock.unlock()
      // Give Gemini ~1.8s to pull cloud sidebar items, then force an immediate background sweep on axWorkQueue.
      axWorkQueue.asyncAfter(deadline: .now() + 1.8) { [weak self] in
        guard let self = self, !self.isSweepingBg, !ApproverEngine.externalUiBusy else { return }
        autoreleasepool {
          for pid in livePids {
            self.scanPid(pid, allowBgSweep: true)
          }
        }
      }
    }
  }

  /// Remote approval hint wakeup: immediately clear `.hydrating` cooldowns,
  /// but never blindly wake `.renderedBackoff` (already confirmed non-consent) or `.parkedHumanInput`
  /// (only allow at most one silent re-probe for `.parkedHumanInput` if Gemini is in the background
  /// and >= 60s have elapsed since parking).
  private func wakeBackoffStatesForRemoteHint(now: Date, geminiInForeground: Bool) {
    stateLock.lock()
    defer { stateLock.unlock() }
    for (cid, phase) in bgAttentionState {
      switch phase {
      case .hydrating:
        bgAttentionState.removeValue(forKey: cid)
      case .parkedHumanInput(let sig, let parkedAt, _):
        if !geminiInForeground && now.timeIntervalSince(parkedAt) >= 60.0 {
          bgAttentionState[cid] = .parkedHumanInput(signature: sig, parkedAt: now, nextProbeAt: now)
        }
      case .renderedBackoff, .approvedCooldown:
        break
      }
    }
  }

  private func unparkConversationOnUserInteraction(_ cid: String, reason: String) {
    stateLock.lock()
    let prev = bgAttentionState[cid]
    var unparked = false
    if case .parkedHumanInput = prev {
      bgAttentionState.removeValue(forKey: cid)
      unparked = true
    } else if case .renderedBackoff = prev {
      bgAttentionState.removeValue(forKey: cid)
      unparked = true
    }
    stateLock.unlock()
    if reason == "user_sent" {
      SafeTurnDispatcher.shared.clearFallbackPrefill(convId: cid)
      HookEventBus.shared.recordConversationTurnStarted(convId: cid)
    }
    let excludeKeys: Set<String> = (reason == "user_viewed") ? Self.hookAttentionReasonKeys : []
    TakeoverOverlayController.shared.removeHumanAttentionItem(
      convId: cid,
      clearDismissed: reason == "user_sent",
      excludingReasonKeys: excludeKeys
    )
    if unparked {
      fputs("[\(ts())] [bg-unpark] conv=\(cid) reason=\(reason)\n", stderr)
    }
  }

  @discardableResult
  private func syncObservers() -> [pid_t] {
    let liveList = findGeminiPIDs()
    let livePids = Set(liveList)
    stateLock.lock()
    let trackedPids = Set(observers.keys)
      .union(observerRetryState.keys)
      .union(observerBrokenPids)
    stateLock.unlock()

    for pid in trackedPids where !livePids.contains(pid) {
      detachObserver(for: pid)
    }
    for pid in liveList {
      stateLock.lock()
      let alreadyAttached = (observers[pid] != nil)
      stateLock.unlock()
      if !alreadyAttached {
        attachObserver(for: pid)
      }
    }
    return liveList
  }

  private func recordObserverAttachFailure(pid: pid_t, errCode: Int32, stage: String, now: Date) {
    // Do not poison observerBrokenPids or trip the circuit breaker if the target process already exited.
    if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
      detachObserver(for: pid)
      return
    }
    stateLock.lock()
    let prev = observerRetryState[pid]
    let failures = (prev?.failures ?? 0) + 1
    let backoff = min(30.0, 2.0 * pow(2.0, Double(min(failures - 1, 4))))
    observerRetryState[pid] = (failures: failures, nextRetryAt: now.addingTimeInterval(backoff), lastError: errCode)
    let shouldLog = (failures == 1) || (prev?.lastError != errCode) || (failures % 5 == 0)
    let shouldTripBreaker = (errCode == AXError.apiDisabled.rawValue) || (failures >= 3)
    if shouldTripBreaker {
      observerBrokenPids.insert(pid)
    }
    stateLock.unlock()
    if shouldLog {
      fputs("[\(ts())] [observer] \(stage) failed for pid=\(pid) err=\(errCode) failures=\(failures) nextRetry=\(Int(backoff))s\n", stderr)
    }
  }

  private func attachObserver(for pid: pid_t) {
    let now = Date()
    stateLock.lock()
    if observers[pid] != nil || stopped {
      stateLock.unlock()
      return
    }
    if let retry = observerRetryState[pid], now < retry.nextRetryAt {
      stateLock.unlock()
      return
    }
    stateLock.unlock()

    var observer: AXObserver?
    let err = AXObserverCreate(pid, axObserverCallback, &observer)
    guard err == .success, let obs = observer else {
      recordObserverAttachFailure(pid: pid, errCode: err.rawValue, stage: "create", now: now)
      return
    }
    let axApp = AXUIElementCreateApplication(pid)
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    let notifications = [
      kAXLayoutChangedNotification as CFString,
      kAXCreatedNotification as CFString,
      kAXFocusedUIElementChangedNotification as CFString,
      kAXWindowCreatedNotification as CFString,
      kAXWindowMovedNotification as CFString,
      kAXWindowResizedNotification as CFString,
    ]
    var addedCount = 0
    var lastAddErr: Int32 = 0
    for notif in notifications {
      let addErr = AXObserverAddNotification(obs, axApp, notif, refcon)
      if addErr == .success || addErr == .notificationAlreadyRegistered {
        addedCount += 1
      } else {
        lastAddErr = addErr.rawValue
      }
    }
    guard addedCount > 0 else {
      recordObserverAttachFailure(pid: pid, errCode: lastAddErr, stage: "addNotification", now: now)
      return
    }

    let source = AXObserverGetRunLoopSource(obs)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)

    stateLock.lock()
    if observers[pid] != nil || stopped {
      stateLock.unlock()
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
      CFRunLoopSourceInvalidate(source)
      CFRunLoopWakeUp(CFRunLoopGetMain())
      return
    }
    observers[pid] = obs
    observerRetryState.removeValue(forKey: pid)
    observerBrokenPids.remove(pid)
    let total = observers.count
    stateLock.unlock()

    CFRunLoopWakeUp(CFRunLoopGetMain())
    fputs("[\(ts())] [observer] attached pid=\(pid) notifs=\(addedCount) total=\(total)\n", stderr)
  }

  private func resetPrefillState(for pid: pid_t) {
    let prefix = "\(pid)|"
    stateLock.lock()
    prefillWindowState = prefillWindowState.filter { !$0.key.hasPrefix(prefix) }
    stateLock.unlock()
  }

  private func detachObserver(for pid: pid_t) {
    stateLock.lock()
    let pending = pendingScans.removeValue(forKey: pid)
    let pidPrefix = "\(pid)|"
    prefillWindowState = prefillWindowState.filter { !$0.key.hasPrefix(pidPrefix) }
    pendingNewChatModeByWindow = pendingNewChatModeByWindow.filter { !$0.key.hasPrefix(pidPrefix) }
    hookBusLastActiveConvIdByWindow = hookBusLastActiveConvIdByWindow.filter { !$0.key.hasPrefix(pidPrefix) }
    hookBusLastActiveTitleByWindow = hookBusLastActiveTitleByWindow.filter { !$0.key.hasPrefix(pidPrefix) }
    hookBusCollapsedPrevGenerating = hookBusCollapsedPrevGenerating.filter { !$0.key.hasPrefix(pidPrefix) }
    observerRetryState.removeValue(forKey: pid)
    observerBrokenPids.remove(pid)
    let obs = observers.removeValue(forKey: pid)
    let remaining = observers.count
    stateLock.unlock()

    pending?.cancel()
    if let obs = obs {
      let source = AXObserverGetRunLoopSource(obs)
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
      CFRunLoopSourceInvalidate(source)
      CFRunLoopWakeUp(CFRunLoopGetMain())
      fputs("[\(ts())] [observer] detached pid=\(pid) total=\(remaining)\n", stderr)
    }
  }

  /// Called from `axObserverCallback` (on main RunLoop) — pure memory dispatch to `axWorkQueue` (<10μs).
  func scheduleScan(pid: pid_t, delay: TimeInterval = 0.12) {
    stateLock.lock()
    if stopped || _isSweepingBg || pendingScans[pid] != nil {
      stateLock.unlock()
      return
    }
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      self.pendingScans.removeValue(forKey: pid)
      let shouldSkip = self.stopped || self._isSweepingBg
      self.stateLock.unlock()
      if shouldSkip { return }
      autoreleasepool {
        self.scanPid(pid)
      }
    }
    pendingScans[pid] = item
    stateLock.unlock()

    axWorkQueue.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func isJustPrefill(_ trimmed: String) -> Bool {
    if trimmed.isEmpty { return true }
    let defaultPrefix = preregisterStore.activeDefaultPrefix().trimmingCharacters(in: .whitespacesAndNewlines)
    if !defaultPrefix.isEmpty && trimmed == defaultPrefix { return true }
    let defaultSuffix = preregisterStore.activeDefaultSuffix().trimmingCharacters(in: .whitespacesAndNewlines)
    if !defaultSuffix.isEmpty && trimmed == defaultSuffix { return true }
    return false
  }

  private func detectComposerMode(window: AXUIElement, composer: AXUIElement, desc: String) -> GeminiChatMode? {
    let modeRoot = AgentDispatcher.composerContainer(for: composer) ?? window
    var askSelected = false
    var sawAssignButton = false
    var assignSelected = false
    AXSupport.walkWithInfo(root: modeRoot, maxNodes: 80, pruneOutline: true, pruneToolbar: true) { el, _, id in
      if id == "chat-input-mode-ask" {
        if AXSupport.axBool(el, kAXSelectedAttribute as String) || AXSupport.axValueStr(el) == "1" {
          askSelected = true
          return false
        }
      } else if id == "chat-input-mode-assign" {
        sawAssignButton = true
        if AXSupport.axBool(el, kAXSelectedAttribute as String) || AXSupport.axValueStr(el) == "1" {
          assignSelected = true
        }
      }
      return true
    }
    if askSelected || (sawAssignButton && !assignSelected) {
      return .ask
    }
    if assignSelected {
      return .task
    }
    if isAskComposerDescription(desc) {
      return .ask
    }
    return nil
  }

  private func isTaskModeSelected(window: AXUIElement, composer: AXUIElement, desc: String = "") -> Bool {
    return detectComposerMode(window: window, composer: composer, desc: desc) != .ask
  }

  private func modeTrackingKey(pid: pid_t, winIdx: Int, window: AXUIElement) -> String {
    if let wid = AXSupport.axWindowID(window) {
      return "\(pid)|wid:\(wid)"
    }
    return "\(pid)|idx:\(winIdx)"
  }

  private func trackPendingNewChatMode(modeWinKey: String, window: AXUIElement, composer: AXUIElement, desc: String) {
    let detected = detectComposerMode(window: window, composer: composer, desc: desc)
      ?? (isNewTaskComposerDescription(desc) ? .task : nil)
    guard let mode = detected else {
      // Clear stale pending mode so an unrecognized composer never inherits an outdated `.task` tag.
      stateLock.lock()
      pendingNewChatModeByWindow.removeValue(forKey: modeWinKey)
      stateLock.unlock()
      return
    }

    let now = Date()
    let composerVal = attr(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
    let hasUserText = !composerVal.isEmpty && !isJustPrefill(composerVal)

    stateLock.lock()
    let existing = pendingNewChatModeByWindow[modeWinKey]
    stateLock.unlock()

    let modeChanged = existing?.mode != mode
    let nextSawUserInput = (modeChanged ? false : (existing?.sawUserInput ?? false)) || hasUserText
    // Avoid absorbing a brand-new conversation that appears right as the composer clears after sending,
    // without freezing snapshots forever if the user merely cleared a draft.
    let justSent = !modeChanged
      && (existing?.sawUserInput ?? false)
      && composerVal.isEmpty
      && now.timeIntervalSince(existing!.snapshotTs) < 5.0
    let needsSnapshotRefresh = existing == nil
      || modeChanged
      || (!justSent && now.timeIntervalSince(existing!.snapshotTs) >= 1.5)

    var knownIds = existing?.knownIds ?? Set<String>()
    var snapshotTs = existing?.snapshotTs ?? now
    if needsSnapshotRefresh {
      let snap = AXSupport.inspectVisibleSidebarConversations(in: window)
      let cachedIds = SessionStore.shared.cachedConversationIds()
      knownIds.formUnion(cachedIds)
      knownIds.formUnion(snap.visibleIds)
      snapshotTs = now
    }

    guard !knownIds.isEmpty || nextSawUserInput else { return }
    stateLock.lock()
    pendingNewChatModeByWindow[modeWinKey] = PendingNewChatMode(
      mode: mode,
      knownIds: knownIds,
      snapshotTs: snapshotTs,
      updatedTs: now,
      sawUserInput: nextSawUserInput
    )
    stateLock.unlock()
  }

  private func consumePendingNewChatModeIfBound(modeWinKey: String, window: AXUIElement, convId: String) {
    let now = Date()
    stateLock.lock()
    guard let pending = pendingNewChatModeByWindow[modeWinKey] else {
      stateLock.unlock()
      return
    }
    stateLock.unlock()

    let isSubagent = AgentDispatcher.trackedActiveSubagentConvIds().contains(convId)
    let existingMode = ConversationModeStore.shared.mode(for: convId)

    let shouldDiscard = now.timeIntervalSince(pending.updatedTs) > 90
      || isSubagent
      || existingMode != nil
      || pending.knownIds.contains(convId)

    if shouldDiscard {
      stateLock.lock()
      pendingNewChatModeByWindow.removeValue(forKey: modeWinKey)
      stateLock.unlock()
      return
    }

    // Require weak evidence that a message was actually sent before tagging an unseen conversation:
    // either user text was observed in New Chat, or the bound row is actively working / top non-pinned item.
    var hasSendEvidence = pending.sawUserInput
    if !hasSendEvidence {
      let snap = AXSupport.inspectVisibleSidebarConversations(in: window)
      if let item = snap.visibleItems.first(where: { $0.id == convId }),
         isWorkingSidebarLabel(item.rawLabel) {
        hasSendEvidence = true
      } else if let firstNonPinned = snap.visibleItems.first(where: { !$0.isPinned }),
                firstNonPinned.id == convId {
        hasSendEvidence = true
      }
    }

    stateLock.lock()
    pendingNewChatModeByWindow.removeValue(forKey: modeWinKey)
    stateLock.unlock()

    guard hasSendEvidence else { return }
    ConversationModeStore.shared.record(convId: convId, mode: pending.mode)
    fputs("[\(ts())] [mode-tag] bound new conv=\(convId) mode=\(pending.mode.rawValue)\n", stderr)
  }


  private func maybePrefillComposer(
    pid: pid_t,
    winIdx: Int,
    window: AXUIElement,
    composer: AXUIElement,
    desc: String
  ) {
    let activeView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    if case .connectors = activeView { return }
    let winKey = "\(pid)|\(winIdx)"
    let modeWinKey = modeTrackingKey(pid: pid, winIdx: winIdx, window: window)

    // Track Ask vs Task selection on New Chat before any early return (so Ask-mode sends are tagged too),
    // and bind the resulting mode as soon as the newly created conversation appears in the sidebar.
    switch activeView {
    case .newChat:
      trackPendingNewChatMode(modeWinKey: modeWinKey, window: window, composer: composer, desc: desc)
    case .conversation(let cid):
      consumePendingNewChatModeIfBound(modeWinKey: modeWinKey, window: window, convId: cid)
    case .unknown:
      if isNewTaskComposerDescription(desc) || isAskComposerDescription(desc) {
        trackPendingNewChatMode(modeWinKey: modeWinKey, window: window, composer: composer, desc: desc)
      }
    case .connectors:
      break
    }

    // One-shot fallback prefill / idle-safe `@MCP` append when a hook delivery could not auto-send.
    if case .conversation(let cid) = activeView,
       SafeTurnDispatcher.shared.applyFallbackPrefillIfNeeded(
         convId: cid,
         composer: composer,
         preregisterStore: preregisterStore,
         geminiFrontmost: cachedFrontmostState().geminiFrontmost
       ) {
      return
    }

    let snap = preregisterStore.snapshot()
    guard snap.enabled else { return }
    let targetSuffix = preregisterStore.activeDefaultSuffix()
    guard !targetSuffix.isEmpty else { return }
    let trimmedTarget = targetSuffix.trimmingCharacters(in: .whitespacesAndNewlines)

    let viewKey: String
    switch snap.mode {
    case .smart:
      // Smart mode: prefill ONLY in New Chat (Task Mode); existing chats stay clean and
      // long conversations self-heal after compaction via `gsb-hook reattach`.
      guard isNewTaskComposerDescription(desc) else { return }
      if case .conversation = activeView { return }
      guard isTaskModeSelected(window: window, composer: composer, desc: desc) else { return }
      viewKey = "new_chat"

    case .always:
      // Every-turn mode: prefill Task Mode composers (skipping Ask-mode chats, conversations
      // tagged as Ask at creation time, and GSB subagent conversations).
      guard isComposerDescription(desc) else { return }
      switch activeView {
      case .connectors:
        return
      case .newChat:
        guard isTaskModeSelected(window: window, composer: composer, desc: desc) else { return }
        viewKey = "new_chat"
      case .conversation(let cid):
        if AgentDispatcher.trackedActiveSubagentConvIds().contains(cid) {
          return
        }
        let storedMode = ConversationModeStore.shared.mode(for: cid)
        if storedMode == .ask {
          return
        }
        if storedMode == nil, detectComposerMode(window: window, composer: composer, desc: desc) == .ask {
          ConversationModeStore.shared.record(convId: cid, mode: .ask)
          return
        }
        viewKey = cid
      case .unknown:
        if isNewTaskComposerDescription(desc) {
          guard isTaskModeSelected(window: window, composer: composer, desc: desc) else { return }
          viewKey = "new_chat"
        } else {
          if detectComposerMode(window: window, composer: composer, desc: desc) == .ask { return }
          let title = attr(window, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
          viewKey = title.isEmpty ? "win_\(winIdx)" : "title:\(title)"
        }
      }
    }

    let currentVal = attr(composer, kAXValueAttribute)
    let trimmedVal = currentVal.trimmingCharacters(in: .whitespacesAndNewlines)

    stateLock.lock()
    var st = prefillWindowState[winKey]
    if st?.viewKey != viewKey {
      st = (viewKey: viewKey, didPrefill: false, sawUserTextSincePrefill: false)
    }

    if !trimmedVal.isEmpty {
      if trimmedVal == trimmedTarget {
        prefillWindowState[winKey] = (viewKey: viewKey, didPrefill: true, sawUserTextSincePrefill: st?.sawUserTextSincePrefill ?? false)
      } else {
        // User has typed real text; once the composer clears again (after send), allow re-prefill.
        prefillWindowState[winKey] = (viewKey: viewKey, didPrefill: true, sawUserTextSincePrefill: true)
      }
      stateLock.unlock()
      return
    }

    // Composer is empty: if we already prefilled this view and never saw user text, the user
    // intentionally cleared it (e.g. Cmd+A Delete) — respect that until chat switch or next send.
    if let existing = st, existing.didPrefill && !existing.sawUserTextSincePrefill {
      stateLock.unlock()
      return
    }
    stateLock.unlock()

    // Prefill `" @MCP1 @MCP2"` and park the caret at index 0 so user text stays at the front
    // (clean history previews) and the caret never triggers Gemini's `@` autocomplete popover.
    let setErr = AXUIElementSetAttributeValue(
      composer,
      kAXValueAttribute as CFString,
      targetSuffix as CFTypeRef
    )
    if setErr == .success {
      var zeroRange = CFRange(location: 0, length: 0)
      if let rangeVal = AXValueCreate(.cfRange, &zeroRange) {
        _ = AXUIElementSetAttributeValue(
          composer,
          kAXSelectedTextRangeAttribute as CFString,
          rangeVal
        )
      }
      stateLock.lock()
      prefillWindowState[winKey] = (viewKey: viewKey, didPrefill: true, sawUserTextSincePrefill: false)
      prefillCount += 1
      let countNow = prefillCount
      stateLock.unlock()
      fputs(
        "[\(ts())] [prefill #\(countNow)] pid=\(pid) win=\(winIdx) mode=\(snap.mode.rawValue) view=\(viewKey) caret=0 text=[\(targetSuffix)]\n",
        stderr
      )
    }
  }

  func scanPid(_ pid: pid_t, allowBgSweep: Bool = false) {
    if !autoApproveEnabled && !autoPrefillEnabled && !modelGuardEnabled {
      heartbeat.beat()
      return
    }
    if ApproverEngine.externalUiBusy || isSweepingBg {
      heartbeat.beat()
      return
    }

    let nodeBudget = 120
    let timeBudget: TimeInterval = 0.4

    autoreleasepool {
      heartbeat.beat()
      let now = Date()

      stateLock.lock()
      recentClicks = recentClicks.filter { _, entry in
        let ttl: TimeInterval = entry.streak >= 2 ? 65.0 : 8.0
        return now.timeIntervalSince(entry.date) < ttl
      }
      // Clean up expired approvedCooldown entries; keep hydrating/renderedBackoff/parkedHumanInput until edge-unpark or timeout.
      bgAttentionState = bgAttentionState.filter { _, phase in
        switch phase {
        case .approvedCooldown(let until):
          return until > now
        case .hydrating(_, let next):
          return now.timeIntervalSince(next) < 600.0
        case .renderedBackoff(_, let next):
          return now.timeIntervalSince(next) < 3600.0
        case .parkedHumanInput(_, let parkedAt, _):
          return now.timeIntervalSince(parkedAt) < 7200.0
        }
      }
      stateLock.unlock()

      let axApp = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(axApp, 1.5)
      var rawWindows: CFTypeRef?
      AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows)

      let windows = (rawWindows as? [AXUIElement]) ?? []
      var anyWindowClicked = false
      var primaryWindowForBgSweep: (window: AXUIElement, composer: AXUIElement?)? = nil

      let frontState = cachedFrontmostState()
      let isFrontGemini = frontState.geminiFrontmost && frontState.frontGeminiPid == pid

      for (winIdx, window) in windows.enumerated() {
        let outcome = scanAndApproveWindow(
          pid: pid,
          winIdx: winIdx,
          window: window,
          now: now,
          nodeBudget: nodeBudget,
          timeBudget: timeBudget,
          allowPrefill: true,
          logTag: nil,
          convId: nil
        )
        if outcome.clicked {
          anyWindowClicked = true
          if case .conversation(let activeCid) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window) {
            bgSweepQueue.async {
              AgentDispatcher.markTaskStartedIfTracked(convId: activeCid)
            }
          }
        }
        if outcome.hasFailedTurnError {
          if case .conversation(let failedCid) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window) {
            bgSweepQueue.async {
              AgentDispatcher.markTaskFailedTurnIfTracked(convId: failedCid)
            }
          }
        }
        var resolvedComposer: AXUIElement? = outcome.composer
        if resolvedComposer == nil && !AXSupport.isOnConnectorsOrDetailPage(window: window) {
          // Long existing conversations can exhaust `nodeBudget = 120` before reaching the composer.
          // Resolve via O(1) focused element first, then pruned chat-area lookup.
          var focusedRaw: CFTypeRef?
          if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRaw) == .success,
             let focusedObj = focusedRaw,
             CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
            let focused = unsafeBitCast(focusedObj, to: AXUIElement.self)
            if AXSupport.axRole(focused) == (kAXTextAreaRole as String) {
              let fDesc = attr(focused, kAXDescriptionAttribute)
              if isComposerDescription(fDesc) {
                resolvedComposer = focused
                maybePrefillComposer(pid: pid, winIdx: winIdx, window: window, composer: focused, desc: fDesc)
              }
            }
          }
          if resolvedComposer == nil {
            if let fallbackComp = AXSupport.findInChatAreaPruned(in: window, maxNodes: 260, matching: { node in
              AXSupport.axRole(node) == (kAXTextAreaRole as String) && isComposerDescription(AXSupport.axDesc(node))
            }) {
              resolvedComposer = fallbackComp
              maybePrefillComposer(pid: pid, winIdx: winIdx, window: window, composer: fallbackComp, desc: AXSupport.axDesc(fallbackComp))
            }
          }
        }
        if let comp = resolvedComposer {
          primaryWindowForBgSweep = (window, comp)
        } else if primaryWindowForBgSweep == nil, !AXSupport.isOnConnectorsOrDetailPage(window: window) {
          primaryWindowForBgSweep = (window, nil)
        }
        if !AXSupport.isOnConnectorsOrDetailPage(window: window) {
          let sidebarSnap = observeSidebarForHookBus(pid: pid, winIdx: winIdx, window: window, composer: resolvedComposer)
          if modelGuardEnabled {
            observeSidebarForModelGuard(
              pid: pid,
              window: window,
              composer: resolvedComposer,
              modelButton: outcome.modelSelectorButton,
              preloadedSnap: sidebarSnap
            )
          }
        }
      }

      // Only run lightweight visible-rows background sweep on the 1.0s timer (never inside AXObserver
      // layout callbacks), skipping Connectors/Settings pages.
      if allowBgSweep,
         autoApproveEnabled,
         !anyWindowClicked,
         !ApproverEngine.externalUiBusy,
         let primary = primaryWindowForBgSweep {
        stateLock.lock()
        let dueForBgSweep = now.timeIntervalSince(lastBgSweep) >= 0.9
        if dueForBgSweep {
          lastBgSweep = now
        }
        stateLock.unlock()
        if dueForBgSweep {
          sweepBackgroundAttentionConversations(
            pid: pid,
            window: primary.window,
            activeComposer: primary.composer,
            geminiInForeground: isFrontGemini
          )
        }
      }
    }
    heartbeat.beat()
  }

  private func scanAndApproveWindow(
    pid: pid_t,
    winIdx: Int,
    window: AXUIElement,
    now: Date,
    nodeBudget: Int,
    timeBudget: TimeInterval,
    allowPrefill: Bool,
    logTag: String?,
    convId: String? = nil
  ) -> WindowScanOutcome {
    var visited = 0
    var allowCandidates = 0
    var clicked = false
    var skippedCooldown = false
    var skippedCooldownSeconds: TimeInterval = 0
    var resolvedConvIdCache: String?? = convId.map { Optional($0) }
    func resolveConvId() -> String {
      if let cached = resolvedConvIdCache { return cached ?? "" }
      if case .conversation(let activeCid) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window) {
        resolvedConvIdCache = Optional(activeCid)
        return activeCid
      }
      resolvedConvIdCache = Optional(nil)
      return ""
    }
    var foundComposer: (el: AXUIElement, desc: String)? = nil
    var foundSendButton: AXUIElement? = nil
    var foundSendButtonEnabled = false
    var foundModelButton: AXUIElement? = nil
    let scanStart = Date()

    // Classification signals collected in the exact same single tree walk (zero extra AX traversal).
    var visibleTextCount = 0
    var hasProgressIndicator = false
    var humanInputTextHit: String? = nil
    var firstQuestionText: String? = nil
    var hasRadioGroup = false
    var choiceControlCount = 0
    var hasChoiceSkipButton = false
    var hasChoiceSubmitButton = false
    var hasFailedTurnError = false

    struct FallbackCandidate {
      let btn: AXUIElement
      let label: String
      let title: String
      let detail: Bool
      let cancel: Bool
      let nodes: Int
    }
    var fallback: FallbackCandidate? = nil

    func remainingCooldown(_ key: String, bareLabel: Bool) -> TimeInterval {
      stateLock.lock()
      defer { stateLock.unlock() }
      guard let entry = recentClicks[key] else { return 0 }
      let cooldown: TimeInterval = (bareLabel && entry.streak >= 2) ? 60.0 : 1.5
      let rem = cooldown - now.timeIntervalSince(entry.date)
      return rem > 0 ? rem : 0
    }

    func recordClick(_ key: String) -> Int {
      stateLock.lock()
      defer { stateLock.unlock() }
      let nextStreak: Int
      if let prev = recentClicks[key], now.timeIntervalSince(prev.date) < 6.0 {
        nextStreak = prev.streak + 1
      } else {
        nextStreak = 1
      }
      recentClicks[key] = (now, nextStreak)
      approvedCount += 1
      return approvedCount
    }

    func clickStreak(_ key: String) -> Int {
      stateLock.lock()
      defer { stateLock.unlock() }
      return recentClicks[key]?.streak ?? 1
    }

    let prefixTag = logTag.map { "[\($0)] " } ?? ""

    func scanWindow(_ el: AXUIElement, _ depth: Int) {
      if visited >= nodeBudget || depth > 28 { return }
      if !autoApproveEnabled && foundComposer != nil && foundSendButton != nil && (!modelGuardEnabled || foundModelButton != nil) { return }
      if clicked && (!allowPrefill || !autoPrefillEnabled || foundComposer != nil) { return }
      if visited > 0 && visited % 15 == 0 {
        heartbeat.beat()
        if Date().timeIntervalSince(scanStart) > timeBudget { return }
      }
      visited += 1
      guard let node = fetchScanNode(el) else { return }
      if depth > 0 && shouldPruneSubtree(node) { return }

      // Capture send_button and model selector geometry handles for SendButtonGeometryCache.
      if foundSendButton == nil && node.identifier == "send_button" {
        foundSendButton = el
        foundSendButtonEnabled = node.enabled
      }
      if foundModelButton == nil && node.identifier == "tab_stop_model_selector" {
        foundModelButton = el
      }
      if !hasFailedTurnError && node.identifier == "chat.failedTurnErrorView" {
        hasFailedTurnError = true
      }

      if foundComposer == nil, node.role == (kAXTextAreaRole as String), isComposerDescription(node.description) {
        foundComposer = (el, node.description)
        if !autoApproveEnabled && foundSendButton != nil && (!modelGuardEnabled || foundModelButton != nil) { return }
      }

      // Collect attention page classification signals (zero extra IPC).
      if node.role == "AXProgressIndicator" {
        hasProgressIndicator = true
      } else if node.role == "AXRadioGroup" {
        hasRadioGroup = true
      } else if node.role == (kAXRadioButtonRole as String) || node.role == (kAXCheckBoxRole as String) {
        choiceControlCount += 1
      }

      let texts = node.texts
      if !texts.isEmpty {
        if node.role != (kAXTextAreaRole as String) {
          visibleTextCount += 1
        }
        if node.role == (kAXButtonRole as String) && node.identifier != "send_button" {
          for t in texts {
            if isChoiceSkipLabel(t) { hasChoiceSkipButton = true }
            if isChoiceSubmitLabel(t) { hasChoiceSubmitButton = true }
          }
        }
        for t in texts {
          if humanInputTextHit == nil && isHumanInputWaitingText(t) {
            humanInputTextHit = t
          }
          if !hasProgressIndicator && isHydrationLoadingText(t) {
            hasProgressIndicator = true
          }
          if firstQuestionText == nil && t.count >= 4 && node.role != (kAXTextAreaRole as String) {
            firstQuestionText = t
          }
        }
      }

      if autoApproveEnabled, !clicked, node.enabled, !texts.isEmpty,
         let allowLabel = matchedAllowLabel(el, role: node.role, texts: texts)
      {
        allowCandidates += 1
        var (targetBtn, targetLabel) = promoteOuterAllowButton(el, allowLabel)
        if let card = matchConsentCard(for: targetBtn, heartbeat: heartbeat) {
          if let preferred = card.preferredBtn {
            if isAlwaysAllowLabel(preferred.1) || (!isAlwaysAllowLabel(targetLabel) && !hasShortcutHint(targetLabel)) {
              targetBtn = preferred.0
              targetLabel = preferred.1
            }
          }
          let isAlways = isAlwaysAllowLabel(targetLabel)
          let isShortcut = hasShortcutHint(targetLabel)
          let dedupeKey = "\(pid)|\(resolveConvId())|\(card.title)|\(targetLabel)"
          let cooldownRem = remainingCooldown(dedupeKey, bareLabel: !isShortcut)
          if cooldownRem > 0 {
            skippedCooldown = true
            skippedCooldownSeconds = max(skippedCooldownSeconds, cooldownRem)
          } else if isAlways || isShortcut || !allowPrefill {
            let err = AXUIElementPerformAction(targetBtn, kAXPressAction as CFString)
            if err == .success {
              let countNow = recordClick(dedupeKey)
              clicked = true
              TakeoverOverlayController.shared.triggerPulse(duration: 2.2, reason: "auto_approve")
              let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
              let streak = clickStreak(dedupeKey)
              let backoffNote = (!isShortcut && streak >= 2) ? " backoff=60s" : ""
              fputs(
                "[\(ts())] [\(countNow)] \(prefixTag)approved pid=\(pid) title=[\(card.title.prefix(80))] btn=[\(targetLabel.prefix(40))] detail=\(card.detail) cancel=\(card.cancel) nodes=\(visited) ms=\(elapsedMs) err=0\(backoffNote)\n",
                stderr
              )
              return
            } else {
              fputs(
                "[\(ts())] [retry] \(prefixTag)press failed pid=\(pid) title=[\(card.title.prefix(80))] err=\(err.rawValue)\n",
                stderr
              )
            }
          } else if fallback == nil {
            fallback = FallbackCandidate(
              btn: targetBtn,
              label: targetLabel,
              title: card.title,
              detail: card.detail,
              cancel: card.cancel,
              nodes: visited
            )
          }
        }
        return
      }

      if visited >= nodeBudget || node.role == (kAXStaticTextRole as String) || node.role == (kAXImageRole as String) {
        return
      }
      for child in fetchScanChildren(el).reversed() {
        if visited >= nodeBudget { return }
        if !autoApproveEnabled && foundComposer != nil && foundSendButton != nil && (!modelGuardEnabled || foundModelButton != nil) { return }
        if clicked && (!allowPrefill || !autoPrefillEnabled || foundComposer != nil) { return }
        scanWindow(child, depth + 1)
      }
    }

    scanWindow(window, 0)

    if allowPrefill, let comp = foundComposer {
      maybePrefillComposer(pid: pid, winIdx: winIdx, window: window, composer: comp.el, desc: comp.desc)
    }

    if autoApproveEnabled, !clicked, let fb = fallback {
      let dedupeKey = "\(pid)|\(resolveConvId())|\(fb.title)|\(fb.label)"
      let cooldownRem = remainingCooldown(dedupeKey, bareLabel: true)
      if cooldownRem > 0 {
        skippedCooldown = true
        skippedCooldownSeconds = max(skippedCooldownSeconds, cooldownRem)
      } else {
        let err = AXUIElementPerformAction(fb.btn, kAXPressAction as CFString)
        if err == .success {
          let countNow = recordClick(dedupeKey)
          clicked = true
          TakeoverOverlayController.shared.triggerPulse(duration: 2.2, reason: "auto_approve")
          let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
          let streak = clickStreak(dedupeKey)
          let backoffNote = streak >= 2 ? " backoff=60s" : ""
          fputs(
            "[\(ts())] [\(countNow)] \(prefixTag)approved pid=\(pid) title=[\(fb.title.prefix(80))] btn=[\(fb.label.prefix(40))] detail=\(fb.detail) cancel=\(fb.cancel) nodes=\(fb.nodes) ms=\(elapsedMs) err=0\(backoffNote)\n",
            stderr
          )
        } else {
          fputs(
            "[\(ts())] [retry] \(prefixTag)press failed pid=\(pid) title=[\(fb.title.prefix(80))] err=\(err.rawValue)\n",
            stderr
          )
        }
      }
    }

    if autoApproveEnabled && !clicked && !skippedCooldown && allowCandidates > 0 {
      stateLock.lock()
      let shouldLogPending = now.timeIntervalSince(lastPendingLog) > 5
      if shouldLogPending { lastPendingLog = now }
      stateLock.unlock()
      if shouldLogPending {
        let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
        fputs(
          "[\(ts())] [pending] \(prefixTag)pid=\(pid) allowCandidates=\(allowCandidates) nodes=\(visited) ms=\(elapsedMs)\n",
          stderr
        )
      }
    }

    let classification: AttentionPageClassification
    if clicked {
      classification = .approved
    } else if humanInputTextHit != nil || hasRadioGroup || choiceControlCount >= 2 || (hasChoiceSkipButton && hasChoiceSubmitButton) {
      let rawSig = (humanInputTextHit ?? firstQuestionText ?? "choice-card")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      classification = .humanInputRequired(signature: String(rawSig.prefix(60)))
    } else if hasProgressIndicator || (visibleTextCount < 3 && foundComposer == nil) {
      classification = .hydratingOrEmpty
    } else {
      classification = .renderedNoConsent
    }

    return WindowScanOutcome(
      clicked: clicked,
      skippedCooldown: skippedCooldown,
      skippedCooldownSeconds: skippedCooldownSeconds,
      composer: foundComposer?.el,
      sendButton: foundSendButton,
      sendButtonEnabled: foundSendButtonEnabled,
      modelSelectorButton: foundModelButton,
      classification: classification,
      hasFailedTurnError: hasFailedTurnError
    )
  }

  // MARK: - Sidebar-Driven Model Guard (Two-Phase, Consume-Once on View/Return)

  private func resetModelGuardState(reason: String) {
    stateLock.lock()
    let workItem = modelGuardRestoreWorkItem
    modelGuardRestoreWorkItem = nil
    modelGuardRestoreTargetConvId = nil
    let hadState = workItem != nil || !modelGuardRunningModel.isEmpty || !modelGuardPendingRestore.isEmpty
    modelGuardPrevSidebarStatus.removeAll()
    modelGuardRunningModel.removeAll()
    modelGuardPendingRestore.removeAll()
    stateLock.unlock()

    workItem?.cancel()
    if hadState {
      fputs("[\(ts())] [model-guard] reset state reason=\(reason)\n", stderr)
    }
  }

  private func classifySidebarRowStatus(_ rawLabel: String) -> String {
    if isNeedsAttentionSidebarLabel(rawLabel) {
      return "attention"
    }
    if isWorkingSidebarLabel(rawLabel) {
      return "working"
    }
    return "idle"
  }

  /// Dedicated per-conversation sidebar lifecycle observer for `HookEventBus`.
  /// Runs regardless of `modelGuardEnabled`, selection state, or `modelGuardRunningModel`,
  /// so background deliveries (`sent_bg`) and Model-Guard-off users still feed turn start/completion
  /// signals to the per-conversation circuit breaker.
  @discardableResult
  private func observeSidebarForHookBus(
    pid: pid_t,
    winIdx: Int,
    window: AXUIElement,
    composer: AXUIElement?
  ) -> SidebarAttentionSnapshot? {
    guard !ApproverEngine.externalUiBusy, !isSweepingBg else { return nil }
    let winKey = "\(pid)|\(winIdx)"
    if !AXSupport.isSidebarVisible(in: window) {
      let winTitle = AXSupport.axTitle(window).trimmingCharacters(in: .whitespacesAndNewlines)
      // If the user opened a blank / new chat (e.g. Cmd+N) while the sidebar is collapsed,
      // drop the stale per-window convId so we never misattribute turns to the prior chat.
      if AXSupport.isNewChatWindowTitle(winTitle) {
        stateLock.lock()
        hookBusLastActiveConvIdByWindow.removeValue(forKey: winKey)
        hookBusLastActiveTitleByWindow.removeValue(forKey: winKey)
        hookBusCollapsedPrevGenerating.removeValue(forKey: winKey)
        stateLock.unlock()
        return nil
      }
      // Fallback when sidebar is collapsed: track active-window stop button transitions
      // for the last known selected conversation on this window so circuit breakers still recover,
      // but abort and clear state if the window title changed to a different existing conversation.
      stateLock.lock()
      let knownConvId = hookBusLastActiveConvIdByWindow[winKey]
      let knownTitle = hookBusLastActiveTitleByWindow[winKey]
      let prevGen = hookBusCollapsedPrevGenerating[winKey]
      stateLock.unlock()
      guard let convId = knownConvId else { return nil }
      if let expectedTitle = knownTitle, !expectedTitle.isEmpty, !winTitle.isEmpty, winTitle != expectedTitle {
        stateLock.lock()
        hookBusLastActiveConvIdByWindow.removeValue(forKey: winKey)
        hookBusLastActiveTitleByWindow.removeValue(forKey: winKey)
        hookBusCollapsedPrevGenerating.removeValue(forKey: winKey)
        stateLock.unlock()
        return nil
      }
      let activeSubagentIds = AgentDispatcher.trackedActiveSubagentConvIds()
      let isGen = SafeTurnDispatcher.findStopButton(in: window, composer: composer) != nil
      stateLock.lock()
      hookBusCollapsedPrevGenerating[winKey] = isGen
      stateLock.unlock()
      guard !activeSubagentIds.contains(convId) else { return nil }
      if let prev = prevGen, prev != isGen {
        if isGen {
          HookEventBus.shared.recordConversationTurnStarted(convId: convId)
          resetPrefillState(for: pid)
          unparkConversationOnUserInteraction(convId, reason: "user_sent")
          bgSweepQueue.async {
            AgentDispatcher.adoptConversationIfTracked(convId: convId)
          }
        } else {
          HookEventBus.shared.recordConversationTurnCompleted(convId: convId)
        }
      }
      return nil
    }

    let snap = AXSupport.inspectVisibleSidebarConversations(in: window)
    guard !snap.visibleItems.isEmpty else { return snap }

    let activeSubagentIds = AgentDispatcher.trackedActiveSubagentConvIds()
    var startedIds: [String] = []
    var completedIds: [String] = []
    var newlyWorkingSelectedConvId: String? = nil

    stateLock.lock()
    if let selectedCid = snap.selectedId {
      hookBusLastActiveConvIdByWindow[winKey] = selectedCid
      let winTitle = AXSupport.axTitle(window).trimmingCharacters(in: .whitespacesAndNewlines)
      if !winTitle.isEmpty {
        hookBusLastActiveTitleByWindow[winKey] = winTitle
      } else {
        hookBusLastActiveTitleByWindow.removeValue(forKey: winKey)
      }
      if let selItem = snap.visibleItems.first(where: { $0.id == selectedCid }) {
        let selStatus = classifySidebarRowStatus(selItem.rawLabel)
        hookBusCollapsedPrevGenerating[winKey] = (selStatus == "working" || selStatus == "attention")
      }
    }
    for item in snap.visibleItems {
      let cid = item.id
      let curStatus = classifySidebarRowStatus(item.rawLabel)
      if activeSubagentIds.contains(cid) {
        hookBusPrevSidebarStatus[cid] = curStatus
        continue
      }
      let prevStatus = hookBusPrevSidebarStatus[cid]
      hookBusPrevSidebarStatus[cid] = curStatus

      if curStatus == "working" {
        if prevStatus != "working" && prevStatus != "attention" {
          startedIds.append(cid)
        }
        if prevStatus != "working" && item.isSelected {
          newlyWorkingSelectedConvId = cid
        }
      } else if curStatus == "idle" {
        if prevStatus == "working" || prevStatus == "attention" {
          completedIds.append(cid)
        }
      }
    }
    if hookBusPrevSidebarStatus.count > Self.maxSidebarStatusCacheEntries {
      hookBusPrevSidebarStatus = hookBusPrevSidebarStatus.filter { snap.visibleIds.contains($0.key) }
    }
    stateLock.unlock()

    for cid in completedIds {
      HookEventBus.shared.recordConversationTurnCompleted(convId: cid)
    }
    for cid in startedIds {
      HookEventBus.shared.recordConversationTurnStarted(convId: cid)
    }
    if let workingCid = newlyWorkingSelectedConvId {
      resetPrefillState(for: pid)
      unparkConversationOnUserInteraction(workingCid, reason: "user_sent")
      bgSweepQueue.async {
        AgentDispatcher.adoptConversationIfTracked(convId: workingCid)
      }
    }
    return snap
  }

  /// Watches visible sidebar conversation rows to detect:
  /// 1. A selected non-GSB conversation entering "working" -> reads model ONCE and records it.
  /// 2. That conversation leaving "working" into "idle" -> queues a one-shot pending check.
  /// 3. The user viewing/returning to a pending conversation -> schedules a single 0.25s check.
  private func observeSidebarForModelGuard(
    pid: pid_t,
    window: AXUIElement,
    composer: AXUIElement?,
    modelButton: AXUIElement?,
    preloadedSnap: SidebarAttentionSnapshot? = nil
  ) {
    guard modelGuardEnabled, !ApproverEngine.externalUiBusy, !isSweepingBg else { return }
    let snap: SidebarAttentionSnapshot
    if let preloaded = preloadedSnap {
      snap = preloaded
    } else {
      guard AXSupport.isSidebarVisible(in: window) else { return }
      snap = AXSupport.inspectVisibleSidebarConversations(in: window)
    }
    guard !snap.visibleItems.isEmpty else { return }

    let activeSubagentIds = AgentDispatcher.trackedActiveSubagentConvIds()
    var newlyWorkingSelectedConvId: String? = nil
    var completedTransitions: [(convId: String, expected: String)] = []
    var workItemToCancel: DispatchWorkItem? = nil
    var workItemToSchedule: DispatchWorkItem? = nil

    stateLock.lock()
    for item in snap.visibleItems {
      let cid = item.id
      let curStatus = classifySidebarRowStatus(item.rawLabel)
      if activeSubagentIds.contains(cid) {
        modelGuardPrevSidebarStatus[cid] = curStatus
        modelGuardRunningModel.removeValue(forKey: cid)
        modelGuardPendingRestore.removeValue(forKey: cid)
        continue
      }

      let prevStatus = modelGuardPrevSidebarStatus[cid]
      modelGuardPrevSidebarStatus[cid] = curStatus

      if curStatus == "working" {
        if prevStatus != "working" {
          modelGuardPendingRestore.removeValue(forKey: cid)
          if item.isSelected {
            newlyWorkingSelectedConvId = cid
          }
        }
      } else if curStatus == "idle" {
        if let expected = modelGuardRunningModel.removeValue(forKey: cid) {
          modelGuardPendingRestore[cid] = expected
          completedTransitions.append((cid, expected))
        }
      }
      // "attention" keeps modelGuardRunningModel[cid] intact across tool-approval pauses.
    }
    if modelGuardPrevSidebarStatus.count > Self.maxSidebarStatusCacheEntries {
      modelGuardPrevSidebarStatus = modelGuardPrevSidebarStatus.filter { snap.visibleIds.contains($0.key) }
    }

    // Phase 3: trigger a single 0.25s settle check when viewing/returning to a pending conversation.
    if let selectedCid = snap.selectedId, modelGuardPendingRestore[selectedCid] != nil {
      if modelGuardRestoreWorkItem == nil || modelGuardRestoreTargetConvId != selectedCid {
        workItemToCancel = modelGuardRestoreWorkItem
        let item = DispatchWorkItem { [weak self] in
          guard let self = self else { return }
          autoreleasepool {
            self.runOneShotModelGuardRestore(pid: pid, window: window, convId: selectedCid)
          }
        }
        modelGuardRestoreWorkItem = item
        modelGuardRestoreTargetConvId = selectedCid
        workItemToSchedule = item
      }
    } else if modelGuardRestoreWorkItem != nil, snap.selectedId != modelGuardRestoreTargetConvId {
      // User navigated away during settle: cancel timer but keep pending entry for when they return.
      workItemToCancel = modelGuardRestoreWorkItem
      modelGuardRestoreWorkItem = nil
      modelGuardRestoreTargetConvId = nil
    }
    stateLock.unlock()

    workItemToCancel?.cancel()

    for done in completedTransitions {
      fputs(
        "[\(ts())] [model-guard] turn completed conv=\(done.convId) expected=[\(done.expected)] (pending one-shot check)\n",
        stderr
      )
    }

    if let workingCid = newlyWorkingSelectedConvId {

      let currentModel: String
      if let btn = modelButton {
        currentModel = AgentDispatcher.extractModelName(from: btn).trimmingCharacters(in: .whitespacesAndNewlines)
      } else if let comp = composer, let btn = AgentDispatcher.findModelSelectorButton(near: comp) {
        currentModel = AgentDispatcher.extractModelName(from: btn).trimmingCharacters(in: .whitespacesAndNewlines)
      } else {
        currentModel = AgentDispatcher.readCurrentModelName(in: window).trimmingCharacters(in: .whitespacesAndNewlines)
      }

      if !currentModel.isEmpty {
        stateLock.lock()
        if !stopped && _modelGuardEnabled {
          modelGuardRunningModel[workingCid] = currentModel
        }
        stateLock.unlock()
        fputs(
          "[\(ts())] [model-guard] tracking working conv=\(workingCid) model=[\(currentModel)]\n",
          stderr
        )
      } else {
        fputs(
          "[\(ts())] [model-guard] working conv=\(workingCid) model=<unreadable>\n",
          stderr
        )
      }
    }

    if let scheduled = workItemToSchedule {
      bgSweepQueue.asyncAfter(deadline: .now() + 0.25, execute: scheduled)
    }
  }

  private func runOneShotModelGuardRestore(pid: pid_t, window: AXUIElement, convId: String) {
    stateLock.lock()
    if modelGuardRestoreTargetConvId == convId {
      modelGuardRestoreWorkItem = nil
      modelGuardRestoreTargetConvId = nil
    }
    let activeGuard = !stopped && _modelGuardEnabled && modelGuardPendingRestore[convId] != nil
    stateLock.unlock()
    guard activeGuard else { return }

    AXUIElementSetMessagingTimeout(window, 0.4)
    // If user navigated away during the 0.25s settle, keep the pending entry for when they return.
    guard case .conversation(let activeCid) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window),
          activeCid == convId else {
      return
    }

    // Strictly consume once per completed turn so we never loop or fight manual changes.
    stateLock.lock()
    let expectedModel = modelGuardPendingRestore.removeValue(forKey: convId)
    stateLock.unlock()
    guard let expected = expectedModel, !expected.isEmpty else { return }

    if UiAutomationLock.shared.isBusy() {
      fputs("[\(ts())] [model-guard] one-shot check conv=\(convId) skipped=ui_lock_busy\n", stderr)
      return
    }

    let axApp = AXUIElementCreateApplication(pid)
    var focusedRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRaw) == .success,
       let focusedObj = focusedRaw,
       CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
      let focused = unsafeBitCast(focusedObj, to: AXUIElement.self)
      if AXSupport.axId(focused) == "tab_stop_model_selector" {
        fputs("[\(ts())] [model-guard] one-shot check conv=\(convId) skipped=user_focused_model_selector\n", stderr)
        return
      }
    }

    let current = AgentDispatcher.readCurrentModelName(in: window).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !current.isEmpty else {
      fputs("[\(ts())] [model-guard] one-shot check conv=\(convId) model=<unreadable>\n", stderr)
      return
    }

    if current.caseInsensitiveCompare(expected) == .orderedSame {
      fputs("[\(ts())] [model-guard] one-shot check conv=\(convId) model=[\(current)] (unchanged)\n", stderr)
      return
    }

    fputs(
      "[\(ts())] [model-guard] drift detected conv=\(convId) expected=[\(expected)] current=[\(current)]\n",
      stderr
    )

    let acquired = UiAutomationLock.shared.acquire(timeout: 2.0, reason: "model_guard", enqueue: false)
    guard acquired else {
      fputs("[\(ts())] [model-guard] skipped restore (lock busy) conv=\(convId)\n", stderr)
      return
    }
    defer { UiAutomationLock.shared.release() }

    stateLock.lock()
    let stillEnabled = !stopped && _modelGuardEnabled
    stateLock.unlock()
    guard stillEnabled else { return }

    guard case .conversation(let liveCid) = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window),
          liveCid == convId else {
      fputs("[\(ts())] [model-guard] aborted restore (switched away) conv=\(convId)\n", stderr)
      return
    }

    let liveCur = AgentDispatcher.readCurrentModelName(in: window).trimmingCharacters(in: .whitespacesAndNewlines)
    if liveCur.isEmpty || liveCur.caseInsensitiveCompare(expected) == .orderedSame {
      return
    }

    let restored = AgentDispatcher.restoreModel(expected, in: window, pid: pid)
    if restored {
      fputs(
        "[\(ts())] [model-guard] restored conv=\(convId) from=[\(liveCur)] to=[\(expected)]\n",
        stderr
      )
    } else {
      fputs(
        "[\(ts())] [model-guard] restore_failed conv=\(convId) target=[\(expected)] current=[\(liveCur)]\n",
        stderr
      )
    }
  }

  /// Strategy B smart sidebar resting position:
  /// - When pinned chats crowd the top viewport (`allVisiblePinned`), quietly rest at `"全部"` top
  ///   (skipping the 8-row top nav block) so ~2x more conversations stay visible with zero scrolling.
  /// - When pinned chats are few, keep the top nav items visible and only return to `0.0` if the
  ///   user scrolled deep into history (`curScroll > 0.25`).
  /// - Does NOT depend on `AXRowCount` (which SwiftUI AXOutline leaves nil); estimates via thumb
  ///   ratio / empirical nudge calibration and caches the exact scroll value.
  /// - Strictly yields to manual scrolling and cursor hover (25s foreground / 8s background cooldown).
  @discardableResult
  private func maintainOptimalSidebarRestingPosition(
    window: AXUIElement,
    sidebarSnap: SidebarAttentionSnapshot,
    now: Date,
    geminiInForeground: Bool
  ) -> Bool {
    guard !ApproverEngine.externalUiBusy,
          let curScroll = AXSupport.sidebarVerticalScrollValue(in: window) else {
      return false
    }

    let sidebarFrame = AXSupport.sidebarScrollAreaFrame(in: window)
    if geminiInForeground,
       let sf = sidebarFrame,
       let cursorPt = CGEvent(source: nil)?.location,
       sf.insetBy(dx: -14, dy: -14).contains(cursorPt) {
      stateLock.lock()
      lastManualSidebarScrollAt = now
      lastKnownSidebarScroll = curScroll
      stateLock.unlock()
      return false
    }

    stateLock.lock()
    if let prev = lastKnownSidebarScroll {
      if abs(curScroll - prev) > 0.015 {
        lastManualSidebarScrollAt = now
        lastKnownSidebarScroll = curScroll
      }
    } else {
      lastKnownSidebarScroll = curScroll
    }
    if let sf = sidebarFrame, sf.height > 100 {
      if cachedSidebarViewportHeight > 0 && abs(sf.height - cachedSidebarViewportHeight) > 20.0 {
        cachedOptimalSidebarScroll = nil
      }
      cachedSidebarViewportHeight = sf.height
    }
    if curScroll <= 0.02 {
      pinnedCrowdsTop = sidebarSnap.allVisiblePinned
    } else if sidebarSnap.allVisiblePinned && curScroll <= 0.20 {
      pinnedCrowdsTop = true
    }
    let crowdsTop = pinnedCrowdsTop
    var navRowsToSkip = cachedSidebarNavRowsToSkip
    var cachedTarget = cachedOptimalSidebarScroll
    stateLock.unlock()

    // Auto-calibrate how many nav rows sit above "全部" whenever the sidebar is near the top.
    if curScroll <= 0.02 {
      let (firstConvIdx, _) = AXSupport.firstVisibleConversationRowIndex(in: window)
      if let idx = firstConvIdx, idx >= 2 {
        let calibrated = min(12, max(0, idx - 1))
        stateLock.lock()
        if calibrated != cachedSidebarNavRowsToSkip {
          cachedSidebarNavRowsToSkip = calibrated
          cachedOptimalSidebarScroll = nil
          cachedTarget = nil
        }
        stateLock.unlock()
        navRowsToSkip = calibrated
      }
    }

    let idleCooldown: TimeInterval = geminiInForeground ? 25.0 : 8.0
    stateLock.lock()
    let sinceManual = now.timeIntervalSince(lastManualSidebarScrollAt)
    let sinceLastRest = now.timeIntervalSince(lastSidebarAutoRestAt)
    stateLock.unlock()
    guard sinceManual >= idleCooldown, sinceLastRest >= 4.0 else { return false }
    guard !ApproverEngine.externalUiBusy else { return false }

    // Case 1: Pinned rows do NOT crowd the top — keep top nav visible; only return from deep history.
    if !crowdsTop {
      guard curScroll > 0.25 else { return false }
      if AXSupport.setSidebarVerticalScrollValue(0.0, in: window) {
        usleep(50_000)
        let actual = AXSupport.sidebarVerticalScrollValue(in: window) ?? 0.0
        stateLock.lock()
        lastSidebarAutoRestAt = now
        lastKnownSidebarScroll = actual
        stateLock.unlock()
        fputs(
          "[\(ts())] [bg-sidebar] auto-rested from deep history to top (from=\(String(format: "%.3f", curScroll)) to=\(String(format: "%.3f", actual)) fg=\(geminiInForeground))\n",
          stderr
        )
        return true
      }
      return false
    }

    // Case 2: Pinned rows crowd the top — dock `"全部"` / first conversation at top of sidebar.
    guard navRowsToSkip > 0,
          let outline = AXSupport.findOutlineShallow(in: window) else {
      return false
    }
    let visCount = max(1, AXSupport.axVisibleRows(outline).count)

    var targetScroll: Double
    if let cached = cachedTarget, cached > 0.015, cached <= 0.35 {
      targetScroll = cached
    } else {
      let estimatedTotal: Double
      if let exactTotal = AXSupport.sidebarOutlineRowCount(in: window), exactTotal > visCount + 1 {
        estimatedTotal = Double(exactTotal)
      } else if let thumbRatio = AXSupport.sidebarScrollBarThumbRatio(in: window), thumbRatio < 0.95 {
        estimatedTotal = max(Double(visCount + 2), Double(visCount) / thumbRatio)
      } else {
        estimatedTotal = Double(max(visCount * 3, 45))
      }
      targetScroll = min(0.35, max(0.03, Double(navRowsToSkip) / max(1.0, estimatedTotal - Double(visCount))))
    }

    guard abs(curScroll - targetScroll) > 0.018 else { return false }

    guard AXSupport.setSidebarVerticalScrollValue(targetScroll, in: window) else { return false }
    usleep(55_000)

    // If not yet calibrated (or if nav rows are still showing at top), nudge cleanly until firstConvIdx <= 1.
    var actual = AXSupport.sidebarVerticalScrollValue(in: window) ?? targetScroll
    var calibratedCleanly = cachedTarget != nil
    if cachedTarget == nil {
      for _ in 0..<3 {
        if geminiInForeground,
           let sf = sidebarFrame,
           let cursorPt = CGEvent(source: nil)?.location,
           sf.insetBy(dx: -14, dy: -14).contains(cursorPt) {
          break
        }
        let (firstIdx, _) = AXSupport.firstVisibleConversationRowIndex(in: window)
        if let idx = firstIdx, idx <= 1 {
          calibratedCleanly = true
          break
        }
        // If firstIdx == nil (all visible rows still nav) or idx >= 2, nudge down further.
        let nudged = min(0.35, actual + 0.03)
        guard nudged > actual + 0.002, AXSupport.setSidebarVerticalScrollValue(nudged, in: window) else { break }
        usleep(50_000)
        actual = AXSupport.sidebarVerticalScrollValue(in: window) ?? nudged
      }
      if !calibratedCleanly {
        let (finalIdx, _) = AXSupport.firstVisibleConversationRowIndex(in: window)
        if let idx = finalIdx, idx <= 1 {
          calibratedCleanly = true
        }
      }
    }

    stateLock.lock()
    lastSidebarAutoRestAt = now
    lastKnownSidebarScroll = actual
    if calibratedCleanly {
      cachedOptimalSidebarScroll = actual
    }
    stateLock.unlock()
    fputs(
      "[\(ts())] [bg-sidebar] auto-rested to conversation top (from=\(String(format: "%.3f", curScroll)) to=\(String(format: "%.3f", actual)) skipNav=\(navRowsToSkip) fg=\(geminiInForeground))\n",
      stderr
    )
    return true
  }

  /// Background millisecond-level sweep with single-conversation parking & edge-triggered unpark.
  private func sweepBackgroundAttentionConversations(
    pid: pid_t,
    window: AXUIElement,
    activeComposer: AXUIElement?,
    geminiInForeground: Bool
  ) {
    var foregroundAllowsSwitch = !geminiInForeground
    if geminiInForeground {
      if let composer = activeComposer {
        let draft = attr(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDraft = !isJustPrefill(draft)
        let idleSec = Self.secondsSinceLastUserInput()
        foregroundAllowsSwitch = !hasDraft && idleSec >= Self.foregroundSweepIdleThreshold
      } else {
        foregroundAllowsSwitch = false
      }
    }

    let now = Date()
    stateLock.lock()
    let hasRemoteHint = now < activeRemoteHintUntil
    let curHintMtime = lastSeenRemoteHintMtime
    let sinceHiddenPeek = now.timeIntervalSince(lastHiddenSidebarPeek)
    let peeksForThisHint = (curHintMtime == lastHiddenPeekHintMtime) ? hiddenPeekCountForHint : 0
    stateLock.unlock()

    // If the user collapsed the sidebar, stay out of their way during normal foreground/idle ticks.
    // Only when a fresh remote/mobile hint arrives AND Gemini is in the background, silently expand
    // the sidebar long enough to inspect/approve (at most 2 times per hint) and immediately collapse back.
    var didTempExpandSidebar = false
    var handedOffToBgQueue = false
    func collapseTempSidebarIfNeeded() {
      guard didTempExpandSidebar else { return }
      didTempExpandSidebar = false
      if AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
        fputs("[\(ts())] [bg-sidebar] re-collapsed hidden sidebar\n", stderr)
      }
    }
    defer {
      if !handedOffToBgQueue {
        collapseTempSidebarIfNeeded()
      }
    }

    if !AXSupport.isSidebarVisible(in: window) {
      guard hasRemoteHint,
            !geminiInForeground,
            !ApproverEngine.externalUiBusy,
            peeksForThisHint < 2,
            sinceHiddenPeek >= 12.0,
            let toggle = AXSupport.findSidebarToggle(in: window) else {
        return
      }
      stateLock.lock()
      lastHiddenSidebarPeek = now
      if curHintMtime != lastHiddenPeekHintMtime {
        lastHiddenPeekHintMtime = curHintMtime
        hiddenPeekCountForHint = 1
      } else {
        hiddenPeekCountForHint += 1
      }
      stateLock.unlock()
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      let expanded = AXSupport.waitFor(timeout: 1.5, pollMs: 60) {
        AXSupport.isSidebarVisible(in: window) ? true : nil
      } ?? false
      guard expanded else { return }
      didTempExpandSidebar = true
      fputs("[\(ts())] [bg-sidebar] temporarily expanded hidden sidebar for remote hint\n", stderr)
    }

    var sidebarSnap = AXSupport.inspectVisibleSidebarConversations(in: window)
    if !sidebarSnap.visibleItems.isEmpty {
      SessionStore.shared.mergeVisibleConversations(
        sidebarSnap.visibleItems,
        scrollValue: AXSupport.sidebarVerticalScrollValue(in: window)
      )
    }

    // Edge-triggered unpark: ONLY when a tracked conv_id is currently VISIBLE in the sidebar
    // AND no longer carries a "needs attention" badge (never unpark merely because it scrolled offscreen).
    stateLock.lock()
    var unparkedIds: [String] = []
    for cid in Array(bgAttentionState.keys) {
      if sidebarSnap.visibleIds.contains(cid) && !sidebarSnap.attentionIds.contains(cid) {
        bgAttentionState.removeValue(forKey: cid)
        unparkedIds.append(cid)
      }
    }
    stateLock.unlock()
    for cid in unparkedIds {
      TakeoverOverlayController.shared.removeHumanAttentionItem(
        convId: cid,
        clearDismissed: true,
        excludingReasonKeys: Self.hookAttentionReasonKeys
      )
      fputs("[\(ts())] [bg-unpark] conv=\(cid) reason=badge_cleared\n", stderr)
    }
    if let selectedCid = sidebarSnap.selectedId {
      unparkConversationOnUserInteraction(selectedCid, reason: "user_viewed")
    }

    // In foreground mode, still run lightweight session merge + edge-triggered unpark above,
    // but never switch chats or auto-scroll while the user has a draft or interacted recently (<4.5s).
    guard foregroundAllowsSwitch else {
      return
    }

    // If a fresh remote approval hint is active and Gemini is in the background, silently peek
    // at the top of the sidebar and just past any tall pinned section (restoring scroll afterwards).
    var eligible = filterEligibleAttentionCandidates(
      sidebarSnap.attentionItems,
      now: now,
      geminiInForeground: geminiInForeground
    )

    // Quietly settle the visible sidebar to the optimal conversation-list top ("全部" docked at top)
    // once manual scroll/hover cooldown expires, then re-inspect so newly revealed badges are caught immediately.
    if !didTempExpandSidebar && eligible.isEmpty {
      if maintainOptimalSidebarRestingPosition(window: window, sidebarSnap: sidebarSnap, now: now, geminiInForeground: geminiInForeground) {
        sidebarSnap = AXSupport.inspectVisibleSidebarConversations(in: window)
        if !sidebarSnap.visibleItems.isEmpty {
          SessionStore.shared.mergeVisibleConversations(
            sidebarSnap.visibleItems,
            scrollValue: AXSupport.sidebarVerticalScrollValue(in: window)
          )
        }
        eligible = filterEligibleAttentionCandidates(
          sidebarSnap.attentionItems,
          now: now,
          geminiInForeground: geminiInForeground
        )
      }
    }

    var savedScrollToRestore: Double? = nil
    // Never scroll/snap the sidebar while Gemini is in the foreground (prevents visible flicker).
    // In the background, only peek when either:
    //   (a) pinned chats fill the entire visible viewport (allVisiblePinned == true), OR
    //   (b) a fresh remote-approval-hint arrived while the sidebar is scrolled deep into history (>0.25).
    // Never blindly scroll past already-visible non-pinned chats, and cap remote-hint peeks to <=2 per hint.
    let peekInterval: TimeInterval = 15.0
    stateLock.lock()
    let sinceLastPeek = now.timeIntervalSince(lastRemotePeekScroll)
    let sinceManualForPeek = now.timeIntervalSince(lastManualSidebarScrollAt)
    let hintPeeksUsed = (curHintMtime == lastPeekHintMtime) ? peekCountForHint : 0
    stateLock.unlock()
    let origScrollForPeek = (!geminiInForeground && eligible.isEmpty && !ApproverEngine.externalUiBusy)
      ? AXSupport.sidebarVerticalScrollValue(in: window)
      : nil
    let needsDeepHistoryTopPeek = hasRemoteHint && hintPeeksUsed < 2 && (origScrollForPeek ?? 0.0) > 0.25
    let needsPinnedBypassPeek = sidebarSnap.allVisiblePinned && (!hasRemoteHint || hintPeeksUsed < 2)
    let shouldPeekPastPinned = !geminiInForeground
      && eligible.isEmpty
      && !ApproverEngine.externalUiBusy
      && sinceManualForPeek >= 8.0
      && sinceLastPeek >= peekInterval
      && (needsPinnedBypassPeek || needsDeepHistoryTopPeek)
    if shouldPeekPastPinned {
      stateLock.lock()
      lastRemotePeekScroll = now
      if hasRemoteHint {
        if curHintMtime != lastPeekHintMtime {
          lastPeekHintMtime = curHintMtime
          peekCountForHint = 1
        } else {
          peekCountForHint += 1
        }
      }
      stateLock.unlock()
      let origScroll = origScrollForPeek
      let visCount = AXSupport.findOutlineShallow(in: window).map { max(1, AXSupport.axVisibleRows($0).count) } ?? 10
      let totalHint = AXSupport.sidebarOutlineRowCount(in: window)
      let total = max(totalHint ?? (visCount * 4), visCount + 1)
      let step = max(0.025, min(0.16, Double(max(1, visCount - 2)) / Double(max(1, total - visCount))))

      var didScroll = false
      var curPos: Double = origScroll ?? 0.0
      if needsDeepHistoryTopPeek {
        AXSupport.scrollSidebarOutlineToTopSilently(window: window)
        curPos = 0.0
        didScroll = true
        usleep(60_000)
        sidebarSnap = AXSupport.inspectVisibleSidebarConversations(in: window)
        eligible = filterEligibleAttentionCandidates(
          sidebarSnap.attentionItems,
          now: now,
          geminiInForeground: geminiInForeground
        )
      }

      // Only step downward when pinned rows still occupy the entire visible viewport.
      var stepsTaken = 0
      while eligible.isEmpty && sidebarSnap.allVisiblePinned && stepsTaken < 4 {
        if ApproverEngine.externalUiBusy { break }
        let nextPos = min(1.0, curPos + step)
        if nextPos <= curPos + 0.001 { break }
        guard AXSupport.setSidebarVerticalScrollValue(nextPos, in: window) else { break }
        didScroll = true
        curPos = nextPos
        stepsTaken += 1
        usleep(65_000)
        sidebarSnap = AXSupport.inspectVisibleSidebarConversations(in: window)
        eligible = filterEligibleAttentionCandidates(
          sidebarSnap.attentionItems,
          now: now,
          geminiInForeground: geminiInForeground
        )
        if !eligible.isEmpty { break }
        if let actual = AXSupport.sidebarVerticalScrollValue(in: window), actual < nextPos - 0.02 {
          break
        }
      }

      if didScroll {
        fputs(
          "[\(ts())] [bg-peek] fg=\(geminiInForeground) remoteHint=\(hasRemoteHint) allPinned=\(sidebarSnap.allVisiblePinned) step=\(String(format: "%.3f", step)) steps=\(stepsTaken) found=\(eligible.count)\n",
          stderr
        )
        if eligible.isEmpty {
          if let orig = origScroll {
            _ = AXSupport.setSidebarVerticalScrollValue(orig, in: window)
            usleep(45_000)
            let restored = AXSupport.sidebarVerticalScrollValue(in: window) ?? orig
            stateLock.lock()
            lastKnownSidebarScroll = restored
            stateLock.unlock()
          }
        } else {
          savedScrollToRestore = origScroll
        }
      }
    }
    guard !eligible.isEmpty else {
      return
    }

    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    switch savedView {
    case .conversation(let activeCid):
      // If the user is actively viewing a previously parked conversation, clear its park state.
      unparkConversationOnUserInteraction(activeCid, reason: "user_viewed")
    case .newChat:
      break
    case .connectors, .unknown:
      if let orig = savedScrollToRestore {
        _ = AXSupport.setSidebarVerticalScrollValue(orig, in: window)
        usleep(45_000)
        let restored = AXSupport.sidebarVerticalScrollValue(in: window) ?? orig
        stateLock.lock()
        lastKnownSidebarScroll = restored
        stateLock.unlock()
      }
      return
    }

    stateLock.lock()
    _isSweepingBg = true
    let pending = pendingScans.removeValue(forKey: pid)
    let stateSnapshot = bgAttentionState
    stateLock.unlock()
    pending?.cancel()

    let batch = Array(eligible.prefix(geminiInForeground ? 1 : 3))
    let pollTimeout: TimeInterval = geminiInForeground ? 1.8 : 2.8
    let shouldRecollapseSidebar = didTempExpandSidebar
    handedOffToBgQueue = true

    bgSweepQueue.async { [weak self] in
      let restoreScrollAndSidebar = { (reasonSuffix: String, holdingLock: Bool) in
        if !holdingLock && (UiAutomationLock.shared.isBusy() || UiAutomationLock.shared.hasOtherWaiters()) {
          return
        }
        if let origScroll = savedScrollToRestore {
          _ = AXSupport.setSidebarVerticalScrollValue(origScroll, in: window)
          usleep(45_000)
          let restored = AXSupport.sidebarVerticalScrollValue(in: window) ?? origScroll
          if let engine = self {
            engine.stateLock.lock()
            engine.lastKnownSidebarScroll = restored
            engine.stateLock.unlock()
          }
        }
        if shouldRecollapseSidebar, AXSupport.isSidebarVisible(in: window),
           let toggle = AXSupport.findSidebarToggle(in: window) {
          _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
          fputs("[\(ts())] [bg-sidebar] re-collapsed hidden sidebar\(reasonSuffix)\n", stderr)
        }
      }
      guard let self = self else {
        restoreScrollAndSidebar(" (engine released)", false)
        return
      }
      autoreleasepool {
        // Pre-check before acquiring UiAutomationLock so an immediate bailout never triggers the overlay.
        if !self.autoApproveEnabled
            || UiAutomationLock.shared.hasOtherWaiters()
            || (geminiInForeground && Self.secondsSinceLastUserInput() < Self.foregroundSweepIdleThreshold) {
          restoreScrollAndSidebar(" (precheck skipped)", false)
          self.stateLock.lock()
          self.lastBgSweep = Date()
          self._isSweepingBg = false
          self.stateLock.unlock()
          return
        }
        let acquiredLock = UiAutomationLock.shared.acquire(timeout: 0.25, reason: "bg_sweep", enqueue: false)
        if !acquiredLock {
          restoreScrollAndSidebar(" (lock busy)", false)
          self.stateLock.lock()
          self.lastBgSweep = Date()
          self._isSweepingBg = false
          self.stateLock.unlock()
          return
        }

        var switchedAny = false
        var preemptedAny = false
        var phaseUpdates: [String: BgAttentionPhase] = [:]

        defer {
          if switchedAny && !preemptedAny {
            self.heartbeat.beat()
            AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
            fputs("[\(ts())] [bg-restore] restored view=\(savedView)\n", stderr)
          }
          restoreScrollAndSidebar("", true)
          UiAutomationLock.shared.release()
          let doneAt = Date()
          self.stateLock.lock()
          for (cid, phase) in phaseUpdates {
            self.bgAttentionState[cid] = phase
          }
          let pendingAfter = self.pendingScans.removeValue(forKey: pid)
          self.lastBgSweep = doneAt
          self._isSweepingBg = false
          self.stateLock.unlock()
          pendingAfter?.cancel()
        }

        for item in batch {
          self.heartbeat.beat()
          if !self.autoApproveEnabled || UiAutomationLock.shared.hasOtherWaiters() { break }
          if geminiInForeground && Self.secondsSinceLastUserInput() < Self.foregroundSweepIdleThreshold { break }

          let t0 = Date()
          let pressErr = AXUIElementPerformAction(item.button, kAXPressAction as CFString)
          if pressErr != .success && pressErr.rawValue != -25205 && pressErr.rawValue != -25200 {
            phaseUpdates[item.id] = .hydrating(streak: 1, nextRetryAt: Date().addingTimeInterval(10.0))
            fputs("[\(ts())] [bg-skip] conv=\(item.id) press_err=\(pressErr.rawValue)\n", stderr)
            continue
          }
          switchedAny = true

          var approved = false
          var preempted = false
          var userInterrupted = false
          var cooldownSkipped = false
          var cooldownRetrySeconds: TimeInterval = 0
          var lastClassification: AttentionPageClassification = .hydratingOrEmpty
          var renderedNoConsentStreak = 0
          var humanInputStreak = 0
          let pollDeadline = Date().addingTimeInterval(pollTimeout)
          let fastPhaseEnd = Date().addingTimeInterval(0.7)
          let minRenderedWindow: TimeInterval = geminiInForeground ? 0.5 : 1.2
          let minHumanInputWindow: TimeInterval = 0.35

          while Date() < pollDeadline {
            usleep(Date() < fastPhaseEnd ? 45_000 : 90_000)
            self.heartbeat.beat()
            if !self.autoApproveEnabled { break }
            if UiAutomationLock.shared.hasOtherWaiters() {
              preempted = true
              break
            }
            if geminiInForeground && Self.secondsSinceLastUserInput() < Self.foregroundSweepIdleThreshold {
              userInterrupted = true
              break
            }

            let res: WindowScanOutcome = autoreleasepool {
              self.scanAndApproveWindow(
                pid: pid,
                winIdx: 0,
                window: window,
                now: Date(),
                nodeBudget: 220,
                timeBudget: 0.35,
                allowPrefill: false,
                logTag: "bg:\(item.id.replacingOccurrences(of: "sidebar.conversation.", with: ""))",
                convId: item.id
              )
            }

            if res.clicked {
              approved = true
              lastClassification = .approved
              AgentDispatcher.markTaskStartedIfTracked(convId: item.id)
              usleep(80_000)
              break
            }
            if res.hasFailedTurnError {
              AgentDispatcher.markTaskFailedTurnIfTracked(convId: item.id)
            }
            if res.skippedCooldown {
              cooldownSkipped = true
              cooldownRetrySeconds = max(cooldownRetrySeconds, res.skippedCooldownSeconds)
              break
            }

            lastClassification = res.classification
            switch res.classification {
            case .approved:
              approved = true
            case .humanInputRequired:
              renderedNoConsentStreak = 0
              humanInputStreak += 1
              // Require >= 350ms observation window AND 2 consecutive hits so hydrating cloud consent cards
              // or stale pre-switch frames never trigger a false 30-minute park.
              if humanInputStreak >= 2 && Date().timeIntervalSince(t0) >= minHumanInputWindow {
                break
              }
              continue
            case .renderedNoConsent:
              humanInputStreak = 0
              renderedNoConsentStreak += 1
              if renderedNoConsentStreak >= 2 && Date().timeIntervalSince(t0) >= minRenderedWindow {
                break
              }
              continue
            case .hydratingOrEmpty:
              humanInputStreak = 0
              renderedNoConsentStreak = 0
              continue
            }
            break
          }

          if preempted {
            preemptedAny = true
            fputs("[\(ts())] [bg-yield] conv=\(item.id) yielding to higher-priority UI waiter\n", stderr)
            break
          }
          if userInterrupted {
            fputs("[\(ts())] [bg-yield] conv=\(item.id) user input detected; restoring view\n", stderr)
            break
          }

          let doneItemAt = Date()
          let elapsedMs = Int(doneItemAt.timeIntervalSince(t0) * 1000)
          if approved {
            phaseUpdates[item.id] = .approvedCooldown(until: doneItemAt.addingTimeInterval(4.0))
            TakeoverOverlayController.shared.removeHumanAttentionItem(convId: item.id, clearDismissed: true)
          } else if cooldownSkipped {
            let retrySec = min(60.0, max(2.0, cooldownRetrySeconds + 0.3))
            phaseUpdates[item.id] = .hydrating(
              streak: 1,
              nextRetryAt: doneItemAt.addingTimeInterval(retrySec)
            )
            fputs(
              "[\(ts())] [bg-skip] conv=\(item.id) label=[\(item.label.prefix(50))] reason=click_cooldown ms=\(elapsedMs) cooldown=\(Int(retrySec.rounded(.up)))s\n",
              stderr
            )
          } else {
            let currentScrollHint = AXSupport.sidebarVerticalScrollValue(in: window)
            switch lastClassification {
            case .humanInputRequired(let sig) where humanInputStreak >= 2 && doneItemAt.timeIntervalSince(t0) >= minHumanInputWindow:
              let parkSec: TimeInterval = 1800.0
              phaseUpdates[item.id] = .parkedHumanInput(
                signature: sig,
                parkedAt: doneItemAt,
                nextProbeAt: doneItemAt.addingTimeInterval(parkSec)
              )
              TakeoverOverlayController.shared.upsertHumanAttentionItem(
                convId: item.id,
                title: SessionManager.cleanDisplayTitle(from: item.label),
                reasonKey: "attention.reason.question",
                detail: sig,
                scrollHint: currentScrollHint
              )
              fputs(
                "[\(ts())] [bg-skip] conv=\(item.id) label=[\(item.label.prefix(50))] reason=human_input_parked sig=[\(sig)] ms=\(elapsedMs) cooldown=\(Int(parkSec))s\n",
                stderr
              )
            case .humanInputRequired:
              let prevStreak: Int
              if case .hydrating(let s, _) = stateSnapshot[item.id] {
                prevStreak = s
              } else {
                prevStreak = 0
              }
              let nextStreak = prevStreak + 1
              let retrySec: TimeInterval = nextStreak == 1 ? 4.0 : (nextStreak == 2 ? 10.0 : (nextStreak == 3 ? 25.0 : 300.0))
              phaseUpdates[item.id] = .hydrating(
                streak: nextStreak,
                nextRetryAt: doneItemAt.addingTimeInterval(retrySec)
              )
              fputs(
                "[\(ts())] [bg-skip] conv=\(item.id) label=[\(item.label.prefix(50))] reason=human_input_unconfirmed ms=\(elapsedMs) streak=\(nextStreak) cooldown=\(Int(retrySec))s\n",
                stderr
              )
            case .hydratingOrEmpty:
              let prevStreak: Int
              if case .hydrating(let s, _) = stateSnapshot[item.id] {
                prevStreak = s
              } else {
                prevStreak = 0
              }
              let nextStreak = prevStreak + 1
              let backoffSec: TimeInterval = nextStreak == 1 ? 4.0 : (nextStreak == 2 ? 10.0 : (nextStreak == 3 ? 25.0 : 300.0))
              phaseUpdates[item.id] = .hydrating(
                streak: nextStreak,
                nextRetryAt: doneItemAt.addingTimeInterval(backoffSec)
              )
              fputs(
                "[\(ts())] [bg-skip] conv=\(item.id) label=[\(item.label.prefix(50))] reason=hydrating ms=\(elapsedMs) streak=\(nextStreak) cooldown=\(Int(backoffSec))s\n",
                stderr
              )
            case .renderedNoConsent:
              let prevStreak: Int
              if case .renderedBackoff(let s, _) = stateSnapshot[item.id] {
                prevStreak = s
              } else {
                prevStreak = 0
              }
              let nextStreak = prevStreak + 1
              let backoffSec: TimeInterval = nextStreak == 1 ? 60.0 : (nextStreak == 2 ? 300.0 : 900.0)
              phaseUpdates[item.id] = .renderedBackoff(
                streak: nextStreak,
                nextRetryAt: doneItemAt.addingTimeInterval(backoffSec)
              )
              TakeoverOverlayController.shared.upsertHumanAttentionItem(
                convId: item.id,
                title: SessionManager.cleanDisplayTitle(from: item.label),
                reasonKey: "attention.reason.confirm",
                detail: "",
                scrollHint: currentScrollHint
              )
              fputs(
                "[\(ts())] [bg-skip] conv=\(item.id) label=[\(item.label.prefix(50))] reason=rendered_no_consent ms=\(elapsedMs) streak=\(nextStreak) cooldown=\(Int(backoffSec))s\n",
                stderr
              )
            case .approved:
              break
            }
          }
        }
      }
    }
  }

  private func filterEligibleAttentionCandidates(
    _ items: [AttentionConversationItem],
    now: Date,
    geminiInForeground: Bool
  ) -> [AttentionConversationItem] {
    stateLock.lock()
    defer { stateLock.unlock() }
    return items.filter { item in
      guard let phase = bgAttentionState[item.id] else {
        // Brand-new red flag: always eligible (even when Gemini is in foreground).
        return true
      }
      if now < phase.nextEligibleAt {
        return false
      }
      if geminiInForeground {
        // When Gemini is in foreground (and user is already idle past foregroundSweepIdleThreshold),
        // allow brand-new red flags and hydrating retries up to streak <= 3 (4s / 10s / 25s backoff)
        // so slow-hydrating new/subagent chats never lock out indefinitely in foreground.
        if case .hydrating(let streak, _) = phase, streak <= 3 {
          return true
        }
        return false
      }
      return true
    }
  }
}

func axObserverCallback(
  _ observer: AXObserver,
  _ element: AXUIElement,
  _ notification: CFString,
  _ refcon: UnsafeMutableRawPointer?
) {
  guard let refcon = refcon else { return }
  let engine = Unmanaged<ApproverEngine>.fromOpaque(refcon).takeUnretainedValue()
  var pid: pid_t = 0
  if AXUIElementGetPid(element, &pid) == .success, pid > 0 {
    engine.scheduleScan(pid: pid)
  }
}

/// When launched standalone via LaunchServices (Finder double-click / `open -a`), macOS binds
/// stdout & stderr to `/dev/null`. Redirect them to `~/Library/Logs/gemini-shell-bridge/approver.log`
/// so logs, trust status, and `rotateApproverLogIfNeeded()` behave identically to launchd mode.
private func redirectNullStdioToApproverLogIfNeeded() {
  let nullFd = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
  guard nullFd >= 0 else { return }
  var nullStat = Darwin.stat()
  let nullStatOk = Darwin.fstat(nullFd, &nullStat) == 0
  Darwin.close(nullFd)
  var errStat = Darwin.stat()
  guard nullStatOk,
        Darwin.fstat(STDERR_FILENO, &errStat) == 0,
        errStat.st_dev == nullStat.st_dev,
        errStat.st_ino == nullStat.st_ino else {
    return
  }
  let logDir: String
  if let custom = ProcessInfo.processInfo.environment["GSB_LOG_DIR"], custom.hasPrefix("/") {
    logDir = custom
  } else {
    logDir = NSHomeDirectory() + "/Library/Logs/gemini-shell-bridge"
  }
  try? FileManager.default.createDirectory(
    atPath: logDir,
    withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700]
  )
  let logPath = logDir + "/approver.log"
  let fd = Darwin.open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
  guard fd >= 0 else { return }
  guard Darwin.dup2(fd, STDERR_FILENO) >= 0 else {
    if fd != STDERR_FILENO && fd != STDOUT_FILENO {
      Darwin.close(fd)
    }
    return
  }
  var outStat = Darwin.stat()
  if Darwin.fstat(STDOUT_FILENO, &outStat) == 0,
     outStat.st_dev == nullStat.st_dev,
     outStat.st_ino == nullStat.st_ino {
    if Darwin.dup2(fd, STDOUT_FILENO) >= 0 {
      setbuf(stdout, nil)
    }
  }
  if fd != STDERR_FILENO && fd != STDOUT_FILENO {
    Darwin.close(fd)
  }
  setbuf(stderr, nil)
}

func runApproverMode(
  openPanelOnLaunch: Bool = false,
  defaultAutoApproveIfUnset: Bool = true,
  takeoverExisting: Bool = false,
  isLaunchdManaged: Bool = false
) -> Never {
  if !ApproverInstanceLock.acquireWithTakeoverIfNeeded(takeover: takeoverExisting) {
    if openPanelOnLaunch {
      DistributedNotificationCenter.default().postNotificationName(
        GSBOpenPanelNotification,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
      )
      usleep(80_000)
    }
    exit(0)
  }

  redirectNullStdioToApproverLogIfNeeded()

  let trusted = AXIsProcessTrusted()
  fputs("[\(ts())] approver_trust=\(trusted)\n", stderr)

  let defaults = UserDefaults.standard
  let autoApprove = defaults.object(forKey: "GSBAutoApproveEnabled") as? Bool ?? defaultAutoApproveIfUnset
  let modelGuard = defaults.object(forKey: "GSBModelGuardEnabled") as? Bool ?? true

  if !trusted {
    fputs(
      "[\(ts())] GeminiShellBridge menubar started in degraded mode (trusted=false; remote MCP ready, click menu bar to grant Accessibility)\n",
      stderr
    )
  }

  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  installStandardEditMainMenu(for: app)

  let statusBar = StatusBarController(
    autoApproveEnabled: autoApprove,
    modelGuardEnabled: modelGuard,
    axTrusted: trusted,
    openPanelOnLaunch: openPanelOnLaunch,
    isLaunchdManaged: isLaunchdManaged
  )
  app.delegate = statusBar

  withExtendedLifetime(statusBar) {
    app.run()
  }
  exit(0)
}

/// Accessory (LSUIElement) apps without a nib have `NSApp.mainMenu == nil`, which breaks
/// standard Cmd+C / Cmd+V / Cmd+X / Cmd+A / Cmd+Z / Cmd+W shortcuts inside NSTextField & NSSecureTextField.
private func installStandardEditMainMenu(for app: NSApplication) {
  let mainMenu = NSMenu()

  let appMenuItem = NSMenuItem()
  mainMenu.addItem(appMenuItem)
  let appMenu = NSMenu()
  appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
  appMenuItem.submenu = appMenu

  let editMenuItem = NSMenuItem()
  mainMenu.addItem(editMenuItem)
  let editMenu = NSMenu(title: "Edit")
  editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
  let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
  redoItem.keyEquivalentModifierMask = [.command, .shift]
  editMenu.addItem(.separator())
  editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
  editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
  editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
  editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
  editMenuItem.submenu = editMenu

  app.mainMenu = mainMenu
}
