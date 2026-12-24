import CoreText
import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor
struct SettingsRedesignTests {
    @Test func legacyPreferencesDecodeWithNewDefaultsAndRoundTripAllFields() throws {
        let legacyFontOnly = Data(#"{"fontSize":16}"#.utf8)
        let decodedFontOnly = try JSONDecoder().decode(TerminalPreferences.self, from: legacyFontOnly)
        #expect(decodedFontOnly == TerminalPreferences(fontSize: 16))
        #expect(decodedFontOnly.theme == .runner)
        #expect(decodedFontOnly.fontFamily == "JetBrains Mono")
        #expect(decodedFontOnly.installedFonts.isEmpty)
        #expect(decodedFontOnly.fontSize == 16)
        #expect(decodedFontOnly.lineHeight == 1.0)
        #expect(decodedFontOnly.cursorStyle == .block)
        #expect(!decodedFontOnly.blinkingCursor)
        #expect(decodedFontOnly.typing == .live)
        #expect(!decodedFontOnly.keyboardOnOpen)
        #expect(decodedFontOnly.keepAwake)
        #expect(decodedFontOnly.agentKeys == [.escape, .controlC, .control, .tab, .paste, .returnKey])
        #expect(decodedFontOnly.shellKeys == [.tab, .control, .alt, .controlC, .controlD, .pipe])

        let suite = "RunnerPrefsRoundTrip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        var custom = TerminalPreferences(
            theme: .catppuccinMocha,
            fontFamily: "Menlo",
            installedFonts: ["Menlo"],
            fontSize: 18,
            lineHeight: 1.4,
            cursorStyle: .bar,
            blinkingCursor: true,
            typing: .draft,
            keyboardOnOpen: true,
            keepAwake: false,
            agentKeys: [.escape, .tab, .paste],
            shellKeys: [.control, .pipe, .tilde]
        )
        custom.setLineHeight(1.44)
        store.appearance = AppearancePreferences(mode: .dark, darkTheme: .catppuccinMocha)
        store.preferences = custom

        let reloaded = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        #expect(reloaded.preferences == custom)
        #expect(reloaded.preferences.lineHeight == 1.4)
    }

    @Test func rootTerminalSummaryAboutVersionAndComputersSummary() async throws {
        var preferences = TerminalPreferences()
        #expect(preferences.terminalSummary == "JetBrains Mono · 12 pt")

        preferences.theme = .catppuccinMocha
        preferences.fontFamily = "Menlo"
        preferences.setFontSize(15)
        #expect(preferences.terminalSummary == "Menlo · 15 pt")

        #expect(AppVersionInfo.shortLabel(version: "1.2.3", build: "45") == "Runner 1.2.3 (45)")
        #expect(AppVersionInfo.versionLabel(version: "1.2.3", build: "45") == "Version 1.2.3 (45)")

        let suite = "RunnerRootSummary.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        #expect(!account.hosts.computersSummary.isEmpty)
        #expect(account.hosts.pairedHosts.count + account.hosts.unpairedHosts.count == account.hosts.hosts.count)
    }

