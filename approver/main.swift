import AppKit
import ApplicationServices
import Darwin

// GeminiApprover: on-demand auto-approver for `--dangerously-skip-permissions` mode.
// Watches Gemini Mac App windows for tool-consent dialogs and clicks Allow.
// Strictly requires a recognized consent dialog prompt before pressing any Allow button.

setbuf(stderr, nil)

func ts() -> String {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss"
  return f.string(from: Date())
}

func attr(_ element: AXUIElement, _ key: String) -> String {
  var value: CFTypeRef?
  AXUIElementCopyAttributeValue(element, key as CFString, &value)
  return (value as? String) ?? ""
}

func walk(_ element: AXUIElement, _ depth: Int, _ out: inout [AXUIElement]) {
  out.append(element)
  if depth > 16 { return }
  var children: CFTypeRef?
  AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
  if let list = children as? [AXUIElement] {
    for child in list {
      walk(child, depth + 1, &out)
    }
  }
}

func isConsentPrompt(_ text: String) -> Bool {
  if text.isEmpty { return false }
  let lower = text.lowercased()
  return text.hasPrefix("Run exec?")
    || text.hasPrefix("Run shell.exec?")
    || (text.hasPrefix("Run ") && text.hasSuffix("?"))
    || lower.contains("run shell.exec")
    || lower.contains("run shell.")
    || lower.contains("run exec")
    || (lower.hasPrefix("allow ") && lower.contains("on your machine"))
    || text.contains("需要运行一个需要网络访问权限")
    || text.contains("允许运行")
}

func isAllowButton(_ text: String) -> Bool {
  text.contains("允许，键盘快捷键") || text == "允许" || text.hasPrefix("Allow")
}

// `--check`: report Accessibility trust status and exit without polling.
// Note: when run from a Terminal with Accessibility permission, macOS inherits the
// terminal's TCC grant. For real launchd trust, inspect `approver_trust=` in approver.log.
if CommandLine.arguments.contains("--check") {
  let trusted = AXIsProcessTrusted()
  print(trusted ? "trusted" : "untrusted")
  exit(trusted ? 0 : 1)
}

var trusted = AXIsProcessTrusted()
fputs("[\(ts())] approver_trust=\(trusted)\n", stderr)

if !trusted {
  // Prompt once so macOS registers GeminiApprover.app in System Settings -> Accessibility.
  let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
  _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
  while !AXIsProcessTrusted() {
    usleep(500_000)
  }
  trusted = true
  fputs("[\(ts())] approver_trust=true\n", stderr)
}

fputs("[\(ts())] GeminiApprover started trusted=\(trusted)\n", stderr)

// Watchdog: exit if Accessibility IPC stalls for >15s; launchd KeepAlive restarts it cleanly.
var lastBeat = Date()
let watchdog = Thread {
  while true {
    sleep(2)
    if Date().timeIntervalSince(lastBeat) > 15 {
      fputs("[\(ts())] watchdog: AX stalled >15s, exiting for launchd restart\n", stderr)
      exit(3)
    }
  }
}
watchdog.start()

var approvedCount = 0

while true {
  if let app = NSWorkspace.shared.runningApplications.first(where: {
    $0.bundleIdentifier == "com.google.GeminiMacOS" && !$0.isTerminated
  }) {
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    var rawWindows: CFTypeRef?
    AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows)

    for window in (rawWindows as? [AXUIElement]) ?? [] {
      var elements: [AXUIElement] = []
      walk(window, 0, &elements)

      var consentTitle = ""
      var allowButton: AXUIElement?
      var allowLabel = ""

      for el in elements {
        let desc = attr(el, kAXDescriptionAttribute)
        if consentTitle.isEmpty && isConsentPrompt(desc) {
          consentTitle = desc
        }
        if allowButton == nil && isAllowButton(desc) {
          allowButton = el
          allowLabel = desc
        }
      }

      if !consentTitle.isEmpty, let btn = allowButton {
        let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
        approvedCount += 1
        fputs(
          "[\(ts())] [\(approvedCount)] approved title=[\(consentTitle.prefix(80))] btn=[\(allowLabel.prefix(40))] err=\(err.rawValue)\n",
          stderr
        )
      }
    }
  }

  lastBeat = Date()
  usleep(300_000)
}
