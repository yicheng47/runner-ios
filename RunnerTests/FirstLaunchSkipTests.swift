import Foundation
import os
import SwiftUI
import Testing
import UIKit
@testable import Runner

private final class DiscoveryStubHTTP: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(domain: String, handler: @escaping Handler) {
        handlers.withLock { $0["\(domain).test"] = handler }
    }

    static func unregister(domain: String) {
        _ = handlers.withLock { $0.removeValue(forKey: "\(domain).test") }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.handlers.withLock { $0[host] }
        let req = request
        guard let url = req.url, let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        DispatchQueue.global().async {
            do {
                let (code, data) = try handler(req)
                let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

private final class ApprovalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var approved = false

    func approve() {
        lock.withLock { approved = true }
    }

    func reset() {
        lock.withLock { approved = false }
    }

    var isApproved: Bool {
        lock.withLock { approved }
    }
}

@MainActor
@Suite(.serialized)
struct FirstLaunchSkipTests {
    nonisolated private static let sampleFingerprint = "630d cd29 66c4 3366 9112"

    private func makeService(domain: String) -> AccountService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DiscoveryStubHTTP.self]
        return AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config))
    }

    private func findNavigationController(in root: UIViewController?) -> UINavigationController? {
        guard let root else { return nil }
        if let nav = root as? UINavigationController { return nav }
        for child in root.children {
            if let nav = findNavigationController(in: child) { return nav }
        }
        return nil
    }

    @Test func freshLaunchAndPersistedOfflineSkipAndSignedInInvariants() async throws {
        let suite = "FirstLaunchSkipOffline.\(UUID().uuidString)"
        let domain = "firstlaunch-offline-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let httpCount = OSAllocatedUnfairLock(initialState: 0)
        let directoryShouldFail = OSAllocatedUnfairLock(initialState: true)
        let directoryGate = DispatchSemaphore(value: 0)
        let directoryStarted = OSAllocatedUnfairLock(initialState: false)

        DiscoveryStubHTTP.register(domain: domain) { request in
            httpCount.withLock { $0 += 1 }
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") { return (200, Data("{}".utf8)) }
            directoryStarted.withLock { $0 = true }
            _ = directoryGate.wait(timeout: .now() + 5)
            if directoryShouldFail.withLock({ $0 }) {
                return (503, Data(#"{"code":"unavailable","message":"Offline"}"#.utf8))
            }
            return (200, Data("{}".utf8))
        }
        defer {
            directoryGate.signal()
            DiscoveryStubHTTP.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }

        var connectionCount = 0
        let hosts = Hosts(
            defaults: defaults,
            service: makeService(domain: domain),
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in
                connectionCount += 1
                return MockConnection(scripted: true)
            }
        )
        defer { hosts.setActive(false) }

        // Fresh signed-out launch leads with FirstLaunchView.
        #expect(!hosts.hasSkippedFirstLaunch)
        #expect(!hosts.hasContent)
        #expect(!hosts.needsPairing)

        // Skipping opens Sessions immediately with PairingGuide, even offline and with zero network/connection activity.
        hosts.setActive(true)
        hosts.skipFirstLaunch()
        try await Task.sleep(for: .milliseconds(30))
        #expect(hosts.hasSkippedFirstLaunch)
        #expect(hosts.hasContent)
        #expect(hosts.needsPairing)
        #expect(!hosts.isLoadingDirectory)
        #expect(!hosts.isDirectoryUnavailable)
        #expect(hosts.computerPillStatus(nil).text == "Pair a computer to start")
        #expect(hosts.computersSummary == "None paired")
        #expect(httpCount.withLock { $0 } == 0)
        #expect(connectionCount == 0)

        // Relaunch with the same UserDefaults restores Skip directly into Sessions + PairingGuide.
        let relaunched = Hosts(
            defaults: defaults,
            service: makeService(domain: domain),
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults)
        )
        #expect(relaunched.hasSkippedFirstLaunch)
        #expect(relaunched.hasContent)
        #expect(relaunched.needsPairing)
        #expect(relaunched.computerPillStatus(nil).text == "Pair a computer to start")
        #expect(relaunched.computersSummary == "None paired")

        // When signed in after Skip, signed-in loading and directory-unavailable invariants stay intact.
        try keychain.saveDeviceCredential("tok-signed-in")
        let signedInAfterSkip = Hosts(
            defaults: defaults,
            service: makeService(domain: domain),
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults)
        )
        defer { signedInAfterSkip.setActive(false) }
        #expect(signedInAfterSkip.hasSkippedFirstLaunch)
        #expect(signedInAfterSkip.hasContent)
        #expect(signedInAfterSkip.isLoadingDirectory)
        #expect(!signedInAfterSkip.needsPairing, "signed-in directory loading must not flash PairingGuide")

        signedInAfterSkip.setActive(true)
        for _ in 0..<200 where !directoryStarted.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!signedInAfterSkip.needsPairing)

        // Directory failure keeps needsPairing false and shows directory-unavailable state.
        directoryGate.signal()
        for _ in 0..<200 where signedInAfterSkip.isLoadingDirectory {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(signedInAfterSkip.isDirectoryUnavailable)
        #expect(!signedInAfterSkip.needsPairing)

        // Empty successful directory enables PairingGuide.
        directoryShouldFail.withLock { $0 = false }
        directoryGate.signal()
        await signedInAfterSkip.refreshComputers()
        #expect(!signedInAfterSkip.isDirectoryUnavailable)
        #expect(signedInAfterSkip.needsPairing)

        // Signing out after Skip stays on Sessions with PairingGuide instead of reverting to FirstLaunchView.
        await signedInAfterSkip.signOut()
        #expect(signedInAfterSkip.account.credential == nil)
        #expect(signedInAfterSkip.hasSkippedFirstLaunch)
        #expect(signedInAfterSkip.hasContent)
        #expect(signedInAfterSkip.needsPairing)
    }

    @Test(arguments: [false, true])
    func signInToFindComputersRoutesToComputersAndLoadsDirectory(_ startAfterSkip: Bool) async throws {
        let suite = "FirstLaunchDiscovery.\(UUID().uuidString)"
        let domain = "firstlaunch-discover-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let origin = "https://\(domain).test"
        let gate = ApprovalGate()
        let directoryRequests = OSAllocatedUnfairLock(initialState: 0)

        DiscoveryStubHTTP.register(domain: domain) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") { return (200, Data("{}".utf8)) }
            if path.hasSuffix("StartEnrollment") {
                return (200, Data(#"{"deviceCode":"dev-disc","userCode":"BCDF-GHJK","verificationUri":"\#(origin)/add","verificationUriComplete":"\#(origin)/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
            }
            if path.hasSuffix("PollEnrollment") {
                if gate.isApproved {
                    return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000010","credential":"cred-discovery","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
                }
                return (200, Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8))
            }
            directoryRequests.withLock { $0 += 1 }
            return (200, Data(#"{"hosts":[{"id":"7","name":"Mac Studio","fingerprint":"\#(Self.sampleFingerprint)","online":true,"info":{"platform":"macos"}}]}"#.utf8))
        }
        defer {
            DiscoveryStubHTTP.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }

        let service = makeService(domain: domain)
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in
            try await Task.sleep(for: .milliseconds(10))
        })
        let store = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { store.setActive(false) }

        if startAfterSkip {
            store.skipFirstLaunch()
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func pump(_ ms: Int = 30) async throws {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(ms))
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        try await pump(50)
        #expect(store.hasContent == startAfterSkip)

        store.signInToFindComputers()
        #expect(store.hasPendingComputerDiscoveryAfterSignIn)
        for _ in 0..<60 where !account.showingSignIn || controller.presentedViewController == nil {
            try await pump(20)
        }
        #expect(controller.presentedViewController != nil)

        gate.approve()
        for _ in 0..<120 where store.account.credential == nil || !store.hasLoadedDirectory || controller.presentedViewController != nil {
            try await pump(25)
        }

        #expect(store.account.credential == "cred-discovery")
        #expect(!store.hasPendingComputerDiscoveryAfterSignIn)
        #expect(store.hasContent)
        #expect(store.path == [.settingsPage(.computers)])
        #expect(directoryRequests.withLock { $0 } >= 1)
        #expect(store.unpairedHosts.count == 1)
        #expect(store.unpairedHosts.first?.name == "Mac Studio")

        let nav = try #require(findNavigationController(in: controller))
        for _ in 0..<40 where nav.viewControllers.count < 2 {
            try await pump(25)
        }
        #expect(nav.viewControllers.count == 2, "NavigationStack must push Computers onto SessionsView")
    }

    @Test func cancelClearsDiscoveryIntentAndNormalSettingsSignInStaysAtRoot() async throws {
        let suite = "FirstLaunchCancelAndSettings.\(UUID().uuidString)"
        let domain = "firstlaunch-cancel-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let origin = "https://\(domain).test"
        let gate = ApprovalGate()

        DiscoveryStubHTTP.register(domain: domain) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") { return (200, Data("{}".utf8)) }
            if path.hasSuffix("StartEnrollment") {
                return (200, Data(#"{"deviceCode":"dev-cancel","userCode":"BCDF-GHJK","verificationUri":"\#(origin)/add","verificationUriComplete":"\#(origin)/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
            }
            if path.hasSuffix("PollEnrollment") {
                if gate.isApproved {
                    return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000011","credential":"cred-settings","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
                }
                return (200, Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8))
            }
            return (200, Data("{}".utf8))
        }
        defer {
            DiscoveryStubHTTP.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }

        let service = makeService(domain: domain)
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in
            try await Task.sleep(for: .milliseconds(10))
        })
        let store = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { store.setActive(false) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func pump(_ ms: Int = 30) async throws {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(ms))
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        // 1) Start discovery sign-in from FirstLaunchView, then cancel -> clears intent and stays on FirstLaunchView.
        store.signInToFindComputers()
        #expect(store.hasPendingComputerDiscoveryAfterSignIn)
        for _ in 0..<60 where controller.presentedViewController == nil { try await pump(20) }
        account.cancel()
        for _ in 0..<60 where controller.presentedViewController != nil { try await pump(20) }
        #expect(!store.hasPendingComputerDiscoveryAfterSignIn)
        #expect(!store.hasContent)
        #expect(store.path.isEmpty)

        // 2) Skip to Sessions, start discovery sign-in from PairingGuide, then cancel -> clears intent and returns to SessionsView.
        store.skipFirstLaunch()
        try await pump(40)
        store.signInToFindComputers()
        #expect(store.hasPendingComputerDiscoveryAfterSignIn)
        for _ in 0..<60 where controller.presentedViewController == nil { try await pump(20) }
        account.cancel()
        for _ in 0..<60 where controller.presentedViewController != nil { try await pump(20) }
        #expect(!store.hasPendingComputerDiscoveryAfterSignIn)
        #expect(store.hasContent && store.needsPairing)
        #expect(store.path.isEmpty)

        // 3) Open Settings, use normal Settings sign-in -> path resets to [] (Sessions), NOT Computers.
        store.path = [.settings]
        try await pump(40)
        gate.approve()
        store.account.signIn()
        for _ in 0..<120 where store.account.credential == nil || controller.presentedViewController != nil {
            try await pump(25)
        }
        #expect(store.account.credential == "cred-settings")
        #expect(!store.hasPendingComputerDiscoveryAfterSignIn)
        #expect(store.path.isEmpty, "normal Settings sign-in must keep store.path = []")
    }

    @Test func incomingPairLinkAndSignInForPairingTakePrecedenceOverDiscovery() async throws {
        let suite = "FirstLaunchPairPrecedence.\(UUID().uuidString)"
        let domain = "firstlaunch-pair-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let origin = "https://\(domain).test"
        let gate = ApprovalGate()

        DiscoveryStubHTTP.register(domain: domain) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") { return (200, Data("{}".utf8)) }
            if path.hasSuffix("StartEnrollment") {
                return (200, Data(#"{"deviceCode":"dev-pair","userCode":"BCDF-GHJK","verificationUri":"\#(origin)/add","verificationUriComplete":"\#(origin)/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
            }
            if path.hasSuffix("PollEnrollment") {
                if gate.isApproved {
                    return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000012","credential":"cred-pair","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
                }
                return (200, Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8))
            }
            return (200, Data("{}".utf8))
        }
        defer {
            DiscoveryStubHTTP.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }

        let service = makeService(domain: domain)
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in
            try await Task.sleep(for: .milliseconds(10))
        })
        let store = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { store.setActive(false) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func pump(_ ms: Int = 30) async throws {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(ms))
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        // 1) Incoming runner://pair while discovery SignInView is showing clears discovery intent and opens PairingView.
        store.signInToFindComputers()
        #expect(store.hasPendingComputerDiscoveryAfterSignIn)
        for _ in 0..<60 where controller.presentedViewController == nil { try await pump(20) }

        let relayLink = PairingLink(
            fingerprint: Self.sampleFingerprint,
            secret: MockConnection.pairingSecret,
            name: "Mac Studio",
            relayHostID: "5",
            origin: origin
        )
        store.handleIncomingURL(URL(string: try relayLink.encode())!)
        #expect(!store.hasPendingComputerDiscoveryAfterSignIn)
        #expect(!account.showingSignIn)
        #expect(store.pairingPresentation?.start == .link(parsed: relayLink, error: nil))
        for _ in 0..<80 where controller.presentedViewController == nil { try await pump(25) }

        // 2) signInForPairing clears any discovery intent and resumes PairingView (path = []) rather than opening Computers.
        store.signInToFindComputers()
        #expect(store.hasPendingComputerDiscoveryAfterSignIn)
        store.signInForPairing(relayLink)
        #expect(!store.hasPendingComputerDiscoveryAfterSignIn)
        #expect(store.pendingPairingLinkAfterSignIn == relayLink)

        gate.approve()
        for _ in 0..<120 where store.account.credential == nil || store.pairingPresentation == nil {
            try await pump(25)
        }
        #expect(store.account.credential == "cred-pair")
        #expect(store.path.isEmpty)
        #expect(store.pairingPresentation?.start == .link(parsed: relayLink, error: nil))
    }
}
