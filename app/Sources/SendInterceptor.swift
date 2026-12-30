import AppKit
import ApplicationServices
import Carbon
import Darwin

// MARK: - Pre-Send Silent MCP Pre-Registration Interceptor (CGEventTap)

struct TapRuntimeState {
  var geminiFrontmost: Bool = false
  var frontGeminiPid: pid_t = 0
  var frontBundleId: String? = nil
  var preregisterOnSendActive: Bool = false
  var preregisterEverySendActive: Bool = false
  var modelGuardActive: Bool = false
  var uiAutomationBusy: Bool = false
  var isInjecting: Bool = false
  var tapCircuitBroken: Bool = false

  var shouldEnableTap: Bool {
    !tapCircuitBroken && geminiFrontmost && (preregisterOnSendActive || modelGuardActive)
  }
}

private struct ExecutableIdentity: Equatable {
  let path: String
  let dev: dev_t
  let ino: ino_t
}

struct SendButtonGeometryCache {
  let pid: pid_t
  let windowFrame: CGRect
  let sendButtonFrame: CGRect?
  let sendButtonElement: AXUIElement?
  let sendButtonEnabled: Bool
  let modelSelectorFrame: CGRect?
  let cachedModelName: String?
  let activeConvId: String?
  let needsInjectionForActiveConv: Bool
  let updatedAt: CFAbsoluteTime
}

/// Intercepts Return key presses and left-clicks on Gemini's Submit button (`send_button`)
/// right before a user message is sent, prepending any un-registered (or epoch-outdated)
/// MCP `@mentions` without disturbing the user while typing.
///
/// Architecture & Latency Guarantees:
/// - Keeps `.defaultTap` so Return / Submit clicks can be swallowed cleanly in `on_send` mode.
/// - Runs `CGEventTap` on a dedicated `.userInteractive` thread & `CFRunLoop` (never on `CFRunLoopGetMain()`).
/// - Dynamically toggles `CGEvent.tapEnable` via `NSWorkspace` activation/hide/terminate + config notifications:
///   disabled (0ms overhead) whenever `com.google.GeminiMacOS` is not frontmost or `on_send` is inactive.
/// - Zero AppKit calls, zero file syscalls (`flock`/`fstat`), and zero 260-node BFS in `handleEvent`.
/// - Uses `SendButtonGeometryCache` Hit-Rect + `needsInjectionForActiveConv` so 99%+ of clicks/keys inside
///   Gemini exit in < 0.1ms with 0 AX IPC.
final class SendInterceptor {
  private static let syntheticReturnTag: Int64 = 0x47534252 // "GSBR"
  private let store: McpPreregisterStore
  private let stateLock = NSLock()
  private let injectionQueue = DispatchQueue(label: "com.gemini-shell-bridge.send-inject", qos: .userInteractive)

  private var runtimeState = TapRuntimeState()
  private let initialExecutableIdentity: ExecutableIdentity? = SendInterceptor.captureExecutableIdentity()
  private var identityPermanentlyInvalid = false
  private var circuitBreakReason: String? = nil
  private var geometryCache: SendButtonGeometryCache?
  private var lastKnownSendButtonFrame: (pid: pid_t, frame: CGRect)?
  private var suppressNextLeftMouseUp = false
  private var suppressLeftMouseUpDeadline: CFAbsoluteTime = 0

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var tapRunLoop: CFRunLoop?
  private var tapThread: Thread?
  private var tapCallbackBox: TapCallbackBox?
  private var startGeneration: UInt64 = 0
  private var active = false
  private var workspaceTokens: [NSObjectProtocol] = []
  private var configObserverToken: NSObjectProtocol?

  private var _onGeminiActivated: ((pid_t) -> Void)?
  private var _onUserSentInConversation: ((String) -> Void)?
  private var _onUserSentMessage: ((pid_t, AXUIElement, String?, String?, Set<String>?) -> Void)?
  private var _onUserClickedModelSelector: (() -> Void)?

