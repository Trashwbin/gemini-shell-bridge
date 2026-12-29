import AppKit
import Darwin
import Foundation

// MARK: - GitHub Releases Update Checker

struct AvailableUpdateInfo: Equatable {
  let version: String
  let releaseUrl: URL
  let isDismissed: Bool
}

enum UpdateCheckResult {
  case updateAvailable(AvailableUpdateInfo)
  case upToDate(currentVersion: String)
  case failed(String)
}

final class UpdateChecker {
  static let shared = UpdateChecker()

  static let githubRepo = "Trashwbin/gemini-shell-bridge"

  static var latestApiURL: URL {
    var comps = URLComponents()
    comps.scheme = "https"
    comps.host = "api.github.com"
    comps.path = "/repos/\(githubRepo)/releases/latest"
    return comps.url!
  }

  static var fallbackReleaseURL: URL {
    var comps = URLComponents()
    comps.scheme = "https"
    comps.host = "github.com"
    comps.path = "/\(githubRepo)/releases/latest"
    return comps.url!
  }

  private static let autoCheckInterval: TimeInterval = 24 * 3600
  private static let timerPollInterval: TimeInterval = 6 * 3600

  private struct PersistedState: Codable {
    var lastCheckedAt: Double?
    var latestVersion: String?
    var releaseUrl: String?
    var dismissedVersion: String?

    enum CodingKeys: String, CodingKey {
      case lastCheckedAt = "last_checked_at"
      case latestVersion = "latest_version"
      case releaseUrl = "release_url"
      case dismissedVersion = "dismissed_version"
    }
  }

  private struct GitHubReleasePayload: Decodable {
    let tagName: String
    let htmlUrl: String?
    let draft: Bool?
    let prerelease: Bool?

    enum CodingKeys: String, CodingKey {
      case tagName = "tag_name"
      case htmlUrl = "html_url"
      case draft
      case prerelease
    }
  }

  private let lock = NSLock()
  private var state: PersistedState
  private var isChecking = false
  private var inFlightForce = false
  private var pendingCompletions: [(UpdateCheckResult) -> Void] = []
  private var onChangeHandlers: [() -> Void] = []
  private var backgroundTimer: Timer?
  private var started = false

  private init() {
    var loaded = Self.loadState()
    let current = Self.currentAppVersion()
    if let latest = loaded.latestVersion, !Self.isVersion(latest, newerThan: current) {
      loaded.latestVersion = nil
      loaded.releaseUrl = nil
      loaded.dismissedVersion = nil
      Self.saveState(loaded)
    }
    self.state = loaded
  }

