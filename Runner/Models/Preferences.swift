import Foundation
import GhosttyTerminal
import SwiftUI

enum TerminalCursorShape: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case block = "Block"
    case bar = "Bar"
    case underline = "Underline"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .block: AppLocale.string(LocalizedStringResource("terminal.cursor.block", defaultValue: "Block", comment: "Block terminal cursor shape"))
        case .bar: AppLocale.string(LocalizedStringResource("terminal.cursor.bar", defaultValue: "Bar", comment: "Bar terminal cursor shape"))
        case .underline: AppLocale.string(LocalizedStringResource("terminal.cursor.underline", defaultValue: "Underline", comment: "Underline terminal cursor shape"))
        }
    }

    var ghosttyStyle: TerminalCursorStyle {
        switch self {
        case .block: .block
        case .bar: .bar
        case .underline: .underline
        }
    }
}

enum TerminalTypingMode: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case live = "Live"
    case draft = "Draft"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .live: AppLocale.string(LocalizedStringResource("terminal.typing.live", defaultValue: "Live", comment: "Live terminal typing mode"))
        case .draft: AppLocale.string(LocalizedStringResource("terminal.typing.draft", defaultValue: "Draft", comment: "Draft terminal typing mode"))
        }
    }
}

enum TerminalKeyRowKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case agents = "Agents"
    case shells = "Shells"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .agents: AppLocale.string("Agents")
        case .shells: AppLocale.string("Shells")
        }
    }
    var isShell: Bool { self == .shells }
}

enum TerminalKeyRole: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case escape
    case controlC
    case control
    case tab
    case paste
    case returnKey
    case controlD
    case alt
    case pipe
    case slash
    case atSign
    case controlR
    case tilde
    case shiftTab

    var id: String { rawValue }

    static let maxPerRow = 6
    static let defaultAgentKeys: [TerminalKeyRole] = [.escape, .controlC, .control, .tab, .paste, .returnKey]
    static let defaultShellKeys: [TerminalKeyRole] = [.tab, .control, .alt, .controlC, .controlD, .pipe]

    var title: String {
        switch self {
        case .escape: AppLocale.string("Escape")
        case .controlC: AppLocale.string("Control C")
        case .control: AppLocale.string("Control")
        case .tab: AppLocale.string(LocalizedStringResource("terminal.key.tab", defaultValue: "Tab", comment: "Tab keyboard key"))
        case .paste: AppLocale.string("Paste")
        case .returnKey: AppLocale.string("Return")
        case .controlD: AppLocale.string("Control D")
        case .alt: AppLocale.string("Alt")
        case .pipe: AppLocale.string("Pipe")
        case .slash: AppLocale.string("Slash")
        case .atSign: AppLocale.string("At sign")
        case .controlR: AppLocale.string("Control R")
        case .tilde: AppLocale.string("Tilde")
        case .shiftTab: AppLocale.string("Shift Tab")
        }
    }

    var editorGlyph: String? {
        switch self {
        case .escape: "esc"
        case .controlC: "^C"
        case .control: "ctrl"
        case .tab: "⇥"
        case .paste: nil
        case .returnKey: "⏎"
        case .controlD: "^D"
        case .alt: "⌥"
        case .pipe: "|"
        case .slash: "/"
        case .atSign: "@"
        case .controlR: "^R"
        case .tilde: "~"
        case .shiftTab: "⇤"
        }
    }

    var editorGlyphPointSize: CGFloat {
        switch self {
        case .escape, .control: 12
        default: 15
        }
    }

    var previewGlyphPointSize: CGFloat {
        switch self {
        case .escape, .control: 14
        default: 17
        }
    }

    var liveGlyph: String? {
        switch self {
        case .escape: "esc"
        case .controlC: "^C"
        case .control: "^"
        case .tab: "⇥"
        case .paste: nil
        case .returnKey: nil
        case .controlD: "^D"
        case .alt: "⌥"
        case .pipe: "|"
        case .slash: "/"
        case .atSign: "@"
        case .controlR: "^R"
        case .tilde: "~"
        case .shiftTab: "⇤"
        }
    }

    var liveSymbolName: String? {
        switch self {
        case .paste: "doc.on.clipboard"
        case .returnKey: "return"
        default: nil
        }
    }

    var editorSymbolName: String? {
        self == .paste ? "doc.on.clipboard" : nil
    }

    var accessibilityLabel: String {
        switch self {
        case .control: AppLocale.string("Control modifier")
        case .alt: AppLocale.string("Alt modifier")
        default: title
        }
    }

    var inputKey: TerminalInputKey? {
        switch self {
        case .escape: .escape
        case .controlC: .text("\u{3}")
        case .control: nil
        case .tab: .tab
        case .paste: nil
        case .returnKey: .enter
        case .controlD: .text("\u{4}")
        case .alt: nil
        case .pipe: .text("|")
        case .slash: .text("/")
        case .atSign: .text("@")
        case .controlR: .text("\u{12}")
        case .tilde: .text("~")
        case .shiftTab: .backtab
        }
    }

    var isModifier: Bool { self == .control || self == .alt }
}

