import Darwin
import Foundation
import IOKit.pwr_mgt

// MARK: - On-Demand Prevent Idle System Sleep Controller

final class SleepAssertionController {
  static let defaultsKey = "GSBPreventSleepEnabled"

  private let dataDir: URL
  private let workQueue = DispatchQueue(label: "com.gemini-shell-bridge.sleep-assertion", qos: .utility)
  private let stateLock = NSLock()

  private var _enabled: Bool
  private var _assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
  private var _activeReasons: [String] = []
  private var _isEvaluating = false

  init(dataDir: URL) {
    self.dataDir = dataDir
    if UserDefaults.standard.object(forKey: Self.defaultsKey) == nil {
      self._enabled = true
    } else {
      self._enabled = UserDefaults.standard.bool(forKey: Self.defaultsKey)
    }
  }

  deinit {
    releaseNow()
  }

  var isEnabled: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _enabled
  }

  var isAssertionActive: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _assertionID != IOPMAssertionID(kIOPMNullAssertionID)
  }

  var activeReasons: [String] {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _activeReasons
  }

  func setEnabled(_ enabled: Bool, remoteRunning: Bool, onChange: (() -> Void)? = nil) {
    stateLock.lock()
    _enabled = enabled
    stateLock.unlock()

    UserDefaults.standard.set(enabled, forKey: Self.defaultsKey)
    fputs("[\(ts())] [sleep] enabled=\(enabled)\n", stderr)

    if !enabled {
      let released = releaseAssertionLocked(reason: "disabled")
      if released, let onChange = onChange {
        DispatchQueue.main.async { onChange() }
      }
      return
    }

    evaluateAsync(remoteRunning: remoteRunning, onChange: onChange)
  }

  func evaluateAsync(remoteRunning: Bool, onChange: (() -> Void)? = nil) {
    stateLock.lock()
    if _isEvaluating {
      stateLock.unlock()
      return
    }
    _isEvaluating = true
    let enabledSnapshot = _enabled
    stateLock.unlock()

    let dir = dataDir
    workQueue.async { [weak self] in
      guard let self = self else { return }
      var changed = false

      autoreleasepool {
        if !enabledSnapshot {
          changed = self.releaseAssertionLocked(reason: "disabled")
          return
        }

        let reasons = Self.detectActiveReasons(remoteRunning: remoteRunning, dataDir: dir)
        if reasons.isEmpty {
          changed = self.releaseAssertionLocked(reason: "idle")
        } else {
          changed = self.acquireOrUpdateAssertionLocked(reasons: reasons)
        }
      }

      self.stateLock.lock()
      self._isEvaluating = false
      self.stateLock.unlock()

      if changed, let onChange = onChange {
        DispatchQueue.main.async { onChange() }
      }
    }
  }

  func releaseNow() {
    _ = releaseAssertionLocked(reason: "shutdown")
  }

  // MARK: - IOKit Assertion Management

  private func acquireOrUpdateAssertionLocked(reasons: [String]) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }

    // Re-check enabled under lock in case user disabled while workQueue was scanning disk.
    guard _enabled else {
      if _assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
        let oldID = _assertionID
        _assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        _activeReasons = []
        IOPMAssertionRelease(oldID)
        fputs("[\(ts())] [sleep] released id=\(oldID) (disabled)\n", stderr)
        return true
      }
      return false
    }

    if _assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
      let prev = _activeReasons
      _activeReasons = reasons
      return prev != reasons
    }

    var newID = IOPMAssertionID(kIOPMNullAssertionID)
    let rc = IOPMAssertionCreateWithName(
      kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "Gemini Shell Bridge active work" as CFString,
      &newID
    )
    if rc == kIOReturnSuccess && newID != IOPMAssertionID(kIOPMNullAssertionID) {
      _assertionID = newID
      _activeReasons = reasons
      fputs("[\(ts())] [sleep] acquired id=\(newID) reasons=\(reasons.joined(separator: ","))\n", stderr)
      return true
    } else {
      fputs("[\(ts())] [sleep] acquire failed rc=\(rc)\n", stderr)
      return false
    }
  }

  private func releaseAssertionLocked(reason: String) -> Bool {
    stateLock.lock()
    let oldID = _assertionID
    let hadReasons = !_activeReasons.isEmpty
    _assertionID = IOPMAssertionID(kIOPMNullAssertionID)
    _activeReasons = []
    stateLock.unlock()

    if oldID != IOPMAssertionID(kIOPMNullAssertionID) {
      IOPMAssertionRelease(oldID)
      fputs("[\(ts())] [sleep] released id=\(oldID) (\(reason))\n", stderr)
      return true
    }
    return hadReasons
  }

  // MARK: - Active Work Detection

  private static func isPidAlive(_ pid: Int) -> Bool {
    guard pid > 1 else { return false }
    let p = pid_t(pid)
    return kill(p, 0) == 0 || errno == EPERM
  }

  private static func detectActiveReasons(remoteRunning: Bool, dataDir: URL) -> [String] {
    var reasons: [String] = []
    if remoteRunning {
      reasons.append("remote")
    }

    let liveSessions = countLiveHelperSessions(dataDir: dataDir)
    if liveSessions > 0 {
      reasons.append("sessions(\(liveSessions))")
    }

    let activeAgents = countActiveAgentTasks(dataDir: dataDir)
    if activeAgents > 0 {
      reasons.append("agents(\(activeAgents))")
    }

    return reasons
  }

  private static func countLiveHelperSessions(dataDir: URL) -> Int {
    let url = dataDir.appendingPathComponent("helper-state.json")
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let helperPid = obj["helperPid"] as? Int,
          isPidAlive(helperPid),
          let sessions = obj["sessions"] as? [String: Any] else {
      return 0
    }
    var count = 0
    for (_, val) in sessions {
      guard let info = val as? [String: Any],
            let pid = info["pid"] as? Int,
            isPidAlive(pid) else {
        continue
      }
      count += 1
    }
    return count
  }

  private static func countActiveAgentTasks(dataDir: URL) -> Int {
    let url = dataDir.appendingPathComponent("agent-tasks.json")
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tasks = obj["tasks"] as? [String: Any] else {
      return 0
    }
    var count = 0
    for (_, val) in tasks {
      guard let task = val as? [String: Any],
            let status = task["status"] as? String else {
        continue
      }
      if status == "queued" || status == "dispatching" || status == "running" {
        count += 1
      }
    }
    return count
  }
}
