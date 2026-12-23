import CryptoKit
import Foundation
import os
import Security
import Testing
@testable import Runner

private struct PinSaveFailure: Error {}

private actor ConnectedWithoutPairedConnection: CompanionConnection {
    private(set) var receivedPairing: PairedComputer?
    private(set) var receivedSecret: PairingSecret?
    private var lifetime: CheckedContinuation<Void, Never>?
    private var stopped = false

    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        stopped = false
        receivedSecret = secret
        receivedPairing = pairing
        await deliver(.state(.connected))
        guard !stopped else { return }
        await withCheckedContinuation { lifetime = $0 }
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        throw RouteFailure(state: .disconnected)
    }

    func stop(detaching: [String]) async {
        stopped = true
        lifetime?.resume()
        lifetime = nil
    }
}

private actor PinClientEvents {
    private(set) var states: [ConnectionState] = []
    private(set) var routes: [RouteKind?] = []
    private(set) var paired: PairedComputer?

    func receive(_ event: HostEvent) async {
        switch event {
        case .state(let state): states.append(state)
        case .route(let route, _): routes.append(route)
        case .paired(let pairing, _): paired = pairing
        case .routeSwitching, .routeSwitched, .latency: break
        case .message(_, let applied): await applied.applied()
        }
    }
}

struct RelayPinPairingTests {
    private static func makeIdentity() -> (hostPriv: Data, hostPub: Data, fingerprint: String) {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let priv = hostKey.rawRepresentation
        let pub = hostKey.publicKey.rawRepresentation
        return (priv, pub, ComputerFingerprint.format(pub))
    }

    // MARK: - HostClient transport guarantees (opener split + never dials LAN in PIN mode)

