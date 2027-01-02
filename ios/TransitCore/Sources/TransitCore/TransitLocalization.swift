import Foundation

public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case traditionalChinese = "zh-Hant"
    case english = "en"
    public static let preferenceKey = "appInterfaceLanguage"
    // The app initializes a missing preference from the device. Core consumers
    // without an app preference retain their original deterministic language.
    /// A language for one piece of work instead of the app's: the voice conversation describes the
    /// screen in the language the rider speaks, which may not be the app's.
    @TaskLocal public static var override: AppLanguage?
    public static var current: AppLanguage {
        if let override { return override }
        return UserDefaults.standard.string(forKey: preferenceKey).flatMap(AppLanguage.init(rawValue:)) ?? .traditionalChinese
    }
    public static func deviceDefault(_ preferences: [String]) -> AppLanguage {
        preferences.first?.lowercased().hasPrefix("zh") == true ? .traditionalChinese : .english
    }
    public var locale: Locale { Locale(identifier: self == .english ? "en_TW" : "zh_Hant_TW") }
}

public enum AppText {
    static let english: [String: String] = {
        guard let url = Bundle.module.url(forResource: "en", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return catalog
    }()
    private static let originals = Dictionary(english.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
    public static func canonical(_ text: String) -> String { originals[text] ?? text }
    public static func text(_ key: String, _ values: Any..., language: AppLanguage? = nil) -> String {
        format(key, values: values.map { String(describing: $0) }, language: language ?? .current)
    }
    public static func format(_ key: String, values: [String], language: AppLanguage = .current) -> String {
        let original = canonical(key)
        var template = language == .english ? english[original] ?? key : original
        // Only shipped templates can contain placeholders. Values are never
        // interpreted as format instructions, including user-entered place names.
        guard !values.isEmpty else { return template }
        if language == .english, values.first == "1" {
            for (plural, singular) in [("%@ stops", "%@ stop"), ("%@ buses", "%@ bus"), ("%@ routes", "%@ route")] {
                template = template.replacingOccurrences(of: plural, with: singular)
            }
        }
        return String(format: template, locale: language.locale, arguments: values.map { $0 as CVarArg })
    }
    public static func stops(_ count: Int, language: AppLanguage = .current) -> String {
        language == .english ? "\(count) \(count == 1 ? "stop" : "stops")" : "\(count) 站"
    }
    public static func remainingStops(_ count: Int, language: AppLanguage = .current) -> String {
        language == .english ? "\(stops(count, language: language)) left" : "還有 \(count) 站"
    }
    /// 「約 46 分鐘」, and from an hour on 「約 3 小時 27 分」: nobody reads 207 minutes.
    public static func about(_ minutes: Int, language: AppLanguage = .current) -> String {
        if minutes < 60 { return text("約 %@ 分鐘", minutes, language: language) }
        return minutes % 60 == 0 ? text("約 %@ 小時", minutes / 60, language: language) : text("約 %@ 小時 %@ 分", minutes / 60, minutes % 60, language: language)
    }
    /// 「候車約 12 分」, 「候車約 2 小時 41 分」: `key` is the sentence for minutes, ending in 「%@ 分」.
    static func minutes(_ count: Int, in key: String) -> String {
        count < 60 ? text(key, count) : text(key.replacingOccurrences(of: "%@ 分", with: "%@ 小時 %@ 分"), count / 60, count % 60)
    }
    public static func minutes(_ count: Int, language: AppLanguage = .current) -> String {
        if count >= 60 {
            let hours = count / 60, rest = count % 60
            if language == .english { return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min" }
            return rest == 0 ? "\(hours) 小時" : "\(hours) 小時 \(rest) 分"
        }
        return language == .english ? "\(count) min" : "\(count) 分"
    }
}
