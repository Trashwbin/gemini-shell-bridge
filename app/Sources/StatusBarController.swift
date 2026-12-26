import AppKit
import ApplicationServices
import Darwin

// MARK: - Menu Bar Status Controller

final class StatusBarController: NSObject, NSMenuDelegate {
  private struct RemoteState {
    let pid: pid_t
    let mode: String
    let mcpUrl: String
    let readonlyOnly: Bool
  }

  private let statusItem: NSStatusItem
  private let preregisterStore = McpPreregisterStore.shared
  private var preregisterPanel: McpPreregisterPanelController?
  private let prefillText: String
  private var autoPrefillEnabled: Bool
  private var autoApproveEnabled: Bool
  private var axTrusted: Bool
  private var engine: ApproverEngine?
  private var heartbeat: Heartbeat?
  private var axWatchDeadline: Date?

  private let headerItem = NSMenuItem(title: "Gemini Shell Bridge", action: nil, keyEquivalent: "")
  private let grantAxItem = NSMenuItem(
    title: "授权辅助功能权限（启用自动预注册/审批）…",
    action: #selector(requestAccessibilityPermission),
    keyEquivalent: ""
  )
  private let prefillItem = NSMenuItem(
    title: "MCP 自动预注册",
    action: #selector(togglePrefill),
    keyEquivalent: ""
  )
  private let preregisterManagerItem = NSMenuItem(
    title: "管理预注册 MCP…",
    action: #selector(openPreregisterManagerPanel),
    keyEquivalent: ""
  )
  private let approveItem = NSMenuItem(
    title: "自动审批确认卡片",
    action: #selector(toggleApprove),
    keyEquivalent: ""
  )
  private let remoteMenuItem = NSMenuItem(
    title: "远程 MCP",
    action: nil,
    keyEquivalent: ""
  )
  private let remoteSubmenu = NSMenu(title: "远程 MCP")
  private let remoteToggleItem = NSMenuItem(
    title: "开启远程 MCP",
    action: #selector(toggleRemoteMcp),
    keyEquivalent: ""
  )
  private let remoteCopyItem = NSMenuItem(
    title: "复制链接",
    action: #selector(copyRemoteUrl),
    keyEquivalent: ""
  )
  private let remoteRotateItem = NSMenuItem(
    title: "轮换链接",
    action: #selector(rotateRemoteUrl),
    keyEquivalent: ""
  )
  private let remoteSyncItem = NSMenuItem(
    title: "同步到 Gemini",
    action: #selector(syncRemoteToGemini),
    keyEquivalent: ""
  )
  private let remoteLogItem = NSMenuItem(
    title: "查看日志",
    action: #selector(openRemoteLog),
    keyEquivalent: ""
  )

  private var remoteBusy = false
  private var remoteBusyLabel = ""
  private var remoteLastError: String?
  private var remoteSyncError: String?
  private var remoteState: RemoteState?
  private var verifiedRemotePid: pid_t = 0
  private var verifiedRemotePidStart: String?
  private var refreshTimer: Timer?