  static func currentAppVersion() -> String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
  }

  private static func stateFileURL() -> URL {
    let dataDir: URL
    if let custom = ProcessInfo.processInfo.environment["GSB_DATA_DIR"], !custom.isEmpty {
      dataDir = URL(fileURLWithPath: custom)
    } else {
      dataDir = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/gemini-shell-bridge")
    }
    return dataDir.appendingPathComponent("update-state.json")
  }

  private static func loadState() -> PersistedState {
    let url = stateFileURL()
    guard let data = try? Data(contentsOf: url),
          let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
      return PersistedState()
    }
    return decoded
  }

  private static func saveState(_ state: PersistedState) {
    let url = stateFileURL()
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(state) else { return }
    let tmpURL = dir.appendingPathComponent(".update-state.\(getpid()).\(UUID().uuidString).tmp")
    let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    var ok = false
    defer {
      Darwin.close(fd)
      if !ok {
        try? FileManager.default.removeItem(at: tmpURL)
      }
    }
    let writeSuccess: Bool = data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return false }
      var written = 0
      while written < data.count {
        let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
        if n <= 0 { return false }
        written += n
      }
      return true
    }
    guard writeSuccess, Darwin.rename(tmpURL.path, url.path) == 0 else { return }
    ok = true
  }

  static func normalizeVersion(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("v") || s.hasPrefix("V") {
      s.removeFirst()
    }
    return s
  }

  private static func parseSemver(_ raw: String) -> (core: [Int], prerelease: String?)? {
    let normalized = normalizeVersion(raw)
    guard !normalized.isEmpty else { return nil }
    let withoutBuild = normalized.split(separator: "+", maxSplits: 1).first.map(String.init) ?? normalized
    let parts = withoutBuild.split(separator: "-", maxSplits: 1)
    let coreStr = String(parts[0])
    let pre = parts.count > 1 ? String(parts[1]) : nil
    let nums = coreStr.split(separator: ".").compactMap { Int($0) }
    guard !nums.isEmpty, nums.count == coreStr.split(separator: ".").count else { return nil }
    return (nums, pre)
  }

  static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
    guard let lhs = parseSemver(candidate), let rhs = parseSemver(current) else {
      return false
    }
    let count = max(lhs.core.count, rhs.core.count)
    for i in 0..<count {
      let a = i < lhs.core.count ? lhs.core[i] : 0
      let b = i < rhs.core.count ? rhs.core[i] : 0
      if a != b {
        return a > b
      }
    }
    // Same core version: stable release > prerelease
    if lhs.prerelease == nil && rhs.prerelease != nil {
      return true
    }
    return false
  }

  var availableUpdate: AvailableUpdateInfo? {
    lock.lock()
    let snapshot = state
    lock.unlock()

    let current = Self.currentAppVersion()
    guard let latest = snapshot.latestVersion,
          Self.isVersion(latest, newerThan: current) else {
      return nil
    }
    let url = snapshot.releaseUrl.flatMap(URL.init(string:)) ?? Self.fallbackReleaseURL
    let dismissed = (snapshot.dismissedVersion == latest)
    return AvailableUpdateInfo(version: latest, releaseUrl: url, isDismissed: dismissed)
  }

  func startBackgroundChecks(onChange: @escaping () -> Void) {
    lock.lock()
    onChangeHandlers.append(onChange)
    let alreadyStarted = started
    started = true
    lock.unlock()

    guard !alreadyStarted else { return }

    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
      self?.checkNow(force: false, completion: nil)
    }

    DispatchQueue.main.async { [weak self] in
      self?.backgroundTimer?.invalidate()
      self?.backgroundTimer = Timer.scheduledTimer(
        withTimeInterval: Self.timerPollInterval,
        repeats: true
      ) { [weak self] _ in
        self?.checkNow(force: false, completion: nil)
      }
    }
  }

  func checkNow(force: Bool, completion: ((UpdateCheckResult) -> Void)? = nil) {
    let current = Self.currentAppVersion()
    let now = Date().timeIntervalSince1970

    lock.lock()
    if !force, let last = state.lastCheckedAt, (now - last) < Self.autoCheckInterval {
      let cached = availableUpdateUnlocked(current: current)
      lock.unlock()
      if let completion = completion {
        DispatchQueue.main.async {
          if let info = cached {
            completion(.updateAvailable(info))
          } else {
            completion(.upToDate(currentVersion: current))
          }
        }
      }
      return
    }
    if isChecking {
      if force {
        inFlightForce = true
      }
      if let completion = completion {
        pendingCompletions.append(completion)
      }
      lock.unlock()
      return
    }
    isChecking = true
    inFlightForce = force
    if let completion = completion {
      pendingCompletions.append(completion)
    }
    lock.unlock()

    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 8.0
    cfg.timeoutIntervalForResource = 10.0
    let session = URLSession(configuration: cfg)

    var req = URLRequest(url: Self.latestApiURL)
    req.httpMethod = "GET"
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    req.setValue("GeminiShellBridge/\(current)", forHTTPHeaderField: "User-Agent")

    session.dataTask(with: req) { [weak self] data, response, error in
      defer { session.finishTasksAndInvalidate() }
      guard let self = self else { return }

      let result: UpdateCheckResult
      var didMutateState = false
      let completions: [(UpdateCheckResult) -> Void]
      let handlers: [() -> Void]

      if let error = error {
        fputs("[\(ts())] [update] check failed: \(error.localizedDescription)\n", stderr)
        result = .failed(error.localizedDescription)
        self.lock.lock()
        self.isChecking = false
        self.inFlightForce = false
        completions = self.pendingCompletions
        self.pendingCompletions.removeAll()
        handlers = []
        self.lock.unlock()
      } else if let http = response as? HTTPURLResponse {
        if http.statusCode == 404 {
          // Repository has no published release yet; treat as up-to-date and record check timestamp.
          self.lock.lock()
          self.state.lastCheckedAt = Date().timeIntervalSince1970
          self.state.latestVersion = nil
          self.state.releaseUrl = nil
          Self.saveState(self.state)
          didMutateState = true
          result = .upToDate(currentVersion: current)
          self.isChecking = false
          self.inFlightForce = false
          completions = self.pendingCompletions
          self.pendingCompletions.removeAll()
          handlers = self.onChangeHandlers
          self.lock.unlock()
        } else if http.statusCode != 200 {
          fputs("[\(ts())] [update] GitHub API returned HTTP \(http.statusCode)\n", stderr)
          result = .failed("HTTP \(http.statusCode)")
          self.lock.lock()
          self.isChecking = false
          self.inFlightForce = false
          completions = self.pendingCompletions
          self.pendingCompletions.removeAll()
          handlers = []
          self.lock.unlock()
        } else if let data = data,
                  let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) {
          let latest = Self.normalizeVersion(payload.tagName)
          let isStable = (payload.draft != true) && (payload.prerelease != true)
          let parsedUrl = payload.htmlUrl.flatMap(URL.init(string:))
          let releaseUrl: URL
          if let u = parsedUrl, u.scheme?.lowercased() == "https" {
            releaseUrl = u
          } else {
            releaseUrl = Self.fallbackReleaseURL
          }

          self.lock.lock()
          self.state.lastCheckedAt = Date().timeIntervalSince1970
          if isStable && Self.isVersion(latest, newerThan: current) {
            self.state.latestVersion = latest
            self.state.releaseUrl = releaseUrl.absoluteString
            if self.inFlightForce && self.state.dismissedVersion == latest {
              self.state.dismissedVersion = nil
            }
            let info = AvailableUpdateInfo(
              version: latest,
              releaseUrl: releaseUrl,
              isDismissed: self.state.dismissedVersion == latest
            )
            Self.saveState(self.state)
            didMutateState = true
            fputs("[\(ts())] [update] new version available: v\(latest) (current v\(current))\n", stderr)
            result = .updateAvailable(info)
          } else {
            self.state.latestVersion = nil
            self.state.releaseUrl = nil
            self.state.dismissedVersion = nil
            Self.saveState(self.state)
            didMutateState = true
            result = .upToDate(currentVersion: current)
          }
          self.isChecking = false
          self.inFlightForce = false
          completions = self.pendingCompletions
          self.pendingCompletions.removeAll()
          handlers = didMutateState ? self.onChangeHandlers : []
          self.lock.unlock()
        } else {
          result = .failed(L10n.t("update.err.parse"))
          self.lock.lock()
          self.isChecking = false
          self.inFlightForce = false
          completions = self.pendingCompletions
          self.pendingCompletions.removeAll()
          handlers = []
          self.lock.unlock()
        }
      } else {
        result = .failed(L10n.t("update.err.parse"))
        self.lock.lock()
        self.isChecking = false
        self.inFlightForce = false
        completions = self.pendingCompletions
        self.pendingCompletions.removeAll()
        handlers = []
        self.lock.unlock()
      }

      DispatchQueue.main.async {
        for h in handlers { h() }
        for cb in completions { cb(result) }
      }
    }.resume()
  }

  func dismissCurrentUpdate() {
    lock.lock()
    if let latest = state.latestVersion {
      state.dismissedVersion = latest
      Self.saveState(state)
    }
    let handlers = onChangeHandlers
    lock.unlock()
    DispatchQueue.main.async {
      for h in handlers { h() }
    }
  }

  func openReleasePage() {
    let url = availableUpdate?.releaseUrl ?? Self.fallbackReleaseURL
    NSWorkspace.shared.open(url)
  }

  private func availableUpdateUnlocked(current: String) -> AvailableUpdateInfo? {
    guard let latest = state.latestVersion,
          Self.isVersion(latest, newerThan: current) else {
      return nil
    }
    let url = state.releaseUrl.flatMap(URL.init(string:)) ?? Self.fallbackReleaseURL
    return AvailableUpdateInfo(
      version: latest,
      releaseUrl: url,
      isDismissed: state.dismissedVersion == latest
    )
  }
}
