import SwiftUI

struct TerminalSettingsView: View {
    @Environment(Hosts.self) private var store

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            TerminalPreviewCard(preferences: store.preferences)
                .padding(.top, 4)

            SettingsSection(title: AppLocale.string("Look"), detail: true)
            Panel(cornerRadius: 14) {
                NavigationLink(value: AppDestination.settingsPage(.font)) {
                    SettingsNavigationDetailRow(title: AppLocale.string("Font"), symbol: "textformat") {
                        Text(store.preferences.fontFamily)
                            .settingsFont(15)
                            .foregroundStyle(Palette.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("setting.font")

                SettingsSeparator()

                SettingsControlRow(title: AppLocale.string("Text size"), symbol: "textformat.size", stackAtLargeText: true) {
                    HStack(spacing: 10) {
                        Text(verbatim: "\(Int(store.preferences.clampedFontSize)) pt")
                            .settingsFont(15)
                            .monospacedDigit()
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityIdentifier("setting.fontSizeValue")
                        Stepper(
                            "Text size",
                            value: Binding(
                                get: { store.preferences.clampedFontSize },
                                set: { store.preferences.setFontSize($0) }
                            ),
                            in: TerminalPreferences.fontSizeRange,
                            step: 1
                        )
                        .labelsHidden()
                        .fixedSize()
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                SettingsSeparator()

                SettingsControlRow(title: AppLocale.string("Line height"), symbol: "arrow.up.and.down.text.horizontal", stackAtLargeText: true) {
                    HStack(spacing: 10) {
                        Text(store.preferences.formattedLineHeight)
                            .settingsFont(15)
                            .monospacedDigit()
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityIdentifier("setting.lineHeightValue")
                        Stepper(
                            "Line height",
                            value: Binding(
                                get: { store.preferences.clampedLineHeight },
                                set: { store.preferences.setLineHeight($0) }
                            ),
                            in: TerminalPreferences.lineHeightRange,
                            step: 0.1
                        )
                        .labelsHidden()
                        .fixedSize()
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                SettingsSeparator()

                SettingsControlRow(title: AppLocale.string("Cursor"), symbol: "character.cursor.ibeam", stackAtLargeText: true) {
                    SettingsSegmentedControl(
                        options: TerminalCursorShape.allCases,
                        selection: $store.preferences.cursorStyle,
                        label: \.title
                    )
                }

                SettingsSeparator()

                SettingsControlRow(title: AppLocale.string("Blinking cursor"), symbol: "circle.dotted") {
                    Toggle("Blinking cursor", isOn: $store.preferences.blinkingCursor)
                        .labelsHidden()
                        .tint(Palette.accent)
                }
            }
            SettingsNote(text: AppLocale.string("Pinch a terminal to change its text size there too. Terminal colors follow Settings › Appearance."))

            SettingsSection(title: AppLocale.string("Keyboard"), detail: true)
            Panel(cornerRadius: 14) {
                NavigationLink(value: AppDestination.settingsPage(.keyRow)) {
                    SettingsNavigationDetailRow(title: AppLocale.string("Key row"), symbol: "keyboard") {
                        Text("Agent · Shell")
                            .settingsFont(15)
                            .foregroundStyle(Palette.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("setting.keyRow")

                SettingsSeparator()

                SettingsControlRow(title: AppLocale.string("Typing"), subtitle: AppLocale.string("Draft holds keys until Send"), symbol: "character.cursor.ibeam", stackAtLargeText: true) {
                    SettingsSegmentedControl(
                        options: TerminalTypingMode.allCases,
                        selection: $store.preferences.typing,
                        label: \.title
                    )
                }

                SettingsSeparator()

                SettingsControlRow(title: AppLocale.string("Keyboard on open"), subtitle: AppLocale.string("Show it when a session opens"), symbol: "keyboard") {
                    Toggle("Keyboard on open", isOn: $store.preferences.keyboardOnOpen)
                        .labelsHidden()
                        .tint(Palette.accent)
                }
            }

            SettingsSection(title: AppLocale.string("Behavior"), detail: true)
            Panel(cornerRadius: 14) {
                SettingsControlRow(title: AppLocale.string("Keep awake"), subtitle: AppLocale.string("While a session is open"), symbol: "sun.max") {
                    Toggle("Keep awake", isOn: $store.preferences.keepAwake)
                        .labelsHidden()
                        .tint(Palette.accent)
                }
            }
            SettingsNote(text: AppLocale.string("Terminals fit this iPhone while you control them. The desktop gets its size back when it takes control."))
        }
    }
}

private struct SettingsControlRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    let symbol: String
    var stackAtLargeText = false
    @ViewBuilder let control: Control

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @UIScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22
    @UIScaledMetric(relativeTo: .body) private var singleLineHeight: CGFloat = 52
    @UIScaledMetric(relativeTo: .body) private var subtitleHeight: CGFloat = 60

    private var stacksControl: Bool {
        dynamicTypeSize.isAccessibilitySize || (stackAtLargeText && dynamicTypeSize >= .xxxLarge)
    }

    var body: some View {
        Group {
            if stacksControl {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Image(systemName: symbol)
                            .settingsFont(17)
                            .foregroundStyle(Palette.secondary)
                            .frame(width: symbolWidth)
                            .accessibilityHidden(true)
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
                    }
                    control
                        .padding(.leading, symbolWidth + 12)
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                        .settingsFont(17)
                        .foregroundStyle(Palette.secondary)
                        .frame(width: symbolWidth)
                        .accessibilityHidden(true)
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
                    control
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: subtitle == nil ? singleLineHeight : subtitleHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
