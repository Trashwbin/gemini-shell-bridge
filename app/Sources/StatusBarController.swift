import AppKit
import ApplicationServices
import Darwin

// MARK: - Menu Bar Status Controller (Left-click: 3-Tab Panel | Right-click: Quick Menu)

final class StatusBarController: NSObject, NSApplicationDelegate, NSMenuDelegate, PreferencesPanelBridge {
  private struct RemoteState {
    let pid: pid_t
    let mode: String
    let mcpUrl: String
    let port: Int
    let publicProbeOk: Bool
  }

  private let statusItem: NSStatusItem
  private let isLaunchdManaged: Bool
  private let preregisterStore = McpPreregisterStore.shared
  private var preferencesPanel: PreferencesPanelController?
  private var autoPrefillEnabled: Bool
  private(set) var autoApproveEnabled: Bool
  private(set) var modelGuardEnabled: Bool
  private(set) var axTrusted: Bool
  private(set) var geminiAppState: GeminiAppState = .notRunning
  private(set) var mcpNeedsGeminiRestart: Bool = false
  private(set) var isRestartingGemini: Bool = false
  private let selfCheckQueue = DispatchQueue(label: "com.gemini-shell-bridge.selfcheck", qos: .utility)
  private let selfCheckLock = NSLock()
  private var selfCheckInFlight = false
  private var selfCheckPending = false
  private var lastKnownConnectorReady = false
  private var geminiLaunchRetryWorkItems: [DispatchWorkItem] = []
  private let skillAutoSyncLock = NSLock()
  private var skillAutoSyncInFlight = false
  private var lastSkillAutoSyncFailures: [String: (sha: String, at: Date)] = [:]

  var isSyncingShellSkill: Bool {
    skillAutoSyncLock.lock()
    defer { skillAutoSyncLock.unlock() }
    return skillAutoSyncInFlight
  }
  private var engine: ApproverEngine?
  private var heartbeat: Heartbeat?
  private var axWatchDeadline: Date?
  private var fdaWatchDeadline: Date?
  private let fdaKickstartLock = NSLock()
  private var lastFdaHelperKickstartAt: Date = .distantPast
  private var isKickstartingHelper = false

  private let contextMenu = NSMenu()
  private let headerItem = NSMenuItem(title: "Gemini Shell Bridge", action: nil, keyEquivalent: "")
  private let openPanelItem = NSMenuItem(
    title: L10n.t("menu.open_panel"),
    action: #selector(openPreferencesPanel),
    keyEquivalent: ","
  )
  private let openGeminiItem = NSMenuItem(
    title: L10n.t("ax.action.open_gemini"),
    action: #selector(launchGeminiFromMenu),
    keyEquivalent: ""
  )
  private let grantAxItem = NSMenuItem(
    title: L10n.t("menu.grant_ax"),
    action: #selector(requestAccessibilityPermission),
    keyEquivalent: ""
  )
  private let prefillItem = NSMenuItem(
    title: L10n.t("menu.prereg"),
    action: #selector(togglePrefill),
    keyEquivalent: ""
  )
  private let approveItem = NSMenuItem(
    title: L10n.t("menu.auto_approve"),
    action: #selector(toggleApprove),
    keyEquivalent: ""
  )
  private let remoteMenuItem = NSMenuItem(
    title: L10n.t("menu.remote"),
    action: nil,
    keyEquivalent: ""
  )
  private let remoteSubmenu = NSMenu(title: L10n.t("menu.remote"))
  private let remoteToggleItem = NSMenuItem(
    title: L10n.t("menu.remote_start"),
    action: #selector(toggleRemoteMcp),
    keyEquivalent: ""
  )
  private let remoteCopyItem = NSMenuItem(
    title: L10n.t("remote.copy_url"),
    action: #selector(copyRemoteUrl),
    keyEquivalent: ""
  )
  private let remoteRotateItem = NSMenuItem(
    title: L10n.t("remote.rotate_url"),
    action: #selector(rotateRemoteUrl),
    keyEquivalent: ""
  )
  private let remoteSyncItem = NSMenuItem(
    title: L10n.t("remote.sync_gemini"),
    action: #selector(syncRemoteToGemini),
    keyEquivalent: ""
  )
  private let remoteLogItem = NSMenuItem(
    title: L10n.t("menu.view_log"),
    action: #selector(openRemoteLog),
    keyEquivalent: ""
  )
  private let checkUpdateItem = NSMenuItem(
    title: L10n.t("update.menu_check"),
    action: #selector(handleCheckUpdateFromMenu),
    keyEquivalent: ""
  )
  private let logItem = NSMenuItem(
    title: L10n.t("menu.view_log"),
    action: #selector(openLog),
    keyEquivalent: ""
  )
  private let quitItem = NSMenuItem(
    title: L10n.t("general.stop_assistant"),
    action: #selector(stopAssistant),
    keyEquivalent: ""
  )

  private var remoteBusy = false
  private var remoteBusyLabel = ""
  private var remoteLastError: String?
  private var remoteSyncError: String?
  private var remoteSyncErrorIsGeminiState = false
  private let remoteStateQueue = DispatchQueue(label: "com.gemini-shell-bridge.remote-state", qos: .utility)
  private var isReloadingRemoteState = false
  private var remoteState: RemoteState?
  private var verifiedRemotePid: pid_t = 0
  private var verifiedRemotePidStart: String?
  private var refreshTimer: Timer?
  private var openPanelObserver: NSObjectProtocol?
  private var languageObserver: NSObjectProtocol?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var sleepController: SleepAssertionController!
  private var sleepEvalTickCounter: Int = 0

