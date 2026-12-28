import Foundation

// MARK: - Application Language Preference & Localization Engine

enum AppLanguage: String, CaseIterable {
  case system = "system"
  case zhHans = "zh-Hans"
  case en = "en"

  static let defaultsKey = "GSBAppLanguage"
  static let didChangeNotification = Notification.Name("GSBAppLanguageDidChange")
  static let supportedCodes: [String] = ["en", "zh-Hans"]

  static var current: AppLanguage {
    guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
          let lang = AppLanguage(rawValue: raw) else {
      return .system
    }
    return lang
  }

  static func setCurrent(_ language: AppLanguage) {
    let previous = current
    if language == .system {
      UserDefaults.standard.removeObject(forKey: defaultsKey)
    } else {
      UserDefaults.standard.set(language.rawValue, forKey: defaultsKey)
    }
    guard previous != language else { return }
    if Thread.isMainThread {
      NotificationCenter.default.post(name: didChangeNotification, object: nil)
    } else {
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
      }
    }
  }

  var resolvedCode: String {
    switch self {
    case .zhHans:
      return "zh-Hans"
    case .en:
      return "en"
    case .system:
      for pref in Locale.preferredLanguages {
        let low = pref.lowercased()
        if low.hasPrefix("zh") { return "zh-Hans" }
        if low.hasPrefix("en") { return "en" }
      }
      return Bundle.preferredLocalizations(
        from: Self.supportedCodes,
        forPreferences: Locale.preferredLanguages
      ).first ?? "en"
    }
  }

  /// Display title shown in the language dropdown.
  /// Concrete languages use their native autonym so users can always recognize them.
  var displayName: String {
    switch self {
    case .system:
      return L10n.t("lang.follow_system")
    case .zhHans:
      return "简体中文"
    case .en:
      return "English"
    }
  }
}

enum L10n {
  private static let lock = NSLock()
  private static var cachedBundles: [String: Bundle] = [:]
  private static let missingSentinel = "__GSB_L10N_MISSING__"

  private static func bundle(for code: String) -> Bundle {
    lock.lock()
    defer { lock.unlock() }
    if let cached = cachedBundles[code] {
      return cached
    }
    if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
       let b = Bundle(path: path) {
      cachedBundles[code] = b
      return b
    }
    if code != "en",
       let enPath = Bundle.main.path(forResource: "en", ofType: "lproj"),
       let enBundle = Bundle(path: enPath) {
      cachedBundles[code] = enBundle
      return enBundle
    }
    cachedBundles[code] = Bundle.main
    return Bundle.main
  }

  static func t(_ key: String) -> String {
    let code = AppLanguage.current.resolvedCode
    let primary = bundle(for: code).localizedString(forKey: key, value: missingSentinel, table: nil)
    if primary != missingSentinel {
      return primary
    }
    if code != "en" {
      let fallback = bundle(for: "en").localizedString(forKey: key, value: missingSentinel, table: nil)
      if fallback != missingSentinel {
        return fallback
      }
    }
    return key
  }

  static func f(_ key: String, _ args: CVarArg...) -> String {
    let format = t(key)
    let locale = Locale(identifier: AppLanguage.current.resolvedCode)
    return String(format: format, locale: locale, arguments: args)
  }
}