    @Test func hostClientPinPairingNeverDialsLanAndNeverFallsBackToLan() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/relay/client")!
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac Studio",
            runnerVersion: "0.22.0",
            platform: "macos",
            features: ["overview"],
            lan: lanEndpoint
        )

        // 1. Plan includes LAN ahead of Relay -> PIN mode skips LAN completely and sends 0x03 on Relay.
        let lanRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let relayRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let events = PinClientEvents()
        let client = HostClient(
            planProvider: {
                RoutePlan(targets: [
                    .lan(lanEndpoint),
                    .relay(url: relayURL, hostID: "42", credential: "cred"),
                ])
            },
            routeFactory: { target in
                target.isDirect ? lanRoute : relayRoute
            }
        )
        let runTask = Task {
            await client.run(
                secret: PairingSecret(mode: .pin, value: "246810"),
                pairing: nil,
                name: "iPhone",
                fingerprint: id.fingerprint,
                deliver: { await events.receive($0) }
            )
        }
        for _ in 0..<200 where !(await events.states.contains(.connected)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await lanRoute.openCount == 0, "PIN pairing must never dial LAN")
        #expect(await relayRoute.openCount == 1)
        #expect(await relayRoute.sentFrameKinds.first == 0x03)
        #expect(await events.routes.last == .relay)
        #expect(await events.paired?.fingerprint == id.fingerprint)
        await client.stop()
        await runTask.value

        // 2. Relay failure during PIN pairing never falls back to LAN even when LAN is in the plan.
        let lanFallback = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let failingRelay = ScriptedNoiseRoute(mode: .reject(.wrongPin))
        let failEvents = PinClientEvents()
        let failClient = HostClient(
            planProvider: {
                RoutePlan(targets: [
                    .relay(url: relayURL, hostID: "42", credential: "cred"),
                    .lan(lanEndpoint),
                ])
            },
            routeFactory: { target in
                target.isDirect ? lanFallback : failingRelay
            }
        )
        await failClient.run(
            secret: PairingSecret(mode: .pin, value: "999999"),
            pairing: nil,
            name: "iPhone",
            fingerprint: id.fingerprint,
            deliver: { await failEvents.receive($0) }
        )
        #expect(await lanFallback.openCount == 0, "PIN pairing must never fall back to LAN")
        #expect(await failingRelay.openCount == 1)
        #expect(await failEvents.states.last == .wrongPin)
        #expect(await failEvents.paired == nil)

        // 3. LAN-only plan in PIN mode dials zero routes and fails offline.
        let lanOnly = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let lanOnlyEvents = PinClientEvents()
        let lanOnlyClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint)]) },
            routeFactory: { _ in lanOnly }
        )
        await lanOnlyClient.run(
            secret: PairingSecret(mode: .pin, value: "246810"),
            pairing: nil,
            name: "iPhone",
            fingerprint: id.fingerprint,
            deliver: { await lanOnlyEvents.receive($0) }
        )
        #expect(await lanOnly.openCount == 0)
        #expect(await lanOnlyEvents.states.last == .offline)
    }

    @Test func linkOpenerSends0x08OverBothLanAndRelay() async throws {
        let id = Self.makeIdentity()
        let secret = "QkJCQkJCQkJCQkJCQkJCQg"
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/relay/client")!
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac Studio",
            runnerVersion: "0.22.0",
            platform: "macos",
            features: ["overview"],
            lan: lanEndpoint
        )

        for target in [
            DialTarget.lan(lanEndpoint),
            DialTarget.relay(url: relayURL, hostID: "7", credential: "cred"),
        ] {
            let route = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome, mode: .link))
            let events = PinClientEvents()
            let client = HostClient(
                planProvider: { RoutePlan(targets: [target]) },
                routeFactory: { _ in route }
            )
            let task = Task {
                await client.run(
                    secret: PairingSecret(mode: .link, value: secret),
                    pairing: nil,
                    name: "iPhone",
                    fingerprint: id.fingerprint,
                    deliver: { await events.receive($0) }
                )
            }
            for _ in 0..<200 where !(await events.states.contains(.connected)) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await route.sentFrameKinds.first == 0x08)
            #expect(await events.paired?.fingerprint == id.fingerprint)
            await client.stop()
            await task.value
        }
    }

    // MARK: - End-to-end Hosts PIN pairing: forced relay, post-pair LAN switch, rejects & link recovery

    @MainActor @Test func pinPairingForcesRelayThenFollowsRouteOrderAndOpensSessions() async throws {
        let id = Self.makeIdentity()
        let suite = "RelayPinOrder.\(UUID().uuidString)"
        let domain = "relaypin-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")

        let lanEndpoint = DirectEndpoint(address: "192.168.1.55", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac Studio",
            runnerVersion: "0.22.0",
            platform: "macos",
            features: ["overview", "terminalResume"],
            lan: lanEndpoint
        )
        let hostID = HostID(rawValue: id.fingerprint)
        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "42", name: "Mac Studio", info: .init(platform: "macos", runnerVersion: "0.22.0"), fingerprint: id.fingerprint, online: true)
        ], at: domain)

        let pairWelcomed = OSAllocatedUnfairLock(initialState: false)
        let relayPairRoute = ScriptedNoiseRoute(
            mode: .pair(hostPrivateKey: id.hostPriv, secret: "135790", welcome: welcome, mode: .pin),
            onRequest: { request in
                if case .hello = request {
                    pairWelcomed.withLock { $0 = true }
                }
            }
        )
        let lanConnectRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let lanDialsDuringPair = OSAllocatedUnfairLock(initialState: 0)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                if target.isDirect {
                    if !pairWelcomed.withLock({ $0 }) {
                        lanDialsDuringPair.withLock { $0 += 1 }
                    }
                    return lanConnectRoute
                }
                return relayPairRoute
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Global route order defaults to LAN -> Tailscale -> Relay.
        #expect(hosts.defaultRouteOrder == [.lan, .tailscale, .relay])

        // Even before pairing, pinPairingDialPlan contains only Relay.
        let pinPlan = hosts.pinPairingDialPlan(for: id.fingerprint)
        #expect(pinPlan.targets.count == 1)
        #expect(pinPlan.targets.allSatisfy { !$0.isDirect })

        // Start from Settings -> Computers and pair with PIN.
        hosts.path = [.settings, .settingsPage(.computers)]
        hosts.presentPinPairing(target: hostID)
        #expect(hosts.pairingPresentation?.start == .pin(hostID))

        await hosts.pair(pin: "135790", for: hostID)
        for _ in 0..<400 where !hosts.isPaired(hostID) || hosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(lanDialsDuringPair.withLock { $0 } == 0, "LAN must not be dialed during PIN pairing")
        #expect(await relayPairRoute.sentFrameKinds.first == 0x03)
        #expect(await lanConnectRoute.sentFrameKinds.first == 0x01)
        #expect(hosts.isPaired(hostID))
        #expect(hosts.pairingPresentation == nil)
        #expect(hosts.openSessionsHost == hostID)
        #expect(hosts.path.isEmpty, "PIN pairing opens the computer's sessions on success")
        #expect(hosts.computer(hostID)?.activeRoute == .lan, "After PIN pairing, normal route order switches to LAN via IK")

        // Saved Keychain key and LocalComputerDirectory entry match link pairing format.
        let savedKey = try #require(try keychain.computer(fingerprint: id.fingerprint))
        #expect(savedKey.fingerprint == id.fingerprint)
        #expect(savedKey.name == "Mac Studio")
        let localEntry = try #require(hosts.localDirectory.computers[id.fingerprint])
        #expect(localEntry.relay == .init(hostID: "42", origin: origin))
        #expect(localEntry.lan == LearnedEndpoint(endpoint: lanEndpoint, autoLearned: true))
    }

    @MainActor @Test func pinRejectsAndTransportTimeoutsMapCleanlyAndLinkRecoveryStillPairs() async throws {
        let id = Self.makeIdentity()
        let suite = "RelayPinRejects.\(UUID().uuidString)"
        let domain = "relaypinrej-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")

        let hostID = HostID(rawValue: id.fingerprint)
        let linkSecret = "QkJCQkJCQkJCQkJCQkJCQg"
        let welcome = Companion.Welcome(version: 1, name: "Mac Studio", runnerVersion: "0.22.0", platform: "macos", features: ["overview"])
        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "9", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        ], at: domain)

        let nextRoute = OSAllocatedUnfairLock<ScriptedNoiseRoute?>(initialState: nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { _ in
                nextRoute.withLock { $0 } ?? ScriptedNoiseRoute(mode: .reject(.badHandshake))
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Invalid format fails locally without dialing.
        let untouchedRoute = ScriptedNoiseRoute(mode: .reject(.badHandshake))
        nextRoute.withLock { $0 = untouchedRoute }
        await hosts.pair(pin: "12345", for: hostID)
        #expect(hosts.pairingAttempt == .failed(.wrongPin))
        #expect(await untouchedRoute.openCount == 0)

        // Relay timeout / transport failure ends after one attempt with a terminal reachability error (never "Reconnecting").
        let timedOutRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        nextRoute.withLock { $0 = timedOutRoute }
        await hosts.pair(pin: "111111", for: hostID)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.connection(.disconnected)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.connection(.disconnected)))
        #expect(await timedOutRoute.openCount == 1, "PIN pairing must attempt once per submission with no retry")
        #expect(hosts.activePairingHost == nil)
        #expect(!hosts.isPaired(hostID))
        if case .failed(let failure) = hosts.pairingAttempt {
            let message = failure.pinMessage(for: "Mac Studio")
            #expect(!message.localizedCaseInsensitiveContains("reconnecting"))
            #expect(message == "Couldn’t reach Mac Studio over Runner relay. Enter the PIN again.")
        } else {
            Issue.record("Expected terminal reachability failure after relay timeout")
        }

        for (reject, expectedFailure) in [
            (ChannelReject.wrongPin, PairingFailure.wrongPin),
            (.pinLocked, .pinLocked),
            (.noPin, .noPin),
        ] {
            let route = ScriptedNoiseRoute(mode: .reject(reject))
            nextRoute.withLock { $0 = route }
            await hosts.pair(pin: "111111", for: hostID)
            for _ in 0..<200 where hosts.pairingAttempt != .failed(expectedFailure) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(hosts.pairingAttempt == .failed(expectedFailure))
            #expect(!hosts.isPaired(hostID))
            #expect(hosts.computer(hostID)?.state != .unknownDevice, "PIN rejects must never mark host as revoked")
            #expect(try keychain.computer(fingerprint: id.fingerprint) == nil)
            #expect(await route.sentFrameKinds == [0x03])
        }

        // Recovery: after pinLocked, switching to link pairing pairs cleanly on 0x08.
        let linkRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: linkSecret, welcome: welcome, mode: .link))
        nextRoute.withLock { $0 = linkRoute }
        let link = PairingLink(fingerprint: id.fingerprint, secret: linkSecret, name: "Mac Studio", relayHostID: "9", origin: origin)
        await hosts.pair(link: link, target: hostID)
        for _ in 0..<200 where !hosts.isPaired(hostID) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.isPaired(hostID))
        #expect(await linkRoute.sentFrameKinds.first == 0x08)
    }

    // MARK: - Save & rollback shared with link pairing

    @MainActor @Test func pinPairingSharesAtomicSaveRollbackAndAlreadyPairedGuard() async throws {
        let suite = "RelayPinRollback.\(UUID().uuidString)"
        let domain = "relaypinrb-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let fp = MockData.studio.rawValue
        let hostID = MockData.studio
        try keychain.saveDeviceCredential("secret")

        let failingStore = LocalComputerStore(
            load: { LocalComputerDirectory() },
            save: { _ in throw PinSaveFailure() }
        )

        MockDirectory.serve([
            AccountComputer(id: fp, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: fp, online: true)
        ], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: failingStore,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        // 1. Fresh PIN pair fails to save local directory -> Keychain entry is rolled back (deleted).
        await hosts.pair(pin: MockConnection.pairingPin, for: hostID)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.saveFailed(rollbackFailed: false)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(try keychain.computer(fingerprint: fp) == nil)
        #expect(hosts.localDirectory.computers.isEmpty)
        #expect(!hosts.isPaired(hostID))

        // 2. Healthy already-paired computer refuses PIN pairing without overwriting Keychain.
        let original = PairedComputer(
            privateKey: Data(repeating: 0xaa, count: 32),
            publicKey: MockData.studioKey,
            name: "Original Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        try keychain.saveComputer(original)
        await hosts.pair(pin: MockConnection.pairingPin, for: hostID)
        #expect(hosts.pairingAttempt == .failed(.alreadyPaired))
        #expect(try keychain.computer(fingerprint: fp) == original)

        // 3. Revoked (.unknownDevice) re-pair via PIN whose directory save fails restores previous Keychain key intact.
        let revokedConn = MockConnection(connects: false)
        var created = 0
        let hostsRevoked = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: failingStore,
            connectionFactory: { _, _ in
                created += 1
                return created == 1 ? revokedConn : MockConnection()
            }
        )
        defer { hostsRevoked.setActive(false) }
        hostsRevoked.setActive(true)
        for _ in 0..<200 {
            let hasClient = await revokedConn.hasClient
            if hostsRevoked.computer(hostID) != nil, hasClient { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await revokedConn.state(.unknownDevice)
        for _ in 0..<200 where hostsRevoked.computer(hostID)?.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        await hostsRevoked.pair(pin: MockConnection.pairingPin, for: hostID)
        for _ in 0..<200 where hostsRevoked.pairingAttempt != .failed(.saveFailed(rollbackFailed: false)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hostsRevoked.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(try keychain.computer(fingerprint: fp) == original)
    }

    @Test func pinNeverLeaksInDescriptionsOrErrors() {
        let canary = "847291"
        let secret = PairingSecret(mode: .pin, value: canary)
        let attempt = PairingAttemptState.pairing(fingerprint: MockData.studio.rawValue, displayName: "Mac Studio")
        let failures: [PairingFailure] = [.wrongPin, .pinLocked, .noPin, .keyMismatch, .offline, .connection(.pinLocked), .connection(.disconnected)]
        let texts: [String] = [
            String(describing: secret),
            String(reflecting: secret),
            String(describing: attempt),
            String(reflecting: attempt),
            ConnectionState.wrongPin.message,
            ConnectionState.pinLocked.message,
            ConnectionState.noPin.message,
        ] + failures.flatMap { [String(describing: $0), String(reflecting: $0), $0.pinMessage(for: "Mac Studio")] }

        for text in texts {
            #expect(!text.contains(canary))
        }
        #expect(String(describing: secret).contains("[redacted]"))
        #expect(String(reflecting: secret).contains("[redacted]"))
    }

    // MARK: - In-place re-pair client key reuse (#9)

    enum InPlaceRepairCase: Sendable, CaseIterable {
        case pinRelay
        case linkRelay
        case linkDirect
    }

    @MainActor @Test(arguments: InPlaceRepairCase.allCases)
    func inPlaceRepairReusesSavedKeyPreservesPairedAtAndRoutesAndRefreshesLastSeen(_ repairCase: InPlaceRepairCase) async throws {
        let mode: PairMode = repairCase == .pinRelay ? .pin : .link
        let id = Self.makeIdentity()
        let originalClientKey = Curve25519.KeyAgreement.PrivateKey()
        let originalPriv = originalClientKey.rawRepresentation
        let originalPub = originalClientKey.publicKey.rawRepresentation
        let originalPairedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let staleLastSeen = "2024-01-01T00:00:00Z"

        let suite = "RepairReuse.\(repairCase).\(UUID().uuidString)"
        let domain = "repairreuse-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")

        let initialPairing = PairedComputer(
            privateKey: originalPriv,
            publicKey: id.hostPub,
            name: "Mac Studio",
            pairedAt: originalPairedAt
        )
        try keychain.saveComputer(initialPairing)

        let manualLAN = DirectEndpoint(address: "192.168.1.77", port: 41925)
        let manualTS = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let customPolicy = ComputerRoutePolicy(useDefault: false, order: [.tailscale, .lan, .relay], disabled: [.lan])
        var dir = LocalComputerDirectory()
        dir.upsert(
            fingerprint: id.fingerprint,
            name: "Mac Studio",
            info: .init(platform: "macos", runnerVersion: "0.22.0"),
            relay: .init(hostID: "42", origin: origin),
            lan: LearnedEndpoint(endpoint: manualLAN, autoLearned: false),
            tailscale: LearnedEndpoint(endpoint: manualTS, autoLearned: false),
            routeOverride: customPolicy,
            pairedAt: originalPairedAt,
            lastSeenAt: staleLastSeen
        )
        try localStore.save(dir)

        let hostID = HostID(rawValue: id.fingerprint)
        MockDirectory.serve([
            AccountComputer(
                id: id.fingerprint,
                relayHostID: "42",
                name: "Mac Studio",
                info: .init(platform: "macos", runnerVersion: "0.22.0"),
                fingerprint: id.fingerprint,
                online: true,
                lastSeenAt: staleLastSeen
            )
        ], at: domain)

        let pin = "246810"
        let linkSecret = "QkJCQkJCQkJCQkJCQkJCQg"
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac Studio",
            runnerVersion: "0.22.0",
            platform: "macos",
            features: ["overview"],
            lan: DirectEndpoint(address: "192.168.1.99", port: 41920)
        )
        let pairRoute = ScriptedNoiseRoute(
            mode: .pair(
                hostPrivateKey: id.hostPriv,
                secret: mode == .pin ? pin : linkSecret,
                welcome: welcome,
                mode: mode
            )
        )
        let repairedConnectRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true)
        )
        let repairing = OSAllocatedUnfairLock(initialState: false)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                if !repairing.withLock({ $0 }) {
                    return target.isDirect
                        ? ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                        : ScriptedNoiseRoute(mode: .reject(.unknownDevice))
                }
                if repairCase == .linkDirect {
                    return target.kind == .lan ? pairRoute : repairedConnectRoute
                }
                return target.isDirect ? repairedConnectRoute : pairRoute
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        hosts.setActive(true)
        for _ in 0..<400 where hosts.computer(hostID)?.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        let revokedStore = try #require(hosts.computer(hostID))
        #expect(revokedStore.state == .unknownDevice)

        repairing.withLock { $0 = true }
        let beforeRepair = Date()
        switch repairCase {
        case .pinRelay:
            await hosts.pair(pin: pin, for: hostID)
        case .linkRelay:
            let link = PairingLink(
                fingerprint: id.fingerprint,
                secret: linkSecret,
                name: "Mac Studio",
                relayHostID: "42",
                origin: origin
            )
            await hosts.pair(link: link, target: hostID)
        case .linkDirect:
            let link = PairingLink(
                fingerprint: id.fingerprint,
                secret: linkSecret,
                name: "Mac Studio",
                lan: manualLAN.address,
                port: manualLAN.port
            )
            await hosts.pair(link: link, target: hostID)
        }

        for _ in 0..<400 where hosts.computer(hostID) === revokedStore
            || hosts.computer(hostID)?.state != .connected
            || hosts.pairingAttempt != .idle {
            try await Task.sleep(for: .milliseconds(5))
        }

        let repairedStore = try #require(hosts.computer(hostID))
        #expect(repairedStore !== revokedStore)
        #expect(repairedStore.state == .connected)
        #expect(hosts.pairingAttempt == .idle)

        // Host received the exact same Curve25519 static public key on the wire.
        #expect(await pairRoute.pairedClientPublicKeys == [originalPub])

        // Keychain and in-memory HostStore kept original privateKey and pairedAt.
        let savedKey = try #require(try keychain.computer(fingerprint: id.fingerprint))
        #expect(savedKey.privateKey == originalPriv)
        #expect(savedKey.publicKey == id.hostPub)
        #expect(savedKey.pairedAt == originalPairedAt)
        #expect(repairedStore.pairing == savedKey)

        // LocalComputerDirectory kept original pairedAt and routes, while refreshing lastSeenAt.
        let entry = try #require(hosts.localDirectory.computers[id.fingerprint])
        #expect(entry.pairedAt == originalPairedAt)
        #expect(entry.relay == .init(hostID: "42", origin: origin))
        if repairCase == .linkDirect {
            #expect(entry.lan?.endpoint == manualLAN)
        } else {
            #expect(entry.lan == LearnedEndpoint(endpoint: manualLAN, autoLearned: false))
        }
        #expect(entry.tailscale == LearnedEndpoint(endpoint: manualTS, autoLearned: false))
        #expect(entry.routeOverride == customPolicy)

        let iso = ISO8601DateFormatter()
        let refreshedLocalSeen = try #require(entry.lastSeenAt.flatMap { iso.date(from: $0) })
        let refreshedConnectedAt = try #require(repairedStore.computer.connectedAt.flatMap { iso.date(from: $0) })
        let refreshedHostSeen = try #require(repairedStore.computer.lastSeenAt.flatMap { iso.date(from: $0) })
        #expect(entry.lastSeenAt != staleLastSeen)
        #expect(refreshedLocalSeen >= beforeRepair.addingTimeInterval(-1))
        #expect(refreshedConnectedAt >= beforeRepair.addingTimeInterval(-1))
        #expect(refreshedHostSeen >= beforeRepair.addingTimeInterval(-1))
    }

    @MainActor @Test func freshPinLinkAndIntentionalResetFlowsGenerateFreshKeypairs() async throws {
        let id = Self.makeIdentity()
        let suite = "FreshAndResetKeys.\(UUID().uuidString)"
        let domain = "freshkeys-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")

        let hostID = HostID(rawValue: id.fingerprint)
        let pin = "135790"
        let linkSecret = "QkJCQkJCQkJCQkJCQkJCQg"
        let welcome = Companion.Welcome(version: 1, name: "Mac Studio", runnerVersion: "0.22.0", platform: "macos", features: ["overview"])
        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "42", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        ], at: domain)

        let nextRoute = OSAllocatedUnfairLock<ScriptedNoiseRoute?>(initialState: nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { _ in
                nextRoute.withLock { $0 } ?? ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        // 1. Fresh PIN pair with no saved key generates a fresh keypair.
        let pinRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: pin, welcome: welcome, mode: .pin))
        nextRoute.withLock { $0 = pinRoute }
        await hosts.pair(pin: pin, for: hostID)
        for _ in 0..<200 where !hosts.isPaired(hostID) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstKey = try #require(try keychain.computer(fingerprint: id.fingerprint))
        let firstPub = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: firstKey.privateKey).publicKey.rawRepresentation
        #expect(await pinRoute.pairedClientPublicKeys == [firstPub])

        // 2. Intentional forget deletes the key; fresh link pair generates a new distinct keypair.
        await hosts.forgetHost(hostID)
        #expect(try keychain.computer(fingerprint: id.fingerprint) == nil)
        let linkRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: linkSecret, welcome: welcome, mode: .link))
        nextRoute.withLock { $0 = linkRoute }
        let link = PairingLink(fingerprint: id.fingerprint, secret: linkSecret, name: "Mac Studio", relayHostID: "42", origin: origin)
        await hosts.pair(link: link, target: hostID)
        for _ in 0..<200 where !hosts.isPaired(hostID) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let secondKey = try #require(try keychain.computer(fingerprint: id.fingerprint))
        let secondPub = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secondKey.privateKey).publicKey.rawRepresentation
        #expect(secondKey.privateKey != firstKey.privateKey)
        #expect(secondPub != firstPub)
        #expect(await linkRoute.pairedClientPublicKeys == [secondPub])

        // 3. Orphaned key replacement deletes the orphaned key and generates a new keypair.
        let orphanSuite = "OrphanFreshKey.\(UUID().uuidString)"
        let orphanDefaults = UserDefaults(suiteName: orphanSuite)!
        let orphanKeychain = KeychainStore(service: orphanSuite)
        let orphanKey = PairedComputer(
            privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            publicKey: id.hostPub,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let orphanPub = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: orphanKey.privateKey).publicKey.rawRepresentation
        try orphanKeychain.saveComputer(orphanKey)
        let orphanLinkRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: linkSecret, welcome: welcome, mode: .link))
        let orphanHosts = Hosts(
            defaults: orphanDefaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: orphanKeychain,
            localDirectoryStore: .testIsolated(for: orphanDefaults),
            routeFactory: { _ in orphanLinkRoute },
            directRouteProbe: stubDirectProbe
        )
        defer {
            orphanHosts.setActive(false)
            orphanDefaults.removePersistentDomain(forName: orphanSuite)
            try? orphanKeychain.deleteComputer(fingerprint: id.fingerprint)
        }
        let directLink = PairingLink(fingerprint: id.fingerprint, secret: linkSecret, name: "Mac Studio", lan: "192.168.1.42")
        #expect(orphanHosts.pairingValidationFailure(for: directLink) == .orphanedSavedKey)
        await orphanHosts.forgetOrphanedSavedKeyAndPair(link: directLink)
        for _ in 0..<200 where orphanHosts.computer(hostID)?.pairing == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let replacedKey = try #require(try orphanKeychain.computer(fingerprint: id.fingerprint))
        let replacedPub = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: replacedKey.privateKey).publicKey.rawRepresentation
        #expect(replacedKey.privateKey != orphanKey.privateKey)
        #expect(replacedPub != orphanPub)
        #expect(await orphanLinkRoute.pairedClientPublicKeys == [replacedPub])
        #expect(replacedKey.pairedAt > orphanKey.pairedAt)
    }

    @MainActor @Test func failedCancelledSaveErrorAndUnpairedConnectedRepairKeepKeychainIntact() async throws {
        let suite = "RepairFailureSafety.\(UUID().uuidString)"
        let domain = "repairfail-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let fp = MockData.studio.rawValue
        let hostID = MockData.studio
        try keychain.saveDeviceCredential("secret")

        let original = PairedComputer(
            privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            publicKey: MockData.studioKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try keychain.saveComputer(original)

        var initialDir = LocalComputerDirectory()
        initialDir.upsert(
            fingerprint: fp,
            name: "Mac Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "5", origin: origin),
            pairedAt: original.pairedAt,
            lastSeenAt: "2024-01-01T00:00:00Z"
        )
        let failSave = OSAllocatedUnfairLock(initialState: false)
        let storedDir = OSAllocatedUnfairLock(initialState: initialDir)
        let localStore = LocalComputerStore(
            load: { storedDir.withLock { $0 } },
            save: { next in
                if failSave.withLock({ $0 }) { throw PinSaveFailure() }
                storedDir.withLock { $0 = next }
            }
        )

        MockDirectory.serve([
            AccountComputer(id: fp, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: fp, online: true)
        ], at: domain)

        let revokedConn = MockConnection(connects: false)
        let nextPairConn = OSAllocatedUnfairLock<(any CompanionConnection)?>(initialState: nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in
                nextPairConn.withLock { $0 } ?? revokedConn
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        hosts.setActive(true)
        for _ in 0..<200 {
            if hosts.hasLoadedDirectory, hosts.computer(hostID) != nil, await revokedConn.hasClient { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await revokedConn.state(.unknownDevice)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        let revokedStore = try #require(hosts.computer(hostID))
        try #require(revokedStore.state == .unknownDevice)
        let link = PairingLink(fingerprint: fp, secret: MockConnection.pairingSecret, name: "Mac Studio", relayHostID: "5", origin: origin)

        // 1. Failed re-pair (wrong PIN and expired link) reports failure and leaves Keychain untouched.
        nextPairConn.withLock { $0 = MockConnection() }
        await hosts.pair(pin: "111111", for: hostID)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.wrongPin) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.wrongPin))
        #expect(hosts.computer(hostID) === revokedStore && revokedStore.state == .unknownDevice)
        #expect(try keychain.computer(fingerprint: fp) == original)

        let expiredLink = PairingLink(fingerprint: fp, secret: MockConnection.expiredSecret, name: "Mac Studio", relayHostID: "5", origin: origin)
        nextPairConn.withLock { $0 = MockConnection() }
        await hosts.pair(link: expiredLink, target: hostID)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.expired) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.expired))
        #expect(hosts.computer(hostID) === revokedStore && revokedStore.state == .unknownDevice)
        #expect(try keychain.computer(fingerprint: fp) == original)

        // 2. Cancelled in-place re-pair leaves Keychain and revoked host untouched.
        let heldPairConn = MockConnection(connects: false)
        nextPairConn.withLock { $0 = heldPairConn }
        await hosts.pair(pin: MockConnection.pairingPin, for: hostID)
        for _ in 0..<200 where !(await heldPairConn.hasClient) {
            try await Task.sleep(for: .milliseconds(5))
        }
        hosts.dismissPairing()
        #expect(hosts.pairingAttempt == .idle)
        #expect(hosts.activePairingHost == nil)
        #expect(hosts.computer(hostID) === revokedStore && revokedStore.state == .unknownDevice)
        #expect(try keychain.computer(fingerprint: fp) == original)

        // 3. Save error during in-place re-pair reports saveFailed and leaves Keychain equal to original.
        failSave.withLock { $0 = true }
        nextPairConn.withLock { $0 = MockConnection() }
        await hosts.pair(link: link, target: hostID)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.saveFailed(rollbackFailed: false)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(hosts.computer(hostID) === revokedStore && revokedStore.state == .unknownDevice)
        #expect(try keychain.computer(fingerprint: fp) == original)
        failSave.withLock { $0 = false }

        // 4. Completion invariant: .state(.connected) without .paired(...) never succeeds despite reused key.
        for mode in [PairMode.pin, PairMode.link] {
            let prematureConn = ConnectedWithoutPairedConnection()
            nextPairConn.withLock { $0 = prematureConn }
            switch mode {
            case .pin:
                await hosts.pair(pin: MockConnection.pairingPin, for: hostID)
            case .link:
                await hosts.pair(link: link, target: hostID)
            }
            for _ in 0..<200 where hosts.pairingAttempt != .failed(.connection(.badHandshake)) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await prematureConn.receivedPairing == original)
            #expect(hosts.pairingAttempt == .failed(.connection(.badHandshake)))
            #expect(hosts.computer(hostID) === revokedStore && revokedStore.state == .unknownDevice)
            #expect(try keychain.computer(fingerprint: fp) == original)
        }

        // 5. Direct HostStore invariant: even when HostStore.pairing is already non-nil,
        // .state(.connected) without .paired(...) in the current epoch reports succeeded == false.
        let directConn = ConnectedWithoutPairedConnection()
        let directStore = HostStore(
            computer: AccountComputer(id: fp, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: fp, online: true),
            pairing: original,
            connection: directConn
        )
        var finished: (succeeded: Bool, state: ConnectionState?, saveError: PairingSaveError?)?
        directStore.onPairingFinished = { succeeded, state, saveError in
            finished = (succeeded, state, saveError)
        }
        directStore.start(secret: PairingSecret(mode: .pin, value: "123456"))
        for _ in 0..<200 where finished == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let directResult = try #require(finished)
        #expect(directResult.succeeded == false)
        #expect(directResult.state == .badHandshake)
        #expect(directResult.saveError == nil)
        await directStore.stop()
    }

    @MainActor @Test func keychainReadErrorFailsFastWithoutStoppingActiveHostOrGeneratingKey() async throws {
        let suite = "KeychainReadFail.\(UUID().uuidString)"
        let domain = "kcreadfail-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let fp = MockData.studio.rawValue
        let hostID = MockData.studio
        let computerAccount = "computer.\(fp)"

        let failComputerRead = OSAllocatedUnfairLock(initialState: false)
        let keychain = KeychainStore(
            service: suite,
            copyItem: { query, result in
                if failComputerRead.withLock({ $0 }),
                   let dict = query as? [String: Any],
                   (dict[kSecAttrAccount as String] as? String) == computerAccount {
                    return errSecInteractionNotAllowed
                }
                return SecItemCopyMatching(query, result)
            }
        )
        try keychain.saveDeviceCredential("secret")

        let original = PairedComputer(
            privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            publicKey: MockData.studioKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try keychain.saveComputer(original)

        MockDirectory.serve([
            AccountComputer(id: fp, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: fp, online: true)
        ], at: domain)

        let activeConn = MockConnection(connects: false)
        let connectionsCreated = OSAllocatedUnfairLock(initialState: 0)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in
                let count = connectionsCreated.withLock { value -> Int in value += 1; return value }
                return count == 1 ? activeConn : MockConnection()
            }
        )
        defer {
            failComputerRead.withLock { $0 = false }
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        hosts.setActive(true)
        for _ in 0..<200 {
            if hosts.computer(hostID) != nil, await activeConn.hasClient { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await activeConn.state(.unknownDevice)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        let activeHost = try #require(hosts.computer(hostID))
        try #require(activeHost.isRunning)
        let baselineConnections = connectionsCreated.withLock { $0 }

        failComputerRead.withLock { $0 = true }

        // PIN re-pair fails fast on Keychain read error without stopping activeHost or creating a pairing connection.
        await hosts.pair(pin: MockConnection.pairingPin, for: hostID)
        #expect(hosts.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(hosts.activePairingHost == nil)
        #expect(activeHost.isRunning)
        #expect(await activeConn.hasClient)
        #expect(connectionsCreated.withLock { $0 } == baselineConnections)

        // Link re-pair fails fast on Keychain read error without stopping activeHost or creating a pairing connection.
        let link = PairingLink(fingerprint: fp, secret: MockConnection.pairingSecret, name: "Mac Studio", relayHostID: "5", origin: origin)
        await hosts.pair(link: link, target: hostID)
        #expect(hosts.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(hosts.activePairingHost == nil)
        #expect(activeHost.isRunning)
        #expect(await activeConn.hasClient)
        #expect(connectionsCreated.withLock { $0 } == baselineConnections)

        // Once Keychain becomes readable again, the original key is still completely intact.
        failComputerRead.withLock { $0 = false }
        #expect(try keychain.computer(fingerprint: fp) == original)
    }
}
