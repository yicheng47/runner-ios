import SwiftUI

enum AppLinks {
    static let privacy = URL(string: "https://runnersh.dev/docs/guides/privacy/")!
    static let help = URL(string: "https://github.com/yicheng47/runner#community")!
    static let desktopRepo = URL(string: "https://github.com/yicheng47/runner")!
}

enum AppVersionInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    static func shortLabel(version: String = Self.version, build: String = Self.build) -> String {
        "Runner \(version) (\(build))"
    }

    static func versionLabel(version: String = Self.version, build: String = Self.build) -> String {
        AppLocale.string("Version \(version) (\(build))")
    }
}

private struct SettingsFontModifier: ViewModifier {
    private let size: CGFloat
    private let weight: Font.Weight
    private let design: Font.Design
    private let textStyle: Font.TextStyle

    init(size: CGFloat, weight: Font.Weight, design: Font.Design, relativeTo textStyle: Font.TextStyle) {
        self.size = size
        self.weight = weight
        self.design = design
        self.textStyle = textStyle
    }

    func body(content: Content) -> some View {
        switch Int(size.rounded()) {
        case 12:
            content.uiFont(.badge, weight: weight, design: design)
        case 13:
            content.uiFont(.meta, weight: weight, design: design)
        case 14:
            content.uiFont(.sender, weight: weight, design: design)
        case 15:
            content.uiFont(.subbody, weight: weight, design: design)
        case 16:
            content.uiFont(.callout, weight: weight, design: design)
        case 17:
            content.uiFont(.body, weight: weight, design: design)
        default:
            content.uiScaledFont(size, weight: weight, design: design, relativeTo: textStyle)
        }
    }
}

extension View {
    func settingsFont(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        relativeTo textStyle: Font.TextStyle = .body
    ) -> some View {
        modifier(SettingsFontModifier(size: size, weight: weight, design: design, relativeTo: textStyle))
    }
}

/// A 56-point navigation or link row with a 32-point icon tile, used across Settings, About and Computers.
struct SettingsRow: View {
    let title: String
    var detail: String? = nil
    var detailDot: Color? = nil
    let symbol: String
    var external = false
    var chevron = true
    var dimmed = false