  init(
    autoApproveEnabled: Bool,
    modelGuardEnabled: Bool = true,
    axTrusted: Bool,
    openPanelOnLaunch: Bool = false,
    isLaunchdManaged: Bool = false
  ) {
    self.isLaunchdManaged = isLaunchdManaged
    self.autoApproveEnabled = autoApproveEnabled
    self.modelGuardEnabled = modelGuardEnabled
    self.autoPrefillEnabled = McpPreregisterStore.shared.isEnabled
    self.axTrusted = axTrusted
    self.geminiAppState = AXSupport.checkGeminiAppState()
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    super.init()
    rotateApproverLogIfNeeded(isStartup: true)
    self.sleepController = SleepAssertionController(dataDir: dataDirURL())
    TakeoverOverlayController.shared.start()
    setupStatusButtonAndContextMenu()
    if axTrusted {
      PermissionAuthState.recordAuthorized(kind: .accessibility)
      activateAxEngine()
    } else {
      DispatchQueue.global(qos: .utility).async {
        PermissionAuthState.autoResetStaleAccessibilityIfUpgraded()
      }
    }
    UpdateChecker.shared.startBackgroundChecks { [weak self] in
      self?.refreshUI()
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
      self?.ensureHelperRunningAndCurrent()
    }
    reloadRemoteStateFast()
    refreshUI()
    sleepController.evaluateAsync(remoteRunning: remoteState != nil) { [weak self] in
      self?.refreshUI()
    }
    reloadRemoteStateAsync { [weak self] changed in
      guard let self = self else { return }
      if changed {
        self.refreshUI()
        self.sleepController.evaluateAsync(remoteRunning: self.remoteState != nil) { [weak self] in
          self?.refreshUI()
        }
      }
    }

    openPanelObserver = DistributedNotificationCenter.default().addObserver(
      forName: GSBOpenPanelNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      fputs("[\(ts())] [panel] received openPanel notification\n", stderr)
      self?.showPreferencesPanel()
    }

    let wsCenter = NSWorkspace.shared.notificationCenter
    let launchObs = wsCenter.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      guard let self = self else { return }
      if self.mcpNeedsGeminiRestart {
        self.mcpNeedsGeminiRestart = false
      }
      self.syncGeminiAppStateAndRefresh()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
        self?.syncGeminiAppStateAndRefresh()
      }
      if !self.lastKnownConnectorReady {
        self.scheduleGeminiLaunchSelfCheckRetries()
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
        self?.autoSyncShellSkillIfNeeded(trigger: "gemini_launch")
      }
    }
    let termObs = wsCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.google.GeminiMacOS" else { return }
      guard let self = self else { return }
      self.cancelGeminiLaunchSelfCheckRetries()
      if self.mcpNeedsGeminiRestart {
        self.mcpNeedsGeminiRestart = false
      }
      self.syncGeminiAppStateAndRefresh()
    }
    workspaceObservers = [launchObs, termObs]

    languageObserver = NotificationCenter.default.addObserver(
      forName: AppLanguage.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.refreshStaticMenuTitles()
      self?.refreshUI()
      self?.preferencesPanel?.rebuildForLanguageChange()
    }

    refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      guard let self = self else { return }
      let nowTrusted = AXIsProcessTrusted()
      var uiDirty = false
      if !self.axTrusted {
        if let deadline = self.axWatchDeadline, Date() > deadline {
          self.axWatchDeadline = nil
        }
        if nowTrusted {
          self.axWatchDeadline = nil
          self.axTrusted = true
          fputs("[\(ts())] approver_trust=true\n", stderr)
          PermissionAuthState.recordAuthorized(kind: .accessibility)
          self.activateAxEngine()
          uiDirty = true
        }
      } else if !nowTrusted {
        self.axTrusted = false
        self.axWatchDeadline = nil
        uiDirty = true
      }
      let nextGemini = AXSupport.checkGeminiAppState()
      if nextGemini != self.geminiAppState {
        self.geminiAppState = nextGemini
        if nextGemini.isReady, self.remoteSyncErrorIsGeminiState {
          self.remoteSyncError = nil
          self.remoteSyncErrorIsGeminiState = false
        }
        uiDirty = true
      }
      if uiDirty {
        self.refreshUI()
      }
      if !self.remoteBusy {
        self.reloadRemoteStateAsync { [weak self] changed in
          guard let self = self else { return }
          if changed {
            self.refreshUI()
            self.sleepController.evaluateAsync(remoteRunning: self.remoteState != nil) { [weak self] in
              self?.refreshUI()
            }
          }
        }
      }
      self.sleepEvalTickCounter &+= 1
      if self.sleepEvalTickCounter % 2 == 0 {
        self.sleepController.evaluateAsync(remoteRunning: self.remoteState != nil) { [weak self] in
          self?.refreshUI()
        }
      }
      if self.sleepEvalTickCounter % 300 == 0 {
        self.rotateApproverLogIfNeeded()
      }
    }

    if openPanelOnLaunch {
      DispatchQueue.main.async { [weak self] in
        self?.showPreferencesPanel()
      }
    }
  }

  deinit {
    refreshTimer?.invalidate()
    if let obs = openPanelObserver {
      DistributedNotificationCenter.default().removeObserver(obs)
    }
    if let obs = languageObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    let wsCenter = NSWorkspace.shared.notificationCenter
    for obs in workspaceObservers {
      wsCenter.removeObserver(obs)
    }
    TakeoverOverlayController.shared.stop()
    sleepController?.releaseNow()
    engine?.stop()
  }

  private func syncGeminiAppStateAndRefresh() {
    let next = AXSupport.checkGeminiAppState()
    if next != geminiAppState {
      geminiAppState = next
      if next.isReady, remoteSyncErrorIsGeminiState {
        remoteSyncError = nil
        remoteSyncErrorIsGeminiState = false
      }
      fputs("[\(ts())] [gemini-state] \(next.statusLabel)\n", stderr)
    }
    refreshUI()
  }

  // MARK: - AX Engine Lifecycle

  private func activateAxEngine() {
    guard engine == nil else { return }
    let hb = Heartbeat()
    self.heartbeat = hb
    let launchdManaged = self.isLaunchdManaged
    let bundlePath = Bundle.main.bundlePath
    let watchdog = Thread {
      while true {
        sleep(2)
        if hb.age() > 15 {
          if launchdManaged {
            fputs("[\(ts())] watchdog: AX stalled >15s, exiting for launchd restart\n", stderr)
          } else {
            fputs("[\(ts())] watchdog: AX stalled >15s, relaunching standalone app in background\n", stderr)
            if bundlePath.hasSuffix(".app") {
              Self.spawnDetachedStandaloneRelaunch(bundlePath: bundlePath)
            }
          }
          fflush(stderr)
          Darwin._exit(3)
        }
      }
    }
    watchdog.start()

    // Helper for watchdog standalone relaunch is defined below.

    let eng = ApproverEngine(
      heartbeat: hb,
      preregisterStore: preregisterStore,
      autoApproveEnabled: autoApproveEnabled,
      modelGuardEnabled: modelGuardEnabled
    )
    self.engine = eng
    let snap = preregisterStore.snapshot()
    self.autoPrefillEnabled = snap.enabled
    fputs(
      "[\(ts())] GeminiShellBridge approver started trusted=true mode=AXObserver preregister=\(snap.enabled) autoApprove=\(autoApproveEnabled) modelGuard=\(modelGuardEnabled)\n",
      stderr
    )
    eng.start()
  }

  // MARK: - Status Bar Button & Right-Click Context Menu

  private func makeMenuBarTemplateIcon(active: Bool) -> NSImage {
    let size = NSSize(width: 22, height: 18)
    let img = NSImage(size: size, flipped: false) { _ in
      NSColor.black.set()

      // Left: Gemini 4-point sparkle star (solid when active, crisp outline when paused/untrusted)
      let cx: CGFloat = 5.6
      let cy: CGFloat = 9.0
      let rx: CGFloat = 4.6
      let ry: CGFloat = 5.2
      let pinch: CGFloat = 1.05
      let star = NSBezierPath()
      star.move(to: NSPoint(x: cx, y: cy + ry))
      star.curve(
        to: NSPoint(x: cx + rx, y: cy),
        controlPoint1: NSPoint(x: cx + pinch * 0.45, y: cy + pinch),
        controlPoint2: NSPoint(x: cx + pinch, y: cy + pinch * 0.45)
      )
      star.curve(
        to: NSPoint(x: cx, y: cy - ry),
        controlPoint1: NSPoint(x: cx + pinch, y: cy - pinch * 0.45),
        controlPoint2: NSPoint(x: cx + pinch * 0.45, y: cy - pinch)
      )
      star.curve(
        to: NSPoint(x: cx - rx, y: cy),
        controlPoint1: NSPoint(x: cx - pinch * 0.45, y: cy - pinch),
        controlPoint2: NSPoint(x: cx - pinch, y: cy - pinch * 0.45)
      )
      star.curve(
        to: NSPoint(x: cx, y: cy + ry),
        controlPoint1: NSPoint(x: cx - pinch, y: cy + pinch * 0.45),
        controlPoint2: NSPoint(x: cx - pinch * 0.45, y: cy + pinch)
      )
      star.close()
      if active {
        star.fill()
      } else {
        star.lineWidth = 1.2
        star.lineJoinStyle = .round
        star.stroke()
      }

      // Right: crisp >_ terminal prompt mark
      let prompt = NSBezierPath()
      prompt.move(to: NSPoint(x: 11.7, y: 12.8))
      prompt.line(to: NSPoint(x: 15.2, y: 9.1))
      prompt.line(to: NSPoint(x: 11.7, y: 5.4))
      prompt.move(to: NSPoint(x: 16.3, y: 5.4))
      prompt.line(to: NSPoint(x: 20.7, y: 5.4))
      prompt.lineWidth = 1.75
      prompt.lineCapStyle = .round
      prompt.lineJoinStyle = .round
      prompt.stroke()
      return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Gemini Shell Bridge"
    return img
  }

  private func setupStatusButtonAndContextMenu() {
    if let btn = statusItem.button {
      btn.image = makeMenuBarTemplateIcon(active: axTrusted && (autoPrefillEnabled || autoApproveEnabled))
      btn.target = self
      btn.action = #selector(handleStatusBarClick(_:))
      btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    contextMenu.autoenablesItems = false
    contextMenu.delegate = self
    headerItem.isEnabled = false
    contextMenu.addItem(headerItem)
    contextMenu.addItem(.separator())

    openPanelItem.target = self
    openGeminiItem.target = self
    grantAxItem.target = self
    prefillItem.target = self
    approveItem.target = self
    contextMenu.addItem(openPanelItem)
    contextMenu.addItem(openGeminiItem)
    contextMenu.addItem(grantAxItem)
    contextMenu.addItem(.separator())
    contextMenu.addItem(prefillItem)
    contextMenu.addItem(approveItem)
    contextMenu.addItem(.separator())

    remoteToggleItem.target = self
    remoteCopyItem.target = self
    remoteRotateItem.target = self
    remoteSyncItem.target = self
    remoteLogItem.target = self
    remoteSubmenu.autoenablesItems = false
    remoteSubmenu.addItem(remoteToggleItem)
    remoteSubmenu.addItem(.separator())
    remoteSubmenu.addItem(remoteCopyItem)
    remoteSubmenu.addItem(remoteRotateItem)
    remoteSubmenu.addItem(remoteSyncItem)
    remoteSubmenu.addItem(.separator())
    remoteSubmenu.addItem(remoteLogItem)
    remoteMenuItem.submenu = remoteSubmenu
    contextMenu.addItem(remoteMenuItem)
    contextMenu.addItem(.separator())

    checkUpdateItem.target = self
    contextMenu.addItem(checkUpdateItem)

    logItem.target = self
    contextMenu.addItem(logItem)

    quitItem.target = self
    contextMenu.addItem(quitItem)
    refreshStaticMenuTitles()
  }

  private func refreshStaticMenuTitles() {
    openPanelItem.title = L10n.t("menu.open_panel")
    approveItem.title = L10n.t("menu.auto_approve")
    remoteSubmenu.title = L10n.t("menu.remote")
    remoteCopyItem.title = L10n.t("remote.copy_url")
    remoteRotateItem.title = L10n.t("remote.rotate_url")
    remoteSyncItem.title = L10n.t("remote.sync_gemini")
    remoteLogItem.title = L10n.t("menu.view_log")
    if let upd = UpdateChecker.shared.availableUpdate {
      checkUpdateItem.title = L10n.f("update.menu_available", upd.version)
    } else {
      checkUpdateItem.title = L10n.t("update.menu_check")
    }
    logItem.title = L10n.t("menu.view_log")
    quitItem.title = L10n.t("general.stop_assistant")
  }

  @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
    let event = NSApp.currentEvent
    let isRightClick = event?.type == .rightMouseUp
      || (event?.modifierFlags.contains(.control) ?? false)

    if isRightClick {
      syncTrustAndRemoteState()
      refreshUI()
      statusItem.menu = contextMenu
      statusItem.button?.performClick(nil)
      statusItem.menu = nil
      return
    }

    // Left click: toggle the native 3-tab preferences panel directly.
    syncTrustAndRemoteState()
    refreshUI()
    ensurePreferencesPanel().toggle()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showPreferencesPanel()
    return true
  }

  func menuDidClose(_ menu: NSMenu) {
    if menu === contextMenu {
      statusItem.menu = nil
    }
  }

  private func syncTrustAndRemoteState() {
    let nowTrusted = AXIsProcessTrusted()
    if !axTrusted && nowTrusted {
      axTrusted = true
      axWatchDeadline = nil
      fputs("[\(ts())] approver_trust=true\n", stderr)
      PermissionAuthState.recordAuthorized(kind: .accessibility)
      activateAxEngine()
    } else if axTrusted && !nowTrusted {
      axTrusted = false
      axWatchDeadline = nil
    }
    geminiAppState = AXSupport.checkGeminiAppState()
    if !remoteBusy {
      reloadRemoteState()
    }
  }

  private func ensurePreferencesPanel() -> PreferencesPanelController {
    if let existing = preferencesPanel {
      return existing
    }
    let panel = PreferencesPanelController(bridge: self, preregisterStore: preregisterStore)
    preferencesPanel = panel
    return panel
  }

  private func showPreferencesPanel(tab: PreferencesPanelController.Tab? = nil) {
    syncTrustAndRemoteState()
    refreshUI()
    ensurePreferencesPanel().show(tab: tab)
    // User just opened the app/panel (not typing in Gemini): auto-relay any stale local MCP or terminal Skill.
    ensureHelperRunningAndCurrent()
    autoSyncShellSkillIfNeeded(trigger: "panel_open")
  }

  // MARK: - Paths & Standalone CLI Resolution

  private func dataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  private func logDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_LOG_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Logs/gemini-shell-bridge")
  }

  /// Resolve the CLI executable:
  /// 1. Self-contained bundled `GeminiShellBridge.app/Contents/Resources/runtime/bin/gsb`
  /// 2. Explicit `GSB_REPO_DIR` override
  /// 3. Development repo `bin/gsb`
  private func resolveCliExecutable() -> (cli: URL, cwd: URL)? {
    let fm = FileManager.default
    if let resURL = Bundle.main.resourceURL {
      let bundled = resURL.appendingPathComponent("runtime/bin/gsb")
      if fm.isExecutableFile(atPath: bundled.path) {
        return (bundled, resURL.appendingPathComponent("runtime"))
      }
    }
    if let custom = ProcessInfo.processInfo.environment["GSB_REPO_DIR"], !custom.isEmpty {
      let dir = URL(fileURLWithPath: custom)
      let candidate = dir.appendingPathComponent("bin/gsb")
      if fm.isExecutableFile(atPath: candidate.path) {
        return (candidate, dir)
      }
    }
    let fromBundle = Bundle.main.bundleURL
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let bundleCandidate = fromBundle.appendingPathComponent("bin/gsb")
    if fm.isExecutableFile(atPath: bundleCandidate.path) {
      return (bundleCandidate, fromBundle)
    }
    let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    var cur = execURL.deletingLastPathComponent()
    for _ in 0..<6 {
      let candidate = cur.appendingPathComponent("bin/gsb")
      if fm.isExecutableFile(atPath: candidate.path) {
        return (candidate, cur)
      }
      cur = cur.deletingLastPathComponent()
    }
    return nil
  }

  private func buildCliEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    let home = NSHomeDirectory()
    let defaultPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    if let existing = env["PATH"], !existing.isEmpty {
      env["PATH"] = "\(defaultPath):\(existing)"
    } else {
      env["PATH"] = defaultPath
    }
    return env
  }

  private func runCliCapture(
    args: [String],
    timeoutSeconds: TimeInterval = 20.0
  ) -> (exitCode: Int32, output: String) {
    guard let resolved = resolveCliExecutable() else {
      return (-1, L10n.t("menu.err.no_cli"))
    }
    let proc = Process()
    proc.executableURL = resolved.cli
    proc.arguments = args
    proc.currentDirectoryURL = resolved.cwd
    proc.environment = buildCliEnvironment()

    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe

    let outputLock = NSLock()
    var capturedData = Data()
    let readHandle = pipe.fileHandleForReading
    readHandle.readabilityHandler = { handle in
      let chunk = handle.availableData
      if chunk.isEmpty {
        handle.readabilityHandler = nil
        return
      }
      outputLock.lock()
      if capturedData.count < 131072 {
        capturedData.append(chunk)
      }
      outputLock.unlock()
    }

    let doneSem = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in doneSem.signal() }

    do {
      try proc.run()
      var timedOut = false
      if doneSem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        timedOut = true
        if proc.isRunning {
          proc.terminate()
          if doneSem.wait(timeout: .now() + 2.0) == .timedOut && proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            _ = doneSem.wait(timeout: .now() + 1.0)
          }
        }
      }
      readHandle.readabilityHandler = nil
      try? readHandle.close()
      let code: Int32 = timedOut ? -2 : proc.terminationStatus
      outputLock.lock()
      let text = timedOut ? L10n.f("menu.err.timeout", Int(timeoutSeconds)) : (String(data: capturedData, encoding: .utf8) ?? "")
      outputLock.unlock()
      return (code, text)
    } catch {
      readHandle.readabilityHandler = nil
      try? readHandle.close()
      return (-1, error.localizedDescription)
    }
  }

  private func hasSavedFixedRemoteConfig() -> Bool {
    let cfgURL = dataDirURL().appendingPathComponent("remote-config.json")
    guard let data = try? Data(contentsOf: cfgURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return false
    }
    let url = (obj["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let token = (obj["token"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let tunnel = (obj["tunnel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return !url.isEmpty && (!token.isEmpty || !tunnel.isEmpty)
  }

  private static func normalizeProcessStartTime(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let normalized = raw
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    return normalized.isEmpty ? nil : normalized
  }

  private func fetchProcessStartTime(pid: pid_t) -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-o", "lstart=", "-p", String(pid)]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
      try proc.run()
      proc.waitUntilExit()
      guard proc.terminationStatus == 0 else { return nil }
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      return Self.normalizeProcessStartTime(String(data: data, encoding: .utf8))
    } catch {
      return nil
    }
  }

  /// Fast, non-blocking local JSON + kill(0) check safe to call on main thread (never spawns `ps`).
  private func reloadRemoteStateFast() {
    let prevUrl = remoteState?.mcpUrl
    let stateURL = dataDirURL().appendingPathComponent("remote-state.json")
    guard let data = try? Data(contentsOf: stateURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let pidNum = obj["pid"] as? Int,
          pidNum > 1,
          let mcpUrl = obj["mcp_url"] as? String,
          !mcpUrl.isEmpty else {
      remoteState = nil
      verifiedRemotePid = 0
      verifiedRemotePidStart = nil
      remoteSyncError = nil
      return
    }
    let pid = pid_t(pidNum)
    if kill(pid, 0) == 0 || errno == EPERM {
      let mode = (obj["mode"] as? String) ?? "quick"
      let port = (obj["port"] as? Int) ?? 18765
      let publicProbeOk = (obj["public_probe_ok"] as? Bool) ?? true
      remoteState = RemoteState(pid: pid, mode: mode, mcpUrl: mcpUrl, port: port, publicProbeOk: publicProbeOk)
      remoteLastError = nil
      if prevUrl != nil && prevUrl != mcpUrl {
        remoteSyncError = nil
      }
    } else {
      remoteState = nil
      verifiedRemotePid = 0
      verifiedRemotePidStart = nil
      remoteSyncError = nil
    }
  }

  /// Off-main-thread remote-state loader that performs `fetchProcessStartTime(pid:)` (`ps`) on `remoteStateQueue`
  /// so the main RunLoop is never blocked by subprocess execution.
  private func reloadRemoteStateAsync(completion: ((Bool) -> Void)? = nil) {
    if isReloadingRemoteState { return }
    isReloadingRemoteState = true
    let stateURL = dataDirURL().appendingPathComponent("remote-state.json")
    let prevVerifiedPid = verifiedRemotePid
    let prevVerifiedStart = verifiedRemotePidStart

    remoteStateQueue.async { [weak self] in
      guard let self = self else { return }
      var nextState: RemoteState? = nil
      var nextVerifiedPid: pid_t = 0
      var nextVerifiedStart: String? = nil

      autoreleasepool {
        guard let data = try? Data(contentsOf: stateURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pidNum = obj["pid"] as? Int,
              pidNum > 1,
              let mcpUrl = obj["mcp_url"] as? String,
              !mcpUrl.isEmpty else {
          return
        }
        let pid = pid_t(pidNum)
        guard kill(pid, 0) == 0 || errno == EPERM else { return }
        let expectedStart = Self.normalizeProcessStartTime(obj["pid_start_time"] as? String)
        if let expected = expectedStart {
          if prevVerifiedPid != pid || prevVerifiedStart != expected {
            guard let actual = self.fetchProcessStartTime(pid: pid), actual == expected else {
              return
            }
          }
          nextVerifiedPid = pid
          nextVerifiedStart = expected
        }
        let mode = (obj["mode"] as? String) ?? "quick"
        let port = (obj["port"] as? Int) ?? 18765
        let publicProbeOk = (obj["public_probe_ok"] as? Bool) ?? true
        nextState = RemoteState(pid: pid, mode: mode, mcpUrl: mcpUrl, port: port, publicProbeOk: publicProbeOk)
      }

      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.isReloadingRemoteState = false
        let prevUrl = self.remoteState?.mcpUrl
        let prevMode = self.remoteState?.mode
        let prevPid = self.remoteState?.pid
        self.remoteState = nextState
        self.verifiedRemotePid = nextVerifiedPid
        self.verifiedRemotePidStart = nextVerifiedStart
        if let st = nextState {
          self.remoteLastError = nil
          if prevUrl != nil && prevUrl != st.mcpUrl {
            self.remoteSyncError = nil
          }
        } else {
          self.remoteSyncError = nil
        }
        let changed = (prevUrl != nextState?.mcpUrl) || (prevMode != nextState?.mode) || (prevPid != nextState?.pid)
        completion?(changed)
      }
    }
  }

  private func reloadRemoteState() {
    reloadRemoteStateFast()
    reloadRemoteStateAsync { [weak self] changed in
      if changed { self?.refreshUI() }
    }
  }

  // MARK: - Refresh Menu & Preferences Panel

  private func refreshUI() {
    grantAxItem.isHidden = axTrusted
    if let actionTitle = geminiAppState.actionTitle {
      openGeminiItem.title = actionTitle
      openGeminiItem.isHidden = false
    } else {
      openGeminiItem.isHidden = true
    }
    let preregSnap = preregisterStore.snapshot()
    autoPrefillEnabled = preregSnap.enabled
    let activeCount = preregSnap.mcps.filter(\.enabled).count

    if axTrusted {
      prefillItem.isEnabled = true
      approveItem.isEnabled = true
      prefillItem.state = preregSnap.enabled ? .on : .off
      approveItem.state = autoApproveEnabled ? .on : .off
      prefillItem.title = activeCount > 0 ? L10n.f("menu.prereg_count", activeCount) : L10n.t("menu.prereg")
    } else {
      prefillItem.isEnabled = false
      approveItem.isEnabled = false
      prefillItem.state = .off
      approveItem.state = .off
      prefillItem.title = L10n.t("menu.prereg")
      grantAxItem.title = axWatchDeadline != nil
        ? L10n.t("menu.grant_ax_waiting")
        : L10n.t("menu.grant_ax")
    }

    if remoteBusy {
      remoteMenuItem.title = remoteBusyLabel.isEmpty ? L10n.t("menu.remote_busy") : remoteBusyLabel
      remoteToggleItem.state = .mixed
      remoteToggleItem.isEnabled = false
      remoteToggleItem.title = remoteBusyLabel.isEmpty ? L10n.t("common.processing") : remoteBusyLabel
      remoteCopyItem.isEnabled = false
      remoteRotateItem.isEnabled = false
      remoteSyncItem.isEnabled = false
    } else if let st = remoteState {
      let modeText = st.mode == "fixed" ? L10n.t("remote.mode.fixed") : (st.mode == "no-tunnel" ? L10n.t("remote.mode.local_http") : L10n.t("remote.mode.quick"))
      remoteMenuItem.title = L10n.t("menu.remote_running")
      remoteToggleItem.state = .on
      remoteToggleItem.isEnabled = true
      if let err = remoteSyncError ?? remoteLastError {
        remoteToggleItem.title = L10n.f("menu.remote_stop_err", modeText, err)
      } else {
        remoteToggleItem.title = L10n.f("menu.remote_stop_mode", modeText)
      }
      remoteCopyItem.isEnabled = true
      remoteRotateItem.isEnabled = true
      let isHttpsRemote = st.mcpUrl.lowercased().hasPrefix("https://")
      remoteSyncItem.isEnabled = isHttpsRemote && axTrusted
    } else {
      let modeHint = hasSavedFixedRemoteConfig() ? L10n.t("remote.mode.fixed") : L10n.t("remote.mode.quick")
      remoteMenuItem.title = L10n.t("menu.remote")
      remoteToggleItem.state = .off
      remoteToggleItem.isEnabled = true
      if let err = remoteLastError {
        remoteToggleItem.title = L10n.f("menu.remote_start_err", modeHint, err)
      } else {
        remoteToggleItem.title = L10n.f("menu.remote_start_mode", modeHint)
      }
      remoteCopyItem.isEnabled = false
      remoteRotateItem.isEnabled = false
      remoteSyncItem.isEnabled = false
    }

    if let upd = UpdateChecker.shared.availableUpdate {
      checkUpdateItem.title = L10n.f("update.menu_available", upd.version)
    } else {
      checkUpdateItem.title = L10n.t("update.menu_check")
    }

    let isActive = (axTrusted && (autoPrefillEnabled || autoApproveEnabled)) || (remoteState != nil)
    headerItem.title = "Gemini Shell Bridge"
    statusItem.button?.toolTip = "Gemini Shell Bridge"
    if let btn = statusItem.button {
      btn.image = makeMenuBarTemplateIcon(active: isActive)
    }

    preferencesPanel?.refreshAll(refreshAsync: false)
  }

  // MARK: - Remote CLI & Sync Execution

  private func runRemoteCli(
    args: [String],
    busyLabel: String,
    autoSyncAfterSuccess: Bool = false,
    stopFirst: Bool = false
  ) {
    guard !remoteBusy else { return }
    guard resolveCliExecutable() != nil else {
      remoteLastError = L10n.t("menu.err.no_cli")
      fputs("[\(ts())] [menu] remote CLI failed: CLI executable not found\n", stderr)
      refreshUI()
      return
    }
    remoteBusy = true
    remoteBusyLabel = busyLabel
    remoteLastError = nil
    remoteSyncError = nil
    refreshUI()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      if stopFirst {
        _ = self.runCliCapture(args: ["remote", "stop"], timeoutSeconds: 20.0)
      }
      let (exitCode, outputText) = self.runCliCapture(args: args, timeoutSeconds: 65.0)
      DispatchQueue.main.async {
        self.reloadRemoteState()
        if exitCode != 0 {
          self.remoteBusy = false
          self.remoteBusyLabel = ""
          let firstErr = outputText
            .split(separator: "\n")
            .last
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "rc=\(exitCode)"
          self.remoteLastError = String(firstErr.prefix(48))
          fputs("[\(ts())] [menu] remote \(args.joined(separator: " ")) failed rc=\(exitCode): \(firstErr)\n", stderr)
          self.refreshUI()
          return
        }
        self.remoteLastError = nil
        fputs("[\(ts())] [menu] remote \(args.joined(separator: " ")) ok\n", stderr)

        if autoSyncAfterSuccess,
           let st = self.remoteState,
           st.mode == "fixed",
           !st.publicProbeOk {
          let hostDisplay = URL(string: st.mcpUrl)?.host ?? st.mcpUrl
          self.remoteSyncError = L10n.f("remote.err.fixed_unreachable", hostDisplay, String(st.port))
          self.remoteSyncErrorIsGeminiState = false
          fputs("[\(ts())] [menu] skipped auto-sync: fixed domain public probe failed (\(hostDisplay) -> 127.0.0.1:\(st.port))\n", stderr)
          self.remoteBusy = false
          self.remoteBusyLabel = ""
          self.refreshUI()
          return
        }

        if autoSyncAfterSuccess,
           let st = self.remoteState,
           st.mcpUrl.lowercased().hasPrefix("https://"),
           self.axTrusted,
           !findGeminiPIDs().isEmpty {
          self.remoteBusyLabel = L10n.t("remote.busy.syncing")
          self.refreshUI()
          self.runInProcessRemoteSync(mcpUrl: st.mcpUrl)
        } else {
          if autoSyncAfterSuccess, let st = self.remoteState, st.mcpUrl.lowercased().hasPrefix("https://") {
            let reason = !self.axTrusted ? "ax_untrusted" : "gemini_not_running"
            fputs("[\(ts())] [menu] skipped auto-sync after remote start (\(reason))\n", stderr)
          }
          self.remoteBusy = false
          self.remoteBusyLabel = ""
          self.refreshUI()
        }
      }
    }
  }

  private func runInProcessRemoteSync(mcpUrl: String) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = autoreleasepool {
        RemoteMcpSyncer.sync(
        targetUrl: mcpUrl,
        serverName: "Gemini Shell Bridge Remote",
        timeoutSeconds: 55.0
        )
      }
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.remoteBusy = false
        self.remoteBusyLabel = ""
        self.geminiAppState = AXSupport.checkGeminiAppState()
        self.reloadRemoteState()
        if result.ok {
          self.remoteSyncError = nil
          self.remoteSyncErrorIsGeminiState = false
          self.preferencesPanel?.showBanner(PanelBannerMessage(level: .success, text: L10n.t("remote.sync_ok"), autoDismissSeconds: 4.0))
          fputs("[\(ts())] [menu] remote auto-sync \(result.status): \(result.message)\n", stderr)
        } else {
          self.remoteSyncError = L10n.f("remote.sync_failed", result.message)
          self.remoteSyncErrorIsGeminiState = !self.geminiAppState.isReady
          fputs("[\(ts())] [menu] remote auto-sync failed: \(result.message)\n", stderr)
        }
        self.refreshUI()
      }
    }
  }

  // MARK: - Actions

  @objc private func openPreferencesPanel() {
    showPreferencesPanel()
  }

  @objc private func requestAccessibilityPermission() {
    fputs("[\(ts())] [menu] launching Accessibility drag-card prompt\n", stderr)
    axWatchDeadline = Date().addingTimeInterval(120)
    refreshUI()
    DispatchQueue.global(qos: .userInitiated).async {
      let proc = Process()
      proc.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
      proc.arguments = ["ax-prompt"]
      try? proc.run()
    }
  }

  private func requestFullDiskAccessPermission() {
    fputs("[\(ts())] [menu] launching Full Disk Access drag-card prompt\n", stderr)
    fdaWatchDeadline = Date().addingTimeInterval(180)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let proc = Process()
      proc.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
      proc.arguments = ["fda-prompt"]
      proc.terminationHandler = { _ in
        DispatchQueue.main.async { [weak self] in
          self?.preferencesPanel?.refreshAll(refreshAsync: true)
        }
      }
      try? proc.run()
    }
  }

  private static func currentProcessHasFullDiskAccess() -> Bool {
    let probes = [
      NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
      "/Library/Application Support/com.apple.TCC/TCC.db",
    ]
    for path in probes {
      let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
      if fd >= 0 {
        var byte: UInt8 = 0
        let n = Darwin.read(fd, &byte, 1)
        Darwin.close(fd)
        if n >= 0 { return true }
      }
    }
    return false
  }

  private func tryBeginFdaHelperKickstart(cooldownSeconds: TimeInterval = 12.0) -> Bool {
    fdaKickstartLock.lock()
    defer { fdaKickstartLock.unlock() }
    let now = Date()
    if isKickstartingHelper || now.timeIntervalSince(lastFdaHelperKickstartAt) < cooldownSeconds {
      return false
    }
    isKickstartingHelper = true
    lastFdaHelperKickstartAt = now
    return true
  }

  private func endFdaHelperKickstart() {
    fdaKickstartLock.lock()
    isKickstartingHelper = false
    fdaKickstartLock.unlock()
  }

  private func kickstartHelperLaunchAgent(timeoutSeconds: TimeInterval = 5.0) -> Bool {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    proc.arguments = ["kickstart", "-k", "gui/\(getuid())/com.gemini-shell-bridge.helper"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    let doneSem = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in doneSem.signal() }
    do {
      try proc.run()
      if doneSem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        if proc.isRunning {
          proc.terminate()
          if doneSem.wait(timeout: .now() + 1.5) == .timedOut && proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            _ = doneSem.wait(timeout: .now() + 0.5)
          }
        }
        fputs("[\(ts())] [fda] launchctl kickstart helper timed out after \(Int(timeoutSeconds))s\n", stderr)
        return false
      }
      return proc.terminationStatus == 0
    } catch {
      return false
    }
  }

  private func rotateApproverLogIfNeeded(maxBytes: Int64 = 5 * 1024 * 1024, backupCount: Int = 3, isStartup: Bool = false) {
    let logPath = logDirURL().appendingPathComponent("approver.log").path
    var errStat = Darwin.stat()
    var fileStat = Darwin.stat()
    guard Darwin.fstat(STDERR_FILENO, &errStat) == 0,
          Darwin.lstat(logPath, &fileStat) == 0,
          errStat.st_dev == fileStat.st_dev,
          errStat.st_ino == fileStat.st_ino,
          Int64(errStat.st_size) >= maxBytes else {
      return
    }
    let fm = FileManager.default
    for i in stride(from: backupCount - 1, through: 1, by: -1) {
      let src = "\(logPath).\(i)"
      let dst = "\(logPath).\(i + 1)"
      if fm.fileExists(atPath: src) {
        _ = Darwin.rename(src, dst)
      }
    }
    let firstBackup = "\(logPath).1"
    guard Darwin.rename(logPath, firstBackup) == 0 else { return }
    let newFd = Darwin.open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard newFd >= 0 else { return }
    var outStat = Darwin.stat()
    let stdoutSameFile = (Darwin.fstat(STDOUT_FILENO, &outStat) == 0)
      && outStat.st_dev == errStat.st_dev
      && outStat.st_ino == errStat.st_ino
    _ = Darwin.dup2(newFd, STDERR_FILENO)
    if stdoutSameFile {
      _ = Darwin.dup2(newFd, STDOUT_FILENO)
    }
    Darwin.close(newFd)
    if isStartup {
      setbuf(stderr, nil)
    }
    fputs("[\(ts())] [log] rotated approver.log (prev_size=\(errStat.st_size) bytes)\n", stderr)
  }

  @objc private func togglePrefill() {
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    let next = !preregisterStore.isEnabled
    preregisterStore.setEnabled(next)
    autoPrefillEnabled = next
    engine?.refreshPrefillState()
    fputs("[\(ts())] [menu] preregister.enabled=\(next)\n", stderr)
    refreshUI()
    if next {
      engine?.scanAllNow()
    }
  }

  @objc private func toggleApprove() {
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    setAutoApproveEnabled(!autoApproveEnabled)
  }

  private func setAutoApproveEnabled(_ enabled: Bool) {
    autoApproveEnabled = enabled
    engine?.autoApproveEnabled = enabled
    UserDefaults.standard.set(enabled, forKey: "GSBAutoApproveEnabled")
    fputs("[\(ts())] [menu] autoApprove=\(enabled)\n", stderr)
    refreshUI()
    if enabled {
      engine?.scanAllNow()
    }
  }

  private func setModelGuardEnabled(_ enabled: Bool) {
    modelGuardEnabled = enabled
    engine?.modelGuardEnabled = enabled
    UserDefaults.standard.set(enabled, forKey: "GSBModelGuardEnabled")
    fputs("[\(ts())] [menu] modelGuard=\(enabled)\n", stderr)
    refreshUI()
    if enabled {
      engine?.scanAllNow()
    }
  }

  @objc private func toggleRemoteMcp() {
    reloadRemoteState()
    if remoteState != nil {
      runRemoteCli(args: ["remote", "stop"], busyLabel: L10n.t("remote.busy.stopping"))
    } else if hasSavedFixedRemoteConfig() {
      runRemoteCli(
        args: ["remote", "--fixed", "--no-sync"],
        busyLabel: L10n.t("remote.busy.starting_fixed"),
        autoSyncAfterSuccess: true
      )
    } else {
      runRemoteCli(
        args: ["remote", "--no-sync"],
        busyLabel: L10n.t("remote.busy.starting_quick"),
        autoSyncAfterSuccess: true
      )
    }
  }

  @objc private func copyRemoteUrl() {
    reloadRemoteState()
    guard let url = remoteState?.mcpUrl else {
      refreshUI()
      return
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(url, forType: .string)
    fputs("[\(ts())] [menu] copied remote MCP URL to clipboard\n", stderr)
  }

  @objc private func rotateRemoteUrl() {
    runRemoteCli(
      args: ["remote", "rotate", "--no-sync"],
      busyLabel: L10n.t("remote.busy.rotating"),
      autoSyncAfterSuccess: true
    )
  }

  @objc private func launchGeminiFromMenu() {
    launchGeminiFromPanel()
  }

  @objc private func syncRemoteToGemini() {
    guard !remoteBusy else { return }
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    geminiAppState = AXSupport.checkGeminiAppState()
    guard geminiAppState.isReady else {
      remoteSyncError = geminiAppState.blockingMessage ?? L10n.t("ax.block.not_running")
      remoteSyncErrorIsGeminiState = true
      refreshUI()
      return
    }
    reloadRemoteState()
    guard let st = remoteState, st.mcpUrl.lowercased().hasPrefix("https://") else {
      refreshUI()
      return
    }
    remoteBusy = true
    remoteBusyLabel = L10n.t("remote.busy.syncing")
    remoteSyncError = nil
    remoteSyncErrorIsGeminiState = false
    refreshUI()
    runInProcessRemoteSync(mcpUrl: st.mcpUrl)
  }

  private func openLogFile(named filename: String) {
    let dir = logDirURL()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fileURL = dir.appendingPathComponent(filename)
    if !FileManager.default.fileExists(atPath: fileURL.path) {
      FileManager.default.createFile(atPath: fileURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
    }
    NSWorkspace.shared.open(fileURL)
  }

  @objc private func openRemoteLog() {
    openLogFile(named: "remote.log")
  }

  @objc private func handleCheckUpdateFromMenu() {
    if UpdateChecker.shared.availableUpdate != nil {
      UpdateChecker.shared.openReleasePage()
      return
    }
    showPreferencesPanel(tab: .general)
    preferencesPanel?.showBanner(PanelBannerMessage(level: .info, text: L10n.t("update.checking")))
    UpdateChecker.shared.checkNow(force: true) { [weak self] result in
      guard let self = self else { return }
      switch result {
      case .updateAvailable:
        self.preferencesPanel?.clearTransientBanner()
      case .upToDate(let v):
        self.preferencesPanel?.showBanner(
          PanelBannerMessage(level: .success, text: L10n.f("update.up_to_date", v), autoDismissSeconds: 3.5)
        )
      case .failed(let msg):
        self.preferencesPanel?.showBanner(
          PanelBannerMessage(level: .error, text: L10n.f("update.check_failed", msg), autoDismissSeconds: 5.0)
        )
      }
      self.refreshUI()
    }
  }

  @objc private func openLog() {
    openLogFile(named: "approver.log")
  }

  private func runLaunchctlSync(_ args: [String], timeoutSeconds: TimeInterval = 4.0) -> Int32 {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    proc.arguments = args
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    let sem = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in sem.signal() }
    do {
      try proc.run()
      if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        if proc.isRunning { proc.terminate() }
        return -2
      }
      return proc.terminationStatus
    } catch {
      return -1
    }
  }

  private func cancelGeminiLaunchSelfCheckRetries() {
    for item in geminiLaunchRetryWorkItems {
      item.cancel()
    }
    geminiLaunchRetryWorkItems.removeAll()
  }

  private func scheduleGeminiLaunchSelfCheckRetries() {
    cancelGeminiLaunchSelfCheckRetries()
    let delays: [TimeInterval] = [2.0, 6.0, 15.0]
    for delay in delays {
      let item = DispatchWorkItem { [weak self] in
        guard let self = self else { return }
        if self.lastKnownConnectorReady || findGeminiPIDs().isEmpty {
          self.cancelGeminiLaunchSelfCheckRetries()
          return
        }
        self.ensureHelperRunningAndCurrent()
      }
      geminiLaunchRetryWorkItems.append(item)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
  }

  private func setLastKnownConnectorReadyOnMain(_ ready: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.lastKnownConnectorReady = ready
      if ready {
        self.cancelGeminiLaunchSelfCheckRetries()
      }
    }
  }

  /// Startup & lifecycle self-check:
  /// Ensures LaunchAgents are installed (including on fresh DMG drag-to-Applications launches),
  /// the background helper is running and matches the current bundle, and Gemini's local MCP
  /// connector (including tool schema ops_sha256) is registered and up to date.
  private func ensureHelperRunningAndCurrent() {
    selfCheckLock.lock()
    if selfCheckInFlight {
      selfCheckPending = true
      selfCheckLock.unlock()
      return
    }
    selfCheckInFlight = true
    selfCheckPending = false
    selfCheckLock.unlock()

    selfCheckQueue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.selfCheckLock.lock()
        let shouldRetry = self.selfCheckPending
        self.selfCheckInFlight = false
        self.selfCheckPending = false
        self.selfCheckLock.unlock()
        if shouldRetry {
          self.ensureHelperRunningAndCurrent()
        }
      }

      let helperPlistPath = NSHomeDirectory() + "/Library/LaunchAgents/com.gemini-shell-bridge.helper.plist"
      let fm = FileManager.default
      let helperPlistExists = fm.fileExists(atPath: helperPlistPath)

      let currentExec = Bundle.main.executablePath ?? ""
      let currentVersion = self.appVersionString
      let currentRuntimeSha = (Bundle.main.object(forInfoDictionaryKey: "GSBRuntimeSHA256") as? String) ?? ""

      var plistExec = ""
      if helperPlistExists,
         let dict = NSDictionary(contentsOfFile: helperPlistPath) as? [String: Any],
         let progArgs = dict["ProgramArguments"] as? [String],
         let first = progArgs.first {
        plistExec = first
      }

      let stampURL = self.dataDirURL().appendingPathComponent("helper-runtime.json")
      var prevVersion: String? = nil
      var prevRuntimeSha: String? = nil
      var prevExec: String? = nil
      if let data = try? Data(contentsOf: stampURL),
         let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        prevVersion = obj["version"] as? String
        prevRuntimeSha = obj["runtime_sha"] as? String
        prevExec = obj["exec_path"] as? String
      }

      func saveStamp() {
        let payload: [String: Any] = [
          "version": currentVersion,
          "runtime_sha": currentRuntimeSha,
          "exec_path": currentExec,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        let dir = stampURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = dir.appendingPathComponent(".helper-runtime.\(getpid()).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        var ok = false
        defer {
          Darwin.close(fd)
          if !ok { try? fm.removeItem(at: tmpURL) }
        }
        let wrote: Bool = data.withUnsafeBytes { buf in
          guard let base = buf.baseAddress else { return false }
          var off = 0
          while off < data.count {
            let n = Darwin.write(fd, base.advanced(by: off), data.count - off)
            if n <= 0 { return false }
            off += n
          }
          return true
        }
        if wrote, Darwin.rename(tmpURL.path, stampURL.path) == 0 { ok = true }
      }

      let (rc, out) = self.runCliCapture(args: ["status", "--json"], timeoutSeconds: 8.0)
      let status = (rc == 0) ? self.parseGeneralStatusJson(out) : nil
      let helperRunning = status?.helperRunning ?? false
      let geminiStoreExists = status?.geminiStoreExists ?? false
      let connectorReady = status?.connectorReady ?? false
      self.setLastKnownConnectorReadyOnMain(connectorReady)

      let plistMatchesCurrent = helperPlistExists && !currentExec.isEmpty && plistExec == currentExec
      let stampChanged = (prevVersion != nil && prevVersion != currentVersion)
        || (prevRuntimeSha != nil && !currentRuntimeSha.isEmpty && prevRuntimeSha != currentRuntimeSha)
        || (prevExec != nil && !currentExec.isEmpty && prevExec != currentExec)
      let mcpNeedsSync = geminiStoreExists && !connectorReady

      if !helperPlistExists || !plistMatchesCurrent || mcpNeedsSync || stampChanged {
        var reasons: [String] = []
        if !helperPlistExists { reasons.append("fresh_install") }
        else if !plistMatchesCurrent { reasons.append("plist_path_changed") }
        if stampChanged { reasons.append("app_upgraded") }
        if !helperRunning { reasons.append("helper_stopped") }
        if mcpNeedsSync { reasons.append("mcp_unregistered_or_stale") }
        fputs("[\(ts())] [startup] self-check syncing via gsb install --skip-fda --keep-approver (\(reasons.joined(separator: ",")))\n", stderr)
        let (installRc, installOut) = self.runCliCapture(args: ["install", "--skip-fda", "--keep-approver"], timeoutSeconds: 30.0)
        if installRc == 0 {
          saveStamp()
          let (rc2, out2) = self.runCliCapture(args: ["status", "--json"], timeoutSeconds: 8.0)
          let afterStatus = (rc2 == 0) ? self.parseGeneralStatusJson(out2) : nil
          let nowReady = afterStatus?.connectorReady ?? false
          self.setLastKnownConnectorReadyOnMain(nowReady)
          let geminiActive = !findGeminiPIDs().isEmpty
          let versionBumped = (prevVersion != nil && prevVersion != currentVersion)
          let shouldPromptRestart = geminiActive && ((mcpNeedsSync && nowReady) || (versionBumped && geminiStoreExists))
          DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if shouldPromptRestart {
              self.mcpNeedsGeminiRestart = true
            }
            self.refreshUI()
            self.preferencesPanel?.refreshAll(refreshAsync: true)
          }
        } else {
          let tail = installOut.split(separator: "\n").last.map(String.init) ?? "rc=\(installRc)"
          fputs("[\(ts())] [startup] self-check install failed rc=\(installRc): \(tail)\n", stderr)
          DispatchQueue.main.async { [weak self] in
            self?.preferencesPanel?.refreshAll(refreshAsync: true)
          }
        }
        self.autoSyncShellSkillIfNeeded(trigger: "startup")
        return
      }

      if !helperRunning {
        fputs("[\(ts())] [startup] helper not running; bootstrapping com.gemini-shell-bridge.helper\n", stderr)
        var okRc = self.runLaunchctlSync(["bootstrap", "gui/\(getuid())", helperPlistPath])
        if okRc != 0 {
          okRc = self.runLaunchctlSync(["kickstart", "-k", "gui/\(getuid())/com.gemini-shell-bridge.helper"])
        }
        if okRc == 0 {
          saveStamp()
        }
        DispatchQueue.main.async { [weak self] in
          self?.preferencesPanel?.refreshAll(refreshAsync: true)
        }
        self.autoSyncShellSkillIfNeeded(trigger: "startup")
        return
      }
      saveStamp()
      self.autoSyncShellSkillIfNeeded(trigger: "startup")
    }
  }

  /// Auto-relay terminal Skill (`gsb/SKILL.md`) to Gemini Mac App on startup,
  /// Gemini launch, or when opening the Preferences panel if missing or outdated, and silently
  /// refresh `gsb-agent/SKILL.md` if the user has already installed it in Gemini Mac App.
  private func autoSyncShellSkillIfNeeded(trigger: String) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self = self else { return }
      let shellState = GeminiSkillSyncer.readLocalState(skillName: GeminiSkillSyncer.defaultSkillName)
      let agentState = GeminiSkillSyncer.readLocalState(skillName: "gsb-agent")
      let needsShell = !(shellState.installed && shellState.upToDate)
      let needsAgent = agentState.installed && !agentState.upToDate
      if !needsShell && !needsAgent {
        return
      }
      let shellSpec = needsShell ? GeminiSkillSyncer.loadBundledSkillSpec(skillName: GeminiSkillSyncer.defaultSkillName) : nil
      let agentSpec = needsAgent ? GeminiSkillSyncer.loadBundledSkillSpec(skillName: "gsb-agent") : nil
      var runShell = needsShell && shellSpec != nil
      var runAgent = needsAgent && agentSpec != nil
      if !runShell && !runAgent {
        return
      }
      guard AXIsProcessTrusted() else { return }
      guard AXSupport.checkGeminiAppState().isReady else { return }

      if trigger != "panel_open" {
        let geminiPids = Set(findGeminiPIDs())
        let geminiFront = AXSupport.runOnMainSync { () -> Bool in
          guard let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
          return geminiPids.contains(frontPid)
        }
        if geminiFront && SafeTurnDispatcher.secondsSinceLastUserInput() < 3.0 {
          fputs("[\(ts())] [skill-auto-sync] deferred trigger=\(trigger) (user typing in Gemini)\n", stderr)
          return
        }
      }

      let cooldown: TimeInterval = (trigger == "panel_open") ? 15.0 : 120.0
      let now = Date()
      self.skillAutoSyncLock.lock()
      if self.skillAutoSyncInFlight {
        self.skillAutoSyncLock.unlock()
        return
      }
      if runShell,
         let sha = shellSpec?.sha256,
         let lastFail = self.lastSkillAutoSyncFailures[GeminiSkillSyncer.defaultSkillName],
         lastFail.sha == sha,
         now.timeIntervalSince(lastFail.at) < cooldown {
        runShell = false
      }
      if runAgent,
         let sha = agentSpec?.sha256,
         let lastFail = self.lastSkillAutoSyncFailures["gsb-agent"],
         lastFail.sha == sha,
         now.timeIntervalSince(lastFail.at) < cooldown {
        runAgent = false
      }
      if !runShell && !runAgent {
        self.skillAutoSyncLock.unlock()
        return
      }
      self.skillAutoSyncInFlight = true
      self.skillAutoSyncLock.unlock()

      fputs("[\(ts())] [skill-auto-sync] starting trigger=\(trigger) shell=\(runShell) agent=\(runAgent)\n", stderr)
      if runShell {
        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          self.preferencesPanel?.showBanner(PanelBannerMessage(level: .info, text: L10n.t("general.skill_installing")))
          self.preferencesPanel?.refreshAll(refreshAsync: false)
        }
      }

      var shellResult: GeminiSkillSyncResult? = nil
      var agentResult: GeminiSkillSyncResult? = nil
      if runShell {
        let r = GeminiSkillSyncer.syncToGeminiApp(skillName: GeminiSkillSyncer.defaultSkillName, timeoutSeconds: 40.0)
        shellResult = r
        fputs("[\(ts())] [skill-auto-sync] trigger=\(trigger) skill=gsb ok=\(r.ok) status=\(r.status): \(r.message)\n", stderr)
      }
      if runAgent {
        let r = GeminiSkillSyncer.syncToGeminiApp(skillName: "gsb-agent", timeoutSeconds: 40.0)
        agentResult = r
        fputs("[\(ts())] [skill-auto-sync] trigger=\(trigger) skill=gsb-agent ok=\(r.ok) status=\(r.status): \(r.message)\n", stderr)
      }

      self.skillAutoSyncLock.lock()
      self.skillAutoSyncInFlight = false
      if let sr = shellResult {
        if sr.ok {
          self.lastSkillAutoSyncFailures.removeValue(forKey: GeminiSkillSyncer.defaultSkillName)
        } else if let sha = shellSpec?.sha256 {
          self.lastSkillAutoSyncFailures[GeminiSkillSyncer.defaultSkillName] = (sha, Date())
        }
      }
      if let ar = agentResult {
        if ar.ok {
          self.lastSkillAutoSyncFailures.removeValue(forKey: "gsb-agent")
        } else if let sha = agentSpec?.sha256 {
          self.lastSkillAutoSyncFailures["gsb-agent"] = (sha, Date())
        }
      }
      self.skillAutoSyncLock.unlock()

      if shellResult != nil || agentResult != nil {
        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          if let sr = shellResult {
            if sr.ok {
              let text = sr.message.isEmpty ? L10n.t("general.skill_installed_ok") : sr.message
              self.preferencesPanel?.showBanner(PanelBannerMessage(level: .success, text: text, autoDismissSeconds: 4.0))
            } else {
              self.preferencesPanel?.showBanner(PanelBannerMessage(level: .error, text: sr.message))
            }
          }
          self.refreshUI()
          self.preferencesPanel?.refreshAll(refreshAsync: true)
        }
      }
    }
  }

  @objc private func stopAssistant() {
    fputs("[\(ts())] [menu] stopping all Gemini Shell Bridge services (remote + helper + approver)\n", stderr)
    refreshTimer?.invalidate()
    refreshTimer = nil
    engine?.stop()
    TakeoverOverlayController.shared.stop()
    sleepController?.releaseNow()

    let hasRemote = (remoteState != nil)
      || FileManager.default.fileExists(atPath: dataDirURL().appendingPathComponent("remote-state.json").path)
    let uid = getuid()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      if hasRemote {
        fputs("[\(ts())] [menu] stopping remote daemon...\n", stderr)
        _ = self.runCliCapture(args: ["remote", "stop"], timeoutSeconds: 8.0)
      }
      fputs("[\(ts())] [menu] booting out com.gemini-shell-bridge.helper...\n", stderr)
      _ = self.runLaunchctlSync(["bootout", "gui/\(uid)/com.gemini-shell-bridge.helper"], timeoutSeconds: 4.0)
      fputs("[\(ts())] [menu] booting out com.gemini-shell-bridge.approver...\n", stderr)
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
      proc.arguments = ["bootout", "gui/\(uid)/com.gemini-shell-bridge.approver"]
      proc.standardOutput = FileHandle.nullDevice
      proc.standardError = FileHandle.nullDevice
      try? proc.run()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        NSApp.terminate(nil)
      }
    }
  }

  // MARK: - PreferencesPanelBridge

  var preventSleepEnabled: Bool {
    sleepController?.isEnabled ?? true
  }

  var isSleepAssertionActive: Bool {
    sleepController?.isAssertionActive ?? false
  }

  var takeoverOverlayEnabled: Bool {
    TakeoverOverlayController.shared.isEnabled
  }

  var appVersionString: String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
  }

  var dataDirPath: String {
    dataDirURL().path
  }

  var availableUpdate: AvailableUpdateInfo? {
    UpdateChecker.shared.availableUpdate
  }

  func checkForUpdatesFromPanel(completion: @escaping (UpdateCheckResult) -> Void) {
    UpdateChecker.shared.checkNow(force: true) { [weak self] result in
      self?.refreshUI()
      completion(result)
    }
  }

  func openUpdateReleasePageFromPanel() {
    UpdateChecker.shared.openReleasePage()
  }

  func dismissAvailableUpdateFromPanel() {
    UpdateChecker.shared.dismissCurrentUpdate()
    refreshUI()
  }

  func remoteSnapshot() -> PreferencesRemoteSnapshot {
    PreferencesRemoteSnapshot(
      busy: remoteBusy,
      busyLabel: remoteBusyLabel,
      errorText: remoteSyncError ?? remoteLastError,
      isGeminiStateError: remoteSyncError != nil && remoteSyncErrorIsGeminiState,
      mode: remoteState?.mode,
      mcpUrl: remoteState?.mcpUrl
    )
  }

  func clearRemoteErrorFromPanel() {
    remoteSyncError = nil
    remoteSyncErrorIsGeminiState = false
    remoteLastError = nil
    refreshUI()
  }

  func launchGeminiFromPanel() {
    AXSupport.launchOrOpenGeminiApp { [weak self] ok in
      guard let self = self else { return }
      if !ok {
        self.preferencesPanel?.showBanner(PanelBannerMessage(level: .error, text: L10n.t("banner.open_gemini_failed")))
      }
      self.syncGeminiAppStateAndRefresh()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
        self?.syncGeminiAppStateAndRefresh()
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
        self?.syncGeminiAppStateAndRefresh()
      }
    }
  }

  func restartGeminiFromPanel() {
    guard !isRestartingGemini else { return }
    isRestartingGemini = true
    preferencesPanel?.showBanner(PanelBannerMessage(level: .info, text: L10n.t("general.restarting_gemini")))
    refreshUI()
    let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS")
    for app in runningApps {
      app.terminate()
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let deadline = Date().addingTimeInterval(6.0)
      while Date() < deadline {
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS").isEmpty {
          break
        }
        Thread.sleep(forTimeInterval: 0.15)
      }
      let remaining = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS")
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.isRestartingGemini = false
        if !remaining.isEmpty {
          // Never force-terminate Gemini: it may be showing an unsaved-work prompt or finishing shutdown.
          // Bring Gemini to the front and keep restart pending so the user stays in control.
          remaining.first?.activate()
          self.mcpNeedsGeminiRestart = true
          self.preferencesPanel?.showBanner(
            PanelBannerMessage(level: .warning, text: L10n.t("general.restart_gemini_blocked"), autoDismissSeconds: 8.0)
          )
          fputs("[\(ts())] [menu] graceful Gemini quit timed out; left restart pending to preserve unsaved work\n", stderr)
          self.refreshUI()
          return
        }
        self.mcpNeedsGeminiRestart = false
        self.preferencesPanel?.clearTransientBanner()
        self.launchGeminiFromPanel()
      }
    }
  }

  private func parseGeneralStatusJson(_ output: String) -> PreferencesGeneralAsyncStatus {
    var helperRunning = false
    var fda: Bool? = nil
    var geminiStoreExists = false
    var connectorReady = false
    var cliInstalled = false
    var cliPath = NSHomeDirectory() + "/.local/bin/gsb"
    if let data = output.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      helperRunning = (obj["helper_running"] as? Bool) ?? false
      if let f = obj["full_disk_access"] as? Bool {
        fda = f
      }
      geminiStoreExists = (obj["gemini_store_exists"] as? Bool) ?? false
      connectorReady = (obj["connector_ready"] as? Bool) ?? false
      if let cliObj = obj["cli_link"] as? [String: Any] {
        cliInstalled = (cliObj["installed"] as? Bool) ?? false
        if let p = cliObj["path"] as? String, !p.isEmpty {
          cliPath = p
        }
      }
    }
    let skillState = GeminiSkillSyncer.readLocalState()
    return PreferencesGeneralAsyncStatus(
      helperRunning: helperRunning,
      fullDiskAccess: fda,
      geminiStoreExists: geminiStoreExists,
      connectorReady: connectorReady,
      cliInstalled: cliInstalled,
      cliPath: cliPath,
      shellSkillInstalled: skillState.installed,
      shellSkillUpToDate: skillState.upToDate
    )
  }

  func fetchGeneralAsyncStatus(completion: @escaping (PreferencesGeneralAsyncStatus) -> Void) {
    let now = Date()
    let watchingFda: Bool
    if let deadline = fdaWatchDeadline {
      if now <= deadline {
        watchingFda = true
      } else {
        fdaWatchDeadline = nil
        watchingFda = false
      }
    } else {
      watchingFda = false
    }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self = self else { return }
      let (code, output) = self.runCliCapture(args: ["status", "--json"], timeoutSeconds: 8.0)
      var result = (code == 0)
        ? self.parseGeneralStatusJson(output)
        : {
            let skillState = GeminiSkillSyncer.readLocalState()
            return PreferencesGeneralAsyncStatus(
              helperRunning: false,
              fullDiskAccess: nil,
              geminiStoreExists: false,
              connectorReady: false,
              cliInstalled: false,
              cliPath: NSHomeDirectory() + "/.local/bin/gsb",
              shellSkillInstalled: skillState.installed,
              shellSkillUpToDate: skillState.upToDate
            )
          }()
      var fdaBecameGranted = false

      // macOS TCC does not retroactively grant Full Disk Access to an already-running LaunchAgent.
      // If helper is still running with fda=false while either (a) user just returned from FDA prompt
      // or (b) this app process itself already has FDA, kickstart helper once so it picks up the grant.
      if result.helperRunning && result.fullDiskAccess == false {
        let shouldRefreshHelper = watchingFda || Self.currentProcessHasFullDiskAccess()
        if shouldRefreshHelper && self.tryBeginFdaHelperKickstart() {
          defer { self.endFdaHelperKickstart() }
          fputs("[\(ts())] [fda] helper reports fda=false; kickstarting helper to pick up TCC grant (watching=\(watchingFda))\n", stderr)
          if self.kickstartHelperLaunchAgent() {
            Thread.sleep(forTimeInterval: 0.85)
            let (rc2, out2) = self.runCliCapture(args: ["status", "--json"], timeoutSeconds: 8.0)
            if rc2 == 0 {
              result = self.parseGeneralStatusJson(out2)
              if result.fullDiskAccess == true {
                fdaBecameGranted = true
              }
            }
          }
        }
      }

      if result.fullDiskAccess == true {
        PermissionAuthState.recordAuthorized(kind: .fullDiskAccess)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.lastKnownConnectorReady = result.connectorReady
        if result.connectorReady {
          self.cancelGeminiLaunchSelfCheckRetries()
        }
        if result.fullDiskAccess == true {
          self.fdaWatchDeadline = nil
          if fdaBecameGranted {
            self.preferencesPanel?.showBanner(PanelBannerMessage(level: .success, text: L10n.t("banner.fda_active"), autoDismissSeconds: 3.5))
          }
        }
        completion(result)
      }
    }
  }

  func requestAccessibilityPermissionFromPanel() {
    requestAccessibilityPermission()
  }

  func requestFullDiskAccessPermissionFromPanel() {
    requestFullDiskAccessPermission()
  }

  func setAutoApproveFromPanel(_ enabled: Bool) {
    guard axTrusted else { return }
    setAutoApproveEnabled(enabled)
  }

  func setModelGuardFromPanel(_ enabled: Bool) {
    guard axTrusted else { return }
    setModelGuardEnabled(enabled)
  }

  func setPreventSleepFromPanel(_ enabled: Bool) {
    sleepController.setEnabled(enabled, remoteRunning: remoteState != nil) { [weak self] in
      self?.refreshUI()
    }
    refreshUI()
  }

  func setTakeoverOverlayFromPanel(_ enabled: Bool) {
    TakeoverOverlayController.shared.setEnabled(enabled, previewIfOn: enabled)
    refreshUI()
  }

  func startHelperFromPanel(completion: @escaping (Bool, String) -> Void) {
    let fallbackConnectorReady = lastKnownConnectorReady
    selfCheckQueue.async { [weak self] in
      guard let self = self else { return }
      let (preRc, preOut) = self.runCliCapture(args: ["status", "--json"], timeoutSeconds: 8.0)
      let preStatus = (preRc == 0) ? self.parseGeneralStatusJson(preOut) : nil
      let wasConnectorReady = preStatus?.connectorReady ?? fallbackConnectorReady

      let (code, output) = self.runCliCapture(args: ["install", "--skip-fda", "--keep-approver"], timeoutSeconds: 30.0)
      var needsRestart = false
      var nowReady = wasConnectorReady
      if code == 0 {
        let (postRc, postOut) = self.runCliCapture(args: ["status", "--json"], timeoutSeconds: 8.0)
        let postStatus = (postRc == 0) ? self.parseGeneralStatusJson(postOut) : nil
        nowReady = postStatus?.connectorReady ?? false
        needsRestart = !wasConnectorReady && nowReady && !findGeminiPIDs().isEmpty
      }
      let tail = output.split(separator: "\n").last.map(String.init) ?? ""
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.lastKnownConnectorReady = nowReady
        if nowReady {
          self.cancelGeminiLaunchSelfCheckRetries()
        }
        if needsRestart {
          self.mcpNeedsGeminiRestart = true
        }
        completion(code == 0, code == 0 ? "ok" : (tail.isEmpty ? L10n.f("menu.err.start_failed", code) : tail))
      }
    }
  }

  func setCliInstalledFromPanel(_ install: Bool, completion: @escaping (Bool, String) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      let action = install ? "install-cli" : "uninstall-cli"
      let (code, output) = self.runCliCapture(args: [action, "--json"], timeoutSeconds: 10.0)
      var msg = ""
      if let data = output.data(using: .utf8),
         let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let err = obj["error"] as? String {
        msg = err
      } else {
        msg = output.split(separator: "\n").last.map(String.init) ?? ""
      }
      DispatchQueue.main.async {
        completion(code == 0, msg)
      }
    }
  }

  func resolveShellSkillFileURL() -> URL? {
    GeminiSkillSyncer.resolveSkillFileURL()
  }

  func syncShellSkillToGeminiFromPanel(completion: @escaping (Bool, String) -> Void) {
    skillAutoSyncLock.lock()
    if skillAutoSyncInFlight {
      skillAutoSyncLock.unlock()
      DispatchQueue.main.async {
        completion(false, L10n.t("sync.err.busy"))
      }
      return
    }
    skillAutoSyncInFlight = true
    skillAutoSyncLock.unlock()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let res = GeminiSkillSyncer.syncToGeminiApp(timeoutSeconds: 40.0)
      if let self = self {
        self.skillAutoSyncLock.lock()
        self.skillAutoSyncInFlight = false
        if res.ok {
          self.lastSkillAutoSyncFailures.removeValue(forKey: GeminiSkillSyncer.defaultSkillName)
        }
        self.skillAutoSyncLock.unlock()
      }
      DispatchQueue.main.async {
        completion(res.ok, res.message)
      }
    }
  }

  func startRemoteFromPanel(
    fixed: Bool,
    url: String,
    token: String,
    tunnel: String,
    port: Int?
  ) {
    // Fixed-mode credentials (url/token/tunnel/port) are persisted to 0600 remote-config.json
    // before launch so secrets are never passed via process argv.
    var args = ["remote", "--no-sync", "--no-copy"]
    if fixed {
      args.append("--fixed")
    }
    let label = fixed ? L10n.t("remote.busy.starting_fixed") : L10n.t("remote.busy.starting_quick")
    runRemoteCli(args: args, busyLabel: label, autoSyncAfterSuccess: true)
  }

  func restartRemoteFromPanel(fixed: Bool) {
    var args = ["remote", "--no-sync", "--no-copy"]
    if fixed {
      args.append("--fixed")
    }
    runRemoteCli(
      args: args,
      busyLabel: L10n.t("remote.busy.restarting"),
      autoSyncAfterSuccess: true,
      stopFirst: true
    )
  }

  private func findExecutableInPath(names: [String], extraPaths: [String]) -> String? {
    let fm = FileManager.default
    for path in extraPaths {
      if fm.isExecutableFile(atPath: path) {
        return path
      }
    }
    let pathEnv = buildCliEnvironment()["PATH"] ?? ""
    for dir in pathEnv.split(separator: ":") {
      for name in names {
        let full = "\(dir)/\(name)"
        if fm.isExecutableFile(atPath: full) {
          return full
        }
      }
    }
    return nil
  }

  func isCloudflaredInstalled() -> Bool {
    findExecutableInPath(
      names: ["cloudflared"],
      extraPaths: [
        "/opt/homebrew/bin/cloudflared",
        "/usr/local/bin/cloudflared",
        NSHomeDirectory() + "/.local/bin/cloudflared",
      ]
    ) != nil
  }

  func isHomebrewInstalled() -> Bool {
    findExecutableInPath(
      names: ["brew"],
      extraPaths: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    ) != nil
  }

  func installCloudflaredFromPanel(completion: @escaping (Bool, String) -> Void) {
    guard let brewPath = findExecutableInPath(
      names: ["brew"],
      extraPaths: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    ) else {
      completion(false, L10n.t("remote.err.no_brew"))
      return
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: brewPath)
      proc.arguments = ["install", "cloudflared"]
      var brewEnv = self.buildCliEnvironment()
      brewEnv["HOMEBREW_NO_AUTO_UPDATE"] = "1"
      brewEnv["NONINTERACTIVE"] = "1"
      proc.environment = brewEnv

      let pipe = Pipe()
      proc.standardOutput = pipe
      proc.standardError = pipe
      let outputLock = NSLock()
      var captured = Data()
      let handle = pipe.fileHandleForReading
      handle.readabilityHandler = { h in
        let chunk = h.availableData
        if chunk.isEmpty {
          h.readabilityHandler = nil
          return
        }
        outputLock.lock()
        if captured.count < 65536 {
          captured.append(chunk)
        }
        outputLock.unlock()
      }

      let sem = DispatchSemaphore(value: 0)
      proc.terminationHandler = { _ in sem.signal() }

      var ok = false
      var msg = ""
      do {
        try proc.run()
        if sem.wait(timeout: .now() + 180.0) == .timedOut {
          if proc.isRunning {
            proc.terminate()
            if sem.wait(timeout: .now() + 2.0) == .timedOut && proc.isRunning {
              kill(proc.processIdentifier, SIGKILL)
              _ = sem.wait(timeout: .now() + 1.0)
            }
          }
          msg = L10n.t("remote.err.install_timeout")
        } else {
          ok = (proc.terminationStatus == 0) && self.isCloudflaredInstalled()
          if !ok {
            outputLock.lock()
            let text = String(data: captured, encoding: .utf8) ?? ""
            outputLock.unlock()
            let tail = text.split(separator: "\n").last.map(String.init) ?? "rc=\(proc.terminationStatus)"
            msg = L10n.f("remote.err.install_failed", String(tail.prefix(44)))
          }
        }
      } catch {
        msg = L10n.f("remote.err.brew_launch", error.localizedDescription)
      }
      handle.readabilityHandler = nil
      try? handle.close()

      DispatchQueue.main.async {
        completion(ok, msg)
      }
    }
  }

  func stopRemoteFromPanel() {
    runRemoteCli(args: ["remote", "stop"], busyLabel: L10n.t("remote.busy.stopping"))
  }

  func rotateRemoteFromPanel() {
    rotateRemoteUrl()
  }

  func syncRemoteFromPanel() {
    syncRemoteToGemini()
  }

  func copyRemoteUrlFromPanel() {
    copyRemoteUrl()
  }

  func openAuditLogFromPanel() {
    openLogFile(named: "audit.jsonl")
  }

  func openApproverLogFromPanel() {
    openLog()
  }

  func openHelperLogFromPanel() {
    openLogFile(named: "helper.log")
  }

  func openRemoteLogFromPanel() {
    openRemoteLog()
  }

  func openLogsDirectoryFromPanel() {
    let dir = logDirURL()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    NSWorkspace.shared.open(dir)
  }

  func stopAssistantFromPanel() {
    stopAssistant()
  }

  func preregisterChangedFromPanel() {
    engine?.refreshPrefillState()
    refreshUI()
    if preregisterStore.isEnabled {
      engine?.scanAllNow()
    }
  }

  // MARK: - Subagent Panel Bridge

  private func parseJsonObject(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8), !data.isEmpty else { return nil }
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      return obj
    }
    if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end {
      let slice = String(text[start...end])
      if let sData = slice.data(using: .utf8),
         let obj = try? JSONSerialization.jsonObject(with: sData) as? [String: Any] {
        return obj
      }
    }
    return nil
  }

  func fetchSubagentSnapshot(completion: @escaping (SubagentSnapshot?) -> Void) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self = self else { return }
      let (setupRc, setupOut) = self.runCliCapture(args: ["agent", "setup", "--status", "--json"], timeoutSeconds: 10.0)
      let (cfgRc, cfgOut) = self.runCliCapture(args: ["agent", "config", "--json"], timeoutSeconds: 10.0)

      var harnesses: [SubagentHarnessInfo] = []
      var universalSnippet = ""
      if setupRc == 0, let obj = self.parseJsonObject(setupOut) {
        universalSnippet = (obj["universal_snippet"] as? String) ?? ""
        if let arr = obj["harnesses"] as? [[String: Any]] {
          for item in arr {
            harnesses.append(
              SubagentHarnessInfo(
                id: (item["id"] as? String) ?? "",
                name: (item["name"] as? String) ?? "",
                detected: (item["detected"] as? Bool) ?? false,
                mcpRegistered: (item["mcp_registered"] as? Bool) ?? false,
                skillInstalled: (item["skill_installed"] as? Bool) ?? false,
                registered: (item["registered"] as? Bool) ?? false,
                mcpPath: (item["mcp_path"] as? String) ?? "",
                skillPath: (item["skill_path"] as? String) ?? ""
              )
            )
          }
        }
      }

      var cfg = SubagentConfigInfo(
        defaultModel: "",
        availableModels: [],
        defaultCleanup: "ttl:30m",
        autoGcEnabled: true,
        cleanupIdleSeconds: 180,
        defaultTimeoutMin: 15
      )
      if cfgRc == 0, let obj = self.parseJsonObject(cfgOut) {
        cfg = SubagentConfigInfo(
          defaultModel: (obj["default_model"] as? String) ?? "",
          availableModels: (obj["available_models"] as? [String]) ?? [],
          defaultCleanup: (obj["default_cleanup"] as? String) ?? "ttl:30m",
          autoGcEnabled: (obj["auto_gc_enabled"] as? Bool) ?? true,
          cleanupIdleSeconds: (obj["cleanup_idle_seconds"] as? Int) ?? 180,
          defaultTimeoutMin: (obj["default_timeout_min"] as? Int) ?? 15
        )
      }

      let snap = SubagentSnapshot(
        harnesses: harnesses,
        universalSnippet: universalSnippet,
        config: cfg
      )
      DispatchQueue.main.async {
        completion(snap)
      }
    }
  }

  func setupSubagentHarnessFromPanel(client: String, remove: Bool, completion: @escaping (Bool, String) -> Void) {
    if client == "gemini_app" && !remove {
      skillAutoSyncLock.lock()
      if skillAutoSyncInFlight {
        skillAutoSyncLock.unlock()
        DispatchQueue.main.async {
          completion(false, L10n.t("sync.err.busy"))
        }
        return
      }
      skillAutoSyncInFlight = true
      skillAutoSyncLock.unlock()
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let res = GeminiSkillSyncer.syncToGeminiApp(skillName: "gsb-agent", timeoutSeconds: 40.0)
        if let self = self {
          self.skillAutoSyncLock.lock()
          self.skillAutoSyncInFlight = false
          if res.ok {
            self.lastSkillAutoSyncFailures.removeValue(forKey: "gsb-agent")
          }
          self.skillAutoSyncLock.unlock()
        }
        DispatchQueue.main.async {
          completion(res.ok, res.ok ? "" : res.message)
        }
      }
      return
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      var args = ["agent", "setup", "--json"]
      if !client.isEmpty {
        args.append(contentsOf: ["--client", client])
      }
      if remove {
        args.append("--remove")
      }
      let (code, output) = self.runCliCapture(args: args, timeoutSeconds: 60.0)
      var ok = (code == 0)
      var msg = ""
      if let obj = self.parseJsonObject(output) {
        ok = ok && ((obj["ok"] as? Bool) ?? true)
        if !ok {
          if let err = obj["error"] as? String, !err.isEmpty {
            msg = err
          } else if let clients = obj["clients"] as? [String: [String: Any]] {
            let errs = clients.compactMap { (k, v) -> String? in
              if (v["ok"] as? Bool) == false {
                var parts: [String] = []
                if (v["mcp_ok"] as? Bool) == false, let m = v["mcp"] as? String, !m.isEmpty {
                  parts.append(m)
                }
                if (v["skill_ok"] as? Bool) == false, let s = v["skill"] as? String, !s.isEmpty {
                  parts.append(s)
                }
                if parts.isEmpty {
                  let fallback = (v["skill"] as? String) ?? (v["mcp"] as? String) ?? L10n.t("menu.err.failed_short")
                  parts.append(fallback)
                }
                return "\(k): \(parts.joined(separator: "; "))"
              }
              return nil
            }
            msg = errs.joined(separator: "；")
          }
        }
      }
      if !ok && msg.isEmpty {
        msg = output.split(separator: "\n").last.map(String.init) ?? L10n.f("menu.err.op_failed", code)
      }
      DispatchQueue.main.async {
        completion(ok, msg)
      }
    }
  }

  func updateSubagentConfigFromPanel(
    defaultModel: String?,
    defaultCleanup: String?,
    autoGcEnabled: Bool?,
    cleanupIdleSeconds: Int?,
    completion: @escaping (Bool, String) -> Void
  ) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      var args = ["agent", "config", "--json"]
      if let m = defaultModel {
        args.append(contentsOf: ["--default-model", m])
      }
      if let c = defaultCleanup {
        args.append(contentsOf: ["--default-cleanup", c])
      }
      if let gc = autoGcEnabled {
        args.append(contentsOf: ["--auto-gc", gc ? "on" : "off"])
      }
      if let idle = cleanupIdleSeconds {
        args.append(contentsOf: ["--idle-seconds", String(idle)])
      }
      let (code, output) = self.runCliCapture(args: args, timeoutSeconds: 10.0)
      let ok = (code == 0)
      var msg = ""
      if !ok {
        if let obj = self.parseJsonObject(output), let err = obj["error"] as? String {
          msg = err
        } else {
          msg = output.split(separator: "\n").last.map(String.init) ?? L10n.f("menu.err.config_failed", code)
        }
      }
      DispatchQueue.main.async {
        completion(ok, msg)
      }
    }
  }

  func scanSubagentModelsFromPanel(completion: @escaping (Bool, [String], String?, String) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let res = autoreleasepool {
        AgentDispatcher.scanAvailableModels(persistToConfig: true)
      }
      DispatchQueue.main.async {
        completion(res.ok, res.available_models, res.current_model.isEmpty ? nil : res.current_model, res.message)
      }
    }
  }

  func openSubagentTasksDirectoryFromPanel() {
    let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".gsb/tasks")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    NSWorkspace.shared.open(dir)
  }

  private static func spawnDetachedStandaloneRelaunch(bundlePath: String) {
    var attr: posix_spawnattr_t?
    guard posix_spawnattr_init(&attr) == 0 else { return }
    defer { posix_spawnattr_destroy(&attr) }
    _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

    var fileActions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&fileActions) == 0 else { return }
    defer { posix_spawn_file_actions_destroy(&fileActions) }
    _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

    let argvStrings = [
      "/bin/sh",
      "-c",
      "sleep 0.6; exec /usr/bin/open -g -n -a \"$1\" --args --background",
      "_",
      bundlePath,
    ]
    var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
    cArgs.append(nil)
    defer {
      for ptr in cArgs where ptr != nil {
        free(ptr)
      }
    }

    var cEnv: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map {
      strdup("\($0.key)=\($0.value)")
    }
    cEnv.append(nil)
    defer {
      for ptr in cEnv where ptr != nil {
        free(ptr)
      }
    }

    var childPid: pid_t = 0
    let rc = posix_spawn(&childPid, "/bin/sh", &fileActions, &attr, &cArgs, &cEnv)
    if rc != 0 {
      fputs("[\(ts())] watchdog: posix_spawn relaunch failed rc=\(rc)\n", stderr)
    }
  }
}