  init(autoApproveEnabled: Bool, autoPrefillEnabled: Bool, prefillText: String, axTrusted: Bool) {
    self.autoApproveEnabled = autoApproveEnabled
    self.autoPrefillEnabled = autoPrefillEnabled
    self.prefillText = prefillText
    self.axTrusted = axTrusted
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    super.init()
    setupMenu()
    if axTrusted {
      activateAxEngine()
    }
    reloadRemoteState()
    refreshUI()
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      guard let self = self else { return }
      let nowTrusted = AXIsProcessTrusted()
      if !self.axTrusted {
        if let deadline = self.axWatchDeadline, Date() > deadline {
          self.axWatchDeadline = nil
        }
        if nowTrusted {
          self.axWatchDeadline = nil
          self.axTrusted = true
          fputs("[\(ts())] approver_trust=true\n", stderr)
          self.activateAxEngine()
          self.refreshUI()
        }
      } else if !nowTrusted {
        self.axTrusted = false
        self.axWatchDeadline = nil
        self.refreshUI()
      }
      if !self.remoteBusy {
        let prevUrl = self.remoteState?.mcpUrl
        self.reloadRemoteState()
        if prevUrl != self.remoteState?.mcpUrl {
          self.refreshUI()
        }
      }
    }
  }

  deinit {
    refreshTimer?.invalidate()
  }

  private func activateAxEngine() {
    guard engine == nil else { return }
    let hb = Heartbeat()
    self.heartbeat = hb
    let watchdog = Thread {
      while true {
        sleep(2)
        if hb.age() > 15 {
          fputs("[\(ts())] watchdog: AX stalled >15s, exiting for launchd restart\n", stderr)
          Darwin._exit(3)
        }
      }
    }
    watchdog.start()

    let eng = ApproverEngine(
      heartbeat: hb,
      preregisterStore: preregisterStore,
      autoApproveEnabled: autoApproveEnabled,
      autoPrefillEnabled: nil,
      prefillText: prefillText
    )
    self.engine = eng
    let snap = preregisterStore.snapshot()
    self.autoPrefillEnabled = snap.enabled
    fputs(
      "[\(ts())] GeminiShellBridge approver started trusted=true mode=AXObserver preregister=\(snap.enabled) preregisterMode=\(snap.mode.rawValue) autoApprove=\(autoApproveEnabled)\n",
      stderr
    )
    eng.start()
  }

  private func setupMenu() {
    if let btn = statusItem.button {
      if let img = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Gemini Shell Bridge") {
        img.isTemplate = true
        btn.image = img
      } else {
        btn.title = "GSB"
      }
    }

    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.delegate = self
    headerItem.isEnabled = false
    menu.addItem(headerItem)
    menu.addItem(.separator())

    grantAxItem.target = self
    prefillItem.target = self
    preregisterManagerItem.target = self
    approveItem.target = self
    menu.addItem(grantAxItem)
    menu.addItem(prefillItem)
    menu.addItem(preregisterManagerItem)
    menu.addItem(approveItem)
    menu.addItem(.separator())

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
    menu.addItem(remoteMenuItem)
    menu.addItem(.separator())

    let logItem = NSMenuItem(title: "查看日志", action: #selector(openLog), keyEquivalent: "")
    logItem.target = self
    menu.addItem(logItem)

    let quitItem = NSMenuItem(title: "停止助手", action: #selector(stopAssistant), keyEquivalent: "")
    quitItem.target = self
    menu.addItem(quitItem)

    statusItem.menu = menu
  }

  func menuWillOpen(_ menu: NSMenu) {
    let nowTrusted = AXIsProcessTrusted()
    if !axTrusted && nowTrusted {
      axTrusted = true
      axWatchDeadline = nil
      fputs("[\(ts())] approver_trust=true\n", stderr)
      activateAxEngine()
    } else if axTrusted && !nowTrusted {
      axTrusted = false
      axWatchDeadline = nil
    }
    if !remoteBusy {
      reloadRemoteState()
    }
    refreshUI()
  }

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

  private func resolveRepoDir() -> URL? {
    let fm = FileManager.default
    if let custom = ProcessInfo.processInfo.environment["GSB_REPO_DIR"], !custom.isEmpty {
      let u = URL(fileURLWithPath: custom)
      if fm.isExecutableFile(atPath: u.appendingPathComponent("gemini").path) {
        return u
      }
    }
    let fromBundle = Bundle.main.bundleURL
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    if fm.isExecutableFile(atPath: fromBundle.appendingPathComponent("gemini").path) {
      return fromBundle
    }
    let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    var cur = execURL.deletingLastPathComponent()
    for _ in 0..<6 {
      if fm.isExecutableFile(atPath: cur.appendingPathComponent("gemini").path) {
        return cur
      }
      cur = cur.deletingLastPathComponent()
    }
    return nil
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
      let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return str.isEmpty ? nil : str
    } catch {
      return nil
    }
  }

  private func reloadRemoteState() {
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
      let expectedStart = (obj["pid_start_time"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if let expected = expectedStart, !expected.isEmpty {
        if verifiedRemotePid != pid || verifiedRemotePidStart != expected {
          if let actual = fetchProcessStartTime(pid: pid), actual != expected {
            // PID has been recycled by an unrelated process.
            remoteState = nil
            verifiedRemotePid = 0
            verifiedRemotePidStart = nil
            remoteSyncError = nil
            return
          }
          verifiedRemotePid = pid
          verifiedRemotePidStart = expected
        }
      }
      let mode = (obj["mode"] as? String) ?? "quick"
      let ro = (obj["readonly_only"] as? Bool) ?? false
      remoteState = RemoteState(pid: pid, mode: mode, mcpUrl: mcpUrl, readonlyOnly: ro)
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

  private func refreshUI() {
    grantAxItem.isHidden = axTrusted
    let preregSnap = preregisterStore.snapshot()
    autoPrefillEnabled = preregSnap.enabled
    let activeCount = preregSnap.mcps.filter(\.enabled).count

    if axTrusted {
      prefillItem.isEnabled = true
      preregisterManagerItem.isEnabled = true
      approveItem.isEnabled = true
      prefillItem.state = preregSnap.enabled ? .on : .off
      approveItem.state = autoApproveEnabled ? .on : .off
      prefillItem.title = activeCount > 0 ? "MCP 自动预注册 · \(activeCount) 项" : "MCP 自动预注册"
      preregisterManagerItem.title = "管理预注册 MCP…"
      approveItem.title = "自动审批确认卡片"
    } else {
      prefillItem.isEnabled = false
      preregisterManagerItem.isEnabled = true
      approveItem.isEnabled = false
      prefillItem.state = .off
      approveItem.state = .off
      prefillItem.title = "MCP 自动预注册"
      preregisterManagerItem.title = "管理预注册 MCP…"
      approveItem.title = "自动审批确认卡片"
      grantAxItem.title = axWatchDeadline != nil
        ? "等待辅助功能授权中…"
        : "授权辅助功能权限…"
    }

    if remoteBusy {
      remoteMenuItem.title = remoteBusyLabel.isEmpty ? "远程 MCP · 处理中…" : remoteBusyLabel
      remoteToggleItem.state = .mixed
      remoteToggleItem.isEnabled = false
      remoteToggleItem.title = remoteBusyLabel.isEmpty ? "处理中…" : remoteBusyLabel
      remoteCopyItem.isEnabled = false
      remoteRotateItem.isEnabled = false
      remoteSyncItem.isEnabled = false
    } else if let st = remoteState {
      let modeText = st.mode == "fixed" ? "固定域名" : (st.mode == "no-tunnel" ? "本地 HTTP" : "Quick Tunnel")
      remoteMenuItem.title = "远程 MCP · 运行中"
      remoteToggleItem.state = .on
      remoteToggleItem.isEnabled = true
      if let err = remoteSyncError ?? remoteLastError {
        remoteToggleItem.title = "停止 · \(modeText) · \(err)"
      } else {
        remoteToggleItem.title = "停止 · \(modeText)"
      }
      remoteCopyItem.isEnabled = true
      remoteRotateItem.isEnabled = true
      let isHttpsRemote = st.mcpUrl.lowercased().hasPrefix("https://")
      remoteSyncItem.isEnabled = isHttpsRemote && axTrusted
      remoteSyncItem.title = "同步到 Gemini"
    } else {
      let modeHint = hasSavedFixedRemoteConfig() ? "固定域名" : "Quick Tunnel"
      remoteMenuItem.title = "远程 MCP"
      remoteToggleItem.state = .off
      remoteToggleItem.isEnabled = true
      if let err = remoteLastError {
        remoteToggleItem.title = "开启 · \(modeHint) · 上次失败：\(err)"
      } else {
        remoteToggleItem.title = "开启 · \(modeHint)"
      }
      remoteCopyItem.isEnabled = false
      remoteRotateItem.isEnabled = false
      remoteSyncItem.isEnabled = false
      remoteSyncItem.title = "同步到 Gemini"
    }

    var modes: [String] = []
    if axTrusted && autoPrefillEnabled { modes.append("MCP 预注册") }
    if axTrusted && autoApproveEnabled { modes.append("自动审批") }
    if remoteState != nil { modes.append("远程 MCP") }
    let summary: String
    if !modes.isEmpty {
      summary = modes.joined(separator: " + ")
    } else if !axTrusted {
      summary = "待授权（可先用远程 MCP）"
    } else {
      summary = "已暂停"
    }
    headerItem.title = "Gemini Shell Bridge · \(summary)"
    statusItem.button?.toolTip = "Gemini Shell Bridge (\(summary))"
    if let btn = statusItem.button {
      let sym = modes.isEmpty ? "terminal" : "terminal.fill"
      if let img = NSImage(systemSymbolName: sym, accessibilityDescription: "Gemini Shell Bridge") {
        img.isTemplate = true
        btn.image = img
      }
    }
  }

  private func runRemoteCli(args: [String], busyLabel: String, autoSyncAfterSuccess: Bool = false) {
    guard !remoteBusy else { return }
    guard let repoDir = resolveRepoDir() else {
      remoteLastError = "未找到 gemini 脚本"
      fputs("[\(ts())] [menu] remote CLI failed: repo dir not found\n", stderr)
      refreshUI()
      return
    }
    remoteBusy = true
    remoteBusyLabel = busyLabel
    remoteLastError = nil
    remoteSyncError = nil
    refreshUI()

    let cliPath = repoDir.appendingPathComponent("gemini").path
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: cliPath)
      proc.arguments = args
      proc.currentDirectoryURL = repoDir

      var env = ProcessInfo.processInfo.environment
      let home = NSHomeDirectory()
      let defaultPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
      if let existing = env["PATH"], !existing.isEmpty {
        env["PATH"] = "\(defaultPath):\(existing)"
      } else {
        env["PATH"] = defaultPath
      }
      proc.environment = env

      let pipe = Pipe()
      proc.standardOutput = pipe
      proc.standardError = pipe

      var exitCode: Int32 = -1
      var outputText = ""
      var timedOut = false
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
        if capturedData.count < 65536 {
          capturedData.append(chunk)
        }
        outputLock.unlock()
      }

      let doneSem = DispatchSemaphore(value: 0)
      proc.terminationHandler = { _ in
        doneSem.signal()
      }

      do {
        try proc.run()
        if doneSem.wait(timeout: .now() + 65.0) == .timedOut {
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
        exitCode = timedOut ? -2 : proc.terminationStatus
        outputLock.lock()
        outputText = timedOut ? "操作超时（65s）" : (String(data: capturedData, encoding: .utf8) ?? "")
        outputLock.unlock()
      } catch {
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        outputText = error.localizedDescription
      }

      DispatchQueue.main.async {
        guard let self = self else { return }
        self.reloadRemoteState()
        if exitCode != 0 {
          self.remoteBusy = false
          self.remoteBusyLabel = ""
          let firstErr = outputText
            .split(separator: "\n")
            .last
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "rc=\(exitCode)"
          self.remoteLastError = String(firstErr.prefix(36))
          fputs("[\(ts())] [menu] remote \(args.joined(separator: " ")) failed rc=\(exitCode): \(firstErr)\n", stderr)
          self.refreshUI()
          return
        }
        self.remoteLastError = nil
        fputs("[\(ts())] [menu] remote \(args.joined(separator: " ")) ok\n", stderr)

        if autoSyncAfterSuccess,
           let st = self.remoteState,
           st.mcpUrl.lowercased().hasPrefix("https://"),
           self.axTrusted,
           !findGeminiPIDs().isEmpty {
          self.remoteBusyLabel = "远程 MCP（正在同步到 Gemini…）"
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
      let result = RemoteMcpSyncer.sync(
        targetUrl: mcpUrl,
        serverName: "Gemini Shell Bridge Remote",
        timeoutSeconds: 55.0
      )
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.remoteBusy = false
        self.remoteBusyLabel = ""
        self.reloadRemoteState()
        if result.ok {
          self.remoteSyncError = nil
          fputs("[\(ts())] [menu] remote auto-sync \(result.status): \(result.message)\n", stderr)
        } else {
          self.remoteSyncError = "同步失败"
          fputs("[\(ts())] [menu] remote auto-sync failed: \(result.message)\n", stderr)
        }
        self.refreshUI()
      }
    }
  }

  @objc private func requestAccessibilityPermission() {
    fputs("[\(ts())] [menu] launching Accessibility drag-card prompt (resetting stale entry first)\n", stderr)
    axWatchDeadline = Date().addingTimeInterval(120)
    refreshUI()
    DispatchQueue.global(qos: .userInitiated).async {
      let proc = Process()
      proc.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
      proc.arguments = ["ax-prompt"]
      try? proc.run()
    }
  }

  @objc private func togglePrefill() {
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    let next = !preregisterStore.isEnabled
    preregisterStore.setEnabled(next)
    autoPrefillEnabled = next
    fputs("[\(ts())] [menu] preregister.enabled=\(next)\n", stderr)
    refreshUI()
    preregisterPanel?.reloadUI()
    if next {
      engine?.scanAllNow()
    }
  }

  @objc private func openPreregisterManagerPanel() {
    if preregisterPanel == nil {
      preregisterPanel = McpPreregisterPanelController(
        store: preregisterStore,
        isTapActiveProvider: { [weak self] in self?.engine?.isSendInterceptorActive ?? false },
        onChange: { [weak self] in
          self?.refreshUI()
          if self?.preregisterStore.isEnabled == true {
            self?.engine?.scanAllNow()
          }
        }
      )
    }
    preregisterPanel?.show()
  }

  @objc private func toggleApprove() {
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    autoApproveEnabled.toggle()
    engine?.autoApproveEnabled = autoApproveEnabled
    UserDefaults.standard.set(autoApproveEnabled, forKey: "GSBAutoApproveEnabled")
    fputs("[\(ts())] [menu] autoApprove=\(autoApproveEnabled)\n", stderr)
    refreshUI()
    if autoApproveEnabled {
      engine?.scanAllNow()
    }
  }

  @objc private func toggleRemoteMcp() {
    reloadRemoteState()
    if remoteState != nil {
      runRemoteCli(args: ["remote", "stop"], busyLabel: "远程 MCP（正在停止…）")
    } else if hasSavedFixedRemoteConfig() {
      runRemoteCli(
        args: ["remote", "--fixed", "--no-sync"],
        busyLabel: "远程 MCP（正在启动固定域名…）",
        autoSyncAfterSuccess: true
      )
    } else {
      runRemoteCli(
        args: ["remote", "--no-sync"],
        busyLabel: "远程 MCP（正在启动隧道…）",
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
      busyLabel: "远程 MCP（正在轮换链接…）",
      autoSyncAfterSuccess: true
    )
  }

  @objc private func syncRemoteToGemini() {
    guard !remoteBusy else { return }
    guard axTrusted else {
      requestAccessibilityPermission()
      return
    }
    reloadRemoteState()
    guard let st = remoteState, st.mcpUrl.lowercased().hasPrefix("https://") else {
      refreshUI()
      return
    }
    remoteBusy = true
    remoteBusyLabel = "远程 MCP（正在同步到 Gemini…）"
    remoteSyncError = nil
    refreshUI()
    runInProcessRemoteSync(mcpUrl: st.mcpUrl)
  }

  @objc private func openRemoteLog() {
    let logPath = logDirURL().appendingPathComponent("remote.log").path
    if !FileManager.default.fileExists(atPath: logPath) {
      FileManager.default.createFile(atPath: logPath, contents: Data())
    }
    NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
  }

  @objc private func openLog() {
    let logPath = logDirURL().appendingPathComponent("approver.log").path
    NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
  }

  @objc private func stopAssistant() {
    fputs("[\(ts())] [menu] stopping com.gemini-shell-bridge.approver\n", stderr)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    proc.arguments = ["bootout", "gui/\(getuid())/com.gemini-shell-bridge.approver"]
    try? proc.run()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      NSApp.terminate(nil)
    }
  }
}
