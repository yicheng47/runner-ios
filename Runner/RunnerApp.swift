import SwiftUI

@main
struct RunnerApp: App {
    @State private var store: Hosts
    @State private var grace = BackgroundGrace()
    @State private var lifecycle = SceneLifecycle()
    @Environment(\.scenePhase) private var phase
    init() {
        let origin = AccountService.launchOrigin(ProcessInfo.processInfo.arguments)
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        _store = State(initialValue: Hosts(
            systemScheme: UITraitCollection.current.userInterfaceStyle == .dark ? .dark : .light,
            service: AccountService(origin: origin),
            syncsAppLocale: !isRunningTests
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
            if (old == .background || backgrounded) && !store.active {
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
        store.telemetry.setForeground(value == .active)
    }
}

// Short background teardown budget: close routes cleanly without Detach so the host releases control
// immediately while preserving its 60-second terminalResume buffer, then end the background task.
@MainActor final class BackgroundGrace {
    static let defaultTeardownBudget: Duration = .seconds(2)

    private var task = UIBackgroundTaskIdentifier.invalid
    private var teardownWait: Task<Void, Never>?
    private var budgetTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private let teardownBudget: Duration

    init(teardownBudget: Duration = BackgroundGrace.defaultTeardownBudget) {
        self.teardownBudget = teardownBudget
    }

    var isActive: Bool { task != .invalid || teardownWait != nil || budgetTask != nil }

    func begin(_ store: Hosts) {
        guard teardownWait == nil, budgetTask == nil, task == .invalid else { return }
        generation &+= 1
        let token = generation
        let teardown = store.beginBackgroundSuspend()
        task = UIApplication.shared.beginBackgroundTask(withName: "Runner connections") { [weak self] in
            Task { @MainActor in
                self?.finish(token: token)
            }
        }
        let budget = teardownBudget
        teardownWait = Task { @MainActor [weak self] in
            await teardown.value
            self?.finish(token: token)
        }
        budgetTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: budget) } catch { return }
            self?.finish(token: token)
        }
    }

    func end() {
        generation &+= 1
        teardownWait?.cancel()
        teardownWait = nil
        budgetTask?.cancel()
        budgetTask = nil
        endBackgroundTask()
    }

    private func finish(token: UInt64) {
        guard generation == token else { return }
        generation &+= 1
        teardownWait?.cancel()
        teardownWait = nil
        budgetTask?.cancel()
        budgetTask = nil
        endBackgroundTask()
    }

    private func endBackgroundTask() {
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
