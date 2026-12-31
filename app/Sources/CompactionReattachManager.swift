import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// MARK: - Compaction-Proof MCP Auto-Reattach Manager

/// Consumes `/tmp/gemini-shell-bridge-<uid>/reattach.json` written by `gsb-reattach`
/// after context compaction drops MCP tool declarations, invalidates per-conversation
/// pre-registration cache, and sends a lightweight continuation message with enabled `@MCP`
/// mentions to the exact `sidebar.conversation.c_...` conversation.
///
/// Key invariants:
/// - Exact conversation targeting only (never guesses or broadcasts to active chat).
/// - No fixed per-session total cap: uses a result-based consecutive-failure circuit breaker
///   that resets whenever `bridge_helper.py` records any normal `shell.exec` / `shell.write`.
/// - Waits until the target conversation finishes generating (`idle`) before sending so Gemini
///   opens a fresh turn (mid-turn steers cannot mount previously unmounted MCP extensions).
/// - Never touches drafts containing attachment chips/images (invalidates cache + notifies only).
/// - Never interrupts the user if they are actively editing the target conversation's draft.
/// - For background target conversations with a plain-text draft, saves & restores the draft.
final class CompactionReattachManager {
  static let shared = CompactionReattachManager()

  private static let localBridgeMcpName = "Gemini Shell Bridge"
  private static let maxRequestBytes: Int64 = 16 * 1024
  private static let maxRequestAgeSeconds: TimeInterval = 90.0
  private static let rapidTriggerWindowSeconds: TimeInterval = 30.0
  private static let rapidCooldownSeconds: TimeInterval = 180.0
  private static let unrecoveredLimit: Int = 2
  private static let unrecoveredCooldownSeconds: TimeInterval = 300.0
  private static let activeTypingGraceSeconds: TimeInterval = 3.0
  private static let deferredLogThrottleSeconds: TimeInterval = 15.0
  private static let maxDeferredRequests: Int = 8
  private static let retryBackoffSeconds: TimeInterval = 1.5
  private static let turnInFlightRetryBackoffSeconds: TimeInterval = 0.5
  private static let backgroundTurnInFlightRetryBackoffSeconds: TimeInterval = 2.5
  private static let turnIdleSettleUsec: useconds_t = 350_000
  private static let fallbackStateTtlSeconds: TimeInterval = 86400.0
  private static let reattachAttentionTtlSeconds: TimeInterval = 1800.0

  enum FallbackPrefillOutcome {
    case injected
    case alreadyPresent
    case deferred
  }

  private struct ReattachRequest: Decodable {
    let req_id: String?
    let conv_id: String
    let raw_conv_id: String?
    let ts: Double?
    let pid: Int?
    let source: String?
  }

  private struct ReattachResultPayload: Encodable {
    let req_id: String
    let conv_id: String
    let status: String
    let reason: String
    let ts: Int
  }

  private struct DeferredRequest {
    let reqId: String?
    let convId: String
    let source: String
    let requestedAt: Double
    var lastLogAt: Double
    var lastReason: String
    var nextRetryAt: Double = 0
    var ackedQueued: Bool = false
  }

  private struct LastMcpCallPayload: Decodable {
    let ts: Double?
    let op: String?
  }

  private struct BreakerState {
    var lastAttemptAt: Double = 0
    var consecutiveUnrecovered: Int = 0
    var trippedUntil: Double = 0
  }

  private let lock = NSLock()
  private let fallbackLock = NSLock()
  private var inFlight = false
  private var breakerByConv: [String: BreakerState] = [:]
  private var deferredByConv: [String: DeferredRequest] = [:]
  private var pendingFallbackPrefillConvs: [String: Double] = [:]
  private var fallbackInjectedConvs: [String: Double] = [:]
  private var reattachAttentionAtByConv: [String: Double] = [:]

  private init() {}

  /// Cheap lock + lstat check so the 0.5s dedicated timer does zero AX work when idle.
  func hasPendingWork() -> Bool {
    let tmpRoot = Self.resolveTmpRoot()
    lock.lock()
    let hasDeferred = !deferredByConv.isEmpty
    lock.unlock()
    if hasDeferred { return true }
    var st = Darwin.stat()
    return Darwin.lstat(tmpRoot + "/reattach.json", &st) == 0
  }

