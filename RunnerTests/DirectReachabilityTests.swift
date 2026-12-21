import Darwin
import Foundation
import Network
import Testing
@testable import Runner

@MainActor
private final class ProbeLog {
    var calls: [DirectEndpoint] = []
    var cancelled: [DirectEndpoint] = []
    var result = DirectProbeResult.unreachable("No route")
    var gate: AsyncGate?
    var running = 0
    var peak = 0

    func check(_ endpoint: DirectEndpoint) async -> DirectProbeResult {
        calls.append(endpoint)
        running += 1
        peak = max(peak, running)
        defer { running -= 1 }
        let response = result
        if let gate { _ = await gate.wait(timeout: .seconds(2)) }
        if Task.isCancelled { cancelled.append(endpoint) }
        return response
    }
}

@MainActor
struct DirectReachabilityTests {
    private let open = MockData.mac
    private let other = MockData.pc
    private let lan = DirectEndpoint(address: "192.168.1.20")
    private let wifi = NetworkPathSnapshot(available: true, interfaces: [.wifi], interfaceNames: ["en0"], gateways: ["192.168.1.1"])
    private let lost = NetworkPathSnapshot(available: false, interfaces: [])

    private func account(_ log: ProbeLog, paths: PathStreamDriver = PathStreamDriver(), seed: Bool = false) async throws -> MockAccount {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(open.rawValue, forKey: "sessionsComputer.v1")
        let computers = [MockAccount.Computer(id: open, name: "A"), .init(id: other, name: "B"), .init(id: MockData.mini, name: "C")]
        if seed {
            var directory = LocalComputerDirectory()
            for (index, host) in computers.enumerated() {
                directory.computers[host.id.rawValue] = .init(
                    name: host.name, info: .init(),
                    lan: .init(endpoint: .init(address: "192.168.1.\(index + 19)")),
                    routeOverride: .init(disabled: [.relay]), pairedAt: Date()
                )
            }
            try LocalComputerStore.testIsolated(for: defaults).save(directory)
        }
        let account = try MockAccount(computers, defaults: defaults, pathUpdates: { paths.makeStream() },
                                      directRouteProbe: { endpoint, _, _ in await log.check(endpoint) })
        return try await account.start()
    }

    private func wait(_ condition: () async -> Bool, location: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Expected transition did not occur", sourceLocation: location)
    }

    @Test func signaturesRespectDarwinAddressAndCompressedMaskLengths() {
        func signature(_ ip: String, length: UInt8, maskLength: UInt8 = 8, interface: String = "en0") -> String? {
            var storage = sockaddr_storage()
            let ipv6 = ip.contains(":")
            storage.ss_family = sa_family_t(ipv6 ? AF_INET6 : AF_INET)
            storage.ss_len = length
            withUnsafeMutableBytes(of: &storage) { bytes in
                _ = inet_pton(ipv6 ? AF_INET6 : AF_INET, ip, bytes.baseAddress!.advanced(by: ipv6 ? 8 : 4))
            }
            var mask = sockaddr_in()
            mask.sin_len = maskLength
            // Poison all bytes past sa_len so an unbounded read cannot pass by accident.
            mask.sin_addr.s_addr = .max
            return interface.withCString { name in
                withUnsafeMutablePointer(to: &storage) { address in
                    withUnsafeMutablePointer(to: &mask) { subnet in
                        var item = ifaddrs()
                        item.ifa_name = UnsafeMutablePointer(mutating: name)
                        item.ifa_addr = UnsafeMutableRawPointer(address).assumingMemoryBound(to: sockaddr.self)
                        item.ifa_netmask = UnsafeMutableRawPointer(subnet).assumingMemoryBound(to: sockaddr.self)
                        return NetworkPathSnapshot.signature(item, on: ["en0"])
                    }
                }
            }
        }
        #expect(NetworkPathSnapshot.signature(ifaddrs(), on: ["en0"]) == nil)
        let ip = "192.168.1.5"
        #expect(signature(ip, length: 16, maskLength: 5) == "en0:192.168.1.5/255.0.0.0")
        #expect(signature(ip, length: 16, maskLength: 7) == "en0:192.168.1.5/255.255.255.0")
        #expect(signature(ip, length: 16, maskLength: 0) == "en0:192.168.1.5/0.0.0.0")
        #expect(signature(ip, length: 16, maskLength: 16) == "en0:192.168.1.5/255.255.255.255")
        #expect(signature(ip, length: 7) == nil)
        #expect(signature(ip, length: 16, interface: "en1") == nil)
        #expect(signature("2001:db8:3:4:5:6:7:8", length: 28) == "en0:2001:db8:3:4::/64")
        #expect(signature("2001:db8::1", length: 23) == nil)
        #expect(signature("fe80::1", length: 28) == nil)
        #expect(signature("::1", length: 28) == nil)
    }

