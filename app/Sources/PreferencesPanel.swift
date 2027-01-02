import AppKit
import ApplicationServices
import Foundation

// MARK: - Bridge Protocol between PreferencesPanel and StatusBarController

struct PreferencesRemoteSnapshot {
  let busy: Bool
  let busyLabel: String
  let errorText: String?
  let isGeminiStateError: Bool
  let mode: String?
  let mcpUrl: String?

  var isRunning: Bool { mcpUrl != nil && !(mcpUrl?.isEmpty ?? true) }
}

struct PreferencesGeneralAsyncStatus {
  let helperRunning: Bool
  let fullDiskAccess: Bool?
  let geminiStoreExists: Bool
  let connectorReady: Bool
  let cliInstalled: Bool
  let cliPath: String
  let shellSkillInstalled: Bool
  let shellSkillUpToDate: Bool
}

enum PanelBannerLevel {
  case error
  case warning
  case info
  case success
}

enum PanelBannerAction {
  case openGemini
  case restartGemini
  case requestAccessibility
  case repairService
}

struct PanelBannerMessage {
  let level: PanelBannerLevel
  let text: String
  let action: PanelBannerAction?
  let autoDismissSeconds: TimeInterval?

  init(
    level: PanelBannerLevel,
    text: String,
    action: PanelBannerAction? = nil,
    autoDismissSeconds: TimeInterval? = nil
  ) {
    self.level = level
    self.text = text
    self.action = action
    self.autoDismissSeconds = autoDismissSeconds
  }
}

protocol PreferencesPanelBridge: AnyObject {
  var axTrusted: Bool { get }
  var geminiAppState: GeminiAppState { get }
  var mcpNeedsGeminiRestart: Bool { get }
  var isRestartingGemini: Bool { get }
  var isSyncingShellSkill: Bool { get }
  var autoApproveEnabled: Bool { get }
  var modelGuardEnabled: Bool { get }
  var preventSleepEnabled: Bool { get }
  var isSleepAssertionActive: Bool { get }
  var takeoverOverlayEnabled: Bool { get }
  var appVersionString: String { get }
  var dataDirPath: String { get }
  var availableUpdate: AvailableUpdateInfo? { get }

  func checkForUpdatesFromPanel(completion: @escaping (UpdateCheckResult) -> Void)
  func openUpdateReleasePageFromPanel()
  func dismissAvailableUpdateFromPanel()

  func remoteSnapshot() -> PreferencesRemoteSnapshot
  func clearRemoteErrorFromPanel()
  func launchGeminiFromPanel()
  func restartGeminiFromPanel()
  func fetchGeneralAsyncStatus(completion: @escaping (PreferencesGeneralAsyncStatus) -> Void)
  func requestAccessibilityPermissionFromPanel()
  func requestFullDiskAccessPermissionFromPanel()
  func setAutoApproveFromPanel(_ enabled: Bool)
  func setModelGuardFromPanel(_ enabled: Bool)
  func setPreventSleepFromPanel(_ enabled: Bool)
  func setTakeoverOverlayFromPanel(_ enabled: Bool)
  func startHelperFromPanel(completion: @escaping (Bool, String) -> Void)
  func setCliInstalledFromPanel(_ install: Bool, completion: @escaping (Bool, String) -> Void)
  func syncShellSkillToGeminiFromPanel(completion: @escaping (Bool, String) -> Void)
  func resolveShellSkillFileURL() -> URL?
  func startRemoteFromPanel(
    fixed: Bool,
    url: String,
    token: String,
    tunnel: String,
    port: Int?
  )
  func restartRemoteFromPanel(fixed: Bool)
  func isCloudflaredInstalled() -> Bool
  func isHomebrewInstalled() -> Bool
  func installCloudflaredFromPanel(completion: @escaping (Bool, String) -> Void)
  func stopRemoteFromPanel()
  func rotateRemoteFromPanel()
  func syncRemoteFromPanel()
  func copyRemoteUrlFromPanel()
  func openAuditLogFromPanel()
  func openApproverLogFromPanel()
  func openHelperLogFromPanel()
  func openRemoteLogFromPanel()
  func openLogsDirectoryFromPanel()
  func stopAssistantFromPanel()
  func preregisterChangedFromPanel()
  func fetchSubagentSnapshot(completion: @escaping (SubagentSnapshot?) -> Void)
  func setupSubagentHarnessFromPanel(client: String, remove: Bool, completion: @escaping (Bool, String) -> Void)
  func updateSubagentConfigFromPanel(defaultModel: String?, defaultCleanup: String?, autoGcEnabled: Bool?, cleanupIdleSeconds: Int?, completion: @escaping (Bool, String) -> Void)
  func scanSubagentModelsFromPanel(completion: @escaping (Bool, [String], String?, String) -> Void)
  func openSubagentTasksDirectoryFromPanel()
}

// MARK: - Shared Apple Liquid Glass UI Helpers (macOS 26 NSGlassEffectView + 14/15 translucent fallback)

func makeGlassCard(
  content: NSView,
  padding: NSEdgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14),
  cornerRadius: CGFloat = 14
) -> NSView {
  let wrapper = NSView()
  wrapper.translatesAutoresizingMaskIntoConstraints = false
  content.translatesAutoresizingMaskIntoConstraints = false
  wrapper.addSubview(content)
  NSLayoutConstraint.activate([
    content.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: padding.top),
    content.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: padding.left),
    content.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -padding.right),
    content.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -padding.bottom),
  ])

  #if compiler(>=6.2)
  if #available(macOS 26.0, *) {
    let glass = NSGlassEffectView()
    glass.style = .regular
    glass.cornerRadius = cornerRadius
    glass.translatesAutoresizingMaskIntoConstraints = false
    glass.contentView = wrapper
    if wrapper.superview != nil {
      NSLayoutConstraint.activate([
        wrapper.topAnchor.constraint(equalTo: glass.topAnchor),
        wrapper.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
        wrapper.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
        wrapper.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
      ])
    }
    return glass
  }
  #endif
  let fx = NSVisualEffectView()
  fx.material = .hudWindow
  fx.blendingMode = .withinWindow
  fx.state = .active
  fx.wantsLayer = true
  fx.layer?.cornerRadius = cornerRadius
  fx.layer?.masksToBounds = true
  fx.layer?.borderWidth = 0.5
  fx.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
  fx.translatesAutoresizingMaskIntoConstraints = false
  fx.addSubview(wrapper)
  NSLayoutConstraint.activate([
    wrapper.topAnchor.constraint(equalTo: fx.topAnchor),
    wrapper.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
    wrapper.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
    wrapper.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
  ])
  return fx
}

private func makeStatusDot() -> NSView {
  let dot = NSView()
  dot.wantsLayer = true
  dot.layer?.cornerRadius = 4
  dot.translatesAutoresizingMaskIntoConstraints = false
  NSLayoutConstraint.activate([
    dot.widthAnchor.constraint(equalToConstant: 8),
    dot.heightAnchor.constraint(equalToConstant: 8),
  ])
  return dot
}

private func makeRowSeparator() -> NSBox {
  let sep = NSBox()
  sep.boxType = .separator
  sep.translatesAutoresizingMaskIntoConstraints = false
  return sep
}

private func makeFlexSpacer() -> NSView {
  let v = NSView()
  v.translatesAutoresizingMaskIntoConstraints = false
  v.heightAnchor.constraint(equalToConstant: 1).isActive = true
  v.setContentHuggingPriority(.defaultLow, for: .horizontal)
  v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
  return v
}

// MARK: - Tab 1: General

private final class GeneralTabView: NSView {
  private weak var bridge: PreferencesPanelBridge?
  private let onBanner: (PanelBannerMessage) -> Void
  private let onClearBanner: () -> Void
  private let onServiceHealthChanged: (Bool, Bool) -> Void
  private let onRepairService: () -> Void
  private let isRepairingProvider: () -> Bool

  private let axDot = makeStatusDot()
  private let axStatusLabel = NSTextField(labelWithString: "")
  private var axActionBtn: NSButton!

  private let fdaDot = makeStatusDot()
  private let fdaStatusLabel = NSTextField(labelWithString: L10n.t("common.checking"))
  private var fdaActionBtn: NSButton!

  private let localMcpDot = makeStatusDot()
  private let localMcpStatusLabel = NSTextField(labelWithString: L10n.t("common.checking"))
  private var localMcpActionBtn: NSButton!

  private let geminiDot = makeStatusDot()
  private let geminiStatusLabel = NSTextField(labelWithString: "")
  private var geminiActionBtn: NSButton!

  private var autoApproveSwitch: NSSwitch!
  private var modelGuardSwitch: NSSwitch!
  private var preventSleepSwitch: NSSwitch!
  private let preventSleepSubtitleLabel = NSTextField(labelWithString: L10n.t("general.prevent_sleep.idle"))
  private var takeoverOverlaySwitch: NSSwitch!
  private var languagePopup: NSPopUpButton!

  private let shellSkillDot = makeStatusDot()
  private let shellSkillStatusLabel = NSTextField(labelWithString: L10n.t("common.checking"))
  private var shellSkillMenuBtn: NSButton!
  private var shellSkillActionBtn: NSButton!

  private let cliStatusLabel = NSTextField(labelWithString: L10n.t("common.checking"))
  private var cliActionBtn: NSButton!
  private var checkUpdateBtn: NSButton!

  private var asyncStatus: PreferencesGeneralAsyncStatus?
  private var isWorking = false
  private var isCheckingUpdates = false
  private var statusGeneration: UInt64 = 0

