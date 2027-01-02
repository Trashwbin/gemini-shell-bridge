import Foundation

// MARK: - Dynamic Gemini.app Localization Lexicon

/// Reads Gemini Mac App's own bundled `.lproj/{App,Shared}.strings` for its active locale
/// (plus `en` and `zh_CN` baselines and static fallbacks) so AX automation works across
/// any language configured for Gemini Mac App.
final class GeminiLexicon {
  static let shared = GeminiLexicon()

  struct Snapshot {
    let localeKey: String
    // MCP sync
    let alreadyConnectedNotices: [String]
    let customTabLabels: Set<String>
    let customTabIds: Set<String>
    let deleteMenuTerms: [String]
    // Sidebar & navigation
    let sidebarCustomizeLabels: Set<String>
    let sidebarNewChatLabels: Set<String>
    let sidebarMoreLabels: Set<String>
    let sidebarLessLabels: Set<String>
    let reloadMenuLabels: Set<String>
    let helpMenuLabels: Set<String>
    // Approval & attention
    let allowLabels: Set<String>
    let alwaysAllowLabels: Set<String>
    let cancelOrDenyLabels: Set<String>
    let needsAttentionTerms: [String]
    let waitingForInputTerms: [String]
    let loadingTerms: [String]
    let skipLabels: Set<String>
    let submitLabels: Set<String>
    let whatsNextTerms: [String]
    let newTaskComposerTerms: [String]
    let askComposerTerms: [String]
    // Model selector & zero-popup switching
    let nextModelMenuLabels: Set<String>
    let nextModelTooltipTerms: [String]
    let modelSelectorChooseTemplates: [String]
    let modelSelectorDescTerms: [String]
  }

  private static let geminiBundleId = "com.google.GeminiMacOS"
  private let lock = NSLock()
  private var cached: Snapshot?
  private var lastCheckedAt: TimeInterval = 0
  private let refreshInterval: TimeInterval = 3.0

  private init() {}

  var current: Snapshot {
    let now = CFAbsoluteTimeGetCurrent()
    lock.lock()
    if let snap = cached, (now - lastCheckedAt) < refreshInterval {
      lock.unlock()
      return snap
    }
    lock.unlock()

    let bundleURL = AXSupport.geminiAppURL() ?? URL(fileURLWithPath: "/Applications/Gemini.app")
    let (localeKey, lprojs) = Self.resolveLocales(bundleURL: bundleURL)

    lock.lock()
    if let snap = cached, snap.localeKey == localeKey {
      lastCheckedAt = now
      lock.unlock()
      return snap
    }
    lock.unlock()

    let built = Self.buildSnapshot(bundleURL: bundleURL, localeKey: localeKey, lprojs: lprojs)
    lock.lock()
    cached = built
    lastCheckedAt = now
    lock.unlock()
    return built
  }

