import Foundation
import os

enum AppLocale {
    @TaskLocal static var override: Locale?
    @TaskLocal static var timeZoneOverride: TimeZone?

    private static let shortTimeFormatters = OSAllocatedUnfairLock<[String: DateFormatter]>(initialState: [:])
    private static let utcGregorianCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    static var current: Locale { override ?? .current }
    static var currentTimeZone: TimeZone { timeZoneOverride ?? .current }

    static func string(_ resource: LocalizedStringResource) -> String {
        var resolved = resource
        if let override {
            resolved.locale = override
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

    static func activeLanguageDisplayName(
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
