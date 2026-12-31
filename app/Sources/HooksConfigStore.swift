import Darwin
import Foundation

// MARK: - Unified Hooks Policy Config Store (0600 Atomic Persistence)

struct HooksConfig: Codable, Equatable {
  static let defaultMaxConsecutiveAutoTurns = 5
  static let minConsecutiveAutoTurns = 1
  static let maxConsecutiveAutoTurns = 20
  static let defaultWakeTtlSeconds = 600
  static let minWakeTtlSeconds = 10
  static let maxWakeTtlSeconds = 1800

  var version: Int
  var hooksEnabled: Bool
  var reattachEnabled: Bool
  var wakeEnabled: Bool
  var wakeAllowMidTurn: Bool
  var maxConsecutiveAutoTurns: Int
  var wakeTtlSeconds: Int

  enum CodingKeys: String, CodingKey {
    case version
    case hooksEnabled = "hooks_enabled"
    case reattachEnabled = "reattach_enabled"
    case wakeEnabled = "wake_enabled"
    case wakeAllowMidTurn = "wake_allow_mid_turn"
    case maxConsecutiveAutoTurns = "max_consecutive_auto_turns"
    case wakeTtlSeconds = "wake_ttl_seconds"
  }

  init(
    version: Int = 1,
    hooksEnabled: Bool = true,
    reattachEnabled: Bool = true,
    wakeEnabled: Bool = true,
    wakeAllowMidTurn: Bool = true,
    maxConsecutiveAutoTurns: Int = HooksConfig.defaultMaxConsecutiveAutoTurns,
    wakeTtlSeconds: Int = HooksConfig.defaultWakeTtlSeconds
  ) {
    self.version = version
    self.hooksEnabled = hooksEnabled
    self.reattachEnabled = reattachEnabled
    self.wakeEnabled = wakeEnabled
    self.wakeAllowMidTurn = wakeAllowMidTurn
    self.maxConsecutiveAutoTurns = Self.clampMaxAutoTurns(maxConsecutiveAutoTurns)
    self.wakeTtlSeconds = Self.clampWakeTtl(wakeTtlSeconds)
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    hooksEnabled = try c.decodeIfPresent(Bool.self, forKey: .hooksEnabled) ?? true
    reattachEnabled = try c.decodeIfPresent(Bool.self, forKey: .reattachEnabled) ?? true
    wakeEnabled = try c.decodeIfPresent(Bool.self, forKey: .wakeEnabled) ?? true
    wakeAllowMidTurn = try c.decodeIfPresent(Bool.self, forKey: .wakeAllowMidTurn) ?? true
    let rawMax = try c.decodeIfPresent(Int.self, forKey: .maxConsecutiveAutoTurns)
      ?? Self.defaultMaxConsecutiveAutoTurns
    maxConsecutiveAutoTurns = Self.clampMaxAutoTurns(rawMax)
    let rawTtl = try c.decodeIfPresent(Int.self, forKey: .wakeTtlSeconds)
      ?? Self.defaultWakeTtlSeconds
    wakeTtlSeconds = Self.clampWakeTtl(rawTtl)
  }

  static func clampMaxAutoTurns(_ value: Int) -> Int {
    min(maxConsecutiveAutoTurns, max(minConsecutiveAutoTurns, value))
  }

  static func clampWakeTtl(_ value: Int) -> Int {
    min(maxWakeTtlSeconds, max(minWakeTtlSeconds, value))
  }

  func isKindEnabled(_ kind: String) -> Bool {
    guard hooksEnabled else { return false }
    switch kind {
    case CompactionReattachHook.kind:
      return reattachEnabled
    case "wake":
      return wakeEnabled
    default:
      return true
    }
  }
}

final class HooksConfigStore {
  static let shared = HooksConfigStore()
  static let configDidChangeNotification = Notification.Name("com.gemini-shell-bridge.hooksConfigDidChange")

  private struct FileStatSignature: Equatable {
    let mtimeSec: Int
    let mtimeNsec: Int
    let inode: UInt64
    let size: Int64
  }

  private let lock = NSLock()
  private var config: HooksConfig
  private var lastLoadedStat: FileStatSignature?

  let fileURL: URL

  static func resolveDataDirURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
  }

  init(fileURL: URL? = nil) {
    self.fileURL = fileURL ?? Self.resolveDataDirURL().appendingPathComponent("hooks-config.json")
    self.config = HooksConfig()
    loadFromDiskLocked(createIfMissing: true)
  }

  private func currentFileStat() -> FileStatSignature? {
    let fd = Darwin.open(fileURL.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var st = Darwin.stat()
    guard Darwin.fstat(fd, &st) == 0 else { return nil }
    return FileStatSignature(
      mtimeSec: st.st_mtimespec.tv_sec,
      mtimeNsec: st.st_mtimespec.tv_nsec,
      inode: UInt64(st.st_ino),
      size: Int64(st.st_size)
    )
  }

  private func loadFromDiskLocked(createIfMissing: Bool) {
    let fm = FileManager.default
    if fm.fileExists(atPath: fileURL.path) {
      do {
        let data = try Data(contentsOf: fileURL)
        let decoded = try JSONDecoder().decode(HooksConfig.self, from: data)
        self.config = decoded
        self.lastLoadedStat = currentFileStat()
      } catch {
        self.lastLoadedStat = currentFileStat()
        fputs("[\(ts())] [hooks-config] warning: failed to decode \(fileURL.path): \(error); preserving file on disk\n", stderr)
      }
      return
    }
    if createIfMissing {
      saveToDiskLocked()
    }
  }

  @discardableResult
  private func reloadIfChangedLocked() -> Bool {
    guard let cur = currentFileStat() else { return false }
    if let prev = lastLoadedStat, cur == prev { return false }
    loadFromDiskLocked(createIfMissing: false)
    return true
  }

  private func saveToDiskLocked() {
    let fm = FileManager.default
    let dir = fileURL.deletingLastPathComponent()
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(config) else { return }
    let tmpURL = dir.appendingPathComponent(".hooks-config.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp")
    let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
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
      if Darwin.rename(tmpURL.path, fileURL.path) == 0 {
        lastLoadedStat = currentFileStat()
      } else {
        _ = Darwin.unlink(tmpURL.path)
      }
    } else {
      _ = Darwin.unlink(tmpURL.path)
    }
  }

  private func notifyConfigChanged() {
    NotificationCenter.default.post(name: Self.configDidChangeNotification, object: self)
  }

  func snapshot() -> HooksConfig {
    lock.lock()
    defer { lock.unlock() }
    reloadIfChangedLocked()
    return config
  }

  func isKindEnabled(_ kind: String) -> Bool {
    snapshot().isKindEnabled(kind)
  }

  func setHooksEnabled(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.hooksEnabled = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setReattachEnabled(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.reattachEnabled = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setWakeEnabled(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.wakeEnabled = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setWakeAllowMidTurn(_ enabled: Bool) {
    lock.lock()
    reloadIfChangedLocked()
    config.wakeAllowMidTurn = enabled
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setMaxConsecutiveAutoTurns(_ value: Int) {
    lock.lock()
    reloadIfChangedLocked()
    config.maxConsecutiveAutoTurns = HooksConfig.clampMaxAutoTurns(value)
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }

  func setWakeTtlSeconds(_ value: Int) {
    lock.lock()
    reloadIfChangedLocked()
    config.wakeTtlSeconds = HooksConfig.clampWakeTtl(value)
    saveToDiskLocked()
    lock.unlock()
    notifyConfigChanged()
  }
}
