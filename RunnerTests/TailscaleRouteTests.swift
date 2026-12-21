import CryptoKit
import Foundation
import Network
import os
import Testing
@testable import Runner

private actor TailscaleTimeline {
    private(set) var entries: [String] = []
    func record(_ entry: String) { entries.append(entry) }
}

private actor TailscaleEventLog {
    private(set) var states: [ConnectionState] = []
    private(set) var routes: [RouteKind?] = []
    private(set) var switches: [RouteKind] = []
    private(set) var currentRoute: RouteKind?
    private(set) var paired: PairedComputer?

    func receive(_ event: HostEvent) async {
        switch event {
        case .state(let state): states.append(state)
        case .route(let route, _):
            routes.append(route)
            currentRoute = route
        case .routeSwitching: break
        case .routeSwitched(let route, _, _):
            switches.append(route)
            currentRoute = route
        case .paired(let pairing, _): paired = pairing
        case .latency: break
        case .message(_, let applied): await applied.applied()
        }
    }
}

struct TailscaleRouteTests {
    private static func makeIdentity() -> (hostPriv: Data, hostPub: Data, fingerprint: String, pairing: PairedComputer) {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let hostPub = hostKey.publicKey.rawRepresentation
        let fp = ComputerFingerprint.format(hostPub)
        let pairing = PairedComputer(
            privateKey: clientKey.rawRepresentation,
            publicKey: hostPub,
            name: "Studio",
            pairedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        return (hostKey.rawRepresentation, hostPub, fp, pairing)
    }

    @Test func tailscaleValidatesAndNormalizesSavedHostAndPort() throws {
        let fp = Self.makeIdentity().fingerprint
        let origin = "https://runner.example.test"
        var directory = LocalComputerDirectory()
        directory.computers[fp] = LocalComputerDirectory.Entry(
            name: "Studio",
            info: AccountComputer.Info(platform: "macos"),
            relay: .init(hostID: "7", origin: origin),
            pairedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )

        // Normalization & validation for MagicDNS, trailing dot, CGNAT IPv4, IPv6, and bracketed IPv6.
        #expect(DirectEndpoint.normalizedAddress("mac-studio.tail1a2b.ts.net.") == "mac-studio.tail1a2b.ts.net")
        #expect(DirectEndpoint.normalizedAddress("[fd7a:115c:a1e0::1]") == "fd7a:115c:a1e0::1")
        #expect(DirectEndpoint.validateAddress("mac-studio.tail1a2b.ts.net", for: .tailscale) == nil)
        #expect(DirectEndpoint.validateAddress("100.88.14.2", for: .tailscale) == nil)
        #expect(DirectEndpoint.validateAddress("fd7a:115c:a1e0::1", for: .tailscale) == nil)
        #expect(DirectEndpoint.validateAddress("", for: .tailscale)?.localizedCaseInsensitiveContains("MagicDNS") == true)
        #expect(DirectEndpoint.validateAddress("ws://mac.tail.ts.net", for: .tailscale) != nil)
        #expect(DirectEndpoint.validateAddress("mac.tail.ts.net:41920", for: .tailscale)?.contains("Port") == true)
        #expect(DirectEndpoint.validateAddress("mac.tail.ts.net/path", for: .tailscale) != nil)
        #expect(DirectEndpoint.validateAddress("mac studio.ts.net", for: .tailscale) != nil)

        try directory.setManualEndpoint(
            fingerprint: fp,
            route: .tailscale,
            address: "  [fd7a:115c:a1e0::42] ",
            port: 41922
        )
        let manual = DirectEndpoint(address: "fd7a:115c:a1e0::42", port: 41922)
        #expect(directory.computers[fp]?.tailscale == LearnedEndpoint(endpoint: manual, autoLearned: false))

        try directory.setManualEndpoint(fingerprint: fp, route: .tailscale, address: "mac.tail.ts.net.", port: 41920)
        #expect(directory.computers[fp]?.tailscale?.endpoint == DirectEndpoint(address: "mac.tail.ts.net"))
        #expect(throws: RoutePolicyError.self) {
            try directory.setManualEndpoint(fingerprint: fp, route: .tailscale, address: "", port: 41920)
        }
        #expect(directory.computers[fp]?.tailscale?.endpoint == DirectEndpoint(address: "mac.tail.ts.net"))
    }

    @MainActor @Test func threeRouteOrderAndTurningOffTailscaleOnlyComputer() throws {
        #expect(RouteKind.supportedRoutes == [.lan, .tailscale, .relay])
        #expect(RouteKind.defaultPriority == [.lan, .tailscale, .relay])
        #expect(RouteKind.tailscale.title == "Tailscale")
        #expect(RouteKind.tailscale.shortLabel == "Tailscale")

        let id = Self.makeIdentity()
        let fp = id.fingerprint
        let lan = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let ts = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        var directory = LocalComputerDirectory()
        directory.computers[fp] = LocalComputerDirectory.Entry(
            name: "Studio",
            info: AccountComputer.Info(platform: "macos"),
            relay: .init(hostID: "7", origin: "https://runner.example.test"),
            lan: LearnedEndpoint(endpoint: lan, autoLearned: true),
            tailscale: LearnedEndpoint(endpoint: ts, autoLearned: true),
            pairedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )

        #expect(directory.configuredRoutes(for: fp, hasUsableRelay: true) == [.lan, .tailscale, .relay])
        #expect(directory.effectiveRoutes(for: fp, globalOrder: [.tailscale, .lan, .relay], hasUsableRelay: true) == [.tailscale, .lan, .relay])
        #expect(directory.effectiveRoutes(for: fp, globalOrder: [.relay, .tailscale, .lan], hasUsableRelay: false) == [.tailscale, .lan])

        // Can disable 2 of 3 configured routes, leaving Tailscale active.
        try directory.setRouteOverride(
            fingerprint: fp,
            policy: ComputerRoutePolicy(useDefault: false, order: [.tailscale, .lan, .relay], disabled: [.lan, .relay])
        )
        #expect(directory.effectiveRoutes(for: fp, globalOrder: RouteKind.defaultPriority, hasUsableRelay: true) == [.tailscale])

        try directory.setRouteOverride(fingerprint: fp, policy: .init(disabled: RouteKind.supportedRoutes))
        #expect(directory.effectiveRoutes(for: fp, globalOrder: [], hasUsableRelay: true).isEmpty)

        var tsOnlyDir = LocalComputerDirectory()
        tsOnlyDir.computers[fp] = LocalComputerDirectory.Entry(
            name: "Studio",
            info: AccountComputer.Info(platform: "macos"),
            tailscale: LearnedEndpoint(endpoint: ts, autoLearned: true),
            pairedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try tsOnlyDir.setRouteOverride(fingerprint: fp, policy: .init(disabled: [.tailscale]))
        #expect(tsOnlyDir.effectiveRoutes(for: fp, globalOrder: [], hasUsableRelay: false).isEmpty)

        // Signed-out single-route Tailscale host exposes only Tailscale, then LAN + Tailscale once LAN is added.
        let suite = "ThreeRouteBar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveComputer(id.pairing)
        try localStore.save(tsOnlyDir)
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://runner.example.test")!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: false) }
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: fp)
        }
        let hostID = HostID(rawValue: fp)
        #expect(hosts.availableRoutes(for: hostID) == [.tailscale])
        #expect(hosts.hasContent)
        #expect(hosts.computersSummary == "1 paired · Tailscale")

