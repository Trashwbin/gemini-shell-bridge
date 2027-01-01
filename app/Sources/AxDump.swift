import AppKit
import ApplicationServices
import Darwin
import Foundation

// MARK: - Accessibility Tree Dump (for offline scanner regression fixtures)

private struct AxDumpNode: Encodable {
  let role: String
  let subrole: String?
  let identifier: String?
  let description: String?
  let title: String?
  let value: String?
  let enabled: Bool
  let actions: [String]?
  let childCount: Int
  let visibleChildCount: Int
  let usedVisibleChildren: Bool
  let pruned: Bool?
  let children: [AxDumpNode]?
}

private struct AxDumpEnvelope: Encodable {
  let schemaVersion: Int
  let capturedAt: String
  let convId: String?
  let windowTitle: String
  let pruneSidebar: Bool
  let maxNodes: Int
  let maxDepth: Int
  let nodeCount: Int
  let truncated: Bool
  let root: AxDumpNode
}

private func dumpAxActions(_ el: AXUIElement) -> [String] {
  var raw: CFArray?
  guard AXUIElementCopyActionNames(el, &raw) == .success,
        let list = raw as? [String] else {
    return []
  }
  return list
}

private func dumpAxValuePreview(_ el: AXUIElement, maxChars: Int = 300) -> String? {
  var raw: CFTypeRef?
  guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &raw) == .success,
        let s = raw as? String, !s.isEmpty else {
    return nil
  }
  if s.count <= maxChars { return s }
  return String(s.prefix(maxChars)) + "... [truncated \(s.count) chars]"
}

private func dumpChildrenMeta(_ el: AXUIElement) -> (chosen: [AXUIElement], allCount: Int, visCount: Int, usedVis: Bool) {
  var rawValues: CFArray?
  let err = AXUIElementCopyMultipleAttributeValues(
    el, scanChildAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
  )
  guard err == .success, let arr = rawValues as? [AnyObject], arr.count == 2 else {
    return ([], 0, 0, false)
  }
  let allChildren = (arr[0] as? [AXUIElement]) ?? []
  let visibleChildren = (arr[1] as? [AXUIElement]) ?? []
  let usedVis = !visibleChildren.isEmpty && visibleChildren.count < allChildren.count
  return (usedVis ? visibleChildren : allChildren, allChildren.count, visibleChildren.count, usedVis)
}

private func findSidebarButtonScrolling(in window: AXUIElement, convId: String) -> AXUIElement? {
  if let hit = AXSupport.findInVisibleSidebarRows(in: window, matching: { AXSupport.axId($0) == convId }) {
    return hit
  }
  var pos = 0.0
  while pos <= 1.001 {
    _ = AXSupport.setSidebarVerticalScrollValue(min(pos, 1.0), in: window)
    usleep(80_000)
    if let hit = AXSupport.findInVisibleSidebarRows(in: window, matching: { AXSupport.axId($0) == convId }) {
      return hit
    }
    pos += 0.12
  }
  return nil
}