    @Test func pathSignaturesAndBufferedInterruption() async throws {
        var path = wifi
        path.gateways = ["192.168.1.2"]
        #expect(path != wifi)
        path = wifi
        path.localAddresses = ["en0:192.168.1.5/255.255.255.0"]
        var lease = path
        lease.localAddresses = ["en0:192.168.1.6/255.255.255.0"]
        #expect(lease != path)
        let a = NetworkPathSnapshot.ipv6Prefix(try #require(IPv6Address("2001:db8:3:4:5:6:7:8")))
        #expect(a == "2001:db8:3:4::/64")
        #expect(a == NetworkPathSnapshot.ipv6Prefix(try #require(IPv6Address("2001:db8:3:4:ffff::2"))))
        #expect(NetworkPathSnapshot.ipv6Prefix(.loopback) == nil)
        #expect(NetworkPathSnapshot.ipv6Prefix(try #require(IPv6Address("fe80::1"))) == nil)

        var interruptions = NetworkPathSnapshot.Interruptions()
        let (stream, continuation) = AsyncStream<NetworkPathSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        for var update in [wifi, lost, lost, wifi] {
            update.interruptionEpoch = interruptions.observe(available: update.available)
            continuation.yield(update)
        }
        continuation.finish()
        var iterator = stream.makeAsyncIterator()
        let latest = await iterator.next()
        #expect(latest?.interruptionEpoch == 1)
        #expect(latest != wifi)
    }

    @Test(arguments: [RouteStatusSurface.computers, .selector, .detail(MockData.pc)])
    func mountedSurfaceSurvivesSuspension(_ surface: RouteStatusSurface) async throws {
        let log = ProbeLog(), paths = PathStreamDriver()
        log.result = .reachable(milliseconds: 2)
        let account = try await account(log, paths: paths, seed: true)
        defer { account.finish() }
        let store = account.hosts
        paths.yield(wifi)
        try await wait { log.calls.count == 1 }
        #expect(log.calls.map(\.address) == ["192.168.1.19"])
        #expect(store.isOffline(other))
        store.setRouteSurface(surface, visible: true)
        try await wait { !store.isOffline(other) }
        let expected = surface == .detail(other) ? 2 : 3
        #expect(log.calls.count == expected)
        store.setActive(true)
        store.setSceneActive(false)
        store.setSceneActive(true)
        await store.refreshComputers()
        #expect(log.calls.count == expected)
        paths.yield(lost)
        try await wait { !store.networkAvailable }
        await store.suspend()
        log.calls.removeAll()
        try await account.start()
        paths.yield(wifi)
        try await wait { !store.isOffline(self.other) }
        await store.refreshComputers()
        #expect(log.calls.count == expected)
        #expect(Set(log.calls).count == expected)
        #expect(store.isOffline(MockData.mini) == (surface == .detail(other)))
        #expect(store.computer(other)?.isRunning == false)
        log.calls.removeAll()
        store.handleForegroundReturn()
        store.setActive(true)
        try await wait { log.calls.count == 3 }
        await store.refreshComputers()
        #expect(Set(log.calls).count == 3 && log.calls.count == 3)
    }

    @Test func unavailableBaselineAndSlowConnectedProbeDoNotDelayNewPaths() async throws {
        let log = ProbeLog(), paths = PathStreamDriver(), gate = AsyncGate()
        log.result = .reachable(milliseconds: 1)
        log.gate = gate
        let account = try await account(log, paths: paths, seed: true)
        defer { account.finish() }
        let store = account.hosts, connection = account.connection(open)
        try await wait { log.running == 1 }
        let before = store.networkGeneration
        paths.yield(lost)
        try await wait { !store.networkAvailable }
        #expect(store.networkGeneration > before)
        #expect(await connection.probes == 0)
        log.gate = nil
        await gate.release()
        try await wait { log.cancelled.count == 1 }
        #expect(store.directReachability(for: open, route: .lan) == nil)
        let slow = AsyncGate()
        await connection.holdProbes(until: slow)
        paths.yield(wifi)
        try await wait { await connection.probes == 1 }
        try await wait { !store.isOffline(other) }
        let first = store.networkGeneration
        log.result = .unreachable("New network")
        var changed = wifi
        changed.gateways = ["192.168.1.254"]
        paths.yield(changed)
        try await wait { store.networkGeneration > first && store.isOffline(self.other) }
        try await wait { store.directReachability(for: self.other, route: .lan)?.state == .result(log.result) }
        await slow.release()
        try await wait { await connection.probes == 2 }
        await connection.state(.offline)
        paths.yield(lost)
        try await wait { !store.networkAvailable }
        store.setRouteSurface(.selector, visible: true)
        await store.refreshComputers()
        #expect(await connection.probes == 2)
        let count = log.calls.count
        store.retryUnreachableRoutes()
        _ = await store.testDirectEndpoint(lan, route: .lan, for: other)
        #expect(log.calls.count == count)
    }

    @Test func selectorRetriesOnlyUnreachableOfflineStandbyAndStopsAfterSuccess() async throws {
        let log = ProbeLog()
        let account = try await account(log, seed: true)
        defer { account.finish() }
        let store = account.hosts
        try await wait { log.calls.count == 1 }
        await account.connection(open).event(.route(.lan, store.computer(open)?.lanEndpoint))
        store.setRouteSurface(.selector, visible: true)
        try await wait { log.calls.count == 3 && log.running == 0 }
        let mini = MockData.mini
        let endpoint = try #require(store.computer(mini)?.lanEndpoint)
        store.recordDirectProbe(.identityMismatch, endpoint: endpoint, route: .lan, for: mini, generation: store.networkGeneration)
        #expect(store.isOffline(other))
        store.setSceneActive(false)
        store.retryUnreachableRoutes()
        #expect(store.directReachability(for: other, route: .lan)?.state == .result(log.result))
        store.setSceneActive(true)
        let gate = AsyncGate()
        log.gate = gate
        log.result = .reachable(milliseconds: 3)
        store.retryUnreachableRoutes()
        store.retryUnreachableRoutes()
        try await wait { log.running == 1 }
        #expect(log.calls.count == 4 && log.calls.last == lan)
        #expect(store.directReachability(for: other, route: .lan)?.state == .checking)
        await gate.release()
        try await wait { !store.isOffline(self.other) }
        for result in [DirectProbeResult.localNetworkDenied, .rejected("Busy")] {
            store.recordDirectProbe(result, endpoint: endpoint, route: .lan, for: mini, generation: store.networkGeneration)
            store.retryUnreachableRoutes()
            #expect(store.directReachability(for: mini, route: .lan)?.state == .result(result))
        }
        #expect(store.computerStatus(other) == "Online · LAN")
        store.setRouteSurface(.selector, visible: false)
        store.recordDirectProbe(.unreachable("offline"), endpoint: lan, route: .lan, for: other, generation: store.networkGeneration)
        store.retryUnreachableRoutes()
        await store.refreshComputers()
        #expect(log.calls.count == 4)
        #expect(store.isOffline(other))
    }

    @Test func overlappingTriggersAreBoundedAndManualResultsWin() async throws {
        let log = ProbeLog(), gate = AsyncGate()
        log.gate = gate
        let account = try await account(log, seed: true)
        defer { account.finish() }
        let store = account.hosts
        for id in [open, other, MockData.mini] {
            try store.applyTestRouteUpdate(for: id, tailscale: DirectEndpoint(address: "100.64.0.1"))
        }
        store.setRouteSurface(.selector, visible: true)
        store.setRouteSurface(.computers, visible: true)
        try await wait { log.running == 4 }
        store.handleForegroundReturn()
        #expect(store.directReachability(for: other, route: .lan)?.state == .checking)
        let result = DirectProbeResult.reachable(milliseconds: 4)
        store.recordDirectProbe(result, endpoint: lan, route: .lan, for: other, generation: store.networkGeneration)
        await gate.release()
        try await wait { log.calls.count == 9 && log.running == 0 }
        #expect(log.peak == 4)
        #expect(log.cancelled.count == 4)
        #expect(store.directReachability(for: other, route: .lan)?.state == .result(result))
        #expect(store.computer(other)?.isRunning == false)
        await store.refreshComputers()
        #expect(log.calls.count == 9)
    }

    @Test func signOutCancelsProbesWithoutClearingSavedDirectRoutes() async throws {
        let log = ProbeLog(), gate = AsyncGate()
        log.gate = gate
        log.result = .reachable(milliseconds: 1)
        let account = try await account(log, seed: true)
        defer { account.finish() }
        let store = account.hosts
        store.setRouteSurface(.computers, visible: true)
        try await wait { log.running == 3 }
        await store.signOut()
        await gate.release()
        try await wait { log.cancelled.count == 3 }
        #expect(store.computer(other)?.lanEndpoint == lan)
        #expect(store.directReachability(for: other, route: .lan) == nil)
        #expect(store.isOffline(other))
    }

    @Test func reorderingWhileSignedOutPreservesEnabledRelayAndDisabledDirectRoute() async throws {
        let account = try await account(ProbeLog())
        defer { account.finish() }
        let store = account.hosts
        try store.applyTestRouteUpdate(for: other, lan: lan)
        try store.setRoutePolicy(.init(disabled: [.lan]), for: other)
        #expect(store.effectiveRoutes(for: other) == [.relay])
        await store.signOut()
        #expect(store.effectiveRoutes(for: other).isEmpty)
        #expect(!store.routesTurnedOff(for: other))
        let policy = ComputerRoutePolicy(useDefault: false, order: [.relay, .tailscale, .lan], disabled: [.lan])
        try store.setRoutePolicy(policy, for: other)
        #expect(store.computer(other)?.routeOverride == policy)
        #expect(!store.routesTurnedOff(for: other))
    }

    @Test func staleChecksCannotUndoManualTestDisableOrForget() async throws {
        let log = ProbeLog(), gate = AsyncGate()
        log.gate = gate
        log.result = .reachable(milliseconds: 1)
        let account = try await account(log)
        defer { account.finish() }
        let store = account.hosts
        try store.applyTestRouteUpdate(for: other, lan: lan)
        try await wait { log.running == 1 }
        store.recordDirectProbe(.identityMismatch, endpoint: lan, route: .lan, for: other, generation: store.networkGeneration)
        try store.setRoutePolicy(.init(disabled: [.lan]), for: other)
        #expect(store.directReachability(for: other, route: .lan) == nil)
        try store.setRoutePolicy(.init(), for: other)
        try await wait { log.running == 2 }
        try store.setRoutePolicy(.init(disabled: [.lan]), for: other)
        log.gate = nil
        log.result = .rejected("Busy")
        try store.setRoutePolicy(.init(), for: other)
        try await wait { store.directReachability(for: self.other, route: .lan)?.state == .result(log.result) }
        await gate.release()
        try await wait { log.cancelled.count == 2 }
        #expect(store.directReachability(for: other, route: .lan)?.state == .result(log.result))
        let forget = AsyncGate()
        log.gate = forget
        store.refreshDirectReachability(for: other, staleAfter: 10)
        try await wait { log.running == 1 }
        await store.forgetHost(other)
        await forget.release()
        try await wait { log.cancelled.count == 3 }
        #expect(store.directReachability(for: other, route: .lan) == nil)
    }
}

extension DirectReachabilityTests {
    @Test func liveEndpointCreditDropFailoverAndCleanRetirement() async throws {
        let log = ProbeLog(), gate = AsyncGate()
        log.gate = gate
        let account = try await account(log)
        defer { account.finish() }
        let store = account.hosts, conn = account.connection(open)
        let welcome = Companion.Welcome(version: 1, name: "A", runnerVersion: "1", platform: "macos", features: [])
        try store.applyTestRouteUpdate(for: open, lan: lan)
        try await wait { log.running == 1 }
        await conn.event(.route(.lan, lan))
        #expect(store.directReachability(for: open, route: .lan)?.state == .result(.reachable(milliseconds: 0)))
        await conn.event(.route(nil))
        #expect(store.directReachability(for: open, route: .lan) == nil)
        await conn.state(.localNetworkDenied)
        #expect(store.directReachability(for: open, route: .lan)?.state == .result(.localNetworkDenied))
        log.gate = nil
        await gate.release()
        try await wait { log.cancelled == [self.lan] }
        #expect(store.directReachability(for: open, route: .lan)?.state == .result(.localNetworkDenied))
        await conn.event(.route(.lan, lan))
        await conn.state(.connected)
        await conn.state(.connecting)
        #expect(store.directReachability(for: open, route: .lan) == nil)
        let fallback = AsyncGate()
        log.gate = fallback
        await conn.event(.route(.relay))
        await conn.state(.connected)
        #expect(store.relayFallbackSuffix(for: open) == " · fallback")
        #expect(store.directReachability(for: open, route: .lan)?.state == .checking)
        await fallback.release()
        try await wait { store.relayFallbackSuffix(for: self.open) == " · LAN offline" }
        await conn.event(.routeSwitching)
        await conn.event(.routeSwitched(.lan, lan, welcome))
        await conn.event(.routeSwitching)
        await conn.event(.routeSwitched(.relay, nil, welcome))
        #expect(store.verifiedReachableDirectRoutes(for: open) == [.lan])
        #expect(log.calls.count == 2)
        await conn.event(.routeSwitched(.lan, lan, welcome))
        store.handleForegroundReturn()
        #expect(store.directReachability(for: open, route: .lan) == nil)
        await conn.event(.routeSwitched(.relay, nil, welcome))
        try await wait { log.calls.count == 3 }
        await conn.event(.routeSwitched(.lan, lan, welcome))
        let edited = DirectEndpoint(address: "192.168.1.55")
        try store.applyTestRouteUpdate(for: open, lan: edited)
        await conn.event(.routeSwitched(.lan, lan, welcome))
        #expect(store.directReachability(for: open, route: .lan) == nil)
        await conn.event(.routeSwitched(.lan, edited, welcome))
        store.selectSessionsHost(other)
        #expect(store.verifiedReachableDirectRoutes(for: open) == [.lan])
        #expect(store.computer(open)?.isRunning == false)
    }

