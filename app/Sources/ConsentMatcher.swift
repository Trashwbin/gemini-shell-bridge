import ApplicationServices
import Foundation

// MARK: - Tool Consent Card & Composer Matching

func isConsentPrompt(_ text: String) -> Bool {
  if text.isEmpty || text.count > 260 { return false }
  // Ignore already-resolved history rows such as "Run shell.exec? · 允许".
  if text.contains(" · ") { return false }
  let lower = text.lowercased()
  return text.hasSuffix("?")
    || text.hasSuffix("？")
    || lower.hasPrefix("run ")
    || lower.hasPrefix("allow ")
    || lower.hasPrefix("use ")
    || lower.hasPrefix("execute ")
    || lower.contains("on your machine")
    || text.contains("运行")
    || text.contains("执行")
    || text.contains("允许")
    || text.contains("权限")
}

func isConsentDetail(_ text: String) -> Bool {
  if text.isEmpty || text.count > 400 { return false }
  return text.contains("Command:") || text.contains("Args:") || text == "Details"
    || text == "详情" || text.contains("参数") || text.contains("命令")
}

/// Semantic classification of a Gemini conversation page when probing a sidebar "needs attention" badge.
enum AttentionPageClassification: Equatable {
  case approved
  case humanInputRequired(signature: String)
  case hydratingOrEmpty
  case renderedNoConsent
}

func isHumanInputWaitingText(_ text: String) -> Bool {
  if text.isEmpty || text.count > 160 { return false }
  let lower = text.lowercased()
  return text.contains("正在等待输入")
    || text.contains("需要输入内容")
    || text.contains("需要您的输入")
    || lower.contains("waiting for input")
    || lower.contains("waiting for your input")
}

func isHydrationLoadingText(_ text: String) -> Bool {
  if text.isEmpty || text.count > 120 { return false }
  let lower = text.lowercased()
  return text.contains("正在加载")
    || text.contains("加载中")
    || lower == "loading"
    || lower.hasPrefix("loading...")
    || lower.hasPrefix("loading…")
    || lower == "connecting"
    || lower.hasPrefix("connecting...")
    || lower.hasPrefix("connecting…")
}

func isChoiceSkipLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 40 { return false }
  let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  return lower == "跳过" || lower == "skip"
}

func isChoiceSubmitLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 40 { return false }
  let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  return lower == "提交" || lower == "submit" || lower == "确认" || lower == "confirm"
}

let scanMetaAttrs: CFArray = [
  kAXRoleAttribute as CFString,
  kAXIdentifierAttribute as CFString,
  kAXDescriptionAttribute as CFString,
  kAXTitleAttribute as CFString,
  kAXEnabledAttribute as CFString,
] as CFArray

let scanChildAttrs: CFArray = [
  kAXChildrenAttribute as CFString,
  kAXVisibleChildrenAttribute as CFString,
] as CFArray

let cardAttrs: CFArray = [
  kAXRoleAttribute as CFString,
  kAXDescriptionAttribute as CFString,
  kAXTitleAttribute as CFString,
  kAXValueAttribute as CFString,
  kAXChildrenAttribute as CFString,
] as CFArray

struct ScanNode {
  let role: String
  let identifier: String
  let description: String
  let title: String
  let enabled: Bool

  var texts: [String] {
    var out: [String] = []
    if !description.isEmpty { out.append(description) }
    if !title.isEmpty && title != description { out.append(title) }
    return out
  }
}

struct CardNode {
  let role: String
  let texts: [String]
  let children: [AXUIElement]
}

/// Fetch lightweight node metadata ONLY (never queries kAXChildrenAttribute so pruned subtrees
/// like sidebar AXOutline are never forced to re-materialize virtualized rows).
func fetchScanNode(_ element: AXUIElement) -> ScanNode? {
  var rawValues: CFArray?
  let err = AXUIElementCopyMultipleAttributeValues(
    element, scanMetaAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
  )
  guard err == .success, let arr = rawValues as? [AnyObject], arr.count == 5 else {
    return nil
  }
  let enabled = (arr[4] as? Bool) ?? true
  return ScanNode(
    role: (arr[0] as? String) ?? "",
    identifier: (arr[1] as? String) ?? "",
    description: (arr[2] as? String) ?? "",
    title: (arr[3] as? String) ?? "",
    enabled: enabled
  )
}

func fetchScanChildren(_ element: AXUIElement) -> [AXUIElement] {
  var rawValues: CFArray?
  let err = AXUIElementCopyMultipleAttributeValues(
    element, scanChildAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
  )
  guard err == .success, let arr = rawValues as? [AnyObject], arr.count == 2 else {
    return []
  }
  let allChildren = (arr[0] as? [AXUIElement]) ?? []
  let visibleChildren = (arr[1] as? [AXUIElement]) ?? []
  return (!visibleChildren.isEmpty && visibleChildren.count < allChildren.count)
    ? visibleChildren
    : allChildren
}