  /// Invoked when Gemini becomes frontmost so ApproverEngine can immediately refresh geometry cache.
  var onGeminiActivated: ((pid_t) -> Void)? {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _onGeminiActivated
    }
    set {
      stateLock.lock()
      _onGeminiActivated = newValue
      stateLock.unlock()
    }
  }

  /// Invoked when the user sends a message in a known conversation (used for edge-triggered unpark).
  var onUserSentInConversation: ((String) -> Void)? {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _onUserSentInConversation
    }
    set {
      stateLock.lock()
      _onUserSentInConversation = newValue
      stateLock.unlock()
    }
  }

  /// Invoked on every user send with (pid, window, convId, preSendModel) for model-guard logging & restore.
  var onUserSentMessage: ((pid_t, AXUIElement, String?, String?, Set<String>?) -> Void)? {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _onUserSentMessage
    }
    set {
      stateLock.lock()
      _onUserSentMessage = newValue
      stateLock.unlock()
    }
  }

  /// Invoked when the user manually clicks the model selector button so pending model-guard restores are canceled.
  var onUserClickedModelSelector: (() -> Void)? {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return _onUserClickedModelSelector
    }
    set {
      stateLock.lock()
      _onUserClickedModelSelector = newValue
      stateLock.unlock()
    }
  }

  var isRunning: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return active
  }

  init(store: McpPreregisterStore = .shared) {
    self.store = store
  }

  private static func currentProcPidPath() -> String? {
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let len = Darwin.proc_pidpath(getpid(), &buf, UInt32(buf.count))
    guard len > 0 else { return nil }
    return String(cString: buf)
  }

  private static func fileStat(_ path: String) -> Darwin.stat? {
    var st = Darwin.stat()
    guard path.withCString({ stat($0, &st) }) == 0 else { return nil }
    return st
  }

  private static func captureExecutableIdentity() -> ExecutableIdentity? {
    guard let path = currentProcPidPath() ?? Bundle.main.executablePath,
          let st = fileStat(path) else {
      return nil
    }
    return ExecutableIdentity(path: path, dev: st.st_dev, ino: st.st_ino)
  }

  /// Verifies the on-disk executable backing this process has not been replaced or unlinked.
  /// Never call from `handleEvent`; intended for startup, activation, and periodic health ticks.
  func isExecutableIdentityValid() -> Bool {
    stateLock.lock()
    if identityPermanentlyInvalid {
      stateLock.unlock()
      return false
    }
    let initId = initialExecutableIdentity
    stateLock.unlock()
    guard let expected = initId else { return true }
    guard let livePath = Self.currentProcPidPath(),
          let liveSt = Self.fileStat(livePath),
          liveSt.st_dev == expected.dev,
          liveSt.st_ino == expected.ino,
          let origSt = Self.fileStat(expected.path),
          origSt.st_dev == expected.dev,
          origSt.st_ino == expected.ino else {
      return false
    }
    return true
  }

  /// Temporarily disable (or re-enable) the `.defaultTap` when AX health changes.
  /// Ignored for recovery once `disablePermanently` has fired.
  func setCircuitBroken(_ broken: Bool, reason: String) {
    stateLock.lock()
    if !broken && identityPermanentlyInvalid {
      stateLock.unlock()
      return
    }
    let changed = (runtimeState.tapCircuitBroken != broken) || (broken && circuitBreakReason != reason)
    runtimeState.tapCircuitBroken = broken
    circuitBreakReason = broken ? reason : nil
    if broken {
      suppressNextLeftMouseUp = false
      suppressLeftMouseUpDeadline = 0
    }
    let shouldEnable = runtimeState.shouldEnableTap
    let tap = eventTap
    stateLock.unlock()

    if let tap = tap {
      CGEvent.tapEnable(tap: tap, enable: shouldEnable)
    }
    if changed {
      if broken {
        fputs("[\(ts())] [preregister] circuit breaker OPEN — disabled CGEventTap (reason=\(reason))\n", stderr)
      } else {
        fputs("[\(ts())] [preregister] circuit breaker CLOSED — CGEventTap eligible (reason=\(reason), enabled=\(shouldEnable))\n", stderr)
      }
    }
  }

  /// Permanently tear down the `.defaultTap` when the running binary was replaced/deleted on disk.
  /// Leaving a `.defaultTap` alive with a stale TCC identity makes WindowServer drop input events globally.
  func disablePermanently(reason: String) {
    stateLock.lock()
    let firstTrip = !identityPermanentlyInvalid
    identityPermanentlyInvalid = true
    runtimeState.tapCircuitBroken = true
    circuitBreakReason = reason
    suppressNextLeftMouseUp = false
    suppressLeftMouseUpDeadline = 0
    stateLock.unlock()

    if firstTrip {
      fputs("[\(ts())] [preregister] permanently disabled CGEventTap (reason=\(reason))\n", stderr)
    }
    stop()
  }

  /// Snapshot of cached frontmost state safe to read from any background queue without touching AppKit.
  func cachedFrontmostState() -> (geminiFrontmost: Bool, frontGeminiPid: pid_t, frontBundleId: String?) {
    stateLock.lock()
    defer { stateLock.unlock() }
    return (runtimeState.geminiFrontmost, runtimeState.frontGeminiPid, runtimeState.frontBundleId)
  }

  func setUiAutomationBusy(_ busy: Bool) {
    stateLock.lock()
    runtimeState.uiAutomationBusy = busy
    stateLock.unlock()
  }

  func setModelGuardActive(_ active: Bool) {
    stateLock.lock()
    runtimeState.modelGuardActive = active
    let shouldEnable = runtimeState.shouldEnableTap
    if !shouldEnable {
      suppressNextLeftMouseUp = false
      suppressLeftMouseUpDeadline = 0
    }
    let tap = eventTap
    stateLock.unlock()

    if let tap = tap {
      CGEvent.tapEnable(tap: tap, enable: shouldEnable)
    }
  }

  func updateGeometryCache(_ cache: SendButtonGeometryCache?) {
    stateLock.lock()
    geometryCache = cache
    if let c = cache, let bf = c.sendButtonFrame {
      lastKnownSendButtonFrame = (pid: c.pid, frame: bf)
    } else if cache == nil {
      lastKnownSendButtonFrame = nil
    }
    stateLock.unlock()
  }

  func refreshConfigAndTapState() {
    let snap = store.snapshot()
    let onSendActive = snap.enabled && snap.mode.usesSendInterceptor
    let everySendActive = snap.enabled && snap.mode == .everySend
    stateLock.lock()
    runtimeState.preregisterOnSendActive = onSendActive
    runtimeState.preregisterEverySendActive = everySendActive
    let shouldEnable = runtimeState.shouldEnableTap
    if !shouldEnable {
      suppressNextLeftMouseUp = false
      suppressLeftMouseUpDeadline = 0
    }
    let cachedConv = geometryCache?.activeConvId
    let hasGeo = (geometryCache != nil)
    let tap = eventTap
    stateLock.unlock()

    if hasGeo {
      let needsInj = store.needsInjection(conversationId: cachedConv)
      stateLock.lock()
      if let g = geometryCache, g.activeConvId == cachedConv {
        geometryCache = SendButtonGeometryCache(
          pid: g.pid,
          windowFrame: g.windowFrame,
          sendButtonFrame: g.sendButtonFrame,
          sendButtonElement: g.sendButtonElement,
          sendButtonEnabled: g.sendButtonEnabled,
          modelSelectorFrame: g.modelSelectorFrame,
          cachedModelName: g.cachedModelName,
          activeConvId: g.activeConvId,
          needsInjectionForActiveConv: needsInj,
          updatedAt: g.updatedAt
        )
      }
      stateLock.unlock()
    }

    if let tap = tap {
      CGEvent.tapEnable(tap: tap, enable: shouldEnable)
    }
  }

  @discardableResult
  func start() -> Bool {
    if !isExecutableIdentityValid() {
      disablePermanently(reason: "executable_replaced")
      return false
    }
    stateLock.lock()
    if active {
      stateLock.unlock()
      return true
    }
    if identityPermanentlyInvalid {
      stateLock.unlock()
      return false
    }
    stateLock.unlock()

    // Seed initial frontmost & config state before creating the tap.
    let initialFront: (bundleId: String?, pid: pid_t) = AXSupport.runOnMainSync {
      let app = NSWorkspace.shared.frontmostApplication
      return (app?.bundleIdentifier, app?.processIdentifier ?? 0)
    }
    let snap = store.snapshot()
    let localBusy = UiAutomationLock.shared.isLocallyHeld

    stateLock.lock()
    runtimeState.frontBundleId = initialFront.bundleId
    runtimeState.geminiFrontmost = (initialFront.bundleId == "com.google.GeminiMacOS")
    runtimeState.frontGeminiPid = runtimeState.geminiFrontmost ? initialFront.pid : 0
    runtimeState.preregisterOnSendActive = snap.enabled && snap.mode.usesSendInterceptor
    runtimeState.preregisterEverySendActive = snap.enabled && snap.mode == .everySend
    runtimeState.uiAutomationBusy = localBusy
    runtimeState.isInjecting = false
    stateLock.unlock()

    installObservers()

    stateLock.lock()
    startGeneration &+= 1
    let myGen = startGeneration
    stateLock.unlock()

    let readySem = DispatchSemaphore(value: 0)

    let thread = Thread { [weak self] in
      guard let self = self else {
        readySem.signal()
        return
      }
      autoreleasepool {
        let mask: CGEventMask =
          (1 << CGEventType.keyDown.rawValue)
          | (1 << CGEventType.leftMouseDown.rawValue)
          | (1 << CGEventType.leftMouseUp.rawValue)

        let box = TapCallbackBox(self)
        let retainedBox = Unmanaged.passRetained(box)
        defer { retainedBox.release() }

        guard let tap = CGEvent.tapCreate(
          tap: .cgSessionEventTap,
          place: .headInsertEventTap,
          options: .defaultTap,
          eventsOfInterest: mask,
          callback: sendInterceptorTapCallback,
          userInfo: retainedBox.toOpaque()
        ) else {
          fputs(
            "[\(ts())] [preregister] CGEventTap unavailable (check Accessibility/Input Monitoring); falling back to empty-composer prefill\n",
            stderr
          )
          readySem.signal()
          return
        }

        let rl = CFRunLoopGetCurrent()
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)

        self.stateLock.lock()
        if self.startGeneration != myGen {
          // start() timed out or stop() already ran; tear down immediately so no orphan tap leaks.
          self.stateLock.unlock()
          box.clear()
          CGEvent.tapEnable(tap: tap, enable: false)
          if let src = source {
            CFRunLoopSourceInvalidate(src)
          }
          CFMachPortInvalidate(tap)
          readySem.signal()
          return
        }
        CFRunLoopAddSource(rl, source, .commonModes)
        self.eventTap = tap
        self.runLoopSource = source
        self.tapRunLoop = rl
        self.tapCallbackBox = box
        self.active = true
        let shouldEnable = self.runtimeState.shouldEnableTap
        self.stateLock.unlock()

        CGEvent.tapEnable(tap: tap, enable: shouldEnable)
        fputs(
          "[\(ts())] [preregister] CGEventTap ready on dedicated thread (enabled=\(shouldEnable))\n",
          stderr
        )
        readySem.signal()

        CFRunLoopRun()
      }
    }
    thread.name = "com.gemini-shell-bridge.event-tap"
    thread.qualityOfService = .userInteractive

    stateLock.lock()
    self.tapThread = thread
    stateLock.unlock()

    thread.start()
    let waitRes = readySem.wait(timeout: .now() + 2.0)

    stateLock.lock()
    let createdOk = (waitRes == .success && self.active && self.startGeneration == myGen)
    if !createdOk {
      self.startGeneration &+= 1
    }
    stateLock.unlock()

    if !createdOk {
      stop()
      return false
    }
    return true
  }

  func stop() {
    removeObservers()

    stateLock.lock()
    startGeneration &+= 1
    let tap = eventTap
    let src = runLoopSource
    let rl = tapRunLoop
    let thread = tapThread
    let box = tapCallbackBox
    eventTap = nil
    runLoopSource = nil
    tapRunLoop = nil
    tapThread = nil
    tapCallbackBox = nil
    active = false
    runtimeState.isInjecting = false
    suppressNextLeftMouseUp = false
    suppressLeftMouseUpDeadline = 0
    geometryCache = nil
    lastKnownSendButtonFrame = nil
    stateLock.unlock()

    // Sever weak owner immediately so no in-flight callback can re-enter after stop()/deinit.
    box?.clear()

    guard tap != nil || src != nil || rl != nil else { return }

    let teardown = {
      if let tap = tap {
        CGEvent.tapEnable(tap: tap, enable: false)
      }
      if let src = src, let rl = rl {
        CFRunLoopRemoveSource(rl, src, .commonModes)
        CFRunLoopSourceInvalidate(src)
      } else if let src = src {
        CFRunLoopSourceInvalidate(src)
      }
      if let tap = tap {
        CFMachPortInvalidate(tap)
      }
      if let rl = rl {
        CFRunLoopStop(rl)
      }
    }

    if let rl = rl, thread != Thread.current {
      let doneSem = DispatchSemaphore(value: 0)
      CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
        teardown()
        doneSem.signal()
      }
      CFRunLoopWakeUp(rl)
      if doneSem.wait(timeout: .now() + 1.0) == .timedOut {
        // Force fallback teardown so a stalled tapThread never leaves an active tap or dangling runloop.
        if let tap = tap {
          CGEvent.tapEnable(tap: tap, enable: false)
          CFMachPortInvalidate(tap)
        }
        if let src = src {
          CFRunLoopSourceInvalidate(src)
        }
        CFRunLoopStop(rl)
      }
    } else {
      teardown()
    }
  }

  deinit {
    stop()
  }

  // MARK: - Dynamic Foreground & Config Observers

  private func installObservers() {
    let setup = { [weak self] in
      guard let self = self else { return }
      self.removeObserversLockedOnMain()
      let wsNc = NSWorkspace.shared.notificationCenter

      let actToken = wsNc.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification,
        object: nil,
        queue: .main
      ) { [weak self] note in
        guard let self = self else { return }
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        self.handleFrontmostChange(bundleId: app?.bundleIdentifier, pid: app?.processIdentifier ?? 0)
      }

      let hideToken = wsNc.addObserver(
        forName: NSWorkspace.didHideApplicationNotification,
        object: nil,
        queue: .main
      ) { [weak self] note in
        guard let self = self else { return }
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == "com.google.GeminiMacOS" {
          let front = NSWorkspace.shared.frontmostApplication
          self.handleFrontmostChange(bundleId: front?.bundleIdentifier, pid: front?.processIdentifier ?? 0)
        }
      }

      let termToken = wsNc.addObserver(
        forName: NSWorkspace.didTerminateApplicationNotification,
        object: nil,
        queue: .main
      ) { [weak self] note in
        guard let self = self else { return }
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == "com.google.GeminiMacOS" {
          let front = NSWorkspace.shared.frontmostApplication
          self.handleFrontmostChange(bundleId: front?.bundleIdentifier, pid: front?.processIdentifier ?? 0)
        }
      }

      let cfgToken = NotificationCenter.default.addObserver(
        forName: McpPreregisterStore.configDidChangeNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        self?.refreshConfigAndTapState()
      }

      self.stateLock.lock()
      self.workspaceTokens = [actToken, hideToken, termToken]
      self.configObserverToken = cfgToken
      self.stateLock.unlock()
    }

    if Thread.isMainThread {
      setup()
    } else {
      DispatchQueue.main.sync(execute: setup)
    }
  }

  private func removeObserversLockedOnMain() {
    stateLock.lock()
    let wsTokens = workspaceTokens
    let cfgToken = configObserverToken
    workspaceTokens.removeAll()
    configObserverToken = nil
    stateLock.unlock()

    let wsNc = NSWorkspace.shared.notificationCenter
    for token in wsTokens {
      wsNc.removeObserver(token)
    }
    if let cfgToken = cfgToken {
      NotificationCenter.default.removeObserver(cfgToken)
    }
  }

  private func removeObservers() {
    stateLock.lock()
    let wsTokens = workspaceTokens
    let cfgToken = configObserverToken
    workspaceTokens.removeAll()
    configObserverToken = nil
    stateLock.unlock()

    guard !wsTokens.isEmpty || cfgToken != nil else { return }

    let cleanup = {
      let wsNc = NSWorkspace.shared.notificationCenter
      for token in wsTokens {
        wsNc.removeObserver(token)
      }
      if let cfgToken = cfgToken {
        NotificationCenter.default.removeObserver(cfgToken)
      }
    }
    if Thread.isMainThread {
      cleanup()
    } else {
      DispatchQueue.main.async(execute: cleanup)
    }
  }

  private func handleFrontmostChange(bundleId: String?, pid: pid_t) {
    let isGemini = (bundleId == "com.google.GeminiMacOS" && pid > 0)
    if isGemini && !isExecutableIdentityValid() {
      disablePermanently(reason: "executable_replaced")
      return
    }
    stateLock.lock()
    runtimeState.frontBundleId = bundleId
    runtimeState.geminiFrontmost = isGemini
    runtimeState.frontGeminiPid = isGemini ? pid : 0
    if !isGemini {
      suppressNextLeftMouseUp = false
      suppressLeftMouseUpDeadline = 0
    }
    let shouldEnable = runtimeState.shouldEnableTap
    let tap = eventTap
    let onAct = isGemini ? _onGeminiActivated : nil
    stateLock.unlock()

    if let tap = tap {
      CGEvent.tapEnable(tap: tap, enable: shouldEnable)
    }
    if isGemini {
      onAct?(pid)
    }
  }

  // MARK: - Event Tap Callback (Dedicated .userInteractive Thread — Zero Blocking Syscalls)

  fileprivate func handleEvent(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent
  ) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      stateLock.lock()
      let shouldEnable = runtimeState.shouldEnableTap
      let tap = eventTap
      stateLock.unlock()
      if shouldEnable, let tap = tap {
        CGEvent.tapEnable(tap: tap, enable: true)
        fputs("[\(ts())] [preregister] re-enabled CGEventTap after disable event (\(type.rawValue))\n", stderr)
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .leftMouseUp {
      stateLock.lock()
      let shouldSuppress = suppressNextLeftMouseUp
      let deadline = suppressLeftMouseUpDeadline
      if shouldSuppress {
        suppressNextLeftMouseUp = false
        suppressLeftMouseUpDeadline = 0
      }
      stateLock.unlock()
      if shouldSuppress && CFAbsoluteTimeGetCurrent() < deadline {
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    // Ultra-fast key filtering before taking any lock.
    if type == .keyDown {
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      guard keyCode == Int64(kVK_Return) || keyCode == Int64(kVK_ANSI_KeypadEnter) else {
        return Unmanaged.passUnretained(event)
      }
      if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticReturnTag {
        return Unmanaged.passUnretained(event)
      }
      let disallowedModifiers: CGEventFlags = [.maskShift, .maskCommand, .maskAlternate, .maskControl]
      if !event.flags.intersection(disallowedModifiers).isEmpty {
        return Unmanaged.passUnretained(event)
      }
    } else if type != .leftMouseDown {
      return Unmanaged.passUnretained(event)
    }

    // Pure in-memory state check (<100ns): zero AppKit, zero flock, zero fstat.
    stateLock.lock()
    let state = runtimeState
    let geo = geometryCache
    let lastSendFrame = (lastKnownSendButtonFrame?.pid == state.frontGeminiPid) ? lastKnownSendButtonFrame?.frame : nil
    stateLock.unlock()

    guard state.shouldEnableTap,
          !state.isInjecting,
          !state.uiAutomationBusy,
          state.frontGeminiPid > 0 else {
      return Unmanaged.passUnretained(event)
    }
    let pid = state.frontGeminiPid

    if type == .keyDown {
      // Pure ModelGuard mode (prefill / preregister disabled): zero synchronous AX IPC on Return.
      if !state.preregisterOnSendActive {
        if onUserSentInConversation != nil || onUserSentMessage != nil {
          handleModelGuardOnlyReturnAsync(pid: pid, geo: geo)
        }
        return Unmanaged.passUnretained(event)
      }
      if tryInterceptReturn(pid: pid, geo: geo, everySendActive: state.preregisterEverySendActive) {
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .leftMouseDown {
      let now = CFAbsoluteTimeGetCurrent()
      let modelFrameUsable = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 10.0)
      let hasKnownModelFrame = modelFrameUsable && geo?.modelSelectorFrame != nil
      if hasKnownModelFrame, let mf = geo?.modelSelectorFrame,
         mf.insetBy(dx: -18, dy: -18).contains(event.location) {
        if let onClickModel = onUserClickedModelSelector {
          injectionQueue.async { onClickModel() }
        }
        return Unmanaged.passUnretained(event)
      }
      if !state.preregisterOnSendActive {
        if onUserSentInConversation != nil || onUserSentMessage != nil {
          let cacheFresh = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 3.0)
          let hitSendArea: Bool
          if cacheFresh, let bf = geo?.sendButtonFrame {
            hitSendArea = bf.insetBy(dx: -18, dy: -18).contains(event.location)
          } else if let g = geo, g.pid == pid {
            hitSendArea = isInBroadSubmitHotzone(location: event.location, windowFrame: g.windowFrame, lastSendFrame: lastSendFrame)
          } else {
            hitSendArea = true
          }
          if hitSendArea {
            handleModelGuardOnlyClickAsync(pid: pid, location: event.location, geo: geo)
          }
        }
      } else if tryInterceptSendButtonClick(
        pid: pid,
        location: event.location,
        geo: geo,
        lastSendFrame: lastSendFrame,
        everySendActive: state.preregisterEverySendActive
      ) {
        stateLock.lock()
        suppressNextLeftMouseUp = true
        suppressLeftMouseUpDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        stateLock.unlock()
        return nil
      }
      if !hasKnownModelFrame,
         state.modelGuardActive,
         let onClickModel = onUserClickedModelSelector,
         isClickInModelSelectorHotzone(pid: pid, location: event.location, geo: geo, lastSendFrame: lastSendFrame) {
        let clickLoc = event.location
        injectionQueue.async { [weak self] in
          autoreleasepool {
            guard let self = self else { return }
            if self.isClickOnModelSelector(pid: pid, location: clickLoc) {
              onClickModel()
            }
          }
        }
      }
      return Unmanaged.passUnretained(event)
    }

    return Unmanaged.passUnretained(event)
  }

  private func isClickInModelSelectorHotzone(
    pid: pid_t,
    location: CGPoint,
    geo: SendButtonGeometryCache?,
    lastSendFrame: CGRect?
  ) -> Bool {
    if let lsf = lastSendFrame, lsf.insetBy(dx: -240, dy: -60).contains(location) {
      return true
    }
    guard let g = geo, g.pid == pid else { return true }
    let wf = g.windowFrame
    return location.x >= wf.minX + wf.width * 0.25
      && location.x <= wf.maxX
      && location.y >= wf.minY + wf.height * 0.35
      && location.y <= wf.maxY
  }

  private func isClickOnModelSelector(pid: pid_t, location: CGPoint) -> Bool {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.15)
    var hitEl: AXUIElement?
    guard AXUIElementCopyElementAtPosition(axApp, Float(location.x), Float(location.y), &hitEl) == .success,
          let startEl = hitEl else {
      return false
    }
    var cur: AXUIElement? = startEl
    for _ in 0..<4 {
      guard let node = cur else { break }
      AXUIElementSetMessagingTimeout(node, 0.15)
      let (role, id) = AXSupport.axRoleAndId(node)
      if AgentDispatcher.isModelSelectorElement(node, role: role, id: id) {
        return true
      }
      // If Gemini already opened the model dropdown over the click point, treat menu/popover hits as selector clicks.
      if role == (kAXMenuRole as String) || role == (kAXMenuItemRole as String) || role == "AXPopover" {
        return true
      }
      cur = parentOf(node)
    }
    return false
  }

  private func notifyUserSentMessage(
    pid: pid_t,
    window: AXUIElement,
    composer: AXUIElement,
    convId: String?,
    cachedModelName: String? = nil,
    resolveConvIdDeferred: Bool = false
  ) {
    guard let callback = onUserSentMessage else { return }
    let existingIds: Set<String>? = (!resolveConvIdDeferred && convId == nil)
      ? AXSupport.collectVisibleConversationIds(in: window)
      : nil
    injectionQueue.async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        AXUIElementSetMessagingTimeout(window, 0.2)
        AXUIElementSetMessagingTimeout(composer, 0.2)
        let effectiveConvId = convId ?? (resolveConvIdDeferred ? self.resolveLiveConvId(in: window) : nil)
        let preModel: String?
        if let cached = cachedModelName, !cached.isEmpty {
          preModel = cached
        } else {
          let live = AgentDispatcher.readCurrentModelName(near: composer, in: window)
          preModel = live.isEmpty ? nil : live
        }
        callback(pid, window, effectiveConvId, preModel, effectiveConvId == nil ? existingIds : nil)
      }
    }
  }

  /// Pure ModelGuard mode (`!preregisterOnSendActive`): Return passes through immediately with 0ms
  /// synchronous AX IPC; composer check & ModelGuard notification run asynchronously on `injectionQueue`.
  private func handleModelGuardOnlyReturnAsync(pid: pid_t, geo: SendButtonGeometryCache?) {
    let now = CFAbsoluteTimeGetCurrent()
    let cacheFresh = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 3.0)
    let cachedConvId = cacheFresh ? geo?.activeConvId : nil
    let cachedModel = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 10.0) ? geo?.cachedModelName : nil
    injectionQueue.async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.12)
        var focusedRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRaw) == .success,
              let focusedObj = focusedRaw,
              CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
          return
        }
        let focused = unsafeBitCast(focusedObj, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, 0.12)
        guard AXSupport.axRole(focused) == (kAXTextAreaRole as String) else { return }
        let desc = attr(focused, kAXDescriptionAttribute)
        guard self.shouldInterceptComposer(desc: desc), !self.hasActiveMarkedText(focused) else { return }
        guard let window = self.enclosingWindow(of: focused, fallbackApp: axApp) else { return }
        AXUIElementSetMessagingTimeout(window, 0.15)
        let draft = attr(focused, kAXValueAttribute)
        if !draft.isEmpty && self.hasOpenAutocompletePopover(in: window, composer: focused, draft: draft) {
          return
        }
        let isNewChat = isNewTaskComposerDescription(desc)
        let convId: String? = isNewChat ? nil : (cachedConvId ?? self.resolveLiveConvId(in: window))
        if let cid = convId {
          self.onUserSentInConversation?(cid)
        }
        if let callback = self.onUserSentMessage {
          let existingIds: Set<String>? = convId == nil ? AXSupport.collectVisibleConversationIds(in: window) : nil
          let preModel: String?
          if let cached = cachedModel, !cached.isEmpty {
            preModel = cached
          } else {
            let live = AgentDispatcher.readCurrentModelName(near: focused, in: window)
            preModel = live.isEmpty ? nil : live
          }
          callback(pid, window, convId, preModel, existingIds)
        }
      }
    }
  }

  /// Pure ModelGuard mode (`!preregisterOnSendActive`): Submit click passes through immediately with 0ms
  /// synchronous AX IPC; hit verification & ModelGuard notification run asynchronously on `injectionQueue`.
  private func handleModelGuardOnlyClickAsync(pid: pid_t, location: CGPoint, geo: SendButtonGeometryCache?) {
    let now = CFAbsoluteTimeGetCurrent()
    let cacheFresh = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 3.0)
    let cachedConvId = cacheFresh ? geo?.activeConvId : nil
    let cachedModel = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 10.0) ? geo?.cachedModelName : nil
    injectionQueue.async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.12)
        var hitEl: AXUIElement?
        guard AXUIElementCopyElementAtPosition(axApp, Float(location.x), Float(location.y), &hitEl) == .success,
              let startEl = hitEl,
              let sendBtn = self.findEnclosingSendButton(from: startEl),
              let window = self.enclosingWindow(of: sendBtn, fallbackApp: axApp) else {
          return
        }
        AXUIElementSetMessagingTimeout(window, 0.15)
        let composerAndDesc = self.findActiveComposer(in: window)
        let isNewChat = composerAndDesc.map { isNewTaskComposerDescription($0.1) } ?? false
        let convId: String? = isNewChat ? nil : (cachedConvId ?? self.resolveLiveConvId(in: window))
        if let cid = convId {
          self.onUserSentInConversation?(cid)
        }
        if let callback = self.onUserSentMessage {
          let existingIds: Set<String>? = convId == nil ? AXSupport.collectVisibleConversationIds(in: window) : nil
          let preModel: String?
          if let cached = cachedModel, !cached.isEmpty {
            preModel = cached
          } else if let composer = composerAndDesc?.0 {
            let live = AgentDispatcher.readCurrentModelName(near: composer, in: window)
            preModel = live.isEmpty ? nil : live
          } else {
            preModel = nil
          }
          callback(pid, window, convId, preModel, existingIds)
        }
      }
    }
  }

  // MARK: - Return Key Interception (Fast-Path + 60ms Timeout)

  private func tryInterceptReturn(
    pid: pid_t,
    geo: SendButtonGeometryCache?,
    everySendActive: Bool
  ) -> Bool {
    let now = CFAbsoluteTimeGetCurrent()
    let cacheFresh = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 3.0)
    let cachedModel = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 10.0) ? geo?.cachedModelName : nil

    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.06)

    var focusedRaw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRaw) == .success,
          let focusedObj = focusedRaw,
          CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
      return false
    }
    let focused = unsafeBitCast(focusedObj, to: AXUIElement.self)
    AXUIElementSetMessagingTimeout(focused, 0.06)
    guard AXSupport.axRole(focused) == (kAXTextAreaRole as String) else {
      return false
    }

    let desc = attr(focused, kAXDescriptionAttribute)
    guard shouldInterceptComposer(desc: desc) else {
      return false
    }

    // Never hijack Return while IME (Chinese/Japanese/Korean) has active marked composition text.
    if hasActiveMarkedText(focused) {
      return false
    }

    let draft = attr(focused, kAXValueAttribute)
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return false
    }

    guard let window = enclosingWindow(of: focused, fallbackApp: axApp) else {
      return false
    }
    AXUIElementSetMessagingTimeout(window, 0.06)

    // Never hijack Return while an @mention / skill autocomplete popover is open (budget <= 80 nodes).
    if hasOpenAutocompletePopover(in: window, composer: focused, draft: draft) {
      return false
    }

    let isNewChat = isNewTaskComposerDescription(desc)
    let liveConvId: String?
    let resolveConvIdDeferred: Bool
    if isNewChat {
      liveConvId = nil
      resolveConvIdDeferred = false
    } else if everySendActive {
      // In `every_send` mode, injection depends only on the draft text, not per-conv epoch history.
      // Skip the synchronous sidebar AX scan on the Return critical path; reuse fresh cache or resolve after send.
      liveConvId = cacheFresh ? geo?.activeConvId : nil
      resolveConvIdDeferred = (liveConvId == nil)
    } else {
      // In `on_send` mode, confirm live conversation identity so a <3s chat switch never skips injection.
      liveConvId = resolveLiveConvId(in: window)
      resolveConvIdDeferred = false
    }

    // Fast path for `on_send` ONLY after confirming focused composer, no IME/popover, and unchanged live convId.
    if !everySendActive, cacheFresh, let g = geo, let cid = liveConvId, cid == g.activeConvId, !g.needsInjectionForActiveConv {
      if onUserSentInConversation != nil || onUserSentMessage != nil {
        let sendEnabled: Bool
        if g.sendButtonEnabled {
          sendEnabled = true
        } else if let cachedBtn = g.sendButtonElement, AXSupport.axEnabled(cachedBtn) {
          sendEnabled = true
        } else if let bf = g.sendButtonFrame, let ptBtn = findSendButtonAtPoint(pid: pid, frame: bf), AXSupport.axEnabled(ptBtn) {
          sendEnabled = true
        } else if let btn = findSendButton(in: window, maxNodes: 140) {
          sendEnabled = AXSupport.axEnabled(btn)
        } else {
          sendEnabled = false
        }
        if sendEnabled {
          if let onSent = onUserSentInConversation {
            injectionQueue.async { onSent(cid) }
          }
          notifyUserSentMessage(pid: pid, window: window, composer: focused, convId: cid, cachedModelName: cachedModel)
        }
      }
      return false
    }

    // Do NOT gate Return interception on `findSendButton` / `axEnabled`: rapid back-to-back sends
    // or queuing a message while Gemini is replying have no enabled `send_button`, yet Return still sends.
    let cachedBtn = (geo?.pid == pid) ? geo?.sendButtonElement : nil

    return dispatchSilentInjection(
      pid: pid,
      window: window,
      composer: focused,
      sendButton: cachedBtn,
      geo: geo,
      cachedConvId: liveConvId,
      useCachedConvId: true,
      resolveConvIdDeferred: resolveConvIdDeferred,
      draft: draft,
      trigger: "return"
    )
  }

  // MARK: - Submit Button Click Interception (Zero-IPC Hit-Rect Fast Path, No 260-Node BFS)

  private func isInBroadSubmitHotzone(
    location: CGPoint,
    windowFrame wf: CGRect,
    lastSendFrame: CGRect?
  ) -> Bool {
    if let lsf = lastSendFrame, lsf.insetBy(dx: -48, dy: -48).contains(location) {
      return true
    }
    // Widescreen centered composers & mid-height new-chat composers sit in the right 75% x lower 65%.
    return location.x >= wf.minX + wf.width * 0.25
      && location.x <= wf.maxX
      && location.y >= wf.minY + wf.height * 0.35
      && location.y <= wf.maxY
  }

  private func tryInterceptSendButtonClick(
    pid: pid_t,
    location: CGPoint,
    geo: SendButtonGeometryCache?,
    lastSendFrame: CGRect?,
    everySendActive: Bool
  ) -> Bool {
    let now = CFAbsoluteTimeGetCurrent()
    let cacheFresh = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 3.0)

    if cacheFresh, let g = geo, let bf = g.sendButtonFrame {
      // 99%+ of clicks outside send_button exit here with 0 AX IPC.
      // Never skip on cached sendButtonEnabled == false; confirm live state via 50ms probe if hit.
      guard bf.insetBy(dx: -18, dy: -18).contains(location) else {
        return false
      }
    } else if let g = geo, g.pid == pid {
      // Cache expired (>3s) OR sendButtonFrame == nil: fall back to expanded last frame / broad hotzone + 50ms probe.
      guard isInBroadSubmitHotzone(location: location, windowFrame: g.windowFrame, lastSendFrame: lastSendFrame) else {
        return false
      }
    }

    // Single short-timeout (50ms) point probe to confirm click hit send_button (Step 2 260-node BFS deleted).
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.05)

    var hitEl: AXUIElement?
    guard AXUIElementCopyElementAtPosition(axApp, Float(location.x), Float(location.y), &hitEl) == .success,
          let startEl = hitEl else {
      return false
    }
    AXUIElementSetMessagingTimeout(startEl, 0.05)

    guard let sendBtn = findEnclosingSendButton(from: startEl),
          AXSupport.axEnabled(sendBtn),
          let window = enclosingWindow(of: sendBtn, fallbackApp: axApp) else {
      return false
    }
    AXUIElementSetMessagingTimeout(window, 0.06)

    guard let (composer, desc) = findActiveComposer(in: window) else {
      return false
    }
    AXUIElementSetMessagingTimeout(composer, 0.06)
    guard shouldInterceptComposer(desc: desc) else {
      return false
    }

    let draft = attr(composer, kAXValueAttribute)
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return false
    }

    let isNewChat = isNewTaskComposerDescription(desc)
    let cachedConvId: String?
    let useCachedConvId: Bool
    let resolveConvIdDeferred: Bool
    if isNewChat {
      cachedConvId = nil
      useCachedConvId = true
      resolveConvIdDeferred = false
    } else if everySendActive {
      cachedConvId = cacheFresh ? geo?.activeConvId : nil
      useCachedConvId = true
      resolveConvIdDeferred = (cachedConvId == nil)
    } else {
      cachedConvId = nil
      useCachedConvId = false
      resolveConvIdDeferred = false
    }

    return dispatchSilentInjection(
      pid: pid,
      window: window,
      composer: composer,
      sendButton: sendBtn,
      geo: geo,
      cachedConvId: cachedConvId,
      useCachedConvId: useCachedConvId,
      resolveConvIdDeferred: resolveConvIdDeferred,
      draft: draft,
      trigger: "click"
    )
  }

  // MARK: - Shared Injection & Accounting (Runs on Dedicated Serial injectionQueue)

  private func dispatchSilentInjection(
    pid: pid_t,
    window: AXUIElement,
    composer: AXUIElement,
    sendButton: AXUIElement?,
    geo: SendButtonGeometryCache?,
    cachedConvId: String?,
    useCachedConvId: Bool,
    resolveConvIdDeferred: Bool,
    draft: String,
    trigger: String
  ) -> Bool {
    // Only check cross-process lock file on actual confirmed send interception.
    if UiAutomationLock.shared.isBusy() {
      return false
    }

    let convId: String? = useCachedConvId ? cachedConvId : resolveLiveConvId(in: window)
    let eval = store.evaluate(conversationId: convId, draftText: draft)

    let now = CFAbsoluteTimeGetCurrent()
    let cachedModel = (geo != nil && geo!.pid == pid && (now - geo!.updatedAt) < 10.0) ? geo?.cachedModelName : nil
    let geoSendFrame = (geo != nil && geo!.pid == pid) ? geo?.sendButtonFrame : nil
    let geoSendElement = (geo != nil && geo!.pid == pid) ? geo?.sendButtonElement : nil

    if eval.missing.isEmpty {
      notifyUserSentMessage(
        pid: pid,
        window: window,
        composer: composer,
        convId: convId,
        cachedModelName: cachedModel,
        resolveConvIdDeferred: resolveConvIdDeferred
      )
      if !eval.manualMatches.isEmpty || convId != nil || resolveConvIdDeferred {
        let manualMatches = eval.manualMatches
        injectionQueue.async { [weak self] in
          guard let self = self else { return }
          autoreleasepool {
            let effectiveConvId = convId ?? (resolveConvIdDeferred ? self.resolveLiveConvId(in: window) : nil)
            if let cid = effectiveConvId {
              self.onUserSentInConversation?(cid)
              if !manualMatches.isEmpty {
                self.store.markInjected(conversationId: cid, entries: manualMatches)
                self.markCacheSatisfiedIfMatching(pid: pid, convId: cid)
                fputs(
                  "[\(ts())] [preregister] recorded manual mention(s) conv=\(cid) mcps=[\(manualMatches.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", "))]\n",
                  stderr
                )
              }
            } else if !manualMatches.isEmpty {
              let existingIds = AXSupport.collectVisibleConversationIds(in: window)
              self.scheduleNewConversationAccounting(
                pid: pid,
                window: window,
                existingIds: existingIds,
                entries: manualMatches
              )
            }
          }
        }
      }
      return false
    }

    // Prepend `@MCP ` at the start and place the caret at the end (behind the user's text)
    // so Gemini's @mention autocomplete popover is never triggered.
    let updatedDraft = store.formatPrefix(for: eval.missing) + draft
    let allEntriesToRecord = eval.missing + eval.manualMatches

    stateLock.lock()
    runtimeState.isInjecting = true
    stateLock.unlock()

    injectionQueue.async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        AXUIElementSetMessagingTimeout(composer, 0.25)
        AXUIElementSetMessagingTimeout(window, 0.25)

        let existingIdsBeforeSend: Set<String> = (!resolveConvIdDeferred && convId == nil)
          ? AXSupport.collectVisibleConversationIds(in: window)
          : []
        let preSendModel: String? = (cachedModel?.isEmpty == false) ? cachedModel : nil

        let setErr = AXUIElementSetAttributeValue(
          composer,
          kAXValueAttribute as CFString,
          updatedDraft as CFTypeRef
        )
        if setErr == .success {
          var endRange = CFRange(location: updatedDraft.utf16.count, length: 0)
          if let endVal = AXValueCreate(.cfRange, &endRange) {
            _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, endVal)
          }
        } else {
          fputs("[\(ts())] [preregister] failed to set composer AXValue err=\(setErr.rawValue); sending original\n", stderr)
        }

        // Fast path for Return: post a tagged synthetic Return directly to Gemini's PID.
        // Zero send_button AX BFS, zero -25202 stale handle retries, works even while queuing.
        if trigger == "return" {
          self.postSyntheticReturn(pid: pid)
          self.setInjecting(false)
          let mcpSummary = eval.missing.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", ")
          fputs(
            "[\(ts())] [preregister] trigger=return conv=\(convId ?? "<new-chat>") injected=[\(mcpSummary)] via=synthetic_return set_err=\(setErr.rawValue)\n",
            stderr
          )
          if setErr == .success {
            self.recordPostSendAsync(
              pid: pid,
              window: window,
              composer: composer,
              convId: convId,
              resolveConvIdDeferred: resolveConvIdDeferred,
              preSendModel: preSendModel,
              existingIdsBeforeSend: existingIdsBeforeSend,
              allEntriesToRecord: allEntriesToRecord
            )
          }
          return
        }

        let initialBtn = sendButton
          ?? geoSendElement
          ?? geoSendFrame.flatMap { self.findSendButtonAtPoint(pid: pid, frame: $0) }
          ?? self.findSendButton(in: window, maxNodes: 140)

        guard setErr == .success else {
          let sentOriginal = initialBtn.map { AXSupport.press($0) } ?? false
          self.setInjecting(false)
          if sentOriginal {
            self.recordPostSendAsync(
              pid: pid,
              window: window,
              composer: composer,
              convId: convId,
              resolveConvIdDeferred: resolveConvIdDeferred,
              preSendModel: preSendModel,
              existingIdsBeforeSend: existingIdsBeforeSend,
              allEntriesToRecord: []
            )
          }
          return
        }

        self.pressSendButtonAsync(
          pid: pid,
          window: window,
          composer: composer,
          initialButton: initialBtn,
          geoSendFrame: geoSendFrame,
          convId: convId,
          resolveConvIdDeferred: resolveConvIdDeferred,
          preSendModel: preSendModel,
          existingIdsBeforeSend: existingIdsBeforeSend,
          missing: eval.missing,
          allEntriesToRecord: allEntriesToRecord,
          trigger: trigger,
          attempt: 0
        )
      }
    }

    return true
  }

  private func setInjecting(_ value: Bool) {
    stateLock.lock()
    runtimeState.isInjecting = value
    stateLock.unlock()
  }

  private func markCacheSatisfiedIfMatching(pid: pid_t, convId: String) {
    let stillNeeds = store.needsInjection(conversationId: convId)
    stateLock.lock()
    if let g = geometryCache, g.pid == pid, g.activeConvId == convId {
      geometryCache = SendButtonGeometryCache(
        pid: g.pid,
        windowFrame: g.windowFrame,
        sendButtonFrame: g.sendButtonFrame,
        sendButtonElement: g.sendButtonElement,
        sendButtonEnabled: g.sendButtonEnabled,
        modelSelectorFrame: g.modelSelectorFrame,
        cachedModelName: g.cachedModelName,
        activeConvId: g.activeConvId,
        needsInjectionForActiveConv: stillNeeds,
        updatedAt: CFAbsoluteTimeGetCurrent()
      )
    }
    stateLock.unlock()
  }

  /// Non-blocking retry loop on `injectionQueue` so neither `tapThread` nor `CFRunLoopGetMain()` is stalled.
  private func pressSendButtonAsync(
    pid: pid_t,
    window: AXUIElement,
    composer: AXUIElement,
    initialButton: AXUIElement?,
    geoSendFrame: CGRect?,
    convId: String?,
    resolveConvIdDeferred: Bool,
    preSendModel: String?,
    existingIdsBeforeSend: Set<String>,
    missing: [McpPreregisterEntry],
    allEntriesToRecord: [McpPreregisterEntry],
    trigger: String,
    attempt: Int
  ) {
    let maxAttempts = 10
    let readyBtn: AXUIElement?
    if let initBtn = initialButton, AXSupport.axEnabled(initBtn) {
      readyBtn = initBtn
    } else if let bf = geoSendFrame, let ptBtn = findSendButtonAtPoint(pid: pid, frame: bf), AXSupport.axEnabled(ptBtn) {
      readyBtn = ptBtn
    } else if let fresh = findSendButton(in: window, maxNodes: 140), AXSupport.axEnabled(fresh) {
      readyBtn = fresh
    } else {
      readyBtn = nil
    }

    if readyBtn == nil && attempt < maxAttempts {
      injectionQueue.asyncAfter(deadline: .now() + 0.035) { [weak self] in
        autoreleasepool {
          self?.pressSendButtonAsync(
            pid: pid,
            window: window,
            composer: composer,
            initialButton: initialButton,
            geoSendFrame: geoSendFrame,
            convId: convId,
            resolveConvIdDeferred: resolveConvIdDeferred,
            preSendModel: preSendModel,
            existingIdsBeforeSend: existingIdsBeforeSend,
            missing: missing,
            allEntriesToRecord: allEntriesToRecord,
            trigger: trigger,
            attempt: attempt + 1
          )
        }
      }
      return
    }

    let mcpSummary = missing.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", ")
    var pressErr: AXError = .failure
    var usedSyntheticReturn = false

    if let targetBtn = readyBtn ?? initialButton {
      AXUIElementSetMessagingTimeout(targetBtn, 0.25)
      pressErr = AXUIElementPerformAction(targetBtn, kAXPressAction as CFString)

      // Auto-recover from stale AXUIElement (-25202 kAXErrorInvalidUIElement / -25204 kAXErrorCannotComplete)
      // caused by SwiftUI recreating the composer/send button after text insertion.
      if pressErr.rawValue == -25202 || pressErr.rawValue == -25204 {
        let relocated = geoSendFrame.flatMap { findSendButtonAtPoint(pid: pid, frame: $0) }
          ?? findSendButton(in: window, maxNodes: 140)
        if let fresh = relocated {
          AXUIElementSetMessagingTimeout(fresh, 0.25)
          let retryErr = AXUIElementPerformAction(fresh, kAXPressAction as CFString)
          fputs(
            "[\(ts())] [preregister] trigger=\(trigger) conv=\(convId ?? "<new-chat>") stale_btn_retry prev_err=\(pressErr.rawValue) retry_err=\(retryErr.rawValue)\n",
            stderr
          )
          pressErr = retryErr
        }
      }
    }

    let hardFailure = pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205
    if hardFailure && trigger == "return" {
      postSyntheticReturn(pid: pid)
      usedSyntheticReturn = true
    }

    setInjecting(false)

    fputs(
      "[\(ts())] [preregister] trigger=\(trigger) conv=\(convId ?? "<new-chat>") injected=[\(mcpSummary)] press_err=\(pressErr.rawValue)\(usedSyntheticReturn ? " fallback=synthetic_return" : "")\n",
      stderr
    )

    if hardFailure && !usedSyntheticReturn {
      return
    }

    if pressErr == .success {
      recordPostSendAsync(
        pid: pid,
        window: window,
        composer: composer,
        convId: convId,
        resolveConvIdDeferred: resolveConvIdDeferred,
        preSendModel: preSendModel,
        existingIdsBeforeSend: existingIdsBeforeSend,
        allEntriesToRecord: allEntriesToRecord
      )
    } else {
      injectionQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
        guard let self = self else { return }
        autoreleasepool {
          let remaining = attr(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
          if remaining.isEmpty {
            self.recordPostSendAsync(
              pid: pid,
              window: window,
              composer: composer,
              convId: convId,
              resolveConvIdDeferred: resolveConvIdDeferred,
              preSendModel: preSendModel,
              existingIdsBeforeSend: existingIdsBeforeSend,
              allEntriesToRecord: allEntriesToRecord
            )
          }
        }
      }
    }
  }

  /// Offloads post-send model-guard & epoch accounting off `injectionQueue` so rapid back-to-back
  /// sends are never blocked by `readCurrentModelName` (~1-2s AX scan).
  private func recordPostSendAsync(
    pid: pid_t,
    window: AXUIElement,
    composer: AXUIElement,
    convId: String?,
    resolveConvIdDeferred: Bool,
    preSendModel: String?,
    existingIdsBeforeSend: Set<String>,
    allEntriesToRecord: [McpPreregisterEntry]
  ) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self = self else { return }
      autoreleasepool {
        AXUIElementSetMessagingTimeout(window, 0.25)
        AXUIElementSetMessagingTimeout(composer, 0.25)
        let effectiveConvId = convId ?? (resolveConvIdDeferred ? self.resolveLiveConvId(in: window) : nil)
        let effectiveModel: String?
        if let m = preSendModel, !m.isEmpty {
          effectiveModel = m
        } else {
          let live = AgentDispatcher.readCurrentModelName(near: composer, in: window)
          effectiveModel = live.isEmpty ? nil : live
        }
        self.onUserSentMessage?(pid, window, effectiveConvId, effectiveModel, effectiveConvId == nil ? existingIdsBeforeSend : nil)
        if let cid = effectiveConvId {
          self.onUserSentInConversation?(cid)
          if !allEntriesToRecord.isEmpty {
            self.store.markInjected(conversationId: cid, entries: allEntriesToRecord)
            self.markCacheSatisfiedIfMatching(pid: pid, convId: cid)
          }
        } else if !allEntriesToRecord.isEmpty {
          self.scheduleNewConversationAccounting(
            pid: pid,
            window: window,
            existingIds: existingIdsBeforeSend,
            entries: allEntriesToRecord
          )
        }
      }
    }
  }

  /// After sending the first message in a brand-new chat, poll the exact target `window` for a newly
  /// created sidebar conversation ID that was NOT present in `existingIds` before send.
  private func scheduleNewConversationAccounting(
    pid: pid_t,
    window: AXUIElement,
    existingIds: Set<String>,
    entries: [McpPreregisterEntry]
  ) {
    let delays: [TimeInterval] = [0.8, 1.8, 3.2]
    var recorded = false
    for delay in delays {
      injectionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self = self, !recorded else { return }
        autoreleasepool {
          AXUIElementSetMessagingTimeout(window, 0.25)
          let view = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
          if case .conversation(let newId) = view, !existingIds.contains(newId) {
            recorded = true
            self.store.markInjected(conversationId: newId, entries: entries)
            self.markCacheSatisfiedIfMatching(pid: pid, convId: newId)
            fputs(
              "[\(ts())] [preregister] bound new conv=\(newId) mcps=[\(entries.map { "\($0.name):v\($0.epoch)" }.joined(separator: ", "))]\n",
              stderr
            )
          }
        }
      }
    }
  }

  // MARK: - AX Helpers

  private func resolveLiveConvId(in window: AXUIElement) -> String? {
    switch AXSupport.captureActiveViewWithoutTogglingSidebar(window: window) {
    case .conversation(let id):
      return id
    case .newChat, .connectors, .unknown:
      return nil
    }
  }

  /// Fast partial append using `kAXSelectedTextRangeAttribute` (end of text) + `kAXSelectedTextAttribute`
  /// so Gemini's NSTextView does not redraw the entire buffer. Falls back to `kAXValueAttribute` if unsupported.
  private func appendMentionsToComposer(
    _ composer: AXUIElement,
    draft: String,
    suffix: String,
    fullUpdatedDraft: String
  ) -> Bool {
    var charCountRaw: CFTypeRef?
    let endLoc: Int
    if AXUIElementCopyAttributeValue(composer, kAXNumberOfCharactersAttribute as CFString, &charCountRaw) == .success,
       let num = charCountRaw as? NSNumber,
       num.intValue >= 0 {
      endLoc = num.intValue
    } else {
      endLoc = draft.utf16.count
    }

    var endRange = CFRange(location: endLoc, length: 0)
    if let rangeVal = AXValueCreate(.cfRange, &endRange),
       AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, rangeVal) == .success,
       AXUIElementSetAttributeValue(composer, kAXSelectedTextAttribute as CFString, suffix as CFTypeRef) == .success {
      // Immediately park caret at index 0 so Gemini's @mention autocomplete popover does not open.
      var zeroRange = CFRange(location: 0, length: 0)
      if let zeroVal = AXValueCreate(.cfRange, &zeroRange) {
        _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, zeroVal)
      }
      var afterCountRaw: CFTypeRef?
      if AXUIElementCopyAttributeValue(composer, kAXNumberOfCharactersAttribute as CFString, &afterCountRaw) == .success,
         let afterNum = afterCountRaw as? NSNumber,
         afterNum.intValue > endLoc {
        return true
      }
    }

    let setErr = AXUIElementSetAttributeValue(
      composer,
      kAXValueAttribute as CFString,
      fullUpdatedDraft as CFTypeRef
    )
    if setErr != .success {
      fputs("[\(ts())] [preregister] failed to set composer AXValue err=\(setErr.rawValue); sending original\n", stderr)
      return false
    }
    var zeroRange = CFRange(location: 0, length: 0)
    if let zeroVal = AXValueCreate(.cfRange, &zeroRange) {
      _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, zeroVal)
    }
    return true
  }

  /// O(1) send button lookup using the last known screen rect instead of an AX tree BFS.
  private func findSendButtonAtPoint(pid: pid_t, frame: CGRect) -> AXUIElement? {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.08)
    var hitEl: AXUIElement?
    guard AXUIElementCopyElementAtPosition(axApp, Float(frame.midX), Float(frame.midY), &hitEl) == .success,
          let startEl = hitEl else {
      return nil
    }
    return findEnclosingSendButton(from: startEl)
  }

  /// Posts a tagged synthetic Return key press directly to Gemini's PID; `handleEvent` recognizes
  /// `syntheticReturnTag` and passes it straight through without re-intercepting.
  private func postSyntheticReturn(pid: pid_t) {
    guard let src = CGEventSource(stateID: .hidSystemState),
          let keyDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else {
      return
    }
    keyDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticReturnTag)
    keyUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticReturnTag)
    keyDown.postToPid(pid)
    keyUp.postToPid(pid)
  }

  private func shouldInterceptComposer(desc: String) -> Bool {
    if isNewTaskComposerDescription(desc) { return true }
    let low = desc.lowercased()
    return desc.contains("接下来做什么")
      || desc.contains("下一步做什么")
      || low.contains("what's next")
  }

  private func hasActiveMarkedText(_ element: AXUIElement) -> Bool {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, "AXMarkedTextRange" as CFString, &val)
    guard err == .success, let raw = val else { return false }
    if CFGetTypeID(raw) == AXValueGetTypeID() {
      let axVal = unsafeBitCast(raw, to: AXValue.self)
      var range = CFRange(location: 0, length: 0)
      if AXValueGetType(axVal) == .cfRange, AXValueGetValue(axVal, .cfRange, &range) {
        return range.length > 0
      }
    }
    return false
  }

  private func hasOpenAutocompletePopover(
    in window: AXUIElement,
    composer: AXUIElement,
    draft: String
  ) -> Bool {
    guard draft.contains("@") else { return false }

    let prefixBeforeCaret: String = {
      var selRaw: CFTypeRef?
      if AXUIElementCopyAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, &selRaw) == .success,
         let raw = selRaw,
         CFGetTypeID(raw) == AXValueGetTypeID() {
        let axVal = unsafeBitCast(raw, to: AXValue.self)
        var range = CFRange(location: 0, length: 0)
        if AXValueGetType(axVal) == .cfRange, AXValueGetValue(axVal, .cfRange, &range) {
          let utf16 = draft.utf16
          let caret = max(0, min(range.location, utf16.count))
          let startOffset = max(0, caret - 40)
          let startIdx = utf16.index(utf16.startIndex, offsetBy: startOffset)
          let endIdx = utf16.index(utf16.startIndex, offsetBy: caret)
          if let s = String(utf16[startIdx..<endIdx]) {
            return s
          }
        }
      }
      return String(draft.suffix(40))
    }()

    guard let lastAt = prefixBeforeCaret.lastIndex(of: "@") else { return false }
    let afterAt = prefixBeforeCaret[prefixBeforeCaret.index(after: lastAt)...]
    guard !afterAt.contains("\n"), afterAt.count <= 28, !afterAt.contains("  ") else { return false }

    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 80, matching: { el in
      let role = AXSupport.axRole(el)
      return role == "AXPopover" || role == "AXMenu"
    }) != nil
  }

  private func findEnclosingSendButton(from el: AXUIElement) -> AXUIElement? {
    var cur: AXUIElement? = el
    for _ in 0..<4 {
      guard let node = cur else { break }
      AXUIElementSetMessagingTimeout(node, 0.05)
      if AXSupport.axId(node) == "send_button" { return node }
      if AXSupport.axRole(node) == (kAXButtonRole as String) {
        let desc = attr(node, kAXDescriptionAttribute)
        let title = attr(node, kAXTitleAttribute)
        if desc == "提交" || title == "提交" || desc.lowercased() == "submit" || title.lowercased() == "submit" {
          return node
        }
      }
      cur = parentOf(node)
    }
    return nil
  }

  private func enclosingWindow(of el: AXUIElement, fallbackApp: AXUIElement) -> AXUIElement? {
    var winRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRaw) == .success,
       let obj = winRaw,
       CFGetTypeID(obj) == AXUIElementGetTypeID() {
      return unsafeBitCast(obj, to: AXUIElement.self)
    }
    var winsRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(fallbackApp, kAXWindowsAttribute as CFString, &winsRaw) == .success,
       let wins = winsRaw as? [AXUIElement],
       let first = wins.first {
      return first
    }
    return nil
  }

  private func findSendButton(in window: AXUIElement, maxNodes: Int = 200) -> AXUIElement? {
    AXSupport.findInChatAreaPruned(in: window, maxNodes: maxNodes, matching: { el in
      AXSupport.axId(el) == "send_button"
    })
  }

  private func findActiveComposer(in window: AXUIElement) -> (AXUIElement, String)? {
    guard let el = AXSupport.findInChatAreaPruned(in: window, maxNodes: 160, matching: { node in
      guard AXSupport.axRole(node) == (kAXTextAreaRole as String) else { return false }
      return isComposerDescription(attr(node, kAXDescriptionAttribute))
    }) else {
      return nil
    }
    return (el, attr(el, kAXDescriptionAttribute))
  }
}

private final class TapCallbackBox {
  private let lock = NSLock()
  private weak var owner: SendInterceptor?

  init(_ owner: SendInterceptor) {
    self.owner = owner
  }

  func load() -> SendInterceptor? {
    lock.lock()
    defer { lock.unlock() }
    return owner
  }

  func clear() {
    lock.lock()
    owner = nil
    lock.unlock()
  }
}

private func sendInterceptorTapCallback(
  proxy: CGEventTapProxy,
  type: CGEventType,
  event: CGEvent,
  userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  guard let userInfo = userInfo else {
    return Unmanaged.passUnretained(event)
  }
  let box = Unmanaged<TapCallbackBox>.fromOpaque(userInfo).takeUnretainedValue()
  guard let interceptor = box.load() else {
    return Unmanaged.passUnretained(event)
  }
  return interceptor.handleEvent(proxy: proxy, type: type, event: event)
}
