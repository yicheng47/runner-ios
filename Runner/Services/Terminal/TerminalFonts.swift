import CoreText
import Foundation
import SwiftUI
import UIKit

struct TerminalFontEntry: Equatable, Identifiable, Sendable {
    let family: String
    let detail: String
    let isInstalled: Bool

    var id: String { family }
}

enum TerminalFonts {
    static let sfMonoFamily = "SF Mono"
    static let simplifiedChineseFallbackFamily = "PingFang SC"
    static let traditionalChineseFallbackFamily = "PingFang TC"
    static let hongKongChineseFallbackFamily = "PingFang HK"
    private static let applePreferredOrder = ["SF Mono", "Menlo", "Courier New"]

    static func cjkFallbackFamily(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        for identifier in preferredLanguages {
            let components = Locale.Language.Components(identifier: identifier)
            guard components.languageCode == .chinese else { continue }
            if components.script == .hanSimplified {
                return simplifiedChineseFallbackFamily
            }
            if components.region == .hongKong || components.region == .macao {
                return hongKongChineseFallbackFamily
            }
            if components.script == .hanTraditional || components.region == .taiwan {
                return traditionalChineseFallbackFamily
            }
            return simplifiedChineseFallbackFamily
        }
        return simplifiedChineseFallbackFamily
    }

    static func ghosttyFamilies(
        for requested: String,
        preferredLanguages: [String] = Locale.preferredLanguages,
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> [String] {
        let primary = resolvedGhosttyFamily(for: requested, isAvailable: isAvailable)
        let fallback = cjkFallbackFamily(preferredLanguages: preferredLanguages)
        if primary.caseInsensitiveCompare(fallback) == .orderedSame {
            return [primary]
        }
        return [primary, fallback]
    }

    private static func matchingDescriptor(forFamily family: String) -> CTFontDescriptor? {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: trimmed] as CFDictionary)
        let matches = (CTFontDescriptorCreateMatchingFontDescriptors(descriptor, nil) as? [CTFontDescriptor]) ?? []
        return matches.first { match in
            let traits = CTFontDescriptorCopyAttribute(match, kCTFontTraitsAttribute) as? [CFString: Any]
            let symbolic = (traits?[kCTFontSymbolicTrait] as? UInt32).map(CTFontSymbolicTraits.init(rawValue:)) ?? []
            return !symbolic.contains(.traitBold) && !symbolic.contains(.traitItalic)
        } ?? matches.first
    }

    static func isFamilyAvailable(_ family: String) -> Bool {
        matchingDescriptor(forFamily: family) != nil
    }

    static func resolvedGhosttyFamily(
        for requested: String,
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isAvailable(trimmed) else {
            return TerminalPreferences.defaultFontFamily
        }
        return trimmed
    }

    static func previewUIFont(
        for requested: String,
        size: CGFloat,
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> UIFont {
        let resolved = resolvedGhosttyFamily(for: requested, isAvailable: isAvailable)
        if let match = matchingDescriptor(forFamily: resolved) {
            return CTFontCreateWithFontDescriptor(match, size, nil) as UIFont
        }
        if resolved != TerminalPreferences.defaultFontFamily,
           let fallback = matchingDescriptor(forFamily: TerminalPreferences.defaultFontFamily) {
            return CTFontCreateWithFontDescriptor(fallback, size, nil) as UIFont
        }
        return UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    static func previewFont(
        for requested: String,
        size: CGFloat,
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> Font {
        Font(previewUIFont(for: requested, size: size, isAvailable: isAvailable) as CTFont)
    }

    static func previewRowHeight(
        for requested: String,
        size: CGFloat,
        lineHeight: Double,
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> CGFloat {
        let uiFont = previewUIFont(for: requested, size: size, isAvailable: isAvailable)
        return uiFont.lineHeight * TerminalPreferences.clampLineHeight(lineHeight)
    }

    static func systemMonospacedFamilies(
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> [String] {
        var families = Set<String>()

        for family in UIFont.familyNames where !family.hasPrefix(".") {
            let names = UIFont.fontNames(forFamilyName: family)
            if names.contains(where: {
                UIFont(name: $0, size: 13)?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true
            }) {
                families.insert(family)
            }
        }

        let query = CTFontDescriptorCreateWithAttributes([
            kCTFontTraitsAttribute: [kCTFontSymbolicTrait: CTFontSymbolicTraits.traitMonoSpace.rawValue]
        ] as CFDictionary)
        let matched = (CTFontDescriptorCreateMatchingFontDescriptors(query, nil) as? [CTFontDescriptor]) ?? []
        for descriptor in matched {
            if let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
               !family.hasPrefix(".") {
                families.insert(family)
            }
        }

        families.remove(TerminalPreferences.defaultFontFamily)
        if isAvailable(sfMonoFamily) {
            families.insert(sfMonoFamily)
        } else {
            families.remove(sfMonoFamily)
        }

        return families.sorted { lhs, rhs in
            let leftIndex = applePreferredOrder.firstIndex(of: lhs)
            let rightIndex = applePreferredOrder.firstIndex(of: rhs)
            switch (leftIndex, rightIndex) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
        }
    }

    static func onDeviceEntries(
        preferences: TerminalPreferences,
        systemFamilies: [String]? = nil,
        isAvailable: (String) -> Bool = Self.isFamilyAvailable
    ) -> [TerminalFontEntry] {
        let resolvedSystem = systemFamilies ?? systemMonospacedFamilies(isAvailable: isAvailable)
        let userSet = Set(preferences.installedFonts)
        var entries: [TerminalFontEntry] = []
        var seen = Set<String>([TerminalPreferences.defaultFontFamily])

        for family in resolvedSystem where !userSet.contains(family) && seen.insert(family).inserted {
            let detail = family == sfMonoFamily ? AppLocale.string("The iPhone's system monospaced font") : "Apple"
            entries.append(TerminalFontEntry(family: family, detail: detail, isInstalled: true))
        }

        var userCandidates = preferences.installedFonts
        if !seen.contains(preferences.fontFamily), !userCandidates.contains(preferences.fontFamily) {
            userCandidates.append(preferences.fontFamily)
        }

        for family in userCandidates where seen.insert(family).inserted {
            let available = isAvailable(family)
            entries.append(TerminalFontEntry(
                family: family,
                detail: available ? AppLocale.string("Installed by you") : AppLocale.string("Not installed"),
                isInstalled: available
            ))
        }

        return entries
    }
}
