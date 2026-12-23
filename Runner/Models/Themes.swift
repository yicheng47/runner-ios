import Foundation
import GhosttyTerminal
import SwiftUI

// Runner desktop 38d0c35c, theme.rs and runner-terminal/palette.rs; Runner Light uses iPhone Option C.
struct ThemePalette: Sendable {
    let background: UInt
    let panel: UInt
    let raised: UInt
    let segment: UInt
    let segmentBorder: UInt
    let line: UInt
    let lineStrong: UInt
    let sidebar: UInt
    let sidebarSelected: UInt
    let sidebarSelectedBorder: UInt
    let surfaceSelected: UInt
    let text: UInt
    let secondary: UInt
    let muted: UInt
    let accent: UInt
    let accentInk: UInt
    let warning: UInt
    let danger: UInt
    let info: UInt
}

struct TerminalPalette: Sendable {
    let background: UInt
    let foreground: UInt
    let cursor: UInt
    let cursorText: UInt
    let selection: UInt
    let ansi: [UInt]
}

enum TerminalThemeID: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case runnerLight = "Runner Light"
    case catppuccinLatte = "Catppuccin Latte"
    case rosePineDawn = "Rosé Pine Dawn"
    case tokyoNightDay = "Tokyo Night Day"
    case gruvboxLight = "Gruvbox Light"
    case solarizedLight = "Solarized Light"
    case runner = "Runner"
    case catppuccinMocha = "Catppuccin Mocha"
    case rosePineMoon = "Rosé Pine Moon"
    case tokyoNight = "Tokyo Night"
    case gruvboxDark = "Gruvbox Dark"
    case solarizedDark = "Solarized Dark"

    var id: String { rawValue }
    var title: String { rawValue }
    var modeLabel: String { isLight ? AppLocale.string("Light") : AppLocale.string("Dark") }

    var isLight: Bool {
        switch self {
        case .runnerLight, .catppuccinLatte, .rosePineDawn, .tokyoNightDay, .gruvboxLight, .solarizedLight: true
        case .runner, .catppuccinMocha, .rosePineMoon, .tokyoNight, .gruvboxDark, .solarizedDark: false
        }
    }

    var ui: ThemePalette {
        switch self {
        case .runnerLight:
            ThemePalette(
                background: 0xE2E4E9, panel: 0xF2F3F5, raised: 0xE5E7EC,
                segment: 0xFFFFFF, segmentBorder: 0xC2C6CF, line: 0xCFD2DA, lineStrong: 0xC2C6CF,
                sidebar: 0xD6D9E1, sidebarSelected: 0xE8EAEE, sidebarSelectedBorder: 0xC4C8D1,
                surfaceSelected: 0xD0D4DD, text: 0x1C1D22, secondary: 0x555863, muted: 0x7E818E,
                accent: 0x00A66A, accentInk: 0xFFFFFF, warning: 0xC27C0E, danger: 0xD63B57, info: 0x0A8FB3
            )
        case .catppuccinLatte:
            ThemePalette(
                background: 0xEFF1F5, panel: 0xE6E9EF, raised: 0xFFFFFF,
                segment: 0xFFFFFF, segmentBorder: 0xB6BAC8, line: 0xCCD0DA, lineStrong: 0xBCC0CC,
                sidebar: 0xE6E9EF, sidebarSelected: 0xF4F5F8, sidebarSelectedBorder: 0xC8CCDA,
                surfaceSelected: 0xDCE0EA, text: 0x4C4F69, secondary: 0x6C6F85, muted: 0x8C8FA1,
                accent: 0x8839EF, accentInk: 0xFFFFFF, warning: 0xDF8E1D, danger: 0xD20F39, info: 0x209FB5
            )
        case .rosePineDawn:
            ThemePalette(
                background: 0xFAF4ED, panel: 0xFFFAF3, raised: 0xF4EDE8,
                segment: 0xFFFFFF, segmentBorder: 0xC9C1BE, line: 0xE8DED7, lineStrong: 0xCECACD,
                sidebar: 0xF2E9E1, sidebarSelected: 0xF9F5F2, sidebarSelectedBorder: 0xCECACD,
                surfaceSelected: 0xDFDAD9, text: 0x575279, secondary: 0x797593, muted: 0x9893A5,
                accent: 0x286983, accentInk: 0xFFFFFF, warning: 0xC47C18, danger: 0xB4637A, info: 0x3A7A85
            )
        case .tokyoNightDay:
            ThemePalette(
                background: 0xE1E2E7, panel: 0xEAEBF0, raised: 0xF4F5F8,
                segment: 0xFFFFFF, segmentBorder: 0xA9AFC6, line: 0xC4C8DA, lineStrong: 0xB4B8CC,
                sidebar: 0xD0D5E3, sidebarSelected: 0xEAECF2, sidebarSelectedBorder: 0xB2B7CC,
                surfaceSelected: 0xC4C8DA, text: 0x3760BF, secondary: 0x52629E, muted: 0x848CB5,
                accent: 0x2E7DE9, accentInk: 0xFFFFFF, warning: 0x8C6C3E, danger: 0xF52A65, info: 0x007197
            )
        case .gruvboxLight:
            ThemePalette(
                background: 0xFBF1C7, panel: 0xF2E5BC, raised: 0xF9F5D7,
                segment: 0xFFFDF2, segmentBorder: 0xB8A688, line: 0xD5C4A1, lineStrong: 0xBDAE93,
                sidebar: 0xEBDBB2, sidebarSelected: 0xF6EED5, sidebarSelectedBorder: 0xBDAE93,
                surfaceSelected: 0xD5C4A1, text: 0x3C3836, secondary: 0x665C54, muted: 0x928374,
                accent: 0xAF3A03, accentInk: 0xFFFFFF, warning: 0xB57614, danger: 0xCC241D, info: 0x076678
            )
        case .solarizedLight:
            ThemePalette(
                background: 0xFDF6E3, panel: 0xEEE8D5, raised: 0xFDF9EE,
                segment: 0xFFFFFF, segmentBorder: 0xC4BA9E, line: 0xE0D8C0, lineStrong: 0xD3CAB1,
                sidebar: 0xEEE8D5, sidebarSelected: 0xF7F5EC, sidebarSelectedBorder: 0xD3CAB1,
                surfaceSelected: 0xE4DCC4, text: 0x586E75, secondary: 0x657B83, muted: 0x93A1A1,
                accent: 0x268BD2, accentInk: 0xFFFFFF, warning: 0xB58900, danger: 0xDC322F, info: 0x2AA198
            )
        case .runner:
            ThemePalette(
                background: 0x1C1D23, panel: 0x24262D, raised: 0x2D2F38,
                segment: 0x363842, segmentBorder: 0x484B58, line: 0x2B2D36, lineStrong: 0x393C47,
                sidebar: 0x15161A, sidebarSelected: 0x24262D, sidebarSelectedBorder: 0x30323A,
                surfaceSelected: 0x363842, text: 0xDCDCE0, secondary: 0x9A9BA5, muted: 0x636570,
                accent: 0x00FF9C, accentInk: 0x001F10, warning: 0xFFB020, danger: 0xFF4D6D, info: 0x39E5FF
            )
        case .catppuccinMocha:
            ThemePalette(
                background: 0x1E1E2E, panel: 0x313244, raised: 0x45475A,
                segment: 0x45475A, segmentBorder: 0x5C5F77, line: 0x45475A, lineStrong: 0x585B70,
                sidebar: 0x181825, sidebarSelected: 0x313244, sidebarSelectedBorder: 0x36364C,
                surfaceSelected: 0x585B70, text: 0xCDD6F4, secondary: 0xA6ADC8, muted: 0x6C7086,
                accent: 0xCBA6F7, accentInk: 0x1E1E2E, warning: 0xF9E2AF, danger: 0xF38BA8, info: 0x74C7EC
            )
        case .rosePineMoon:
            ThemePalette(
                background: 0x232136, panel: 0x2A273F, raised: 0x393552,
                segment: 0x3E3A59, segmentBorder: 0x56526E, line: 0x393552, lineStrong: 0x56526E,
                sidebar: 0x1B192B, sidebarSelected: 0x2A273F, sidebarSelectedBorder: 0x393552,
                surfaceSelected: 0x44415A, text: 0xE0DEF4, secondary: 0x908CAA, muted: 0x6E6A86,
                accent: 0xEA9A97, accentInk: 0x232136, warning: 0xF6C177, danger: 0xEB6F92, info: 0x9CCFD8
            )
        case .tokyoNight:
            ThemePalette(
                background: 0x1A1B26, panel: 0x24283B, raised: 0x2F3549,
                segment: 0x333952, segmentBorder: 0x474F72, line: 0x292E42, lineStrong: 0x3B4261,
                sidebar: 0x13151F, sidebarSelected: 0x24283B, sidebarSelectedBorder: 0x323750,
                surfaceSelected: 0x3B4261, text: 0xC0CAF5, secondary: 0xA9B1D6, muted: 0x565F89,
                accent: 0x7AA2F7, accentInk: 0x1A1B26, warning: 0xE0AF68, danger: 0xF7768E, info: 0x7DCFFF
            )
        case .gruvboxDark:
            ThemePalette(
                background: 0x282828, panel: 0x32302F, raised: 0x3C3836,
                segment: 0x49433F, segmentBorder: 0x625850, line: 0x3C3836, lineStrong: 0x504945,
                sidebar: 0x1D2021, sidebarSelected: 0x32302F, sidebarSelectedBorder: 0x433E3C,
                surfaceSelected: 0x504945, text: 0xEBDBB2, secondary: 0xBDAE93, muted: 0x928374,
                accent: 0xFE8019, accentInk: 0x282828, warning: 0xFABD2F, danger: 0xFB4934, info: 0x83A598
            )
        case .solarizedDark:
            ThemePalette(
                background: 0x002B36, panel: 0x073642, raised: 0x0E4552,
                segment: 0x093B46, segmentBorder: 0x1D5F6F, line: 0x0E4552, lineStrong: 0x165361,
                sidebar: 0x002029, sidebarSelected: 0x073642, sidebarSelectedBorder: 0x124856,
                surfaceSelected: 0x165363, text: 0x93A1A1, secondary: 0x839496, muted: 0x586E75,
                accent: 0x268BD2, accentInk: 0xFFFFFF, warning: 0xB58900, danger: 0xDC322F, info: 0x2AA198
            )
        }
    }

    var terminal: TerminalPalette {
        switch self {
        case .runnerLight:
            TerminalPalette(
                background: 0xECE7DF, foreground: 0x4A4568, cursor: 0x4A4568, cursorText: 0xECE7DF, selection: 0xD6D0CC,
                ansi: [
                    0xE5DDD5, 0xA8566D, 0x235F77, 0xC47D18, 0x48818C, 0x7E6996, 0xC4706C, 0x4A4568,
                    0x837E91, 0xA8566D, 0x235F77, 0xC47D18, 0x48818C, 0x7E6996, 0xC4706C, 0x4A4568,
                ]
            )
        case .catppuccinLatte:
            TerminalPalette(
                background: 0xEFF1F5, foreground: 0x4C4F69, cursor: 0xDC8A78, cursorText: 0xEFF1F5, selection: 0xBCC0CC,
                ansi: [
                    0xBCC0CC, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x5C5F77,
                    0xACB0BE, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x6C6F85,
                ]
            )
        case .rosePineDawn:
            TerminalPalette(
                background: 0xF5F1EB, foreground: 0x575279, cursor: 0x575279, cursorText: 0xF5F1EB, selection: 0xDFDAD9,
                ansi: [
                    0xF2E9E1, 0xB4637A, 0x286983, 0xEA9D34, 0x56949F, 0x907AA9, 0xD7827E, 0x575279,
                    0x9893A5, 0xB4637A, 0x286983, 0xEA9D34, 0x56949F, 0x907AA9, 0xD7827E, 0x575279,
                ]
            )
        case .tokyoNightDay:
            TerminalPalette(
                background: 0xE1E2E7, foreground: 0x3760BF, cursor: 0x3760BF, cursorText: 0xE1E2E7, selection: 0xB7C1E3,
                ansi: [
                    0xB4B5B9, 0xF52A65, 0x587539, 0x8C6C3E, 0x2E7DE9, 0x9854F1, 0x007197, 0x6172B0,
                    0xA1A6C5, 0xFF4774, 0x5C8524, 0xA27629, 0x358AFF, 0xA463FF, 0x007EA8, 0x3760BF,
                ]
            )
        case .gruvboxLight:
            TerminalPalette(
                background: 0xFBF1C7, foreground: 0x3C3836, cursor: 0x3C3836, cursorText: 0xFBF1C7, selection: 0xD5C4A1,
                ansi: [
                    0xFBF1C7, 0xCC241D, 0x98971A, 0xD79921, 0x458588, 0xB16286, 0x689D6A, 0x7C6F64,
                    0x928374, 0x9D0006, 0x79740E, 0xB57614, 0x076678, 0x8F3F71, 0x427B58, 0x3C3836,
                ]
            )
        case .solarizedLight:
            TerminalPalette(
                background: 0xFDF6E3, foreground: 0x657B83, cursor: 0x657B83, cursorText: 0xFDF6E3, selection: 0xE4DCC4,
                ansi: [
                    0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                    0x93A1A1, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3,
                ]
            )
        case .runner:
            TerminalPalette(
                background: 0x1C1D23, foreground: 0xDCDCE0, cursor: 0x00FF9C, cursorText: 0x1C1D23, selection: 0x3B3E49,
                ansi: [
                    0x1C1D23, 0xFF4D6D, 0x00FF9C, 0xFFB020, 0x61AFEF, 0xC792EA, 0x39E5FF, 0xDCDCE0,
                    0x5A5C66, 0xFF7B8E, 0x5FFFB8, 0xFFCB6B, 0x82AAFF, 0xC792EA, 0x89DDFF, 0xFFFFFF,
                ]
            )
        case .catppuccinMocha:
            TerminalPalette(
                background: 0x1E1E2E, foreground: 0xCDD6F4, cursor: 0xF5E0DC, cursorText: 0x1E1E2E, selection: 0x585B70,
                ansi: [
                    0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
                    0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8,
                ]
            )
        case .rosePineMoon:
            TerminalPalette(
                background: 0x232136, foreground: 0xE0DEF4, cursor: 0xE0DEF4, cursorText: 0x232136, selection: 0x44415A,
                ansi: [
                    0x393552, 0xEB6F92, 0x3E8FB0, 0xF6C177, 0x9CCFD8, 0xC4A7E7, 0xEA9A97, 0xE0DEF4,
                    0x6E6A86, 0xEB6F92, 0x3E8FB0, 0xF6C177, 0x9CCFD8, 0xC4A7E7, 0xEA9A97, 0xE0DEF4,
                ]
            )
        case .tokyoNight:
            TerminalPalette(
                background: 0x1A1B26, foreground: 0xC0CAF5, cursor: 0xC0CAF5, cursorText: 0x1A1B26, selection: 0x283457,
                ansi: [
                    0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
                    0x414868, 0xFF899D, 0x9FE044, 0xFABA4A, 0x8DB0FF, 0xC7A9FF, 0xA4DAFF, 0xC0CAF5,
                ]
            )
        case .gruvboxDark:
            TerminalPalette(
                background: 0x282828, foreground: 0xEBDBB2, cursor: 0xEBDBB2, cursorText: 0x282828, selection: 0x504945,
                ansi: [
                    0x282828, 0xCC241D, 0x98971A, 0xD79921, 0x458588, 0xB16286, 0x689D6A, 0xA89984,
                    0x928374, 0xFB4934, 0xB8BB26, 0xFABD2F, 0x83A598, 0xD3869B, 0x8EC07C, 0xEBDBB2,
                ]
            )
        case .solarizedDark:
            TerminalPalette(
                background: 0x002B36, foreground: 0x839496, cursor: 0x839496, cursorText: 0x002B36, selection: 0x0E4552,
                ansi: [
                    0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                    0x586E75, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3,
                ]
            )
        }
    }

    var avatar: Avatar.Colors {
        switch self {
        case .runnerLight:
            Avatar.Colors(
                fixed: [0xB84E12, 0x7C3AED, 0xD02B49, 0x087896, 0x457C0D, 0x2F64E0, 0xC92A6A, 0x2C7D41],
                accent: 0x007E51, warning: 0x9A620B
            )
        case .catppuccinLatte:
            Avatar.Colors(
                fixed: [0xC45313, 0x7C3AED, 0xD63A56, 0x0980A0, 0x4A840E, 0x2F64E0, 0xC92A6A, 0x2F8545],
                accent: 0x8839EF, warning: 0xA46815
            )
        case .rosePineDawn:
            Avatar.Colors(
                fixed: [0xBF5113, 0x7C3AED, 0xD43350, 0x097D9C, 0x48810E, 0x2F64E0, 0xC92A6A, 0x2E8244],
                accent: 0x286983, warning: 0xA16614
            )
        case .tokyoNightDay:
            Avatar.Colors(
                fixed: [0xAD4911, 0x7C3AED, 0xC32945, 0x08708D, 0x41740D, 0x265DDF, 0xC02865, 0x29753D],
                accent: 0x1664CE, warning: 0x7F6238
            )
        case .gruvboxLight:
            Avatar.Colors(
                fixed: [0xA64610, 0x7834EC, 0xBC2742, 0x086C87, 0x3E6F0C, 0x2159DB, 0xB82761, 0x28713A],
                accent: 0xAF3A03, warning: 0x89590F
            )
        case .solarizedLight:
            Avatar.Colors(
                fixed: [0xC25213, 0x7C3AED, 0xD53854, 0x097F9E, 0x49830E, 0x2F64E0, 0xC92A6A, 0x2F8445],
                accent: 0x217AB8, warning: 0x936F00
            )
        default:
            Avatar.Colors(
                fixed: [0xFF8A4C, 0xC792EA, 0xF07178, 0x62D9F5, 0xA3E635, 0x7AA2F7, 0xFF6B9D, 0xC3E88D],
                accent: ui.accent, warning: ui.warning
            )
        }
    }

    var previewColors: [UInt] {
        let range = self == .gruvboxLight || self == .gruvboxDark ? 9...13 : 1...5
        return Array(terminal.ansi[range])
    }

    var backgroundColor: Color { Color(hex: terminal.background) }
    var foregroundColor: Color { Color(hex: terminal.foreground) }
    var cursorColor: Color { Color(hex: terminal.cursor) }
    var successColor: Color { Color(hex: terminal.ansi[2]) }
    var warningColor: Color { Color(hex: terminal.ansi[3]) }
    var mutedLineColor: Color { Color(hex: terminal.ansi[8]) }

    var ghosttyConfiguration: TerminalConfiguration {
        let colors = terminal
        func hex(_ value: UInt) -> String { String(format: "%06X", value) }
        return TerminalConfiguration { builder in
            builder.withBackground(hex(colors.background))
            builder.withForeground(hex(colors.foreground))
            builder.withCursorColor(hex(colors.cursor))
            builder.withCursorText(hex(colors.cursorText))
            builder.withSelectionBackground(hex(colors.selection))
            for (index, color) in colors.ansi.enumerated() {
                builder.withPalette(index, color: "#" + hex(color))
            }
        }
    }

    var ghosttyTheme: TerminalTheme {
        // UIKit can deliver a trait change before or after the app resolves Auto.
        let config = ghosttyConfiguration
        return TerminalTheme(light: config, dark: config)
    }
}
