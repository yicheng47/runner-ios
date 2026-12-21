import CryptoKit
import Foundation
import Network
import os
import SwiftUI
import Testing
import UIKit
@testable import Runner

private struct ProbeCall: Equatable, Sendable {
    let endpoint: DirectEndpoint
    let route: RouteKind
    let pairing: PairedComputer?
}

private final class ControlledDirectProbe: @unchecked Sendable {
    private struct Hold {
        let match: @Sendable (DirectEndpoint, RouteKind) -> Bool
        var continuation: CheckedContinuation<DirectProbeResult, Never>?
        var started: AsyncGate
        var resultOverride: DirectProbeResult?
        var cancelled: Bool = false
    }

    private let lock = NSLock()
    private var callsStorage: [ProbeCall] = []
    private var defaultHandler: @Sendable (DirectEndpoint, RouteKind, PairedComputer?) -> DirectProbeResult
    private var holds: [UUID: Hold] = [:]

    init(
        defaultHandler: @escaping @Sendable (DirectEndpoint, RouteKind, PairedComputer?) -> DirectProbeResult = { _, _, _ in
            .reachable(milliseconds: 4)
        }
    ) {
        self.defaultHandler = defaultHandler
    }

    var calls: [ProbeCall] {
        lock.withLock { callsStorage }
    }

    func resetCalls() {
        lock.withLock { callsStorage.removeAll() }
    }

    func setHandler(_ handler: @escaping @Sendable (DirectEndpoint, RouteKind, PairedComputer?) -> DirectProbeResult) {
        lock.withLock { defaultHandler = handler }
    }

    func armHold(
        matching match: @escaping @Sendable (DirectEndpoint, RouteKind) -> Bool
    ) -> (id: UUID, started: AsyncGate) {
        let id = UUID()
        let started = AsyncGate()
        lock.withLock {
            holds[id] = Hold(match: match, continuation: nil, started: started)
        }
        return (id, started)
    }

    func release(_ id: UUID, result: DirectProbeResult) {
        let cont: CheckedContinuation<DirectProbeResult, Never>? = lock.withLock {
            guard var hold = holds[id] else { return nil }
            if let existing = hold.continuation {
                holds.removeValue(forKey: id)
                return existing
            }
            hold.resultOverride = result
            holds[id] = hold
            return nil
        }
        cont?.resume(returning: result)
    }

    func releaseAll(result: DirectProbeResult = .unreachable("released")) {
        let continuations: [CheckedContinuation<DirectProbeResult, Never>] = lock.withLock {
            let pending = holds.values.compactMap(\.continuation)
            holds.removeAll()
            return pending
        }
        for cont in continuations { cont.resume(returning: result) }
    }

    func probe(_ endpoint: DirectEndpoint, _ route: RouteKind, _ pairing: PairedComputer?) async -> DirectProbeResult {
        let matchedHold: (id: UUID, started: AsyncGate)? = lock.withLock {
            callsStorage.append(ProbeCall(endpoint: endpoint, route: route, pairing: pairing))
            for (id, hold) in holds where hold.continuation == nil && hold.match(endpoint, route) {
                return (id, hold.started)
            }
            return nil
        }
        if let matchedHold {
            await matchedHold.started.release()
            return await withCheckedContinuation { cont in
                let immediate: DirectProbeResult? = lock.withLock {
                    guard var hold = holds[matchedHold.id] else { return .unreachable("released") }
                    if let result = hold.resultOverride {
                        holds.removeValue(forKey: matchedHold.id)
                        return result
                    }
                    hold.continuation = cont
                    holds[matchedHold.id] = hold
                    return nil
                }
                if let immediate { cont.resume(returning: immediate) }
            }
        }
        let handler = lock.withLock { defaultHandler }
        return handler(endpoint, route, pairing)
    }
}

private final class FaultableDirectoryBox: @unchecked Sendable {
    struct Failure: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private var directory: LocalComputerDirectory
    private var failLoadMessage: String?
    private var failSaveMessage: String?
    private var saveCountStorage = 0

    init(directory: LocalComputerDirectory = .init(), failLoad: String? = nil, failSave: String? = nil) {
        self.directory = directory
        self.failLoadMessage = failLoad
        self.failSaveMessage = failSave
    }

    var stored: LocalComputerDirectory { lock.withLock { directory } }
    var saveCount: Int { lock.withLock { saveCountStorage } }

    func setFailures(load: String? = nil, save: String? = nil) {
        lock.withLock {
            failLoadMessage = load
            failSaveMessage = save
        }
    }

    func makeStore() -> LocalComputerStore {
        LocalComputerStore(
            load: { [self] in
                try lock.withLock {
                    if let message = failLoadMessage { throw Failure(message: message) }
                    return directory
                }
            },
            save: { [self] next in
                try lock.withLock {
                    saveCountStorage += 1
                    if let message = failSaveMessage { throw Failure(message: message) }
                    directory = next
                }
            }
        )
    }
}

@MainActor
struct ManualRouteEditTests {
    private static func wait(_ condition: () async -> Bool, location: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Expected transition did not occur", sourceLocation: location)
    }

    private static func findElement(in window: UIWindow, identifier: String) -> NSObject? {
        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: Any) -> NSObject? {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
            if let el = node as? NSObject {
                if el.responds(to: idSelector),
                   let id = el.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                    return el
                }
                if let children = el.accessibilityElements {
                    for child in children { if let found = walk(child) { return found } }
                } else {
                    let count = el.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for index in 0..<count {
                            if let child = el.accessibilityElement(at: index), let found = walk(child) {
                                return found
                            }
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for subview in view.subviews {
                    if let found = walk(subview) { return found }
                }
            }
            return nil
        }
        return walk(window)
    }

    private static func findTextFields(in view: UIView) -> [UITextField] {
        var found: [UITextField] = []
        if let tf = view as? UITextField { found.append(tf) }
        for sub in view.subviews { found.append(contentsOf: findTextFields(in: sub)) }
        return found
    }

    private static func waitUntil(in window: UIWindow, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        window.layoutIfNeeded()
        return condition()
    }

