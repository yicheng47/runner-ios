import Foundation
import Observation
import os

enum AppLanguage: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    var id: String { rawValue }

    /// Explicit locale for fixed language choices; `nil` follows iOS language settings.
    var explicitLocale: Locale? {
        switch self {
        case .system: nil
        case .english: Locale(identifier: "en")
        case .simplifiedChinese: Locale(identifier: "zh-Hans")
        }
    }

    var effectiveLocale: Locale {
        explicitLocale ?? .autoupdatingCurrent
    }

    var title: String {
        switch self {
        case .system: AppLocale.string("System")
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        }
    }

    func subtitle(resolvedSystemLanguage: String) -> String {
        switch self {
        case .system:
            AppLocale.string("Follows iPhone · \(resolvedSystemLanguage)")
        case .english:
            AppLocale.string(LocalizedStringResource("language.subtitle.en", defaultValue: "English", comment: "Localized subtitle under the English language option"))
        case .simplifiedChinese:
            AppLocale.string("Simplified Chinese")
        }
    }

    func settingsRowDetail(resolvedSystemLanguage: String) -> String {
        switch self {
        case .system:
            AppLocale.string("System · \(resolvedSystemLanguage)")
        case .english:
            "English"
        case .simplifiedChinese:
            "简体中文"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .system: "settings.language.system"
        case .english: "settings.language.en"
        case .simplifiedChinese: "settings.language.zhHans"
        }
    }
}

private final class ActiveLocaleState: Observable, @unchecked Sendable {
    private let registrar = ObservationRegistrar()
    private let storage: OSAllocatedUnfairLock<Locale?>

    init(initial: Locale? = nil) {
        self.storage = OSAllocatedUnfairLock(initialState: initial)
    }

    var locale: Locale? {
        get {
            registrar.access(self, keyPath: \.locale)
            return storage.withLock { $0 }
        }
        set {
            guard storage.withLock({ $0 != newValue }) else { return }
            registrar.withMutation(of: self, keyPath: \.locale) {
                storage.withLock { $0 = newValue }
            }
        }
    }
}

enum AppLocale {
    @TaskLocal static var override: Locale?
    @TaskLocal static var timeZoneOverride: TimeZone?
    @TaskLocal private static var scopedActiveLocale: ActiveLocaleState?

    private static let globalActiveLocale = ActiveLocaleState()
    private static let shortTimeFormatters = OSAllocatedUnfairLock<[String: DateFormatter]>(initialState: [:])
    private static let utcGregorianCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static var activeLocaleState: ActiveLocaleState {
        scopedActiveLocale ?? globalActiveLocale
    }

    static var activeLocale: Locale? {
        activeLocaleState.locale
    }

    static func setActiveLocale(_ locale: Locale?) {
        activeLocaleState.locale = locale
    }

    static func withIsolatedActiveLocale<R>(
        initial: Locale? = nil,
        operation: () throws -> R
    ) rethrows -> R {
        let state = ActiveLocaleState(initial: initial)
        return try $scopedActiveLocale.withValue(state, operation: operation)
    }

    static func withIsolatedActiveLocale<R>(
        initial: Locale? = nil,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> R
    ) async rethrows -> R {
        let state = ActiveLocaleState(initial: initial)
        return try await $scopedActiveLocale.withValue(state, operation: operation, isolation: isolation)
    }

    static var current: Locale { override ?? activeLocale ?? .current }
    static var currentTimeZone: TimeZone { timeZoneOverride ?? .current }

    static func string(_ resource: LocalizedStringResource) -> String {
        var resolved = resource
        if let locale = override ?? activeLocale {
            resolved.locale = locale
        }
        return String(localized: resolved)
    }

    static func languageDisplayName(for locale: Locale) -> String {
        let language = locale.language
        if language.languageCode == .chinese, language.script == .hanSimplified {
            return "简体中文"
        }
        return "English"
    }

    static func systemLanguageDisplayName(
        environmentLocale: Locale? = nil,
        preferredLocalizations: [String] = Bundle.main.preferredLocalizations
    ) -> String {
        if let override {
            return languageDisplayName(for: override)
        }
        if let environmentLocale,
           environmentLocale.identifier != Locale.current.identifier,
           environmentLocale.identifier != Locale.autoupdatingCurrent.identifier {
            return languageDisplayName(for: environmentLocale)
        }
        if let preferred = preferredLocalizations.first(where: { $0 != "Base" }) {
            return languageDisplayName(for: Locale(identifier: preferred))
        }
        return languageDisplayName(for: environmentLocale ?? .current)
    }

    static func activeLanguageDisplayName(
        environmentLocale: Locale? = nil,
        preferredLocalizations: [String] = Bundle.main.preferredLocalizations
    ) -> String {
        if let override {
            return languageDisplayName(for: override)
        }
        if let activeLocale {
            return languageDisplayName(for: activeLocale)
        }
        return systemLanguageDisplayName(
            environmentLocale: environmentLocale,
            preferredLocalizations: preferredLocalizations
        )
    }

    static func abbreviatedDate(
        _ date: Date,
        timeZone: TimeZone? = nil,
        locale: Locale? = nil
    ) -> String {
        let resolvedLocale = locale ?? current
        let resolvedTimeZone = timeZone ?? currentTimeZone
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: resolvedLocale)
        style.timeZone = resolvedTimeZone
        return date.formatted(style)
    }

    static func parseISO8601(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = /^([0-9]{4})-([0-9]{2})-([0-9]{2})[Tt]([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(?:[Zz]|[+-]([0-9]{2}):?([0-9]{2}))$/
        guard let match = trimmed.wholeMatch(of: pattern),
              let year = Int(match.1), year >= 1,
              let month = Int(match.2), let day = Int(match.3),
              let hour = Int(match.4), let minute = Int(match.5), let second = Int(match.6),
              DateComponents(
                  calendar: utcGregorianCalendar,
                  year: year, month: month, day: day,
                  hour: hour, minute: minute, second: second
              ).isValidDate
        else { return nil }

        if let offsetHourText = match.8, let offsetMinuteText = match.9 {
            guard let offsetHour = Int(offsetHourText), let offsetMinute = Int(offsetMinuteText),
                  (0...23).contains(offsetHour), (0...59).contains(offsetMinute)
            else { return nil }
        }

        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: match.7 != nil).parse(trimmed.uppercased())
    }

    static func shortTime(
        from date: Date,
        timeZone: TimeZone? = nil,
        locale: Locale? = nil
    ) -> String {
        let resolvedTimeZone = timeZone ?? currentTimeZone
        let resolvedLocale = locale ?? current
        let key = "\(resolvedLocale.identifier)|\(resolvedLocale.hourCycle)|\(resolvedTimeZone.identifier)"
        return shortTimeFormatters.withLock { cache in
            let formatter: DateFormatter
            if let cached = cache[key] {
                formatter = cached
            } else {
                let created = DateFormatter()
                created.locale = resolvedLocale
                created.timeZone = resolvedTimeZone
                created.dateStyle = .none
                created.timeStyle = .short
                cache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    static func formatList(_ items: [String], locale: Locale? = nil) -> String {
        let resolvedLocale = locale ?? current
        return items.formatted(.list(type: .and).locale(resolvedLocale))
    }
}
