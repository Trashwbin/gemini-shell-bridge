import ApplicationServices
import Darwin
import Foundation

// MARK: - Unified Per-Conversation Hook Event Bus

/// Watches `/tmp/gemini-shell-bridge-<uid>/hooks/pending/*.json` written by `gsb-hook`,
/// enforces strict per-conversation (`conv_id`) isolation for queues, circuit breakers,
/// and rate limits, dispatches normalized deliveries through `SafeTurnDispatcher`,
/// and writes atomic four-state receipts to `/tmp/gemini-shell-bridge-<uid>/hooks/results/<req_id>.json`.
///
/// Key invariants:
/// - Zero global single-file queue or global timestamp coupling (`reattach.json` and `last_mcp_call.json` are gone).
/// - Every event file is consumed atomically (symlink-hardened `O_NOFOLLOW`, 16 KB cap, unlinked on observation).
/// - Evicting an already-`ackedQueued` entry due to queue capacity or replacement always notifies
///   via `SafeTurnDispatcher.notifyQueuedTerminalFailure` (no silent drops).
/// - Per-`conv_id` circuit breaker resets only when that exact conversation completes a normal turn cycle.
final class HookEventBus {
  static let shared = HookEventBus()

  private static let maxRequestBytes: Int64 = 16 * 1024
  private static let defaultTtlSeconds: TimeInterval = 90.0
  private static let maxTtlSeconds: TimeInterval = 600.0
  private static let rapidTriggerWindowSeconds: TimeInterval = 30.0
  private static let rapidCooldownSeconds: TimeInterval = 180.0
  private static let unrecoveredLimit: Int = 2
  private static let unrecoveredCooldownSeconds: TimeInterval = 300.0
  private static let customWakeWindowSeconds: TimeInterval = 60.0
  private static let customWakeMaxPerWindow: Int = 6
  private static let deferredLogThrottleSeconds: TimeInterval = 15.0
  private static let maxDeferredRequests: Int = 16
  private static let receiptRetentionSeconds: TimeInterval = 120.0
  private static let ownSendGraceSeconds: TimeInterval = 10.0
  private static let defaultAgentWakeBatchWindowSeconds: TimeInterval = 5.0
  private static let maxBatchWindowSeconds: TimeInterval = 30.0
  private static let seenWakeTtlSeconds: TimeInterval = 86400.0

  struct HookDeliveryPolicy: Decodable {
    let ensure_mcp_mentions: [String]?
    let allow_background_switch: Bool?
    let fallback_prefill: Bool?
    let batch_window_seconds: Double?
  }

  struct HookEventMeta: Decodable {
    let task_id: String?
    let role: String?
    let result_path: String?
    let turn: Int?
    let wake_group: String?
    let task_status: String?
    let task_outcome: String?
  }

  struct HookEventEnvelope: Decodable {
    let schema_version: Int?
    let req_id: String?
    let kind: String
    let source: String?
    let conv_id: String
    let ts: Double?
    let ttl_seconds: Double?
    let delivery: HookDeliveryPolicy?
    let message: String?
    let meta: HookEventMeta?
  }

  private struct HookResultPayload: Encodable {
    let req_id: String
    let conv_id: String
    let kind: String
    let status: String
    let reason: String
    let ts: Int
  }

  private struct DeferredEvent {
    let reqId: String?
    let kind: String
    let convId: String
    let source: String
    let message: String?
    let ensureMcpMentions: [String]
    let allowBackgroundSwitch: Bool
    let fallbackPrefill: Bool
    let taskId: String?
    let requestedAt: Double
    let ttlSeconds: Double
    var lastLogAt: Double
    var lastReason: String
    var nextRetryAt: Double = 0
    var ackedQueued: Bool = false

    var queueKey: String {
      if let tid = taskId, !tid.isEmpty {
        return "\(convId)|\(kind)|\(tid)"
      }
      return "\(convId)|\(kind)"
    }
  }

  private struct ReattachBreakerState {
    var lastAttemptAt: Double = 0
    var lastSentAt: Double = 0
    var sawCompletedTurnAfterSend: Bool = false
    var consecutiveUnrecovered: Int = 0
    var trippedUntil: Double = 0
  }