        try hosts.applyTestRouteUpdate(for: hostID, lan: lan)
        #expect(hosts.availableRoutes(for: hostID) == [.lan, .tailscale])
        #expect(hosts.computersSummary == "1 paired · LAN & Tailscale")
    }

    @MainActor @Test func signedOutTailscaleOnlyPairingAndAccountFreeRetention() async throws {
        let id = Self.makeIdentity()
        let suite = "SignedOutTailscale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let origin = "https://runner.example.test"
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview", "terminalResume"],
            lan: nil,
            tailscale: tsEndpoint
        )

        let pairRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "secret-ts-only", welcome: welcome, mode: .link))
        let connectRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let dialedTargets = OSAllocatedUnfairLock<[DialTarget]>(initialState: [])

        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                let first = dialedTargets.withLock { targets -> Bool in
                    targets.append(target)
                    return targets.count == 1
                }
                return first ? pairRoute : connectRoute
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        // Signed out, no hosts yet.
        #expect(hosts.account.credential == nil)
        #expect(!hosts.hasContent)

        let link = PairingLink(
            fingerprint: id.fingerprint,
            secret: "secret-ts-only",
            name: "Studio",
            lan: nil,
            tailscale: tsEndpoint.address,
            port: tsEndpoint.port,
            relayHostID: nil,
            origin: origin
        )
        #expect(hosts.pairingValidationFailure(for: link, target: nil) == nil)
        #expect(hosts.pairingDialPlan(for: link).targets == [.tailscale(tsEndpoint)])

        hosts.setActive(true)
        await hosts.pair(link: link)
        let hostID = HostID(rawValue: id.fingerprint)
        for _ in 0..<300 where !hosts.isPaired(hostID) || hosts.computer(hostID)?.activeRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(hosts.isPaired(hostID))
        #expect(hosts.hasContent)
        #expect(hosts.computer(hostID)?.activeRoute == .tailscale)
        #expect(hosts.localDirectory.computers[id.fingerprint]?.tailscale == LearnedEndpoint(endpoint: tsEndpoint, autoLearned: true))
        #expect(hosts.host(hostID)?.connection == .tailscale)
        #expect(hosts.computersSummary == "1 paired · Tailscale")
        #expect(hosts.computerStatus(hostID).hasPrefix("Tailscale"))
        #expect(dialedTargets.withLock { $0 }.allSatisfy { $0 == .tailscale(tsEndpoint) })

        // Cold relaunch while still signed out retains the paired Tailscale computer.
        hosts.setActive(false)
        let relaunched = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: false) }
        )
        defer { relaunched.setActive(false) }
        #expect(relaunched.hasContent)
        #expect(relaunched.pairedHosts.map(\.id) == [hostID])
        #expect(relaunched.computerStatus(hostID).hasPrefix("Offline · "))

        // Without a lastSeenAt timestamp, a non-open Tailscale-only host labels its configured route.
        var noSeenDir = try localStore.load()
        noSeenDir.computers[id.fingerprint]?.lastSeenAt = nil
        let other = Self.makeIdentity()
        noSeenDir.computers[other.fingerprint] = LocalComputerDirectory.Entry(
            name: "Book",
            info: AccountComputer.Info(platform: "macos"),
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.99", port: 41920), autoLearned: true),
            pairedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try keychain.saveComputer(other.pairing)
        defer { try? keychain.deleteComputer(fingerprint: other.fingerprint) }
        try localStore.save(noSeenDir)
        let relaunchedNoSeen = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: false) }
        )
        defer { relaunchedNoSeen.setActive(false) }
        relaunchedNoSeen.selectSessionsHost(HostID(rawValue: other.fingerprint))
        #expect(relaunchedNoSeen.computerStatus(hostID) == "Offline · Tailscale")
    }

    @MainActor @Test func multiRoutePairingDialPlanTriesLanThenTailscaleBeforeRelayAndPinStaysRelayOnly() async throws {
        let id = Self.makeIdentity()
        let suite = "MultiRoutePair.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let origin = "https://runner.example.test"
        try keychain.saveDeviceCredential("cred-tok")

        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "100.88.14.2", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview"],
            lan: lanEndpoint,
            tailscale: tsEndpoint
        )

        let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let tsPairRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "secret-multi", welcome: welcome, mode: .link))
        let relayRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "secret-multi", welcome: welcome, mode: .link))
        let sequence = OSAllocatedUnfairLock<[String]>(initialState: [])

        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .lan:
                    sequence.withLock { $0.append("lan") }
                    return lanRoute
                case .tailscale:
                    sequence.withLock { $0.append("tailscale") }
                    return tsPairRoute
                case .relay:
                    sequence.withLock { $0.append("relay") }
                    return relayRoute
                case .custom:
                    return relayRoute
                }
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        let link = PairingLink(
            fingerprint: id.fingerprint,
            secret: "secret-multi",
            name: "Studio",
            lan: lanEndpoint.address,
            tailscale: tsEndpoint.address,
            port: 41920,
            relayHostID: "7",
            origin: origin
        )
        let plan = hosts.pairingDialPlan(for: link)
        #expect(plan.targets.map(\.kind) == [.lan, .tailscale, .relay])

        let pinPlan = hosts.pinPairingDialPlan(for: id.fingerprint, relayHostID: "7")
        #expect(pinPlan.targets.map(\.kind) == [.relay])

        hosts.setActive(true)
        await hosts.pair(link: link)
        let hostID = HostID(rawValue: id.fingerprint)
        for _ in 0..<300 where !hosts.isPaired(hostID) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(hosts.isPaired(hostID))
        #expect(await lanRoute.openCount >= 1)
        #expect(await tsPairRoute.openCount == 1)
        #expect(await relayRoute.openCount == 0)
        #expect(Array(sequence.withLock { $0 }.prefix(2)) == ["lan", "tailscale"])
        #expect(hosts.localDirectory.computers[id.fingerprint]?.tailscale == LearnedEndpoint(endpoint: tsEndpoint, autoLearned: true))
    }

    @Test func tailscaleBudgetDefaultsToThreeSecondsAndIsEnforcedSeparatelyFromLanBudget() async throws {
        #expect(HostClient.defaultDirectBudget == 2)
        #expect(HostClient.defaultTailscaleBudget == 3)
        #expect(HostClient.defaultDirectRelayHeadStart == 0.5)

        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        // 1) LAN hangs past directBudget (0.08 s) while Tailscale succeeds at ~0.18 s (within tailscaleBudget 0.45 s).
        let lanHang = ScriptedNoiseRoute(mode: .hangOpen)
        let tsGate = AsyncGate()
        let tsSlow = ScriptedNoiseRoute(mode: .gatedConnect(tsGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let log1 = TailscaleEventLog()

        let client1 = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint)]) },
            routeFactory: { target in
                target.kind == .lan ? lanHang : tsSlow
            },
            directBudget: 0.08,
            tailscaleBudget: 0.45,
            directRelayHeadStart: 0.05,
            reconnectDelay: { _, _ in 60 }
        )
        let task1 = Task {
            await client1.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log1.receive($0) }
        }
        defer { task1.cancel() }

        // Wait past LAN budget (0.08 s) and then release Tailscale gate before tailscaleBudget (0.45 s).
        try await Task.sleep(for: .milliseconds(160))
        await tsGate.release()

        for _ in 0..<200 where await log1.routes.last ?? nil != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log1.routes.last ?? nil == .tailscale)
        #expect(await lanHang.closeCount >= 1)
        await client1.stop(detaching: [])
        await task1.value

        // 2) Hanging Tailscale times out cleanly at tailscaleBudget (0.12 s), not indefinitely.
        let tsHang = ScriptedNoiseRoute(mode: .hangOpen)
        let log2 = TailscaleEventLog()
        let client2 = HostClient(
            planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint)]) },
            routeFactory: { _ in tsHang },
            directBudget: 2.0,
            tailscaleBudget: 0.12,
            directRelayHeadStart: 0.05,
            reconnectDelay: { _, _ in 60 }
        )
        let began = ContinuousClock.now
        let task2 = Task {
            await client2.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log2.receive($0) }
        }
        defer { task2.cancel() }

        for _ in 0..<200 where await tsHang.closeCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = ContinuousClock.now - began
        #expect(await tsHang.closeCount >= 1)
        #expect(elapsed < .seconds(1))
        await client2.stop(detaching: [])
        await task2.value
    }

    @Test func sharedDirectHeadStartProbesConcurrentlyAndStartsRelayAtHeadStart() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        let lanGate = AsyncGate()
        let tsGate = AsyncGate()
        let lanOpened = AsyncGate()
        let tsOpened = AsyncGate()
        let relayOpenedAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

        let lanRoute = ScriptedNoiseRoute(
            mode: .gatedFailOpen(lanGate, RouteFailure(state: .reconnecting)),
            onOpen: { await lanOpened.release() }
        )
        let tsRoute = ScriptedNoiseRoute(
            mode: .gatedFailOpen(tsGate, RouteFailure(state: .reconnecting)),
            onOpen: { await tsOpened.release() }
        )
        let relayRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
            onOpen: { relayOpenedAt.withLock { if $0 == nil { $0 = .now } } }
        )
        let log = TailscaleEventLog()

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directBudget: 2.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 0.14,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let began = ContinuousClock.now
        let task = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log.receive($0) }
        }
        defer {
            task.cancel()
            Task {
                await lanGate.release()
                await tsGate.release()
            }
        }

        // Both LAN and Tailscale must open concurrently before the head start elapses, while Relay has not opened yet.
        #expect(await lanOpened.wait(timeout: .seconds(3)))
        #expect(await tsOpened.wait(timeout: .seconds(3)))
        #expect(await lanRoute.openCount == 1)
        #expect(await tsRoute.openCount == 1)
        #expect(await relayRoute.openCount == 0)

        // Relay opens once the shared 140 ms head start expires (far before 2 s + 3 s = 5 s).
        for _ in 0..<200 where await log.routes.last ?? nil != .relay {
            try await Task.sleep(for: .milliseconds(10))
        }
        let relayDelay = try #require(relayOpenedAt.withLock { $0 }) - began
        #expect(await log.routes.last ?? nil == .relay)
        #expect(relayDelay >= .milliseconds(100))
        #expect(relayDelay < .seconds(1))

        await lanGate.release()
        await tsGate.release()
        await client.stop(detaching: [])
        await task.value
    }

    @Test func sharedDirectHeadStartStartsRelayImmediatelyWhenAllDirectsFailEarly() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let tsRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let log = TailscaleEventLog()

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directBudget: 2.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 5.0,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let began = ContinuousClock.now
        let task = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log.receive($0) }
        }
        defer { task.cancel() }

        for _ in 0..<200 where await log.routes.last ?? nil != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = ContinuousClock.now - began
        #expect(await log.routes.last ?? nil == .relay)
        #expect(elapsed < .seconds(1), "relay must start immediately once all preferred directs fail, not wait for the 5 s head start")

        await client.stop(detaching: [])
        await task.value
    }

    @Test func directWinnerInsideHeadStartSkipsRelayCompletely() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let tsRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let log = TailscaleEventLog()

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directRelayHeadStart: 0.15,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log.receive($0) }
        }
        defer { task.cancel() }

        for _ in 0..<200 where await log.routes.last ?? nil != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(220))
        #expect(await log.routes.last ?? nil == .tailscale)
        #expect(await relayRoute.openCount == 0)

        await client.stop(detaching: [])
        await task.value
    }

    @Test func relayFirstHasZeroHeadStartDelayAndRacesTrailingDirectsOnFailure() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        // 1) Relay first succeeds immediately without waiting for head start and never dials trailing directs.
        let lan1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let ts1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let relay1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let log1 = TailscaleEventLog()

        let client1 = HostClient(
            planProvider: { RoutePlan(targets: [relayTarget, .lan(lanEndpoint), .tailscale(tsEndpoint)]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lan1
                case .tailscale: ts1
                case .relay: relay1
                }
            },
            directRelayHeadStart: 5.0,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let began1 = ContinuousClock.now
        let task1 = Task {
            await client1.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log1.receive($0) }
        }
        defer { task1.cancel() }

        for _ in 0..<200 where await log1.routes.last ?? nil != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(ContinuousClock.now - began1 < .seconds(1))
        #expect(await lan1.openCount == 0)
        #expect(await ts1.openCount == 0)
        await client1.stop(detaching: [])
        await task1.value

        // 2) Relay first fails non-terminally -> Phase B races trailing LAN and Tailscale concurrently.
        let lan2 = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let ts2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let relay2 = ScriptedNoiseRoute(mode: .failOpen(.offline))
        let log2 = TailscaleEventLog()

        let client2 = HostClient(
            planProvider: { RoutePlan(targets: [relayTarget, .lan(lanEndpoint), .tailscale(tsEndpoint)]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lan2
                case .tailscale: ts2
                case .relay: relay2
                }
            },
            directRelayHeadStart: 5.0,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let began2 = ContinuousClock.now
        let task2 = Task {
            await client2.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log2.receive($0) }
        }
        defer { task2.cancel() }

        for _ in 0..<200 where await log2.routes.last ?? nil != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(ContinuousClock.now - began2 < .seconds(1))
        #expect(await relay2.openCount == 1)
        #expect(await lan2.openCount == 1)
        #expect(await ts2.openCount == 1)
        await client2.stop(detaching: [])
        await task2.value
    }

    @Test func relayCooldownAndPolicyChangeDuringHeadStartSkipRelay() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        // 1) Disabling Relay mid-head-start cancels the relay timer so Relay is never dialed.
        let tsGate = AsyncGate()
        let tsOpened = AsyncGate()
        let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let tsRoute = ScriptedNoiseRoute(
            mode: .gatedConnect(tsGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
            onOpen: { await tsOpened.release() }
        )
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let planBox = OSAllocatedUnfairLock(initialState: RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]))
        let log1 = TailscaleEventLog()

        let client1 = HostClient(
            planProvider: { planBox.withLock { $0 } },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directRelayHeadStart: 0.12,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task1 = Task {
            await client1.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log1.receive($0) }
        }
        defer {
            task1.cancel()
            Task { await tsGate.release() }
        }

        #expect(await tsOpened.wait(timeout: .seconds(3)))
        planBox.withLock { $0 = RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint)]) }
        await client1.notifyPolicyChanged()

        // Wait past the original 120 ms head start: Relay must NOT dial.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await relayRoute.openCount == 0)

        await tsGate.release()
        for _ in 0..<200 where await log1.routes.last ?? nil != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log1.routes.last ?? nil == .tailscale)
        #expect(await relayRoute.openCount == 0)
        await client1.stop(detaching: [])
        await task1.value

        // 2) Relay HTTP 429 Retry-After: 60 s must NOT hold back automatic direct recovery (no manual probe needed),
        //    and Relay itself stays skipped during its cooldown.
        let tsShouldSucceed = OSAllocatedUnfairLock(initialState: false)
        let relayCooldownRoute = ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure.http(429, retryAfter: "60")))
        let tsRecoveredRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let log2 = TailscaleEventLog()

        let client2 = HostClient(
            planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .tailscale:
                    return tsShouldSucceed.withLock { $0 } ? tsRecoveredRoute : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    return relayCooldownRoute
                }
            },
            directRelayHeadStart: 0.05,
            higherProbeIntervals: [60],
            reconnectDelay: { _, retryAfter in retryAfter ?? 0.04 }
        )
        let began2 = ContinuousClock.now
        let task2 = Task {
            await client2.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log2.receive($0) }
        }
        defer { task2.cancel() }

        // First attempt: Tailscale fails immediately, Relay fails with HTTP 429 Retry-After: 60 s.
        for _ in 0..<200 where await relayCooldownRoute.openCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await relayCooldownRoute.openCount == 1)

        // Tailscale becomes reachable: ordinary backoff (40 ms) recovers Tailscale AUTOMATICALLY without calling probe(),
        // while Relay remains on cooldown (openCount stays 1).
        tsShouldSucceed.withLock { $0 = true }
        for _ in 0..<200 where await log2.currentRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await log2.currentRoute == .tailscale)
        #expect(ContinuousClock.now - began2 < .seconds(2), "direct retry must not stall on Relay's 60 s Retry-After")
        #expect(await relayCooldownRoute.openCount == 1)
        await client2.stop(detaching: [])
        await task2.value

        // 3) [LAN, Relay, Tailscale] with Relay on 60 s cooldown must remove Relay before splitting so LAN and Tailscale
        //    probe CONCURRENTLY (not serialized behind LAN's 2 s budget).
        let lanConcurrentGate = AsyncGate()
        let lanConcurrentOpened = AsyncGate()
        let tsConcurrentOpened = AsyncGate()
        let coolingRelay3 = ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure.http(429, retryAfter: "60")))
        let lanRound = OSAllocatedUnfairLock(initialState: 0)
        let tsRound = OSAllocatedUnfairLock(initialState: 0)
        let tsFast3 = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
            onOpen: { await tsConcurrentOpened.release() }
        )
        let log3 = TailscaleEventLog()

        let client3 = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), relayTarget, .tailscale(tsEndpoint)]) },
            routeFactory: { target in
                switch target.kind {
                case .lan:
                    let round = lanRound.withLock { c -> Int in c += 1; return c }
                    if round == 1 { return ScriptedNoiseRoute(mode: .failOpen(.reconnecting)) }
                    return ScriptedNoiseRoute(
                        mode: .gatedFailOpen(lanConcurrentGate, RouteFailure(state: .reconnecting)),
                        onOpen: { await lanConcurrentOpened.release() }
                    )
                case .relay:
                    return coolingRelay3
                case .tailscale:
                    let round = tsRound.withLock { c -> Int in c += 1; return c }
                    return round == 1 ? ScriptedNoiseRoute(mode: .failOpen(.reconnecting)) : tsFast3
                }
            },
            directBudget: 3.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 0.05,
            higherProbeIntervals: [60],
            reconnectDelay: { _, retryAfter in retryAfter ?? 0.04 }
        )
        let began3 = ContinuousClock.now
        let task3 = Task {
            await client3.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log3.receive($0) }
        }
        defer {
            task3.cancel()
            Task { await lanConcurrentGate.release() }
        }

        // Round 1 fails LAN + Relay (429 60 s) + Tailscale. Round 2 starts on ordinary backoff with Relay filtered out,
        // so LAN (hanging) and Tailscale (connecting immediately) race concurrently and Tailscale wins far before LAN's 3 s budget.
        #expect(await lanConcurrentOpened.wait(timeout: .seconds(3)))
        #expect(await tsConcurrentOpened.wait(timeout: .seconds(3)))
        for _ in 0..<200 where await log3.currentRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await log3.currentRoute == .tailscale)
        #expect(ContinuousClock.now - began3 < .seconds(2), "Tailscale must not wait behind LAN's 3 s budget when middle Relay is cooling")
        #expect(await coolingRelay3.openCount == 1)
        await lanConcurrentGate.release()
        await client3.stop(detaching: [])
        await task3.value
    }

    @MainActor @Test func singleActiveChannelSwitchesVia1263WhenInFlightHigherTailscaleWinsAfterRelay() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview", "attach", "terminalResume"],
            lan: lanEndpoint,
            tailscale: tsEndpoint
        )

        let tsGate = AsyncGate()
        let closeGate = AsyncGate()
        let closeStarted = AsyncGate()
        let timeline = TailscaleTimeline()

        let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let relayRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            onCloseCleanly: {
                await timeline.record("relay.closeCleanly.start")
                await closeStarted.release()
            },
            closeCleanlyGate: closeGate,
            onCloseCleanlyFinished: {
                await timeline.record("relay.closeCleanly.done")
            }
        )
        let tsRoute = ScriptedNoiseRoute(
            mode: .gatedConnect(tsGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            resumeResult: true,
            onRequest: { req in
                switch req {
                case .attach(let attach):
                    await timeline.record("tailscale.attach.resume=\(attach.resume.map(String.init) ?? "nil")")
                case .overview:
                    await timeline.record("tailscale.overview")
                default:
                    break
                }
            }
        )

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directBudget: 2.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 0.08,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let computer = AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        let host = HostStore(computer: computer, pairing: id.pairing, connection: client)
        host.start()
        defer {
            Task {
                await tsGate.release()
                await closeGate.release()
                await host.stop()
            }
        }

        // Relay wins after 80 ms head start while Tailscale is still in-flight (gated).
        for _ in 0..<200 where host.activeRoute != .relay || host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.activeRoute == .relay)
        #expect(await tsRoute.openCount == 1)

        // Attach a live terminal with scrollback snapshot + seq so resume carries that seq and preserves scrollback.
        let terminal = host.terminal("s-1")
        terminal.attach(columns: 80, rows: 24)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "s-1"
        snapshot.seq = 41
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s-1", seq: 41, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        terminal.receive(.output(.init(session: "s-1", seq: 42, data: Companion.TerminalBytes(Data("scrollback line 1\r\n".utf8)))), applied: AppliedMessage())
        let revisionBefore = terminal.revision
        let replayBefore = terminal.replay
        let outputBefore = terminal.output

        // Release the ALREADY in-flight Tailscale dial: HostClient must upgrade cleanly via #1263
        // without opening a second Tailscale socket!
        await tsGate.release()
        #expect(await closeStarted.wait(timeout: .seconds(3)))
        try await Task.sleep(for: .milliseconds(30))
        // Before relay clean-close finishes, Tailscale must NOT have received Attach yet.
        #expect(await timeline.entries == ["relay.closeCleanly.start"])

        await closeGate.release()
        for _ in 0..<200 where host.activeRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        for _ in 0..<200 where !(await timeline.entries.contains("tailscale.overview")) {
            try await Task.sleep(for: .milliseconds(5))
        }

        let order = await timeline.entries
        let closeDoneIdx = try #require(order.firstIndex(of: "relay.closeCleanly.done"))
        let attachIdx = try #require(order.firstIndex(of: "tailscale.attach.resume=42"))
        let overviewIdx = try #require(order.firstIndex(of: "tailscale.overview"))
        #expect(closeDoneIdx < attachIdx)
        #expect(attachIdx < overviewIdx)
        #expect(await tsRoute.openCount == 1, "must reuse the in-flight Tailscale dial rather than dialing twice")
        #expect(await relayRoute.closeCleanlyCount == 1)
        #expect(terminal.revision == revisionBefore)
        #expect(terminal.replay == replayBefore)
        #expect(!terminal.replay.isEmpty)
        #expect(terminal.output == outputBefore)
        #expect(!terminal.output.isEmpty)

        await host.stop()
    }

    @Test func neutralTailscaleFailuresNeverShowRevokedOrTouchKeychain() async throws {
        let id = Self.makeIdentity()
        let wrongHostKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let tsEndpoint = DirectEndpoint(address: "100.88.14.2", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        // 1) Tailscale unknownDevice + wrong host key fall through neutrally to Relay (never Revoked or keyMismatch).
        for badMode in [
            ScriptedNoiseRoute.Mode.reject(.unknownDevice),
            ScriptedNoiseRoute.Mode.connect(hostPrivateKey: wrongHostKey, welcome: welcome, resumeSupported: false)
        ] {
            let tsBad = ScriptedNoiseRoute(mode: badMode)
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let log1 = TailscaleEventLog()

            let client1 = HostClient(
                planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint), relayTarget]) },
                routeFactory: { target in
                    target.kind == .tailscale ? tsBad : relayRoute
                },
                directRelayHeadStart: 0.5,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let task1 = Task {
                await client1.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log1.receive($0) }
            }
            defer { task1.cancel() }

            for _ in 0..<200 where await log1.routes.last ?? nil != .relay {
                try await Task.sleep(for: .milliseconds(5))
            }
            let states1 = await log1.states
            #expect(await log1.routes.last ?? nil == .relay)
            #expect(!states1.contains(.unknownDevice))
            #expect(!states1.contains(.keyMismatch))
            #expect(!states1.contains(.badHandshake))
            #expect(!states1.contains(.localNetworkDenied))
            await client1.stop(detaching: [])
            await task1.value
        }

        // 2) Tailscale-only unknownDevice, wrong host key, or localNetworkDenied stays .reconnecting, never Revoked/keyMismatch/Local Network denied.
        for mode in [
            ScriptedNoiseRoute.Mode.reject(.unknownDevice),
            .connect(hostPrivateKey: wrongHostKey, welcome: welcome, resumeSupported: false),
            .failOpen(.localNetworkDenied)
        ] {
            let suite = "NeutralTSOnly.\(UUID().uuidString)"
            let keychain = KeychainStore(service: suite)
            try keychain.saveComputer(id.pairing)
            defer { try? keychain.deleteComputer(fingerprint: id.fingerprint) }

            let tsBad = ScriptedNoiseRoute(mode: mode)
            let log2 = TailscaleEventLog()
            let client2 = HostClient(
                planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint)]) },
                routeFactory: { _ in tsBad },
                reconnectDelay: { _, _ in 60 }
            )
            let task2 = Task {
                await client2.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log2.receive($0) }
            }
            defer { task2.cancel() }

            for _ in 0..<200 {
                let opened = await tsBad.openCount > 0
                let reconnecting = await log2.states.contains(.reconnecting)
                if opened && reconnecting { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let states2 = await log2.states
            #expect(states2.contains(.reconnecting))
            #expect(!states2.contains(.unknownDevice))
            #expect(!states2.contains(.keyMismatch))
            #expect(!states2.contains(.badHandshake))
            #expect(!states2.contains(.localNetworkDenied))
            #expect(try keychain.computer(fingerprint: id.fingerprint) == id.pairing)
            await client2.stop(detaching: [])
            await task2.value
        }
    }

    @MainActor @Test func silentTailscaleTunnelDropRecoversImmediatelyWithTerminalResumeAndPathInterfaceDetection() async throws {
        // 1) NetworkPathSnapshot distinguishes utun interface changes even when NWPath.Status stays .satisfied.
        let beforeTunnel = NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0"])
        let afterTunnel = NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0", "utun4"])
        #expect(beforeTunnel != afterTunnel)

        // 2) Live Tailscale connection with open terminal suffers silent tunnel drop (sendPing hangs).
        // Foreground/path probe detects the dead tunnel within probeTimeout, reconnects with ZERO backoff
        // (even though reconnectDelay is 60 s), and sends AttachRequest(resume:) before overview without wiping scrollback.
        let id = Self.makeIdentity()
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview", "attach", "terminalResume"],
            tailscale: tsEndpoint
        )

        let timeline = TailscaleTimeline()
        let firstRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let secondRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            resumeResult: true,
            onRequest: { req in
                switch req {
                case .attach(let attach):
                    await timeline.record("second.attach.resume=\(attach.resume.map(String.init) ?? "nil")")
                case .overview:
                    await timeline.record("second.overview")
                default:
                    break
                }
            }
        )
        let dialCount = OSAllocatedUnfairLock(initialState: 0)

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint)]) },
            routeFactory: { _ in
                let count = dialCount.withLock { c -> Int in c += 1; return c }
                return count == 1 ? firstRoute : secondRoute
            },
            probeTimeout: 0.08,
            reconnectDelay: { _, _ in 60 }
        )
        let computer = AccountComputer(id: id.fingerprint, name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        let host = HostStore(computer: computer, pairing: id.pairing, connection: client)
        host.start()
        defer { Task { await host.stop() } }

        for _ in 0..<200 where host.activeRoute != .tailscale || host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.activeRoute == .tailscale)

        let terminal = host.terminal("s-ts-1")
        terminal.attach(columns: 80, rows: 24)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "s-ts-1"
        snapshot.seq = 16
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s-ts-1", seq: 16, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        terminal.receive(.output(.init(session: "s-ts-1", seq: 17, data: Companion.TerminalBytes(Data("preserved tailscale scrollback\r\n".utf8)))), applied: AppliedMessage())
        let revisionBefore = terminal.revision
        let replayBefore = terminal.replay
        let outputBefore = terminal.output

        // Simulate silent tunnel drop: socket stays open but pings hang.
        await firstRoute.setPingMode(.hang)
        let began = ContinuousClock.now
        await host.probe()

        for _ in 0..<200 where !(await timeline.entries.contains("second.overview")) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let recoveryElapsed = ContinuousClock.now - began
        #expect(recoveryElapsed < .seconds(2), "silent tunnel drop must reconnect immediately without waiting for 60 s backoff")
        #expect(host.state == .connected)
        #expect(host.activeRoute == .tailscale)

        let order = await timeline.entries
        let attachIdx = try #require(order.firstIndex(of: "second.attach.resume=17"))
        let overviewIdx = try #require(order.firstIndex(of: "second.overview"))
        #expect(attachIdx < overviewIdx)
        #expect(terminal.revision == revisionBefore)
        #expect(terminal.replay == replayBefore)
        #expect(!terminal.replay.isEmpty)
        #expect(terminal.output == outputBefore)
        #expect(!terminal.output.isEmpty)

        await host.stop()
    }

    @MainActor @Test func pathMonitorInterfaceChangeProbesActiveTailscaleHost() async throws {
        let id = Self.makeIdentity()
        let suite = "PathMonitorUTUN.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview"],
            tailscale: tsEndpoint
        )

        var dir = LocalComputerDirectory()
        dir.computers[id.fingerprint] = LocalComputerDirectory.Entry(
            name: "Studio",
            info: AccountComputer.Info(platform: "macos"),
            tailscale: LearnedEndpoint(endpoint: tsEndpoint, autoLearned: true),
            pairedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try localStore.save(dir)
        try keychain.saveComputer(id.pairing)

        let tsRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let (pathStream, pathContinuation) = AsyncStream.makeStream(of: NetworkPathSnapshot.self)

        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://runner.example.test")!),
            keychain: keychain,
            localDirectoryStore: localStore,
            pathUpdates: { pathStream },
            routeFactory: { _ in tsRoute },
            directRouteProbe: stubDirectProbe
        )
        defer {
            pathContinuation.finish()
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
        }

        hosts.setActive(true)
        let hostID = HostID(rawValue: id.fingerprint)
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .tailscale)

        // Baseline path snapshot (does not probe), followed by utun interface addition while status stays .satisfied.
        pathContinuation.yield(NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0"]))
        try await Task.sleep(for: .milliseconds(40))
        let pingsBefore = await tsRoute.pingCount

        pathContinuation.yield(NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0", "utun4"]))
        for _ in 0..<200 where await tsRoute.pingCount <= pingsBefore {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await tsRoute.pingCount > pingsBefore)
    }

    @Test func winningLanClosesLosingTailscaleAndStagedInFlightUpgradesRelayToTailscaleToLan() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview", "terminalResume"])

        // 1) LAN (rank 0) connects inside head start while Tailscale (rank 1) is still dialing:
        //    losing Tailscale route must be cancelled & shut down cleanly and Relay never dialed.
        let tsGate1 = AsyncGate()
        let tsOpened1 = AsyncGate()
        let lan1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let ts1 = ScriptedNoiseRoute(
            mode: .gatedConnect(tsGate1, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            onOpen: { await tsOpened1.release() }
        )
        let relay1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let log1 = TailscaleEventLog()

        let client1 = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lan1
                case .tailscale: ts1
                case .relay: relay1
                }
            },
            directRelayHeadStart: 0.25,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task1 = Task {
            await client1.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log1.receive($0) }
        }
        defer {
            task1.cancel()
            Task { await tsGate1.release() }
        }

        for _ in 0..<200 where await log1.routes.last ?? nil != .lan {
            try await Task.sleep(for: .milliseconds(5))
        }
        for _ in 0..<200 where await ts1.shutdownCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log1.routes.last ?? nil == .lan)
        #expect(await ts1.shutdownCount >= 1)
        #expect(await relay1.openCount == 0)
        await client1.stop(detaching: [])
        await task1.value

        // 2) Relay connects after head start while BOTH LAN (rank 0) and Tailscale (rank 1) remain in-flight.
        //    Tailscale finishes first -> upgrades Relay -> Tailscale while keeping LAN in-flight.
        //    LAN finishes next -> upgrades Tailscale -> LAN! Each superseded route closes cleanly.
        let lanGate2 = AsyncGate()
        let tsGate2 = AsyncGate()
        let lan2 = ScriptedNoiseRoute(mode: .gatedConnect(lanGate2, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let ts2 = ScriptedNoiseRoute(mode: .gatedConnect(tsGate2, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let relay2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let log2 = TailscaleEventLog()

        let client2 = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lan2
                case .tailscale: ts2
                case .relay: relay2
                }
            },
            directBudget: 2.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 0.08,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task2 = Task {
            await client2.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log2.receive($0) }
        }
        defer {
            task2.cancel()
            Task {
                await lanGate2.release()
                await tsGate2.release()
            }
        }

        for _ in 0..<200 where await log2.routes.last ?? nil != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log2.routes.last ?? nil == .relay)

        await tsGate2.release()
        for _ in 0..<200 where await log2.currentRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log2.currentRoute == .tailscale)
        #expect(await relay2.closeCleanlyCount == 1)

        await lanGate2.release()
        for _ in 0..<200 where await log2.currentRoute != .lan {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log2.currentRoute == .lan)
        #expect(await log2.switches == [.tailscale, .lan])
        #expect(await ts2.closeCleanlyCount == 1)
        #expect(await lan2.openCount == 1)
        #expect(await ts2.openCount == 1)

        await client2.stop(detaching: [])
        await task2.value
    }

    @Test func tailscaleRouteDisabledFailsOverWithoutPausedAndReturnsVsPausedEntersPaused() async throws {
        let id = Self.makeIdentity()
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview", "terminalResume"])

        // 1) routeDisabled on Tailscale moves to Relay without paused state, then returns to Tailscale when re-enabled.
        let tsUp = OSAllocatedUnfairLock(initialState: true)
        let tsRoute1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let tsRoute2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let tsCalls = OSAllocatedUnfairLock(initialState: 0)
        let log1 = TailscaleEventLog()

        let client1 = HostClient(
            planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                if target.kind == .tailscale {
                    guard tsUp.withLock({ $0 }) else {
                        return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                    }
                    let count = tsCalls.withLock { c -> Int in c += 1; return c }
                    return count == 1 ? tsRoute1 : tsRoute2
                }
                return relayRoute
            },
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task1 = Task {
            await client1.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log1.receive($0) }
        }
        defer { task1.cancel() }

        for _ in 0..<200 where await log1.routes.last ?? nil != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log1.routes.last ?? nil == .tailscale)

        tsUp.withLock { $0 = false }
        try await tsRoute1.push(.closing(.init(reason: WireValue(.routeDisabled))))
        for _ in 0..<200 where await log1.routes.last ?? nil != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log1.routes.last ?? nil == .relay)
        #expect(!(await log1.states.contains(.paused)))

        // Host turns Tailscale back on -> probe returns cleanly to Tailscale.
        tsUp.withLock { $0 = true }
        await client1.probe()
        for _ in 0..<200 where await log1.currentRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log1.currentRoute == .tailscale)
        #expect(await log1.switches.contains(.tailscale))
        await client1.stop(detaching: [])
        await task1.value

        // 2) paused on Tailscale enters .paused without falling back to Relay.
        let tsPauseRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let unusedRelay = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let log2 = TailscaleEventLog()

        let client2 = HostClient(
            planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                target.kind == .tailscale ? tsPauseRoute : unusedRelay
            },
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task2 = Task {
            await client2.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log2.receive($0) }
        }
        defer { task2.cancel() }

        for _ in 0..<200 where await log2.routes.last ?? nil != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await tsPauseRoute.push(.closing(.init(reason: WireValue(.paused))))
        for _ in 0..<200 where !(await log2.states.contains(.paused)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log2.states.contains(.paused))
        #expect(await unusedRelay.openCount == 0)
        await client2.stop(detaching: [])
        await task2.value
    }

    @MainActor @Test func welcomeCannotAddTailscaleOrReplaceUnreachableSavedAddress() async throws {
        let id = Self.makeIdentity()
        let suite = "TailscaleManualReset.\(UUID().uuidString)"
        let domain = "tsmanualreset-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("cred-tok")
        try keychain.saveComputer(id.pairing)

        let goodTS = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let badTS = DirectEndpoint(address: "100.64.99.99", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview", "terminalResume"],
            lan: nil,
            tailscale: goodTS
        )

        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        ], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            routeFactory: { target in
                switch target {
                case .tailscale(let endpoint) where endpoint == goodTS:
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
                case .tailscale:
                    return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
                }
            },
            directRouteProbe: { _, route, _ in
                route == .tailscale ? .reachable(milliseconds: 3) : .unreachable("Offline")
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
        let hostID = HostID(rawValue: id.fingerprint)
        for _ in 0..<300 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .relay)
        #expect(hosts.computer(hostID)?.tailscaleEndpoint == nil)
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: hostID, route: .tailscale, address: goodTS.address, port: String(goodTS.port)) == .saved(endpoint: goodTS, milliseconds: 3))
        for _ in 0..<300 where hosts.computer(hostID)?.activeRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .tailscale)
        #expect(hosts.computer(hostID)?.tailscaleEndpoint == goodTS)

        // Set a manual Tailscale address whose live dial later becomes unreachable -> falls back to Relay neutrally (no Revoked state).
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: hostID, route: .tailscale, address: badTS.address, port: String(badTS.port)) == .saved(endpoint: badTS, milliseconds: 3))
        for _ in 0..<300 where hosts.computer(hostID)?.activeRoute != .relay {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .relay)
        #expect(hosts.computer(hostID)?.state == .connected)
        #expect(hosts.localDirectory.computers[id.fingerprint]?.tailscale == LearnedEndpoint(endpoint: badTS, autoLearned: false))

    }

    @Test func lateCancelledRelayLoserDoesNotCloseReopenedFallbackRelay() async throws {
        let id = Self.makeIdentity()
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        let tsGate1 = AsyncGate()
        let relay1Opened = AsyncGate()
        let lateLoserGate = AsyncGate()
        let relay1 = ScriptedNoiseRoute(
            mode: .gatedFailIgnoreCancel(lateLoserGate, RouteFailure(state: .reconnecting)),
            onOpen: { await relay1Opened.release() }
        )
        let relay2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let ts1 = ScriptedNoiseRoute(mode: .gatedConnect(tsGate1, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let tsCalls = OSAllocatedUnfairLock(initialState: 0)
        let relayCalls = OSAllocatedUnfairLock(initialState: 0)
        let log = TailscaleEventLog()

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.tailscale(tsEndpoint), relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .tailscale:
                    let n = tsCalls.withLock { c -> Int in c += 1; return c }
                    return n == 1 ? ts1 : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    let n = relayCalls.withLock { c -> Int in c += 1; return c }
                    return n == 1 ? relay1 : relay2
                }
            },
            directBudget: 2.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 0.05,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )
        let task = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log.receive($0) }
        }
        defer {
            task.cancel()
            Task {
                await tsGate1.release()
                await lateLoserGate.release()
            }
        }

        // Wait for head start to launch Relay #1 while Tailscale #1 is still dialing.
        #expect(await relay1Opened.wait(timeout: .seconds(3)))
        #expect(await relay1.openCount == 1)

        // Tailscale #1 wins -> Relay #1 is evicted & cancelled, but its dial task stays parked on lateLoserGate.
        await tsGate1.release()
        for _ in 0..<200 where await log.currentRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log.currentRoute == .tailscale)

        // Immediately drop Tailscale #1 -> fallback must open a fresh Relay #2 (not reuse evicted Relay #1).
        await ts1.close()
        for _ in 0..<200 where await log.currentRoute != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log.currentRoute == .relay)
        #expect(await relay2.openCount == 1)

        // Now release Relay #1's delayed return/teardown: fallback Relay #2 must remain untouched and connected.
        await lateLoserGate.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await log.currentRoute == .relay)
        #expect(await relay2.closeCount == 0)
        #expect(await relay2.shutdownCount == 0)
        #expect(await relay1.shutdownCount >= 1)

        await client.stop(detaching: [])
        await task.value
    }

    @Test func deferredRelayUnknownDeviceDiscardedWhenRelayRemovedBeforePendingDirectFails() async throws {
        let id = Self.makeIdentity()
        let tsEndpoint = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.23.0", platform: "macos", features: ["overview"])

        let tsFailGate = AsyncGate()
        let relayOpened = AsyncGate()
        let tsCalls = OSAllocatedUnfairLock(initialState: 0)
        let relayReject = ScriptedNoiseRoute(
            mode: .reject(.unknownDevice),
            onOpen: { await relayOpened.release() }
        )
        let tsRecovered = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let planBox = OSAllocatedUnfairLock(initialState: RoutePlan(targets: [.tailscale(tsEndpoint), relayTarget]))
        let log = TailscaleEventLog()

        let client = HostClient(
            planProvider: { planBox.withLock { $0 } },
            routeFactory: { target in
                switch target.kind {
                case .tailscale:
                    let n = tsCalls.withLock { c -> Int in c += 1; return c }
                    return n == 1
                        ? ScriptedNoiseRoute(mode: .gatedFailOpen(tsFailGate, RouteFailure(state: .reconnecting)))
                        : tsRecovered
                default:
                    return relayReject
                }
            },
            directBudget: 2.0,
            tailscaleBudget: 3.0,
            directRelayHeadStart: 0.05,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 0.04 }
        )
        let task = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { await log.receive($0) }
        }
        defer {
            task.cancel()
            Task { await tsFailGate.release() }
        }

        // Wait for Relay to open after head start and deliver its deferred .unknownDevice while Tailscale is still pending.
        #expect(await relayOpened.wait(timeout: .seconds(3)))
        try await Task.sleep(for: .milliseconds(40))

        // Disable/remove Relay (e.g. toggle off or sign out) BEFORE the pending Tailscale dial fails.
        planBox.withLock { $0 = RoutePlan(targets: [.tailscale(tsEndpoint)]) }
        await client.notifyPolicyChanged()

        // Now let the first Tailscale dial fail: obsolete Relay .unknownDevice must NOT terminate the plan as Revoked;
        // ordinary retry recovers on the second Tailscale attempt.
        await tsFailGate.release()
        for _ in 0..<200 where await log.currentRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await log.currentRoute == .tailscale)
        #expect(!(await log.states.contains(.unknownDevice)))

        await client.stop(detaching: [])
        await task.value
    }

    @MainActor @Test func signedOutTailscaleOnlyTurnsOffDuringRetryAndRelaunchesWithoutDialing() async throws {
        let id = Self.makeIdentity()
        let suite = "SignedOutTSManualReset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let origin = "https://runner.example.test"
        let goodTS = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let badTS = DirectEndpoint(address: "100.64.99.99", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.23.0",
            platform: "macos",
            features: ["overview"],
            lan: nil,
            tailscale: goodTS
        )

        let paired = OSAllocatedUnfairLock(initialState: false)
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .tailscale(let ep) where ep == goodTS:
                    let isFirst = paired.withLock { done -> Bool in
                        if !done { done = true; return true }
                        return false
                    }
                    if isFirst {
                        return ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "secret-ts-reset", welcome: welcome, mode: .link))
                    }
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
                default:
                    return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                }
            },
            directRouteProbe: { _, route, _ in
                route == .tailscale ? .reachable(milliseconds: 3) : .unreachable("Offline")
            }
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
        }

        // Signed out, pair over Tailscale-only (&ts=), receive verified Welcome.tailscale hint.
        let link = PairingLink(
            fingerprint: id.fingerprint,
            secret: "secret-ts-reset",
            name: "Studio",
            lan: nil,
            tailscale: goodTS.address,
            port: goodTS.port,
            relayHostID: nil,
            origin: origin
        )
        hosts.setActive(true)
        await hosts.pair(link: link)
        let hostID = HostID(rawValue: id.fingerprint)
        for _ in 0..<300 where !hosts.isPaired(hostID) || hosts.computer(hostID)?.activeRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.account.credential == nil)
        #expect(hosts.computer(hostID)?.activeRoute == .tailscale)

        // Save a manual Tailscale address whose live dial fails (no Relay fallback exists).
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: hostID, route: .tailscale, address: badTS.address, port: String(badTS.port)) == .saved(endpoint: badTS, milliseconds: 3))
        for _ in 0..<200 where hosts.computer(hostID)?.state == .connected {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.state != .connected)
        #expect(hosts.localDirectory.computers[id.fingerprint]?.tailscale == LearnedEndpoint(endpoint: badTS, autoLearned: false))

        try hosts.setRoutePolicy(.init(disabled: [.tailscale]), for: hostID)
        #expect(hosts.routesTurnedOff(for: hostID))
        #expect(hosts.computer(hostID)?.isRunning == false)
        await hosts.suspend()
        let client = MockConnection(connects: false)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let relaunched = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in client },
            directRouteProbe: { _, _, _ in
                probes.withLock { $0 += 1 }
                return .reachable(milliseconds: 5)
            }
        )
        defer { relaunched.setActive(false) }
        relaunched.setActive(true)
        relaunched.setRouteSurface(.selector, visible: true)
        relaunched.handleForegroundReturn()
        await relaunched.probeConnections()
        #expect(relaunched.openSessionsHost == hostID)
        #expect(relaunched.routesTurnedOff(for: hostID))
        #expect(relaunched.computer(hostID)?.tailscaleEndpoint == badTS)
        #expect(relaunched.computer(hostID)?.isRunning == false)
        #expect(relaunched.dialPlan(for: id.fingerprint).targets.isEmpty)
        #expect(probes.withLock { $0 } == 0)
        let off = try #require(relaunched.computer(hostID)?.routeOverride)
        #expect(off.turnedOff && off.disabled == [.tailscale])
        try relaunched.setRoutePolicy(off.toggling(.tailscale, configured: relaunched.availableRoutes(for: hostID)), for: hostID)
        #expect(relaunched.computer(hostID)?.routeOverride == nil)
        #expect(relaunched.computer(hostID)?.state == .connecting)
        #expect(relaunched.dialPlan(for: id.fingerprint).targets == [.tailscale(badTS)])
    }

    @Test func routeRowReorderDragCoversMultiSlotVariableHeightsTallRowExactCentersReturnToZeroAndCancel() {
        // Equal-height rows (58 pt each, 1 pt separator): [Tailscale, LAN, Relay].
        let framesA: [RouteKind: CGRect] = [
            .tailscale: CGRect(x: 0, y: 0, width: 370, height: 58),
            .lan: CGRect(x: 0, y: 59, width: 370, height: 58),
            .relay: CGRect(x: 0, y: 118, width: 370, height: 58),
        ]
        let orderA: [RouteKind] = [.tailscale, .lan, .relay]
        let metricsA = RouteRowReorder.Metrics(order: orderA, frames: framesA)

        // 1) Continuous 100-step vertical drag of Relay from 3rd row to 1st row with zero oscillation.
        var sessionA = RouteRowReorder.Session(dragged: .relay, order: orderA, metrics: metricsA)!
        var swapCountA = 0
        for step in 1...100 {
            let dy = -130 * (CGFloat(step) / 100.0)
            if sessionA.update(translationY: dy) { swapCountA += 1 }
        }
        #expect(sessionA.originalOrder == orderA, "saved order stays fixed until drop")
        #expect(sessionA.targetOrder == [.relay, .tailscale, .lan])
        #expect(sessionA.targetIndex == 0)
        #expect(sessionA.landingSlotMinY == 0)
        #expect(sessionA.insertionLineY == 0)
        #expect(sessionA.rowOffsetY(for: .tailscale) == 59)
        #expect(sessionA.rowOffsetY(for: .lan) == 59)
        #expect(swapCountA == 2)
        #expect(sessionA.committedOrder() == [.relay, .tailscale, .lan])

        // 2) Equal rows: drag Relay by -70 (crosses into 2nd), then return to 0 -> returns cleanly to original slot.
        var returnSession = RouteRowReorder.Session(dragged: .relay, order: orderA, metrics: metricsA)!
        _ = returnSession.update(translationY: -70)
        #expect(returnSession.targetOrder == [.tailscale, .relay, .lan])
        #expect(returnSession.targetIndex == 1)
        _ = returnSession.update(translationY: 0)
        #expect(returnSession.targetOrder == orderA)
        #expect(returnSession.targetIndex == 2)
        #expect(!returnSession.hasMoved)
        #expect(returnSession.committedOrder() == nil)

        // 3) Cancellation after crossing a slot clears targetOrder and never commits.
        var cancelSession = RouteRowReorder.Session(dragged: .relay, order: orderA, metrics: metricsA)!
        _ = cancelSession.update(translationY: -120)
        #expect(cancelSession.targetOrder == [.relay, .tailscale, .lan])
        #expect(cancelSession.hasMoved)
        cancelSession.cancel()
        #expect(cancelSession.isCancelled)
        #expect(cancelSession.targetOrder == orderA)
        #expect(cancelSession.translationY == 0)
        #expect(!cancelSession.hasMoved)
        #expect(cancelSession.committedOrder() == nil)
        let movedAfterCancel = cancelSession.update(translationY: -120)
        #expect(!movedAfterCancel)
        #expect(cancelSession.committedOrder() == nil)

        // 4) Tall row (84 pt Relay) between shorter rows (58 pt LAN, 64 pt Tailscale) moves cleanly UP and DOWN.
        let orderB: [RouteKind] = [.lan, .relay, .tailscale]
        let framesB: [RouteKind: CGRect] = [
            .lan: CGRect(x: 0, y: 0, width: 370, height: 58),
            .relay: CGRect(x: 0, y: 59, width: 370, height: 84),
            .tailscale: CGRect(x: 0, y: 144, width: 370, height: 64),
        ]
        let metricsB = RouteRowReorder.Metrics(order: orderB, frames: framesB)
        var tallSession = RouteRowReorder.Session(dragged: .relay, order: orderB, metrics: metricsB)!
        let tallOrigCenter = metricsB.slotSpan(for: .relay, in: orderB).midY // 101
        // Exact center drop onto slot 0 (center 42).
        _ = tallSession.update(translationY: tallSession.landingCenterY(at: 0) - tallOrigCenter)
        #expect(tallSession.targetOrder == [.relay, .lan, .tailscale])
        #expect(tallSession.targetIndex == 0)
        #expect(tallSession.landingSlotMinY == 0)
        #expect(tallSession.rowOffsetY(for: .lan) == 85)
        #expect(tallSession.rowOffsetY(for: .tailscale) == 0)
        // Exact center drop onto slot 2 (center 166).
        _ = tallSession.update(translationY: tallSession.landingCenterY(at: 2) - tallOrigCenter)
        #expect(tallSession.targetOrder == [.lan, .tailscale, .relay])
        #expect(tallSession.targetIndex == 2)
        #expect(tallSession.landingSlotMinY == 124) // 58 + 1 + 64 + 1
        #expect(tallSession.rowOffsetY(for: .lan) == 0)
        #expect(tallSession.rowOffsetY(for: .tailscale) == -85)
        // Exact center drop back onto slot 1 (center 101).
        _ = tallSession.update(translationY: tallSession.landingCenterY(at: 1) - tallOrigCenter)
        #expect(tallSession.targetOrder == orderB)
        #expect(tallSession.committedOrder() == nil)

        // 5) Dragging 1st row down across variable-height neighbors to 3rd, then reversing back to 2nd.
        var sessionB = RouteRowReorder.Session(dragged: .lan, order: orderB, metrics: metricsB)!
        var swapCountB = 0
        for step in 1...80 {
            let dy = 180 * (CGFloat(step) / 80.0)
            if sessionB.update(translationY: dy) { swapCountB += 1 }
        }
        #expect(sessionB.targetOrder == [.relay, .tailscale, .lan])
        #expect(swapCountB == 2)
        #expect(sessionB.rowOffsetY(for: .relay) == -59)
        #expect(sessionB.rowOffsetY(for: .tailscale) == -59)
        #expect(sessionB.landingSlotMinY == 150) // 84 + 1 + 64 + 1

        let origLanCenter = metricsB.slotSpan(for: .lan, in: orderB).midY
        _ = sessionB.update(translationY: sessionB.landingCenterY(at: 1) - origLanCenter)
        #expect(sessionB.targetOrder == [.relay, .lan, .tailscale])
        #expect(sessionB.targetIndex == 1)
        #expect(sessionB.rowOffsetY(for: .relay) == -59)
        #expect(sessionB.rowOffsetY(for: .tailscale) == 0)

        // 6) Non-monotonic stale frames fall back safely without negative separator gaps.
        let staleFrames: [RouteKind: CGRect] = [
            .tailscale: CGRect(x: 0, y: 59, width: 370, height: 58),
            .lan: CGRect(x: 0, y: 0, width: 370, height: 58),
            .relay: CGRect(x: 0, y: 118, width: 370, height: 58),
        ]
        let fallbackMetrics = RouteRowReorder.Metrics(order: [.tailscale, .lan, .relay], frames: staleFrames)
        #expect(fallbackMetrics.originY == 0)
        #expect(fallbackMetrics.separatorHeight == RouteRowReorder.Metrics.defaultSeparatorHeight)
    }

    @Test func infoPlistDeclaresTailscaleATSExceptionAlongsideLocalNetworking() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let ats = try #require(info["NSAppTransportSecurity"] as? [String: Any])
        #expect(ats["NSAllowsLocalNetworking"] as? Bool == true)
        let domains = try #require(ats["NSExceptionDomains"] as? [String: Any])
        let tsNet = try #require(domains["ts.net"] as? [String: Any])
        #expect(tsNet["NSIncludesSubdomains"] as? Bool == true)
        #expect(tsNet["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true)
    }
}