    @UIScaledMetric(relativeTo: .body) private var tileSize: CGFloat = 32
    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 56

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .settingsFont(15, weight: .medium)
                .foregroundStyle(dimmed ? Palette.muted : Palette.text)
                .frame(width: tileSize, height: tileSize)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .settingsFont(15, weight: .semibold)
                    .foregroundStyle(dimmed ? Palette.secondary : Palette.text)
                if let detail {
                    HStack(spacing: 5) {
                        if let detailDot {
                            Circle()
                                .fill(detailDot)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(detail)
                            .settingsFont(12, relativeTo: .caption)
                            .foregroundStyle(Palette.secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            if external {
                Image(systemName: "arrow.up.right")
                    .settingsFont(13, weight: .medium, relativeTo: .footnote)
                    .foregroundStyle(Palette.muted)
            } else if chevron {
                Image(systemName: "chevron.right")
                    .uiFont(.badge)
                    .foregroundStyle(Palette.muted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: minRowHeight, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A 52-point detail row inside a Settings card.
struct SettingsDetailRow: View {
    let title: String
    var value: String? = nil
    var symbol: String? = nil
    var subtitle: String? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @UIScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22
    @UIScaledMetric(relativeTo: .body) private var singleLineHeight: CGFloat = 52
    @UIScaledMetric(relativeTo: .body) private var subtitleHeight: CGFloat = 60

    var body: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            if let symbol {
                Image(systemName: symbol)
                    .settingsFont(17)
                    .foregroundStyle(Palette.secondary)
                    .frame(width: symbolWidth)
                    .accessibilityHidden(true)
            }
            if dynamicTypeSize.isAccessibilitySize, let value {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .settingsFont(15)
                        .foregroundStyle(Palette.text)
                    if let subtitle {
                        Text(subtitle)
                            .settingsFont(12, relativeTo: .caption)
                            .foregroundStyle(Palette.muted)
                    }
                    Text(value)
                        .settingsFont(15)
                        .foregroundStyle(Palette.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .settingsFont(15)
                        .foregroundStyle(Palette.text)
                    if let subtitle {
                        Text(subtitle)
                            .settingsFont(12, relativeTo: .caption)
                            .foregroundStyle(Palette.muted)
                    }
                }
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .settingsFont(15)
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: subtitle == nil ? singleLineHeight : subtitleHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A 52-point navigation row with a plain symbol, trailing value, and chevron.
struct SettingsNavigationDetailRow<Trailing: View>: View {
    let title: String
    let symbol: String
    var symbolColor: Color = Palette.secondary
    @ViewBuilder let trailing: Trailing

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @UIScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22
    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 52

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .settingsFont(17)
                .foregroundStyle(symbolColor)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .settingsFont(15)
                        .foregroundStyle(Palette.text)
                    trailing
                }
                Spacer(minLength: 8)
            } else {
                Text(title)
                    .settingsFont(15)
                    .foregroundStyle(Palette.text)
                Spacer(minLength: 8)
                trailing
            }
            Image(systemName: "chevron.right")
                .uiFont(.badge)
                .foregroundStyle(Palette.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: minRowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A 52-point destructive action row inside its own 14-point card.
struct SettingsDangerRow: View {
    let title: String
    let symbol: String

    @UIScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22
    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 52

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .settingsFont(17)
                .foregroundStyle(Palette.danger)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            Text(title)
                .settingsFont(15, weight: .medium)
                .foregroundStyle(Palette.danger)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: minRowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct SettingsSeparator: View {
    var body: some View {
        Palette.glassSeparator.frame(height: 1).accessibilityHidden(true)
    }
}

struct SettingsSection: View {
    let title: String
    var detail = false

    var body: some View {
        Text(title.uppercased())
            .settingsFont(12, weight: .semibold, relativeTo: .caption)
            .tracking(0.8)
            .foregroundStyle(Palette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(detail ? EdgeInsets(top: 22, leading: 10, bottom: 7, trailing: 10) : EdgeInsets(top: 18, leading: 10, bottom: 6, trailing: 10))
            .accessibilityAddTraits(.isHeader)
    }
}

struct SettingsNote: View {
    let text: String

    var body: some View {
        Text(text)
            .settingsFont(12, relativeTo: .caption)
            .foregroundStyle(Palette.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
            .padding(.horizontal, 10)
    }
}

struct SettingsSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var expand = false

    @UIScaledMetric(relativeTo: .body) private var minSegmentHeight: CGFloat = 28

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = selection == option
                Button {
                    selection = option
                } label: {
                    Text(label(option))
                        .settingsFont(13, weight: .semibold, relativeTo: .footnote)
                        .foregroundStyle(selected ? Palette.text : Palette.secondary)
                        .padding(.horizontal, expand ? 8 : 11)
                        .padding(.vertical, 3)
                        .frame(maxWidth: expand ? .infinity : nil, minHeight: minSegmentHeight)
                        .background(selected ? Palette.segment : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .overlay {
                            if selected { RoundedRectangle(cornerRadius: 7).strokeBorder(Palette.segmentBorder, lineWidth: 1) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 9))
    }
}

struct AccountProfile: View {
    @Environment(Hosts.self) private var store
    let compact: Bool

    @UIScaledMetric(relativeTo: .title2) private var compactAvatarSize: CGFloat = 52
    @UIScaledMetric(relativeTo: .title) private var fullAvatarSize: CGFloat = 72

    private var name: String { store.account.account?.displayName ?? "Runner Hub" }
    private var handle: String { store.account.account.map { "@\($0.username)" } ?? "runner.yeelinks.com.cn" }

    private var avatar: some View {
        let size = compact ? compactAvatarSize : fullAvatarSize
        return Text(String(name.prefix(1)).uppercased())
            .settingsFont(compact ? 24 : 32, weight: .bold, relativeTo: compact ? .title2 : .largeTitle)
            .foregroundStyle(Palette.accent)
            .frame(width: size, height: size)
            .background(Palette.raised, in: Circle())
            .accessibilityHidden(true)
    }

    var body: some View {
        if compact {
            HStack(spacing: 14) {
                avatar
                VStack(alignment: .leading, spacing: 5) {
                    Text(name).settingsFont(17, weight: .bold, relativeTo: .headline)
                    Text(handle + (store.account.account == nil ? "" : " · runner.yeelinks.com.cn"))
                        .settingsFont(13, relativeTo: .footnote)
                        .foregroundStyle(Palette.secondary)
                }
            }
        } else {
            VStack(spacing: 10) {
                avatar
                Text(name).settingsFont(22, weight: .bold, relativeTo: .title2)
                Text(handle)
                    .settingsFont(15)
                    .foregroundStyle(Palette.secondary)
            }
        }
    }
}

struct TerminalPreviewCard: View {
    let preferences: TerminalPreferences
    @State private var blinkVisible = true

    private var uiFont: UIFont {
        TerminalFonts.previewUIFont(for: preferences.fontFamily, size: preferences.clampedFontSize)
    }

    private var previewFont: Font {
        Font(uiFont as CTFont)
    }

    private var rowHeight: CGFloat {
        uiFont.lineHeight * preferences.clampedLineHeight
    }

    private var charWidth: CGFloat {
        max(4, (" " as NSString).size(withAttributes: [.font: uiFont]).width)
    }

    var body: some View {
        let theme = preferences.theme
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "runner main λ cargo test")
                .foregroundStyle(theme.foregroundColor)
                .frame(height: rowHeight, alignment: .leading)
            Text(verbatim: "   Compiling runner-app")
                .foregroundStyle(theme.successColor)
                .frame(height: rowHeight, alignment: .leading)
            Text(verbatim: "warning: unused variable `n`")
                .foregroundStyle(theme.warningColor)
                .frame(height: rowHeight, alignment: .leading)
            Text(verbatim: "    Finished test in 1.42s")
                .foregroundStyle(theme.mutedLineColor)
                .frame(height: rowHeight, alignment: .leading)
            HStack(spacing: 0) {
                Text(verbatim: "runner main λ ").foregroundStyle(theme.foregroundColor)
                cursorView(theme: theme)
            }
            .frame(height: rowHeight, alignment: .leading)
        }
        .font(previewFont)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(theme.backgroundColor, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.line, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("setting.terminalPreview")
        .task(id: preferences.blinkingCursor) {
            blinkVisible = true
            guard preferences.blinkingCursor else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(530))
                if !Task.isCancelled { blinkVisible.toggle() }
            }
        }
    }

    @ViewBuilder
    private func cursorView(theme: TerminalThemeID) -> some View {
        let fontHeight = uiFont.lineHeight
        let color = theme.cursorColor.opacity(preferences.blinkingCursor && !blinkVisible ? 0 : 1)
        switch preferences.cursorStyle {
        case .block:
            Rectangle().fill(color).frame(width: charWidth, height: fontHeight)
        case .bar:
            Rectangle().fill(color).frame(width: 2, height: fontHeight)
        case .underline:
            Rectangle().fill(color).frame(width: charWidth, height: 2)
                .frame(height: fontHeight, alignment: .bottom)
        }
    }
}
