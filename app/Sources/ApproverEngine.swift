import AppKit
import ApplicationServices
import Darwin

// MARK: - Approver Engine (Foreground + Background Millisecond Sweep + Auto-Prefill)

final class ApproverEngine {
  // Coordinates with RemoteMcpSyncer (both in-process and external CLI process via flock)
  // so background approval never fights an in-progress remote sync or discovery.
  static var externalUiBusy: Bool {
    UiAutomationLock.shared.isBusy()
  }

  private let heartbeat: Heartbeat
  let preregisterStore: McpPreregisterStore
  private let sendInterceptor: SendInterceptor
  private let bgSweepQueue = DispatchQueue(label: "com.gemini-shell-bridge.bg-sweep", qos: .utility)
  private let stateLock = NSLock()
  private var observers: [pid_t: AXObserver] = [:]
  private var pendingScans: [pid_t: DispatchWorkItem] = [:]
  private var approvedCount = 0
  private var prefillCount = 0
  private var lastPendingLog = Date.distantPast
  private var lastBgSweep = Date.distantPast
  private var lastTapRetry = Date.distantPast
  private var _isSweepingBg = false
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
  // Maps sidebar conversation AXIdentifier -> cooldown expiration Date (prevents thrashing on non-approval prompts).
  private var bgConvCooldown: [String: Date] = [:]
  // Maps dedupeKey -> (lastClickTime, consecutiveRepeatCount) so inert history nodes back off for 60s.
  private var recentClicks: [String: (date: Date, streak: Int)] = [:]
  // Tracks windows already prefilled on their current new-chat visit so we never fight the user if they delete it.
  private var prefilledNewChatWindows: Set<String> = []
  private var workspaceTokens: [NSObjectProtocol] = []
  private var fallbackTimer: Timer?
  private var trustRevokedLogged = false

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
  var autoPrefillEnabled: Bool {
    get { preregisterStore.isEnabled }
    set { preregisterStore.setEnabled(newValue) }
  }
  var prefillText: String
  var isSendInterceptorActive: Bool { sendInterceptor.isRunning }

  init(
    heartbeat: Heartbeat,
    preregisterStore: McpPreregisterStore = .shared,
    autoApproveEnabled: Bool = true,
    autoPrefillEnabled: Bool? = nil,
    prefillText: String = "@Gemini Shell Bridge "
  ) {
    self.heartbeat = heartbeat
    self.preregisterStore = preregisterStore
    self.sendInterceptor = SendInterceptor(store: preregisterStore)
    self._autoApproveEnabled = autoApproveEnabled
    self.prefillText = prefillText
    if let explicit = autoPrefillEnabled {
      preregisterStore.setEnabled(explicit)
    }
  }

