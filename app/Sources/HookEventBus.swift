import ApplicationServices
import Darwin
import Foundation

// MARK: - Unified Per-Conversation Hook Event Bus

struct HookAuditEntry: Equatable {
  let ts: Double
  let reqId: String
  let convId: String
  let kind: String
  let status: String
  let reason: String
}

struct HookTrippedConversation: Equatable {
  let convId: String
  let consecutiveAutoDispatches: Int
  let maxAllowed: Int
  let cooldownRemainingSeconds: Int
}

struct HooksRuntimeSnapshot: Equatable {
  let isPaused: Bool
  let pendingDeferredCount: Int
  let trippedConversations: [HookTrippedConversation]
  let recentLogs: [HookAuditEntry]
}

/// Watches `/tmp/gemini-shell-bridge-<uid>/hooks/pending/*.json` written by `gsb-hook`,
/// enforces strict per-conversation (`conv_id`) isolation for queues, persistent circuit breakers,
/// and rate limits, dispatches normalized deliveries through `SafeTurnDispatcher`,
/// and writes atomic four-state receipts to `/tmp/gemini-shell-bridge-<uid>/hooks/results/<req_id>.json`.
///
/// Key invariants:
/// - Zero global single-file queue or global timestamp coupling (`reattach.json` and `last_mcp_call.json` are gone).
/// - Every event file is consumed atomically (symlink-hardened `O_NOFOLLOW`, 16 KB cap, unlinked on observation).
/// - Disabled or paused hooks short-circuit immediately with `hook_disabled_by_user` / `paused_by_user` (never mutates SKILL.md).
/// - Consecutive auto-dispatch counts persist to `hooks-breaker-state.json` (0600) so restarts never reset runaway loops.
/// - Evicting or cancelling an already-`ackedQueued` entry always notifies via `SafeTurnDispatcher.notifyQueuedTerminalFailure`.
/// - Per-`conv_id` circuit breaker resets only when that exact conversation receives a genuine human-initiated turn
///   or explicit user reset in `Tab.hooks`.
final class HookEventBus {
  static let shared = HookEventBus()
  static let stateDidChangeNotification = Notification.Name("com.gemini-shell-bridge.hookBusStateDidChange")

  private static let maxRequestBytes: Int64 = 16 * 1024
  private static let defaultTtlSeconds: TimeInterval = 600.0
  private static let maxTtlSeconds: TimeInterval = 1800.0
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
  private static let maxAuditEntries: Int = 20
  private static let breakerRetentionSeconds: TimeInterval = 86400.0

  struct HookDeliveryPolicy: Decodable {
    let ensure_mcp_mentions: [String]?
    let allow_background_switch: Bool?
    let fallback_prefill: Bool?
  }