  /// Normalize text for case- and smart-apostrophe-insensitive matching.
  static func normalize(_ s: String) -> String {
    s.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "’", with: "'")
      .lowercased()
  }

  /// Match a button label either exactly or when followed by a localized shortcut separator (`,`, `，`, `、`, ` (`).
  static func matchesButtonLabel(_ raw: String, in normalizedSet: Set<String>) -> Bool {
    let norm = normalize(raw)
    guard !norm.isEmpty else { return false }
    if normalizedSet.contains(norm) { return true }
    for candidate in normalizedSet {
      guard norm.hasPrefix(candidate), norm.count > candidate.count else { continue }
      let nextIdx = norm.index(norm.startIndex, offsetBy: candidate.count)
      let ch = norm[nextIdx]
      if ch == "," || ch == "，" || ch == "、" || ch == "(" {
        return true
      }
      if ch == " " {
        let rest = norm[norm.index(after: nextIdx)...]
        if rest.hasPrefix("(") { return true }
      }
    }
    return false
  }

  /// Check if `raw` contains any normalized substring from `terms`.
  static func containsAny(_ raw: String, terms: [String]) -> Bool {
    let norm = normalize(raw)
    guard !norm.isEmpty else { return false }
    for term in terms where !term.isEmpty {
      if norm.contains(term) { return true }
    }
    return false
  }

  // MARK: - Locale Resolution & .strings Loading

  private static func resolveLocales(bundleURL: URL) -> (key: String, lprojs: [String]) {
    CFPreferencesAppSynchronize(geminiBundleId as CFString)
    var prefs: [String] = []
    if let appLangs = CFPreferencesCopyAppValue("AppleLanguages" as CFString, geminiBundleId as CFString) as? [String] {
      prefs.append(contentsOf: appLangs)
    }
    prefs.append(contentsOf: Locale.preferredLanguages)

    var resolved: [String] = []
    if let bundle = Bundle(url: bundleURL) {
      let available = bundle.localizations
      if !available.isEmpty && !prefs.isEmpty {
        let matched = Bundle.preferredLocalizations(from: available, forPreferences: prefs)
        for loc in matched.prefix(2) {
          if !resolved.contains(loc) { resolved.append(loc) }
        }
      }
    }
    for baseline in ["en", "zh_CN"] {
      if !resolved.contains(baseline) { resolved.append(baseline) }
    }
    let key = "\(bundleURL.path)|\(resolved.joined(separator: ","))"
    return (key, resolved)
  }

  private static func loadTable(bundleURL: URL, lproj: String, table: String) -> [String: String] {
    let url = bundleURL
      .appendingPathComponent("Contents/Resources/\(lproj).lproj/\(table).strings")
    guard let dict = NSDictionary(contentsOf: url) as? [String: String] else {
      return [:]
    }
    return dict
  }

  private static func buildSnapshot(bundleURL: URL, localeKey: String, lprojs: [String]) -> Snapshot {
    var appTables: [[String: String]] = []
    var sharedTables: [[String: String]] = []
    for loc in lprojs {
      let a = loadTable(bundleURL: bundleURL, lproj: loc, table: "App")
      if !a.isEmpty { appTables.append(a) }
      let s = loadTable(bundleURL: bundleURL, lproj: loc, table: "Shared")
      if !s.isEmpty { sharedTables.append(s) }
    }

    func collectRaw(appKeys: [String] = [], sharedKeys: [String] = [], fallbacks: [String] = []) -> [String] {
      var seen = Set<String>()
      var out: [String] = []
      func add(_ val: String) {
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if seen.insert(trimmed).inserted { out.append(trimmed) }
      }
      for tbl in appTables {
        for k in appKeys {
          if let v = tbl[k] { add(v) }
        }
      }
      for tbl in sharedTables {
        for k in sharedKeys {
          if let v = tbl[k] { add(v) }
        }
      }
      for fb in fallbacks { add(fb) }
      return out
    }

    func collectNormalizedSet(appKeys: [String] = [], sharedKeys: [String] = [], fallbacks: [String] = []) -> Set<String> {
      var out = Set<String>()
      for v in collectRaw(appKeys: appKeys, sharedKeys: sharedKeys, fallbacks: fallbacks) {
        let n = normalize(v)
        if !n.isEmpty { out.insert(n) }
      }
      return out
    }

    func collectNormalizedTerms(appKeys: [String] = [], sharedKeys: [String] = [], fallbacks: [String] = []) -> [String] {
      var seen = Set<String>()
      var out: [String] = []
      for v in collectRaw(appKeys: appKeys, sharedKeys: sharedKeys, fallbacks: fallbacks) {
        let n = normalize(v)
        if !n.isEmpty && seen.insert(n).inserted { out.append(n) }
      }
      return out
    }

    // MCP Sync
    let alreadyConnected = collectNormalizedTerms(
      appKeys: [
        "CUSTOM_MCP_DUPLICATE_URL_ERROR",
        "CUSTOM_MCP_REGISTRATION_DUPLICATE_APP_ERROR",
      ],
      fallbacks: [
        "已关联此 mcp",
        "已连接此 mcp",
        "already connected",
        "already linked",
      ]
    )

    let customRaw = collectRaw(
      appKeys: ["JANUS_CUSTOMIZE_CREATE_CUSTOM_APP_BUTTON_TITLE"],
      sharedKeys: ["CUSTOMIZE_ACTION_PERMISSION_CUSTOM", "AGENT_SCHEDULE_TYPE_CUSTOM"],
      fallbacks: ["自定义", "Custom"]
    )
    let customLabels = Set(customRaw.map(normalize))
    var customIds = Set<String>()
    for raw in customRaw {
      customIds.insert("tab_stop_\(raw)")
    }

    let deleteTerms = collectNormalizedTerms(
      appKeys: [
        "CUSTOM_MCP_REMOVE_DIALOG_CONFIRM_BUTTON",
        "CUSTOM_MCP_DETAIL_REMOVE_APP_BUTTON",
        "AGENT_WORK_PANE_REMOVE_BUTTON",
      ],
      sharedKeys: ["CUSTOMIZE_APP_DELETE_BUTTON"],
      fallbacks: ["删除", "移除", "delete", "remove"]
    )

    // Sidebar & Navigation
    let customizeLabels = collectNormalizedSet(
      appKeys: ["SIDEBAR_CUSTOMIZE_SECTION_TITLE", "JANUS_SIDEBAR_CUSTOMIZE_TITLE"],
      sharedKeys: ["Sidebar_RailItem_Customize_Title"],
      fallbacks: ["自定义", "Customize"]
    )

    let newChatLabels = collectNormalizedSet(
      appKeys: [
        "SIDEBAR_NEW_CHAT_TITLE",
        "ACTIONS_BAR_NEW_CHAT",
        "MENU_NEW_CHAT",
        "MINICHAT_WINDOW_NEW_CHAT",
        "OMNICHAT_WINDOW_NEW_CHAT",
      ],
      sharedKeys: ["Sidebar_RailItem_NewChat_Title"],
      fallbacks: ["发起新对话", "新对话", "New chat", "New Chat"]
    )

    let moreLabels = collectNormalizedSet(
      appKeys: ["SIDEBAR_MORE_TITLE"],
      sharedKeys: ["GEMINI_SIDEBAR_RAIL_MORE_TITLE"],
      fallbacks: ["更多", "More"]
    )

    let lessLabels = collectNormalizedSet(
      appKeys: ["COWORK_ONBOARDING_COLLAPSE", "CUSTOM_MCP_REVIEW_SHOW_LESS_BUTTON"],
      sharedKeys: [
        "ACTION_CARD_SHOW_LESS_BUTTON_TITLE",
        "GEMSpacesShowLessTitle",
        "GEMINI_SHARED_COLLAPSE",
      ],
      fallbacks: ["收起", "更少", "Less", "Show less"]
    )

    let reloadLabels = collectNormalizedSet(
      appKeys: ["MENU_RELOAD_CHATS", "AGENT_BROWSER_RELOAD"],
      sharedKeys: ["GEMSpacesReloadMenuAction"],
      fallbacks: ["重新加载", "Reload"]
    )

    let helpLabels = collectNormalizedSet(
      appKeys: ["SETTINGS_MENU_HELP"],
      sharedKeys: ["THREAD_OVERFLOW_MENU_HELP"],
      fallbacks: ["帮助", "Help"]
    )

    // Approval & Attention
    let alwaysAllow = collectNormalizedSet(
      appKeys: ["ComputerUsePermissionAlwaysAllow"],
      sharedKeys: ["GEMINI_SHARED_ALWAYS_ALLOW", "CUSTOMIZE_ACTION_PERMISSION_ALWAYS_ALLOW"],
      fallbacks: ["始终允许", "Always allow", "Allow always"]
    )

    let allow = collectNormalizedSet(
      appKeys: [
        "InlineConfirmationAllowButton",
        "InlineConfirmationAllowOnceButton",
        "ComputerUsePermissionAllowOnce",
        "ComputerUsePermissionAlwaysAllow",
        "ComputerUsePermissionAllowForChat",
        "START_MCP_SERVER_CONFIRM_ALLOW",
        "COMPUTER_CONTROL_ALLOW",
        "CONNECTED_FOLDERS_ALLOW_BUTTON",
        "AGENT_BROWSER_PERMISSION_ALLOW",
      ],
      sharedKeys: [
        "GEMINI_SHARED_ALLOW",
        "GEMINI_SHARED_ALWAYS_ALLOW",
        "GEMINI_SHARED_ALLOW_FOR_THIS_CHAT",
        "CANVAS_CODE_PREVIEW_CONSENT_ALLOW_ONCE",
      ],
      fallbacks: [
        "允许", "允许一次", "仅允许一次", "始终允许",
        "Allow", "Allow once", "Always allow", "Allow always",
      ]
    )

    let cancelOrDeny = collectNormalizedSet(
      appKeys: [
        "InlineConfirmationCancelButton",
        "CANCEL_BUTTON",
        "ComputerUsePermissionDeny",
        "ComputerUsePermissionDontAllow",
        "START_MCP_SERVER_CONFIRM_DONT_ALLOW",
        "AGENT_BROWSER_DENY",
        "COMPUTER_CONTROL_DONT_ALLOW",
        "AGENT_BROWSER_CARD_DONT_ALLOW",
      ],
      sharedKeys: [
        "GEMINI_SHARED_CANCEL",
        "GEMINI_SHARED_DONT_ALLOW",
      ],
      fallbacks: [
        "取消", "拒绝", "不允许",
        "Cancel", "Deny", "Don't allow",
      ]
    )

    let needsAttention = collectNormalizedTerms(
      appKeys: [
        "SIDEBAR_TASK_BADGE_NEEDS_ATTENTION",
        "SIDEBAR_TASK_FILTER_NEEDS_ATTENTION",
      ],
      sharedKeys: [
        "CONVERSATION_STATUS_BADGE_NEEDS_ATTENTION_A11Y_VALUE",
        "Sidebar_Section_Conversations_Filter_NeedsAttention",
      ],
      fallbacks: [
        "需要注意", "需要批准", "等待批准",
        "needs attention", "needs approval", "waiting for approval", "action required",
      ]
    )

    let waitingForInput = collectNormalizedTerms(
      appKeys: ["PROCESSING_TIMELINE_WAITING_FOR_INPUT_INLINE"],
      sharedKeys: ["VegaTaskWaitingForInputActivity"],
      fallbacks: [
        "正在等待输入", "需要输入内容", "需要您的输入",
        "waiting for input", "waiting for your input",
      ]
    )

    let loading = collectNormalizedTerms(
      appKeys: [
        "LoadingCaption",
        "SETTINGS_LOADING",
        "UNIFIED_TOOL_PICKER_LOADING",
        "YOUR_GEMINI_VEGA_LOADING",
      ],
      sharedKeys: [
        "VegaCommonLoading",
        "CANVAS_LOADING_OVERLAY_ACCESSIBILITY_LABEL",
      ],
      fallbacks: [
        "正在加载", "加载中", "loading", "connecting",
      ]
    )

    let skip = collectNormalizedSet(
      appKeys: ["ONBOARDING_SHEET_SKIP_BUTTON"],
      sharedKeys: ["GEMINI_SHARED_SKIP"],
      fallbacks: ["跳过", "Skip"]
    )

    let submit = collectNormalizedSet(
      appKeys: ["CHAT_INPUT_SUBMIT", "AGENT_BROWSER_CONFIRM_SUBMIT_ALLOW"],
      sharedKeys: ["GEMINI_SHARED_SUBMIT"],
      fallbacks: ["提交", "确认", "Submit", "Confirm"]
    )

    let whatsNext = collectNormalizedTerms(
      appKeys: ["AGENT_CONVERSATION_PLACEHOLDER"],
      sharedKeys: ["UserInputPlaceholderRemyChat"],
      fallbacks: ["接下来做什么", "下一步做什么", "what's next"]
    )

    let newTaskComposer = collectNormalizedTerms(
      appKeys: ["CHAT_INPUT_PLACEHOLDER_ASSIGN_TASK"],
      fallbacks: ["分配任务", "assign a task"]
    )

    let askComposer = collectNormalizedTerms(
      appKeys: ["TALK_TO_GEMINI", "ASK_GEMINI_BUTTON"],
      sharedKeys: ["UserInputPlaceholderStandardModeConcise"],
      fallbacks: ["问问 gemini", "ask gemini"]
    )

    // Model selector & zero-popup switching
    let nextModelMenu = collectNormalizedSet(
      appKeys: ["MENU_NEXT_MODEL"],
      fallbacks: ["下一个模型", "Next Model"]
    )

    let nextModelTooltip = collectNormalizedTerms(
      appKeys: ["TOOLTIP_NEXT_MODEL", "MENU_NEXT_MODEL"],
      fallbacks: ["下一个模型", "next model"]
    )

    let modelSelectorTemplates = collectRaw(
      appKeys: ["MODEL_SELECTOR_CHOOSE_MODEL"],
      fallbacks: ["%@，选择模型", "%@, Select model"]
    )

    var modelDescTermsSeen = Set<String>()
    var modelDescTerms: [String] = []
    func addModelDescTerm(_ raw: String) {
      let n = normalize(raw).trimmingCharacters(in: CharacterSet(charactersIn: " ,，:：-–—"))
      guard n.count >= 2 else { return }
      if modelDescTermsSeen.insert(n).inserted {
        modelDescTerms.append(n)
      }
    }
    for tpl in modelSelectorTemplates {
      let parts = tpl.components(separatedBy: "%@")
      for part in parts {
        addModelDescTerm(part)
      }
    }
    for fb in ["选择模型", "select model", "choose model", "model picker", "模式选择器"] {
      addModelDescTerm(fb)
    }

    return Snapshot(
      localeKey: localeKey,
      alreadyConnectedNotices: alreadyConnected,
      customTabLabels: customLabels,
      customTabIds: customIds,
      deleteMenuTerms: deleteTerms,
      sidebarCustomizeLabels: customizeLabels,
      sidebarNewChatLabels: newChatLabels,
      sidebarMoreLabels: moreLabels,
      sidebarLessLabels: lessLabels,
      reloadMenuLabels: reloadLabels,
      helpMenuLabels: helpLabels,
      allowLabels: allow,
      alwaysAllowLabels: alwaysAllow,
      cancelOrDenyLabels: cancelOrDeny,
      needsAttentionTerms: needsAttention,
      waitingForInputTerms: waitingForInput,
      loadingTerms: loading,
      skipLabels: skip,
      submitLabels: submit,
      whatsNextTerms: whatsNext,
      newTaskComposerTerms: newTaskComposer,
      askComposerTerms: askComposer,
      nextModelMenuLabels: nextModelMenu,
      nextModelTooltipTerms: nextModelTooltip,
      modelSelectorChooseTemplates: modelSelectorTemplates,
      modelSelectorDescTerms: modelDescTerms
    )
  }
}