    @Test func standbyStatusUsesVerifiedPriorityAcrossSelectorDetailRowsAndTopology() async throws {
        let log = ProbeLog()
        let account = try await account(log)
        defer { account.finish() }
        let store = account.hosts
        await account.connection(open).event(.route(.relay))
        try store.applyTestRouteUpdate(for: other, lan: lan)
        let host = try #require(store.computer(other))
        func header(_ route: RouteKind = .lan) -> HostDetailView.RouteHeaderPresentation {
            HostDetailView.routeHeaderPresentation(store: store, id: other, route: route,
                hostStore: host, linkState: store.hostLinkPathState(for: other))
        }
        func row() -> ComputersView.PairedRowInfo { ComputersView.pairedRowPresentation(for: other, store: store) }
        func layout() -> TopologyLayout { TopologyLayout.compute(input: store.topologyInput(), width: 390) }
        try await wait { store.directReachability(for: self.other, route: .lan)?.state == .result(log.result) }
        #expect(header().tag?.text == "Offline")
        #expect(store.hostLinkPathState(for: other) == .standby(route: .relay, onlineOnRelay: true))
        #expect(row().detail == "Online · Standby" && row().badge?.label == "Relay")
        #expect(layout().phoneBadges == [.relay] && layout().activePhoneRoute == .relay)
        try store.setRoutePolicy(.init(disabled: [.relay]), for: other)
        #expect(store.isOffline(other))
        #expect(store.computerStatus(other) == "Offline · LAN")
        #expect(store.hostDetailStatus(other).onlineDot == false)
        #expect(store.revokedPinEligibility(for: other) == .available)
        #expect(row().dimmed && row().dot == nil && row().badge == nil)
        #expect(store.hostLinkPathState(for: other) == .offline)
        #expect(layout().offlinePeers.contains { $0.id == other })
        #expect(header(.relay).subtitle == "Cloud fallback" && header(.relay).tag?.text == "Off")
        for (result, tag) in [(DirectProbeResult.identityMismatch, "Mismatch"), (.localNetworkDenied, "Permission off"), (.rejected("Busy"), "Rejected")] {
            store.recordDirectProbe(result, endpoint: lan, route: .lan, for: other, generation: store.networkGeneration)
            #expect(header().tag?.text == tag)
            #expect(header().subtitle == lan.formattedAddress)
        }
        store.recordDirectProbe(.reachable(milliseconds: 2), endpoint: lan, route: .lan, for: other, generation: store.networkGeneration)
        for (skip, online) in [(true, true), (false, true), (false, false)] {
            try store.setRoutePolicy(.init(disabled: skip ? [.relay] : []), for: other)
            host.computer.online = online
            let relay = !skip && online
            #expect(!store.isOffline(other))
            #expect(store.computerStatus(other) == (relay ? "Online" : "Online · LAN"))
            #expect(store.hostDetailStatus(other).onlineDot)
            #expect(row().detail == "Standby · Direct ready" && row().badge?.label == "LAN")
            #expect(header().tag?.text == "Standby")
            #expect(layout().mode == .mixed && layout().phoneBadges == [.lan, .relay] && layout().activePhoneRoute == .relay)
            #expect(layout().peerNodes.first { $0.id == other }?.kind == .standby(route: .lan, onlineOnRelay: relay))
            #expect(store.hostLinkPathState(for: other) == .standby(route: .lan, onlineOnRelay: relay))
            if !online { #expect(header(.relay).tag?.text == (skip ? "Off" : "Offline")) }
        }
        host.computer.online = true
        try store.setRoutePolicy(.init(useDefault: false, order: [.relay, .lan, .tailscale]), for: other)
        #expect(store.standbyRoute(for: other) == .relay)
        #expect(header().tag?.text == "Ready")
        #expect(row().detail == "Online · Standby")
        #expect(store.computerStatus(other) == "Online")
    }

    @Test func openOfflineOverridesHubAndSuccessfulProbeWakesConnection() async throws {
        let log = ProbeLog()
        let account = try await account(log)
        defer { account.finish() }
        let store = account.hosts, conn = account.connection(open)
        let host = try #require(store.computer(open))
        try store.applyTestRouteUpdate(for: open, lan: lan)
        try await wait { log.calls.count == 1 }
        for state in [ConnectionState.busy, .tooManyChannels] {
            await conn.state(state)
            #expect(store.hostDetailStatus(open).text == state.message)
        }
        await conn.state(.offline)
        #expect(host.computer.online)
        #expect(store.hostDetailStatus(open).text.hasPrefix("Offline"))
        log.result = .reachable(milliseconds: 5)
        store.refreshDirectReachability(for: open, staleAfter: 10)
        try await wait { await conn.probes == 1 }
        let header = HostDetailView.routeHeaderPresentation(store: store, id: open, route: .lan,
            hostStore: host, linkState: store.hostLinkPathState(for: open))
        #expect(header.tag?.text == "Offline")
        store.recordDirectProbe(log.result, endpoint: lan, route: .lan, for: open, generation: store.networkGeneration)
        try await wait { await conn.probes == 2 }
    }

    @Test func relayOnlyOffKeepsSelectionAndPairingAndDoesNotStartAnotherHost() async throws {
        let log = ProbeLog()
        let account = try await account(log)
        defer { account.finish() }
        let store = account.hosts, conn = account.connection(open)
        let host = try #require(store.computer(open))
        let pairing = try #require(host.pairing)
        let deliverLate = try #require(await conn.deliver)
        await conn.event(.route(.relay))
        await conn.event(.latency(14))
        #expect(store.computerLatency(open)?.milliseconds == 14)
        try store.setRoutePolicy(.init(disabled: [.relay]), for: open)
        #expect(!host.isRunning && host.activeRoute == nil && host.latencyMs == nil)
        #expect(store.openSessionsHost == open && !store.canAct(on: open))
        #expect(store.computer(other)?.isRunning == false)
        #expect(store.standbyRoute(for: other) == .relay)
        #expect(store.dialPlan(for: open.rawValue).targets.isEmpty)
        #expect(store.hostLinkPathState(for: open) == .turnedOff)
        #expect(store.computerPillStatus(open).text == "Turned off")
        #expect(store.computerStatus(open) == "Turned off")
        #expect(store.hostDetailStatus(open).text == "Turned off")
        let row = ComputersView.pairedRowPresentation(for: open, store: store)
        #expect(row.detail == "Turned off" && row.badge == nil && row.dot == nil && !row.dimmed)
        let layout = TopologyLayout.compute(input: store.topologyInput(), width: 390)
        #expect(layout.headerSubtitle.contains("1 turned off"))
        #expect(layout.peerNodes.first { $0.id == open }?.kind == .turnedOff)
        #expect(layout.edges.count == layout.peerNodes.count - 1)
        #expect(!layout.offlinePeers.contains { $0.id == open })
        await host.waitForStop()
        await deliverLate(.route(.relay))
        await deliverLate(.state(.connected))
        await deliverLate(.latency(87))
        #expect(host.activeRoute == nil && host.state == .disconnected && host.latencyMs == nil)
        await store.refreshComputers()
        #expect(!(await conn.hasClient))
        var link = account.pairingLink(for: open)
        link.lan = lan.address
        link.tailscale = "test.tail.ts.net"
        let review = try #require(store.routeUpdate(for: link, target: open))
        try store.applyRouteUpdate(review, from: link)
        #expect(store.effectiveRoutes(for: open).isEmpty && !host.isRunning)
        #expect(log.calls.isEmpty)
        #expect(try store.account.keychain.computer(fingerprint: open.rawValue) == pairing)
        let off = try #require(host.routeOverride)
        #expect(off.turnedOff && off.disabled == [.relay])
        let reordered = off.reordered([.lan, .relay, .tailscale])
        try store.setRoutePolicy(reordered, for: open)
        #expect(store.effectiveRoutes(for: open).isEmpty && !host.isRunning)
        #expect(store.isRouteDisabled(.lan, for: open) && store.isRouteDisabled(.tailscale, for: open))
        try store.setRoutePolicy(reordered.toggling(.relay, configured: store.availableRoutes(for: open)), for: open)
        #expect(host.state == .connecting && store.effectiveRoutes(for: open) == [.relay])
        try await wait { host.state == .connected }
        await deliverLate(.state(.unknownDevice))
        #expect(store.canAct(on: open))
        #expect(store.computer(other)?.isRunning == false)
    }

    @Test func allOffCancelsLateChecksAndSurvivesPathForegroundAndDirectoryChanges() async throws {
        let log = ProbeLog(), paths = PathStreamDriver(), gate = AsyncGate()
        let account = try await account(log, paths: paths)
        defer { account.finish() }
        let store = account.hosts, conn = account.connection(open)
        let host = try #require(store.computer(open))
        paths.yield(wifi)
        log.gate = gate
        log.result = .reachable(milliseconds: 2)
        let order: [RouteKind] = [.tailscale, .lan, .relay]
        try store.applyTestRouteUpdate(for: open, lan: lan, tailscale: DirectEndpoint(address: "test.tail.ts.net", port: 4242))
        try await wait { log.running == 2 }
        try store.setRoutePolicy(.init(useDefault: false, order: order, disabled: order), for: open)
        await gate.release()
        try await wait { log.cancelled.count == 2 }
        await host.waitForStop()
        let previous = await conn.probes
        store.setRouteSurface(.selector, visible: true)
        store.setRouteSurface(.detail(open), visible: true)
        paths.yield(lost)
        try await wait { !store.networkAvailable }
        paths.yield(wifi)
        try await wait { store.networkAvailable }
        store.handleForegroundReturn()
        store.retryUnreachableRoutes()
        await store.suspend()
        store.setActive(true)
        await store.refreshComputers()
        #expect(store.openSessionsHost == open)
        #expect(store.routeOrder(for: open) == order)
        #expect(!host.isRunning && host.pairing != nil && host.lanEndpoint == lan)
        #expect(store.verifiedReachableDirectRoutes(for: open).isEmpty)
        #expect(await conn.probes == previous)
        #expect(log.calls.count == 2)
        #expect(!store.isOffline(other))
        store.selectSessionsHost(other)
        try await wait { store.computer(self.other)?.state == .connected }
        #expect(store.hostLinkPathState(for: open) == .turnedOff)
        try store.setRoutePolicy(.init(useDefault: false, order: order, disabled: [.lan, .relay]), for: open)
        try await wait { store.standbyRoute(for: self.open) == .tailscale }
        #expect(!host.isRunning)
        #expect(store.dialPlan(for: open.rawValue).targets == [.tailscale(.init(address: "test.tail.ts.net", port: 4242))])
        #expect(store.computer(other)?.state == .connected)
        store.selectSessionsHost(open)
        #expect(host.state == .connecting)
        #expect(store.hostDetailStatus(open).text == "Connecting · Tailscale")
        #expect(store.computer(other)?.isRunning == false)
        try await wait { host.state == .connected }
        try store.setRoutePolicy(.init(), for: open)
        #expect(host.routeOverride == nil && store.effectiveRoutes(for: open) == RouteKind.defaultPriority)
    }

    @Test func defaultOrderAndLastReenableNormalizeLegacyPolicyWithoutRewritingOnDecode() async throws {
        let account = try await account(ProbeLog())
        defer { account.finish() }
        let store = account.hosts
        let custom = ComputerRoutePolicy(useDefault: false, order: [.relay, .lan, .tailscale])
        let skipped = ComputerRoutePolicy(useDefault: false, order: RouteKind.defaultPriority, disabled: [.lan])
        let legacy = ComputerRoutePolicy(useDefault: false, order: RouteKind.defaultPriority)
        try store.applyTestRouteUpdate(for: other, lan: lan)
        for policy in [custom, skipped] {
            try store.setRoutePolicy(policy, for: other)
            #expect(store.computer(other)?.routeOverride == policy)
            try store.setRoutePolicy(legacy, for: other)
            #expect(store.computer(other)?.routeOverride == nil)
            #expect(store.localDirectory.computers[other.rawValue]?.routeOverride == nil)
        }
        var directory = store.localDirectory
        directory.computers[open.rawValue]?.routeOverride = legacy
        directory.computers[other.rawValue]?.routeOverride = custom
        directory.computers[MockData.mini.rawValue]?.routeOverride = skipped
        let encoded = try JSONEncoder().encode(directory)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("turnedOff"))
        let decoded = try JSONDecoder().decode(LocalComputerDirectory.self, from: encoded)
        #expect(decoded.computers[open.rawValue]?.routeOverride == nil)
        #expect(decoded.computers[other.rawValue]?.routeOverride == custom)
        #expect(decoded.computers[MockData.mini.rawValue]?.routeOverride == skipped)
        let entry = try #require(decoded.computers[open.rawValue])
        let saved = try JSONEncoder().encode(entry)
        #expect(!String(decoding: saved, as: UTF8.self).contains("route_override"))
    }
}
