import SwiftUI

struct AboutSettingsView: View {
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Image("TrailMark")
                    .resizable()
                    .frame(width: 72, height: 72)
                    .accessibilityHidden(true)
                Text(verbatim: "Runner")
                    .settingsFont(22, weight: .bold, relativeTo: .title2)
                Text(AppVersionInfo.versionLabel())
                    .settingsFont(15)
                    .foregroundStyle(Palette.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 20)
            .padding(.bottom, 22)

            Panel(cornerRadius: 14) {
                Link(destination: AppLinks.help) {
                    SettingsRow(title: AppLocale.string("Help & Feedback"), symbol: "lifepreserver", external: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.help")

                SettingsSeparator()

                Link(destination: AppLinks.desktopRepo) {
                    SettingsRow(title: AppLocale.string("Runner for desktop"), detail: AppLocale.string("Open source on GitHub"), symbol: "desktopcomputer", external: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.desktopRepo")

                SettingsSeparator()

                NavigationLink(value: AppDestination.settingsPage(.licenses)) {
                    SettingsRow(title: AppLocale.string("Open source licenses"), symbol: "doc.text")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.licenses")
            }
        }
    }
}

struct LicensesSettingsView: View {
    var body: some View {
        Text(TerminalLicenses.text)
            .uiFont(.meta)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
    }
}
