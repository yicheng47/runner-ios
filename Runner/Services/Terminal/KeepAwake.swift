import Foundation
import SwiftUI
import UIKit

@MainActor
final class KeepAwakeController {
    private var activeTokens = Set<UUID>()
    private var isAppActive = true
    private var isPreferenceEnabled: Bool
    private let apply: @MainActor (Bool) -> Void

    private(set) var isIdleTimerDisabled = false

    init(
        enabled: Bool = true,
        apply: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.isPreferenceEnabled = enabled
        self.apply = apply ?? { UIApplication.shared.isIdleTimerDisabled = $0 }
    }

    func enterSession(_ token: UUID = UUID()) {
        activeTokens.insert(token)
        reconcile()
    }

    func leaveSession(_ token: UUID) {
        activeTokens.remove(token)
        reconcile()
    }

    func setAppActive(_ active: Bool) {
        isAppActive = active
        reconcile()
    }

    func setPreferenceEnabled(_ enabled: Bool) {
        isPreferenceEnabled = enabled
        reconcile()
    }

    private func reconcile() {
        let desired = isAppActive && isPreferenceEnabled && !activeTokens.isEmpty
        guard desired != isIdleTimerDisabled else { return }
        isIdleTimerDisabled = desired
        apply(desired)
    }
}

private struct KeepAwakeSessionModifier: ViewModifier {
    @Environment(Hosts.self) private var store
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { store.keepAwake.enterSession(token) }
            .onDisappear { store.keepAwake.leaveSession(token) }
    }
}

extension View {
    func keepTerminalSessionAwake() -> some View {
        modifier(KeepAwakeSessionModifier())
    }
}