  func start() {
    let nc = NSWorkspace.shared.notificationCenter
    let launchToken = nc.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      let pid = app.processIdentifier
      self?.attachObserver(for: pid)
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
    workspaceTokens = [launchToken, termToken]

    // Start CGEventTap pre-send interceptor for silent on_send MCP pre-registration.
    _ = sendInterceptor.start()
    McpDiscoveryScanner.syncLocalFingerprintsIfChanged(store: preregisterStore)

    let livePids = syncObservers()
    for pid in livePids {
      scanPid(pid)
    }

    // Low-frequency 2.5s fallback timer: reconciles PIDs, beats watchdog, and catches silent SwiftUI updates.
    let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
      self?.fallbackTick()
    }
    RunLoop.main.add(timer, forMode: .common)
    fallbackTimer = timer
  }

  func scanAllNow() {
    let livePids = syncObservers()
    for pid in livePids {
      scanPid(pid)
    }
  }

  private func fallbackTick() {
    heartbeat.beat()
    if isSweepingBg { return }
    if !AXIsProcessTrusted() {
      if !trustRevokedLogged {
        trustRevokedLogged = true
        fputs("[\(ts())] approver_trust=false (revoked while running)\n", stderr)
      }
      for pid in Array(observers.keys) {
        detachObserver(for: pid)
      }
      return
    }
    trustRevokedLogged = false
    if preregisterStore.mode == .onSend,
       !sendInterceptor.isRunning,
       Date().timeIntervalSince(lastTapRetry) >= 5.0 {
      lastTapRetry = Date()
      _ = sendInterceptor.start()
    }
    McpDiscoveryScanner.syncLocalFingerprintsIfChanged(store: preregisterStore)
    let livePids = syncObservers()
    for pid in livePids {
      scanPid(pid, allowBgSweep: true)
    }
  }

  @discardableResult
  private func syncObservers() -> [pid_t] {
    let liveList = findGeminiPIDs()
    let livePids = Set(liveList)
    for pid in Array(observers.keys) where !livePids.contains(pid) {
      detachObserver(for: pid)
    }
    for pid in liveList where observers[pid] == nil {
      attachObserver(for: pid)
    }
    return liveList
  }

  private func attachObserver(for pid: pid_t) {
    if observers[pid] != nil { return }
    var observer: AXObserver?
    let err = AXObserverCreate(pid, axObserverCallback, &observer)
    guard err == .success, let obs = observer else {
      fputs("[\(ts())] [observer] attach failed pid=\(pid) err=\(err.rawValue)\n", stderr)
      return
    }
    let axApp = AXUIElementCreateApplication(pid)
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    let notifications = [
      kAXLayoutChangedNotification as CFString,
      kAXCreatedNotification as CFString,
      kAXFocusedUIElementChangedNotification as CFString,
      kAXWindowCreatedNotification as CFString,
    ]
    var addedCount = 0
    for notif in notifications {
      let addErr = AXObserverAddNotification(obs, axApp, notif, refcon)
      if addErr == .success || addErr == .notificationAlreadyRegistered {
        addedCount += 1
      }
    }
    guard addedCount > 0 else {
      fputs("[\(ts())] [observer] addNotification failed for pid=\(pid) (will retry)\n", stderr)
      return
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    observers[pid] = obs
    fputs("[\(ts())] [observer] attached pid=\(pid) notifs=\(addedCount) total=\(observers.count)\n", stderr)
  }

  private func detachObserver(for pid: pid_t) {
    pendingScans.removeValue(forKey: pid)?.cancel()
    prefilledNewChatWindows = prefilledNewChatWindows.filter { !$0.hasPrefix("\(pid)|") }
    if let obs = observers.removeValue(forKey: pid) {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
      fputs("[\(ts())] [observer] detached pid=\(pid) total=\(observers.count)\n", stderr)
    }
  }

  func scheduleScan(pid: pid_t, delay: TimeInterval = 0.12) {
    if isSweepingBg { return }
    // Coalesce bursty SwiftUI AX events into at most one scan per 120ms window per PID.
    if pendingScans[pid] != nil { return }
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.pendingScans.removeValue(forKey: pid)
      self.scanPid(pid)
    }
    pendingScans[pid] = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func maybePrefillComposer(pid: pid_t, winIdx: Int, composer: AXUIElement, desc: String) {
    let winKey = "\(pid)|\(winIdx)"
    if !isNewTaskComposerDescription(desc) {
      prefilledNewChatWindows.remove(winKey)
      return
    }
    let snap = preregisterStore.snapshot()
    guard snap.enabled else { return }
    // In on_send mode with an active CGEventTap, stay completely out of the user's way while typing.
    if snap.mode == .onSend && sendInterceptor.isRunning {
      return
    }
    let dynamicPrefix = preregisterStore.activeDefaultPrefix()
    let targetPrefix = dynamicPrefix.isEmpty ? prefillText : dynamicPrefix
    guard !targetPrefix.isEmpty else { return }
    if prefilledNewChatWindows.contains(winKey) { return }

    let currentVal = attr(composer, kAXValueAttribute)
    if currentVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let setErr = AXUIElementSetAttributeValue(
        composer,
        kAXValueAttribute as CFString,
        targetPrefix as CFTypeRef
      )
      if setErr == .success {
        var endRange = CFRange(location: targetPrefix.utf16.count, length: 0)
        if let rangeVal = AXValueCreate(.cfRange, &endRange) {
          _ = AXUIElementSetAttributeValue(
            composer,
            kAXSelectedTextRangeAttribute as CFString,
            rangeVal
          )
        }
        prefilledNewChatWindows.insert(winKey)
        prefillCount += 1
        fputs(
          "[\(ts())] [prefill #\(prefillCount)] pid=\(pid) win=\(winIdx) desc=[\(desc.prefix(40))] text=[\(targetPrefix)]\n",
          stderr
        )
      }
    } else {
      // User already typed something in this new chat; mark visited so we never overwrite or fight them.
      prefilledNewChatWindows.insert(winKey)
    }
  }

  func scanPid(_ pid: pid_t, allowBgSweep: Bool = false) {
    if !autoApproveEnabled && !autoPrefillEnabled {
      heartbeat.beat()
      return
    }
    if ApproverEngine.externalUiBusy || isSweepingBg {
      heartbeat.beat()
      return
    }

    // Live consent cards & composer sit near the bottom (~25 nodes); keep every scan shallow and fast (<=120 nodes / <=0.4s).
    let nodeBudget = 120
    let timeBudget: TimeInterval = 0.4

    autoreleasepool {
      heartbeat.beat()
      let now = Date()
      recentClicks = recentClicks.filter { _, entry in
        let ttl: TimeInterval = entry.streak >= 2 ? 65.0 : 8.0
        return now.timeIntervalSince(entry.date) < ttl
      }
      bgConvCooldown = bgConvCooldown.filter { _, until in until > now }

      let axApp = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(axApp, 1.5)
      var rawWindows: CFTypeRef?
      AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows)

      let windows = (rawWindows as? [AXUIElement]) ?? []
      var anyWindowClicked = false
      var primaryWindowForBgSweep: (window: AXUIElement, composer: AXUIElement)? = nil

      for (winIdx, window) in windows.enumerated() {
        let outcome = scanAndApproveWindow(
          pid: pid,
          winIdx: winIdx,
          window: window,
          now: now,
          nodeBudget: nodeBudget,
          timeBudget: timeBudget,
          allowPrefill: true,
          logTag: nil
        )
        if outcome.clicked {
          anyWindowClicked = true
        }
        if primaryWindowForBgSweep == nil, let comp = outcome.composer {
          primaryWindowForBgSweep = (window, comp)
        }
      }

      // Only run lightweight visible-rows background sweep on the 2.5s timer (never inside AXObserver
      // layout callbacks), and only when a chat composer is present (rules out Connectors/Settings pages
      // with zero extra tree walks).
      if allowBgSweep,
         autoApproveEnabled,
         !anyWindowClicked,
         !ApproverEngine.externalUiBusy,
         now.timeIntervalSince(lastBgSweep) >= 2.0,
         let primary = primaryWindowForBgSweep {
        lastBgSweep = now
        sweepBackgroundAttentionConversations(
          pid: pid,
          window: primary.window,
          activeComposer: primary.composer
        )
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
    logTag: String?
  ) -> (clicked: Bool, composer: AXUIElement?) {
    var visited = 0
    var allowCandidates = 0
    var clicked = false
    var skippedCooldown = false
    var foundComposer: (el: AXUIElement, desc: String)? = nil
    let scanStart = Date()

    struct FallbackCandidate {
      let btn: AXUIElement
      let label: String
      let title: String
      let detail: Bool
      let cancel: Bool
      let nodes: Int
    }
    var fallback: FallbackCandidate? = nil

    func isInCooldown(_ key: String, bareLabel: Bool) -> Bool {
      guard let entry = recentClicks[key] else { return false }
      let cooldown: TimeInterval = (bareLabel && entry.streak >= 2) ? 60.0 : 1.5
      return now.timeIntervalSince(entry.date) < cooldown
    }

    func recordClick(_ key: String) {
      if let prev = recentClicks[key], now.timeIntervalSince(prev.date) < 6.0 {
        recentClicks[key] = (now, prev.streak + 1)
      } else {
        recentClicks[key] = (now, 1)
      }
    }

    let prefixTag = logTag.map { "[\($0)] " } ?? ""

    func scanWindow(_ el: AXUIElement, _ depth: Int) {
      if visited >= nodeBudget || depth > 28 { return }
      if !autoApproveEnabled && foundComposer != nil { return }
      if clicked && (!allowPrefill || !autoPrefillEnabled || foundComposer != nil) { return }
      if visited > 0 && visited % 15 == 0 {
        heartbeat.beat()
        if Date().timeIntervalSince(scanStart) > timeBudget { return }
      }
      visited += 1
      guard let node = fetchScanNode(el) else { return }
      if depth > 0 && shouldPruneSubtree(node) { return }

      if foundComposer == nil, node.role == (kAXTextAreaRole as String), isComposerDescription(node.description) {
        foundComposer = (el, node.description)
        if !autoApproveEnabled { return }
      }

      let texts = node.texts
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
          let dedupeKey = "\(pid)|\(card.title)|\(targetLabel)"
          if isInCooldown(dedupeKey, bareLabel: !isShortcut) {
            skippedCooldown = true
          } else if isAlways || isShortcut {
            let err = AXUIElementPerformAction(targetBtn, kAXPressAction as CFString)
            if err == .success {
              recordClick(dedupeKey)
              approvedCount += 1
              clicked = true
              let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
              fputs(
                "[\(ts())] [\(approvedCount)] \(prefixTag)approved pid=\(pid) title=[\(card.title.prefix(80))] btn=[\(targetLabel.prefix(40))] detail=\(card.detail) cancel=\(card.cancel) nodes=\(visited) ms=\(elapsedMs) err=0\n",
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

      // Skip fetching children for leaf roles or when budget is exhausted.
      if visited >= nodeBudget || node.role == (kAXStaticTextRole as String) || node.role == (kAXImageRole as String) {
        return
      }
      for child in fetchScanChildren(el).reversed() {
        if visited >= nodeBudget { return }
        if !autoApproveEnabled && foundComposer != nil { return }
        if clicked && (!allowPrefill || !autoPrefillEnabled || foundComposer != nil) { return }
        scanWindow(child, depth + 1)
      }
    }

    scanWindow(window, 0)

    if allowPrefill, let comp = foundComposer {
      maybePrefillComposer(pid: pid, winIdx: winIdx, composer: comp.el, desc: comp.desc)
    }

    if autoApproveEnabled, !clicked, let fb = fallback {
      let dedupeKey = "\(pid)|\(fb.title)|\(fb.label)"
      if !isInCooldown(dedupeKey, bareLabel: true) {
        let err = AXUIElementPerformAction(fb.btn, kAXPressAction as CFString)
        if err == .success {
          recordClick(dedupeKey)
          approvedCount += 1
          clicked = true
          let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
          let streak = recentClicks[dedupeKey]?.streak ?? 1
          let backoffNote = streak >= 2 ? " backoff=60s" : ""
          fputs(
            "[\(ts())] [\(approvedCount)] \(prefixTag)approved pid=\(pid) title=[\(fb.title.prefix(80))] btn=[\(fb.label.prefix(40))] detail=\(fb.detail) cancel=\(fb.cancel) nodes=\(fb.nodes) ms=\(elapsedMs) err=0\(backoffNote)\n",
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

    if autoApproveEnabled && !clicked && !skippedCooldown && allowCandidates > 0 && now.timeIntervalSince(lastPendingLog) > 5 {
      lastPendingLog = now
      let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
      fputs(
        "[\(ts())] [pending] \(prefixTag)pid=\(pid) allowCandidates=\(allowCandidates) nodes=\(visited) ms=\(elapsedMs)\n",
        stderr
      )
    }

    return (clicked, foundComposer?.el)
  }

  /// Background millisecond-level sweep:
  /// Scans Gemini's sidebar for non-active conversations marked "需要注意" / "needs attention",
  /// switches purely in the background via AXPress (never activates/steals foreground), approves
  /// any matching consent card (preferring "Always allow"), and immediately switches back to the
  /// user's original conversation or New Chat view.
  private func sweepBackgroundAttentionConversations(
    pid: pid_t,
    window: AXUIElement,
    activeComposer: AXUIElement
  ) {
    // Never interrupt while user is actively typing a non-default draft in frontmost Gemini.
    if let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
       frontPid == pid {
      let draft = attr(activeComposer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
      let dynamicDefault = preregisterStore.activeDefaultPrefix().trimmingCharacters(in: .whitespacesAndNewlines)
      let defaultPrefix = dynamicDefault.isEmpty
        ? prefillText.trimmingCharacters(in: .whitespacesAndNewlines)
        : dynamicDefault
      if !draft.isEmpty && draft != defaultPrefix {
        return
      }
    }

    let now = Date()
    let candidates = AXSupport.findNeedsAttentionBackgroundConversations(
      in: window,
      cooldowns: bgConvCooldown,
      now: now
    )
    guard !candidates.isEmpty else { return }

    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    // Only sweep when we know how to reliably restore the user's current view (never strand from .unknown/.connectors).
    switch savedView {
    case .conversation, .newChat:
      break
    case .connectors, .unknown:
      return
    }

    isSweepingBg = true
    pendingScans.removeValue(forKey: pid)?.cancel()
    let batch = Array(candidates.prefix(3))

    // Run blocking poll/restore loop off the main RunLoop so CGEventTap and menu bar UI stay responsive.
    bgSweepQueue.async { [weak self] in
      guard let self = self else { return }
      var switchedAny = false
      var cooldownUpdates: [String: Date] = [:]

      defer {
        if switchedAny && !ApproverEngine.externalUiBusy {
          self.heartbeat.beat()
          AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
          fputs("[\(ts())] [bg-restore] restored view=\(savedView)\n", stderr)
        }
        DispatchQueue.main.async {
          for (cid, until) in cooldownUpdates {
            self.bgConvCooldown[cid] = until
          }
          self.pendingScans.removeValue(forKey: pid)?.cancel()
          self.lastBgSweep = Date()
          self.isSweepingBg = false
        }
      }

      for item in batch {
        self.heartbeat.beat()
        if ApproverEngine.externalUiBusy || !self.autoApproveEnabled { break }

        let t0 = Date()
        let pressErr = AXUIElementPerformAction(item.button, kAXPressAction as CFString)
        // SwiftUI sidebar buttons frequently return spurious -25200 (failure) or -25205 (unsupported)
        // even when the conversation actually switched; only abort on fatal/invalid element errors.
        if pressErr != .success && pressErr.rawValue != -25205 && pressErr.rawValue != -25200 {
          cooldownUpdates[item.id] = Date().addingTimeInterval(15.0)
          fputs("[\(ts())] [bg-skip] conv=\(item.id) press_err=\(pressErr.rawValue)\n", stderr)
          continue
        }
        switchedAny = true

        // Poll rapidly (~70ms intervals, up to 1.0s) for the conversation's consent card to render.
        var approved = false
        let pollDeadline = Date().addingTimeInterval(1.0)
        while Date() < pollDeadline {
          usleep(70_000)
          self.heartbeat.beat()
          if ApproverEngine.externalUiBusy || !self.autoApproveEnabled { break }
          let res = self.scanAndApproveWindow(
            pid: pid,
            winIdx: 0,
            window: window,
            now: Date(),
            nodeBudget: 120,
            timeBudget: 0.25,
            allowPrefill: false,
            logTag: "bg:\(item.id.replacingOccurrences(of: "sidebar.conversation.", with: ""))"
          )
          if res.clicked {
            approved = true
            usleep(120_000)
            break
          }
        }

        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
        if approved {
          // Short cooldown while Gemini clears the sidebar "needs attention" badge asynchronously.
          cooldownUpdates[item.id] = Date().addingTimeInterval(4.0)
        } else {
          // Not an auto-approvable tool consent card (e.g. a normal user question); back off 30s.
          cooldownUpdates[item.id] = Date().addingTimeInterval(30.0)
          fputs(
            "[\(ts())] [bg-skip] conv=\(item.id) label=[\(item.label.prefix(50))] reason=no_consent_card ms=\(elapsedMs) cooldown=30s\n",
            stderr
          )
        }
      }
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

func runApproverMode(
  openPanelOnLaunch: Bool = false,
  defaultAutoApproveIfUnset: Bool = true
) -> Never {
  if !ApproverInstanceLock.tryAcquire() {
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

  let trusted = AXIsProcessTrusted()
  fputs("[\(ts())] approver_trust=\(trusted)\n", stderr)

  let defaults = UserDefaults.standard
  let autoPrefill = defaults.object(forKey: "GSBAutoPrefillEnabled") as? Bool ?? true
  let autoApprove = defaults.object(forKey: "GSBAutoApproveEnabled") as? Bool ?? defaultAutoApproveIfUnset
  let prefix = ProcessInfo.processInfo.environment["GSB_AUTO_PREFIX"]
    ?? defaults.string(forKey: "GSBAutoPrefillText")
    ?? "@Gemini Shell Bridge "

  if !trusted {
    fputs(
      "[\(ts())] GeminiShellBridge menubar started in degraded mode (trusted=false; remote MCP ready, click menu bar to grant Accessibility)\n",
      stderr
    )
  }

  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)

  let statusBar = StatusBarController(
    autoApproveEnabled: autoApprove,
    autoPrefillEnabled: autoPrefill,
    prefillText: prefix,
    axTrusted: trusted,
    openPanelOnLaunch: openPanelOnLaunch
  )
  app.delegate = statusBar

  withExtendedLifetime(statusBar) {
    app.run()
  }
  exit(0)
}
