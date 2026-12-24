import SwiftUI

struct LanguageSettingsView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.locale) private var locale
    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 56

    var body: some View {
        let resolvedSystemLanguage = store.resolvedSystemLanguage(environmentLocale: locale)
        VStack(spacing: 0) {
            SettingsSection(title: AppLocale.string("App language"), detail: true)
            Panel(cornerRadius: 14) {
                ForEach(Array(AppLanguage.allCases.enumerated()), id: \.element.id) { index, option in
                    if index > 0 { SettingsSeparator() }
                    languageRow(option, resolvedSystemLanguage: resolvedSystemLanguage)
                }
            }
            SettingsNote(text: AppLocale.string("Applies immediately across Runner’s interface. System alerts and camera or local-network prompts still follow iOS Settings › Apps › Runner › Language."))
        }
    }

    private func languageRow(_ option: AppLanguage, resolvedSystemLanguage: String) -> some View {
        let selected = store.language == option
        return Button {
            store.language = option
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.title)
                        .settingsFont(15, weight: .medium)
                        .foregroundStyle(Palette.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: option.subtitle(resolvedSystemLanguage: resolvedSystemLanguage))
                        .settingsFont(12, relativeTo: .caption)
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .settingsFont(14, weight: .bold)
                        .foregroundStyle(Palette.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: minRowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(option.accessibilityIdentifier)
    }
}
