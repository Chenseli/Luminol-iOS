import Foundation

/// App display language preference (Follow System / Simplified Chinese / English).
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans
    case en

    var id: String { rawValue }

    var isChinese: Bool {
        switch self {
        case .zhHans:
            return true
        case .en:
            return false
        case .system:
            return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? false
        }
    }

    var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .zhHans: return Locale(identifier: "zh-Hans")
        case .en:     return Locale(identifier: "en")
        }
    }

    func optionTitle(in current: AppLanguage) -> String {
        switch self {
        case .system: return current.isChinese ? "跟随系统" : "System"
        case .zhHans: return "简体中文"
        case .en:     return "English"
        }
    }

    /// Concise bilingual string selector.
    func t(_ en: String, _ zh: String) -> String {
        isChinese ? zh : en
    }
}
