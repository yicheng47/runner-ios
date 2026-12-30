import SwiftUI

struct PrivacySettingsView: View {
    let telemetry: TelemetryStore

    var body: some View {
        Panel(cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(get: { telemetry.enabled }, set: telemetry.setEnabled)) {
                    Text("Anonymous daily heartbeat")
                        .settingsFont(15, weight: .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .tint(Palette.accent)
                .accessibilityIdentifier("privacy.heartbeat")

                Text("Once per UTC day, Runner counts active installs using your Install ID, app version, platform, pairing status and route types.")
                    .settingsFont(13, relativeTo: .footnote)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let notice {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "info.circle").accessibilityHidden(true)
                        Text(notice)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .settingsFont(12, relativeTo: .caption)
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Palette.lineStrong, lineWidth: 1))
                    .accessibilityIdentifier("privacy.notice")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            SettingsSeparator()

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Install ID")
                        .settingsFont(15, weight: .semibold)
                    Spacer(minLength: 8)
                    Button(action: telemetry.resetInstallID) {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                            .settingsFont(13, weight: .semibold)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Palette.raised, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!telemetry.enabled)
                    .opacity(telemetry.enabled ? 1 : 0.4)
                    .accessibilityIdentifier("privacy.reset")
                }
                if let id = telemetry.installID {
                    Text(verbatim: id)
                        .settingsFont(13, design: .monospaced, relativeTo: .footnote)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("privacy.installID")
                } else {
                    Text("Cleared while heartbeat is off.")
                        .settingsFont(13, relativeTo: .footnote)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 16)

            SettingsSeparator()

            Link(destination: AppLinks.privacy) {
                SettingsRow(title: AppLocale.string("Privacy guide"), symbol: "book", external: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("privacy.guide")
        }

        SettingsNote(text: AppLocale.string("The heartbeat excludes prompts, terminal output, paths, fingerprints, accounts and IP addresses. Turning it off clears your Install ID and route history immediately."))
    }

    private var notice: String? {
        switch telemetry.build.delivery {
        case .development: AppLocale.string("Development builds never send heartbeats.")
        case .unavailable: AppLocale.string("Heartbeat delivery is disabled in this build.")
        case .enabled: nil
        }
    }
}