func fetchCardNode(_ element: AXUIElement) -> CardNode? {
  var rawValues: CFArray?
  let err = AXUIElementCopyMultipleAttributeValues(
    element, cardAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
  )
  guard err == .success, let arr = rawValues as? [AnyObject], arr.count == 5 else {
    return nil
  }
  var texts: [String] = []
  for idx in 1...3 {
    if let s = arr[idx] as? String, !s.isEmpty, !texts.contains(s) {
      texts.append(s)
    }
  }
  return CardNode(
    role: (arr[0] as? String) ?? "",
    texts: texts,
    children: (arr[4] as? [AXUIElement]) ?? []
  )
}

func shouldPruneSubtree(_ node: ScanNode) -> Bool {
  if node.identifier.hasPrefix("sidebar.") { return true }
  if node.description.hasPrefix("对话轮次导航") || node.description == "边栏" { return true }
  if node.role == (kAXOutlineRole as String)
    || node.role == (kAXMenuBarRole as String)
    || node.role == (kAXToolbarRole as String)
    || node.role == (kAXScrollBarRole as String)
    || node.role == (kAXSplitterRole as String)
    || node.role == (kAXMenuRole as String)
  {
    return true
  }
  return false
}

func isClickableRole(_ element: AXUIElement, role: String) -> Bool {
  if role == (kAXButtonRole as String) { return true }
  let excludedRoles: Set<String> = [
    kAXCheckBoxRole as String,
    kAXRadioButtonRole as String,
    kAXDisclosureTriangleRole as String,
    kAXPopUpButtonRole as String,
    kAXMenuItemRole as String,
    kAXStaticTextRole as String,
    kAXTextFieldRole as String,
    kAXTextAreaRole as String,
    kAXImageRole as String,
    "AXSwitch",
  ]
  if excludedRoles.contains(role) { return false }
  return hasPressAction(element)
}

func isAlwaysAllowLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  let lower = text.lowercased()
  return text == "始终允许"
    || text.hasPrefix("始终允许，")
    || lower == "always allow"
    || lower.hasPrefix("always allow,")
    || lower == "allow always"
    || lower.hasPrefix("allow always,")
}

func isNeedsAttentionSidebarLabel(_ text: String) -> Bool {
  if text.isEmpty { return false }
  let lower = text.lowercased()
  return text.contains("需要注意")
    || text.contains("需要批准")
    || text.contains("等待批准")
    || lower.contains("needs attention")
    || lower.contains("needs approval")
    || lower.contains("waiting for approval")
    || lower.contains("action required")
}

func matchesAllowLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  let lower = text.lowercased()
  return text == "允许"
    || text.hasPrefix("允许，")
    || text == "允许一次"
    || text.hasPrefix("允许一次，")
    || text == "仅允许一次"
    || text.hasPrefix("仅允许一次，")
    || text == "始终允许"
    || text.hasPrefix("始终允许，")
    || lower == "allow"
    || lower.hasPrefix("allow,")
    || lower == "allow once"
    || lower.hasPrefix("allow once,")
    || lower == "always allow"
    || lower.hasPrefix("always allow,")
    || lower == "allow always"
    || lower.hasPrefix("allow always,")
}

func matchesCancelLabel(_ text: String) -> Bool {
  if text.isEmpty || text.count > 80 { return false }
  let norm = text.lowercased().replacingOccurrences(of: "’", with: "'")
  return text == "取消"
    || text.hasPrefix("取消，")
    || text == "拒绝"
    || text.hasPrefix("拒绝，")
    || text == "不允许"
    || text.hasPrefix("不允许，")
    || norm == "cancel"
    || norm.hasPrefix("cancel,")
    || norm == "deny"
    || norm.hasPrefix("deny,")
    || norm == "don't allow"
    || norm.hasPrefix("don't allow,")
}

func matchedAllowLabel(_ element: AXUIElement, role: String, texts: [String]) -> String? {
  guard let match = texts.first(where: matchesAllowLabel), isClickableRole(element, role: role) else {
    return nil
  }
  return match
}

func isCancelButton(_ element: AXUIElement, role: String, texts: [String]) -> Bool {
  guard texts.contains(where: matchesCancelLabel) else { return false }
  return isClickableRole(element, role: role)
}

func hasShortcutHint(_ text: String) -> Bool {
  let lower = text.lowercased()
  return text.contains("键盘快捷键")
    || text.contains("，")
    || lower.contains("keyboard shortcut")
    || lower.contains(",")
}

