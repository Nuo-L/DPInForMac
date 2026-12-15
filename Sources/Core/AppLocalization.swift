import Foundation

/// Application UI language mode (Auto follows macOS system language; English / Chinese can be forced in Settings).
enum AppLanguage: String, CaseIterable {
    case auto = "auto"
    case en = "en"
    case zh = "zh"

    var displayName: String {
        switch self {
        case .auto: return AppLang.isChinese ? "跟随系统 (Auto)" : "System (Auto)"
        case .en: return "English"
        case .zh: return "简体中文"
        }
    }
}

enum AppLang {
    static let prefKey = "PadPref.AppLanguage"

    static var mode: AppLanguage = {
        if let raw = UserDefaults.standard.string(forKey: prefKey),
           let parsed = AppLanguage(rawValue: raw) {
            return parsed
        }
        return .auto
    }()

    static var isChinese: Bool {
        switch mode {
        case .zh: return true
        case .en: return false
        case .auto:
            return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
        }
    }

    @inline(__always)
    static func tr(_ zh: String, _ en: String) -> String {
        return isChinese ? zh : en
    }
}

@inline(__always)
func L(_ zh: String, _ en: String) -> String {
    return AppLang.tr(zh, en)
}
