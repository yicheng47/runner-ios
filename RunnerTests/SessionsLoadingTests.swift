import Foundation
import Testing
@testable import Runner

@MainActor struct SessionsLoadingTests {
    private let mac = MockData.mac, pc = MockData.pc

    private func directory(_ account: MockAccount) async throws {
        account.hosts.setActive(true)
        for _ in 0..<200 where account.hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!account.hosts.isLoadingDirectory)
    }

    @Test(arguments: ["fresh", "legacy", "named"])
    func directoryLoadingUsesTheRememberedNameOnlyWithItsID(_ saved: String) throws {
        let suite = "SessionsLoadingTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        if saved != "fresh" { defaults.set(mac.rawValue, forKey: "sessionsComputer.v1") }
        if saved == "named" { defaults.set("MacBook Pro", forKey: "sessionsComputerName.v1") }
        let account = try MockAccount([], defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(store.isLoadingDirectory && store.isLoadingSessions && !store.needsPairing)
        #expect(store.openSessionsHost == nil)
        #expect(store.sessionsComputerName == (saved == "named" ? "MacBook Pro" : nil))
    }

    @Test func directoryAndSelectionSaveAndReplaceTheRememberedName() async throws {
        let suite = "SessionsLoadingTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(mac.rawValue, forKey: "sessionsComputer.v1")
        defaults.set("Old name", forKey: "sessionsComputerName.v1")
        let account = try MockAccount([.init(id: mac, name: "Renamed Mac"), .init(id: pc, name: "DEMO-PC")], defaults: defaults)
        defer { account.finish() }
        #expect(account.hosts.sessionsComputerName == "Old name")
        try await directory(account)
        #expect(account.hosts.sessionsComputerName == "Renamed Mac")
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == "Renamed Mac")
        account.hosts.selectSessionsHost(pc)
        #expect(account.hosts.sessionsComputerName == "DEMO-PC")
        #expect(defaults.string(forKey: "sessionsComputer.v1") == pc.rawValue)
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == "DEMO-PC")
        let restored = try MockAccount([], defaults: defaults)
        defer { restored.finish() }
        #expect(restored.hosts.isLoadingSessions && restored.hosts.sessionsComputerName == "DEMO-PC")
        await account.hosts.signOut()
        #expect(account.hosts.sessionsComputerName == nil && !account.hosts.isLoadingSessions)
        #expect(defaults.string(forKey: "sessionsComputer.v1") == nil && defaults.string(forKey: "sessionsComputerName.v1") == nil)
    }

    @Test(arguments: [true, false])
    func aRemovedComputerIsReplacedOrClearedWhenTheDirectoryArrives(_ replacementOnline: Bool) async throws {
        let suite = "SessionsLoadingTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("removed", forKey: "sessionsComputer.v1")
        defaults.set("Old computer", forKey: "sessionsComputerName.v1")
        let account = try MockAccount([.init(id: mac, name: "Current Mac", online: replacementOnline)], defaults: defaults)
        defer { account.finish() }
        try await directory(account)
        #expect(account.hosts.openSessionsHost == (replacementOnline ? mac : nil))
        #expect(account.hosts.sessionsComputerName == (replacementOnline ? "Current Mac" : nil))
        #expect(defaults.string(forKey: "sessionsComputer.v1") == (replacementOnline ? mac.rawValue : nil))
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == (replacementOnline ? "Current Mac" : nil))
        if !replacementOnline { #expect(!account.hosts.isLoadingSessions && !account.hosts.needsPairing) }
    }

    @Test func loadingFollowsTheOpenComputerUntilItsOverviewArrives() async throws {
        let account = try MockAccount([.init(id: mac, name: "Mac"), .init(id: pc, name: "PC")], connection: { _ in MockConnection(connects: false) })
        defer { account.finish() }
        let store = account.hosts
        try await directory(account)
        let first = try #require(store.computer(mac)), second = try #require(store.computer(pc))
        #expect(store.openSessionsHost == mac && store.sessionsComputerName == "Mac")
        #expect(store.isLoadingSessions && first.isLoadingOverview && !second.isLoadingOverview && !second.isRunning)
        first.applyOverview(MockData.empty)
        #expect(!store.isLoadingSessions && !second.isLoadingOverview && !second.isRunning)
        store.selectSessionsHost(pc)
        #expect(store.isLoadingSessions && second.isLoadingOverview && store.sessionsComputerName == "PC")
        #expect(!first.isRunning && first.overview == nil)
        second.applyOverview(MockData.empty)
        #expect(!store.isLoadingSessions)
        for _ in 0..<200 where !(await account.connection(pc).hasClient) { await Task.yield() }
        await account.connection(pc).state(.reconnecting)
        #expect(second.isReconnecting && !second.isLoadingOverview && !store.isLoadingSessions)
        await account.connection(pc).state(.disconnected)
        #expect(!store.isLoadingSessions && second.overview != nil)
    }

    @Test func failedOrOfflineComputerEndsTheInitialLoadingState() async throws {
        let account = try MockAccount([.init(id: mac, name: "Mac")], connection: { _ in MockConnection(connects: false) })
        defer { account.finish() }
        try await directory(account)
        let store = account.hosts, connection = account.connection(mac)
        for _ in 0..<200 where !(await connection.hasClient) { await Task.yield() }
        for state in [ConnectionState.offline, .disconnected, .badHandshake, .notFound, .unknownDevice, .unsupportedVersion, .signedOut, .reconnecting] {
            await connection.state(.connecting)
            #expect(store.isLoadingSessions)
            await connection.state(state)
            #expect(!store.isLoadingSessions && store.computer(mac)?.isLoadingOverview == false)
            await connection.state(.reconnecting)
            #expect(!store.isLoadingSessions && store.computer(mac)?.isLoadingOverview == false)
        }
        await connection.state(.connecting)
        #expect(store.isLoadingSessions)
        await store.computer(mac)?.stop()
        #expect(!store.isLoadingSessions)
    }

    @Test(arguments: ["unpaired", "offline", "empty"])
    func settledDirectoryDoesNotLoadWhenPairingIsNeededOrNothingIsOnline(_ result: String) async throws {
        let account = try MockAccount(result == "empty" ? [] : [.init(id: mac, name: "Mac", online: result != "offline", paired: result != "unpaired")])
        defer { account.finish() }
        try await directory(account)
        #expect(!account.hosts.isLoadingSessions && account.hosts.openSessionsHost == nil)
        #expect(account.hosts.needsPairing == (result != "offline"))
        #expect(account.hosts.sessionsComputerName == nil)
    }

    @Test(arguments: [true, false])
    func initialFailurePreservesRememberedNameUntilDirectorySettlesAndReplacesRemovedHost(_ replacementOnline: Bool) async throws {
        let suite = "SessionsDirectoryRecovery.\(UUID().uuidString)"
        let domain = "dirfail-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("removed", forKey: "sessionsComputer.v1")
        defaults.set("Old computer", forKey: "sessionsComputerName.v1")
        let keychain = KeychainStore(service: suite)
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Current Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairing)
        ScopedDirectoryProtocol.setMode(.fail, at: domain)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScopedDirectoryProtocol.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            ScopedDirectoryProtocol.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairing.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }

        #expect(!hosts.isLoadingDirectory && !hosts.isLoadingSessions)
        #expect(!hosts.needsPairing && hosts.isDirectoryUnavailable)
        #expect(hosts.sessionsComputerName == "Old computer")
        #expect(defaults.string(forKey: "sessionsComputer.v1") == "removed")
        #expect(hosts.computerPillStatus(nil).text == "Unavailable")

        let currentID = HostID(rawValue: pairing.fingerprint)
        ScopedDirectoryProtocol.setMode(.host(id: "1", name: "Current Mac", fingerprint: pairing.fingerprint, online: replacementOnline), at: domain)
        await hosts.refreshComputers()

        #expect(!hosts.isDirectoryUnavailable && hosts.directoryError == nil && !hosts.needsPairing)
        #expect(hosts.openSessionsHost == (replacementOnline ? currentID : nil))
        #expect(hosts.sessionsComputerName == (replacementOnline ? "Current Mac" : nil))
        #expect(defaults.string(forKey: "sessionsComputer.v1") == (replacementOnline ? currentID.rawValue : nil))
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == (replacementOnline ? "Current Mac" : nil))
        if !replacementOnline {
            #expect(hosts.computerPillStatus(nil).text == "None online")
        }
    }
}

private final class ScopedDirectoryProtocol: URLProtocol, @unchecked Sendable {
    enum Mode: Sendable { case fail, host(id: String, name: String, fingerprint: String, online: Bool) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var modes: [String: Mode] = [:]
    static func setMode(_ mode: Mode, at domain: String) { lock.lock(); modes["\(domain).test"] = mode; lock.unlock() }
    static func remove(_ domain: String) { lock.lock(); modes["\(domain).test"] = nil; lock.unlock() }
    private static func mode(for host: String?) -> Mode? { lock.lock(); defer { lock.unlock() }; return host.flatMap { modes[$0] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mode = Self.mode(for: request.url?.host) ?? .fail
        if request.url?.path.hasSuffix("SignOutClient") == true {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8)); client?.urlProtocolDidFinishLoading(self)
            return
        }
        switch mode {
        case .fail:
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"code":"unavailable","message":"Offline"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .host(let id, let name, let fingerprint, let online):
            let body = "{\"hosts\":[{\"id\":\"\(id)\",\"name\":\"\(name)\",\"fingerprint\":\"\(fingerprint)\",\"online\":\(online),\"info\":{}}]}"
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