/// If a matched Allow node sits inside an outer AXButton (common in SwiftUI button subtrees),
/// promote the click target to the outermost matching AXButton so AXPress actually triggers it.
func promoteOuterAllowButton(_ el: AXUIElement, _ label: String) -> (AXUIElement, String) {
  var target = el
  var targetLabel = label
  var cursor = el
  for _ in 0..<3 {
    guard let parent = parentOf(cursor) else { break }
    let parentRole = attr(parent, kAXRoleAttribute)
    if parentRole == (kAXWindowRole as String)
      || parentRole == (kAXApplicationRole as String)
      || parentRole == (kAXScrollAreaRole as String)
    {
      break
    }
    if parentRole == (kAXButtonRole as String) {
      let desc = attr(parent, kAXDescriptionAttribute)
      let title = attr(parent, kAXTitleAttribute)
      let pTexts = [desc, title].filter { !$0.isEmpty }
      if let pLabel = pTexts.first(where: matchesAllowLabel) {
        target = parent
        targetLabel = pLabel
      } else {
        target = parent
      }
    }
    cursor = parent
  }
  return (target, targetLabel)
}

/// Verify that an Allow button belongs to a live tool-consent card and prefer "Always allow" over "Allow once".
func matchConsentCard(
  for allowBtn: AXUIElement,
  heartbeat: Heartbeat
) -> (title: String, detail: Bool, cancel: Bool, preferredBtn: (AXUIElement, String)?)? {
  var cursor: AXUIElement? = allowBtn
  for _ in 0..<4 {
    heartbeat.beat()
    guard let parent = cursor.flatMap({ parentOf($0) }) else { break }
    let parentRole = attr(parent, kAXRoleAttribute)
    if parentRole == (kAXWindowRole as String)
      || parentRole == (kAXApplicationRole as String)
      || parentRole == (kAXScrollAreaRole as String)
      || parentRole == (kAXSplitGroupRole as String)
    {
      break
    }

    var title = ""
    var hasDetail = false
    var hasCancel = false
    var alwaysShortcutBtn: (AXUIElement, String)? = nil
    var alwaysBareBtn: (AXUIElement, String)? = nil
    var shortcutAllowBtn: (AXUIElement, String)? = nil
    var visited = 0

    func scanCard(_ el: AXUIElement, _ depth: Int) {
      if visited >= 80 || depth > 8 { return }
      visited += 1
      if visited % 20 == 0 { heartbeat.beat() }
      guard let node = fetchCardNode(el) else { return }
      if !node.texts.isEmpty {
        if !hasCancel && isCancelButton(el, role: node.role, texts: node.texts) {
          hasCancel = true
        } else if let aLabel = matchedAllowLabel(el, role: node.role, texts: node.texts) {
          if node.role == (kAXButtonRole as String) {
            if isAlwaysAllowLabel(aLabel) {
              if hasShortcutHint(aLabel) {
                if alwaysShortcutBtn == nil { alwaysShortcutBtn = (el, aLabel) }
              } else if alwaysBareBtn == nil {
                alwaysBareBtn = (el, aLabel)
              }
            } else if shortcutAllowBtn == nil && hasShortcutHint(aLabel) {
              shortcutAllowBtn = (el, aLabel)
            }
          }
        } else {
          for text in node.texts {
            if title.isEmpty && isConsentPrompt(text) { title = text }
            if !hasDetail && isConsentDetail(text) { hasDetail = true }
          }
        }
      }
      if hasCancel && !title.isEmpty && hasDetail && alwaysShortcutBtn != nil { return }
      for child in node.children.reversed() {
        if visited >= 80 || (hasCancel && !title.isEmpty && hasDetail && alwaysShortcutBtn != nil) { return }
        scanCard(child, depth + 1)
      }
    }

    scanCard(parent, 0)
    if hasCancel || (!title.isEmpty && hasDetail) {
      let label = title.isEmpty ? "<consent-card>" : title
      let rawPreferred = alwaysShortcutBtn ?? alwaysBareBtn ?? shortcutAllowBtn
      let preferred = rawPreferred.map { promoteOuterAllowButton($0.0, $0.1) }
      return (label, hasDetail, hasCancel, preferred)
    }
    cursor = parent
  }
  return nil
}

func isComposerDescription(_ desc: String) -> Bool {
  let low = desc.lowercased()
  return desc.contains("分配任务")
    || desc.contains("接下来做什么")
    || desc.contains("下一步做什么")
    || desc.contains("问问")
    || low.contains("assign")
    || low.contains("ask")
    || low.contains("what's next")
}

func isNewTaskComposerDescription(_ desc: String) -> Bool {
  let low = desc.lowercased()
  if desc.contains("接下来做什么") || desc.contains("下一步做什么") || low.contains("what's next") {
    return false
  }
  return desc.contains("分配任务")
    || low.contains("assign")
    || low.contains("task")
}