  init(
    bridge: PreferencesPanelBridge,
    onBanner: @escaping (PanelBannerMessage) -> Void,
    onClearBanner: @escaping () -> Void,
    onServiceHealthChanged: @escaping (Bool, Bool) -> Void,
    onRepairService: @escaping () -> Void,
    isRepairingProvider: @escaping () -> Bool
  ) {
    self.bridge = bridge
    self.onBanner = onBanner
    self.onClearBanner = onClearBanner
    self.onServiceHealthChanged = onServiceHealthChanged
    self.onRepairService = onRepairService
    self.isRepairingProvider = isRepairingProvider
    super.init(frame: .zero)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    axActionBtn = NSButton(title: L10n.t("general.authorize"), target: self, action: #selector(onRequestAx))
    axActionBtn.bezelStyle = .rounded
    axActionBtn.controlSize = .small

    fdaActionBtn = NSButton(title: L10n.t("general.authorize"), target: self, action: #selector(onRequestFda))
    fdaActionBtn.bezelStyle = .rounded
    fdaActionBtn.controlSize = .small

    localMcpActionBtn = NSButton(title: L10n.t("general.service_repair"), target: self, action: #selector(onLocalMcpAction))
    localMcpActionBtn.bezelStyle = .rounded
    localMcpActionBtn.controlSize = .small
    localMcpActionBtn.isHidden = true

    geminiActionBtn = NSButton(title: L10n.t("ax.action.open_gemini"), target: self, action: #selector(onLaunchGemini))
    geminiActionBtn.bezelStyle = .rounded
    geminiActionBtn.controlSize = .small

    shellSkillMenuBtn = NSButton(title: L10n.t("general.skill_menu"), target: self, action: #selector(onShowShellSkillMenu(_:)))
    shellSkillMenuBtn.bezelStyle = .rounded
    shellSkillMenuBtn.controlSize = .small
    let skillIconCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
    shellSkillMenuBtn.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?
      .withSymbolConfiguration(skillIconCfg)
    shellSkillMenuBtn.imagePosition = .imageLeading
    shellSkillMenuBtn.toolTip = L10n.t("general.skill_menu_tooltip")

    shellSkillActionBtn = NSButton(title: L10n.t("general.skill_sync_btn"), target: self, action: #selector(onSyncShellSkill))
    shellSkillActionBtn.bezelStyle = .rounded
    shellSkillActionBtn.controlSize = .small

    let skillTitleLbl = NSTextField(labelWithString: L10n.t("general.skill_title"))
    skillTitleLbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    shellSkillStatusLabel.font = NSFont.systemFont(ofSize: 12)
    shellSkillStatusLabel.textColor = .secondaryLabelColor
    let skillRow = NSStackView(views: [shellSkillDot, skillTitleLbl, makeFlexSpacer(), shellSkillStatusLabel, shellSkillMenuBtn, shellSkillActionBtn])
    skillRow.orientation = .horizontal
    skillRow.alignment = .centerY
    skillRow.spacing = 6
    skillRow.translatesAutoresizingMaskIntoConstraints = false

    let permStack = NSStackView(views: [
      makeServiceRow(title: L10n.t("general.ax"), dot: axDot, status: axStatusLabel, button: axActionBtn),
      makeRowSeparator(),
      makeServiceRow(title: L10n.t("general.fda"), dot: fdaDot, status: fdaStatusLabel, button: fdaActionBtn),
      makeRowSeparator(),
      makeServiceRow(title: L10n.t("general.local_mcp"), dot: localMcpDot, status: localMcpStatusLabel, button: localMcpActionBtn),
      makeRowSeparator(),
      skillRow,
      makeRowSeparator(),
      makeServiceRow(title: L10n.t("general.gemini"), dot: geminiDot, status: geminiStatusLabel, button: geminiActionBtn),
    ])
    permStack.orientation = .vertical
    permStack.alignment = .leading
    permStack.spacing = 10
    for v in permStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: permStack.widthAnchor).isActive = true
    }
    let permCard = makeGlassCard(content: permStack)

    // Behavior card
    let approveTitle = NSTextField(labelWithString: L10n.t("general.auto_approve"))
    approveTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    autoApproveSwitch = NSSwitch()
    autoApproveSwitch.controlSize = .small
    autoApproveSwitch.target = self
    autoApproveSwitch.action = #selector(onToggleApprove)

    let approveRow = NSStackView(views: [approveTitle, makeFlexSpacer(), autoApproveSwitch])
    approveRow.orientation = .horizontal
    approveRow.alignment = .centerY

    let modelGuardTitle = NSTextField(labelWithString: L10n.t("general.model_guard"))
    modelGuardTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    let modelGuardSubtitle = NSTextField(labelWithString: L10n.t("general.model_guard.subtitle"))
    modelGuardSubtitle.font = NSFont.systemFont(ofSize: 11)
    modelGuardSubtitle.textColor = .secondaryLabelColor
    modelGuardSubtitle.lineBreakMode = .byTruncatingTail

    let modelGuardTextStack = NSStackView(views: [modelGuardTitle, modelGuardSubtitle])
    modelGuardTextStack.orientation = .vertical
    modelGuardTextStack.alignment = .leading
    modelGuardTextStack.spacing = 2

    modelGuardSwitch = NSSwitch()
    modelGuardSwitch.controlSize = .small
    modelGuardSwitch.target = self
    modelGuardSwitch.action = #selector(onToggleModelGuard)

    let modelGuardRow = NSStackView(views: [modelGuardTextStack, makeFlexSpacer(), modelGuardSwitch])
    modelGuardRow.orientation = .horizontal
    modelGuardRow.alignment = .centerY

    let preventSleepTitle = NSTextField(labelWithString: L10n.t("general.prevent_sleep"))
    preventSleepTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    preventSleepSubtitleLabel.font = NSFont.systemFont(ofSize: 11)
    preventSleepSubtitleLabel.textColor = .secondaryLabelColor
    preventSleepSubtitleLabel.lineBreakMode = .byTruncatingTail

    let preventSleepTextStack = NSStackView(views: [preventSleepTitle, preventSleepSubtitleLabel])
    preventSleepTextStack.orientation = .vertical
    preventSleepTextStack.alignment = .leading
    preventSleepTextStack.spacing = 2

    preventSleepSwitch = NSSwitch()
    preventSleepSwitch.controlSize = .small
    preventSleepSwitch.target = self
    preventSleepSwitch.action = #selector(onTogglePreventSleep)

    let preventSleepRow = NSStackView(views: [preventSleepTextStack, makeFlexSpacer(), preventSleepSwitch])
    preventSleepRow.orientation = .horizontal
    preventSleepRow.alignment = .centerY

    let takeoverOverlayTitle = NSTextField(labelWithString: L10n.t("general.takeover_overlay"))
    takeoverOverlayTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    let takeoverOverlaySubtitle = NSTextField(labelWithString: L10n.t("general.takeover_overlay.subtitle"))
    takeoverOverlaySubtitle.font = NSFont.systemFont(ofSize: 11)
    takeoverOverlaySubtitle.textColor = .secondaryLabelColor
    takeoverOverlaySubtitle.lineBreakMode = .byTruncatingTail

    let takeoverOverlayTextStack = NSStackView(views: [takeoverOverlayTitle, takeoverOverlaySubtitle])
    takeoverOverlayTextStack.orientation = .vertical
    takeoverOverlayTextStack.alignment = .leading
    takeoverOverlayTextStack.spacing = 2

    takeoverOverlaySwitch = NSSwitch()
    takeoverOverlaySwitch.controlSize = .small
    takeoverOverlaySwitch.target = self
    takeoverOverlaySwitch.action = #selector(onToggleTakeoverOverlay)

    let takeoverOverlayRow = NSStackView(views: [takeoverOverlayTextStack, makeFlexSpacer(), takeoverOverlaySwitch])
    takeoverOverlayRow.orientation = .horizontal
    takeoverOverlayRow.alignment = .centerY

    let languageTitle = NSTextField(labelWithString: L10n.t("lang.label"))
    languageTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    languagePopup.controlSize = .small
    for lang in AppLanguage.allCases {
      languagePopup.addItem(withTitle: lang.displayName)
      languagePopup.lastItem?.representedObject = lang.rawValue
    }
    languagePopup.target = self
    languagePopup.action = #selector(onLanguageChanged)

    let languageRow = NSStackView(views: [languageTitle, makeFlexSpacer(), languagePopup])
    languageRow.orientation = .horizontal
    languageRow.alignment = .centerY

    let behaviorStack = NSStackView(views: [
      approveRow,
      makeRowSeparator(),
      modelGuardRow,
      makeRowSeparator(),
      preventSleepRow,
      makeRowSeparator(),
      takeoverOverlayRow,
      makeRowSeparator(),
      languageRow,
    ])
    behaviorStack.orientation = .vertical
    behaviorStack.alignment = .leading
    behaviorStack.spacing = 10
    for v in behaviorStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: behaviorStack.widthAnchor).isActive = true
    }
    let behaviorCard = makeGlassCard(content: behaviorStack)

    // CLI card
    let cliTitle = NSTextField(labelWithString: L10n.t("general.cli_title"))
    cliTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    cliStatusLabel.font = NSFont.systemFont(ofSize: 11)
    cliStatusLabel.textColor = .secondaryLabelColor
    cliStatusLabel.lineBreakMode = .byTruncatingMiddle

    let cliTextStack = NSStackView(views: [cliTitle, cliStatusLabel])
    cliTextStack.orientation = .vertical
    cliTextStack.alignment = .leading
    cliTextStack.spacing = 2

    cliActionBtn = NSButton(title: L10n.t("common.install"), target: self, action: #selector(onToggleCli))
    cliActionBtn.bezelStyle = .rounded
    cliActionBtn.controlSize = .small

    let cliRow = NSStackView(views: [cliTextStack, makeFlexSpacer(), cliActionBtn])
    cliRow.orientation = .horizontal
    cliRow.alignment = .centerY

    let cliCard = makeGlassCard(content: cliRow)

    // Footer
    let versionLbl = NSTextField(labelWithString: "v\(bridge?.appVersionString ?? "dev")")
    versionLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    versionLbl.textColor = .secondaryLabelColor

    checkUpdateBtn = NSButton(title: L10n.t("update.btn_check"), target: self, action: #selector(onCheckForUpdates))
    checkUpdateBtn.bezelStyle = .rounded
    checkUpdateBtn.controlSize = .small

    let logBtn = NSButton(title: L10n.t("general.logs"), target: self, action: #selector(onOpenLogMenu(_:)))
    logBtn.bezelStyle = .rounded
    logBtn.controlSize = .small

    let quitBtn = NSButton(title: L10n.t("general.stop_assistant"), target: self, action: #selector(onStopAssistant))
    quitBtn.bezelStyle = .rounded
    quitBtn.controlSize = .small

    let footerRow = NSStackView(views: [versionLbl, checkUpdateBtn, makeFlexSpacer(), logBtn, quitBtn])
    footerRow.orientation = .horizontal
    footerRow.alignment = .centerY
    footerRow.spacing = 8
    footerRow.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)

    let vSpacer = NSView()
    vSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
    vSpacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    for fixed in [permCard, behaviorCard, cliCard, footerRow] {
      fixed.setContentHuggingPriority(.required, for: .vertical)
    }

    let mainStack = NSStackView(views: [permCard, behaviorCard, cliCard, vSpacer, footerRow])
    mainStack.orientation = .vertical
    mainStack.distribution = .fill
    mainStack.alignment = .leading
    mainStack.spacing = 12
    mainStack.translatesAutoresizingMaskIntoConstraints = false

    addSubview(mainStack)
    NSLayoutConstraint.activate([
      mainStack.topAnchor.constraint(equalTo: topAnchor),
      mainStack.leadingAnchor.constraint(equalTo: leadingAnchor),
      mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
      mainStack.bottomAnchor.constraint(equalTo: bottomAnchor),

      permCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      behaviorCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      cliCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      footerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
    ])
  }

  private func makeServiceRow(
    title: String,
    dot: NSView,
    status: NSTextField,
    button: NSButton
  ) -> NSStackView {
    let titleLbl = NSTextField(labelWithString: title)
    titleLbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    status.font = NSFont.systemFont(ofSize: 12)
    status.textColor = .secondaryLabelColor

    let row = NSStackView(views: [dot, titleLbl, makeFlexSpacer(), status, button])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
  }

  func reloadUI(refreshAsync: Bool = false) {
    guard let bridge = bridge else { return }

    let axOk = bridge.axTrusted
    axDot.layer?.backgroundColor = (axOk ? NSColor.systemGreen : NSColor.systemOrange).cgColor
    axStatusLabel.stringValue = axOk ? L10n.t("general.authorized") : L10n.t("general.not_authorized")
    axActionBtn.isHidden = axOk

    let gState = bridge.geminiAppState
    geminiDot.layer?.backgroundColor = (gState.isReady ? NSColor.systemGreen : NSColor.systemOrange).cgColor
    geminiStatusLabel.stringValue = gState.statusLabel
    if let actionTitle = gState.actionTitle {
      geminiActionBtn.title = actionTitle
      geminiActionBtn.isHidden = false
    } else {
      geminiActionBtn.isHidden = true
    }

    autoApproveSwitch.isEnabled = axOk
    autoApproveSwitch.state = (axOk && bridge.autoApproveEnabled) ? .on : .off

    modelGuardSwitch.isEnabled = axOk
    modelGuardSwitch.state = (axOk && bridge.modelGuardEnabled) ? .on : .off

    let sleepOn = bridge.preventSleepEnabled
    preventSleepSwitch.isEnabled = true
    preventSleepSwitch.state = sleepOn ? .on : .off
    if !sleepOn {
      preventSleepSubtitleLabel.stringValue = L10n.t("general.prevent_sleep.off")
    } else if bridge.isSleepAssertionActive {
      preventSleepSubtitleLabel.stringValue = L10n.t("general.prevent_sleep.active")
    } else {
      preventSleepSubtitleLabel.stringValue = L10n.t("general.prevent_sleep.idle")
    }

    takeoverOverlaySwitch.isEnabled = true
    takeoverOverlaySwitch.state = bridge.takeoverOverlayEnabled ? .on : .off

    let currentLangRaw = AppLanguage.current.rawValue
    if let idx = AppLanguage.allCases.firstIndex(where: { $0.rawValue == currentLangRaw }) {
      languagePopup.selectItem(at: idx)
    }

    let repairBusy = isRepairingProvider()
    let skillSyncBusy = isWorking || bridge.isSyncingShellSkill
    let busyAction = repairBusy || skillSyncBusy || bridge.isRestartingGemini

    if bridge.mcpNeedsGeminiRestart {
      localMcpDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      localMcpStatusLabel.stringValue = L10n.t("general.mcp_restart_needed")
      localMcpActionBtn.title = L10n.t("general.restart_gemini")
      localMcpActionBtn.isHidden = false
      localMcpActionBtn.isEnabled = !busyAction
    } else if let st = asyncStatus {
      if st.connectorReady {
        localMcpDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        localMcpStatusLabel.stringValue = L10n.t("general.mcp_connected")
        localMcpActionBtn.isHidden = true
      } else if !st.geminiStoreExists {
        localMcpDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        localMcpStatusLabel.stringValue = L10n.t("general.mcp_store_missing")
        localMcpActionBtn.title = L10n.t("ax.action.open_gemini")
        localMcpActionBtn.isHidden = false
        localMcpActionBtn.isEnabled = !busyAction
      } else {
        localMcpDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        localMcpStatusLabel.stringValue = L10n.t("general.mcp_not_connected")
        localMcpActionBtn.title = L10n.t("general.service_repair")
        localMcpActionBtn.isHidden = false
        localMcpActionBtn.isEnabled = !busyAction
      }
    } else {
      localMcpDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
      localMcpStatusLabel.stringValue = L10n.t("common.checking")
      localMcpActionBtn.isHidden = true
    }

    if let st = asyncStatus {
      if let fda = st.fullDiskAccess {
        fdaDot.layer?.backgroundColor = (fda ? NSColor.systemGreen : NSColor.systemOrange).cgColor
        fdaStatusLabel.stringValue = fda ? L10n.t("general.authorized") : L10n.t("general.not_authorized")
        fdaActionBtn.isHidden = fda
      } else {
        fdaDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
        fdaStatusLabel.stringValue = L10n.t("general.not_checked")
        fdaActionBtn.isHidden = false
      }

      if st.cliInstalled {
        let shortPath = st.cliPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        cliStatusLabel.stringValue = L10n.f("general.cli_installed", shortPath)
        cliActionBtn.title = L10n.t("common.remove")
      } else {
        cliStatusLabel.stringValue = L10n.t("general.cli_not_installed")
        cliActionBtn.title = L10n.t("common.install")
      }
      cliActionBtn.isEnabled = !skillSyncBusy && !repairBusy

      if bridge.isSyncingShellSkill {
        shellSkillDot.layer?.backgroundColor = NSColor.systemBlue.cgColor
        shellSkillStatusLabel.stringValue = L10n.t("general.skill_installing")
        shellSkillActionBtn.title = st.shellSkillInstalled ? L10n.t("general.skill_update_btn") : L10n.t("general.skill_sync_btn")
      } else if st.shellSkillInstalled && st.shellSkillUpToDate {
        shellSkillDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        shellSkillStatusLabel.stringValue = L10n.t("general.skill_synced")
        shellSkillActionBtn.title = L10n.t("general.skill_resync_btn")
      } else if st.shellSkillInstalled {
        shellSkillDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        shellSkillStatusLabel.stringValue = L10n.t("general.skill_update_needed")
        shellSkillActionBtn.title = L10n.t("general.skill_update_btn")
      } else {
        shellSkillDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        shellSkillStatusLabel.stringValue = L10n.t("general.skill_not_installed")
        shellSkillActionBtn.title = L10n.t("general.skill_sync_btn")
      }
      shellSkillActionBtn.isEnabled = !skillSyncBusy && !repairBusy
      shellSkillMenuBtn.isEnabled = !skillSyncBusy && !repairBusy
    } else {
      fdaDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
      shellSkillDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
      cliActionBtn.isEnabled = false
      shellSkillActionBtn.isEnabled = false
    }

    checkUpdateBtn.isEnabled = !isCheckingUpdates
    checkUpdateBtn.title = isCheckingUpdates ? L10n.t("update.checking") : L10n.t("update.btn_check")

    if refreshAsync {
      statusGeneration &+= 1
      let gen = statusGeneration
      bridge.fetchGeneralAsyncStatus { [weak self] st in
        guard let self = self, self.statusGeneration == gen else { return }
        self.asyncStatus = st
        let mcpHealthy = !st.geminiStoreExists || st.connectorReady
        self.onServiceHealthChanged(st.helperRunning, mcpHealthy)
        self.reloadUI(refreshAsync: false)
      }
    }
  }

  @objc private func onRequestAx() {
    bridge?.requestAccessibilityPermissionFromPanel()
  }

  @objc private func onRequestFda() {
    bridge?.requestFullDiskAccessPermissionFromPanel()
  }

  @objc private func onLocalMcpAction() {
    guard let bridge = bridge else { return }
    if bridge.mcpNeedsGeminiRestart {
      bridge.restartGeminiFromPanel()
      return
    }
    if let st = asyncStatus, !st.geminiStoreExists {
      bridge.launchGeminiFromPanel()
      return
    }
    onRepairService()
  }

  @objc private func onLaunchGemini() {
    bridge?.launchGeminiFromPanel()
  }

  @objc private func onToggleApprove() {
    bridge?.setAutoApproveFromPanel(autoApproveSwitch.state == .on)
    reloadUI(refreshAsync: false)
  }

  @objc private func onToggleModelGuard() {
    bridge?.setModelGuardFromPanel(modelGuardSwitch.state == .on)
    reloadUI(refreshAsync: false)
  }

  @objc private func onTogglePreventSleep() {
    bridge?.setPreventSleepFromPanel(preventSleepSwitch.state == .on)
    reloadUI(refreshAsync: false)
  }

  @objc private func onToggleTakeoverOverlay() {
    bridge?.setTakeoverOverlayFromPanel(takeoverOverlaySwitch.state == .on)
    reloadUI(refreshAsync: false)
  }

  @objc private func onLanguageChanged() {
    guard let raw = languagePopup.selectedItem?.representedObject as? String,
          let lang = AppLanguage(rawValue: raw) else { return }
    AppLanguage.setCurrent(lang)
  }

  @objc private func onToggleCli() {
    guard !isWorking else { return }
    let shouldInstall = !(asyncStatus?.cliInstalled ?? false)
    isWorking = true
    onBanner(PanelBannerMessage(level: .info, text: shouldInstall ? L10n.t("general.installing_cli") : L10n.t("general.removing_cli")))
    reloadUI(refreshAsync: false)
    bridge?.setCliInstalledFromPanel(shouldInstall) { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: shouldInstall ? L10n.t("general.cli_installed_ok") : L10n.t("general.cli_removed_ok"), autoDismissSeconds: 3.5))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.reloadUI(refreshAsync: true)
    }
  }

  @objc private func onSyncShellSkill() {
    guard !isWorking, let bridge = bridge else { return }
    guard bridge.axTrusted else {
      onBanner(PanelBannerMessage(level: .warning, text: L10n.t("skill.err.need_ax"), action: .requestAccessibility))
      return
    }
    let gState = bridge.geminiAppState
    if !gState.isReady {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: gState.blockingMessage ?? L10n.t("ax.block.not_running"),
        action: gState.actionTitle != nil ? .openGemini : nil
      ))
      return
    }
    isWorking = true
    onBanner(PanelBannerMessage(level: .info, text: L10n.t("general.skill_installing")))
    reloadUI(refreshAsync: false)
    bridge.syncShellSkillToGeminiFromPanel { [weak self] ok, msg in
      guard let self = self else { return }
      self.isWorking = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: msg.isEmpty ? L10n.t("general.skill_installed_ok") : msg, autoDismissSeconds: 4.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.reloadUI(refreshAsync: true)
    }
  }

  @objc private func onShowShellSkillMenu(_ sender: NSButton) {
    let menu = NSMenu()
    let copyItem = NSMenuItem(title: L10n.t("general.skill_copy"), action: #selector(onCopyShellSkill), keyEquivalent: "")
    copyItem.target = self
    menu.addItem(copyItem)

    let openItem = NSMenuItem(title: L10n.t("general.skill_open"), action: #selector(onOpenShellSkill), keyEquivalent: "")
    openItem.target = self
    menu.addItem(openItem)

    let revealItem = NSMenuItem(title: L10n.t("general.skill_reveal"), action: #selector(onRevealShellSkill), keyEquivalent: "")
    revealItem.target = self
    menu.addItem(revealItem)

    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
  }

  @objc private func onCopyShellSkill() {
    guard let url = bridge?.resolveShellSkillFileURL(),
          let text = try? String(contentsOf: url, encoding: .utf8),
          !text.isEmpty else {
      onBanner(PanelBannerMessage(level: .error, text: L10n.t("general.skill_missing")))
      return
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    onBanner(PanelBannerMessage(level: .success, text: L10n.t("general.skill_copied"), autoDismissSeconds: 4.0))
  }

  @objc private func onOpenShellSkill() {
    guard let url = bridge?.resolveShellSkillFileURL() else {
      onBanner(PanelBannerMessage(level: .error, text: L10n.t("general.skill_missing")))
      return
    }
    NSWorkspace.shared.open(url)
  }

  @objc private func onRevealShellSkill() {
    guard let url = bridge?.resolveShellSkillFileURL() else {
      onBanner(PanelBannerMessage(level: .error, text: L10n.t("general.skill_missing")))
      return
    }
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }

  @objc private func onOpenLogMenu(_ sender: NSButton) {
    let menu = NSMenu(title: L10n.t("general.logs"))
    let items: [(String, Selector)] = [
      (L10n.t("general.log.audit"), #selector(onOpenAuditLog)),
      (L10n.t("general.log.approver"), #selector(onOpenApproverLog)),
      (L10n.t("general.log.helper"), #selector(onOpenHelperLog)),
      (L10n.t("general.log.remote"), #selector(onOpenRemoteLog)),
    ]
    for (title, sel) in items {
      let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    menu.addItem(.separator())
    let dirItem = NSMenuItem(title: L10n.t("general.log.open_dir"), action: #selector(onOpenLogsDir), keyEquivalent: "")
    dirItem.target = self
    menu.addItem(dirItem)
    let tasksItem = NSMenuItem(title: L10n.t("general.log.open_tasks_dir"), action: #selector(onOpenSubagentTasksDir), keyEquivalent: "")
    tasksItem.target = self
    menu.addItem(tasksItem)
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
  }

  @objc private func onOpenAuditLog() {
    bridge?.openAuditLogFromPanel()
  }

  @objc private func onOpenApproverLog() {
    bridge?.openApproverLogFromPanel()
  }

  @objc private func onOpenHelperLog() {
    bridge?.openHelperLogFromPanel()
  }

  @objc private func onOpenRemoteLog() {
    bridge?.openRemoteLogFromPanel()
  }

  @objc private func onOpenLogsDir() {
    bridge?.openLogsDirectoryFromPanel()
  }

  @objc private func onOpenSubagentTasksDir() {
    bridge?.openSubagentTasksDirectoryFromPanel()
  }

  @objc private func onCheckForUpdates() {
    guard !isCheckingUpdates else { return }
    isCheckingUpdates = true
    onBanner(PanelBannerMessage(level: .info, text: L10n.t("update.checking")))
    reloadUI(refreshAsync: false)
    bridge?.checkForUpdatesFromPanel { [weak self] result in
      guard let self = self else { return }
      self.isCheckingUpdates = false
      switch result {
      case .updateAvailable:
        self.onClearBanner()
      case .upToDate(let v):
        self.onBanner(PanelBannerMessage(level: .success, text: L10n.f("update.up_to_date", v), autoDismissSeconds: 3.5))
      case .failed(let err):
        self.onBanner(PanelBannerMessage(level: .error, text: L10n.f("update.check_failed", err), autoDismissSeconds: 5.0))
      }
      self.reloadUI(refreshAsync: false)
    }
  }

  @objc private func onStopAssistant() {
    bridge?.stopAssistantFromPanel()
  }
}

// MARK: - Tab 3: Remote MCP

private final class RemoteMcpTabView: NSView {
  private weak var bridge: PreferencesPanelBridge?
  private let onBanner: (PanelBannerMessage) -> Void

  private var cfMissingCard: NSView!
  private var cfInstallBtn: NSButton!
  private var cfCopyCmdBtn: NSButton!
  private var cfDownloadBtn: NSButton!
  private var isInstallingCf = false

  private let statusDot = makeStatusDot()
  private let statusTitleLabel = NSTextField(labelWithString: L10n.t("remote.status.off"))
  private var toggleBtn: NSButton!

  private let urlContainer = NSStackView()
  private let urlField = NSTextField(string: "")
  private var copyBtn: NSButton!
  private var rotateBtn: NSButton!
  private var syncBtn: NSButton!

  private var modeSegment: NSSegmentedControl!

  private let fixedFormStack = NSStackView()
  private let domainField = NSTextField(string: "")
  private let tokenField = NSSecureTextField(string: "")
  private let portField = NSTextField(string: "18765")
  private let fixedHintLabel = NSTextField(wrappingLabelWithString: "")
  private var saveBtn: NSButton!

  private var loadedConfigOnce = false

  init(bridge: PreferencesPanelBridge, onBanner: @escaping (PanelBannerMessage) -> Void) {
    self.bridge = bridge
    self.onBanner = onBanner
    super.init(frame: .zero)
    buildUI()
    loadSavedRemoteConfig()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    // Optional cloudflared missing banner (hidden completely when cloudflared is installed)
    let cfDot = makeStatusDot()
    cfDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
    let cfLabel = NSTextField(labelWithString: L10n.t("remote.cf_required"))
    cfLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)

    cfInstallBtn = NSButton(title: L10n.t("remote.cf_install"), target: self, action: #selector(onInstallCloudflared))
    cfInstallBtn.bezelStyle = .rounded
    cfInstallBtn.controlSize = .small

    cfCopyCmdBtn = NSButton(title: L10n.t("remote.cf_copy_cmd"), target: self, action: #selector(onCopyCfInstallCmd))
    cfCopyCmdBtn.bezelStyle = .rounded
    cfCopyCmdBtn.controlSize = .small

    cfDownloadBtn = NSButton(title: L10n.t("remote.cf_download"), target: self, action: #selector(onOpenCfDownload))
    cfDownloadBtn.bezelStyle = .rounded
    cfDownloadBtn.controlSize = .small

    let cfRow = NSStackView(views: [cfDot, cfLabel, makeFlexSpacer(), cfInstallBtn, cfCopyCmdBtn, cfDownloadBtn])
    cfRow.orientation = .horizontal
    cfRow.alignment = .centerY
    cfRow.spacing = 6
    cfMissingCard = makeGlassCard(
      content: cfRow,
      padding: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
    )
    cfMissingCard.isHidden = true

    statusTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    toggleBtn = NSButton(title: L10n.t("remote.enable"), target: self, action: #selector(onToggleRemote))
    toggleBtn.bezelStyle = .rounded
    toggleBtn.controlSize = .small

    let statusTopRow = NSStackView(views: [statusDot, statusTitleLabel, makeFlexSpacer(), toggleBtn])
    statusTopRow.orientation = .horizontal
    statusTopRow.alignment = .centerY
    statusTopRow.spacing = 8

    urlField.isEditable = false
    urlField.isSelectable = true
    urlField.usesSingleLineMode = true
    urlField.cell?.isScrollable = true
    urlField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    urlField.lineBreakMode = .byTruncatingMiddle
    urlField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    urlField.setContentHuggingPriority(.defaultLow, for: .horizontal)
    urlField.translatesAutoresizingMaskIntoConstraints = false

    copyBtn = NSButton(title: L10n.t("remote.copy_url"), target: self, action: #selector(onCopyUrl))
    copyBtn.bezelStyle = .rounded
    copyBtn.controlSize = .small

    rotateBtn = NSButton(title: L10n.t("remote.rotate_url"), target: self, action: #selector(onRotateUrl))
    rotateBtn.bezelStyle = .rounded
    rotateBtn.controlSize = .small

    syncBtn = NSButton(title: L10n.t("remote.sync_gemini"), target: self, action: #selector(onSyncGemini))
    syncBtn.bezelStyle = .rounded
    syncBtn.controlSize = .small

    let actionRow = NSStackView(views: [copyBtn, rotateBtn, syncBtn, makeFlexSpacer()])
    actionRow.orientation = .horizontal
    actionRow.alignment = .centerY
    actionRow.spacing = 6

    urlContainer.orientation = .vertical
    urlContainer.alignment = .leading
    urlContainer.spacing = 8
    urlContainer.addArrangedSubview(urlField)
    urlContainer.addArrangedSubview(actionRow)
    urlField.widthAnchor.constraint(equalTo: urlContainer.widthAnchor).isActive = true
    actionRow.widthAnchor.constraint(equalTo: urlContainer.widthAnchor).isActive = true

    let statusStack = NSStackView(views: [statusTopRow, urlContainer])
    statusStack.orientation = .vertical
    statusStack.alignment = .leading
    statusStack.spacing = 10
    statusTopRow.widthAnchor.constraint(equalTo: statusStack.widthAnchor).isActive = true
    urlContainer.widthAnchor.constraint(equalTo: statusStack.widthAnchor).isActive = true
    let statusCard = makeGlassCard(content: statusStack)

    // Mode & Config card
    let modeLabel = NSTextField(labelWithString: L10n.t("remote.tunnel_mode"))
    modeLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    modeSegment = NSSegmentedControl(
      labels: [L10n.t("remote.mode.quick"), L10n.t("remote.mode.fixed")],
      trackingMode: .selectOne,
      target: self,
      action: #selector(onModeChanged)
    )
    modeSegment.controlSize = .small
    modeSegment.selectedSegment = 0

    let modeRow = NSStackView(views: [modeLabel, makeFlexSpacer(), modeSegment])
    modeRow.orientation = .horizontal
    modeRow.alignment = .centerY

    domainField.placeholderString = "https://mcp.example.com"
    tokenField.placeholderString = L10n.t("remote.placeholder.token")
    portField.placeholderString = "18765"
    portField.target = self
    portField.action = #selector(onPortChanged)

    fixedHintLabel.font = NSFont.systemFont(ofSize: 11)
    fixedHintLabel.textColor = .secondaryLabelColor
    fixedHintLabel.maximumNumberOfLines = 2
    fixedHintLabel.lineBreakMode = .byWordWrapping
    fixedHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    saveBtn = NSButton(title: L10n.t("remote.save_config"), target: self, action: #selector(onSaveConfig))
    saveBtn.bezelStyle = .rounded
    saveBtn.controlSize = .small

    let saveRow = NSStackView(views: [makeFlexSpacer(), saveBtn])
    saveRow.orientation = .horizontal
    saveRow.alignment = .centerY

    fixedFormStack.orientation = .vertical
    fixedFormStack.alignment = .leading
    fixedFormStack.spacing = 8
    fixedFormStack.addArrangedSubview(makeRowSeparator())
    fixedFormStack.addArrangedSubview(makeFormRow(L10n.t("remote.field.domain"), field: domainField))
    fixedFormStack.addArrangedSubview(makeFormRow(L10n.t("remote.field.token"), field: tokenField))
    fixedFormStack.addArrangedSubview(makeFormRow(L10n.t("remote.field.port"), field: portField))
    fixedFormStack.addArrangedSubview(fixedHintLabel)
    fixedFormStack.addArrangedSubview(saveRow)
    for v in fixedFormStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: fixedFormStack.widthAnchor).isActive = true
    }

    let cfgStack = NSStackView(views: [modeRow, fixedFormStack])
    cfgStack.orientation = .vertical
    cfgStack.alignment = .leading
    cfgStack.spacing = 10
    for v in cfgStack.arrangedSubviews {
      v.widthAnchor.constraint(equalTo: cfgStack.widthAnchor).isActive = true
    }
    let cfgCard = makeGlassCard(content: cfgStack)

    let vSpacer = NSView()
    vSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
    vSpacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    for fixed in [cfMissingCard!, statusCard, cfgCard] {
      fixed.setContentHuggingPriority(.required, for: .vertical)
    }

    let mainStack = NSStackView(views: [cfMissingCard, statusCard, cfgCard, vSpacer])
    mainStack.orientation = .vertical
    mainStack.distribution = .fill
    mainStack.alignment = .leading
    mainStack.spacing = 12
    mainStack.translatesAutoresizingMaskIntoConstraints = false

    addSubview(mainStack)
    NSLayoutConstraint.activate([
      mainStack.topAnchor.constraint(equalTo: topAnchor),
      mainStack.leadingAnchor.constraint(equalTo: leadingAnchor),
      mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
      mainStack.bottomAnchor.constraint(equalTo: bottomAnchor),

      cfMissingCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      statusCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
      cfgCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
    ])
  }

  private func makeFormRow(_ title: String, field: NSControl) -> NSStackView {
    let lbl = NSTextField(labelWithString: title)
    lbl.font = NSFont.systemFont(ofSize: 12)
    lbl.textColor = .secondaryLabelColor
    lbl.alignment = .right
    lbl.translatesAutoresizingMaskIntoConstraints = false
    lbl.widthAnchor.constraint(equalToConstant: 86).isActive = true

    field.controlSize = .small
    field.translatesAutoresizingMaskIntoConstraints = false

    let row = NSStackView(views: [lbl, field])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    return row
  }

  private var remoteConfigURL: URL? {
    guard let dir = bridge?.dataDirPath else { return nil }
    return URL(fileURLWithPath: dir).appendingPathComponent("remote-config.json")
  }

  private func loadSavedRemoteConfig() {
    guard !loadedConfigOnce, let url = remoteConfigURL else { return }
    loadedConfigOnce = true
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      updateFixedFormVisibility()
      return
    }
    let savedUrl = (obj["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let savedToken = (obj["token"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let savedPort = obj["port"] as? Int

    domainField.stringValue = savedUrl
    tokenField.stringValue = savedToken
    if let p = savedPort, p > 0 {
      portField.stringValue = String(p)
    }
    modeSegment.selectedSegment = (!savedUrl.isEmpty && !savedToken.isEmpty) ? 1 : 0
    updateFixedFormVisibility()
  }

  /// Extract raw Cloudflare tunnel token if the user pasted a full command such as
  /// `cloudflared tunnel run --token eyJ...` or `sudo cloudflared service install eyJ...`.
  private static func normalizeTunnelToken(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    func stripQuotes(_ s: String) -> String {
      var v = s.trimmingCharacters(in: .whitespacesAndNewlines)
      if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
        if v.count >= 2 {
          v = String(v.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
      }
      return v
    }
    let parts = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
    if parts.count == 1 {
      let one = parts[0]
      if one.lowercased().hasPrefix("--token=") {
        return stripQuotes(String(one.dropFirst("--token=".count)))
      }
      return stripQuotes(one)
    }
    for (idx, part) in parts.enumerated() {
      let lower = part.lowercased()
      if lower == "--token" || lower == "-t" {
        if idx + 1 < parts.count {
          return stripQuotes(parts[idx + 1])
        }
      } else if lower.hasPrefix("--token=") {
        return stripQuotes(String(part.dropFirst("--token=".count)))
      }
    }
    if parts.contains(where: { $0.lowercased().contains("cloudflared") }), let last = parts.last {
      return stripQuotes(last)
    }
    return stripQuotes(trimmed)
  }

  /// Auto-prepend `https://` and strip trailing slashes if the user typed a bare hostname.
  private static func normalizeFixedDomain(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    if !trimmed.contains("://") {
      trimmed = "https://" + trimmed
    }
    return trimmed
  }

  private static func isValidFixedDomain(_ normalized: String) -> Bool {
    guard normalized.lowercased().hasPrefix("https://"),
          !normalized.contains(where: { $0.isWhitespace }),
          let comps = URLComponents(string: normalized),
          let host = comps.host,
          !host.isEmpty,
          host.contains(".") else {
      return false
    }
    return true
  }

  @discardableResult
  private func saveRemoteConfigToDisk() -> Bool {
    guard let url = remoteConfigURL else { return false }
    let domain = Self.normalizeFixedDomain(domainField.stringValue)
    if domain != domainField.stringValue {
      domainField.stringValue = domain
    }
    let token = Self.normalizeTunnelToken(tokenField.stringValue)
    if token != tokenField.stringValue {
      tokenField.stringValue = token
    }
    let rawPort = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let isFixed = modeSegment.selectedSegment == 1

    var portVal = 18765
    if !rawPort.isEmpty {
      guard let parsedPort = Int(rawPort), (1...65535).contains(parsedPort) else {
        onBanner(PanelBannerMessage(level: .error, text: L10n.t("remote.err.port_range")))
        return false
      }
      portVal = parsedPort
    }

    if isFixed {
      guard Self.isValidFixedDomain(domain) else {
        onBanner(PanelBannerMessage(level: .error, text: L10n.t("remote.err.domain_https")))
        return false
      }
      guard !token.isEmpty else {
        onBanner(PanelBannerMessage(level: .error, text: L10n.t("remote.err.fixed_token")))
        return false
      }
    }

    var obj: [String: Any] = [:]
    if let data = try? Data(contentsOf: url),
       let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      obj = existing
    }
    obj["mode"] = isFixed ? "fixed" : "quick"
    obj["url"] = domain
    obj["token"] = token
    obj["tunnel"] = ""
    obj["port"] = portVal

    do {
      let dir = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let out = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
      // Create temp file with 0600 permissions BEFORE writing any secret/token, then rename atomically.
      let tmpURL = dir.appendingPathComponent(".remote-config.\(getpid()).\(UUID().uuidString).tmp")
      let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      var writeOk = false
      defer {
        Darwin.close(fd)
        if !writeOk {
          try? FileManager.default.removeItem(at: tmpURL)
        }
      }
      try out.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var written = 0
        while written < out.count {
          let n = Darwin.write(fd, base.advanced(by: written), out.count - written)
          if n <= 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          }
          written += n
        }
      }
      guard Darwin.rename(tmpURL.path, url.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      writeOk = true
      return true
    } catch {
      onBanner(PanelBannerMessage(level: .error, text: L10n.f("remote.err.save_failed", error.localizedDescription)))
      return false
    }
  }

  private func updateFixedHint() {
    let rawPort = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let p = Int(rawPort).flatMap { (1...65535).contains($0) ? $0 : nil } ?? 18765
    fixedHintLabel.stringValue = L10n.f("remote.fixed_hint", String(p))
  }

  private func updateFixedFormVisibility() {
    fixedFormStack.isHidden = (modeSegment.selectedSegment != 1)
    updateFixedHint()
  }

  func reloadUI() {
    guard let bridge = bridge else { return }
    loadSavedRemoteConfig()
    updateFixedFormVisibility()

    let hasCf = bridge.isCloudflaredInstalled()
    let hasBrew = bridge.isHomebrewInstalled()
    cfMissingCard.isHidden = hasCf
    if !hasCf {
      cfInstallBtn.isHidden = !hasBrew
      cfInstallBtn.isEnabled = !isInstallingCf
      cfInstallBtn.title = isInstallingCf ? L10n.t("remote.cf_installing") : L10n.t("remote.cf_install")
      cfCopyCmdBtn.isHidden = hasBrew
      cfDownloadBtn.isHidden = hasBrew
    }

    let snap = bridge.remoteSnapshot()
    if snap.busy {
      statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      statusTitleLabel.stringValue = snap.busyLabel.isEmpty ? L10n.t("common.processing") : snap.busyLabel
      toggleBtn.title = L10n.t("common.processing")
      toggleBtn.isEnabled = false
      copyBtn.isEnabled = false
      rotateBtn.isEnabled = false
      syncBtn.isEnabled = false
    } else if snap.isRunning, let mcpUrl = snap.mcpUrl {
      let modeText = snap.mode == "fixed" ? L10n.t("remote.mode.fixed") : (snap.mode == "no-tunnel" ? L10n.t("remote.mode.local_http") : L10n.t("remote.mode.quick"))
      statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
      statusTitleLabel.stringValue = L10n.f("remote.status.running", modeText)
      toggleBtn.title = L10n.t("common.stop")
      toggleBtn.isEnabled = true
      urlContainer.isHidden = false
      urlField.stringValue = mcpUrl
      copyBtn.isEnabled = true
      rotateBtn.isEnabled = true
      syncBtn.isEnabled = mcpUrl.lowercased().hasPrefix("https://")
    } else {
      statusDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
      statusTitleLabel.stringValue = L10n.t("remote.status.off")
      toggleBtn.title = L10n.t("remote.enable")
      toggleBtn.isEnabled = hasCf && !isInstallingCf
      urlContainer.isHidden = true
      urlField.stringValue = ""
      copyBtn.isEnabled = false
      rotateBtn.isEnabled = false
      syncBtn.isEnabled = false
    }

  }

  @objc private func onModeChanged() {
    updateFixedFormVisibility()
    reloadUI()
  }

  @objc private func onPortChanged() {
    updateFixedHint()
  }

  @objc private func onSaveConfig() {
    guard saveRemoteConfigToDisk() else {
      reloadUI()
      return
    }
    if let bridge = bridge, bridge.remoteSnapshot().isRunning {
      onBanner(PanelBannerMessage(level: .info, text: L10n.t("remote.saved_restarting"), autoDismissSeconds: 4.0))
      bridge.restartRemoteFromPanel(fixed: modeSegment.selectedSegment == 1)
    } else {
      onBanner(PanelBannerMessage(level: .success, text: L10n.t("remote.saved_ok"), autoDismissSeconds: 3.5))
    }
    reloadUI()
  }

  @objc private func onToggleRemote() {
    guard let bridge = bridge else { return }
    let snap = bridge.remoteSnapshot()
    if snap.isRunning {
      bridge.stopRemoteFromPanel()
      return
    }
    let isFixed = modeSegment.selectedSegment == 1
    if isFixed {
      guard saveRemoteConfigToDisk() else {
        reloadUI()
        return
      }
    }
    let domain = Self.normalizeFixedDomain(domainField.stringValue)
    if domain != domainField.stringValue {
      domainField.stringValue = domain
    }
    let token = Self.normalizeTunnelToken(tokenField.stringValue)
    if token != tokenField.stringValue {
      tokenField.stringValue = token
    }
    let portVal = Int(portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    bridge.startRemoteFromPanel(
      fixed: isFixed,
      url: domain,
      token: token,
      tunnel: "",
      port: portVal
    )
  }

  @objc private func onInstallCloudflared() {
    guard !isInstallingCf else { return }
    isInstallingCf = true
    onBanner(PanelBannerMessage(level: .info, text: L10n.t("remote.cf_installing_banner")))
    reloadUI()
    bridge?.installCloudflaredFromPanel { [weak self] ok, msg in
      guard let self = self else { return }
      self.isInstallingCf = false
      if ok {
        self.onBanner(PanelBannerMessage(level: .success, text: L10n.t("remote.cf_installed_banner"), autoDismissSeconds: 4.0))
      } else {
        self.onBanner(PanelBannerMessage(level: .error, text: msg))
      }
      self.reloadUI()
    }
  }

  @objc private func onCopyCfInstallCmd() {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString("brew install cloudflared", forType: .string)
    onBanner(PanelBannerMessage(level: .success, text: L10n.t("remote.cf_cmd_copied"), autoDismissSeconds: 3.5))
    reloadUI()
  }

  @objc private func onOpenCfDownload() {
    if let url = URL(string: "https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/") {
      NSWorkspace.shared.open(url)
    }
  }

  @objc private func onCopyUrl() {
    bridge?.copyRemoteUrlFromPanel()
    onBanner(PanelBannerMessage(level: .success, text: L10n.t("remote.url_copied"), autoDismissSeconds: 3.0))
    reloadUI()
  }

  @objc private func onRotateUrl() {
    bridge?.rotateRemoteFromPanel()
  }

  @objc private func onSyncGemini() {
    guard let bridge = bridge else { return }
    guard bridge.axTrusted else {
      onBanner(PanelBannerMessage(level: .warning, text: L10n.t("remote.need_ax_sync"), action: .requestAccessibility))
      return
    }
    let gState = bridge.geminiAppState
    if !gState.isReady {
      onBanner(PanelBannerMessage(
        level: .warning,
        text: gState.blockingMessage ?? L10n.t("ax.block.not_running"),
        action: gState.actionTitle != nil ? .openGemini : nil
      ))
      return
    }
    bridge.syncRemoteFromPanel()
  }

}

// MARK: - Custom Equal-Segment Liquid Glass Tab Bar (No Icons, Smooth Sliding Pill)

private final class LiquidGlassTabBar: NSView {
  private let titles: [String]
  private let onSelect: (Int) -> Void

  private let trackHost = NSView()
  private let pillView = NSView()
  private var buttons: [NSButton] = []
  private var pillLeadingConstraint: NSLayoutConstraint?
  private var lastTrackWidth: CGFloat = 0
  private(set) var selectedIndex: Int = 0

  init(titles: [String], onSelect: @escaping (Int) -> Void) {
    self.titles = titles
    self.onSelect = onSelect
    super.init(frame: .zero)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    translatesAutoresizingMaskIntoConstraints = false
    trackHost.translatesAutoresizingMaskIntoConstraints = false

    // Sliding frosted/glass highlight pill inside the outer glass track
    pillView.wantsLayer = true
    pillView.layer?.cornerRadius = 8.5
    pillView.layer?.borderWidth = 0.5
    pillView.layer?.shadowColor = NSColor.black.cgColor
    pillView.layer?.shadowOpacity = 0.12
    pillView.layer?.shadowRadius = 3
    pillView.layer?.shadowOffset = CGSize(width: 0, height: -1)
    pillView.translatesAutoresizingMaskIntoConstraints = false
    trackHost.addSubview(pillView)

    let btnStack = NSStackView()
    btnStack.orientation = .horizontal
    btnStack.distribution = .fillEqually
    btnStack.alignment = .centerY
    btnStack.spacing = 0
    btnStack.translatesAutoresizingMaskIntoConstraints = false

    for (idx, title) in titles.enumerated() {
      let btn = NSButton(title: title, target: self, action: #selector(onButtonClicked(_:)))
      btn.tag = idx
      btn.isBordered = false
      btn.setButtonType(.momentaryChange)
      btn.alignment = .center
      btn.translatesAutoresizingMaskIntoConstraints = false
      btn.heightAnchor.constraint(equalToConstant: 28).isActive = true
      buttons.append(btn)
      btnStack.addArrangedSubview(btn)
    }

    trackHost.addSubview(btnStack)
    NSLayoutConstraint.activate([
      btnStack.topAnchor.constraint(equalTo: trackHost.topAnchor),
      btnStack.leadingAnchor.constraint(equalTo: trackHost.leadingAnchor),
      btnStack.trailingAnchor.constraint(equalTo: trackHost.trailingAnchor),
      btnStack.bottomAnchor.constraint(equalTo: trackHost.bottomAnchor),

      pillView.topAnchor.constraint(equalTo: trackHost.topAnchor),
      pillView.bottomAnchor.constraint(equalTo: trackHost.bottomAnchor),
    ])

    if let firstBtn = buttons.first {
      pillView.widthAnchor.constraint(equalTo: firstBtn.widthAnchor).isActive = true
      let lead = pillView.leadingAnchor.constraint(equalTo: trackHost.leadingAnchor)
      lead.isActive = true
      pillLeadingConstraint = lead
    }

    let outerGlass = makeGlassCard(
      content: trackHost,
      padding: NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3),
      cornerRadius: 11.5
    )
    addSubview(outerGlass)
    NSLayoutConstraint.activate([
      outerGlass.topAnchor.constraint(equalTo: topAnchor),
      outerGlass.leadingAnchor.constraint(equalTo: leadingAnchor),
      outerGlass.trailingAnchor.constraint(equalTo: trailingAnchor),
      outerGlass.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])

    updateColorsAndFonts()
  }

  override func layout() {
    super.layout()
    let w = trackHost.bounds.width
    if abs(w - lastTrackWidth) > 0.5 {
      lastTrackWidth = w
      syncPillPosition(animated: false)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateColorsAndFonts()
  }

  func setSelectedIndex(_ index: Int, animated: Bool) {
    guard index >= 0 && index < titles.count else { return }
    selectedIndex = index
    updateColorsAndFonts()
    syncPillPosition(animated: animated)
  }

  private func syncPillPosition(animated: Bool) {
    guard !buttons.isEmpty else { return }
    let segWidth = trackHost.bounds.width / CGFloat(buttons.count)
    let targetX = segWidth * CGFloat(selectedIndex)
    if animated && trackHost.bounds.width > 0 {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.22
        ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pillLeadingConstraint?.animator().constant = targetX
      }
    } else {
      pillLeadingConstraint?.constant = targetX
    }
  }

  private func updateColorsAndFonts() {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    pillView.layer?.backgroundColor = (isDark
      ? NSColor.white.withAlphaComponent(0.18)
      : NSColor.white.withAlphaComponent(0.86)
    ).cgColor
    pillView.layer?.borderColor = (isDark
      ? NSColor.white.withAlphaComponent(0.24)
      : NSColor.black.withAlphaComponent(0.06)
    ).cgColor

    for (idx, btn) in buttons.enumerated() {
      let active = (idx == selectedIndex)
      let color: NSColor = active ? .labelColor : .secondaryLabelColor
      let font = NSFont.systemFont(ofSize: 12.5, weight: active ? .semibold : .medium)
      btn.attributedTitle = NSAttributedString(
        string: titles[idx],
        attributes: [
          .foregroundColor: color,
          .font: font,
        ]
      )
    }
  }

  @objc private func onButtonClicked(_ sender: NSButton) {
    guard sender.tag != selectedIndex else { return }
    setSelectedIndex(sender.tag, animated: true)
    onSelect(sender.tag)
  }
}

// MARK: - Shared Top Alert / Status Banner (Below Tab Bar, Shared Across All 3 Tabs)

private final class PanelAlertBanner: NSView {
  private let dot = makeStatusDot()
  private let messageLabel = NSTextField(wrappingLabelWithString: "")
  private var actionBtn: NSButton!
  private var dismissBtn: NSButton!

  private var onActionHandler: (() -> Void)?
  private var onDismissHandler: (() -> Void)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    buildUI()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildUI() {
    translatesAutoresizingMaskIntoConstraints = false

    messageLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    messageLabel.textColor = .labelColor
    messageLabel.maximumNumberOfLines = 2
    messageLabel.lineBreakMode = .byTruncatingTail
    messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    messageLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

    actionBtn = NSButton(title: "", target: self, action: #selector(onActionClicked))
    actionBtn.bezelStyle = .rounded
    actionBtn.controlSize = .small
    actionBtn.setContentHuggingPriority(.required, for: .horizontal)
    actionBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

    dismissBtn = NSButton(title: "×", target: self, action: #selector(onDismissClicked))
    dismissBtn.bezelStyle = .rounded
    dismissBtn.controlSize = .small
    dismissBtn.toolTip = L10n.t("banner.close_tooltip")
    dismissBtn.setContentHuggingPriority(.required, for: .horizontal)
    dismissBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

    let row = NSStackView(views: [dot, messageLabel, actionBtn, dismissBtn])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.setHuggingPriority(NSLayoutConstraint.Priority(740), for: .vertical)
    row.translatesAutoresizingMaskIntoConstraints = false

    let card = makeGlassCard(
      content: row,
      padding: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 10),
      cornerRadius: 11
    )
    addSubview(card)
    NSLayoutConstraint.activate([
      card.topAnchor.constraint(equalTo: topAnchor),
      card.leadingAnchor.constraint(equalTo: leadingAnchor),
      card.trailingAnchor.constraint(equalTo: trailingAnchor),
      card.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  func configure(
    level: PanelBannerLevel,
    text: String,
    actionTitle: String?,
    dismissible: Bool,
    onAction: @escaping () -> Void,
    onDismiss: @escaping () -> Void
  ) {
    onActionHandler = onAction
    onDismissHandler = onDismiss

    switch level {
    case .error:
      dot.layer?.backgroundColor = NSColor.systemRed.cgColor
      messageLabel.textColor = .systemRed
    case .warning:
      dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      messageLabel.textColor = .labelColor
    case .info:
      dot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
      messageLabel.textColor = .labelColor
    case .success:
      dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
      messageLabel.textColor = .labelColor
    }

    messageLabel.stringValue = text
    messageLabel.toolTip = text

    if let title = actionTitle, !title.isEmpty {
      actionBtn.title = title
      actionBtn.isHidden = false
    } else {
      actionBtn.isHidden = true
    }

    dismissBtn.isHidden = !dismissible
  }

  @objc private func onActionClicked() {
    onActionHandler?()
  }

  @objc private func onDismissClicked() {
    onDismissHandler?()
  }
}

// MARK: - Unified Apple Liquid Glass 3-Tab Panel Controller

final class PreferencesPanelController: NSObject, NSWindowDelegate {
  enum Tab: Int, CaseIterable {
    case general = 0
    case hooks = 1
    case sessions = 2
    case remote = 3
    case subagents = 4

    var title: String {
      switch self {
      case .general: return L10n.t("tab.general")
      case .hooks: return L10n.t("tab.hooks")
      case .sessions: return L10n.t("tab.sessions")
      case .remote: return L10n.t("tab.remote")
      case .subagents: return L10n.t("tab.subagents")
      }
    }
  }

  private weak var bridge: PreferencesPanelBridge?
  private let preregisterStore: McpPreregisterStore

  private var window: NSWindow?
  private var tabBar: LiquidGlassTabBar!
  private var sharedBanner: PanelAlertBanner!
  private var generalTab: GeneralTabView!
  private var hooksTab: HooksTabView!
  private var sessionTab: SessionManagerTabView!
  private var remoteTab: RemoteMcpTabView!
  private var subagentTab: SubagentTabView!
  private var currentTab: Tab = .general

  private var transientBanner: PanelBannerMessage?
  private var bannerDismissWorkItem: DispatchWorkItem?
  private var isServiceHealthy: Bool = true
  private var isMcpHealthy: Bool = true
  private var isRepairingService: Bool = false

  init(bridge: PreferencesPanelBridge, preregisterStore: McpPreregisterStore = .shared) {
    self.bridge = bridge
    self.preregisterStore = preregisterStore
    super.init()
  }

  var isVisibleAndKey: Bool {
    guard let win = window else { return false }
    return win.isVisible && NSApp.isActive
  }

  func toggle(tab: Tab? = nil) {
    if let target = tab {
      show(tab: target)
      return
    }
    if isVisibleAndKey {
      window?.orderOut(nil)
    } else {
      show(tab: currentTab)
    }
  }

  func show(tab: Tab? = nil) {
    if window == nil {
      buildWindow()
    }
    if let target = tab {
      selectTab(target, animated: false, refreshAsync: true)
    } else {
      refreshAll(refreshAsync: true)
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
    window?.orderFrontRegardless()
    if let win = window {
      fputs("[\(ts())] [panel] shown tab=\(currentTab.rawValue) visible=\(win.isVisible) frame=\(NSStringFromRect(win.frame))\n", stderr)
    }
  }

  func showBanner(_ message: PanelBannerMessage) {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in
        self?.showBanner(message)
      }
      return
    }
    bannerDismissWorkItem?.cancel()
    bannerDismissWorkItem = nil
    transientBanner = message
    if let seconds = message.autoDismissSeconds, seconds > 0 {
      let item = DispatchWorkItem { [weak self] in
        self?.transientBanner = nil
        self?.bannerDismissWorkItem = nil
        self?.updateSharedBanner()
      }
      bannerDismissWorkItem = item
      DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    updateSharedBanner()
  }

  func clearTransientBanner() {
    bannerDismissWorkItem?.cancel()
    bannerDismissWorkItem = nil
    transientBanner = nil
    updateSharedBanner()
  }

  func refreshAll(refreshAsync: Bool = false) {
    guard window != nil else { return }
    generalTab.reloadUI(refreshAsync: refreshAsync && currentTab == .general)
    hooksTab.reloadUI()
    sessionTab.reloadUI()
    remoteTab.reloadUI()
    subagentTab.reloadUI(refreshAsync: refreshAsync && currentTab == .subagents)
    updateSharedBanner()
  }

  func rebuildForLanguageChange() {
    guard let oldWin = window else { return }
    let wasVisible = oldWin.isVisible
    let savedFrame = oldWin.frame
    let savedTab = currentTab
    oldWin.delegate = nil
    oldWin.orderOut(nil)
    window = nil
    buildWindow()
    if let newWin = window {
      newWin.setFrame(savedFrame, display: false)
      selectTab(savedTab, animated: false, refreshAsync: true)
      if wasVisible {
        newWin.makeKeyAndOrderFront(nil)
      }
    }
  }

  func windowDidBecomeKey(_ notification: Notification) {
    // Automatically refresh FDA / Helper status when user returns from System Settings.
    refreshAll(refreshAsync: true)
  }

  private func bannerActionTitle(for action: PanelBannerAction?, bridge: PreferencesPanelBridge) -> String? {
    guard let action = action else { return nil }
    switch action {
    case .openGemini:
      return bridge.geminiAppState.actionTitle ?? L10n.t("ax.action.open_gemini")
    case .restartGemini:
      return L10n.t("general.restart_gemini")
    case .requestAccessibility:
      return L10n.t("general.authorize")
    case .repairService:
      return L10n.t("general.service_repair")
    }
  }

  private func handleBannerAction(_ action: PanelBannerAction?) {
    guard let action = action, let bridge = bridge else { return }
    switch action {
    case .openGemini:
      bridge.launchGeminiFromPanel()
    case .restartGemini:
      bridge.restartGeminiFromPanel()
    case .requestAccessibility:
      bridge.requestAccessibilityPermissionFromPanel()
    case .repairService:
      guard !isRepairingService else { return }
      isRepairingService = true
      showBanner(PanelBannerMessage(level: .info, text: L10n.t("general.starting_helper")))
      generalTab?.reloadUI(refreshAsync: false)
      bridge.startHelperFromPanel { [weak self] ok, msg in
        guard let self = self else { return }
        self.isRepairingService = false
        if ok {
          self.isServiceHealthy = true
          self.isMcpHealthy = true
          if self.bridge?.mcpNeedsGeminiRestart == true {
            self.clearTransientBanner()
          } else {
            self.showBanner(PanelBannerMessage(level: .success, text: L10n.t("general.helper_ready"), autoDismissSeconds: 3.5))
          }
        } else {
          self.showBanner(PanelBannerMessage(level: .error, text: msg))
        }
        self.refreshAll(refreshAsync: true)
      }
    }
  }

  private func updateSharedBanner() {
    guard window != nil, let bridge = bridge, let banner = sharedBanner else { return }

    // Auto-clear transient prerequisite warnings once the underlying state recovers.
    if let t = transientBanner {
      if t.action == .openGemini && bridge.geminiAppState.isReady {
        bannerDismissWorkItem?.cancel()
        bannerDismissWorkItem = nil
        transientBanner = nil
      } else if t.action == .requestAccessibility && bridge.axTrusted {
        bannerDismissWorkItem?.cancel()
        bannerDismissWorkItem = nil
        transientBanner = nil
      }
    }

    if let t = transientBanner {
      let actionTitle = bannerActionTitle(for: t.action, bridge: bridge)
      banner.configure(
        level: t.level,
        text: t.text,
        actionTitle: actionTitle,
        dismissible: true,
        onAction: { [weak self] in self?.handleBannerAction(t.action) },
        onDismiss: { [weak self] in self?.clearTransientBanner() }
      )
      banner.isHidden = false
      return
    }

    let remoteSnap = bridge.remoteSnapshot()
    if let remoteErr = remoteSnap.errorText, !remoteErr.isEmpty {
      let action: PanelBannerAction?
      if !bridge.axTrusted {
        action = .requestAccessibility
      } else if !bridge.geminiAppState.isReady && remoteSnap.isGeminiStateError {
        action = bridge.geminiAppState.actionTitle != nil ? .openGemini : nil
      } else {
        action = nil
      }
      banner.configure(
        level: .error,
        text: remoteErr,
        actionTitle: bannerActionTitle(for: action, bridge: bridge),
        dismissible: true,
        onAction: { [weak self] in self?.handleBannerAction(action) },
        onDismiss: { [weak self] in
          self?.bridge?.clearRemoteErrorFromPanel()
          self?.updateSharedBanner()
        }
      )
      banner.isHidden = false
      return
    }

    if !bridge.axTrusted {
      banner.configure(
        level: .warning,
        text: L10n.t("banner.ax_missing"),
        actionTitle: L10n.t("general.authorize"),
        dismissible: false,
        onAction: { [weak self] in self?.bridge?.requestAccessibilityPermissionFromPanel() },
        onDismiss: {}
      )
      banner.isHidden = false
      return
    }

    if !isServiceHealthy && !isRepairingService {
      banner.configure(
        level: .warning,
        text: L10n.t("general.service_unhealthy"),
        actionTitle: L10n.t("general.service_repair"),
        dismissible: false,
        onAction: { [weak self] in self?.handleBannerAction(.repairService) },
        onDismiss: {}
      )
      banner.isHidden = false
      return
    }

    if bridge.mcpNeedsGeminiRestart {
      banner.configure(
        level: .warning,
        text: L10n.t("banner.mcp_restart_gemini"),
        actionTitle: L10n.t("general.restart_gemini"),
        dismissible: false,
        onAction: { [weak self] in self?.handleBannerAction(.restartGemini) },
        onDismiss: {}
      )
      banner.isHidden = false
      return
    }

    if !isMcpHealthy && !isRepairingService {
      banner.configure(
        level: .warning,
        text: L10n.t("general.mcp_unhealthy"),
        actionTitle: L10n.t("general.service_repair"),
        dismissible: false,
        onAction: { [weak self] in self?.handleBannerAction(.repairService) },
        onDismiss: {}
      )
      banner.isHidden = false
      return
    }

    if !bridge.geminiAppState.isReady {
      let msg = bridge.geminiAppState.blockingMessage ?? L10n.t("ax.block.not_running")
      banner.configure(
        level: .warning,
        text: msg,
        actionTitle: bridge.geminiAppState.actionTitle,
        dismissible: false,
        onAction: { [weak self] in self?.bridge?.launchGeminiFromPanel() },
        onDismiss: {}
      )
      banner.isHidden = false
      return
    }

    if let upd = bridge.availableUpdate, !upd.isDismissed {
      banner.configure(
        level: .info,
        text: L10n.f("update.banner.available", upd.version),
        actionTitle: L10n.t("update.action.download"),
        dismissible: true,
        onAction: { [weak self] in self?.bridge?.openUpdateReleasePageFromPanel() },
        onDismiss: { [weak self] in
          self?.bridge?.dismissAvailableUpdateFromPanel()
          self?.updateSharedBanner()
        }
      )
      banner.isHidden = false
      return
    }

    banner.isHidden = true
  }

  private func buildWindow() {
    guard let bridge = bridge else { return }
    let win = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 544, height: 676),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    win.title = "Gemini Shell Bridge v\(bridge.appVersionString)"
    win.titlebarAppearsTransparent = true
    win.isMovableByWindowBackground = true
    win.backgroundColor = .clear
    win.isOpaque = false
    win.minSize = NSSize(width: 516, height: 690)
    win.isReleasedWhenClosed = false
    win.hidesOnDeactivate = false
    win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    win.center()
    win.delegate = self

    // Full-window translucent backdrop blending seamlessly under the transparent titlebar
    let backdrop = NSVisualEffectView(frame: win.contentRect(forFrameRect: win.frame))
    backdrop.material = .underWindowBackground
    backdrop.blendingMode = .behindWindow
    backdrop.state = .active
    win.contentView = backdrop

    tabBar = LiquidGlassTabBar(titles: Tab.allCases.map(\.title)) { [weak self] idx in
      guard let tab = Tab(rawValue: idx) else { return }
      self?.selectTab(tab, animated: true, refreshAsync: true)
    }
    backdrop.addSubview(tabBar)

    sharedBanner = PanelAlertBanner()
    sharedBanner.isHidden = true
    sharedBanner.setContentHuggingPriority(.required, for: .vertical)

    let contentHost = NSView()
    contentHost.translatesAutoresizingMaskIntoConstraints = false
    contentHost.setContentHuggingPriority(.defaultLow, for: .vertical)

    let bodyStack = NSStackView(views: [sharedBanner, contentHost])
    bodyStack.orientation = .vertical
    bodyStack.distribution = .fill
    bodyStack.alignment = .leading
    bodyStack.spacing = 10
    bodyStack.translatesAutoresizingMaskIntoConstraints = false
    backdrop.addSubview(bodyStack)

    let bannerCallback: (PanelBannerMessage) -> Void = { [weak self] msg in
      self?.showBanner(msg)
    }

    generalTab = GeneralTabView(
      bridge: bridge,
      onBanner: bannerCallback,
      onClearBanner: { [weak self] in self?.clearTransientBanner() },
      onServiceHealthChanged: { [weak self] helperHealthy, mcpHealthy in
        guard let self = self else { return }
        if self.isServiceHealthy != helperHealthy || self.isMcpHealthy != mcpHealthy {
          self.isServiceHealthy = helperHealthy
          self.isMcpHealthy = mcpHealthy
          self.updateSharedBanner()
        }
      },
      onRepairService: { [weak self] in self?.handleBannerAction(.repairService) },
      isRepairingProvider: { [weak self] in self?.isRepairingService ?? false }
    )
    hooksTab = HooksTabView(
      preregisterStore: preregisterStore,
      hooksStore: .shared,
      geminiStateProvider: { [weak self] in self?.bridge?.geminiAppState ?? .notRunning },
      onBanner: bannerCallback,
      onPreregisterChange: { [weak self] in self?.bridge?.preregisterChangedFromPanel() },
      onRequestBringToFront: { [weak self] in
        NSApp.activate()
        self?.window?.makeKeyAndOrderFront(nil)
        self?.window?.orderFrontRegardless()
      },
      onOpenApproverLog: { [weak self] in self?.bridge?.openApproverLogFromPanel() }
    )
    sessionTab = SessionManagerTabView(
      geminiStateProvider: { [weak self] in self?.bridge?.geminiAppState ?? .notRunning },
      onBanner: bannerCallback,
      onRequestBringToFront: { [weak self] in
        NSApp.activate()
        self?.window?.makeKeyAndOrderFront(nil)
        self?.window?.orderFrontRegardless()
      }
    )
    remoteTab = RemoteMcpTabView(bridge: bridge, onBanner: bannerCallback)
    subagentTab = SubagentTabView(bridge: bridge, onBanner: bannerCallback)

    for v in [generalTab!, hooksTab!, sessionTab!, remoteTab!, subagentTab!] {
      v.translatesAutoresizingMaskIntoConstraints = false
      contentHost.addSubview(v)
      NSLayoutConstraint.activate([
        v.topAnchor.constraint(equalTo: contentHost.topAnchor),
        v.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
        v.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        v.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
      ])
    }

    let safeTopAnchor: NSLayoutYAxisAnchor
    if let guide = win.contentLayoutGuide as? NSLayoutGuide {
      safeTopAnchor = guide.topAnchor
    } else {
      safeTopAnchor = backdrop.topAnchor
    }

    NSLayoutConstraint.activate([
      tabBar.topAnchor.constraint(equalTo: safeTopAnchor, constant: 10),
      tabBar.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 18),
      tabBar.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -18),
      tabBar.heightAnchor.constraint(equalToConstant: 34),

      bodyStack.topAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: 12),
      bodyStack.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 18),
      bodyStack.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -18),
      bodyStack.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -16),

      sharedBanner.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
      contentHost.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
    ])

    self.window = win
    selectTab(currentTab, animated: false, refreshAsync: true)
  }

  private func selectTab(_ tab: Tab, animated: Bool, refreshAsync: Bool) {
    currentTab = tab
    tabBar.setSelectedIndex(tab.rawValue, animated: animated)
    generalTab.isHidden = (tab != .general)
    hooksTab.isHidden = (tab != .hooks)
    sessionTab.isHidden = (tab != .sessions)
    remoteTab.isHidden = (tab != .remote)
    subagentTab.isHidden = (tab != .subagents)
    refreshAll(refreshAsync: refreshAsync)
  }

}
