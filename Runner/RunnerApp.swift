import SwiftUI

@main
struct RunnerApp: App {
    @State private var store: Hosts
    @State private var grace = BackgroundGrace()
    @State private var lifecycle = SceneLifecycle()
    @Environment(\.scenePhase) private var phase
    init() {
        let origin = AccountService.launchOrigin(ProcessInfo.processInfo.arguments)
        _store = State(initialValue: Hosts(
            systemScheme: UITraitCollection.current.userInterfaceStyle == .dark ? .dark : .light,
            service: AccountService(origin: origin)
        ))
    }
    var body: some Scene {
        WindowGroup {
            AppRootView().environment(store)
                .onChange(of: phase, initial: true) { old, value in
                    lifecycle.handleChange(from: old, to: value, store: store, grace: grace)
                }
        }
    }
}

@MainActor
struct SceneLifecycle {
    private var backgrounded = false
    private var suspendedInBackground = false

    mutating func handleChange(from old: ScenePhase, to value: ScenePhase, store: Hosts, grace: BackgroundGrace) {
        store.keepAwake.setAppActive(value == .active)
        // Inactive alone is not leaving: Control Center, the app switcher and system prompts all pass through it.
        if value == .background {
            backgrounded = true
            suspendedInBackground = false
            grace.begin(store)
        } else if value == .active || old == .background {
            grace.end()
            if old == .background && !store.active {
                suspendedInBackground = true
            }
            let resumeFromGrace = backgrounded && value == .active && store.active && !suspendedInBackground
            if value == .active {
                backgrounded = false
                suspendedInBackground = false
            }
            store.setActive(true)
            if resumeFromGrace {
                store.handleForegroundReturn()
            }
        }
        store.setSceneActive(value == .active)
    }
}

// iOS lets a backgrounded app run for about 30 seconds. Connections stay up for that time, so a quick trip to
// another app costs nothing, then close cleanly instead of freezing with the socket open.
@MainActor final class BackgroundGrace {
    private var task = UIBackgroundTaskIdentifier.invalid
    func begin(_ store: Hosts) {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Runner connections") { [weak self] in
            Task { @MainActor in
                await store.suspend()
                self?.end()
            }
        }
        if task == .invalid { Task { await store.suspend() } }
    }
    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

private struct AppRootView: View {
    @State private var showsLaunch = true

    var body: some View {
        ContentView()
            .overlay {
                if showsLaunch {
                    LaunchCover { showsLaunch = false }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