    @Test func themePalettesMatchDesktop() {
        let light = TerminalThemeID.allCases.filter(\.isLight)
        let dark = TerminalThemeID.allCases.filter { !$0.isLight }
        #expect(light == [.runnerLight, .catppuccinLatte, .rosePineDawn, .tokyoNightDay, .gruvboxLight, .solarizedLight])
        #expect(dark == [.runner, .catppuccinMocha, .rosePineMoon, .tokyoNight, .gruvboxDark, .solarizedDark])

        // Option C for iPhone Runner Light; Runner desktop 38d0c35c for all other 11 themes.
        let expected: [(TerminalThemeID, String, String)] = [
            (.runnerLight,
             "E2E4E9 F2F3F5 E5E7EC FFFFFF C2C6CF CFD2DA C2C6CF D6D9E1 E8EAEE C4C8D1 D0D4DD 1C1D22 555863 7E818E 00A66A FFFFFF C27C0E D63B57 0A8FB3",
             "ECE7DF 4A4568 4A4568 ECE7DF D6D0CC E5DDD5 A8566D 235F77 C47D18 48818C 7E6996 C4706C 4A4568 837E91 A8566D 235F77 C47D18 48818C 7E6996 C4706C 4A4568"),
            (.catppuccinLatte,
             "EFF1F5 E6E9EF FFFFFF FFFFFF B6BAC8 CCD0DA BCC0CC E6E9EF F4F5F8 C8CCDA DCE0EA 4C4F69 6C6F85 8C8FA1 8839EF FFFFFF DF8E1D D20F39 209FB5",
             "EFF1F5 4C4F69 DC8A78 EFF1F5 BCC0CC BCC0CC D20F39 40A02B DF8E1D 1E66F5 EA76CB 179299 5C5F77 ACB0BE D20F39 40A02B DF8E1D 1E66F5 EA76CB 179299 6C6F85"),
            (.rosePineDawn,
             "FAF4ED FFFAF3 F4EDE8 FFFFFF C9C1BE E8DED7 CECACD F2E9E1 F9F5F2 CECACD DFDAD9 575279 797593 9893A5 286983 FFFFFF C47C18 B4637A 3A7A85",
             "F5F1EB 575279 575279 F5F1EB DFDAD9 F2E9E1 B4637A 286983 EA9D34 56949F 907AA9 D7827E 575279 9893A5 B4637A 286983 EA9D34 56949F 907AA9 D7827E 575279"),
            (.tokyoNightDay,
             "E1E2E7 EAEBF0 F4F5F8 FFFFFF A9AFC6 C4C8DA B4B8CC D0D5E3 EAECF2 B2B7CC C4C8DA 3760BF 52629E 848CB5 2E7DE9 FFFFFF 8C6C3E F52A65 007197",
             "E1E2E7 3760BF 3760BF E1E2E7 B7C1E3 B4B5B9 F52A65 587539 8C6C3E 2E7DE9 9854F1 007197 6172B0 A1A6C5 FF4774 5C8524 A27629 358AFF A463FF 007EA8 3760BF"),
            (.gruvboxLight,
             "FBF1C7 F2E5BC F9F5D7 FFFDF2 B8A688 D5C4A1 BDAE93 EBDBB2 F6EED5 BDAE93 D5C4A1 3C3836 665C54 928374 AF3A03 FFFFFF B57614 CC241D 076678",
             "FBF1C7 3C3836 3C3836 FBF1C7 D5C4A1 FBF1C7 CC241D 98971A D79921 458588 B16286 689D6A 7C6F64 928374 9D0006 79740E B57614 076678 8F3F71 427B58 3C3836"),
            (.solarizedLight,
             "FDF6E3 EEE8D5 FDF9EE FFFFFF C4BA9E E0D8C0 D3CAB1 EEE8D5 F7F5EC D3CAB1 E4DCC4 586E75 657B83 93A1A1 268BD2 FFFFFF B58900 DC322F 2AA198",
             "FDF6E3 657B83 657B83 FDF6E3 E4DCC4 073642 DC322F 859900 B58900 268BD2 D33682 2AA198 EEE8D5 93A1A1 CB4B16 586E75 657B83 839496 6C71C4 93A1A1 FDF6E3"),
            (.runner,
             "1C1D23 24262D 2D2F38 363842 484B58 2B2D36 393C47 15161A 24262D 30323A 363842 DCDCE0 9A9BA5 636570 00FF9C 001F10 FFB020 FF4D6D 39E5FF",
             "1C1D23 DCDCE0 00FF9C 1C1D23 3B3E49 1C1D23 FF4D6D 00FF9C FFB020 61AFEF C792EA 39E5FF DCDCE0 5A5C66 FF7B8E 5FFFB8 FFCB6B 82AAFF C792EA 89DDFF FFFFFF"),
            (.catppuccinMocha,
             "1E1E2E 313244 45475A 45475A 5C5F77 45475A 585B70 181825 313244 36364C 585B70 CDD6F4 A6ADC8 6C7086 CBA6F7 1E1E2E F9E2AF F38BA8 74C7EC",
             "1E1E2E CDD6F4 F5E0DC 1E1E2E 585B70 45475A F38BA8 A6E3A1 F9E2AF 89B4FA F5C2E7 94E2D5 BAC2DE 585B70 F38BA8 A6E3A1 F9E2AF 89B4FA F5C2E7 94E2D5 A6ADC8"),
            (.rosePineMoon,
             "232136 2A273F 393552 3E3A59 56526E 393552 56526E 1B192B 2A273F 393552 44415A E0DEF4 908CAA 6E6A86 EA9A97 232136 F6C177 EB6F92 9CCFD8",
             "232136 E0DEF4 E0DEF4 232136 44415A 393552 EB6F92 3E8FB0 F6C177 9CCFD8 C4A7E7 EA9A97 E0DEF4 6E6A86 EB6F92 3E8FB0 F6C177 9CCFD8 C4A7E7 EA9A97 E0DEF4"),
            (.tokyoNight,
             "1A1B26 24283B 2F3549 333952 474F72 292E42 3B4261 13151F 24283B 323750 3B4261 C0CAF5 A9B1D6 565F89 7AA2F7 1A1B26 E0AF68 F7768E 7DCFFF",
             "1A1B26 C0CAF5 C0CAF5 1A1B26 283457 15161E F7768E 9ECE6A E0AF68 7AA2F7 BB9AF7 7DCFFF A9B1D6 414868 FF899D 9FE044 FABA4A 8DB0FF C7A9FF A4DAFF C0CAF5"),
            (.gruvboxDark,
             "282828 32302F 3C3836 49433F 625850 3C3836 504945 1D2021 32302F 433E3C 504945 EBDBB2 BDAE93 928374 FE8019 282828 FABD2F FB4934 83A598",
             "282828 EBDBB2 EBDBB2 282828 504945 282828 CC241D 98971A D79921 458588 B16286 689D6A A89984 928374 FB4934 B8BB26 FABD2F 83A598 D3869B 8EC07C EBDBB2"),
            (.solarizedDark,
             "002B36 073642 0E4552 093B46 1D5F6F 0E4552 165361 002029 073642 124856 165363 93A1A1 839496 586E75 268BD2 FFFFFF B58900 DC322F 2AA198",
             "002B36 839496 839496 002B36 0E4552 073642 DC322F 859900 B58900 268BD2 D33682 2AA198 EEE8D5 586E75 CB4B16 586E75 657B83 839496 6C71C4 93A1A1 FDF6E3"),
        ]
        #expect(expected.map(\.0) == light + dark)
        for (theme, ui, terminal) in expected {
            let p = theme.ui
            let tokens = [
                p.background, p.panel, p.raised, p.segment, p.segmentBorder, p.line, p.lineStrong,
                p.sidebar, p.sidebarSelected, p.sidebarSelectedBorder, p.surfaceSelected,
                p.text, p.secondary, p.muted, p.accent, p.accentInk, p.warning, p.danger, p.info,
            ]
            #expect(tokens.map { String(format: "%06X", $0) }.joined(separator: " ") == ui, "\(theme)")
            let hex = terminal.split(separator: " ").map(String.init)
            let config = TerminalConfiguration { builder in
                builder.withBackground(hex[0])
                builder.withForeground(hex[1])
                builder.withCursorColor(hex[2])
                builder.withCursorText(hex[3])
                builder.withSelectionBackground(hex[4])
                for (index, color) in hex.dropFirst(5).enumerated() {
                    builder.withPalette(index, color: "#" + color)
                }
            }
            #expect(theme.ghosttyConfiguration == config, "\(theme)")
            #expect(theme.ghosttyTheme.light == config && theme.ghosttyTheme.dark == config)
            let range = theme == .gruvboxLight || theme == .gruvboxDark ? 14...18 : 6...10
            #expect(theme.previewColors.map { String(format: "%06X", $0) } == Array(hex[range]))
        }
        #expect(TerminalThemeID.runnerLight.previewColors == [0xA8566D, 0x235F77, 0xC47D18, 0x48818C, 0x7E6996])
        for notice in ["Runner Light", "Catppuccin Latte", "Rosé Pine Dawn", "Tokyo Night Day", "Gruvbox Light", "Solarized Light", "Catppuccin", "Rosé Pine", "Tokyo Night", "Gruvbox", "Solarized"] {
            #expect(TerminalLicenses.text.contains(notice))
        }
    }

    @Test func lineHeightMapsToAdjustCellHeightAndClampsToRange() throws {
        let baseConfig = TerminalConfiguration()
            .windowPaddingX(0)
            .windowPaddingY(0)
            .custom("window-padding-balance", "false")
            .custom("clipboard-read", "deny")
            .custom("clipboard-write", "deny")
            .custom("scroll-to-bottom", "keystroke")
            .fontFamily("JetBrains Mono")
            .fontFamily(TerminalFonts.cjkFallbackFamily())
        let cases: [(Double, String, String)] = [
            (0.8, "1.0", "0%"),
            (1.0, "1.0", "0%"),
            (1.1, "1.1", "10%"),
            (1.2, "1.2", "20%"),
            (1.4, "1.4", "40%"),
            (1.6, "1.6", "60%"),
            (2.0, "1.6", "60%"),
        ]
        for (input, formatted, adjust) in cases {
            var prefs = TerminalPreferences()
            prefs.setLineHeight(input)
            #expect(prefs.formattedLineHeight == formatted)
            #expect(prefs.adjustCellHeightValue == adjust)
            let expected = baseConfig
                .custom("adjust-cell-height", adjust)
                .cursorStyle(.block)
                .cursorStyleBlink(false)
            #expect(GhosttyRuntime.makeConfiguration(for: prefs) == expected)
        }
    }

