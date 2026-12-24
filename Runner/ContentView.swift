import SwiftUI

struct ContentView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var systemLocale
    @Environment(\.scenePhase) private var phase
    @State private var pairingSheetActive = false
    @State private var signInSheetActive = false

    private var shouldPresentSignIn: Bool {
        store.account.showingSignIn && !pairingSheetActive
    }

    private var presentedPairing: PairingPresentation? {
        signInSheetActive ? nil : store.pairingPresentation
    }

    var body: some View {
        @Bindable var store = store
        Group {
            if store.hasContent {
                NavigationStack(path: $store.path) {
                    SessionsView(open: { store.path.append($0) })
                        .navigationDestination(for: AppDestination.self) { destination in
                            switch destination {
                            // Session screens hide the bar themselves; a visibility set out here would win over theirs.
                            case .terminal(let id): SessionTerminalView(id: id)
                            case .mission(let id): MissionView(id: id)
                            case .crew(let id): CrewDetailView(id: id, open: { store.path.append($0) })
                            case .slot(let destination): SlotDetailView(destination: destination, open: { store.path.append($0) })
                            case .role(let id, let backLabel): RoleDetailView(id: id, backLabel: backLabel, open: { store.path.append($0) })
                            case .route(let id, let route): RouteDetailView(id: id, route: route).toolbar(.visible, for: .navigationBar)
                            case .host(let id): HostDetailView(id: id).toolbar(.visible, for: .navigationBar)
                            case .settings: SettingsView().toolbar(.visible, for: .navigationBar)
                            case .settingsPage(let page): SettingsDetailView(page: page).toolbar(.visible, for: .navigationBar)
                            }
                        }
                }
            } else { FirstLaunchView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background.ignoresSafeArea())
        .sheet(
            isPresented: Binding(
                get: { shouldPresentSignIn },
                set: { if !$0 { store.account.cancel() } }
            ),
            onDismiss: {
                signInSheetActive = false
                store.handleSignInDismissed()
            }
        ) {
            SignInView().runnerSheetAppearance(store)
        }
        .background {
            Color.clear
                .sheet(
                    item: Binding(
                        get: { presentedPairing },
                        set: { next in
                            if next == nil, !signInSheetActive {
                                store.pairingPresentation = nil
                            }
                        }
                    ),
                    onDismiss: {
                        pairingSheetActive = false
                        store.dismissPairing()
                        if !store.account.showingSignIn && !signInSheetActive {
                            store.resumePendingPairingAfterSignIn()
                        }
                    }
                ) { presentation in
                    PairingView(presentation: presentation).runnerSheetAppearance(store)
                }
        }
        .onOpenURL { store.handleIncomingURL($0) }
        .tint(Palette.accent)
        .environment(\.uiTextSize, store.appearance.textSize)
        .environment(\.locale, store.language == .system ? systemLocale : store.effectiveLocale)
        .preferredColorScheme(store.appearance.mode.preferredScheme)
        .onChange(of: colorScheme, initial: true) { _, scheme in store.systemScheme = scheme }
        .onChange(of: phase) { _, phase in
            if phase == .active { store.systemScheme = colorScheme }
        }
        .onChange(of: shouldPresentSignIn, initial: true) { _, presented in
            if presented { signInSheetActive = true }
        }
        .onChange(of: presentedPairing != nil, initial: true) { _, presented in
            if presented { pairingSheetActive = true }
        }
        .onChange(of: store.preferences, initial: true) { GhosttyRuntime.apply(store.preferences) }
        .onChange(of: store.account.credential) { _, value in
            store.handleCredentialChanged()
            if value != nil {
                store.applyPostSignInNavigation()
                store.setActive(true)
                if !store.account.showingSignIn && !signInSheetActive && !pairingSheetActive {
                    store.resumePendingPairingAfterSignIn()
                }
            }
        }
    }
}

#Preview { ContentView().environment(Hosts()) }