  private struct PendingAgentWakeBatch {
    let convId: String
    let flushAt: Double
    let requestedAt: Double
    let ttlSeconds: Double
    var items: [AgentWakeupHook.WakeItem]
  }

  private let lock = NSLock()
  private var inFlight = false
  private var deferredByKey: [String: DeferredEvent] = [:]
  private var breakerByConv: [String: ReattachBreakerState] = [:]
  private var wakeTimestampsByConv: [String: [Double]] = [:]
  private var agentWakeBatchesByConv: [String: PendingAgentWakeBatch] = [:]
  private var seenAgentWakeKeys: [String: Double] = [:]

  private init() {}

  // MARK: - Cheap Idle Gate

  /// Cheap lock + directory check so the 0.5s dedicated timer does zero AX work when idle.
  func hasPendingWork() -> Bool {
    lock.lock()
    let hasDeferred = !deferredByKey.isEmpty || !agentWakeBatchesByConv.isEmpty
    lock.unlock()
    if hasDeferred { return true }

    let pendingDir = Self.resolveTmpRoot() + "/hooks/pending"
    guard let dir = Darwin.opendir(pendingDir) else { return false }
    defer { Darwin.closedir(dir) }
    while let ent = Darwin.readdir(dir) {
      let name = withUnsafePointer(to: &ent.pointee.d_name) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
      }
      if name == "." || name == ".." || name.hasPrefix(".") { continue }
      if name.hasSuffix(".json") { return true }
    }
    return false
  }

  // MARK: - Per-Conversation Activity Signals (Replaces Global last_mcp_call.json)

  /// Called by `ApproverEngine` when a specific conversation transitions `working -> idle`.
  func recordConversationTurnCompleted(convId: String) {
    let now = Date().timeIntervalSince1970
    lock.lock()
    defer { lock.unlock() }
    guard var state = breakerByConv[convId], state.lastSentAt > 0 else { return }
    if now > state.lastSentAt {
      state.sawCompletedTurnAfterSend = true
      breakerByConv[convId] = state
    }
  }

  /// Called by `ApproverEngine` when a specific conversation starts a new user-initiated turn (`working`).
  /// Resets that conversation's re-attach breaker ONLY if it is a fresh turn after the prior auto-send
  /// (ignoring the immediate `working` transition caused by our own re-attach message).
  func recordConversationTurnStarted(convId: String) {
    let now = Date().timeIntervalSince1970
    lock.lock()
    defer { lock.unlock() }
    guard var state = breakerByConv[convId], state.lastAttemptAt > 0 else { return }
    let pastOwnSendGrace = (state.lastSentAt == 0) || ((now - state.lastSentAt) >= Self.ownSendGraceSeconds)
    if state.sawCompletedTurnAfterSend || pastOwnSendGrace {
      state.consecutiveUnrecovered = 0
      state.trippedUntil = 0
      state.sawCompletedTurnAfterSend = false
      breakerByConv[convId] = state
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

  private static func ensurePrivateDirectory(_ path: String) -> Bool {
    if verifyPrivateDirectory(path) { return true }
    var st = Darwin.stat()
    if Darwin.lstat(path, &st) == 0 {
      return false
    }
    guard Darwin.mkdir(path, 0o700) == 0 || errno == EEXIST else { return false }
    _ = Darwin.chmod(path, 0o700)
    return verifyPrivateDirectory(path)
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

  private static func writeHookResult(
    reqId: String?,
    convId: String,
    kind: String,
    status: String,
    reason: String,
    tmpRoot: String
  ) {
    guard let reqId = reqId, isValidReqId(reqId), verifyPrivateDirectory(tmpRoot) else { return }
    let hooksDir = tmpRoot + "/hooks"
    let resultsDir = hooksDir + "/results"
    guard ensurePrivateDirectory(hooksDir), ensurePrivateDirectory(resultsDir) else { return }

    let now = Date().timeIntervalSince1970
    let payload = HookResultPayload(
      req_id: reqId,
      conv_id: convId,
      kind: kind,
      status: status,
      reason: reason,
      ts: Int(now)
    )
    guard let data = try? JSONEncoder().encode(payload) else { return }
    let nonce = UUID().uuidString.prefix(8)
    let tmpPath = "\(resultsDir)/.\(reqId).\(nonce).tmp"
    let dstPath = "\(resultsDir)/\(reqId).json"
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
    if let names = try? FileManager.default.contentsOfDirectory(atPath: resultsDir) {
      for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
        let fullPath = "\(resultsDir)/\(name)"
        if fullPath == dstPath { continue }
        var st = Darwin.stat()
        if Darwin.lstat(fullPath, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFREG,
           st.st_uid == getuid(),
           (now - Double(st.st_mtimespec.tv_sec)) > receiptRetentionSeconds {
          _ = Darwin.unlink(fullPath)
        }
      }
    }
  }

  private static func consumePendingEvents(tmpRoot: String) -> [HookEventEnvelope] {
    guard verifyPrivateDirectory(tmpRoot) else { return [] }
    let hooksDir = tmpRoot + "/hooks"
    let pendingDir = hooksDir + "/pending"
    guard verifyPrivateDirectory(hooksDir), verifyPrivateDirectory(pendingDir) else { return [] }

    guard let names = try? FileManager.default.contentsOfDirectory(atPath: pendingDir) else {
      return []
    }
    let jsonFiles = names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
    guard !jsonFiles.isEmpty else { return [] }

    let now = Date().timeIntervalSince1970
    var envelopes: [HookEventEnvelope] = []
    for name in jsonFiles {
      let fullPath = "\(pendingDir)/\(name)"
      var st = Darwin.stat()
      guard Darwin.lstat(fullPath, &st) == 0 else { continue }
      // Always unlink once observed so malformed/symlink files never spin.
      defer { _ = Darwin.unlink(fullPath) }

      guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
        fputs("[\(ts())] [hooks] rejected unsafe pending file=\(name)\n", stderr)
        continue
      }
      guard let data = readOwnedRegularFile(fullPath, maxBytes: maxRequestBytes) else {
        fputs("[\(ts())] [hooks] ignored empty or oversized pending file=\(name)\n", stderr)
        continue
      }
      guard let env = try? JSONDecoder().decode(HookEventEnvelope.self, from: data) else {
        fputs("[\(ts())] [hooks] ignored malformed pending file=\(name)\n", stderr)
        continue
      }
      guard isValidConvId(env.conv_id) else {
        fputs("[\(ts())] [hooks] rejected invalid conv_id=[\(env.conv_id)] file=\(name)\n", stderr)
        writeHookResult(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "invalid_conv_id", tmpRoot: tmpRoot)
        continue
      }
      let ttl = min(maxTtlSeconds, max(10.0, env.ttl_seconds ?? defaultTtlSeconds))
      if let reqTs = env.ts, reqTs > 0, (now - reqTs) > ttl {
        fputs("[\(ts())] [hooks] ignored stale event kind=\(env.kind) conv=\(env.conv_id) age=\(Int(now - reqTs))s\n", stderr)
        writeHookResult(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "stale_event", tmpRoot: tmpRoot)
        continue
      }
      envelopes.append(env)
    }
    return envelopes
  }

  // MARK: - Per-Conversation Circuit Breakers & Rate Limits

  private func evaluateAndRecordCompactionBreaker(
    convId: String,
    now: Double
  ) -> (blockedReason: String?, previousLastAttemptAt: Double) {
    lock.lock()
    defer { lock.unlock() }

    if breakerByConv.count > 200 {
      breakerByConv = breakerByConv.filter { now - $0.value.lastAttemptAt < 86400.0 }
    }

    var state = breakerByConv[convId] ?? ReattachBreakerState()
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

  private func rollbackCompactionAttemptIfUnmodified(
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

  private func recordCompactionSent(convId: String, sentAt: Double) {
    lock.lock()
    defer { lock.unlock() }
    var state = breakerByConv[convId] ?? ReattachBreakerState()
    state.lastSentAt = sentAt
    state.sawCompletedTurnAfterSend = false
    breakerByConv[convId] = state
  }

  private func checkAndRecordWakeRateLimit(convId: String, now: Double) -> String? {
    lock.lock()
    defer { lock.unlock() }
    let cutoff = now - Self.customWakeWindowSeconds
    var recent = (wakeTimestampsByConv[convId] ?? []).filter { $0 >= cutoff }
    if recent.count >= Self.customWakeMaxPerWindow {
      wakeTimestampsByConv[convId] = recent
      return "rate_limited(\(Self.customWakeMaxPerWindow)_per_\(Int(Self.customWakeWindowSeconds))s)"
    }
    recent.append(now)
    wakeTimestampsByConv[convId] = recent
    return nil
  }

  private func rollbackWakeRateLimit(convId: String, timestamp: Double) {
    lock.lock()
    defer { lock.unlock() }
    guard var recent = wakeTimestampsByConv[convId],
          let idx = recent.lastIndex(of: timestamp) else { return }
    recent.remove(at: idx)
    wakeTimestampsByConv[convId] = recent
  }

  // MARK: - Deferred Queue Management (Zero Silent Evictions)

  private func notifyTerminalDrop(_ entry: DeferredEvent, reason: String, tmpRoot: String, statusWhenUnacked: String) {
    let isReattach = (entry.kind == CompactionReattachHook.kind)
    let detailPrefix = isReattach ? "Auto re-attach failed" : "Hook delivery failed"
    if isReattach && entry.fallbackPrefill {
      SafeTurnDispatcher.shared.markPendingFallbackPrefill(convId: entry.convId)
    }
    if !entry.ackedQueued {
      Self.writeHookResult(
        reqId: entry.reqId,
        convId: entry.convId,
        kind: entry.kind,
        status: statusWhenUnacked,
        reason: reason,
        tmpRoot: tmpRoot
      )
    } else {
      SafeTurnDispatcher.shared.notifyQueuedTerminalFailure(
        convId: entry.convId,
        reason: reason,
        detailPrefix: detailPrefix,
        fallbackPrefill: isReattach && entry.fallbackPrefill
      )
    }
    fputs("[\(ts())] [hooks] dropped kind=\(entry.kind) conv=\(entry.convId) reason=\(reason)\n", stderr)
  }

  private func deferForRetry(
    _ entry: DeferredEvent,
    reason: String,
    detail: String = "",
    tmpRoot: String,
    backoffSeconds: TimeInterval
  ) {
    let now = Date().timeIntervalSince1970
    let remaining = entry.ttlSeconds - (now - entry.requestedAt)
    if remaining <= 0 {
      notifyTerminalDrop(entry, reason: "deferred_timeout(\(reason))", tmpRoot: tmpRoot, statusWhenUnacked: "manual")
      return
    }

    let shouldLog = entry.lastLogAt == 0
      || entry.lastReason != reason
      || (now - entry.lastLogAt) >= Self.deferredLogThrottleSeconds
    let updated = DeferredEvent(
      reqId: entry.reqId,
      kind: entry.kind,
      convId: entry.convId,
      source: entry.source,
      message: entry.message,
      ensureMcpMentions: entry.ensureMcpMentions,
      allowBackgroundSwitch: entry.allowBackgroundSwitch,
      fallbackPrefill: entry.fallbackPrefill,
      taskId: entry.taskId,
      requestedAt: entry.requestedAt,
      ttlSeconds: entry.ttlSeconds,
      lastLogAt: shouldLog ? now : entry.lastLogAt,
      lastReason: reason,
      nextRetryAt: now + backoffSeconds,
      ackedQueued: entry.ackedQueued
    )

    var evictedByCapacity: DeferredEvent? = nil
    var supersededEntry: DeferredEvent? = nil
    lock.lock()
    if let existing = deferredByKey[updated.queueKey], existing.requestedAt > updated.requestedAt {
      // A newer event for the same (convId, kind[, taskId]) arrived while we were running.
      supersededEntry = updated
    } else {
      deferredByKey[updated.queueKey] = updated
      if deferredByKey.count > Self.maxDeferredRequests,
         let oldestKey = deferredByKey.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key {
        evictedByCapacity = deferredByKey.removeValue(forKey: oldestKey)
      }
    }
    lock.unlock()

    if let superseded = supersededEntry, !superseded.ackedQueued {
      Self.writeHookResult(
        reqId: superseded.reqId,
        convId: superseded.convId,
        kind: superseded.kind,
        status: "failed",
        reason: "superseded_by_newer",
        tmpRoot: tmpRoot
      )
    }
    if let dropped = evictedByCapacity {
      notifyTerminalDrop(dropped, reason: "evicted_queue_capacity", tmpRoot: tmpRoot, statusWhenUnacked: "failed")
    }

    if shouldLog {
      let suffix = detail.isEmpty ? "" : " \(detail)"
      fputs(
        "[\(ts())] [hooks] deferred kind=\(entry.kind) conv=\(entry.convId) reason=\(reason)\(suffix) retryWindowRemaining=\(Int(ceil(remaining)))s\n",
        stderr
      )
    }
  }

  // MARK: - Polling Entrypoint (Called from ApproverEngine on hookQueue)

  func pollAndHandleIfNeeded(
    livePids: [pid_t],
    preregisterStore: McpPreregisterStore,
    geminiFrontmost: Bool,
    queue: DispatchQueue
  ) {
    let tmpRoot = Self.resolveTmpRoot()
    let now = Date().timeIntervalSince1970
    SafeTurnDispatcher.shared.pruneExpiredState(now: now)

    let freshEvents = Self.consumePendingEvents(tmpRoot: tmpRoot)

    var expiredEntries: [DeferredEvent] = []
    var evictedEntries: [DeferredEvent] = []
    var supersededEntries: [DeferredEvent] = []
    var immediateReceipts: [(reqId: String?, convId: String, kind: String, status: String, reason: String)] = []
    var candidate: DeferredEvent? = nil

    lock.lock()
    if seenAgentWakeKeys.count > 500 {
      seenAgentWakeKeys = seenAgentWakeKeys.filter { (now - $0.value) < Self.seenWakeTtlSeconds }
    }

    for env in freshEvents {
      let reqAt: Double
      if let tsVal = env.ts, tsVal.isFinite && tsVal > 0 && tsVal <= now + 5.0 {
        reqAt = tsVal
      } else {
        reqAt = now
      }
      let ttl = min(Self.maxTtlSeconds, max(10.0, env.ttl_seconds ?? Self.defaultTtlSeconds))

      if env.kind == AgentWakeupHook.kind {
        let taskId = (env.meta?.task_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let turn = max(1, env.meta?.turn ?? 1)
        if !taskId.isEmpty {
          let dedupKey = "\(env.conv_id)|\(taskId)|\(turn)"
          if let prevAt = seenAgentWakeKeys[dedupKey], (now - prevAt) < Self.seenWakeTtlSeconds {
            immediateReceipts.append((env.req_id, env.conv_id, env.kind, "sent", "duplicate_ignored"))
            continue
          }
          seenAgentWakeKeys[dedupKey] = now
        }
        let wakeItem = AgentWakeupHook.WakeItem(
          reqId: env.req_id,
          taskId: taskId,
          turn: turn,
          role: (env.meta?.role ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
          resultPath: (env.meta?.result_path ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
          taskStatus: (env.meta?.task_status ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
          taskOutcome: (env.meta?.task_outcome ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
          wakeGroup: (env.meta?.wake_group ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
          message: env.message ?? "",
          ensureMcpMentions: env.delivery?.ensure_mcp_mentions ?? [SafeTurnDispatcher.localBridgeMcpName],
          allowBackgroundSwitch: env.delivery?.allow_background_switch ?? true,
          fallbackPrefill: env.delivery?.fallback_prefill ?? true,
          source: env.source ?? "gsb_agent"
        )
        let batchWindow = min(
          Self.maxBatchWindowSeconds,
          max(0.0, env.delivery?.batch_window_seconds ?? Self.defaultAgentWakeBatchWindowSeconds)
        )
        if batchWindow > 0 {
          if var existing = agentWakeBatchesByConv[env.conv_id] {
            existing.items.append(wakeItem)
            agentWakeBatchesByConv[env.conv_id] = existing
          } else {
            agentWakeBatchesByConv[env.conv_id] = PendingAgentWakeBatch(
              convId: env.conv_id,
              flushAt: now + batchWindow,
              requestedAt: reqAt,
              ttlSeconds: ttl,
              items: [wakeItem]
            )
          }
          immediateReceipts.append((env.req_id, env.conv_id, env.kind, "queued", "batched_with_window"))
          continue
        }
        let singleMsg = AgentWakeupHook.buildCombinedMessage(items: [wakeItem])
        let singleMentions = AgentWakeupHook.combinedMentions(items: [wakeItem])
        let item = DeferredEvent(
          reqId: env.req_id,
          kind: env.kind,
          convId: env.conv_id,
          source: wakeItem.source,
          message: singleMsg,
          ensureMcpMentions: singleMentions,
          allowBackgroundSwitch: wakeItem.allowBackgroundSwitch,
          fallbackPrefill: wakeItem.fallbackPrefill,
          taskId: taskId.isEmpty ? nil : taskId,
          requestedAt: reqAt,
          ttlSeconds: ttl,
          lastLogAt: 0,
          lastReason: "",
          nextRetryAt: 0,
          ackedQueued: false
        )
        if let replaced = deferredByKey.updateValue(item, forKey: item.queueKey), !replaced.ackedQueued {
          supersededEntries.append(replaced)
        }
      } else {
        let item = DeferredEvent(
          reqId: env.req_id,
          kind: env.kind,
          convId: env.conv_id,
          source: env.source ?? "gsb-hook",
          message: env.message,
          ensureMcpMentions: env.delivery?.ensure_mcp_mentions ?? [],
          allowBackgroundSwitch: env.delivery?.allow_background_switch ?? true,
          fallbackPrefill: env.delivery?.fallback_prefill ?? (env.kind == CompactionReattachHook.kind),
          taskId: env.meta?.task_id,
          requestedAt: reqAt,
          ttlSeconds: ttl,
          lastLogAt: 0,
          lastReason: "",
          nextRetryAt: 0,
          ackedQueued: false
        )
        if let replaced = deferredByKey.updateValue(item, forKey: item.queueKey), !replaced.ackedQueued {
          supersededEntries.append(replaced)
        }
      }
      while deferredByKey.count > Self.maxDeferredRequests,
            let oldestKey = deferredByKey.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key,
            let removed = deferredByKey.removeValue(forKey: oldestKey) {
        evictedEntries.append(removed)
      }
    }

    // Flush any `gsb_task_done` batch windows whose deadline has elapsed.
    if !agentWakeBatchesByConv.isEmpty {
      for (cid, batch) in agentWakeBatchesByConv where now >= batch.flushAt {
        agentWakeBatchesByConv.removeValue(forKey: cid)
        let msg = AgentWakeupHook.buildCombinedMessage(items: batch.items)
        let mentions = AgentWakeupHook.combinedMentions(items: batch.items)
        let allowBg = batch.items.allSatisfy(\.allowBackgroundSwitch)
        let fallback = batch.items.contains(where: \.fallbackPrefill)
        let batchKeyId = "batch-\(Int(now))-\(batch.items.count)"
        let item = DeferredEvent(
          reqId: nil,
          kind: AgentWakeupHook.kind,
          convId: cid,
          source: batch.items.first?.source ?? "gsb_agent",
          message: msg,
          ensureMcpMentions: mentions,
          allowBackgroundSwitch: allowBg,
          fallbackPrefill: fallback,
          taskId: batchKeyId,
          requestedAt: batch.requestedAt,
          ttlSeconds: batch.ttlSeconds,
          lastLogAt: 0,
          lastReason: "",
          nextRetryAt: 0,
          ackedQueued: true
        )
        deferredByKey[item.queueKey] = item
        while deferredByKey.count > Self.maxDeferredRequests,
              let oldestKey = deferredByKey.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key,
              let removed = deferredByKey.removeValue(forKey: oldestKey) {
          evictedEntries.append(removed)
        }
      }
    }

    if !deferredByKey.isEmpty {
      for (key, entry) in deferredByKey {
        if (now - entry.requestedAt) > entry.ttlSeconds {
          deferredByKey.removeValue(forKey: key)
          expiredEntries.append(entry)
        }
      }
    }

    if !inFlight,
       let oldest = deferredByKey.values
         .filter({ $0.nextRetryAt <= now })
         .min(by: { $0.requestedAt < $1.requestedAt }) {
      deferredByKey.removeValue(forKey: oldest.queueKey)
      inFlight = true
      candidate = oldest
    }
    lock.unlock()

    for rec in immediateReceipts {
      Self.writeHookResult(
        reqId: rec.reqId,
        convId: rec.convId,
        kind: rec.kind,
        status: rec.status,
        reason: rec.reason,
        tmpRoot: tmpRoot
      )
    }
    for superseded in supersededEntries {
      Self.writeHookResult(
        reqId: superseded.reqId,
        convId: superseded.convId,
        kind: superseded.kind,
        status: "failed",
        reason: "superseded_by_newer",
        tmpRoot: tmpRoot
      )
    }
    for dropped in evictedEntries {
      notifyTerminalDrop(dropped, reason: "evicted_queue_capacity", tmpRoot: tmpRoot, statusWhenUnacked: "failed")
    }
    for item in expiredEntries {
      let reason = item.lastReason.isEmpty ? "expired" : item.lastReason
      notifyTerminalDrop(item, reason: "deferred_timeout(\(reason))", tmpRoot: tmpRoot, statusWhenUnacked: "manual")
    }

    guard let entry = candidate else { return }

    // Validate kind & build delivery request before acquiring breaker/rate-limit slots.
    let deliveryReq: SafeTurnDispatcher.DeliveryRequest
    var previousCompactionAttemptAt: Double = 0

    switch entry.kind {
    case CompactionReattachHook.kind:
      let (blockedReason, prevAttempt) = evaluateAndRecordCompactionBreaker(convId: entry.convId, now: now)
      if let blockedReason = blockedReason {
        lock.lock()
        inFlight = false
        lock.unlock()
        notifyTerminalDrop(entry, reason: blockedReason, tmpRoot: tmpRoot, statusWhenUnacked: "failed")
        return
      }
      previousCompactionAttemptAt = prevAttempt
      deliveryReq = CompactionReattachHook.buildDelivery(
        convId: entry.convId,
        source: entry.source,
        customMessage: entry.message,
        extraMentions: entry.ensureMcpMentions,
        allowBackgroundSwitch: entry.allowBackgroundSwitch,
        fallbackPrefill: entry.fallbackPrefill,
        ackedQueued: entry.ackedQueued,
        lastReason: entry.lastReason,
        preregisterStore: preregisterStore
      )

    case AgentWakeupHook.kind:
      let rawMsg = (entry.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawMsg.isEmpty else {
        lock.lock()
        inFlight = false
        lock.unlock()
        notifyTerminalDrop(entry, reason: "empty_wake_message", tmpRoot: tmpRoot, statusWhenUnacked: "failed")
        return
      }
      if let rateErr = checkAndRecordWakeRateLimit(convId: entry.convId, now: now) {
        lock.lock()
        inFlight = false
        lock.unlock()
        notifyTerminalDrop(entry, reason: rateErr, tmpRoot: tmpRoot, statusWhenUnacked: "failed")
        return
      }
      deliveryReq = AgentWakeupHook.buildDelivery(
        convId: entry.convId,
        source: entry.source,
        messageText: rawMsg,
        mentionNames: entry.ensureMcpMentions,
        allowBackgroundSwitch: entry.allowBackgroundSwitch,
        fallbackPrefill: entry.fallbackPrefill,
        ackedQueued: entry.ackedQueued,
        lastReason: entry.lastReason,
        preregisterStore: preregisterStore
      )

    case "wake", "custom_wakeup":
      let rawMsg = (entry.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawMsg.isEmpty else {
        lock.lock()
        inFlight = false
        lock.unlock()
        notifyTerminalDrop(entry, reason: "empty_wake_message", tmpRoot: tmpRoot, statusWhenUnacked: "failed")
        return
      }
      if let rateErr = checkAndRecordWakeRateLimit(convId: entry.convId, now: now) {
        lock.lock()
        inFlight = false
        lock.unlock()
        notifyTerminalDrop(entry, reason: rateErr, tmpRoot: tmpRoot, statusWhenUnacked: "failed")
        return
      }
      let finalMsg = SafeTurnDispatcher.appendMissingMentions(
        to: rawMsg,
        mentionNames: entry.ensureMcpMentions,
        preregisterStore: preregisterStore
      )
      deliveryReq = SafeTurnDispatcher.DeliveryRequest(
        convId: entry.convId,
        source: entry.source,
        messageText: finalMsg,
        mentionNames: entry.ensureMcpMentions,
        allowBackgroundSwitch: entry.allowBackgroundSwitch,
        fallbackPrefill: entry.fallbackPrefill,
        pulseReason: "hook_wake",
        attentionReasonKey: "attention.reason.reattach_draft",
        attentionDetailPrefix: "Hook wake failed",
        ackedQueued: entry.ackedQueued,
        lastReason: entry.lastReason
      )

    default:
      lock.lock()
      inFlight = false
      lock.unlock()
      notifyTerminalDrop(entry, reason: "unsupported_kind(\(entry.kind))", tmpRoot: tmpRoot, statusWhenUnacked: "failed")
      return
    }

    let isCompaction = (entry.kind == CompactionReattachHook.kind)
    queue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.lock.lock()
        self.inFlight = false
        self.lock.unlock()
      }
      autoreleasepool {
        let outcome = SafeTurnDispatcher.shared.deliver(
          request: deliveryReq,
          livePids: livePids,
          preregisterStore: preregisterStore,
          geminiFrontmost: geminiFrontmost
        )
        self.handleDeliveryOutcome(
          outcome: outcome,
          entry: entry,
          isCompaction: isCompaction,
          attemptAt: now,
          previousCompactionAttemptAt: previousCompactionAttemptAt,
          tmpRoot: tmpRoot
        )
      }
    }
  }

  private func handleDeliveryOutcome(
    outcome: SafeTurnDispatcher.DeliveryOutcome,
    entry: DeferredEvent,
    isCompaction: Bool,
    attemptAt: Double,
    previousCompactionAttemptAt: Double,
    tmpRoot: String
  ) {
    let rollbackQuota = {
      if isCompaction {
        self.rollbackCompactionAttemptIfUnmodified(
          convId: entry.convId,
          attemptAt: attemptAt,
          previousLastAttemptAt: previousCompactionAttemptAt
        )
      } else {
        self.rollbackWakeRateLimit(convId: entry.convId, timestamp: attemptAt)
      }
    }

    switch outcome {
    case .sent(let mode):
      if isCompaction {
        recordCompactionSent(convId: entry.convId, sentAt: Date().timeIntervalSince1970)
      }
      if !entry.ackedQueued {
        Self.writeHookResult(
          reqId: entry.reqId,
          convId: entry.convId,
          kind: entry.kind,
          status: "sent",
          reason: mode,
          tmpRoot: tmpRoot
        )
      }

    case .deferred(let reason, let detail, let backoffSeconds, let isTurnInFlight):
      rollbackQuota()
      var nextEntry = entry
      if isTurnInFlight && !nextEntry.ackedQueued {
        Self.writeHookResult(
          reqId: nextEntry.reqId,
          convId: nextEntry.convId,
          kind: nextEntry.kind,
          status: "queued",
          reason: "waiting_for_turn_idle",
          tmpRoot: tmpRoot
        )
        nextEntry.ackedQueued = true
      }
      deferForRetry(
        nextEntry,
        reason: reason,
        detail: detail,
        tmpRoot: tmpRoot,
        backoffSeconds: backoffSeconds
      )

    case .manual(let reason):
      rollbackQuota()
      if !entry.ackedQueued {
        Self.writeHookResult(
          reqId: entry.reqId,
          convId: entry.convId,
          kind: entry.kind,
          status: "manual",
          reason: reason,
          tmpRoot: tmpRoot
        )
      }

    case .failed(let reason, let title):
      if entry.ackedQueued {
        SafeTurnDispatcher.shared.notifyQueuedTerminalFailure(
          convId: entry.convId,
          reason: reason,
          detailPrefix: isCompaction ? "Auto re-attach failed" : "Hook wake failed",
          fallbackPrefill: isCompaction && entry.fallbackPrefill,
          title: title
        )
      } else {
        Self.writeHookResult(
          reqId: entry.reqId,
          convId: entry.convId,
          kind: entry.kind,
          status: "failed",
          reason: reason,
          tmpRoot: tmpRoot
        )
      }
    }
  }
}