    @Test func fontDiscoveryAndMissingFamilyFallback() {
        #expect(TerminalFonts.isFamilyAvailable(TerminalPreferences.defaultFontFamily))
        #expect(TerminalFonts.isFamilyAvailable("Menlo"))
        #expect(TerminalFonts.isFamilyAvailable("Courier New"))
        #expect(!TerminalFonts.isFamilyAvailable("MissingCustomFontXYZ"))
        #expect(TerminalFonts.resolvedGhosttyFamily(for: "Menlo") == "Menlo")
        #expect(TerminalFonts.resolvedGhosttyFamily(for: "MissingCustomFontXYZ") == "JetBrains Mono")
        #expect(TerminalFonts.resolvedGhosttyFamily(for: "   ") == "JetBrains Mono")

        let jetBrainsPreview = TerminalFonts.previewUIFont(for: TerminalPreferences.defaultFontFamily, size: 12)
        #expect(jetBrainsPreview.fontName == "JetBrainsMono-Regular")
        let fallbackPreview = TerminalFonts.previewUIFont(for: "MissingCustomFontXYZ", size: 12)
        #expect(fallbackPreview.fontName == "JetBrainsMono-Regular")
        let menloPreview = TerminalFonts.previewUIFont(for: "Menlo", size: 12)
        #expect(menloPreview.familyName == "Menlo")

        let row10 = TerminalFonts.previewRowHeight(for: TerminalPreferences.defaultFontFamily, size: 12, lineHeight: 1.0)
        let row12 = TerminalFonts.previewRowHeight(for: TerminalPreferences.defaultFontFamily, size: 12, lineHeight: 1.2)
        let row16 = TerminalFonts.previewRowHeight(for: TerminalPreferences.defaultFontFamily, size: 12, lineHeight: 1.6)
        #expect(abs(row10 - jetBrainsPreview.lineHeight) < 0.01)
        #expect(abs(row12 - row10 * 1.2) < 0.01)
        #expect(abs(row16 - row10 * 1.6) < 0.01)

        let discoveredOnSim = TerminalFonts.systemMonospacedFamilies()
        #expect(!discoveredOnSim.contains(TerminalPreferences.defaultFontFamily))
        #expect(discoveredOnSim.contains("Menlo"))
        #expect(discoveredOnSim.contains("Courier New"))
        // Empirically verified on iOS Simulator: CoreText/Ghostty cannot load "SF Mono" by family name.
        #expect(!TerminalFonts.isFamilyAvailable(TerminalFonts.sfMonoFamily))
        #expect(!discoveredOnSim.contains(TerminalFonts.sfMonoFamily))

        let withMockedSFMono = TerminalFonts.systemMonospacedFamilies(isAvailable: { $0 == TerminalFonts.sfMonoFamily || TerminalFonts.isFamilyAvailable($0) })
        #expect(withMockedSFMono.first == TerminalFonts.sfMonoFamily)

        var prefs = TerminalPreferences()
        prefs.addInstalledFont("RemovedCustomMono")
        let entries = TerminalFonts.onDeviceEntries(
            preferences: prefs,
            systemFamilies: ["Menlo", "Courier New"],
            isAvailable: { family in family == "Menlo" || family == "Courier New" }
        )
        #expect(entries.first { $0.family == "Menlo" }?.detail == "Apple")
        let missingEntry = entries.first { $0.family == "RemovedCustomMono" }
        #expect(missingEntry?.detail == "Not installed")
        #expect(missingEntry?.isInstalled == false)

        let installedEntry = TerminalFonts.onDeviceEntries(
            preferences: prefs,
            systemFamilies: ["Menlo"],
            isAvailable: { $0 == "RemovedCustomMono" || $0 == "Menlo" }
        ).first { $0.family == "RemovedCustomMono" }
        #expect(installedEntry?.detail == "Installed by you")
        #expect(installedEntry?.isInstalled == true)
    }

    @Test func cjkFallbackSelectsPingFangVariantByPreferredLanguagesAndJetBrainsFacesRegister() {
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hans-CN"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hans-SG"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-CN"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hans-HK"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hant-TW"]) == "PingFang TC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hant"]) == "PingFang TC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-TW"]) == "PingFang TC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hant-US"]) == "PingFang TC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hant-HK"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-Hant-MO"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-HK"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh-MO"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh_Hant_TW"]) == "PingFang TC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["ZH_HK"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["zh_mo"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["en-US", "zh-Hant-TW"]) == "PingFang TC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["en-US", "zh-Hant-HK"]) == "PingFang HK")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["en-US", "zh-Hans-CN", "zh-Hant-TW"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["en-US"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["ja-JP", "en-US"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: ["ko-KR"]) == "PingFang SC")
        #expect(TerminalFonts.cjkFallbackFamily(preferredLanguages: []) == "PingFang SC")

        #expect(TerminalFonts.ghosttyFamilies(for: "JetBrains Mono", preferredLanguages: ["zh-Hans-CN"]) == ["JetBrains Mono", "PingFang SC"])
        #expect(TerminalFonts.ghosttyFamilies(for: "Menlo", preferredLanguages: ["zh-Hant-TW"]) == ["Menlo", "PingFang TC"])
        #expect(TerminalFonts.ghosttyFamilies(for: "Courier New", preferredLanguages: ["zh-HK"]) == ["Courier New", "PingFang HK"])
        #expect(TerminalFonts.ghosttyFamilies(for: "MissingCustomFontXYZ", preferredLanguages: ["zh-MO"]) == ["JetBrains Mono", "PingFang HK"])
        #expect(TerminalFonts.ghosttyFamilies(for: "PingFang SC", preferredLanguages: ["en-US"], isAvailable: { _ in true }) == ["PingFang SC"])

        let tcLines = GhosttyRuntime.makeConfiguration(for: TerminalPreferences(fontFamily: "Menlo"), preferredLanguages: ["zh-Hant-TW"]).rendered
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("font-family = ") }
        #expect(tcLines == ["font-family = Menlo", "font-family = PingFang TC"])

        let hkLines = GhosttyRuntime.makeConfiguration(for: TerminalPreferences(), preferredLanguages: ["zh-Hant-HK"]).rendered
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("font-family = ") }
        #expect(hkLines == ["font-family = JetBrains Mono", "font-family = PingFang HK"])

