import AuthenticationServices
import Foundation
import Observation
import UIKit

@MainActor @Observable
final class AccountStore: NSObject, ASWebAuthenticationPresentationContextProviding {
    private(set) var credential: String? {
        didSet { signOutFailed = false }
    }
    private(set) var account: Account?
    private(set) var identity: DeviceIdentity?
    private(set) var enrollment: Enrollment?
    private(set) var deadline: Date?
    private(set) var message: String?
    private var signOutFailed = false
    var signOutMessage: String? {
        signOutFailed ? AppLocale.string("Couldn’t remove the device credential. Try signing out again.") : nil
    }
    private(set) var starting = false
    private(set) var signInEpoch: UInt64 = 0
    var showingSignIn = false
    let service: AccountService
    let keychain: KeychainStore
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var web: ASWebAuthenticationSession?
    @ObservationIgnored private var revocations: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let sleep: @Sendable (Double) async throws -> Void
    private let presentWebSession: Bool
    init(service: AccountService, keychain: KeychainStore, presentWebSession: Bool = true, sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.service = service; self.keychain = keychain
        self.presentWebSession = presentWebSession; self.sleep = sleep
        let credential = try? keychain.deviceCredential()
        let identity = credential == nil ? nil : try? keychain.deviceIdentity()
        self.credential = credential; self.identity = identity
        account = identity?.account
    }
    func signIn() {
        showingSignIn = true
        guard enrollment == nil, !starting else { return }
        starting = true; message = nil; generation += 1
        let token = generation
        polling = Task {
            defer { if token == generation { starting = false } }
            do {
                let pending = Array(revocations.values)
                for task in pending { task.cancel() }
                for task in pending { await task.value }
                guard !Task.isCancelled, token == generation else { return }
                let value = try await service.start()
                guard !Task.isCancelled, token == generation else { return }
                enrollment = value; deadline = Date().addingTimeInterval(value.expiresIn); starting = false
                openPage()
                var interval = max(1, value.interval)
                while !Task.isCancelled, token == generation {
                    try await sleep(interval)
                    guard let deadline, Date() < deadline else { finish(AppLocale.string("This code expired. Start sign-in again.")); return }
                    do {
                        let result = try await service.poll(value.deviceCode)
                        guard !Task.isCancelled, token == generation else { return }
                        switch result.state {
                        case "ENROLLMENT_STATE_APPROVED":
                            guard let credential = result.credential, !credential.isEmpty,
                                  let clientId = result.clientId, let relayUrl = result.relayUrl, service.acceptsRelayURL(relayUrl), let account = result.account else {
                                throw ServiceFailure(code: "invalid_argument", message: AppLocale.string("Hub returned an incomplete enrollment."))
                            }
                            let previousCredential = self.credential
                            let identity = DeviceIdentity(clientId: clientId, relayUrl: relayUrl, account: account)
                            try keychain.saveDeviceIdentity(identity)
                            try keychain.saveDeviceCredential(credential)
                            self.identity = identity; self.credential = credential; self.account = account
                            signInEpoch &+= 1
                            finish(nil); showingSignIn = false
                            if let previousCredential, previousCredential != credential {
                                var pending = (try? keychain.pendingSignOuts()) ?? []
                                if !pending.contains(previousCredential) {
                                    pending.append(previousCredential)
                                    try? keychain.savePendingSignOuts(pending)
                                }
                                _ = revoke(previousCredential)
                            }
                            return
                        case "ENROLLMENT_STATE_DENIED": finish(AppLocale.string("Sign-in was denied. Start again when you’re ready.")); return
                        case "ENROLLMENT_STATE_EXPIRED": finish(AppLocale.string("This code expired. Start sign-in again.")); return
                        default: break
                        }
                    } catch let error as ServiceFailure {
                        if error.code == "resource_exhausted" { interval = max(interval + 5, error.retryAfter ?? 0) }
                        else if ["unavailable", "internal", "unknown"].contains(error.code) { interval = min(60, interval * 2) }
                        else { throw error }
                    } catch is CancellationError { return }
                    catch { interval = min(60, interval * 2) }
                }
            } catch is CancellationError {} catch { if token == generation { finish(error.localizedDescription) } }
        }
    }
    func openPage() {
        guard let url = enrollment?.verificationUriComplete else { return }
        guard url.scheme == service.origin.scheme, url.host == service.origin.host, url.port == service.origin.port else {
            message = AppLocale.string("Hub returned a sign-in link outside this service."); return
        }
        guard presentWebSession else { return }
        web?.cancel()
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "runner-sign-in") { _, _ in }
        session.prefersEphemeralWebBrowserSession = true
        session.presentationContextProvider = self
        web = session
        if !session.start() { message = AppLocale.string("The sign-in page couldn’t open. Try again or approve on another device.") }
    }
    func cancel() { generation += 1; polling?.cancel(); polling = nil; finish(nil); showingSignIn = false }
    private func finish(_ text: String?) {
        web?.cancel(); web = nil; enrollment = nil; deadline = nil; message = text; starting = false
    }
    enum LocalSignOut: Equatable {
        case failed
        case signedOut(String?)
    }
    func beginSignOut() -> LocalSignOut {
        let saved = credential
        if let saved {
            var previousQueue: [String]?
            do {
                let pending = try keychain.pendingSignOuts()
                if !pending.contains(saved) {
                    try keychain.savePendingSignOuts(pending + [saved])
                    previousQueue = pending
                }
                try keychain.deleteDeviceCredential()
            } catch {
                if let previousQueue { try? keychain.savePendingSignOuts(previousQueue) }
                signOutFailed = true
                return .failed
            }
        }
        cancel(); credential = nil; account = nil; identity = nil
        return .signedOut(saved)
    }
    func finishSignOut(_ saved: String?) async {
        guard let saved else { return }
        await revoke(saved)?.value
    }
    private func revoke(_ saved: String) -> Task<Void, Never>? {
        guard !starting, enrollment == nil, credential != saved else { return nil }
        if let task = revocations[saved] { return task }
        let task = Task {
            defer { revocations[saved] = nil }
            do { try await service.signOut(saved) }
            catch let error as ServiceFailure where error.code == "unauthenticated" {}
            catch { return }
            if let pending = try? keychain.pendingSignOuts() { try? keychain.savePendingSignOuts(pending.filter { $0 != saved }) }
        }
        revocations[saved] = task
        return task
    }
    func retrySignOuts() {
        guard let pending = try? keychain.pendingSignOuts(), !pending.isEmpty else { return }
        // A failed rollback can leave the active credential queued even if startup couldn't read it.
        let stored: String?
        do { stored = try keychain.deviceCredential() } catch { return }
        for credential in pending where credential != stored { _ = revoke(credential) }
    }
    func removed() {
        cancel(); credential = nil; account = nil; identity = nil
        try? keychain.deleteDeviceCredential()
        message = ConnectionState.signedOut.message; showingSignIn = true
    }
    func clearInvalidCredential() {
        cancel(); credential = nil; account = nil; identity = nil
        try? keychain.deleteDeviceCredential()
    }
    func signOut() async {
        guard case .signedOut(let saved) = beginSignOut() else { return }
        await finishSignOut(saved)
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
}