  struct HookEventMeta: Decodable {
    let task_id: String?
    let role: String?
    let result_path: String?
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
    let uniqueId: String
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
      if kind == CompactionReattachHook.kind {
        return "\(convId)|\(kind)"
      }
      let suffix = (reqId?.isEmpty == false) ? reqId! : uniqueId
      return "\(convId)|\(kind)|\(suffix)"
    }
  }

  private struct ReattachBreakerState {
    var lastAttemptAt: Double = 0
    var lastSentAt: Double = 0
    var sawCompletedTurnAfterSend: Bool = false
    var consecutiveUnrecovered: Int = 0
    var trippedUntil: Double = 0
  }

  private struct PersistedAutoDispatchState: Codable {
    var consecutiveAutoDispatches: Int
    var lastAutoDispatchAt: Double
    var sawCompletedTurnAfterSend: Bool
    var updatedAt: Double

    enum CodingKeys: String, CodingKey {
      case consecutiveAutoDispatches = "consecutive_auto_dispatches"
      case lastAutoDispatchAt = "last_auto_dispatch_at"
      case sawCompletedTurnAfterSend = "saw_completed_turn_after_send"
      case updatedAt = "updated_at"
    }
  }

  private struct PersistedBreakerFile: Codable {
    var version: Int = 1
    var conversations: [String: PersistedAutoDispatchState]
  }

  private let lock = NSLock()
  private let breakerStateURL: URL
  private var inFlight = false
  private var isPaused = false
  private var queueClearEpoch: UInt64 = 0
  private var deferredByKey: [String: DeferredEvent] = [:]
  private var breakerByConv: [String: ReattachBreakerState] = [:]
  private var autoDispatchByConv: [String: PersistedAutoDispatchState] = [:]
  private var wakeTimestampsByConv: [String: [Double]] = [:]
  private var recentAuditEntries: [HookAuditEntry] = []

  private init(breakerStateURL: URL? = nil) {
    self.breakerStateURL = breakerStateURL
      ?? HooksConfigStore.resolveDataDirURL().appendingPathComponent("hooks-breaker-state.json")
    loadBreakerStateFromDiskLocked()
  }

  // MARK: - Persistent Consecutive Auto-Dispatch Breaker (0600 Atomic Storage)

  private func loadBreakerStateFromDiskLocked() {
    let fm = FileManager.default
    guard fm.fileExists(atPath: breakerStateURL.path),
          let data = try? Data(contentsOf: breakerStateURL),
          let decoded = try? JSONDecoder().decode(PersistedBreakerFile.self, from: data) else {
      return
    }
    let now = Date().timeIntervalSince1970
    autoDispatchByConv = decoded.conversations.filter {
      Self.isValidConvId($0.key) && (now - $0.value.updatedAt) <= Self.breakerRetentionSeconds
    }
  }

  private func persistBreakerStateLocked() {
    let now = Date().timeIntervalSince1970
    autoDispatchByConv = autoDispatchByConv.filter {
      (now - $0.value.updatedAt) <= Self.breakerRetentionSeconds && $0.value.consecutiveAutoDispatches > 0
    }
    let dir = breakerStateURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let payload = PersistedBreakerFile(version: 1, conversations: autoDispatchByConv)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(payload) else { return }

    let tmpPath = dir.appendingPathComponent(
      ".hooks-breaker.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp"
    ).path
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
    if wroteAll {
      _ = Darwin.fchmod(fd, 0o600)
    }
    Darwin.close(fd)
    if wroteAll {
      if Darwin.rename(tmpPath, breakerStateURL.path) != 0 {
        _ = Darwin.unlink(tmpPath)
      }
    } else {
      _ = Darwin.unlink(tmpPath)
    }
  }

  private func notifyStateChanged() {
    NotificationCenter.default.post(name: Self.stateDidChangeNotification, object: self)
  }

  private func appendAuditEntry(
    reqId: String?,
    convId: String,
    kind: String,
    status: String,
    reason: String,
    ts: Double = Date().timeIntervalSince1970
  ) {
    let entry = HookAuditEntry(
      ts: ts,
      reqId: reqId ?? "-",
      convId: convId,
      kind: kind,
      status: status,
      reason: reason
    )
    lock.lock()
    recentAuditEntries.insert(entry, at: 0)
    if recentAuditEntries.count > Self.maxAuditEntries {
      recentAuditEntries.removeLast(recentAuditEntries.count - Self.maxAuditEntries)
    }
    lock.unlock()
    notifyStateChanged()
  }

  // MARK: - UI Observability & Kill Switch API

  func runtimeSnapshot() -> HooksRuntimeSnapshot {
    let now = Date().timeIntervalSince1970
    let maxAllowed = HooksConfigStore.shared.snapshot().maxConsecutiveAutoTurns
    lock.lock()
    let paused = isPaused
    let pendingCount = deferredByKey.count
    let logs = recentAuditEntries

    var trippedMap: [String: HookTrippedConversation] = [:]
    for (cid, state) in autoDispatchByConv
      where (now - state.updatedAt) <= Self.breakerRetentionSeconds
        && state.consecutiveAutoDispatches >= maxAllowed {
      trippedMap[cid] = HookTrippedConversation(
        convId: cid,
        consecutiveAutoDispatches: state.consecutiveAutoDispatches,
        maxAllowed: maxAllowed,
        cooldownRemainingSeconds: 0
      )
    }
    for (cid, state) in breakerByConv where state.trippedUntil > now {
      let rem = Int(ceil(state.trippedUntil - now))
      let existingCount = trippedMap[cid]?.consecutiveAutoDispatches
        ?? (autoDispatchByConv[cid]?.consecutiveAutoDispatches ?? 0)
      trippedMap[cid] = HookTrippedConversation(
        convId: cid,
        consecutiveAutoDispatches: existingCount,
        maxAllowed: maxAllowed,
        cooldownRemainingSeconds: rem
      )
    }
    lock.unlock()

    let tripped = trippedMap.values.sorted { lhs, rhs in
      if lhs.consecutiveAutoDispatches != rhs.consecutiveAutoDispatches {
        return lhs.consecutiveAutoDispatches > rhs.consecutiveAutoDispatches
      }
      return lhs.convId < rhs.convId
    }
    return HooksRuntimeSnapshot(
      isPaused: paused,
      pendingDeferredCount: pendingCount,
      trippedConversations: tripped,
      recentLogs: logs
    )
  }

  func setPaused(_ paused: Bool) {
    lock.lock()
    let changed = (isPaused != paused)
    isPaused = paused
    lock.unlock()
    if changed {
      fputs("[\(ts())] [hooks] paused=\(paused)\n", stderr)
      notifyStateChanged()
    }
  }

  @discardableResult
  func clearPendingQueue() -> Int {
    let tmpRoot = Self.resolveTmpRoot()
    lock.lock()
    queueClearEpoch &+= 1
    let drained = Array(deferredByKey.values)
    deferredByKey.removeAll()
    lock.unlock()

    for entry in drained {
      notifyTerminalDrop(
        entry,
        reason: "cancelled_by_user",
        tmpRoot: tmpRoot,
        statusWhenUnacked: "failed",
        allowFallbackPrefill: false,
        notifyAttentionOnAcked: false
      )
    }
    if !drained.isEmpty {
      fputs("[\(ts())] [hooks] cleared \(drained.count) pending queued event(s) by user\n", stderr)
    }
    notifyStateChanged()
    return drained.count
  }

  @discardableResult
  func resetAllCircuitBreakers() -> Int {
    lock.lock()
    let count = Set(breakerByConv.keys).union(autoDispatchByConv.keys).count
    breakerByConv.removeAll()
    autoDispatchByConv.removeAll()
    persistBreakerStateLocked()
    lock.unlock()
    fputs("[\(ts())] [hooks] reset all circuit breakers (conversations=\(count))\n", stderr)
    notifyStateChanged()
    return count
  }

  /// Called on `NSWorkspace.didWakeNotification` so stale queued events never fire hours later after sleep.
  func pruneExpiredOnSystemWake() {
    let tmpRoot = Self.resolveTmpRoot()
    let now = Date().timeIntervalSince1970
    SafeTurnDispatcher.shared.pruneExpiredState(now: now)
    var expired: [DeferredEvent] = []
    lock.lock()
    for (key, entry) in deferredByKey {
      if (now - entry.requestedAt) > entry.ttlSeconds {
        deferredByKey.removeValue(forKey: key)
        expired.append(entry)
      }
    }
    lock.unlock()
    for item in expired {
      let expiredReason = item.lastReason.isEmpty ? "expired" : "expired(\(item.lastReason))"
      notifyTerminalDrop(
        item,
        reason: expiredReason,
        tmpRoot: tmpRoot,
        statusWhenUnacked: "failed",
        allowFallbackPrefill: false
      )
    }
    if !expired.isEmpty {
      fputs("[\(ts())] [hooks] pruned \(expired.count) expired event(s) after system wake\n", stderr)
    }
  }

  // MARK: - Cheap Idle Gate

  /// Cheap lock + directory check so the 0.5s dedicated timer does zero AX work when idle.
  func hasPendingWork() -> Bool {
    lock.lock()
    let hasDeferred = !deferredByKey.isEmpty
    lock.unlock()
    if hasDeferred { return true }

    let tmpRoot = Self.resolveTmpRoot()
    let hooksDir = tmpRoot + "/hooks"
    let pendingDir = hooksDir + "/pending"
    guard Self.verifyPrivateDirectory(tmpRoot),
          Self.verifyPrivateDirectory(hooksDir),
          Self.verifyPrivateDirectory(pendingDir) else {
      return false
    }
    guard let dir = Darwin.opendir(pendingDir) else { return false }
    defer { Darwin.closedir(dir) }
    while let ent = Darwin.readdir(dir) {
      if ent.pointee.d_type == UInt8(DT_DIR) { continue }
      let name = withUnsafePointer(to: &ent.pointee.d_name) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
      }
      if name == "." || name == ".." || name.hasPrefix(".") { continue }
      if name.hasSuffix(".json") { return true }
    }
    return false
  }

  // MARK: - Per-Conversation Activity Signals (Anti-Recursion Reset Guard)

  /// Called by `ApproverEngine` when a specific conversation transitions `working -> idle`.
  func recordConversationTurnCompleted(convId: String) {
    let now = Date().timeIntervalSince1970
    lock.lock()
    defer { lock.unlock() }
    if var state = breakerByConv[convId], state.lastSentAt > 0, now > state.lastSentAt {
      state.sawCompletedTurnAfterSend = true
      breakerByConv[convId] = state
    }
    if var autoState = autoDispatchByConv[convId], autoState.lastAutoDispatchAt > 0, now > autoState.lastAutoDispatchAt {
      let changed = !autoState.sawCompletedTurnAfterSend
      autoState.sawCompletedTurnAfterSend = true
      autoState.updatedAt = now
      autoDispatchByConv[convId] = autoState
      if changed {
        persistBreakerStateLocked()
      }
    }
  }

  /// Called by `ApproverEngine` when a specific conversation starts a new turn (`working`).
  /// Resets that conversation's circuit breakers ONLY if it is a genuine human-initiated turn
  /// after our prior auto-dispatch completed and outside the `ownSendGraceSeconds` (10s) window.
  func recordConversationTurnStarted(convId: String) {
    let now = Date().timeIntervalSince1970
    var didResetAutoBreaker = false
    lock.lock()
    if var state = breakerByConv[convId], state.lastAttemptAt > 0 {
      let pastOwnSendGrace = (state.lastSentAt == 0) || ((now - state.lastSentAt) >= Self.ownSendGraceSeconds)
      if state.sawCompletedTurnAfterSend && pastOwnSendGrace {
        state.consecutiveUnrecovered = 0
        state.trippedUntil = 0
        state.sawCompletedTurnAfterSend = false
        breakerByConv[convId] = state
      } else if state.lastSentAt == 0 {
        state.consecutiveUnrecovered = 0
        state.trippedUntil = 0
        breakerByConv[convId] = state
      }
    }
    if let autoState = autoDispatchByConv[convId], autoState.consecutiveAutoDispatches > 0 {
      let pastOwnSendGrace = (autoState.lastAutoDispatchAt == 0)
        || ((now - autoState.lastAutoDispatchAt) >= Self.ownSendGraceSeconds)
      if autoState.sawCompletedTurnAfterSend && pastOwnSendGrace {
        autoDispatchByConv.removeValue(forKey: convId)
        persistBreakerStateLocked()
        didResetAutoBreaker = true
      }
    }
    lock.unlock()
    if didResetAutoBreaker {
      fputs("[\(ts())] [hooks] reset consecutive auto-dispatch counter for conv=\(convId) (human turn started)\n", stderr)
      notifyStateChanged()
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
    if Darwin.mkdir(path, 0o700) == 0 {
      _ = Darwin.chmod(path, 0o700)
      return verifyPrivateDirectory(path)
    }
    guard errno == EEXIST else { return false }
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
    if wroteAll {
      _ = Darwin.fchmod(fd, 0o600)
    }
    Darwin.close(fd)
    if wroteAll {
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

  private func consumePendingEvents(tmpRoot: String, defaultWakeTtl: Double) -> [HookEventEnvelope] {
    guard Self.verifyPrivateDirectory(tmpRoot) else { return [] }
    let hooksDir = tmpRoot + "/hooks"
    let pendingDir = hooksDir + "/pending"
    guard Self.verifyPrivateDirectory(hooksDir), Self.verifyPrivateDirectory(pendingDir) else { return [] }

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
      let isDir = (st.st_mode & S_IFMT) == S_IFDIR
      // Always remove once observed so malformed/symlink/directory entries never spin.
      defer {
        if isDir {
          _ = Darwin.rmdir(fullPath)
        } else {
          _ = Darwin.unlink(fullPath)
        }
      }

      guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
        fputs("[\(ts())] [hooks] rejected unsafe pending file=\(name)\n", stderr)
        continue
      }
      guard let data = Self.readOwnedRegularFile(fullPath, maxBytes: Self.maxRequestBytes) else {
        fputs("[\(ts())] [hooks] ignored empty or oversized pending file=\(name)\n", stderr)
        continue
      }
      guard let env = try? JSONDecoder().decode(HookEventEnvelope.self, from: data) else {
        fputs("[\(ts())] [hooks] ignored malformed pending file=\(name)\n", stderr)
        continue
      }
      guard Self.isValidConvId(env.conv_id) else {
        fputs("[\(ts())] [hooks] rejected invalid conv_id=[\(env.conv_id)] file=\(name)\n", stderr)
        Self.writeHookResult(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "invalid_conv_id", tmpRoot: tmpRoot)
        appendAuditEntry(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "invalid_conv_id", ts: now)
        continue
      }
      let fallbackTtl = (env.kind == "wake") ? defaultWakeTtl : Self.defaultTtlSeconds
      let ttl = min(Self.maxTtlSeconds, max(10.0, env.ttl_seconds ?? fallbackTtl))
      if let reqTs = env.ts, reqTs > 0, (now - reqTs) > ttl {
        fputs("[\(ts())] [hooks] ignored stale event kind=\(env.kind) conv=\(env.conv_id) age=\(Int(now - reqTs))s\n", stderr)
        Self.writeHookResult(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "stale_event", tmpRoot: tmpRoot)
        appendAuditEntry(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "stale_event", ts: now)
        continue
      }
      envelopes.append(env)
    }
    envelopes.sort { ($0.ts ?? now) < ($1.ts ?? now) }
    return envelopes
  }

  // MARK: - Per-Conversation Circuit Breakers & Rate Limits

  private func checkConsecutiveAutoDispatchLimit(convId: String, maxAllowed: Int) -> String? {
    let now = Date().timeIntervalSince1970
    lock.lock()
    defer { lock.unlock() }
    guard let state = autoDispatchByConv[convId] else { return nil }
    if (now - state.updatedAt) > Self.breakerRetentionSeconds {
      autoDispatchByConv.removeValue(forKey: convId)
      persistBreakerStateLocked()
      return nil
    }
    if state.consecutiveAutoDispatches >= maxAllowed {
      return "circuit_breaker_tripped"
    }
    return nil
  }

  private func recordAutoDispatchSent(convId: String, isCompaction: Bool, sentAt: Double) {
    lock.lock()
    if isCompaction {
      var state = breakerByConv[convId] ?? ReattachBreakerState()
      state.lastSentAt = sentAt
      state.sawCompletedTurnAfterSend = false
      breakerByConv[convId] = state
    }
    var autoState = autoDispatchByConv[convId] ?? PersistedAutoDispatchState(
      consecutiveAutoDispatches: 0,
      lastAutoDispatchAt: 0,
      sawCompletedTurnAfterSend: false,
      updatedAt: sentAt
    )
    autoState.consecutiveAutoDispatches += 1
    autoState.lastAutoDispatchAt = sentAt
    autoState.sawCompletedTurnAfterSend = false
    autoState.updatedAt = sentAt
    autoDispatchByConv[convId] = autoState
    persistBreakerStateLocked()
    lock.unlock()
  }

  private func evaluateAndRecordCompactionBreaker(
    convId: String,
    now: Double
  ) -> (blockedReason: String?, previousLastAttemptAt: Double) {
    lock.lock()
    defer { lock.unlock() }

    if breakerByConv.count > 200 {
      breakerByConv = breakerByConv.filter { now - $0.value.lastAttemptAt < Self.breakerRetentionSeconds }
    }

    var state = breakerByConv[convId] ?? ReattachBreakerState()
    if state.trippedUntil > now {
      let rem = Int(ceil(state.trippedUntil - now))
      breakerByConv[convId] = state
      return ("circuit_open(\(rem)s_remaining)", state.lastAttemptAt)
    }
    if state.trippedUntil > 0 && state.trippedUntil <= now {
      state.trippedUntil = 0
      state.consecutiveUnrecovered = 0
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

  private func checkAndRecordWakeRateLimit(convId: String, now: Double) -> String? {
    lock.lock()
    defer { lock.unlock() }
    let cutoff = now - Self.customWakeWindowSeconds
    if wakeTimestampsByConv.count > 200 {
      wakeTimestampsByConv = wakeTimestampsByConv.compactMapValues { timestamps in
        let kept = timestamps.filter { $0 >= cutoff }
        return kept.isEmpty ? nil : kept
      }
    }
    var recent = (wakeTimestampsByConv[convId] ?? []).filter { $0 >= cutoff }
    if recent.count >= Self.customWakeMaxPerWindow {
      if recent.isEmpty {
        wakeTimestampsByConv.removeValue(forKey: convId)
      } else {
        wakeTimestampsByConv[convId] = recent
      }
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
    if recent.isEmpty {
      wakeTimestampsByConv.removeValue(forKey: convId)
    } else {
      wakeTimestampsByConv[convId] = recent
    }
  }

  // MARK: - Deferred Queue Management (Zero Silent Evictions)

  private func notifyTerminalDrop(
    _ entry: DeferredEvent,
    reason: String,
    tmpRoot: String,
    statusWhenUnacked: String,
    allowFallbackPrefill: Bool = true,
    notifyAttentionOnAcked: Bool = true
  ) {
    let isReattach = (entry.kind == CompactionReattachHook.kind)
    let detailPrefix = isReattach ? "Auto re-attach failed" : "Hook delivery failed"
    let reasonKey = isReattach ? "attention.reason.reattach_draft" : "attention.reason.hook_wake"
    let shouldPrefill = allowFallbackPrefill && isReattach && entry.fallbackPrefill
    if shouldPrefill {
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
    } else if notifyAttentionOnAcked {
      SafeTurnDispatcher.shared.notifyQueuedTerminalFailure(
        convId: entry.convId,
        reason: reason,
        reasonKey: reasonKey,
        detailPrefix: detailPrefix,
        fallbackPrefill: shouldPrefill
      )
    }
    appendAuditEntry(
      reqId: entry.reqId,
      convId: entry.convId,
      kind: entry.kind,
      status: statusWhenUnacked,
      reason: reason
    )
    fputs("[\(ts())] [hooks] dropped kind=\(entry.kind) conv=\(entry.convId) reason=\(reason)\n", stderr)
  }

  private func deferForRetry(
    _ entry: DeferredEvent,
    reason: String,
    detail: String = "",
    tmpRoot: String,
    backoffSeconds: TimeInterval,
    expectedClearEpoch: UInt64? = nil
  ) {
    let now = Date().timeIntervalSince1970
    let remaining = entry.ttlSeconds - (now - entry.requestedAt)
    if remaining <= 0 {
      let expiredReason = reason.isEmpty ? "expired" : "expired(\(reason))"
      notifyTerminalDrop(
        entry,
        reason: expiredReason,
        tmpRoot: tmpRoot,
        statusWhenUnacked: (entry.kind == CompactionReattachHook.kind && entry.fallbackPrefill) ? "manual" : "failed"
      )
      return
    }

    let shouldLog = entry.lastLogAt == 0
      || entry.lastReason != reason
      || (now - entry.lastLogAt) >= Self.deferredLogThrottleSeconds
    let updated = DeferredEvent(
      uniqueId: entry.uniqueId,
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
    var cancelledByClear = false
    lock.lock()
    if let expected = expectedClearEpoch, queueClearEpoch != expected {
      cancelledByClear = true
    } else if let existing = deferredByKey[updated.queueKey], existing.requestedAt >= updated.requestedAt {
      supersededEntry = updated
    } else {
      if let replaced = deferredByKey.updateValue(updated, forKey: updated.queueKey) {
        supersededEntry = replaced
      }
      if deferredByKey.count > Self.maxDeferredRequests,
         let oldestKey = deferredByKey.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key {
        evictedByCapacity = deferredByKey.removeValue(forKey: oldestKey)
      }
    }
    lock.unlock()

    if cancelledByClear {
      notifyTerminalDrop(
        updated,
        reason: "cancelled_by_user",
        tmpRoot: tmpRoot,
        statusWhenUnacked: "failed",
        allowFallbackPrefill: false,
        notifyAttentionOnAcked: false
      )
      return
    }

    if let superseded = supersededEntry {
      notifyTerminalDrop(
        superseded,
        reason: "superseded_by_newer",
        tmpRoot: tmpRoot,
        statusWhenUnacked: "failed",
        allowFallbackPrefill: false,
        notifyAttentionOnAcked: false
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
    notifyStateChanged()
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
    let cfg = HooksConfigStore.shared.snapshot()
    SafeTurnDispatcher.shared.pruneExpiredState(now: now)

    let freshEvents = consumePendingEvents(tmpRoot: tmpRoot, defaultWakeTtl: Double(cfg.wakeTtlSeconds))

    var expiredEntries: [DeferredEvent] = []
    var evictedEntries: [DeferredEvent] = []
    var supersededEntries: [DeferredEvent] = []
    var candidate: DeferredEvent? = nil

    lock.lock()
    let pausedNow = isPaused
    lock.unlock()

    for env in freshEvents {
      if !cfg.isKindEnabled(env.kind) {
        fputs("[\(ts())] [hooks] rejected disabled kind=\(env.kind) conv=\(env.conv_id) reason=hook_disabled_by_user\n", stderr)
        Self.writeHookResult(
          reqId: env.req_id,
          convId: env.conv_id,
          kind: env.kind,
          status: "failed",
          reason: "hook_disabled_by_user",
          tmpRoot: tmpRoot
        )
        appendAuditEntry(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "hook_disabled_by_user", ts: now)
        continue
      }
      if pausedNow {
        fputs("[\(ts())] [hooks] rejected paused kind=\(env.kind) conv=\(env.conv_id) reason=paused_by_user\n", stderr)
        Self.writeHookResult(
          reqId: env.req_id,
          convId: env.conv_id,
          kind: env.kind,
          status: "failed",
          reason: "paused_by_user",
          tmpRoot: tmpRoot
        )
        appendAuditEntry(reqId: env.req_id, convId: env.conv_id, kind: env.kind, status: "failed", reason: "paused_by_user", ts: now)
        continue
      }

      let reqAt: Double
      if let tsVal = env.ts, tsVal.isFinite && tsVal > 0 && tsVal <= now + 5.0 {
        reqAt = tsVal
      } else {
        reqAt = now
      }
      let fallbackTtl = (env.kind == "wake") ? Double(cfg.wakeTtlSeconds) : Self.defaultTtlSeconds
      let ttl = min(Self.maxTtlSeconds, max(10.0, env.ttl_seconds ?? fallbackTtl))
      let item = DeferredEvent(
        uniqueId: UUID().uuidString,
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

      lock.lock()
      if let existing = deferredByKey[item.queueKey], existing.requestedAt > item.requestedAt {
        supersededEntries.append(item)
      } else if let replaced = deferredByKey.updateValue(item, forKey: item.queueKey) {
        supersededEntries.append(replaced)
      }
      while deferredByKey.count > Self.maxDeferredRequests,
            let oldestKey = deferredByKey.min(by: { $0.value.requestedAt < $1.value.requestedAt })?.key,
            let removed = deferredByKey.removeValue(forKey: oldestKey) {
        evictedEntries.append(removed)
      }
      lock.unlock()
    }

    lock.lock()
    if !deferredByKey.isEmpty {
      for (key, entry) in deferredByKey {
        if (now - entry.requestedAt) > entry.ttlSeconds {
          deferredByKey.removeValue(forKey: key)
          expiredEntries.append(entry)
        }
      }
    }

    var poppedClearEpoch: UInt64 = 0
    if !inFlight && !isPaused,
       let oldest = deferredByKey.values
         .filter({ $0.nextRetryAt <= now })
         .min(by: { $0.requestedAt < $1.requestedAt }) {
      deferredByKey.removeValue(forKey: oldest.queueKey)
      inFlight = true
      poppedClearEpoch = queueClearEpoch
      candidate = oldest
    }
    lock.unlock()

    for superseded in supersededEntries {
      notifyTerminalDrop(
        superseded,
        reason: "superseded_by_newer",
        tmpRoot: tmpRoot,
        statusWhenUnacked: "failed",
        allowFallbackPrefill: false,
        notifyAttentionOnAcked: false
      )
    }
    for dropped in evictedEntries {
      notifyTerminalDrop(dropped, reason: "evicted_queue_capacity", tmpRoot: tmpRoot, statusWhenUnacked: "failed")
    }
    for item in expiredEntries {
      let expiredReason = item.lastReason.isEmpty ? "expired" : "expired(\(item.lastReason))"
      notifyTerminalDrop(
        item,
        reason: expiredReason,
        tmpRoot: tmpRoot,
        statusWhenUnacked: (item.kind == CompactionReattachHook.kind && item.fallbackPrefill) ? "manual" : "failed"
      )
    }

    guard let entry = candidate else { return }

    // Re-verify user toggle right before dispatch in case the user disabled the hook while queued.
    if !cfg.isKindEnabled(entry.kind) {
      lock.lock()
      inFlight = false
      lock.unlock()
      notifyTerminalDrop(
        entry,
        reason: "hook_disabled_by_user",
        tmpRoot: tmpRoot,
        statusWhenUnacked: "failed",
        allowFallbackPrefill: false,
        notifyAttentionOnAcked: false
      )
      return
    }

    // Hardening 1: Persistent consecutive auto-dispatch circuit breaker (reattach + wake combined per conv_id).
    if let breakerErr = checkConsecutiveAutoDispatchLimit(convId: entry.convId, maxAllowed: cfg.maxConsecutiveAutoTurns) {
      lock.lock()
      inFlight = false
      lock.unlock()
      notifyTerminalDrop(entry, reason: breakerErr, tmpRoot: tmpRoot, statusWhenUnacked: "failed", allowFallbackPrefill: false)
      return
    }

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

    case "wake":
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
      let (_, entries) = SafeTurnDispatcher.buildMentions(
        store: preregisterStore,
        extraMentions: entry.ensureMcpMentions,
        includeAllEnabledPreregistered: true
      )
      let smartMentions = entries.map(\.name)
      let finalMsg = SafeTurnDispatcher.appendMissingMentions(
        to: rawMsg,
        mentionNames: smartMentions,
        preregisterStore: preregisterStore
      )
      deliveryReq = SafeTurnDispatcher.DeliveryRequest(
        convId: entry.convId,
        source: entry.source,
        messageText: finalMsg,
        mentionNames: smartMentions,
        allowBackgroundSwitch: entry.allowBackgroundSwitch,
        fallbackPrefill: entry.fallbackPrefill,
        pulseReason: "hook_wake",
        attentionReasonKey: "attention.reason.hook_wake",
        attentionDetailPrefix: "Hook wake failed",
        ackedQueued: entry.ackedQueued,
        lastReason: entry.lastReason,
        allowMidTurnDelivery: cfg.wakeAllowMidTurn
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
          geminiFrontmost: geminiFrontmost,
          onBeforeUnlockSent: { _ in
            self.recordAutoDispatchSent(
              convId: entry.convId,
              isCompaction: isCompaction,
              sentAt: Date().timeIntervalSince1970
            )
          }
        )
        self.handleDeliveryOutcome(
          outcome: outcome,
          entry: entry,
          isCompaction: isCompaction,
          attemptAt: now,
          previousCompactionAttemptAt: previousCompactionAttemptAt,
          clearEpoch: poppedClearEpoch,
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
    clearEpoch: UInt64,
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
      appendAuditEntry(reqId: entry.reqId, convId: entry.convId, kind: entry.kind, status: "sent", reason: mode)

    case .deferred(let reason, let detail, let backoffSeconds, let isTurnInFlight):
      rollbackQuota()
      lock.lock()
      let clearedWhileInFlight = (queueClearEpoch != clearEpoch)
      lock.unlock()
      if clearedWhileInFlight {
        notifyTerminalDrop(
          entry,
          reason: "cancelled_by_user",
          tmpRoot: tmpRoot,
          statusWhenUnacked: "failed",
          allowFallbackPrefill: false,
          notifyAttentionOnAcked: false
        )
        return
      }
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
        appendAuditEntry(reqId: nextEntry.reqId, convId: nextEntry.convId, kind: nextEntry.kind, status: "queued", reason: "waiting_for_turn_idle")
        nextEntry.ackedQueued = true
      }
      deferForRetry(
        nextEntry,
        reason: reason,
        detail: detail,
        tmpRoot: tmpRoot,
        backoffSeconds: backoffSeconds,
        expectedClearEpoch: clearEpoch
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
      appendAuditEntry(reqId: entry.reqId, convId: entry.convId, kind: entry.kind, status: "manual", reason: reason)

    case .failed(let reason, let title):
      if entry.ackedQueued {
        SafeTurnDispatcher.shared.notifyQueuedTerminalFailure(
          convId: entry.convId,
          reason: reason,
          reasonKey: isCompaction ? "attention.reason.reattach_draft" : "attention.reason.hook_wake",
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
      appendAuditEntry(reqId: entry.reqId, convId: entry.convId, kind: entry.kind, status: "failed", reason: reason)
    }
  }
}
