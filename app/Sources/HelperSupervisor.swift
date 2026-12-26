import Darwin
import Foundation

// MARK: - Helper supervisor mode (inherits GeminiShellBridge.app TCC identity)

func resolvePython3() -> String {
  var candidates: [String] = []
  if let envPy = ProcessInfo.processInfo.environment["GSB_PYTHON"], !envPy.isEmpty {
    candidates.append(envPy)
  }
  candidates.append(contentsOf: [
    "/opt/homebrew/bin/python3",
    "/usr/local/bin/python3",
    "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
    "/usr/bin/python3",
  ])
  for path in candidates {
    if FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
  }
  return "/usr/bin/python3"
}

func runHelperMode(scriptPath: String) -> Never {
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: resolvePython3())
  proc.arguments = ["-I", "-B", scriptPath]

  // Forward SIGTERM / SIGINT to the child python helper for clean socket teardown.
  let sigSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    src.setEventHandler {
      if proc.isRunning {
        kill(proc.processIdentifier, sig)
      }
    }
    src.resume()
    return src
  }
  do {
    try proc.run()
    fputs("[\(ts())] GeminiShellBridge helper started child_pid=\(proc.processIdentifier)\n", stderr)
    withExtendedLifetime(sigSources) {
      proc.waitUntilExit()
    }
    exit(proc.terminationStatus)
  } catch {
    fputs("[\(ts())] ERROR: failed to launch helper script (\(scriptPath)): \(error)\n", stderr)
    exit(1)
  }
}