    private static func makeHarness(
        paired: Bool = true,
        initialLAN: DirectEndpoint? = nil,
        initialTailscale: DirectEndpoint? = nil,
        routeOverride: ComputerRoutePolicy? = nil,
        secondHost: Bool = false,
        box: FaultableDirectoryBox? = nil,
        probe: ControlledDirectProbe = ControlledDirectProbe(),
        paths: PathStreamDriver? = nil
    ) async throws -> (
        hosts: Hosts,
        id: HostID,
        otherID: HostID,
        pairing: PairedComputer,
        box: FaultableDirectoryBox,
        connection: MockConnection,
        otherConnection: MockConnection,
        domain: String,
        cleanup: @MainActor () -> Void
    ) {
        let suite = "ManualRoute.\(UUID().uuidString)"
        let domain = "mroute-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let id = MockData.mac
        let otherID = MockData.pc
        let pairing = PairedComputer(
            privateKey: Data(repeating: 0x21, count: 32),
            publicKey: MockData.macKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        let otherPairing = PairedComputer(
            privateKey: Data(repeating: 0x22, count: 32),
            publicKey: MockData.pcKey,
            name: "Dev PC",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_100)
        )
        try keychain.saveDeviceCredential("cred-tok")
        if paired { try keychain.saveComputer(pairing) }
        if secondHost { try keychain.saveComputer(otherPairing) }

        var initialDirectory = LocalComputerDirectory()
        if paired {
            initialDirectory.upsert(
                fingerprint: id.rawValue,
                name: "Mac Studio",
                info: .init(platform: "macos", runnerVersion: "0.22.0"),
                relay: .init(hostID: "42", origin: origin),
                lan: initialLAN.map { LearnedEndpoint(endpoint: $0, autoLearned: false) },
                tailscale: initialTailscale.map { LearnedEndpoint(endpoint: $0, autoLearned: false) },
                routeOverride: routeOverride,
                pairedAt: pairing.pairedAt,
                lastSeenAt: nil
            )
        }
        if secondHost {
            initialDirectory.upsert(
                fingerprint: otherID.rawValue,
                name: "Dev PC",
                info: .init(platform: "linux", runnerVersion: "0.22.0"),
                relay: .init(hostID: "43", origin: origin),
                lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.200", port: 41920), autoLearned: false),
                tailscale: nil,
                routeOverride: nil,
                pairedAt: otherPairing.pairedAt,
                lastSeenAt: nil
            )
        }
        let dirBox = box ?? FaultableDirectoryBox(directory: initialDirectory)
        var directoryHosts = [
            AccountComputer(id: id.rawValue, relayHostID: "42", name: "Mac Studio", info: .init(platform: "macos", runnerVersion: "0.22.0"), fingerprint: id.rawValue, online: true)
        ]
        if secondHost {
            directoryHosts.append(
                AccountComputer(id: otherID.rawValue, relayHostID: "43", name: "Dev PC", info: .init(platform: "linux", runnerVersion: "0.22.0"), fingerprint: otherID.rawValue, online: true)
            )
        }
        MockDirectory.serve(directoryHosts, at: domain)

        let conn = MockConnection(overview: MockData.overview(for: id))
        let otherConn = MockConnection(overview: MockData.overview(for: otherID))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let pathUpdates: @Sendable () -> AsyncStream<NetworkPathSnapshot> = {
            if let paths { return paths.makeStream() }
            return AsyncStream { $0.finish() }
        }
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: dirBox.makeStore(),
            connectionFactory: { info, _ in info.id == id.rawValue ? conn : otherConn },
            pathUpdates: pathUpdates,
            directRouteProbe: { endpoint, route, pairedComputer in
                await probe.probe(endpoint, route, pairedComputer)
            }
        )
        let cleanup: @MainActor () -> Void = {
            probe.releaseAll()
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.rawValue)
            try? keychain.deleteComputer(fingerprint: otherID.rawValue)
            try? keychain.deleteDeviceCredential()
        }
        hosts.setActive(true)
        try await wait {
            hosts.hasLoadedDirectory && hosts.computer(id) != nil
                && (!paired || hosts.computer(id)?.pairing != nil)
        }
        return (hosts, id, otherID, pairing, dirBox, conn, otherConn, domain, cleanup)
    }

    // MARK: - 1. Add, replace, normalization, LAN, Tailscale, MagicDNS, validation, unpaired

    @Test func addAndReplaceLANAndTailscaleIncludingMagicDNSNormalizesPersistsAndRecordsReachability() async throws {
        let probe = ControlledDirectProbe { endpoint, route, _ in
            switch (route, endpoint.address) {
            case (.lan, "192.168.1.42"): .reachable(milliseconds: 3)
            case (.lan, "fd7a:115c:a1e0::10"): .reachable(milliseconds: 5)
            case (.tailscale, "mac-studio.tail1a2b.ts.net"): .reachable(milliseconds: 11)
            case (.tailscale, "100.88.14.2"): .reachable(milliseconds: 9)
            default: .unreachable("unexpected")
            }
        }
        let env = try await Self.makeHarness(probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        // Add LAN from nil with surrounding spaces and custom port.
        probe.resetCalls()
        let addedLAN = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: "  192.168.1.42  ", port: " 41925 "
        )
        let expectedLAN = DirectEndpoint(address: "192.168.1.42", port: 41925)
        #expect(addedLAN == .saved(endpoint: expectedLAN, milliseconds: 3))
        #expect(hosts.computer(id)?.lanEndpoint == expectedLAN)
        #expect(hosts.localDirectory.computers[id.rawValue]?.lan == LearnedEndpoint(endpoint: expectedLAN, autoLearned: false))
        #expect(env.box.stored.computers[id.rawValue]?.lan == LearnedEndpoint(endpoint: expectedLAN, autoLearned: false))
        #expect(hosts.directReachability(for: id, route: .lan)?.state == .result(.reachable(milliseconds: 3)))
        #expect(hosts.directReachability(for: id, route: .lan)?.endpoint == expectedLAN)
        // Must verify with the computer's existing pairing and NOT trigger a redundant automatic re-probe.
        #expect(probe.calls == [ProbeCall(endpoint: expectedLAN, route: .lan, pairing: env.pairing)])

        // Replace LAN with bracketed IPv6 address.
        probe.resetCalls()
        let replacedLAN = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: " [fd7a:115c:a1e0::10] ", port: "41920"
        )
        let expectedIPv6 = DirectEndpoint(address: "fd7a:115c:a1e0::10", port: 41920)
        #expect(replacedLAN == .saved(endpoint: expectedIPv6, milliseconds: 5))
        #expect(hosts.computer(id)?.lanEndpoint == expectedIPv6)
        #expect(env.box.stored.computers[id.rawValue]?.lan == LearnedEndpoint(endpoint: expectedIPv6, autoLearned: false))
        #expect(hosts.directReachability(for: id, route: .lan)?.endpoint == expectedIPv6)
        #expect(probe.calls == [ProbeCall(endpoint: expectedIPv6, route: .lan, pairing: env.pairing)])

        // Add Tailscale using MagicDNS with trailing dot.
        probe.resetCalls()
        let addedTS = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .tailscale, address: "mac-studio.tail1a2b.ts.net.", port: "41920"
        )
        let expectedMagicDNS = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        #expect(addedTS == .saved(endpoint: expectedMagicDNS, milliseconds: 11))
        #expect(hosts.computer(id)?.tailscaleEndpoint == expectedMagicDNS)
        #expect(env.box.stored.computers[id.rawValue]?.tailscale == LearnedEndpoint(endpoint: expectedMagicDNS, autoLearned: false))
        #expect(hosts.computer(id)?.lanEndpoint == expectedIPv6)
        #expect(hosts.directReachability(for: id, route: .tailscale)?.state == .result(.reachable(milliseconds: 11)))
        #expect(probe.calls == [ProbeCall(endpoint: expectedMagicDNS, route: .tailscale, pairing: env.pairing)])

        // Replace MagicDNS with Tailscale CGNAT IPv4 and custom port.
        probe.resetCalls()
        let replacedTS = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .tailscale, address: "100.88.14.2", port: "42001"
        )
        let expectedTSIP = DirectEndpoint(address: "100.88.14.2", port: 42001)
        #expect(replacedTS == .saved(endpoint: expectedTSIP, milliseconds: 9))
        #expect(hosts.computer(id)?.tailscaleEndpoint == expectedTSIP)
        #expect(env.box.stored.computers[id.rawValue]?.tailscale == LearnedEndpoint(endpoint: expectedTSIP, autoLearned: false))
        #expect(probe.calls == [ProbeCall(endpoint: expectedTSIP, route: .tailscale, pairing: env.pairing)])
        #expect(hosts.directReachability(for: id, route: .tailscale)?.endpoint == expectedTSIP)
        #expect(hosts.directReachability(for: id, route: .tailscale)?.state == .result(.reachable(milliseconds: 9)))

        // Single trailing dot hostname: probed, returned, cached, HostStore, and persisted endpoints must all match identically.
        probe.setHandler { _, _, _ in .reachable(milliseconds: 7) }
        probe.resetCalls()
        let fqdnResult = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: "  studio.local.  ", port: "41920"
        )
        let expectedFQDN = DirectEndpoint(address: "studio.local", port: 41920)
        #expect(fqdnResult == .saved(endpoint: expectedFQDN, milliseconds: 7))
        #expect(probe.calls == [ProbeCall(endpoint: expectedFQDN, route: .lan, pairing: env.pairing)])
        #expect(hosts.computer(id)?.lanEndpoint == expectedFQDN)
        #expect(hosts.localDirectory.computers[id.rawValue]?.lan?.endpoint == expectedFQDN)
        #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == expectedFQDN)
        #expect(hosts.directReachability(for: id, route: .lan)?.endpoint == expectedFQDN)
        #expect(hosts.directReachability(for: id, route: .lan)?.state == .result(.reachable(milliseconds: 7)))
    }

    @Test func rejectsInvalidInputsAndUnpairedComputersWithoutProbingAndAllowsRetry() async throws {
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 2) }
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id
        probe.resetCalls()

        // Relay route rejected before probing.
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .relay, address: "192.168.1.50", port: "41920") == .invalid(.directRouteOnly))

        // Invalid addresses rejected before probing, including double trailing dots.
        for (route, bad) in [
            (RouteKind.lan, ""),
            (.lan, "http://192.168.1.50"),
            (.lan, "192.168.1.50:41920"),
            (.lan, "999.999.999.999"),
            (.lan, "studio.."),
            (.lan, "..."),
            (.tailscale, ""),
            (.tailscale, "ws://mac.tail.ts.net"),
            (.tailscale, "mac.tail.ts.net:41920"),
            (.tailscale, "mac studio.ts.net"),
            (.tailscale, "mac.tail.ts.net.."),
        ] {
            #expect(DirectEndpoint.validateAddress(DirectEndpoint.normalizedAddress(bad), for: route) != nil)
            let result = await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: route, address: bad, port: "41920")
            if case .invalid(.invalidAddress) = result {} else {
                Issue.record("Expected invalidAddress for \(bad), got \(result)")
            }
        }

        // Invalid ports rejected before probing.
        for badPort in ["", "0", "65536", "abc", "-1", "41920a"] {
            #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.50", port: badPort) == .invalid(.invalidPort))
        }

        // Unknown computer cannot be paired by an IP alone.
        let unknownID = HostID(rawValue: "aaaa bbbb cccc dddd eeee")
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: unknownID, route: .lan, address: "192.168.1.50", port: "41920") == .invalid(.notPaired))
        #expect(hosts.computer(unknownID) == nil)
        #expect(hosts.localDirectory.computers[unknownID.rawValue] == nil)

        #expect(probe.calls.isEmpty)
        #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
        #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)

        // Retry with valid input succeeds.
        let expected = DirectEndpoint(address: "192.168.1.50", port: 41921)
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.50", port: "41921") == .saved(endpoint: expected, milliseconds: 2))
        #expect(hosts.computer(id)?.lanEndpoint == expected)

        // Account-listed unpaired computer cannot be paired by an IP alone either.
        let unpairedProbe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 2) }
        let unpairedEnv = try await Self.makeHarness(paired: false, probe: unpairedProbe)
        defer { unpairedEnv.cleanup() }
        unpairedProbe.resetCalls()
        #expect(await unpairedEnv.hosts.verifyAndSaveManualDirectEndpoint(for: unpairedEnv.id, route: .lan, address: "192.168.1.50", port: "41920") == .invalid(.notPaired))
        #expect(unpairedProbe.calls.isEmpty)
        #expect(!unpairedEnv.hosts.isPaired(unpairedEnv.id))
        #expect(unpairedEnv.box.stored.computers[unpairedEnv.id.rawValue] == nil)
    }

    // MARK: - 2. Failed verification, local persistence failures, and retry

    @Test func failedVerificationLeavesSavedStateAndReachabilityIntactAndSupportsRetry() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { endpoint, _, _ in
            endpoint == initialLAN ? .reachable(milliseconds: 2) : .identityMismatch
        }
        let paths = PathStreamDriver()
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe, paths: paths)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        try await Self.wait { hosts.directReachability(for: id, route: .lan)?.state == .result(.reachable(milliseconds: 2)) }

        for failure in [
            DirectProbeResult.identityMismatch,
            .localNetworkDenied,
            .rejected(ConnectionState.busy.message),
            .unreachable("Timed out after 2 s."),
        ] {
            probe.setHandler { _, _, _ in failure }
            let result = await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.99", port: "41920")
            #expect(result == .verificationFailed(failure))
            #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
            // Failed draft must NOT disturb the saved endpoint's reachability cache.
            #expect(hosts.directReachability(for: id, route: .lan)?.state == .result(.reachable(milliseconds: 2)))
        }

        // Re-testing the already-saved endpoint on failure does update its reachability record without mutating persistence.
        probe.setHandler { _, _, _ in .unreachable("Offline now") }
        let sameFailed = await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: initialLAN.address, port: String(initialLAN.port))
        #expect(sameFailed == .verificationFailed(.unreachable("Offline now")))
        #expect(hosts.directReachability(for: id, route: .lan)?.state == .result(.unreachable("Offline now")))

        // Offline network rejects without invoking directProbe.
        paths.yield(NetworkPathSnapshot(available: false, interfaces: []))
        try await Self.wait { !hosts.networkAvailable }
        probe.resetCalls()
        let offlineResult = await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.99", port: "41920")
        #expect(offlineResult == .verificationFailed(.unreachable("Network unavailable.")))
        #expect(probe.calls.isEmpty)

        // Back online: retry succeeds.
        paths.yield(NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0"]))
        try await Self.wait { hosts.networkAvailable }
        probe.setHandler { _, _, _ in .reachable(milliseconds: 6) }
        let nextLAN = DirectEndpoint(address: "192.168.1.99", port: 41925)
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: nextLAN.address, port: String(nextLAN.port)) == .saved(endpoint: nextLAN, milliseconds: 6))
        #expect(hosts.computer(id)?.lanEndpoint == nextLAN)
        #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == nextLAN)
        #expect(hosts.directReachability(for: id, route: .lan)?.state == .result(.reachable(milliseconds: 6)))
    }

    @Test func localPersistenceFailureKeepsStateConsistentAndSupportsRetry() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 3) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        try await Self.wait { hosts.directReachability(for: id, route: .lan)?.state == .result(.reachable(milliseconds: 3)) }

        // Save fails after probe succeeds: persisted, in-memory, and reachability cache remain unchanged.
        env.box.setFailures(save: "Disk full")
        let nextLAN = DirectEndpoint(address: "192.168.1.77", port: 41922)
        let failedSave = await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: nextLAN.address, port: String(nextLAN.port))
        #expect(failedSave == .saveFailed("Disk full"))
        #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
        #expect(hosts.localDirectory.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        #expect(hosts.directReachability(for: id, route: .lan)?.endpoint == initialLAN)

        // Retry after storage recovers saves cleanly.
        env.box.setFailures(save: nil)
        let retried = await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: nextLAN.address, port: String(nextLAN.port))
        #expect(retried == .saved(endpoint: nextLAN, milliseconds: 3))
        #expect(hosts.computer(id)?.lanEndpoint == nextLAN)
        #expect(hosts.localDirectory.computers[id.rawValue]?.lan?.endpoint == nextLAN)
        #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == nextLAN)
        #expect(hosts.directReachability(for: id, route: .lan)?.endpoint == nextLAN)
    }

    @Test func unloadedDirectoryLoadFailureSurfacesSaveErrorAndRecoversOnRetry() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let id = MockData.mac
        let pairing = PairedComputer(
            privateKey: Data(repeating: 0x21, count: 32),
            publicKey: MockData.macKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        var diskDir = LocalComputerDirectory()
        diskDir.upsert(
            fingerprint: id.rawValue,
            name: "Mac Studio",
            info: .init(platform: "macos"),
            relay: nil,
            lan: nil,
            pairedAt: pairing.pairedAt,
            lastSeenAt: nil
        )
        let box = FaultableDirectoryBox(directory: diskDir, failLoad: "Storage unreadable")
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 5) }
        let env = try await Self.makeHarness(box: box, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts

        probe.resetCalls()
        let baseline = try #require(hosts.manualRouteEditBaseline(for: id, route: .lan))
        let first = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: initialLAN.address, port: String(initialLAN.port), baseline: baseline
        )
        #expect(first == .saveFailed("Storage unreadable"))
        #expect(probe.calls.isEmpty)

        // Disk becomes readable again; retry succeeds.
        box.setFailures(load: nil, save: nil)
        let retryBaseline = try #require(hosts.manualRouteEditBaseline(for: id, route: .lan))
        let second = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: initialLAN.address, port: String(initialLAN.port), baseline: retryBaseline
        )
        #expect(second == .saved(endpoint: initialLAN, milliseconds: 5))
        #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
        #expect(box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
    }

    @Test func unloadedDirectoryRecoveryWithNonEmptyDiskEndpointSyncsHostStoreRejectsStaleAndSupportsRetry() async throws {
        let existingOnDisk = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let replacement = DirectEndpoint(address: "192.168.1.99", port: 41925)
        let id = MockData.mac
        let pairing = PairedComputer(
            privateKey: Data(repeating: 0x21, count: 32),
            publicKey: MockData.macKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        var diskDir = LocalComputerDirectory()
        diskDir.upsert(
            fingerprint: id.rawValue,
            name: "Mac Studio",
            info: .init(platform: "macos"),
            relay: nil,
            lan: LearnedEndpoint(endpoint: existingOnDisk, autoLearned: false),
            pairedAt: pairing.pairedAt,
            lastSeenAt: nil
        )
        let box = FaultableDirectoryBox(directory: diskDir, failLoad: "Storage unreadable")
        let probe = ControlledDirectProbe { _, _, _ in .unreachable("Unreachable") }
        let env = try await Self.makeHarness(box: box, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts

        #expect(hosts.computer(id)?.lanEndpoint == nil)
        box.setFailures(load: nil, save: nil)
        probe.resetCalls()

        // Default (no supplied baseline) call recovers disk A, syncs HostStore to A, and returns stale without probing or overwriting A.
        let recovered = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: replacement.address, port: String(replacement.port)
        )
        #expect(recovered == .stale)
        #expect(probe.calls.isEmpty)
        #expect(hosts.computer(id)?.lanEndpoint == existingOnDisk)
        #expect(hosts.localDirectory.computers[id.rawValue]?.lan?.endpoint == existingOnDisk)
        #expect(box.stored.computers[id.rawValue]?.lan?.endpoint == existingOnDisk)

        // Failed probe retry keeps synced A intact.
        let failedRetry = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: replacement.address, port: String(replacement.port)
        )
        #expect(failedRetry == .verificationFailed(.unreachable("Unreachable")))
        #expect(hosts.computer(id)?.lanEndpoint == existingOnDisk)
        #expect(box.stored.computers[id.rawValue]?.lan?.endpoint == existingOnDisk)

        // Reachable retry now replaces A cleanly.
        probe.setHandler { _, _, _ in .reachable(milliseconds: 6) }
        let succeededRetry = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: replacement.address, port: String(replacement.port)
        )
        #expect(succeededRetry == .saved(endpoint: replacement, milliseconds: 6))
        #expect(hosts.computer(id)?.lanEndpoint == replacement)
        #expect(box.stored.computers[id.rawValue]?.lan?.endpoint == replacement)
    }

    // MARK: - 3. Stale cases with held probes, pre-task intervals, and retry

    @Test func preTaskBaselineRejectsStaleIntervalWithoutProbing() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 2) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        // 1) Network generation advances between tap and Task execution.
        let baseline1 = try #require(hosts.manualRouteEditBaseline(for: id, route: .lan))
        hosts.handleForegroundReturn()
        probe.resetCalls()
        let staleNet = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: "192.168.1.60", port: "41920", baseline: baseline1
        )
        #expect(staleNet == .stale)
        #expect(probe.calls.isEmpty)
        #expect(hosts.computer(id)?.lanEndpoint == initialLAN)

        // 2) Competing edit happens between tap and Task execution.
        let baseline2 = try #require(hosts.manualRouteEditBaseline(for: id, route: .lan))
        let competing = DirectEndpoint(address: "192.168.1.88", port: 41921)
        try hosts.applyTestRouteUpdate(for: id, lan: competing)
        probe.resetCalls()
        let staleCompete = await hosts.verifyAndSaveManualDirectEndpoint(
            for: id, route: .lan, address: "192.168.1.61", port: "41920", baseline: baseline2
        )
        #expect(staleCompete == .stale)
        #expect(probe.calls.isEmpty)
        #expect(hosts.computer(id)?.lanEndpoint == competing)
    }

    @Test func heldProbeRejectsCancellationNetworkChangeCompetingEditABAAndOverlapThenAllowsRetry() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 3) }
        let paths = PathStreamDriver()
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe, paths: paths)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        // A) Cancellation while probe is held (even when stub probe returns .reachable after cancel).
        do {
            let candidate = "192.168.1.60"
            let hold = probe.armHold { ep, route in route == .lan && ep.address == candidate }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: candidate, port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            task.cancel()
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .cancelled)
            #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        }

        // B) Network transition while probe is held.
        do {
            let candidate = "192.168.1.61"
            let hold = probe.armHold { ep, route in route == .lan && ep.address == candidate }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: candidate, port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            paths.yield(NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0"], gateways: ["192.168.2.1"]))
            let genBefore = hosts.networkGeneration
            paths.yield(NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0"], gateways: ["192.168.3.1"]))
            try await Self.wait { hosts.networkGeneration > genBefore }
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        }

        // C) Competing address update (QR/link) and ABA (A -> B -> A) while probe is held.
        do {
            let candidate = "192.168.1.62"
            let hold = probe.armHold { ep, route in route == .lan && ep.address == candidate }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: candidate, port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            let other = DirectEndpoint(address: "192.168.1.90", port: 41920)
            try hosts.applyTestRouteUpdate(for: id, lan: other)
            try hosts.applyTestRouteUpdate(for: id, lan: initialLAN)
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        }

        // D) Overlapping newer manual Test & Save on same route supersedes the earlier one.
        do {
            let hold1 = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.63" }
            let hold2 = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.64" }
            let task1 = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.63", port: "41920") }
            #expect(await hold1.started.wait(timeout: .seconds(2)))
            let task2 = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.64", port: "41920") }
            #expect(await hold2.started.wait(timeout: .seconds(2)))
            // Earlier probe returns FIRST while newer probe is still running -> must be rejected as stale!
            probe.release(hold1.id, result: .reachable(milliseconds: 1))
            #expect(await task1.value == .stale)
            #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
            // Newer probe returns -> saves cleanly!
            probe.release(hold2.id, result: .reachable(milliseconds: 7))
            let expected = DirectEndpoint(address: "192.168.1.64", port: 41920)
            #expect(await task2.value == .saved(endpoint: expected, milliseconds: 7))
            #expect(hosts.computer(id)?.lanEndpoint == expected)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == expected)
        }
    }

    @Test func heldProbeRejectsHostReplacementRevocationForgetAndRepairThenAllowsRetry() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 3) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        // 1) Host revocation (.unknownDevice) while probe is held.
        do {
            let hold = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.70" }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.70", port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            await env.connection.state(.unknownDevice)
            try await Self.wait { hosts.computer(id)?.state == .unknownDevice }
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        }

        // 2) Re-pairing (PIN repair from revoked -> new HostStore + new pairing) while another probe is held or attempted.
        do {
            let revokedStore = try #require(hosts.computer(id))
            #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.71", port: "41920") == .stale)
            hosts.presentPinPairing(target: id)
            await hosts.pair(pin: MockConnection.pairingPin, for: id)
            try await Self.wait { hosts.computer(id) !== revokedStore && hosts.computer(id)?.state == .connected }
            // Retry after re-pair succeeds with the new pairing!
            let repairedLAN = DirectEndpoint(address: "192.168.1.72", port: 41920)
            #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: repairedLAN.address, port: "41920") == .saved(endpoint: repairedLAN, milliseconds: 3))
            #expect(hosts.computer(id)?.lanEndpoint == repairedLAN)
        }

        // 3) Host replacement via directory relayHostID change on a stopped host while probe is held.
        do {
            let currentLAN = try #require(hosts.computer(id)?.lanEndpoint)
            let oldStore = try #require(hosts.computer(id))
            // Turn off routes so host stops; changing relayHostID in directory replaces stopped HostStore.
            try hosts.setRoutePolicy(.init(disabled: [.lan, .relay]), for: id)
            await oldStore.waitForStop()
            let hold = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.73" }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.73", port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            MockDirectory.serve([
                AccountComputer(id: id.rawValue, relayHostID: "99", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: id.rawValue, online: true)
            ], at: env.domain)
            await hosts.refreshComputers()
            try await Self.wait { hosts.computer(id) !== oldStore }
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(hosts.computer(id)?.lanEndpoint == currentLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == currentLAN)
            try hosts.setRoutePolicy(.init(), for: id)
        }

        // 4) Re-pairing while a probe on a healthy host is held (via forget + re-pair or forget alone).
        do {
            let currentLAN = try #require(hosts.computer(id)?.lanEndpoint)
            let hold = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.74" }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.74", port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            await hosts.forgetHost(id)
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(!hosts.isPaired(id))
            #expect(hosts.localDirectory.computers[id.rawValue] == nil)
            #expect(env.box.stored.computers[id.rawValue] == nil)
            #expect(currentLAN.address == "192.168.1.72")
        }
    }

    @Test func heldProbeRejectsInPlaceRepairWithDifferentKeysAndSignOut() async throws {
        // Verify direct re-pair (saving new pairing keys while probe is held) and sign-out both reject stale manual edits.
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 3) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        // 1) savePairedAtomically runs mid-probe (re-pair): stale edit must be rejected.
        do {
            let hold = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.80" }
            let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.80", port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            let renewed = PairedComputer(
                privateKey: Data(repeating: 0x99, count: 32),
                publicKey: MockData.macKey,
                name: "Mac Studio",
                pairedAt: Date(timeIntervalSince1970: 1_790_500_000)
            )
            try hosts.savePairedAtomically(
                renewed,
                relay: nil,
                lan: nil,
                tailscale: nil,
                welcome: nil,
                fallbackName: "Mac Studio",
                fallbackInfo: .init(platform: "macos")
            )
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(hosts.localDirectory.computers[id.rawValue]?.lan?.endpoint == initialLAN)
            #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == initialLAN)
        }

        // 2) Sign-out while probe is held advances networkGeneration and rejects stale edit.
        let env2 = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env2.cleanup() }
        do {
            let hold = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.81" }
            let task = Task { await env2.hosts.verifyAndSaveManualDirectEndpoint(for: env2.id, route: .lan, address: "192.168.1.81", port: "41920") }
            #expect(await hold.started.wait(timeout: .seconds(2)))
            await env2.hosts.signOut()
            probe.release(hold.id, result: .reachable(milliseconds: 2))
            #expect(await task.value == .stale)
            #expect(env2.hosts.computer(env2.id)?.lanEndpoint == initialLAN)
            #expect(env2.box.stored.computers[env2.id.rawValue]?.lan?.endpoint == initialLAN)
        }
    }

    // MARK: - 4. Unrelated settings survival, disabled routes, turned-off, and single-open-computer lifecycle

    @Test func commitsAgainstCurrentDirectoryPreservingUnrelatedSettingsDisabledRoutesAndSingleOpenHost() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 4) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, secondHost: true, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id, otherID = env.otherID

        hosts.selectSessionsHost(id)
        try await Self.wait { hosts.computer(id)?.state == .connected && hosts.computer(otherID)?.isRunning == false }

        // Hold a LAN edit on `id` while unrelated settings change: priority, disabled LAN switch, Tailscale endpoint, and another computer.
        let hold = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.55" }
        let task = Task { await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: "192.168.1.55", port: "41929") }
        #expect(await hold.started.wait(timeout: .seconds(2)))

        let customPolicy = ComputerRoutePolicy(useDefault: false, order: [.tailscale, .lan, .relay], disabled: [.lan])
        try hosts.setRoutePolicy(customPolicy, for: id)
        let addedTS = DirectEndpoint(address: "studio.tail.ts.net", port: 41920)
        try hosts.applyTestRouteUpdate(for: id, tailscale: addedTS)
        let otherLAN = DirectEndpoint(address: "192.168.1.201", port: 41920)
        try hosts.applyTestRouteUpdate(for: otherID, lan: otherLAN)

        probe.release(hold.id, result: .reachable(milliseconds: 4))
        let expectedLAN = DirectEndpoint(address: "192.168.1.55", port: 41929)
        #expect(await task.value == .saved(endpoint: expectedLAN, milliseconds: 4))

        // Unrelated changes all survived on disk and in memory; disabled LAN stays off with no Ready cache.
        let entry = try #require(env.box.stored.computers[id.rawValue])
        #expect(entry.lan == LearnedEndpoint(endpoint: expectedLAN, autoLearned: false))
        #expect(entry.tailscale?.endpoint == addedTS)
        #expect(entry.routeOverride == customPolicy)
        #expect(env.box.stored.computers[otherID.rawValue]?.lan?.endpoint == otherLAN)
        #expect(hosts.isRouteDisabled(.lan, for: id))
        #expect(hosts.routeOrder(for: id) == [.tailscale, .lan, .relay])
        #expect(hosts.directReachability(for: id, route: .lan) == nil)
        #expect(try hosts.account.keychain.computer(fingerprint: id.rawValue) == env.pairing)

        // Standby computer edit verifies & updates reachability without starting it or disturbing open host.
        let standbyTS = DirectEndpoint(address: "dev-pc.tail.ts.net", port: 41920)
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: otherID, route: .tailscale, address: standbyTS.address, port: "41920") == .saved(endpoint: standbyTS, milliseconds: 4))
        #expect(hosts.computer(otherID)?.tailscaleEndpoint == standbyTS)
        #expect(hosts.computer(otherID)?.isRunning == false)
        #expect(hosts.directReachability(for: otherID, route: .tailscale)?.state == .result(.reachable(milliseconds: 4)))
        #expect(hosts.openSessionsHost == id && hosts.computer(id)?.state == .connected)

        // Turned-off computer accepts a verified edit while staying completely turned off and disconnected.
        try hosts.setRoutePolicy(.init(disabled: [.lan, .tailscale, .relay]), for: id)
        await hosts.computer(id)?.waitForStop()
        #expect(hosts.routesTurnedOff(for: id))
        let offEdit = DirectEndpoint(address: "192.168.1.56", port: 41920)
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: offEdit.address, port: "41920") == .saved(endpoint: offEdit, milliseconds: 4))
        #expect(hosts.routesTurnedOff(for: id))
        #expect(hosts.computer(id)?.lanEndpoint == offEdit)
        #expect(hosts.computer(id)?.isRunning == false)
        #expect(hosts.directReachability(for: id, route: .lan) == nil)
    }

    // MARK: - 5. RouteDetailView UI flows: Add, draft edits, Cancel, navigation away, save failure retry, distinct flows

    @Test func routeDetailViewHandlesAddDraftChangesCancelDisappearAndSaveFailureRetry() async throws {
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 5) }
        let env = try await Self.makeHarness(probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1000)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func show(_ route: RouteKind) {
            window.rootViewController = UIHostingController(rootView: NavigationStack { RouteDetailView(id: id, route: route) }.environment(hosts))
        }

        // 1) Add Tailscale with MagicDNS, including invalid input check and Scan row distinct flow.
        show(.tailscale)
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave") != nil })
        let scanRow = try #require(Self.findElement(in: window, identifier: "host.routes.scan"))
        #expect(scanRow.accessibilityActivate())
        #expect(hosts.pairingPresentation?.targetHost == id)
        hosts.dismissPairing()

        let fields = Self.findTextFields(in: window)
        try #require(fields.count >= 2)
        let tsAddressField = fields[0]
        let tsPortField = fields[1]

        tsAddressField.text = "mac.tail.ts.net:41920"
        tsAddressField.sendActions(for: .editingChanged)
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.addressError") != nil })

        tsAddressField.text = "mac-studio.tail1a2b.ts.net."
        tsAddressField.sendActions(for: .editingChanged)
        tsPortField.text = "41925"
        tsPortField.sendActions(for: .editingChanged)
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.addressError") == nil })

        // Local save failure keeps draft for retry and does NOT show Verified.
        env.box.setFailures(save: "Disk busy")
        let addBtn = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave"))
        #expect(addBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.saveError") != nil })
        #expect(Self.findElement(in: window, identifier: "host.routes.tailscale.probeResult") == nil)
        #expect(hosts.computer(id)?.tailscaleEndpoint == nil)
        #expect(tsAddressField.text == "mac-studio.tail1a2b.ts.net.")

        // Retry after storage recovers saves normalized MagicDNS and transitions to saved view with Verified.
        env.box.setFailures(save: nil)
        let retryBtn = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave"))
        #expect(retryBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.routes.tailscale.test") != nil
                && Self.findElement(in: window, identifier: "host.routes.tailscale.probeResult") != nil
        })
        let savedTS = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41925)
        #expect(hosts.computer(id)?.tailscaleEndpoint == savedTS)
        #expect(env.box.stored.computers[id.rawValue]?.tailscale?.endpoint == savedTS)
        #expect(tsAddressField.text == savedTS.address)

        // 2) Changing port field mid-probe cancels stale probe; stale completion does NOT clear newer edit or verify old port.
        let editBtn = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.edit"))
        #expect(editBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave") != nil })

        let holdOldPort = probe.armHold { ep, route in route == .tailscale && ep.port == 41930 }
        tsPortField.text = "41930"
        tsPortField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveOldPort = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave"))
        #expect(saveOldPort.accessibilityActivate())
        #expect(await holdOldPort.started.wait(timeout: .seconds(2)))

        // User edits port to 41931 while 41930 probe is still in flight.
        tsPortField.text = "41931"
        tsPortField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        // Stale 41930 probe returns .reachable: must NOT save 41930, must NOT clear 41931 draft, must NOT show Verified!
        probe.release(holdOldPort.id, result: .reachable(milliseconds: 99))
        try await Task.sleep(for: .milliseconds(60))
        #expect(hosts.computer(id)?.tailscaleEndpoint == savedTS)
        #expect(tsPortField.text == "41931")
        #expect(Self.findElement(in: window, identifier: "host.routes.tailscale.probeResult") == nil)

        // Now save the newer 41931 draft.
        let saveNewPort = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave"))
        #expect(saveNewPort.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) {
            hosts.computer(id)?.tailscaleEndpoint?.port == 41931
                && Self.findElement(in: window, identifier: "host.routes.tailscale.probeResult") != nil
        })

        // 3) Cancel while probe is held discards edit and restores saved endpoint.
        let editForCancel = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.edit"))
        #expect(editForCancel.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave") != nil })
        let holdCancel = probe.armHold { ep, route in route == .tailscale && ep.address == "100.64.10.10" }
        tsAddressField.text = "100.64.10.10"
        tsAddressField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveCancel = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave"))
        #expect(saveCancel.accessibilityActivate())
        #expect(await holdCancel.started.wait(timeout: .seconds(2)))
        let cancelBtn = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.edit"))
        #expect(cancelBtn.accessibilityActivate())
        probe.release(holdCancel.id, result: .reachable(milliseconds: 2))
        try await Task.sleep(for: .milliseconds(60))
        #expect(hosts.computer(id)?.tailscaleEndpoint == DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41931))
        #expect(tsAddressField.text == "mac-studio.tail1a2b.ts.net")
        #expect(Self.findElement(in: window, identifier: "host.routes.tailscale.probeResult") == nil)

        // 4) Navigating away while probe is held cancels and prevents saving.
        let editForLeave = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.edit"))
        #expect(editForLeave.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave") != nil })
        let holdLeave = probe.armHold { ep, route in route == .tailscale && ep.address == "100.64.10.20" }
        tsAddressField.text = "100.64.10.20"
        tsAddressField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveLeave = try #require(Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave"))
        #expect(saveLeave.accessibilityActivate())
        #expect(await holdLeave.started.wait(timeout: .seconds(2)))
        // Navigate away (unmount RouteDetailView).
        window.rootViewController = UIHostingController(rootView: EmptyView())
        try await Task.sleep(for: .milliseconds(60))
        probe.release(holdLeave.id, result: .reachable(milliseconds: 2))
        try await Task.sleep(for: .milliseconds(60))
        #expect(hosts.computer(id)?.tailscaleEndpoint == DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41931))
        #expect(env.box.stored.computers[id.rawValue]?.tailscale?.endpoint == DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41931))
    }

    @Test func routeDetailViewHandlesAddressEditOverlapCompetingUpdateRevocationAndDistinctProbes() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 4) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1000)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func show(_ route: RouteKind) {
            window.rootViewController = UIHostingController(rootView: NavigationStack { RouteDetailView(id: id, route: route) }.environment(hosts))
        }

        try await Self.wait { hosts.computer(id)?.state == .connected && hosts.localDirectory.computers[id.rawValue]?.lastSeenAt != nil }
        _ = try env.box.makeStore().load()

        show(.lan)
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.test") != nil })

        // 1) Distinct Test connection probes saved endpoint without saving or entering edit mode.
        let beforeEntry = env.box.stored.computers[id.rawValue]
        let saveCountBefore = env.box.saveCount
        let testBtn = try #require(Self.findElement(in: window, identifier: "host.routes.lan.test"))
        #expect(testBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.probeResult") != nil })
        #expect(env.box.saveCount == saveCountBefore)
        #expect(env.box.stored.computers[id.rawValue] == beforeEntry)
        #expect(Self.findElement(in: window, identifier: "host.routes.lan.test") != nil)

        // 2) Changing address mid-probe and immediately starting a newer Test & Save keeps newer draft intact.
        let editBtn = try #require(Self.findElement(in: window, identifier: "host.routes.lan.edit"))
        #expect(editBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.testAndSave") != nil })

        let addressField = try #require(Self.findTextFields(in: window).first { $0.text == initialLAN.address })
        let holdA = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.50" }
        let holdB = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.51" }
        addressField.text = "192.168.1.50"
        addressField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveA = try #require(Self.findElement(in: window, identifier: "host.routes.lan.testAndSave"))
        #expect(saveA.accessibilityActivate())
        #expect(await holdA.started.wait(timeout: .seconds(2)))

        addressField.text = "192.168.1.51"
        addressField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveB = try #require(Self.findElement(in: window, identifier: "host.routes.lan.testAndSave"))
        #expect(saveB.accessibilityActivate())
        #expect(await holdB.started.wait(timeout: .seconds(2)))

        // Stale A finishes while B is still in flight: must NOT save A, must NOT clear B, must NOT show Verified!
        probe.release(holdA.id, result: .reachable(milliseconds: 1))
        try await Task.sleep(for: .milliseconds(50))
        #expect(hosts.computer(id)?.lanEndpoint == initialLAN)
        #expect(addressField.text == "192.168.1.51")
        #expect(Self.findElement(in: window, identifier: "host.routes.lan.probeResult") == nil)

        // B finishes: saves 192.168.1.51 and shows Verified.
        probe.release(holdB.id, result: .reachable(milliseconds: 6))
        try #require(await Self.waitUntil(in: window) {
            hosts.computer(id)?.lanEndpoint == DirectEndpoint(address: "192.168.1.51", port: 41920)
                && Self.findElement(in: window, identifier: "host.routes.lan.probeResult") != nil
        })

        // 3) Competing link update arriving mid-probe prevents stale save and updates displayed address without false Verified.
        let editCompete = try #require(Self.findElement(in: window, identifier: "host.routes.lan.edit"))
        #expect(editCompete.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.testAndSave") != nil })
        let holdCompete = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.52" }
        addressField.text = "192.168.1.52"
        addressField.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveCompete = try #require(Self.findElement(in: window, identifier: "host.routes.lan.testAndSave"))
        #expect(saveCompete.accessibilityActivate())
        #expect(await holdCompete.started.wait(timeout: .seconds(2)))
        let competingLAN = DirectEndpoint(address: "192.168.1.88", port: 41925)
        try hosts.applyTestRouteUpdate(for: id, lan: competingLAN)
        probe.release(holdCompete.id, result: .reachable(milliseconds: 2))
        try #require(await Self.waitUntil(in: window) { addressField.text == competingLAN.address })
        #expect(hosts.computer(id)?.lanEndpoint == competingLAN)
        #expect(Self.findElement(in: window, identifier: "host.routes.lan.probeResult") == nil)

        // 4) Distinct Test relay flow stays separate and operational.
        await env.connection.event(.route(.relay))
        await env.connection.setActiveRouteProbeHandler { _, _ in .reachable(milliseconds: 19) }
        show(.relay)
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.relay.test") != nil })
        let relayBtn = try #require(Self.findElement(in: window, identifier: "host.routes.relay.test"))
        #expect(relayBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.relay.probeResult") != nil })

        // 5) Revocation mid-probe on LAN route page prevents stale save.
        show(.lan)
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.edit") != nil })
        let editRevoke = try #require(Self.findElement(in: window, identifier: "host.routes.lan.edit"))
        #expect(editRevoke.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.testAndSave") != nil })
        let lanField2 = try #require(Self.findTextFields(in: window).first { $0.text == competingLAN.address })
        let holdRevoke = probe.armHold { ep, route in route == .lan && ep.address == "192.168.1.53" }
        lanField2.text = "192.168.1.53"
        lanField2.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(40))
        let saveRevoke = try #require(Self.findElement(in: window, identifier: "host.routes.lan.testAndSave"))
        #expect(saveRevoke.accessibilityActivate())
        #expect(await holdRevoke.started.wait(timeout: .seconds(2)))
        await env.connection.state(.unknownDevice)
        try await Self.wait { hosts.computer(id)?.state == .unknownDevice }
        probe.release(holdRevoke.id, result: .reachable(milliseconds: 2))
        try await Task.sleep(for: .milliseconds(60))
        #expect(hosts.computer(id)?.lanEndpoint == competingLAN)
        #expect(env.box.stored.computers[id.rawValue]?.lan?.endpoint == competingLAN)
    }

    @Test func mountedRouteDetailViewResyncsAfterUnavailableAndRepairWithDifferentEndpoint() async throws {
        let initialLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let repairedLAN = DirectEndpoint(address: "192.168.1.88", port: 41925)
        let probe = ControlledDirectProbe { _, _, _ in .reachable(milliseconds: 3) }
        let env = try await Self.makeHarness(initialLAN: initialLAN, probe: probe)
        defer { env.cleanup() }
        let hosts = env.hosts, id = env.id

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1000)
        window.rootViewController = UIHostingController(rootView: NavigationStack { RouteDetailView(id: id, route: .lan) }.environment(hosts))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        // Mounted route page initially displays endpoint A.
        try #require(await Self.waitUntil(in: window) {
            Self.findTextFields(in: window).contains { $0.text == initialLAN.address }
                && Self.findTextFields(in: window).contains { $0.text == String(initialLAN.port) }
        })

        // Host becomes revoked -> same mounted RouteDetailView switches to Route unavailable.
        let revokedStore = try #require(hosts.computer(id))
        await env.connection.state(.unknownDevice)
        try #require(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.routes.lan.test") == nil
        })

        // Re-pair in place via an incoming pairing link that carries different LAN endpoint B.
        let link = PairingLink(
            fingerprint: id.rawValue,
            secret: MockConnection.pairingSecret,
            name: "Mac Studio",
            lan: repairedLAN.address,
            tailscale: nil,
            port: repairedLAN.port,
            relayHostID: "42",
            origin: hosts.account.service.canonicalOrigin
        )
        await hosts.pair(link: link)
        try await Self.wait {
            hosts.computer(id) !== revokedStore
                && hosts.computer(id)?.state == .connected
                && hosts.computer(id)?.lanEndpoint == repairedLAN
        }

        // Same mounted RouteDetailView returns and MUST show endpoint B (never stale A).
        try #require(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.routes.lan.test") != nil
                && Self.findTextFields(in: window).contains { $0.text == repairedLAN.address }
                && Self.findTextFields(in: window).contains { $0.text == String(repairedLAN.port) }
        })

        // Test connection verifies endpoint B (the displayed endpoint) and shows Verified.
        probe.resetCalls()
        let testBtn = try #require(Self.findElement(in: window, identifier: "host.routes.lan.test"))
        #expect(testBtn.accessibilityActivate())
        try #require(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.routes.lan.probeResult") != nil
        })
        #expect(probe.calls.last?.endpoint == repairedLAN)
        #expect(Self.findTextFields(in: window).contains { $0.text == repairedLAN.address })
    }
}