enum UITextSizePreset: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case compact = "Compact"
    case `default` = "Default"
    case large = "Large"
    case extraLarge = "XL"

    static let presets: [UITextSizePreset] = [.compact, .default, .large, .extraLarge]

    var id: String { rawValue }
    var title: String {
        switch self {
        case .compact: AppLocale.string("Compact")
        case .default: AppLocale.string("Default")
        case .large: AppLocale.string("Large")
        case .extraLarge: AppLocale.string("XL")
        }
    }

    var index: Int {
        Self.presets.firstIndex(of: self) ?? 1
    }

    init(index: Int) {
        let clamped = min(max(index, 0), Self.presets.count - 1)
        self = Self.presets[clamped]
    }

    var body: CGFloat {
        switch self {
        case .compact: 15
        case .default: 17
        case .large: 19
        case .extraLarge: 21
        }
    }

    var sender: CGFloat {
        switch self {
        case .compact: 13
        case .default: 14
        case .large: 15
        case .extraLarge: 16
        }
    }

    var meta: CGFloat {
        switch self {
        case .compact: 12
        case .default: 13
        case .large: 14
        case .extraLarge: 15
        }
    }

    var badge: CGFloat {
        switch self {
        case .compact: 11
        case .default: 12
        case .large: 13
        case .extraLarge: 14
        }
    }

    var pointSizeLabel: String { "\(Int(body)) pt" }
    var controlValueLabel: String { "\(title) · \(pointSizeLabel)" }

    var clampedForChrome: UITextSizePreset {
        capped(at: .large)
    }

    func capped(at maximum: UITextSizePreset) -> UITextSizePreset {
        index <= maximum.index ? self : maximum
    }

    var scaleFactor: CGFloat {
        body / Self.default.body
    }
}

enum UITextRole: String, CaseIterable, Sendable {
    case largeTitle
    case title
    case title2
    case title3
    case headline
    case body
    case callout
    case subbody
    case sender
    case meta
    case badge

    var textStyle: Font.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .subbody: .subheadline
        case .sender: .subheadline
        case .meta: .footnote
        case .badge: .caption
        }
    }

    func pointSize(for preset: UITextSizePreset) -> CGFloat {
        switch self {
        case .largeTitle:
            switch preset { case .compact: 30; case .default: 32; case .large: 34; case .extraLarge: 36 }
        case .title:
            switch preset { case .compact: 25; case .default: 28; case .large: 31; case .extraLarge: 34 }
        case .title2:
            switch preset { case .compact: 20; case .default: 22; case .large: 24; case .extraLarge: 26 }
        case .title3:
            switch preset { case .compact: 18; case .default: 20; case .large: 22; case .extraLarge: 24 }
        case .headline:
            switch preset { case .compact: 16; case .default: 18; case .large: 20; case .extraLarge: 22 }
        case .body:
            preset.body
        case .callout:
            switch preset { case .compact: 14; case .default: 16; case .large: 18; case .extraLarge: 20 }
        case .subbody:
            switch preset { case .compact: 14; case .default: 15; case .large: 17; case .extraLarge: 18 }
        case .sender:
            preset.sender
        case .meta:
            preset.meta
        case .badge:
            preset.badge
        }
    }
}

enum ThemeIntent: String, Codable, CaseIterable, Sendable {
    case auto = "Auto"
    case light = "Light"
    case dark = "Dark"

    var title: String {
        switch self {
        case .auto: AppLocale.string("Auto")
        case .light: AppLocale.string("Light")
        case .dark: AppLocale.string("Dark")
        }
    }

