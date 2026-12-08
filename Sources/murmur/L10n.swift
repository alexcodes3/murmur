import Foundation

enum L10n {
    /// First language in the system's preference order that the app supports; English otherwise.
    static func resolve(_ preferred: [String]) -> String {
        for tag in preferred {
            let code = tag.lowercased().prefix { $0 != "-" && $0 != "_" }
            if code == "ru" || code == "en" { return String(code) }
        }
        return "en"
    }

    static let defaultsKey = "appLanguage"

    /// The in-app choice ("ru" / "en"); anything else, including "system", follows the system order.
    static var language: String {
        if let forced = ProcessInfo.processInfo.environment["MURMUR_LANG"] { return resolve([forced]) }
        if let chosen = UserDefaults.standard.string(forKey: defaultsKey), chosen == "ru" || chosen == "en" { return chosen }
        return resolve(Locale.preferredLanguages)
    }
    static var isRussian: Bool { language == "ru" }
}

/// Picks the Russian or English text for the UI language.
func tr(_ ru: String, _ en: String) -> String { L10n.isRussian ? ru : en }