        // Verify all four static JetBrains Mono faces and Apple PingFang CJK families register cleanly in CoreText.
        let jbDescriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: TerminalPreferences.defaultFontFamily] as CFDictionary)
        let jbMatches = (CTFontDescriptorCreateMatchingFontDescriptors(jbDescriptor, nil) as? [CTFontDescriptor]) ?? []
        let jbPostScriptNames = Set(jbMatches.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String })
        #expect(jbPostScriptNames.contains("JetBrainsMono-Regular"))
        #expect(jbPostScriptNames.contains("JetBrainsMono-Bold"))
        #expect(jbPostScriptNames.contains("JetBrainsMono-Italic"))
        #expect(jbPostScriptNames.contains("JetBrainsMono-BoldItalic"))

        for cjkFamily in [
            TerminalFonts.simplifiedChineseFallbackFamily,
            TerminalFonts.traditionalChineseFallbackFamily,
            TerminalFonts.hongKongChineseFallbackFamily,
        ] {
            #expect(TerminalFonts.isFamilyAvailable(cjkFamily))
            let desc = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: cjkFamily] as CFDictionary)
            let matches = (CTFontDescriptorCreateMatchingFontDescriptors(desc, nil) as? [CTFontDescriptor]) ?? []
            let styles = Set(matches.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontStyleNameAttribute) as? String })
            #expect(styles.contains("Regular"))
            #expect(styles.contains("Semibold"))
        }
    }

    @Test func keyRowEditorRespectsCapOrderAgentShellSeparationResetAndChrome() {
        var prefs = TerminalPreferences()
        #expect(TerminalKeyRole.allCases.count == 14)
        #expect(prefs.keyRow(shell: false) == TerminalKeyRole.defaultAgentKeys)
        #expect(prefs.keyRow(shell: true) == TerminalKeyRole.defaultShellKeys)

        // Adding while at cap (6) does nothing.
        prefs.addKey(.tilde, shell: false)
        #expect(prefs.keyRow(shell: false) == TerminalKeyRole.defaultAgentKeys)

        // Removing shrinks below 6 without affecting shells, and availableKeys updates.
        prefs.removeKey(.returnKey, shell: false)
        #expect(prefs.keyRow(shell: false) == [.escape, .controlC, .control, .tab, .paste])
        #expect(prefs.availableKeys(shell: false).contains(.returnKey))
        #expect(prefs.keyRow(shell: true) == TerminalKeyRole.defaultShellKeys)

        // Adding another key up to 6 places it at the end; duplicate adds are ignored.
        prefs.addKey(.tilde, shell: false)
        prefs.addKey(.tilde, shell: false)
        #expect(prefs.keyRow(shell: false) == [.escape, .controlC, .control, .tab, .paste, .tilde])

        // Reordering updates the active row while keeping the other mode intact.
        prefs.moveKeys(shell: false, from: IndexSet(integer: 5), to: 0)
        #expect(prefs.keyRow(shell: false) == [.tilde, .escape, .controlC, .control, .tab, .paste])
        #expect(prefs.keyRow(shell: true) == TerminalKeyRole.defaultShellKeys)

        // Shell edits affect only shells, and zero-key rows are allowed.
        for key in prefs.keyRow(shell: true) {
            prefs.removeKey(key, shell: true)
        }
        #expect(prefs.keyRow(shell: true).isEmpty)
        prefs.addKey(.slash, shell: true)
        #expect(prefs.keyRow(shell: true) == [.slash])
        #expect(prefs.keyRow(shell: false).count == 6)

        // Reset restores both rows to spec 25 defaults.
        prefs.resetKeyRows()
        #expect(prefs.keyRow(shell: false) == TerminalKeyRole.defaultAgentKeys)
        #expect(prefs.keyRow(shell: true) == TerminalKeyRole.defaultShellKeys)

        // Live role mapping checks for Draft/modifiers/input actions.
        #expect(TerminalKeyRole.control.isModifier)
        #expect(TerminalKeyRole.alt.isModifier)
        #expect(TerminalKeyRole.paste.liveSymbolName == "doc.on.clipboard")
        #expect(TerminalKeyRole.returnKey.liveSymbolName == "return")
        #expect(TerminalKeyRole.returnKey.inputKey == .enter)
        #expect(TerminalKeyRole.tilde.inputKey == .text("~"))
        #expect(TerminalKeyRole.shiftTab.inputKey == .backtab)

        var input = TerminalInputState()
        let navigation = TerminalKeyLayer.main
        let modifiers = TerminalInputModifiers()
        let chrome = TerminalKeyboardChrome(
            shell: false,
            customKeys: prefs.keyRow(shell: false),
            input: input,
            keysEnabled: true,
            navigation: .constant(navigation),
            modifiers: .constant(modifiers),
            onPencil: {},
            onLive: {},
            onToggleKeyboard: {},
            onKey: { _ in },
            onPaste: { _ in }
        )
        #expect(chrome.customKeys == TerminalKeyRole.defaultAgentKeys)
        input.openDraft()
        #expect(input.drafting)
    }

    @Test func typingDefaultAndKeyboardOnOpenGovernInitialSessionState() {
        var draftClosed = TerminalInputState()
        draftClosed.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: false, ready: true),
            carried: nil,
            typingDefault: .draft,
            keyboardOnOpen: false
        )
        #expect(draftClosed.drafting)
        #expect(!draftClosed.draftFocused)
        #expect(!draftClosed.keyboardVisible)
        #expect(!draftClosed.typing)
        #expect(!draftClosed.opensKeyboard(carried: nil, defaultOpen: false))

        // Switching to a second split pane with carried = false keeps Draft open and keyboard down.
        var secondDraftPane = TerminalInputState()
        secondDraftPane.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: false, ready: true),
            carried: draftClosed.typing,
            typingDefault: .draft,
            keyboardOnOpen: false
        )
        #expect(secondDraftPane.drafting)
        #expect(!secondDraftPane.draftFocused)
        #expect(!secondDraftPane.keyboardVisible)
        #expect(!secondDraftPane.typing)

        // Focusing and resigning the compose editor updates typing cleanly without leaving Draft mode.
        secondDraftPane.draftFocusChanged(true)
        #expect(secondDraftPane.draftFocused)
        #expect(secondDraftPane.typing)
        secondDraftPane.draftFocusChanged(false)
        #expect(!secondDraftPane.draftFocused)
        #expect(!secondDraftPane.typing)

        var draftWithKeyboard = TerminalInputState()
        draftWithKeyboard.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: false, ready: true),
            carried: nil,
            typingDefault: .draft,
            keyboardOnOpen: true
        )
        #expect(draftWithKeyboard.drafting)
        #expect(draftWithKeyboard.draftFocused)
        #expect(draftWithKeyboard.typing)
        #expect(draftWithKeyboard.opensKeyboard(carried: nil, defaultOpen: true))

        // Stopped -> resumed ignores stale carried keyboard state across Draft and Live defaults.
        var resumedDraftClosed = TerminalInputState()
        resumedDraftClosed.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: true, ready: false),
            carried: true,
            typingDefault: .draft,
            keyboardOnOpen: false
        )
        resumedDraftClosed.gateChanged(
            from: .init(stopped: true, ready: false),
            to: .init(stopped: false, ready: false),
            carried: true,
            typingDefault: .draft,
            keyboardOnOpen: false
        )
        #expect(!resumedDraftClosed.opensKeyboard(carried: true, defaultOpen: false))
        resumedDraftClosed.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: false, ready: true),
            carried: true,
            typingDefault: .draft,
            keyboardOnOpen: false
        )
        #expect(resumedDraftClosed.drafting)
        #expect(!resumedDraftClosed.draftFocused)
        #expect(!resumedDraftClosed.typing)

        var resumedDraftOpen = TerminalInputState()
        resumedDraftOpen.gateChanged(
            from: .init(stopped: true, ready: false),
            to: .init(stopped: false, ready: true),
            carried: false,
            typingDefault: .draft,
            keyboardOnOpen: true
        )
        #expect(resumedDraftOpen.drafting)
        #expect(resumedDraftOpen.draftFocused)
        #expect(resumedDraftOpen.typing)

        var liveWithKeyboard = TerminalInputState()
        liveWithKeyboard.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: false, ready: true),
            carried: nil,
            typingDefault: .live,
            keyboardOnOpen: true
        )
        #expect(!liveWithKeyboard.drafting)
        #expect(liveWithKeyboard.keyboardVisible)

        // Switching away and back does not override user closing the keyboard while still open.
        liveWithKeyboard.toggleKeyboard()
        #expect(!liveWithKeyboard.keyboardVisible)
        liveWithKeyboard.sessionCanInput(carried: nil, typingDefault: .live, keyboardOnOpen: true)
        #expect(!liveWithKeyboard.keyboardVisible)

        // Entering Draft from an open live keyboard then losing compose focus clears typing;
        // explicit return to Live (Cancel/Live) brings back Live with keyboardVisible.
        var liveToDraft = TerminalInputState()
        liveToDraft.sessionCanInput(carried: nil, typingDefault: .live, keyboardOnOpen: true)
        #expect(liveToDraft.keyboardVisible && liveToDraft.typing)
        liveToDraft.openDraft()
        #expect(liveToDraft.drafting && liveToDraft.draftFocused && !liveToDraft.keyboardVisible && liveToDraft.typing)
        liveToDraft.focusChanged(false)
        #expect(liveToDraft.drafting && liveToDraft.typing)
        liveToDraft.draftFocusChanged(false)
        #expect(liveToDraft.drafting && !liveToDraft.draftFocused && !liveToDraft.typing)
        liveToDraft.typeLive()
        #expect(!liveToDraft.drafting && liveToDraft.keyboardVisible && liveToDraft.typing)
        liveToDraft.openDraft()
        liveToDraft.draftSent(typingDefault: .live)
        #expect(!liveToDraft.drafting && !liveToDraft.draftFocused && !liveToDraft.keyboardVisible && !liveToDraft.typing)
        liveToDraft.openDraft()
        liveToDraft.draftSent(typingDefault: .draft)
        #expect(liveToDraft.drafting && !liveToDraft.draftFocused && !liveToDraft.keyboardVisible && !liveToDraft.typing)

        // Split pane with carried keyboard state preserves carried typing mode over Draft default.
        var carriedSplit = TerminalInputState()
        carriedSplit.gateChanged(
            from: .init(stopped: false, ready: false),
            to: .init(stopped: false, ready: true),
            carried: true,
            typingDefault: .draft,
            keyboardOnOpen: false
        )
        #expect(!carriedSplit.drafting)
        #expect(carriedSplit.keyboardVisible)
    }

    @Test func keepAwakeTracksSessionsBackgroundingAndPreferenceToggleOnHosts() {
        let suite = "RunnerKeepAwake.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var events: [Bool] = []
        let store = Hosts(
            defaults: defaults,
            keychain: KeychainStore(service: suite),
            idleTimerHandler: { events.append($0) }
        )

        let firstSession = UUID()
        let secondSession = UUID()
        #expect(!store.keepAwake.isIdleTimerDisabled)
        #expect(events.isEmpty)

        store.keepAwake.enterSession(firstSession)
        #expect(store.keepAwake.isIdleTimerDisabled)
        #expect(events == [true])

        // Entering a second overlapping session stays enabled without duplicate calls.
        store.keepAwake.enterSession(secondSession)
        #expect(events == [true])

        // Leaving one session keeps awake active until the last visible session leaves.
        store.keepAwake.leaveSession(firstSession)
        #expect(store.keepAwake.isIdleTimerDisabled)

        // Leaving the app restores iOS control; returning foreground re-enables.
        store.keepAwake.setAppActive(false)
        #expect(!store.keepAwake.isIdleTimerDisabled)
        store.keepAwake.setAppActive(true)
        #expect(store.keepAwake.isIdleTimerDisabled)

        // Turning Keep awake off restores iOS control immediately; turning back on re-enables.
        store.preferences.keepAwake = false
        #expect(!store.keepAwake.isIdleTimerDisabled)
        store.preferences.keepAwake = true
        #expect(store.keepAwake.isIdleTimerDisabled)

        store.keepAwake.leaveSession(secondSession)
        #expect(!store.keepAwake.isIdleTimerDisabled)
        #expect(events == [true, false, true, false, true, false])
    }

    @Test func keyRowDragReorderUsesMeasuredFramesWithoutStrideDriftOrOscillation() {
        let uniformKeys = TerminalKeyRole.defaultAgentKeys
        var uniformFrames: [TerminalKeyRole: CGRect] = [:]
        for (index, key) in uniformKeys.enumerated() {
            uniformFrames[key] = CGRect(x: 0, y: CGFloat(index) * 57, width: 320, height: 56)
        }
        let firstDrag = KeyRowDragGeometry(role: uniformKeys[0], activeKeys: uniformKeys, frames: uniformFrames)!
        #expect(firstDrag.separator == 1)

        var keys = uniformKeys
        for translation in stride(from: CGFloat(10), through: CGFloat(300), by: 15) {
            let step = firstDrag.update(keys: keys, draggedRole: .escape, translation: translation)!
            let currentIndex = keys.firstIndex(of: .escape)!
            if step.targetIndex != currentIndex {
                keys.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: step.destinationOffset)
                let postSwap = firstDrag.update(keys: keys, draggedRole: .escape, translation: translation)!
                #expect(postSwap.targetIndex == step.targetIndex)
            }
            let updatedSlot = firstDrag.slotFrames(for: keys)[keys.firstIndex(of: .escape)!]
            #expect(abs((updatedSlot.minY + step.translationOffset) - (firstDrag.originMinY + translation)) < 0.001)
        }
        #expect(keys.last == .escape)

        // Reverse drag from bottom back to top on 57pt rows.
        let reverseFrames = Dictionary(uniqueKeysWithValues: keys.enumerated().map {
            ($0.element, CGRect(x: 0, y: CGFloat($0.offset) * 57, width: 320, height: 56))
        })
        let reverseDrag = KeyRowDragGeometry(role: .escape, activeKeys: keys, frames: reverseFrames)!
        for translation in stride(from: CGFloat(-10), through: CGFloat(-300), by: -15) {
            let step = reverseDrag.update(keys: keys, draggedRole: .escape, translation: translation)!
            let currentIndex = keys.firstIndex(of: .escape)!
            if step.targetIndex != currentIndex {
                keys.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: step.destinationOffset)
                let postSwap = reverseDrag.update(keys: keys, draggedRole: .escape, translation: translation)!
                #expect(postSwap.targetIndex == step.targetIndex)
            }
        }
        #expect(keys.first == .escape)

        // Unequal wrapped Accessibility row heights top-to-bottom and back without drift or oscillation.
        let wrappedHeights: [TerminalKeyRole: CGFloat] = [
            .escape: 56,
            .controlC: 98,
            .control: 62,
            .tab: 114,
            .paste: 56,
            .returnKey: 78,
        ]
        var wrappedFrames: [TerminalKeyRole: CGRect] = [:]
        var y: CGFloat = 0
        for key in uniformKeys {
            let h = wrappedHeights[key]!
            wrappedFrames[key] = CGRect(x: 0, y: y, width: 320, height: h)
            y += h + 1
        }
        let wrappedDown = KeyRowDragGeometry(role: .escape, activeKeys: uniformKeys, frames: wrappedFrames)!
        var wrappedKeys = uniformKeys
        for translation in stride(from: CGFloat(12), through: CGFloat(430), by: 12) {
            let step = wrappedDown.update(keys: wrappedKeys, draggedRole: .escape, translation: translation)!
            let currentIndex = wrappedKeys.firstIndex(of: .escape)!
            if step.targetIndex != currentIndex {
                wrappedKeys.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: step.destinationOffset)
                let postSwap = wrappedDown.update(keys: wrappedKeys, draggedRole: .escape, translation: translation)!
                #expect(postSwap.targetIndex == step.targetIndex)
            }
            let updatedSlot = wrappedDown.slotFrames(for: wrappedKeys)[wrappedKeys.firstIndex(of: .escape)!]
            #expect(abs((updatedSlot.minY + step.translationOffset) - (wrappedDown.originMinY + translation)) < 0.001)
        }
        #expect(wrappedKeys.last == .escape)

        var backFrames: [TerminalKeyRole: CGRect] = [:]
        y = 0
        for key in wrappedKeys {
            let h = wrappedHeights[key]!
            backFrames[key] = CGRect(x: 0, y: y, width: 320, height: h)
            y += h + 1
        }
        let wrappedUp = KeyRowDragGeometry(role: .escape, activeKeys: wrappedKeys, frames: backFrames)!
        for translation in stride(from: CGFloat(-12), through: CGFloat(-430), by: -12) {
            let step = wrappedUp.update(keys: wrappedKeys, draggedRole: .escape, translation: translation)!
            let currentIndex = wrappedKeys.firstIndex(of: .escape)!
            if step.targetIndex != currentIndex {
                wrappedKeys.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: step.destinationOffset)
                let postSwap = wrappedUp.update(keys: wrappedKeys, draggedRole: .escape, translation: translation)!
                #expect(postSwap.targetIndex == step.targetIndex)
            }
        }
        #expect(wrappedKeys == uniformKeys)
    }

    @Test func pinchFontSizeComputationClampsAndIgnoresInvalidScale() {
        #expect(GhosttyViewport.pinchedFontSize(from: 12, scale: 1.5) == 18)
        #expect(GhosttyViewport.pinchedFontSize(from: 12, scale: 3.0) == 20)
        #expect(GhosttyViewport.pinchedFontSize(from: 12, scale: 0.4) == 10)
        #expect(GhosttyViewport.pinchedFontSize(from: 14, scale: .nan) == 14)
        #expect(GhosttyViewport.pinchedFontSize(from: 14, scale: 0) == 14)
    }

    @Test func settingsViewLanguageRowFollowsTerminalShowsDetailAndPushesInAppLanguageScreen() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let suite = "SettingsLanguageRow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        func findA11y(identifier: String, in root: AnyObject) -> NSObject? {
            if let obj = root as? NSObject,
               let id = obj.value(forKey: "accessibilityIdentifier") as? String,
               id == identifier {
                return obj
            }
            if let obj = root as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        if let found = findA11y(identifier: identifier, in: child as AnyObject) { return found }
                    }
                } else {
                    let count = obj.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for idx in 0..<count {
                            if let child = obj.accessibilityElement(at: idx),
                               let found = findA11y(identifier: identifier, in: child as AnyObject) {
                                return found
                            }
                        }
                    }
                }
            }
            if let view = root as? UIView {
                for sub in view.subviews {
                    if let found = findA11y(identifier: identifier, in: sub) { return found }
                }
            }
            return nil
        }

        func frame(of element: NSObject) -> CGRect {
            if let view = element as? UIView {
                return view.convert(view.bounds, to: window)
            }
            return element.accessibilityFrame
        }

        func pumpMainRunLoop(rounds: Int = 6) {
            for _ in 0..<rounds {
                window.setNeedsLayout()
                window.layoutIfNeeded()
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
            }
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        func waitFor(_ predicate: () -> Bool) -> Bool {
            for _ in 0..<40 {
                pumpMainRunLoop(rounds: 1)
                if predicate() { return true }
            }
            return predicate()
        }

        struct SettingsNavHarness: View {
            @Environment(Hosts.self) private var store
            let fixedLocale: Locale?

            var body: some View {
                @Bindable var store = store
                NavigationStack(path: $store.path) {
                    SettingsView()
                        .navigationDestination(for: AppDestination.self) { destination in
                            if case .settingsPage(let page) = destination {
                                SettingsDetailView(page: page)
                            }
                        }
                }
                .environment(\.locale, fixedLocale ?? store.effectiveLocale)
            }
        }

        let scenarios: [(identifier: String, language: AppLanguage, expectedTitle: String, expectedDetail: String, expectedTerminal: String, textSize: UITextSizePreset)] = [
            ("en", .system, "Language", "System · English", "Terminal", .default),
            ("zh-Hans", .system, "语言", "跟随系统 · 简体中文", "终端", .extraLarge),
            ("zh-Hant", .system, "Language", "System · English", "Terminal", .default),
            ("en", .english, "Language", "English", "Terminal", .default),
            ("zh-Hans", .simplifiedChinese, "语言", "简体中文", "终端", .default),
        ]

        for scenario in scenarios {
            let locale = Locale(identifier: scenario.identifier)
            var openedURLs: [URL] = []
            let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
            store.language = scenario.language

            try AppLocale.$override.withValue(locale) {
                window.rootViewController = UIHostingController(
                    rootView: SettingsNavHarness(fixedLocale: locale)
                        .environment(store)
                        .environment(\.uiTextSize, scenario.textSize)
                        .environment(\.openURL, OpenURLAction { url in
                            openedURLs.append(url)
                            return .handled
                        })
                )

                #expect(waitFor {
                    findA11y(identifier: "settings.computers", in: window) != nil
                        && findA11y(identifier: "settings.appearance", in: window) != nil
                        && findA11y(identifier: "settings.terminal", in: window) != nil
                        && findA11y(identifier: "settings.language", in: window) != nil
                        && findA11y(identifier: "settings.about", in: window) != nil
                        && findA11y(identifier: "settings.help", in: window) != nil
                }, "Expected all Settings rows in \(scenario.identifier) / \(scenario.language.rawValue)")

                let computers = try #require(findA11y(identifier: "settings.computers", in: window))
                let appearance = try #require(findA11y(identifier: "settings.appearance", in: window))
                let terminal = try #require(findA11y(identifier: "settings.terminal", in: window))
                let language = try #require(findA11y(identifier: "settings.language", in: window))
                let about = try #require(findA11y(identifier: "settings.about", in: window))
                let help = try #require(findA11y(identifier: "settings.help", in: window))

                let computersFrame = frame(of: computers)
                let appearanceFrame = frame(of: appearance)
                let terminalFrame = frame(of: terminal)
                let languageFrame = frame(of: language)
                let aboutFrame = frame(of: about)
                let helpFrame = frame(of: help)

                // Exact order: Computers -> Appearance -> Terminal -> Language (same panel), then About -> Help.
                #expect(computersFrame.maxY <= appearanceFrame.minY + 1)
                #expect(appearanceFrame.maxY <= terminalFrame.minY + 1)
                #expect(terminalFrame.maxY <= languageFrame.minY + 1)
                let terminalToLanguageGap = languageFrame.minY - terminalFrame.maxY
                let languageToAboutGap = aboutFrame.minY - languageFrame.maxY
                #expect(terminalToLanguageGap >= -1 && terminalToLanguageGap <= 3, "Language should sit directly below Terminal inside the middle panel, gap=\(terminalToLanguageGap)")
                #expect(languageToAboutGap >= 14, "Language should sit above the 18 pt gap before About, gap=\(languageToAboutGap)")
                #expect(aboutFrame.maxY <= helpFrame.minY + 1)

                // No horizontal clipping at 375 pt.
                #expect(languageFrame.minX >= 0 && languageFrame.maxX <= 375.5)
                #expect(languageFrame.height >= 55)

                let terminalLabel = terminal.accessibilityLabel ?? ""
                let languageLabel = language.accessibilityLabel ?? ""
                #expect(terminalLabel.contains(scenario.expectedTerminal), "Expected '\(scenario.expectedTerminal)' in '\(terminalLabel)'")
                #expect(languageLabel.contains(scenario.expectedTitle), "Expected '\(scenario.expectedTitle)' in '\(languageLabel)'")
                #expect(languageLabel.contains(scenario.expectedDetail), "Expected '\(scenario.expectedDetail)' in '\(languageLabel)'")

                // Tapping Language pushes the in-app Language screen instead of opening iOS Settings.
                #expect(language.accessibilityActivate())
                #expect(waitFor {
                    store.path == [.settingsPage(.language)]
                        && findA11y(identifier: "settings.language.system", in: window) != nil
                        && findA11y(identifier: "settings.language.en", in: window) != nil
                        && findA11y(identifier: "settings.language.zhHans", in: window) != nil
                }, "Expected tapping Language row to push LanguageSettingsView")
                #expect(openedURLs.isEmpty)
            }
        }
    }

    @Test func languageSettingsViewSelectionIdentifiersLiveSwitchingAndPersistence() throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let suite = "LanguagePickerLive.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        func findA11y(identifier: String, in root: AnyObject) -> NSObject? {
            if let obj = root as? NSObject,
               let id = obj.value(forKey: "accessibilityIdentifier") as? String,
               id == identifier {
                return obj
            }
            if let obj = root as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        if let found = findA11y(identifier: identifier, in: child as AnyObject) { return found }
                    }
                } else {
                    let count = obj.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for idx in 0..<count {
                            if let child = obj.accessibilityElement(at: idx),
                               let found = findA11y(identifier: identifier, in: child as AnyObject) {
                                return found
                            }
                        }
                    }
                }
            }
            if let view = root as? UIView {
                for sub in view.subviews {
                    if let found = findA11y(identifier: identifier, in: sub) { return found }
                }
            }
            return nil
        }

        func collectLabels(in root: AnyObject) -> [String] {
            var labels: [String] = []
            func walk(_ node: AnyObject) {
                if let obj = node as? NSObject {
                    if let label = obj.accessibilityLabel, !label.isEmpty { labels.append(label) }
                    if let elements = obj.accessibilityElements {
                        for child in elements { walk(child as AnyObject) }
                    } else {
                        let count = obj.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for idx in 0..<count {
                                if let child = obj.accessibilityElement(at: idx) { walk(child as AnyObject) }
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews { walk(sub) }
                }
            }
            walk(root)
            return labels
        }

        func findNavBar(in view: UIView) -> UINavigationBar? {
            if let bar = view as? UINavigationBar { return bar }
            for sub in view.subviews {
                if let found = findNavBar(in: sub) { return found }
            }
            return nil
        }

        func frame(of element: NSObject) -> CGRect {
            if let view = element as? UIView {
                return view.convert(view.bounds, to: window)
            }
            return element.accessibilityFrame
        }

        func pump(rounds: Int = 6) {
            for _ in 0..<rounds {
                window.setNeedsLayout()
                window.layoutIfNeeded()
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
            }
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        struct LiveLanguageHarness: View {
            @Environment(Hosts.self) private var store
            var textSize: UITextSizePreset = .default
            var dynamicType: DynamicTypeSize = .large

            var body: some View {
                @Bindable var store = store
                NavigationStack(path: $store.path) {
                    SettingsView()
                        .navigationDestination(for: AppDestination.self) { destination in
                            if case .settingsPage(let page) = destination {
                                SettingsDetailView(page: page)
                            }
                        }
                }
                .environment(\.locale, store.effectiveLocale)
                .environment(\.uiTextSize, textSize)
                .environment(\.dynamicTypeSize, dynamicType)
            }
        }

        try AppLocale.withIsolatedActiveLocale {
            let systemResolved = AppLocale.systemLanguageDisplayName()
            let systemIsChinese = systemResolved == "简体中文"

            let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite), syncsAppLocale: true)
            store.path = [.settingsPage(.language)]

            window.rootViewController = UIHostingController(rootView: LiveLanguageHarness().environment(store))
            pump(rounds: 10)

            let sysRow = try #require(findA11y(identifier: "settings.language.system", in: window))
            let enRow = try #require(findA11y(identifier: "settings.language.en", in: window))
            let zhRow = try #require(findA11y(identifier: "settings.language.zhHans", in: window))

            // Order, minimum heights, and 375 pt fit.
            let sysFrame = frame(of: sysRow)
            let enFrame = frame(of: enRow)
            let zhFrame = frame(of: zhRow)
            #expect(sysFrame.maxY <= enFrame.minY + 1)
            #expect(enFrame.maxY <= zhFrame.minY + 1)
            for rect in [sysFrame, enFrame, zhFrame] {
                #expect(rect.minX >= 0 && rect.maxX <= 375.5)
                #expect(rect.height >= 55)
            }

            // Initial .system selection reflects the bundle's actual resolved iOS language.
            #expect(sysRow.accessibilityTraits.contains(.selected))
            #expect(!enRow.accessibilityTraits.contains(.selected))
            #expect(!zhRow.accessibilityTraits.contains(.selected))
            #expect((sysRow.accessibilityLabel ?? "").contains(systemIsChinese ? "跟随系统" : "System"))
            #expect((sysRow.accessibilityLabel ?? "").contains(systemIsChinese ? "跟随 iPhone · \(systemResolved)" : "Follows iPhone · \(systemResolved)"))
            #expect((enRow.accessibilityLabel ?? "").contains("English"))
            #expect((enRow.accessibilityLabel ?? "").contains(systemIsChinese ? "英语" : "English"))
            #expect((zhRow.accessibilityLabel ?? "").contains("简体中文"))
            #expect((zhRow.accessibilityLabel ?? "").contains(systemIsChinese ? "简体中文" : "Simplified Chinese"))
            let initialLabels = collectLabels(in: window)
            let expectedInitialHeader = systemIsChinese ? "应用语言" : "App language"
            let expectedInitialNote = systemIsChinese
                ? "立即应用于 Runner 界面。系统提示以及相机或局域网权限弹窗仍跟随 iOS「设置 › App › Runner › 语言」。"
                : "Applies immediately across Runner’s interface. System alerts and camera or local-network prompts still follow iOS Settings › Apps › Runner › Language."
            #expect(initialLabels.contains { $0.localizedCaseInsensitiveContains(expectedInitialHeader) })
            #expect(initialLabels.contains { $0.contains(expectedInitialNote) })
            if let navBar = findNavBar(in: window) {
                #expect(navBar.topItem?.title == (systemIsChinese ? "语言" : "Language"))
            }

            // Tap 简体中文 -> switches immediately without restart.
            #expect(zhRow.accessibilityActivate())
            pump(rounds: 10)
            #expect(store.language == .simplifiedChinese)
            #expect(defaults.string(forKey: "appLanguage.v1") == "zh-Hans")

            let zhSys = try #require(findA11y(identifier: "settings.language.system", in: window))
            let zhEn = try #require(findA11y(identifier: "settings.language.en", in: window))
            let zhCn = try #require(findA11y(identifier: "settings.language.zhHans", in: window))
            #expect(!zhSys.accessibilityTraits.contains(.selected))
            #expect(!zhEn.accessibilityTraits.contains(.selected))
            #expect(zhCn.accessibilityTraits.contains(.selected))
            #expect((zhSys.accessibilityLabel ?? "").contains("跟随系统"))
            #expect((zhSys.accessibilityLabel ?? "").contains("跟随 iPhone · \(systemResolved)"))
            #expect((zhEn.accessibilityLabel ?? "").contains("English"))
            #expect((zhEn.accessibilityLabel ?? "").contains("英语"))
            #expect((zhCn.accessibilityLabel ?? "").contains("简体中文"))
            let zhLabels = collectLabels(in: window)
            #expect(zhLabels.contains { $0.contains("应用语言") })
            #expect(zhLabels.contains { $0.contains("立即应用于 Runner 界面。系统提示以及相机或局域网权限弹窗仍跟随 iOS「设置 › App › Runner › 语言」。") })
            if let navBar = findNavBar(in: window) {
                #expect(navBar.topItem?.title == "语言")
            }

            // Pop back to Settings and confirm Settings rows immediately reflect Simplified Chinese.
            store.path = []
            pump(rounds: 10)
            let settingsLangRow = try #require(findA11y(identifier: "settings.language", in: window))
            #expect((settingsLangRow.accessibilityLabel ?? "").contains("语言"))
            #expect((settingsLangRow.accessibilityLabel ?? "").contains("简体中文"))

            // Push back, test XL + AX1 layout cleanly wraps without clipping, then switch to English and back to System.
            store.path = [.settingsPage(.language)]
            window.rootViewController = UIHostingController(
                rootView: LiveLanguageHarness(textSize: .extraLarge, dynamicType: .accessibility1).environment(store)
            )
            pump(rounds: 10)
            let largeEn = try #require(findA11y(identifier: "settings.language.en", in: window))
            let largeSys = try #require(findA11y(identifier: "settings.language.system", in: window))
            #expect(frame(of: largeSys).maxX <= 375.5 && frame(of: largeEn).maxX <= 375.5)

            #expect(largeEn.accessibilityActivate())
            pump(rounds: 10)
            #expect(store.language == .english)
            #expect(defaults.string(forKey: "appLanguage.v1") == "en")
            let enSysAfter = try #require(findA11y(identifier: "settings.language.system", in: window))
            #expect((enSysAfter.accessibilityLabel ?? "").contains("System"))
            #expect((enSysAfter.accessibilityLabel ?? "").contains("Follows iPhone · \(systemResolved)"))
            let enLabels = collectLabels(in: window)
            #expect(enLabels.contains { $0.localizedCaseInsensitiveContains("App language") })
            #expect(enLabels.contains { $0.contains("Applies immediately across Runner’s interface. System alerts and camera or local-network prompts still follow iOS Settings › Apps › Runner › Language.") })
            if let navBar = findNavBar(in: window) {
                #expect(navBar.topItem?.title == "Language")
            }

            // Reload fresh Hosts to confirm explicit selection persists across relaunch.
            let relaunched = Hosts(defaults: defaults, keychain: KeychainStore(service: suite), syncsAppLocale: true)
            #expect(relaunched.language == .english)

            // Return to System and verify UI matches the bundle's actual resolved iOS language.
            let sysAgain = try #require(findA11y(identifier: "settings.language.system", in: window))
            #expect(sysAgain.accessibilityActivate())
            pump(rounds: 10)
            #expect(store.language == .system)
            #expect(defaults.string(forKey: "appLanguage.v1") == "system")
            #expect(AppLocale.activeLocale == nil)
            if let navBar = findNavBar(in: window) {
                #expect(navBar.topItem?.title == (systemIsChinese ? "语言" : "Language"))
            }
        }
        #expect(AppLocale.activeLocale == nil)
    }
}