    var preferredScheme: ColorScheme? {
        switch self {
        case .auto: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct AppearancePreferences: Codable, Equatable, Sendable {
    var mode: ThemeIntent
    var lightTheme: TerminalThemeID
    var darkTheme: TerminalThemeID
    var textSize: UITextSizePreset

    init(
        mode: ThemeIntent = .auto,
        lightTheme: TerminalThemeID = .runnerLight,
        darkTheme: TerminalThemeID = .runner,
        textSize: UITextSizePreset = .default
    ) {
        self.mode = mode
        self.lightTheme = lightTheme.isLight ? lightTheme : .runnerLight
        self.darkTheme = darkTheme.isLight ? .runner : darkTheme
        self.textSize = textSize
    }

    private enum CodingKeys: String, CodingKey {
        case mode, lightTheme, darkTheme, textSize
    }

    private struct Legacy: Decodable {
        let theme: TerminalThemeID
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let size = (try? fields.decode(UITextSizePreset.self, forKey: .textSize)) ?? .default
        if !fields.contains(.mode), !fields.contains(.lightTheme), !fields.contains(.darkTheme),
           let old = try? Legacy(from: decoder), !old.theme.isLight {
            self.init(mode: .dark, darkTheme: old.theme, textSize: size)
        } else {
            self.init(
                mode: (try? fields.decode(ThemeIntent.self, forKey: .mode)) ?? .auto,
                lightTheme: (try? fields.decode(TerminalThemeID.self, forKey: .lightTheme)) ?? .runnerLight,
                darkTheme: (try? fields.decode(TerminalThemeID.self, forKey: .darkTheme)) ?? .runner,
                textSize: size
            )
        }
    }

    static func load(saved: Data?, legacyTerminal: Data?) -> (appearance: Self, needsSave: Bool) {
        let decoder = JSONDecoder()
        if let saved, let appearance = try? decoder.decode(Self.self, from: saved) {
            return (appearance, (try? decoder.decode(Legacy.self, from: saved)) != nil)
        }
        if let legacyTerminal, let old = try? decoder.decode(Legacy.self, from: legacyTerminal), !old.theme.isLight {
            return (Self(mode: .dark, darkTheme: old.theme), true)
        }
        // Persist Auto before a terminal-only edit can look like a legacy dark choice.
        return (Self(), true)
    }

    func theme(for system: ColorScheme) -> TerminalThemeID {
        (mode.preferredScheme ?? system) == .light ? lightTheme : darkTheme
    }

    func summary(for system: ColorScheme) -> String {
        "\(mode.title) · \(theme(for: system).title) · \(textSize.pointSizeLabel)"
    }
}

struct TerminalPreferences: Codable, Equatable, Sendable {
    static let defaultFontFamily = "JetBrains Mono"
    static let fontSizeRange: ClosedRange<Double> = 10 ... 20
    static let lineHeightRange: ClosedRange<Double> = 1.0 ... 1.6

    var theme: TerminalThemeID = .runner
    var fontFamily: String = Self.defaultFontFamily
    var installedFonts: [String] = []
    var fontSize: Double = 12
    var lineHeight: Double = 1.0
    var cursorStyle: TerminalCursorShape = .block
    var blinkingCursor: Bool = false
    var typing: TerminalTypingMode = .live
    var keyboardOnOpen: Bool = false
    var keepAwake: Bool = true
    var agentKeys: [TerminalKeyRole] = TerminalKeyRole.defaultAgentKeys
    var shellKeys: [TerminalKeyRole] = TerminalKeyRole.defaultShellKeys

    init(
        theme: TerminalThemeID = .runner,
        fontFamily: String = Self.defaultFontFamily,
        installedFonts: [String] = [],
        fontSize: Double = 12,
        lineHeight: Double = 1.0,
        cursorStyle: TerminalCursorShape = .block,
        blinkingCursor: Bool = false,
        typing: TerminalTypingMode = .live,
        keyboardOnOpen: Bool = false,
        keepAwake: Bool = true,
        agentKeys: [TerminalKeyRole] = TerminalKeyRole.defaultAgentKeys,
        shellKeys: [TerminalKeyRole] = TerminalKeyRole.defaultShellKeys
    ) {
        self.theme = theme
        self.fontFamily = fontFamily
        self.installedFonts = Self.normalizeInstalledFonts(installedFonts)
        self.fontSize = Self.clampFontSize(fontSize)
        self.lineHeight = Self.clampLineHeight(lineHeight)
        self.cursorStyle = cursorStyle
        self.blinkingCursor = blinkingCursor
        self.typing = typing
        self.keyboardOnOpen = keyboardOnOpen
        self.keepAwake = keepAwake
        self.agentKeys = Self.normalizeKeyRow(agentKeys)
        self.shellKeys = Self.normalizeKeyRow(shellKeys)
    }

    init(from decoder: Decoder) throws {
        let defaults = TerminalPreferences()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        theme = (try? container.decodeIfPresent(TerminalThemeID.self, forKey: .theme)) ?? defaults.theme
        fontFamily = (try? container.decodeIfPresent(String.self, forKey: .fontFamily)) ?? defaults.fontFamily
        if fontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fontFamily = defaults.fontFamily
        }
        let decodedInstalled = (try? container.decodeIfPresent([String].self, forKey: .installedFonts)) ?? defaults.installedFonts
        installedFonts = Self.normalizeInstalledFonts(decodedInstalled)
        let decodedSize = (try? container.decodeIfPresent(Double.self, forKey: .fontSize)) ?? defaults.fontSize
        fontSize = Self.clampFontSize(decodedSize)
        let decodedLineHeight = (try? container.decodeIfPresent(Double.self, forKey: .lineHeight)) ?? defaults.lineHeight
        lineHeight = Self.clampLineHeight(decodedLineHeight)
        cursorStyle = (try? container.decodeIfPresent(TerminalCursorShape.self, forKey: .cursorStyle)) ?? defaults.cursorStyle
        blinkingCursor = (try? container.decodeIfPresent(Bool.self, forKey: .blinkingCursor)) ?? defaults.blinkingCursor
        typing = (try? container.decodeIfPresent(TerminalTypingMode.self, forKey: .typing)) ?? defaults.typing
        keyboardOnOpen = (try? container.decodeIfPresent(Bool.self, forKey: .keyboardOnOpen)) ?? defaults.keyboardOnOpen
        keepAwake = (try? container.decodeIfPresent(Bool.self, forKey: .keepAwake)) ?? defaults.keepAwake
        if let decodedAgents = try? container.decodeIfPresent([TerminalKeyRole].self, forKey: .agentKeys) {
            agentKeys = Self.normalizeKeyRow(decodedAgents)
        } else {
            agentKeys = defaults.agentKeys
        }
        if let decodedShells = try? container.decodeIfPresent([TerminalKeyRole].self, forKey: .shellKeys) {
            shellKeys = Self.normalizeKeyRow(decodedShells)
        } else {
            shellKeys = defaults.shellKeys
        }
    }

    var clampedFontSize: Double { Self.clampFontSize(fontSize) }
    var clampedLineHeight: Double { Self.clampLineHeight(lineHeight) }

    var formattedLineHeight: String {
        String(format: "%.1f", clampedLineHeight)
    }

    var adjustCellHeightValue: String {
        let percent = Int(((clampedLineHeight - 1.0) * 100).rounded())
        return "\(max(0, percent))%"
    }

    var terminalSummary: String {
        "\(fontFamily) · \(Int(clampedFontSize)) pt"
    }

    func keyRow(shell: Bool) -> [TerminalKeyRole] {
        shell ? shellKeys : agentKeys
    }

    func availableKeys(shell: Bool) -> [TerminalKeyRole] {
        let active = Set(keyRow(shell: shell))
        return TerminalKeyRole.allCases.filter { !active.contains($0) }
    }

    mutating func setFontSize(_ size: Double) {
        fontSize = Self.clampFontSize(size)
    }

    mutating func setLineHeight(_ value: Double) {
        lineHeight = Self.clampLineHeight(value)
    }

    mutating func addInstalledFont(_ family: String) {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !installedFonts.contains(trimmed) {
            installedFonts.append(trimmed)
        }
        fontFamily = trimmed
    }

    mutating func addKey(_ key: TerminalKeyRole, shell: Bool) {
        var row = keyRow(shell: shell)
        guard row.count < TerminalKeyRole.maxPerRow, !row.contains(key) else { return }
        row.append(key)
        setKeyRow(row, shell: shell)
    }

    mutating func removeKey(_ key: TerminalKeyRole, shell: Bool) {
        var row = keyRow(shell: shell)
        row.removeAll { $0 == key }
        setKeyRow(row, shell: shell)
    }

    mutating func moveKeys(shell: Bool, from source: IndexSet, to destination: Int) {
        var row = keyRow(shell: shell)
        row.move(fromOffsets: source, toOffset: destination)
        setKeyRow(row, shell: shell)
    }

    mutating func resetKeyRows() {
        agentKeys = TerminalKeyRole.defaultAgentKeys
        shellKeys = TerminalKeyRole.defaultShellKeys
    }

    private mutating func setKeyRow(_ row: [TerminalKeyRole], shell: Bool) {
        let normalized = Self.normalizeKeyRow(row)
        if shell {
            shellKeys = normalized
        } else {
            agentKeys = normalized
        }
    }

    static func clampFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return 12 }
        return min(fontSizeRange.upperBound, max(fontSizeRange.lowerBound, value.rounded()))
    }

    static func clampLineHeight(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        let tenths = (value * 10).rounded() / 10
        return min(lineHeightRange.upperBound, max(lineHeightRange.lowerBound, tenths))
    }

    private static func normalizeKeyRow(_ keys: [TerminalKeyRole]) -> [TerminalKeyRole] {
        var seen = Set<TerminalKeyRole>()
        var result: [TerminalKeyRole] = []
        for key in keys where seen.insert(key).inserted {
            result.append(key)
            if result.count == TerminalKeyRole.maxPerRow { break }
        }
        return result
    }

    private static func normalizeInstalledFonts(_ fonts: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for font in fonts {
            let trimmed = font.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