  /// Lightweight pruning of expired or MCP-recovered re-attach attention items,
  /// called on the slower 2s fallback cadence so `hasPendingWork()` stays idle.
  func pruneStaleAttentionIfNeeded() {
    lock.lock()
    let hasAttention = !reattachAttentionAtByConv.isEmpty
    lock.unlock()
    guard hasAttention else { return }

    let tmpRoot = Self.resolveTmpRoot()
    let now = Date().timeIntervalSince1970
    let lastMcpTs = Self.readLastMcpCallTimestamp(tmpRoot: tmpRoot)
    var staleIds: [String] = []

    lock.lock()
    for (cid, upsertAt) in reattachAttentionAtByConv {
      if lastMcpTs > upsertAt || (now - upsertAt) > Self.reattachAttentionTtlSeconds {
        reattachAttentionAtByConv.removeValue(forKey: cid)
        staleIds.append(cid)
      }
    }
    lock.unlock()

    for cid in staleIds {
      clearFallbackPrefill(convId: cid)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: cid, clearDismissed: true)
    }
  }

  // MARK: - Hardened Runtime Path Helpers

  private static func resolveTmpRoot() -> String {
    var root: String
    if let custom = ProcessInfo.processInfo.environment["GSB_MEDIA_TMP_ROOT"], !custom.isEmpty {
      root = custom
    } else {
      root = "/tmp/gemini-shell-bridge-\(getuid())"
    }
    while root.count > 1 && root.hasSuffix("/") {
      root.removeLast()
    }
    return root
  }

  private static func verifyPrivateDirectory(_ path: String) -> Bool {
    var st = Darwin.stat()
    guard Darwin.lstat(path, &st) == 0 else { return false }
    guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
    guard st.st_uid == getuid() else { return false }
    guard (st.st_mode & 0o077) == 0 else { return false }
    return true
  }

  private static func readOwnedRegularFile(_ path: String, maxBytes: Int64) -> Data? {
    let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var st = Darwin.stat()
    guard Darwin.fstat(fd, &st) == 0 else { return nil }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    guard st.st_uid == getuid() else { return nil }
    guard st.st_size > 0 && st.st_size <= maxBytes else { return nil }

    var data = Data(count: Int(st.st_size))
    let bytesRead: Int = data.withUnsafeMutableBytes { buf in
      guard let base = buf.baseAddress else { return -1 }
      var total = 0
      while total < buf.count {
        let n = Darwin.read(fd, base.advanced(by: total), buf.count - total)
        if n < 0 {
          if errno == EINTR { continue }
          return -1
        }
        if n == 0 { break }
        total += n
      }
      return total
    }
    guard bytesRead > 0 else { return nil }
    if bytesRead < data.count {
      data.removeSubrange(bytesRead..<data.count)
    }
    return data
  }

  private static func isValidConvId(_ convId: String) -> Bool {
    guard convId.hasPrefix("sidebar.conversation.c_") else { return false }
    let suffix = convId.dropFirst("sidebar.conversation.c_".count)
    guard !suffix.isEmpty && suffix.count <= 128 else { return false }
    return suffix.allSatisfy { c in
      c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")
    }
  }

  private static func isValidReqId(_ reqId: String) -> Bool {
    guard !reqId.isEmpty && reqId.count <= 64 else { return false }
    return reqId.allSatisfy { c in
      c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")
    }
  }

  private static func writeReattachResult(
    reqId: String?,
    convId: String,
    status: String,
    reason: String,
    tmpRoot: String
  ) {
    guard let reqId = reqId, isValidReqId(reqId), verifyPrivateDirectory(tmpRoot) else { return }
    let now = Date().timeIntervalSince1970
    let payload = ReattachResultPayload(
      req_id: reqId,
      conv_id: convId,
      status: status,
      reason: reason,
      ts: Int(now)
    )
    guard let data = try? JSONEncoder().encode(payload) else { return }
    let nonce = UUID().uuidString.prefix(8)
    let tmpPath = "\(tmpRoot)/.reattach-result.\(reqId).\(nonce).tmp"
    let dstPath = "\(tmpRoot)/reattach-result.\(reqId).json"
    let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    var wroteAll = false
    data.withUnsafeBytes { buf in
      guard let base = buf.baseAddress else { return }
      var total = 0
      while total < buf.count {
        let n = Darwin.write(fd, base.advanced(by: total), buf.count - total)
        if n < 0 {
          if errno == EINTR { continue }
          return
        }
        total += n
      }
      wroteAll = (total == buf.count)
    }
    Darwin.close(fd)
    if wroteAll {
      _ = Darwin.chmod(tmpPath, 0o600)
      if Darwin.rename(tmpPath, dstPath) != 0 {
        _ = Darwin.unlink(tmpPath)
      }
    } else {
      _ = Darwin.unlink(tmpPath)
    }

    // Best-effort cleanup of stale receipt files older than 120s.
    if let names = try? FileManager.default.contentsOfDirectory(atPath: tmpRoot) {
      for name in names where name.hasPrefix("reattach-result.") && name.hasSuffix(".json") {
        let fullPath = "\(tmpRoot)/\(name)"
        if fullPath == dstPath { continue }
        var st = Darwin.stat()
        if Darwin.lstat(fullPath, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFREG,
           st.st_uid == getuid(),
           (now - Double(st.st_mtimespec.tv_sec)) > 120.0 {
          _ = Darwin.unlink(fullPath)
        }
      }
    }
  }

  private static func readLastMcpCallTimestamp(tmpRoot: String) -> Double {
    let path = tmpRoot + "/last_mcp_call.json"
    guard let data = readOwnedRegularFile(path, maxBytes: 4096),
          let decoded = try? JSONDecoder().decode(LastMcpCallPayload.self, from: data),
          let tsVal = decoded.ts,
          tsVal.isFinite && tsVal > 0 else {
      return 0
    }
    return tsVal
  }

  private static func consumePendingRequest(tmpRoot: String) -> ReattachRequest? {
    guard verifyPrivateDirectory(tmpRoot) else { return nil }
    let reqPath = tmpRoot + "/reattach.json"
    var st = Darwin.stat()
    guard Darwin.lstat(reqPath, &st) == 0 else { return nil }

    // Always remove the file once observed (even if malformed/symlink) so a bad file never loops.
    defer { _ = Darwin.unlink(reqPath) }

    guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
      fputs("[\(ts())] [reattach] rejected unsafe reattach.json (not owned regular file)\n", stderr)
      return nil
    }
    guard let data = readOwnedRegularFile(reqPath, maxBytes: maxRequestBytes) else {
      fputs("[\(ts())] [reattach] ignored empty or oversized reattach.json\n", stderr)
      return nil
    }
    guard let req = try? JSONDecoder().decode(ReattachRequest.self, from: data) else {
      fputs("[\(ts())] [reattach] ignored malformed reattach.json\n", stderr)
      return nil
    }
    guard isValidConvId(req.conv_id) else {
      fputs("[\(ts())] [reattach] rejected invalid conv_id=[\(req.conv_id)]\n", stderr)
      return nil
    }
    let now = Date().timeIntervalSince1970
    if let reqTs = req.ts, reqTs > 0, (now - reqTs) > maxRequestAgeSeconds {
      fputs("[\(ts())] [reattach] ignored stale request conv=\(req.conv_id) age=\(Int(now - reqTs))s\n", stderr)
      return nil
    }
    return req
  }

  // MARK: - Result-Based Circuit Breaker (No Fixed Per-Session Total Cap)

  /// Evaluate whether `convId` is allowed to trigger an automated re-attach send.
  /// Resets consecutive-failure counter to 0 whenever `lastMcpCallTs > state.lastAttemptAt`.
  private func evaluateAndRecordBreaker(
    convId: String,
    now: Double,
    lastMcpCallTs: Double
  ) -> (blockedReason: String?, previousLastAttemptAt: Double) {
    lock.lock()
    defer { lock.unlock() }

    // Prune very old breaker entries (>24h) to keep memory bounded.
    if breakerByConv.count > 200 {
      breakerByConv = breakerByConv.filter { now - $0.value.lastAttemptAt < 86400.0 }
    }

    var state = breakerByConv[convId] ?? BreakerState()
    if state.lastAttemptAt > 0 && lastMcpCallTs > state.lastAttemptAt {
      // Model resumed normal shell.exec / shell.write after the previous re-attach: full reset.
      state.consecutiveUnrecovered = 0
      state.trippedUntil = 0
    }

    if state.trippedUntil > now {
      let rem = Int(ceil(state.trippedUntil - now))
      breakerByConv[convId] = state
      return ("circuit_open(\(rem)s_remaining)", state.lastAttemptAt)
    }

    if state.lastAttemptAt > 0 && (now - state.lastAttemptAt) < Self.rapidTriggerWindowSeconds {
      state.trippedUntil = now + Self.rapidCooldownSeconds
      breakerByConv[convId] = state
      return ("rapid_repeat_tripped(\(Int(Self.rapidCooldownSeconds))s)", state.lastAttemptAt)
    }

    if state.consecutiveUnrecovered >= Self.unrecoveredLimit {
      state.trippedUntil = now + Self.unrecoveredCooldownSeconds
      breakerByConv[convId] = state
      return (
        "consecutive_unrecovered_tripped(count=\(state.consecutiveUnrecovered),cooldown=\(Int(Self.unrecoveredCooldownSeconds))s)",
        state.lastAttemptAt
      )
    }

    let previousLastAttemptAt = state.lastAttemptAt
    state.lastAttemptAt = now
    state.consecutiveUnrecovered += 1
    breakerByConv[convId] = state
    return (nil, previousLastAttemptAt)
  }

  /// Roll back a breaker increment if we intentionally skipped/deferred sending (e.g. user actively typing).
  private func rollbackAttemptIfUnmodified(
    convId: String,
    attemptAt: Double,
    previousLastAttemptAt: Double
  ) {
    lock.lock()
    defer { lock.unlock() }
    guard var state = breakerByConv[convId], state.lastAttemptAt == attemptAt else { return }
    state.consecutiveUnrecovered = max(0, state.consecutiveUnrecovered - 1)
    state.lastAttemptAt = previousLastAttemptAt
    breakerByConv[convId] = state
  }

  /// Re-queue a temporarily blocked re-attach request in memory so it auto-sends once the user stops
  /// editing, leaves Connectors, or the UI lock frees up (bounded by `maxRequestAgeSeconds`).
  private func deferForRetry(
    _ entry: DeferredRequest,
    reason: String,
    detail: String = "",
    tmpRoot: String,
    backoffOverride: TimeInterval? = nil
  ) {
    let now = Date().timeIntervalSince1970
    let lastMcpTs = Self.readLastMcpCallTimestamp(tmpRoot: tmpRoot)
    if lastMcpTs > entry.requestedAt {
      clearFallbackPrefill(convId: entry.convId)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: entry.convId, clearDismissed: true)
      if !entry.ackedQueued {
        Self.writeReattachResult(reqId: entry.reqId, convId: entry.convId, status: "sent", reason: "recovered", tmpRoot: tmpRoot)
      }
      fputs("[\(ts())] [reattach] cancelled conv=\(entry.convId) reason=recovered_while_deferred\n", stderr)
      return
    }
    let remaining = Self.maxRequestAgeSeconds - (now - entry.requestedAt)
    if remaining <= 0 {
      markPendingFallbackPrefill(convId: entry.convId)
      if !entry.ackedQueued {
        Self.writeReattachResult(reqId: entry.reqId, convId: entry.convId, status: "manual", reason: "deferred_timeout(\(reason))", tmpRoot: tmpRoot)
      } else {
        notifyQueuedTerminalFailure(convId: entry.convId, reason: "deferred_timeout(\(reason))")
      }
      fputs("[\(ts())] [reattach] dropped conv=\(entry.convId) reason=deferred_timeout(\(reason))\n", stderr)
      return
    }

    let shouldLog = entry.lastLogAt == 0
      || entry.lastReason != reason
      || (now - entry.lastLogAt) >= Self.deferredLogThrottleSeconds
    let backoff = backoffOverride
      ?? ((reason == "turn_in_flight") ? Self.turnInFlightRetryBackoffSeconds : Self.retryBackoffSeconds)
    let updated = DeferredRequest(
      reqId: entry.reqId,
      convId: entry.convId,
      source: entry.source,
      requestedAt: entry.requestedAt,
      lastLogAt: shouldLog ? now : entry.lastLogAt,
      lastReason: reason,
      nextRetryAt: now + backoff,
      ackedQueued: entry.ackedQueued
    )

    lock.lock()
    if let existing = deferredByConv[entry.convId], existing.requestedAt > entry.requestedAt {
      // A newer reattach.json for this conversation arrived while we were running; keep the newer one.
    } else {
      deferredByConv[entry.convId] = updated
      if deferredByConv.count > Self.maxDeferredRequests,
         let oldestKey = deferredByConv.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key {
        deferredByConv.removeValue(forKey: oldestKey)
      }
    }
    lock.unlock()

    if shouldLog {
      let suffix = detail.isEmpty ? "" : " \(detail)"
      fputs(
        "[\(ts())] [reattach] deferred conv=\(entry.convId) reason=\(reason)\(suffix) retryWindowRemaining=\(Int(ceil(remaining)))s\n",
        stderr
      )
    }
  }

  // MARK: - Polling Entrypoint (Called from ApproverEngine)

  func pollAndHandleIfNeeded(
    livePids: [pid_t],
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    queue: DispatchQueue
  ) {
    let tmpRoot = Self.resolveTmpRoot()
    let now = Date().timeIntervalSince1970
    let freshReq = Self.consumePendingRequest(tmpRoot: tmpRoot)

    var recoveredEntries: [(convId: String, reqId: String?, ackedQueued: Bool)] = []
    var expiredEntries: [(convId: String, reqId: String?, reason: String, ackedQueued: Bool)] = []
    var staleAttentionIds: [String] = []
    var candidate: DeferredRequest? = nil
    let lastMcpTs = Self.readLastMcpCallTimestamp(tmpRoot: tmpRoot)

    lock.lock()
    if !pendingFallbackPrefillConvs.isEmpty {
      pendingFallbackPrefillConvs = pendingFallbackPrefillConvs.filter { (now - $0.value) < Self.fallbackStateTtlSeconds }
    }
    if !fallbackInjectedConvs.isEmpty {
      fallbackInjectedConvs = fallbackInjectedConvs.filter { (now - $0.value) < Self.fallbackStateTtlSeconds }
    }
    if !reattachAttentionAtByConv.isEmpty {
      for (cid, upsertAt) in reattachAttentionAtByConv {
        if lastMcpTs > upsertAt || (now - upsertAt) > Self.reattachAttentionTtlSeconds {
          reattachAttentionAtByConv.removeValue(forKey: cid)
          staleAttentionIds.append(cid)
        }
      }
    }
    if let req = freshReq {
      let reqAt: Double
      if let tsVal = req.ts, tsVal.isFinite && tsVal > 0 && tsVal <= now + 5.0 {
        reqAt = tsVal
      } else {
        reqAt = now
      }
      deferredByConv[req.conv_id] = DeferredRequest(
        reqId: req.req_id,
        convId: req.conv_id,
        source: req.source ?? "unknown",
        requestedAt: reqAt,
        lastLogAt: 0,
        lastReason: "",
        nextRetryAt: 0,
        ackedQueued: false
      )
      if deferredByConv.count > Self.maxDeferredRequests,
         let oldestKey = deferredByConv.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key {
        deferredByConv.removeValue(forKey: oldestKey)
      }
    }

    if !deferredByConv.isEmpty {
      for (cid, entry) in deferredByConv {
        if lastMcpTs > entry.requestedAt {
          deferredByConv.removeValue(forKey: cid)
          recoveredEntries.append((cid, entry.reqId, entry.ackedQueued))
        } else if (now - entry.requestedAt) > Self.maxRequestAgeSeconds {
          deferredByConv.removeValue(forKey: cid)
          expiredEntries.append((cid, entry.reqId, entry.lastReason.isEmpty ? "expired" : entry.lastReason, entry.ackedQueued))
        }
      }
    }

    if !inFlight,
       let oldest = deferredByConv.values
         .filter({ $0.nextRetryAt <= now })
         .min(by: { $0.requestedAt < $1.requestedAt }) {
      deferredByConv.removeValue(forKey: oldest.convId)
      inFlight = true
      candidate = oldest
    }
    lock.unlock()

    for cid in staleAttentionIds {
      clearFallbackPrefill(convId: cid)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: cid, clearDismissed: true)
    }
    for item in recoveredEntries {
      clearFallbackPrefill(convId: item.convId)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: item.convId, clearDismissed: true)
      if !item.ackedQueued {
        Self.writeReattachResult(reqId: item.reqId, convId: item.convId, status: "sent", reason: "recovered", tmpRoot: tmpRoot)
      }
      fputs("[\(ts())] [reattach] cancelled conv=\(item.convId) reason=recovered_while_deferred\n", stderr)
    }
    for item in expiredEntries {
      markPendingFallbackPrefill(convId: item.convId)
      if !item.ackedQueued {
        Self.writeReattachResult(reqId: item.reqId, convId: item.convId, status: "manual", reason: "deferred_timeout(\(item.reason))", tmpRoot: tmpRoot)
      } else {
        notifyQueuedTerminalFailure(convId: item.convId, reason: "deferred_timeout(\(item.reason))")
      }
      fputs("[\(ts())] [reattach] dropped conv=\(item.convId) reason=deferred_timeout(\(item.reason))\n", stderr)
    }

    guard let entry = candidate else { return }

    let (blockedReason, previousLastAttemptAt) = evaluateAndRecordBreaker(
      convId: entry.convId,
      now: now,
      lastMcpCallTs: lastMcpTs
    )
    if let blockedReason = blockedReason {
      lock.lock()
      inFlight = false
      lock.unlock()
      markPendingFallbackPrefill(convId: entry.convId)
      if !entry.ackedQueued {
        Self.writeReattachResult(reqId: entry.reqId, convId: entry.convId, status: "failed", reason: blockedReason, tmpRoot: tmpRoot)
      } else {
        notifyQueuedTerminalFailure(convId: entry.convId, reason: blockedReason)
      }
      fputs("[\(ts())] [reattach] skipped conv=\(entry.convId) reason=\(blockedReason)\n", stderr)
      return
    }

    queue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.lock.lock()
        self.inFlight = false
        self.lock.unlock()
      }
      autoreleasepool {
        self.executeReattach(
          entry: entry,
          attemptAt: now,
          previousLastAttemptAt: previousLastAttemptAt,
          tmpRoot: tmpRoot,
          livePids: livePids,
          preregisterStore: preregisterStore,
          geminiFrontmost: geminiFrontmost
        )
      }
    }
  }

  // MARK: - AX Execution

  private static func secondsSinceLastKeyInput() -> TimeInterval {
    let keyDown = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    let keyUp = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyUp)
    let best = min(keyDown.isFinite && keyDown >= 0 ? keyDown : .greatestFiniteMagnitude,
                   keyUp.isFinite && keyUp >= 0 ? keyUp : .greatestFiniteMagnitude)
    return best == .greatestFiniteMagnitude ? 999.0 : best
  }

  private static func findComposer(in window: AXUIElement) -> AXUIElement? {
    AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      guard AXSupport.axRole(el) == (kAXTextAreaRole as String) else { return false }
      return isComposerDescription(AXSupport.axDesc(el)) || AXSupport.axEnabled(el)
    }
  }

  private static func findSendButton(in window: AXUIElement) -> AXUIElement? {
    if let byId = AXSupport.findInChatAreaPruned(in: window, maxNodes: 260, matching: {
      AXSupport.axId($0) == "send_button"
    }) {
      return byId
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
      let lbl = AXSupport.axLabel(el).lowercased()
      return lbl == "提交" || lbl == "发送" || lbl == "submit" || lbl == "send"
    }
  }

  private static func isStopButtonElement(_ el: AXUIElement) -> Bool {
    guard AXSupport.axRole(el) == (kAXButtonRole as String) else { return false }
    guard AXSupport.axEnabled(el) else { return false }
    let id = AXSupport.axId(el).lowercased()
    if !id.isEmpty && !id.hasPrefix("tab_stop_") && id.contains("stop") {
      return true
    }
    let lbl = AXSupport.axLabel(el).lowercased()
    return lbl == "停止" || lbl == "停止回答" || lbl == "停止生成"
      || lbl == "停止回應" || lbl == "停止產生"
      || lbl == "stop" || lbl == "stop generating" || lbl == "stop response"
  }

  private static func findStopButton(in window: AXUIElement, composer: AXUIElement? = nil) -> AXUIElement? {
    let resolvedComposer = composer ?? findComposer(in: window)
    if let comp = resolvedComposer, let container = AgentDispatcher.composerContainer(for: comp) {
      var found: AXUIElement? = nil
      AXSupport.walkWithInfo(root: container, maxNodes: 90, pruneOutline: true, pruneToolbar: true, pruneCells: true) { el, _, _ in
        if isStopButtonElement(el) {
          found = el
          return false
        }
        return true
      }
      return found
    }
    return AXSupport.findInChatAreaPruned(in: window, maxNodes: 260) { el in
      isStopButtonElement(el)
    }
  }

  private static func isConversationGenerating(
    convId: String,
    in window: AXUIElement,
    isActive: Bool,
    composer: AXUIElement? = nil
  ) -> Bool {
    if isActive, findStopButton(in: window, composer: composer) != nil {
      return true
    }
    if let btn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: false,
      allowScrollSearch: false
    ), isWorkingSidebarLabel(AXSupport.axLabel(btn)) {
      return true
    }
    return false
  }

  private func deferForTurnInFlight(
    entry: DeferredRequest,
    attemptAt: Double,
    previousLastAttemptAt: Double,
    tmpRoot: String,
    backoffSeconds: TimeInterval = CompactionReattachManager.turnInFlightRetryBackoffSeconds
  ) {
    rollbackAttemptIfUnmodified(
      convId: entry.convId,
      attemptAt: attemptAt,
      previousLastAttemptAt: previousLastAttemptAt
    )
    var nextEntry = entry
    if !nextEntry.ackedQueued {
      Self.writeReattachResult(
        reqId: nextEntry.reqId,
        convId: nextEntry.convId,
        status: "queued",
        reason: "waiting_for_turn_idle",
        tmpRoot: tmpRoot
      )
      nextEntry.ackedQueued = true
    }
    deferForRetry(nextEntry, reason: "turn_in_flight", tmpRoot: tmpRoot, backoffOverride: backoffSeconds)
  }

  /// Conservatively detect whether the composer currently holds image/file attachment chips.
  /// Inspects only the immediate composer container (up to 3 ancestor AXGroups) to stay fast and safe.
  private static func composerHasAttachments(_ composer: AXUIElement) -> Bool {
    var container: AXUIElement? = parentOf(composer)
    for _ in 0..<2 {
      guard let cur = container, let up = parentOf(cur) else { break }
      let role = AXSupport.axRole(up)
      if role == "AXWindow" || role == "AXSplitGroup" || role == "AXScrollArea" {
        break
      }
      container = up
    }
    guard let root = container else { return false }

    let ignoredIds: Set<String> = [
      "send_button",
      "tab_stop_model_selector",
      "chat-input-mode-ask",
      "chat-input-mode-assign",
    ]
    let nonAttachmentTerms = [
      "folder", "文件夹", "workspace", "工作区",
      "model", "模型", "mode", "connector", "mcp", "skill",
      "gemini shell bridge", "keenable",
    ]
    let attachKeywords = [
      "remove attachment", "delete attachment", "移除附件", "删除附件",
      "attachment", "附件", "thumbnail", "preview", "预览",
      "uploaded", "已上传",
    ]

    var foundAttachment = false
    AXSupport.walkWithInfo(root: root, maxNodes: 90, pruneOutline: true, pruneToolbar: true, pruneCells: true) { el, role, id in
      if ignoredIds.contains(id) { return true }
      if role == (kAXTextAreaRole as String) { return true }
      let lowerId = id.lowercased()
      let combined = "\(AXSupport.axLabel(el)) \(AXSupport.axDesc(el)) \(AXSupport.axHelp(el))".lowercased()
      if nonAttachmentTerms.contains(where: { lowerId.contains($0) || combined.contains($0) }) {
        return true
      }
      if lowerId.contains("attachment") || lowerId.contains("thumbnail") || lowerId.contains("preview") {
        fputs("[\(ts())] [reattach] attachment detected via id=[\(id)] role=\(role) label=[\(AXSupport.axLabel(el))]\n", stderr)
        foundAttachment = true
        return false
      }
      if role == (kAXImageRole as String) {
        // Ignore toolbar/button/folder icons; attachment previews are larger thumbnails.
        if let frame = AXSupport.axFrame(el), frame.width >= 40, frame.height >= 40 {
          fputs("[\(ts())] [reattach] attachment detected via image id=[\(id)] frame=\(Int(frame.width))x\(Int(frame.height))\n", stderr)
          foundAttachment = true
          return false
        }
      }
      if role == (kAXButtonRole as String) {
        if attachKeywords.contains(where: { combined.contains($0) }) {
          // Exclude the "Add files / 添加文件" button itself.
          let isAddButton = combined.contains("add ") || combined.contains("添加") || combined.contains("upload") || combined.contains("上传文件")
          if !isAddButton {
            fputs("[\(ts())] [reattach] attachment detected via btn id=[\(id)] text=[\(combined)]\n", stderr)
            foundAttachment = true
            return false
          }
        }
      }
      return true
    }
    return foundAttachment
  }

  private static func buildReattachMentions(store: McpPreregisterStore) -> (mentions: String, entries: [McpPreregisterEntry]) {
    let snap = store.snapshot()
    var desired: [McpPreregisterEntry] = []
    var seen = Set<String>()

    func appendUnique(_ name: String) {
      let clean = McpPreregisterStore.cleanMcpName(name)
      guard !clean.isEmpty else { return }
      let key = clean.lowercased()
      guard seen.insert(key).inserted else { return }
      desired.append(McpPreregisterEntry(name: clean, enabled: true))
    }

    // Always include local Gemini Shell Bridge, plus any other enabled pre-registered MCPs.
    appendUnique(localBridgeMcpName)
    if snap.enabled {
      for entry in snap.mcps where entry.enabled {
        appendUnique(entry.name)
      }
      if snap.prefillShellSkill, let skillName = GeminiSkillSyncer.installedSkillName() {
        appendUnique(skillName)
      }
    }

    let mentions = desired.map { "@\($0.name)" }.joined(separator: " ")
    return (mentions, desired)
  }

  private static func buildReattachMessage(store: McpPreregisterStore) -> (text: String, entries: [McpPreregisterEntry]) {
    let (mentions, desired) = buildReattachMentions(store: store)
    let text = "Continue previous task (MCP re-attached). \(mentions)"
    return (text, desired)
  }

  // MARK: - One-Shot Fallback Prefill / Idle-Safe Append

  func markPendingFallbackPrefill(convId: String) {
    let now = Date().timeIntervalSince1970
    lock.lock()
    pendingFallbackPrefillConvs[convId] = now
    fallbackInjectedConvs.removeValue(forKey: convId)
    lock.unlock()
  }

  func clearFallbackPrefill(convId: String) {
    lock.lock()
    pendingFallbackPrefillConvs.removeValue(forKey: convId)
    fallbackInjectedConvs.removeValue(forKey: convId)
    reattachAttentionAtByConv.removeValue(forKey: convId)
    lock.unlock()
  }

  private func upsertReattachAttention(convId: String, title: String, detail: String, scrollHint: Double?) {
    lock.lock()
    reattachAttentionAtByConv[convId] = Date().timeIntervalSince1970
    lock.unlock()
    TakeoverOverlayController.shared.upsertHumanAttentionItem(
      convId: convId,
      title: title,
      reasonKey: "attention.reason.reattach_draft",
      detail: detail,
      scrollHint: scrollHint
    )
  }

  private func notifyQueuedTerminalFailure(
    convId: String,
    reason: String,
    window: AXUIElement? = nil,
    title: String? = nil
  ) {
    markPendingFallbackPrefill(convId: convId)
    let resolvedTitle: String
    if let t = title, !t.isEmpty {
      resolvedTitle = t
    } else if let win = window {
      resolvedTitle = Self.resolveDisplayTitle(for: convId, in: win)
    } else if let cached = SessionStore.shared.title(for: convId), !cached.isEmpty {
      resolvedTitle = cached
    } else {
      resolvedTitle = convId.replacingOccurrences(of: "sidebar.conversation.", with: "")
    }
    upsertReattachAttention(
      convId: convId,
      title: resolvedTitle,
      detail: "Auto re-attach failed (\(reason))",
      scrollHint: SessionStore.shared.scrollHint(for: convId)
    )
  }

  private static func hasActiveMarkedText(_ composer: AXUIElement) -> Bool {
    var rawMarked: CFTypeRef?
    guard AXUIElementCopyAttributeValue(composer, "AXMarkedTextRange" as CFString, &rawMarked) == .success,
          let obj = rawMarked,
          CFGetTypeID(obj) == AXValueGetTypeID() else {
      return false
    }
    let axVal = unsafeBitCast(obj, to: AXValue.self)
    var range = CFRange(location: 0, length: 0)
    return AXValueGetType(axVal) == .cfRange && AXValueGetValue(axVal, .cfRange, &range) && range.length > 0
  }

  /// When automated re-attach could not send (e.g. draft has attachments, send failed, or circuit breaker),
  /// perform a one-shot `@MCP` fallback in the composer:
  /// - Empty text area (e.g. image-only draft): prefill `" @MCP..."` with caret at index 0.
  /// - Existing text draft: wait until keyboard is idle (>= 3s, IME-safe), then append `" @MCP..."` once
  ///   while preserving the user's text, attachments, and caret position.
  @discardableResult
  func applyFallbackPrefillIfNeeded(
    convId: String,
    composer: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool
  ) -> Bool {
    return applyFallbackPrefillDetailed(
      convId: convId,
      composer: composer,
      preregisterStore: preregisterStore,
      geminiFrontmost: geminiFrontmost,
      holdingUiLock: false
    ) == .injected
  }

  func applyFallbackPrefillDetailed(
    convId: String,
    composer: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    holdingUiLock: Bool
  ) -> FallbackPrefillOutcome {
    fallbackLock.lock()
    defer { fallbackLock.unlock() }

    if !holdingUiLock && UiAutomationLock.shared.isBusy() {
      return .deferred
    }

    lock.lock()
    let isPending = pendingFallbackPrefillConvs[convId] != nil
    let alreadyDone = fallbackInjectedConvs[convId] != nil
    lock.unlock()
    if alreadyDone { return .alreadyPresent }
    guard isPending else { return .deferred }

    let (mentions, _) = Self.buildReattachMentions(store: preregisterStore)
    guard !mentions.isEmpty else { return .deferred }
    let targetSuffix = " " + mentions

    let currentVal = AXSupport.axValueStr(composer)
    let trimmedVal = currentVal.trimmingCharacters(in: .whitespacesAndNewlines)

    // Already contains exact local bridge mention (without matching longer names like Remote).
    let snap = preregisterStore.snapshot()
    let allNames = snap.mcps.map(\.name) + snap.discoveredRemoteMcps + [Self.localBridgeMcpName]
    if McpPreregisterStore.textAlreadyMentions(currentVal, mcpName: Self.localBridgeMcpName, allConfiguredNames: allNames) {
      lock.lock()
      fallbackInjectedConvs[convId] = Date().timeIntervalSince1970
      lock.unlock()
      return .alreadyPresent
    }

    // Case A: Composer text is empty (e.g. image-only attachment or cleared draft) -> prefill with caret at 0.
    if trimmedVal.isEmpty {
      let setErr = AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, targetSuffix as CFTypeRef)
      guard setErr == .success else { return .deferred }
      var zeroRange = CFRange(location: 0, length: 0)
      if let rangeVal = AXValueCreate(.cfRange, &zeroRange) {
        _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, rangeVal)
      }
      lock.lock()
      fallbackInjectedConvs[convId] = Date().timeIntervalSince1970
      lock.unlock()
      fputs("[\(ts())] [reattach] fallback prefill (empty) conv=\(convId) text=[\(targetSuffix)]\n", stderr)
      return .injected
    }

    // Case B: User already typed text -> wait for keyboard idle (>= 3s) and no active IME composition.
    if (geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds)
        || Self.hasActiveMarkedText(composer) {
      return .deferred
    }

    var savedRange: CFRange? = nil
    var rawRange: CFTypeRef?
    if AXUIElementCopyAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, &rawRange) == .success,
       let rangeObj = rawRange,
       CFGetTypeID(rangeObj) == AXValueGetTypeID() {
      let axVal = unsafeBitCast(rangeObj, to: AXValue.self)
      var r = CFRange(location: 0, length: 0)
      if AXValueGetType(axVal) == .cfRange && AXValueGetValue(axVal, .cfRange, &r) {
        savedRange = r
      }
    }

    // Re-verify right before writing so a keystroke or IME composition that started mid-check is never clobbered.
    if (geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds)
        || Self.hasActiveMarkedText(composer)
        || AXSupport.axValueStr(composer) != currentVal {
      return .deferred
    }

    let endsWithWhitespace = currentVal.last?.isWhitespace == true || currentVal.last?.isNewline == true
    let appended = currentVal + (endsWithWhitespace ? mentions : targetSuffix)
    let setErr = AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, appended as CFTypeRef)
    guard setErr == .success else { return .deferred }

    if var r = savedRange {
      let maxLen = appended.utf16.count
      if r.location >= 0 && r.length >= 0 && (r.location + r.length) <= maxLen,
         let rangeVal = AXValueCreate(.cfRange, &r) {
        _ = AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, rangeVal)
      }
    }

    lock.lock()
    fallbackInjectedConvs[convId] = Date().timeIntervalSince1970
    lock.unlock()
    fputs("[\(ts())] [reattach] fallback append (draft) conv=\(convId) suffix=[\(targetSuffix)]\n", stderr)
    return .injected
  }

  private static func writeComposerAndSend(
    window: AXUIElement,
    composer: AXUIElement,
    text: String
  ) -> Bool {
    AXUIElementSetMessagingTimeout(composer, 0.8)
    guard AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, text as CFTypeRef) == .success else {
      return false
    }

    // Wait briefly for send_button to become enabled after setting the composer value (turn-idle gating runs earlier).
    guard let sendBtn = AXSupport.waitFor(timeout: 2.5, pollMs: 60, { () -> AXUIElement? in
      guard let btn = findSendButton(in: window), AXSupport.axEnabled(btn) else { return nil }
      return btn
    }) else {
      return false
    }

    for attempt in 0..<2 {
      AXUIElementSetMessagingTimeout(sendBtn, 0.8)
      let pressErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
      let hardFail = pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205
      if !hardFail {
        let cleared = AXSupport.waitFor(timeout: 1.5, pollMs: 70) { () -> Bool? in
          let cur = AXSupport.axValueStr(composer).trimmingCharacters(in: .whitespacesAndNewlines)
          return cur.isEmpty ? true : nil
        }
        if cleared == true || pressErr == .success {
          return true
        }
      }
      if attempt == 0 {
        usleep(120_000)
      }
    }
    return false
  }

  private static func resolveDisplayTitle(for convId: String, in window: AXUIElement) -> String {
    if let cached = SessionStore.shared.title(for: convId), !cached.isEmpty {
      return cached
    }
    if let btn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: false,
      allowScrollSearch: false
    ) {
      let cleaned = SessionManager.cleanDisplayTitle(from: AXSupport.axLabel(btn))
      if !cleaned.isEmpty {
        return cleaned
      }
    }
    return convId.replacingOccurrences(of: "sidebar.conversation.", with: "")
  }

  private func executeActiveConversationReattach(
    entry: DeferredRequest,
    attemptAt: Double,
    previousLastAttemptAt: Double,
    tmpRoot: String,
    window: AXUIElement,
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    defaultPrefix: String,
    defaultSuffix: String,
    didSettleInPreCheck: Bool,
    emitFinalReceipt: (String, String) -> Void,
    handleTerminalFailure: (String, String, AXUIElement?, String?) -> Void
  ) {
    let convId = entry.convId
    let source = entry.source
    let initialComposer = Self.findComposer(in: window)
    if Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: initialComposer) {
      deferForTurnInFlight(
        entry: entry,
        attemptAt: attemptAt,
        previousLastAttemptAt: previousLastAttemptAt,
        tmpRoot: tmpRoot,
        backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds
      )
      return
    }
    if !didSettleInPreCheck && (entry.ackedQueued || entry.lastReason == "turn_in_flight") {
      usleep(Self.turnIdleSettleUsec)
      let settledComposer = Self.findComposer(in: window)
      if Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: settledComposer) {
        deferForTurnInFlight(
          entry: entry,
          attemptAt: attemptAt,
          previousLastAttemptAt: previousLastAttemptAt,
          tmpRoot: tmpRoot,
          backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds
        )
        return
      }
    }
    guard let composer = Self.findComposer(in: window) else {
      handleTerminalFailure("failed", "composer_not_found", window, nil)
      fputs("[\(ts())] [reattach] failed conv=\(convId) reason=composer_not_found\n", stderr)
      return
    }
    if Self.composerHasAttachments(composer) {
      rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
      markPendingFallbackPrefill(convId: convId)
      _ = applyFallbackPrefillDetailed(
        convId: convId,
        composer: composer,
        preregisterStore: preregisterStore,
        geminiFrontmost: geminiFrontmost,
        holdingUiLock: true
      )
      upsertReattachAttention(
        convId: convId,
        title: Self.resolveDisplayTitle(for: convId, in: window),
        detail: "Draft has attachments",
        scrollHint: SessionStore.shared.scrollHint(for: convId)
      )
      emitFinalReceipt("manual", "draft_has_attachments")
      fputs("[\(ts())] [reattach] skipped conv=\(convId) reason=active_draft_has_attachments\n", stderr)
      return
    }
    let curDraft = AXSupport.axValueStr(composer).trimmingCharacters(in: .whitespacesAndNewlines)
    let hasMeaningfulDraft = !curDraft.isEmpty && curDraft != defaultPrefix && curDraft != defaultSuffix
    let recentlyTyped = geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds
    let hasIme = Self.hasActiveMarkedText(composer)
    if hasMeaningfulDraft && !recentlyTyped && !hasIme {
      rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
      markPendingFallbackPrefill(convId: convId)
      let outcome = applyFallbackPrefillDetailed(
        convId: convId,
        composer: composer,
        preregisterStore: preregisterStore,
        geminiFrontmost: geminiFrontmost,
        holdingUiLock: true
      )
      let detail: String
      let receiptReason: String
      switch outcome {
      case .injected:
        detail = "Appended @MCP to draft"
        receiptReason = "draft_appended"
      case .alreadyPresent:
        detail = "Draft ready with @MCP"
        receiptReason = "draft_ready"
      case .deferred:
        detail = "Pending manual @MCP"
        receiptReason = "draft_pending"
      }
      upsertReattachAttention(
        convId: convId,
        title: Self.resolveDisplayTitle(for: convId, in: window),
        detail: detail,
        scrollHint: SessionStore.shared.scrollHint(for: convId)
      )
      emitFinalReceipt("manual", receiptReason)
      fputs("[\(ts())] [reattach] skipped conv=\(convId) reason=active_draft_appended outcome=\(outcome)\n", stderr)
      return
    }
    if hasMeaningfulDraft || recentlyTyped || hasIme {
      rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
      deferForRetry(
        entry,
        reason: "user_editing_active_chat",
        detail: "hasDraft=\(hasMeaningfulDraft) recentKey=\(recentlyTyped) ime=\(hasIme)",
        tmpRoot: tmpRoot
      )
      return
    }

    let (msgText, entries) = Self.buildReattachMessage(store: preregisterStore)
    let sent = Self.writeComposerAndSend(window: window, composer: composer, text: msgText)
    if sent {
      clearFallbackPrefill(convId: convId)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: convId, clearDismissed: true)
      TakeoverOverlayController.shared.triggerPulse(duration: 2.0, reason: "compaction_reattach")
      emitFinalReceipt("sent", "sent_active")
      fputs("[\(ts())] [reattach] sent (active) conv=\(convId) source=\(source) mcps=\(entries.map(\.name))\n", stderr)
    } else {
      markPendingFallbackPrefill(convId: convId)
      handleTerminalFailure("failed", "send_failed", window, nil)
      fputs("[\(ts())] [reattach] failed (active) conv=\(convId) reason=send_failed\n", stderr)
    }
  }

  private func executeReattach(
    entry: DeferredRequest,
    attemptAt: Double,
    previousLastAttemptAt: Double,
    tmpRoot: String,
    livePids: [pid_t],
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool
  ) {
    let convId = entry.convId
    let reqId = entry.reqId
    let source = entry.source
    let emitFinalReceipt: (String, String) -> Void = { status, reason in
      if !entry.ackedQueued {
        Self.writeReattachResult(reqId: reqId, convId: convId, status: status, reason: reason, tmpRoot: tmpRoot)
      }
    }
    let handleTerminalFailure: (String, String, AXUIElement?, String?) -> Void = { status, reason, win, title in
      if entry.ackedQueued {
        self.notifyQueuedTerminalFailure(convId: convId, reason: reason, window: win, title: title)
      } else {
        Self.writeReattachResult(reqId: reqId, convId: convId, status: status, reason: reason, tmpRoot: tmpRoot)
      }
    }
    guard AXIsProcessTrusted() else {
      handleTerminalFailure("failed", "ax_untrusted", nil, nil)
      fputs("[\(ts())] [reattach] skipped conv=\(convId) reason=ax_untrusted\n", stderr)
      return
    }

    var resolvedWindow: AXUIElement? = nil
    for pid in livePids {
      if let win = AgentDispatcher.findMainWindow(for: pid) {
        resolvedWindow = win
        break
      }
    }
    if resolvedWindow == nil, let found = AgentDispatcher.findGeminiMainWindow() {
      resolvedWindow = found.window
    }
    guard let window = resolvedWindow else {
      handleTerminalFailure("failed", "no_gemini_window", nil, nil)
      fputs("[\(ts())] [reattach] skipped conv=\(convId) reason=no_gemini_window\n", stderr)
      return
    }

    AXUIElementSetMessagingTimeout(window, 1.5)

    let defaultPrefix = preregisterStore.activeDefaultPrefix().trimmingCharacters(in: .whitespacesAndNewlines)
    let defaultSuffix = preregisterStore.activeDefaultSuffix().trimmingCharacters(in: .whitespacesAndNewlines)
    var didSettleActiveInPreCheck = false

    // Pre-check read-only conditions BEFORE acquiring UiAutomationLock so deferred/skipped
    // re-attach attempts never flash the Takeover Overlay. Skip pre-check when another
    // automation holds the lock so we don't observe its transient UI state and drop the request.
    if !UiAutomationLock.shared.isBusy() {
      if AXSupport.isOnConnectorsOrDetailPage(window: window) {
        rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
        deferForRetry(entry, reason: "on_connectors_page", tmpRoot: tmpRoot)
        return
      }
      let preSavedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
      let preIsActive: Bool
      if case .conversation(let preActiveId) = preSavedView, preActiveId == convId {
        preIsActive = true
      } else {
        preIsActive = false
      }
      var preComposer = preIsActive ? Self.findComposer(in: window) : nil
      if Self.isConversationGenerating(convId: convId, in: window, isActive: preIsActive, composer: preComposer) {
        deferForTurnInFlight(
          entry: entry,
          attemptAt: attemptAt,
          previousLastAttemptAt: previousLastAttemptAt,
          tmpRoot: tmpRoot,
          backoffSeconds: Self.turnInFlightRetryBackoffSeconds
        )
        return
      }
      if preIsActive && (entry.ackedQueued || entry.lastReason == "turn_in_flight") {
        usleep(Self.turnIdleSettleUsec)
        preComposer = Self.findComposer(in: window)
        if Self.isConversationGenerating(convId: convId, in: window, isActive: true, composer: preComposer) {
          deferForTurnInFlight(
            entry: entry,
            attemptAt: attemptAt,
            previousLastAttemptAt: previousLastAttemptAt,
            tmpRoot: tmpRoot,
            backoffSeconds: Self.turnInFlightRetryBackoffSeconds
          )
          return
        }
        didSettleActiveInPreCheck = true
      }
      if preIsActive, let preComposer = preComposer {
        if Self.composerHasAttachments(preComposer) {
          rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
          markPendingFallbackPrefill(convId: convId)
          _ = applyFallbackPrefillDetailed(
            convId: convId,
            composer: preComposer,
            preregisterStore: preregisterStore,
            geminiFrontmost: geminiFrontmost,
            holdingUiLock: false
          )
          upsertReattachAttention(
            convId: convId,
            title: Self.resolveDisplayTitle(for: convId, in: window),
            detail: "Draft has attachments",
            scrollHint: SessionStore.shared.scrollHint(for: convId)
          )
          emitFinalReceipt("manual", "draft_has_attachments")
          fputs("[\(ts())] [reattach] skipped conv=\(convId) reason=active_draft_has_attachments\n", stderr)
          return
        }
        let curDraft = AXSupport.axValueStr(preComposer).trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMeaningfulDraft = !curDraft.isEmpty && curDraft != defaultPrefix && curDraft != defaultSuffix
        let recentlyTyped = geminiFrontmost && Self.secondsSinceLastKeyInput() < Self.activeTypingGraceSeconds
        let hasIme = Self.hasActiveMarkedText(preComposer)
        if hasMeaningfulDraft && !recentlyTyped && !hasIme {
          rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
          markPendingFallbackPrefill(convId: convId)
          let outcome = applyFallbackPrefillDetailed(
            convId: convId,
            composer: preComposer,
            preregisterStore: preregisterStore,
            geminiFrontmost: geminiFrontmost,
            holdingUiLock: false
          )
          let detail: String
          let receiptReason: String
          switch outcome {
          case .injected:
            detail = "Appended @MCP to draft"
            receiptReason = "draft_appended"
          case .alreadyPresent:
            detail = "Draft ready with @MCP"
            receiptReason = "draft_ready"
          case .deferred:
            detail = "Pending manual @MCP"
            receiptReason = "draft_pending"
          }
          upsertReattachAttention(
            convId: convId,
            title: Self.resolveDisplayTitle(for: convId, in: window),
            detail: detail,
            scrollHint: SessionStore.shared.scrollHint(for: convId)
          )
          emitFinalReceipt("manual", receiptReason)
          fputs("[\(ts())] [reattach] skipped conv=\(convId) reason=active_draft_appended outcome=\(outcome)\n", stderr)
          return
        }
        if hasMeaningfulDraft || recentlyTyped || hasIme {
          rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
          deferForRetry(
            entry,
            reason: "user_editing_active_chat",
            detail: "hasDraft=\(hasMeaningfulDraft) recentKey=\(recentlyTyped) ime=\(hasIme)",
            tmpRoot: tmpRoot
          )
          return
        }
      }
    }

    guard UiAutomationLock.shared.acquire(timeout: 8.0, reason: "compaction_reattach", enqueue: true) else {
      rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
      deferForRetry(entry, reason: "ui_lock_busy", tmpRoot: tmpRoot)
      return
    }
    defer { UiAutomationLock.shared.release() }

    AXUIElementSetMessagingTimeout(window, 1.5)
    if AXSupport.isOnConnectorsOrDetailPage(window: window) {
      rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
      deferForRetry(entry, reason: "on_connectors_page", tmpRoot: tmpRoot)
      return
    }

    let savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    let isTargetCurrentlyActive: Bool
    if case .conversation(let activeId) = savedView, activeId == convId {
      isTargetCurrentlyActive = true
    } else {
      isTargetCurrentlyActive = false
    }

    // Case 1: Target conversation is already the active view.
    if isTargetCurrentlyActive {
      executeActiveConversationReattach(
        entry: entry,
        attemptAt: attemptAt,
        previousLastAttemptAt: previousLastAttemptAt,
        tmpRoot: tmpRoot,
        window: window,
        preregisterStore: preregisterStore,
        geminiFrontmost: geminiFrontmost,
        defaultPrefix: defaultPrefix,
        defaultSuffix: defaultSuffix,
        didSettleInPreCheck: didSettleActiveInPreCheck,
        emitFinalReceipt: emitFinalReceipt,
        handleTerminalFailure: handleTerminalFailure
      )
      return
    }

    // Case 2: Target conversation is in the background -> switch silently, send, and restore savedView.
    var didExpandSidebar = false
    if !AXSupport.isSidebarVisible(in: window), let toggle = AXSupport.findSidebarToggle(in: window) {
      _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      didExpandSidebar = true
      _ = AXSupport.waitFor(timeout: 2.0, pollMs: 80) { AXSupport.isSidebarVisible(in: window) ? true : nil }
    }

    var switchedView = false
    defer {
      if switchedView {
        AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
      }
      if didExpandSidebar, AXSupport.isSidebarVisible(in: window),
         let toggle = AXSupport.findSidebarToggle(in: window) {
        _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
      }
    }

    guard let convBtn = AgentDispatcher.findConversationButton(
      convId: convId,
      in: window,
      allowScrollTopRetry: true,
      scrollHint: SessionStore.shared.scrollHint(for: convId),
      allowScrollSearch: true
    ) else {
      handleTerminalFailure("failed", "conv_not_found_in_sidebar", window, nil)
      fputs("[\(ts())] [reattach] failed conv=\(convId) reason=conv_not_found_in_sidebar\n", stderr)
      return
    }
    let convRawLabel = AXSupport.axLabel(convBtn)
    if isWorkingSidebarLabel(convRawLabel) {
      deferForTurnInFlight(
        entry: entry,
        attemptAt: attemptAt,
        previousLastAttemptAt: previousLastAttemptAt,
        tmpRoot: tmpRoot,
        backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds
      )
      return
    }

    // If the sidebar was collapsed, `savedView` was `.unknown` even when `convId` is the active chat.
    // Route already-selected rows through the active-conversation path (typing grace, IME guard, draft-append).
    if AXSupport.isConversationRowSelected(convBtn) {
      executeActiveConversationReattach(
        entry: entry,
        attemptAt: attemptAt,
        previousLastAttemptAt: previousLastAttemptAt,
        tmpRoot: tmpRoot,
        window: window,
        preregisterStore: preregisterStore,
        geminiFrontmost: geminiFrontmost,
        defaultPrefix: defaultPrefix,
        defaultSuffix: defaultSuffix,
        didSettleInPreCheck: false,
        emitFinalReceipt: emitFinalReceipt,
        handleTerminalFailure: handleTerminalFailure
      )
      return
    }
    let convDisplayTitle = SessionManager.cleanDisplayTitle(from: convRawLabel)

    let pressErr = AXUIElementPerformAction(convBtn, kAXPressAction as CFString)
    if pressErr != .success && pressErr.rawValue != -25200 && pressErr.rawValue != -25205 {
      handleTerminalFailure("failed", "select_conv_err(\(pressErr.rawValue))", window, convDisplayTitle)
      fputs("[\(ts())] [reattach] failed conv=\(convId) reason=select_conv_err(\(pressErr.rawValue))\n", stderr)
      return
    }
    switchedView = true

    guard let composer = AXSupport.waitFor(timeout: 3.5, pollMs: 80, { () -> AXUIElement? in
      guard let btn = AgentDispatcher.findConversationButton(convId: convId, in: window),
            AXSupport.isConversationRowSelected(btn) else {
        return nil
      }
      return Self.findComposer(in: window)
    }) else {
      handleTerminalFailure("failed", "target_composer_timeout", window, convDisplayTitle)
      fputs("[\(ts())] [reattach] failed conv=\(convId) reason=target_composer_timeout\n", stderr)
      return
    }

    if Self.findStopButton(in: window, composer: composer) != nil {
      deferForTurnInFlight(
        entry: entry,
        attemptAt: attemptAt,
        previousLastAttemptAt: previousLastAttemptAt,
        tmpRoot: tmpRoot,
        backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds
      )
      return
    }
    if entry.ackedQueued || entry.lastReason == "turn_in_flight" {
      usleep(Self.turnIdleSettleUsec)
      if Self.findStopButton(in: window, composer: composer) != nil {
        deferForTurnInFlight(
          entry: entry,
          attemptAt: attemptAt,
          previousLastAttemptAt: previousLastAttemptAt,
          tmpRoot: tmpRoot,
          backoffSeconds: Self.backgroundTurnInFlightRetryBackoffSeconds
        )
        return
      }
    }

    if Self.composerHasAttachments(composer) {
      rollbackAttemptIfUnmodified(convId: convId, attemptAt: attemptAt, previousLastAttemptAt: previousLastAttemptAt)
      markPendingFallbackPrefill(convId: convId)
      upsertReattachAttention(
        convId: convId,
        title: convDisplayTitle,
        detail: "Draft has attachments",
        scrollHint: SessionStore.shared.scrollHint(for: convId)
      )
      emitFinalReceipt("manual", "draft_has_attachments")
      fputs("[\(ts())] [reattach] skipped (bg) conv=\(convId) reason=draft_has_attachments\n", stderr)
      return
    }

    // Preserve plain-text draft in background conversations across the re-attach send.
    let rawDraft = AXSupport.axValueStr(composer)
    let trimmedDraft = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    let savedPlainDraft: String? = (!trimmedDraft.isEmpty && trimmedDraft != defaultPrefix && trimmedDraft != defaultSuffix) ? rawDraft : nil

    let (msgText, entries) = Self.buildReattachMessage(store: preregisterStore)
    let sent = Self.writeComposerAndSend(window: window, composer: composer, text: msgText)
    if sent {
      if let draftToRestore = savedPlainDraft {
        usleep(120_000)
        let restoreComposer = Self.findComposer(in: window) ?? composer
        _ = AXUIElementSetAttributeValue(
          restoreComposer,
          kAXValueAttribute as CFString,
          draftToRestore as CFTypeRef
        )
      }
      clearFallbackPrefill(convId: convId)
      TakeoverOverlayController.shared.removeHumanAttentionItem(convId: convId, clearDismissed: true)
      TakeoverOverlayController.shared.triggerPulse(duration: 2.0, reason: "compaction_reattach")
      emitFinalReceipt("sent", "sent_bg")
      fputs("[\(ts())] [reattach] sent (bg) conv=\(convId) source=\(source) restoredDraft=\(savedPlainDraft != nil) mcps=\(entries.map(\.name))\n", stderr)
    } else {
      if let draftToRestore = savedPlainDraft {
        let restoreComposer = Self.findComposer(in: window) ?? composer
        _ = AXUIElementSetAttributeValue(
          restoreComposer,
          kAXValueAttribute as CFString,
          draftToRestore as CFTypeRef
        )
      }
      markPendingFallbackPrefill(convId: convId)
      handleTerminalFailure("failed", "send_failed", window, convDisplayTitle)
      fputs("[\(ts())] [reattach] failed (bg) conv=\(convId) reason=send_failed\n", stderr)
    }
  }
}
