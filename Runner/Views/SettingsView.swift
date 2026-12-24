import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Panel(cornerRadius: 14) {
                    if store.account.credential != nil {
                        NavigationLink(value: AppDestination.settingsPage(.account)) {
                            HStack(spacing: 14) {
                                AccountProfile(compact: true)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .uiFont(.badge)
                                    .foregroundStyle(Palette.muted)
                            }
                            .padding(16)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.account")
                    } else {
                        Button {
                            store.account.signIn()
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "person")
                                    .settingsFont(18, weight: .medium)
                                    .foregroundStyle(Palette.secondary)
                                    .frame(width: 44, height: 44)
                                    .background(Palette.raised, in: Circle())
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Sign in to Runner")
                                        .settingsFont(16, weight: .semibold)
                                        .foregroundStyle(Palette.text)
                                    Text("Find your computers with Runner relay.\nPrivate beta by invitation.")
                                        .settingsFont(13, relativeTo: .footnote)
                                        .foregroundStyle(Palette.secondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .uiFont(.badge)
                                    .foregroundStyle(Palette.muted)
                            }
                            .padding(16)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.signIn")
                    }
                }
                .padding(.top, 12)

                Panel(cornerRadius: 14) {
                    NavigationLink(value: AppDestination.settingsPage(.computers)) {
                        SettingsRow(
                            title: AppLocale.string("Computers"),
                            detail: store.computersSummary,
                            detailDot: store.account.credential == nil && !store.pairedHosts.isEmpty ? Palette.accent : nil,
                            symbol: "desktopcomputer"
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.computers")

                    SettingsSeparator()

                    NavigationLink(value: AppDestination.settingsPage(.appearance)) {
                        SettingsRow(title: AppLocale.string("Appearance"), detail: store.appearance.summary(for: store.systemScheme), symbol: "sparkles")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.appearance")

                    SettingsSeparator()

                    NavigationLink(value: AppDestination.settingsPage(.terminal)) {
                        SettingsRow(title: AppLocale.string("Terminal"), detail: store.preferences.terminalSummary, symbol: "terminal")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.terminal")

                    SettingsSeparator()

                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    } label: {
                        SettingsRow(
                            title: AppLocale.string("Language"),
                            detail: AppLocale.activeLanguageDisplayName(environmentLocale: locale),
                            symbol: "globe",
                            external: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.language")
                }
                .padding(.top, 18)

                Panel(cornerRadius: 14) {
                    NavigationLink(value: AppDestination.settingsPage(.about)) {
                        SettingsRow(title: AppLocale.string("About"), detail: AppVersionInfo.shortLabel(), symbol: "info.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.about")

                    SettingsSeparator()

                    Link(destination: AppLinks.help) {
                        SettingsRow(title: AppLocale.string("Help & Feedback"), symbol: "lifepreserver", external: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.help")
                }
                .padding(.top, 18)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .foregroundStyle(Palette.text)
        .background(Palette.background)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarAppearanceSync()
    }
}

struct SettingsDetailView: View {
    @Environment(Hosts.self) private var store
    let page: SettingsPage

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    switch page {
                    case .account: account
                    case .computers:
                        ComputersView {
                            withAnimation(.snappy(duration: 0.25)) {
                                proxy.scrollTo(store.pairedHosts.isEmpty ? "computers.unpairedSection" : "computers.pairedSection", anchor: .top)
                            }
                        }
                    case .appearance: AppearanceSettingsView()
                    case .terminal: TerminalSettingsView()
                    case .about: AboutSettingsView()
                    case .font: FontSettingsView()
                    case .keyRow: KeyRowSettingsView()
                    case .licenses: LicensesSettingsView()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .foregroundStyle(Palette.text)
        .background(Palette.background)
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarAppearanceSync()
        .toolbar {
            if page == .computers {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.presentPairing()
                    } label: {
                        Image(systemName: "qrcode.viewfinder")
                            .uiScaledFont(16, weight: .semibold)
                            .foregroundStyle(Palette.accent)
                    }
                    .accessibilityLabel("Scan QR code to pair a computer or add routes")
                    .accessibilityIdentifier("computers.add")
                }
            }
        }
    }

    private var account: some View {
        VStack(spacing: 0) {
            if store.account.credential != nil {
                AccountProfile(compact: false)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 20)
                    .padding(.bottom, 10)

                SettingsSection(title: AppLocale.string("Signed in"), detail: true)
                Panel(cornerRadius: 14) {
                    SettingsDetailRow(title: "Runner Hub", value: "runner.yeelinks.com.cn")
                    SettingsSeparator()
                    SettingsDetailRow(title: AppLocale.string("This iPhone"), value: "iPhone")
                }

                Panel(cornerRadius: 14) {
                    Button(role: .destructive) {
                        Task { await store.signOut() }
                    } label: {
                        SettingsDangerRow(title: AppLocale.string("Sign out"), symbol: "rectangle.portrait.and.arrow.right")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.signOut")
                }
                .padding(.top, 22)

                SettingsNote(text: store.account.signOutMessage ?? AppLocale.string("Sign out removes this iPhone from your account. Paired computers stay paired, so signing in again needs no re-pairing."))
            } else {
                Panel(cornerRadius: 14) {
                    Button {
                        store.account.signIn()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person")
                                .settingsFont(16, weight: .medium)
                                .foregroundStyle(Palette.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sign in to Runner")
                                    .settingsFont(15, weight: .semibold)
                                    .foregroundStyle(Palette.text)
                                Text("Find your computers with Runner relay.\nPrivate beta by invitation.")
                                    .settingsFont(13, relativeTo: .footnote)
                                    .foregroundStyle(Palette.secondary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .uiFont(.badge)
                                .foregroundStyle(Palette.muted)
                        }
                        .padding(16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.account.signIn")
                }
                .padding(.top, 12)
            }
        }
    }
}