func runAxDumpMode(args: [String]) -> Never {
  var convId: String? = nil
  var outPath: String? = nil
  var maxNodes = 4000
  var maxDepth = 36
  var settleMs: UInt32 = 900
  var includeSidebar = false

  var idx = 0
  while idx < args.count {
    let a = args[idx]
    if a == "--conv", idx + 1 < args.count {
      let raw = args[idx + 1]
      convId = raw.hasPrefix("sidebar.conversation.") ? raw : "sidebar.conversation.\(raw)"
      idx += 2
    } else if a == "--out", idx + 1 < args.count {
      outPath = args[idx + 1]
      idx += 2
    } else if a == "--max-nodes", idx + 1 < args.count, let v = Int(args[idx + 1]), v > 0 {
      maxNodes = min(20000, v)
      idx += 2
    } else if a == "--max-depth", idx + 1 < args.count, let v = Int(args[idx + 1]), v > 0 {
      maxDepth = min(64, v)
      idx += 2
    } else if a == "--settle-ms", idx + 1 < args.count, let v = UInt32(args[idx + 1]) {
      settleMs = min(15000, v)
      idx += 2
    } else if a == "--include-sidebar" {
      includeSidebar = true
      idx += 1
    } else {
      idx += 1
    }
  }

  guard AXIsProcessTrusted() else {
    fputs("error: GeminiShellBridge does not have Accessibility permission\n", stderr)
    exit(1)
  }
  guard let pid = findGeminiPIDs().first else {
    fputs("error: Gemini Mac App window not found\n", stderr)
    exit(1)
  }
  let axApp = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(axApp, 2.0)
  guard let window = AgentDispatcher.findMainWindow(for: pid) else {
    fputs("error: Gemini Mac App window not found\n", stderr)
    exit(1)
  }

  var acquiredLock = false
  var savedView: SavedGeminiView = .unknown
  var savedScroll: Double? = nil
  var didSwitch = false

  if let targetConv = convId {
    acquiredLock = UiAutomationLock.shared.acquire(timeout: 8.0, reason: "ax_dump")
    guard acquiredLock else {
      fputs("error: failed to acquire UiAutomationLock\n", stderr)
      exit(1)
    }
    savedView = AXSupport.captureActiveViewWithoutTogglingSidebar(window: window)
    savedScroll = AXSupport.sidebarVerticalScrollValue(in: window)

    if case .conversation(let curCid) = savedView, curCid == targetConv {
      // Already on target conversation.
    } else {
      guard let btn = findSidebarButtonScrolling(in: window, convId: targetConv) else {
        if let orig = savedScroll {
          _ = AXSupport.setSidebarVerticalScrollValue(orig, in: window)
        }
        UiAutomationLock.shared.release()
        fputs("error: conversation \(targetConv) not found in sidebar\n", stderr)
        exit(1)
      }
      _ = AXUIElementPerformAction(btn, kAXPressAction as CFString)
      didSwitch = true
      usleep(settleMs * 1000)
    }
  }

  func cleanupBeforeExit() {
    if let orig = savedScroll {
      _ = AXSupport.setSidebarVerticalScrollValue(orig, in: window)
      usleep(60_000)
    }
    if didSwitch {
      AXSupport.restoreActiveViewInBackground(window: window, saved: savedView)
    }
    if acquiredLock {
      UiAutomationLock.shared.release()
    }
  }

  let windowTitle = AXSupport.axTitle(window)

  var count = 0
  var truncated = false
  let pruneSidebar = !includeSidebar

  func buildTree(_ el: AXUIElement, _ depth: Int) -> AxDumpNode {
    count += 1
    let scan = fetchScanNode(el)
    let role = scan?.role ?? AXSupport.axRole(el)
    let identifier = scan?.identifier ?? AXSupport.axId(el)
    let desc = scan?.description ?? AXSupport.axDesc(el)
    let title = scan?.title ?? AXSupport.axTitle(el)
    let enabled = scan?.enabled ?? AXSupport.axEnabled(el)
    let subrole = attr(el, kAXSubroleAttribute as String)
    let val = dumpAxValuePreview(el)
    let actions = dumpAxActions(el)

    let isSidebarNode = pruneSidebar && depth > 0 && (
      role == (kAXOutlineRole as String)
        || identifier.hasPrefix("sidebar.")
        || desc == "边栏"
        || desc.caseInsensitiveCompare("sidebar") == .orderedSame
        || role == (kAXMenuBarRole as String)
    )
    if isSidebarNode {
      return AxDumpNode(
        role: role,
        subrole: subrole.isEmpty ? nil : subrole,
        identifier: identifier.isEmpty ? nil : identifier,
        description: desc.isEmpty ? nil : desc,
        title: title.isEmpty ? nil : title,
        value: nil,
        enabled: enabled,
        actions: actions.isEmpty ? nil : actions,
        childCount: 0,
        visibleChildCount: 0,
        usedVisibleChildren: false,
        pruned: true,
        children: nil
      )
    }

    if depth >= maxDepth || count >= maxNodes {
      if count >= maxNodes { truncated = true }
      return AxDumpNode(
        role: role,
        subrole: subrole.isEmpty ? nil : subrole,
        identifier: identifier.isEmpty ? nil : identifier,
        description: desc.isEmpty ? nil : desc,
        title: title.isEmpty ? nil : title,
        value: val,
        enabled: enabled,
        actions: actions.isEmpty ? nil : actions,
        childCount: 0,
        visibleChildCount: 0,
        usedVisibleChildren: false,
        pruned: nil,
        children: nil
      )
    }

    let (chosen, allCount, visCount, usedVis) = dumpChildrenMeta(el)
    var childNodes: [AxDumpNode] = []
    childNodes.reserveCapacity(chosen.count)
    for child in chosen {
      if count >= maxNodes {
        truncated = true
        break
      }
      childNodes.append(buildTree(child, depth + 1))
    }

    return AxDumpNode(
      role: role,
      subrole: subrole.isEmpty ? nil : subrole,
      identifier: identifier.isEmpty ? nil : identifier,
      description: desc.isEmpty ? nil : desc,
      title: title.isEmpty ? nil : title,
      value: val,
      enabled: enabled,
      actions: actions.isEmpty ? nil : actions,
      childCount: allCount,
      visibleChildCount: visCount,
      usedVisibleChildren: usedVis,
      pruned: nil,
      children: childNodes.isEmpty ? nil : childNodes
    )
  }

  let rootNode = buildTree(window, 0)
  let iso = ISO8601DateFormatter()
  let envelope = AxDumpEnvelope(
    schemaVersion: 1,
    capturedAt: iso.string(from: Date()),
    convId: convId,
    windowTitle: windowTitle,
    pruneSidebar: pruneSidebar,
    maxNodes: maxNodes,
    maxDepth: maxDepth,
    nodeCount: count,
    truncated: truncated,
    root: rootNode
  )

  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  guard let data = try? encoder.encode(envelope) else {
    cleanupBeforeExit()
    fputs("error: failed to encode AX dump JSON\n", stderr)
    exit(1)
  }

  if let path = outPath {
    do {
      let url = URL(fileURLWithPath: path)
      let dir = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true
      )
      let nonce = String(UUID().uuidString.prefix(8))
      let tmpUrl = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(getpid()).\(nonce)")
      let fd = Darwin.open(tmpUrl.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      var writeOk = false
      defer {
        Darwin.close(fd)
        if !writeOk { _ = Darwin.unlink(tmpUrl.path) }
      }
      _ = Darwin.fchmod(fd, 0o600)
      try data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var written = 0
        while written < rawBuf.count {
          let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
          if n < 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          }
          written += n
        }
      }
      if Darwin.rename(tmpUrl.path, url.path) != 0 {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      writeOk = true
      fputs("ax-dump: wrote \(count) nodes (truncated=\(truncated)) to \(path)\n", stderr)
    } catch {
      cleanupBeforeExit()
      fputs("error: failed to write \(path): \(error)\n", stderr)
      exit(1)
    }
  } else if let text = String(data: data, encoding: .utf8) {
    print(text)
  }
  cleanupBeforeExit()
  exit(0)
}
