import CryptoKit
import Foundation
import Network
import os
import SwiftUI
import Testing
import UIKit
@testable import Runner

struct RevokedPinAndRemoteTopologyTests {
    private static func makeIdentity() -> (hostPriv: Data, hostPub: Data, fingerprint: String) {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let priv = hostKey.rawRepresentation
        let pub = hostKey.publicKey.rawRepresentation
        return (priv, pub, ComputerFingerprint.format(pub))
    }

    @MainActor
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

    @MainActor
    private static func waitUntil(in window: UIWindow, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<60 {
            window.layoutIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        window.layoutIfNeeded()
        return condition()
    }

    // MARK: - 1. Revoked PIN eligibility & in-place re-pairing

    @MainActor @Test func revokedPinEligibilityCoversOnlineOfflineAndUnavailable() async throws {
        let account = try await MockAccount([
            .init(id: MockData.mac, name: "Mac Studio", online: true),
            .init(id: MockData.mini, name: "Mac mini", online: false),
        ]).start()
        defer { account.finish() }
        let store = account.hosts

        #expect(store.revokedPinEligibility(for: MockData.mac) == .available)
        #expect(store.revokedPinEligibility(for: MockData.mini) == .relayOffline)

        // Signed-out direct-only host has no usable relay -> .unavailable.
        let id = Self.makeIdentity()
        let suite = "RevokedEligSignedOut.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let pairing = PairedComputer(privateKey: Data(repeating: 4, count: 32), publicKey: id.hostPub, name: "Direct Mac", pairedAt: Date())
        try keychain.saveComputer(pairing)
        var dir = LocalComputerDirectory()
        dir.upsert(
            fingerprint: id.fingerprint,
            name: "Direct Mac",
            info: .init(platform: "macos"),
            relay: nil,
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.90", port: 41920), autoLearned: false),
            pairedAt: Date(),
            lastSeenAt: nil
        )
        try localStore.save(dir)
        let signedOutHosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://runner.example.test")!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: false) }
        )
        defer {
            signedOutHosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
        }
        #expect(signedOutHosts.revokedPinEligibility(for: HostID(rawValue: id.fingerprint)) == .unavailable)
    }

    @MainActor @Test func revokedPinRepairPreservesPathOverviewEndpointsAndRouteOverride() async throws {
        let hostID = MockData.mac
        let hostPub = try #require(MockData.publicKey(for: hostID))
        let suite = "RevokedPinInPlace.\(UUID().uuidString)"
        let domain = "revpin-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")
        let initialPairing = PairedComputer(
            privateKey: Data(repeating: 0x33, count: 32),
            publicKey: hostPub,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        try keychain.saveComputer(initialPairing)

        let manualLAN = DirectEndpoint(address: "192.168.1.77", port: 41925)
        let manualTS = DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920)
        let customPolicy = ComputerRoutePolicy(useDefault: false, order: [.tailscale, .lan, .relay], disabled: [])
        var dir = LocalComputerDirectory()
        dir.upsert(
            fingerprint: hostID.rawValue,
            name: "Mac Studio",
            info: .init(platform: "macos", runnerVersion: "0.22.0"),
            relay: .init(hostID: "42", origin: origin),
            lan: LearnedEndpoint(endpoint: manualLAN, autoLearned: false),
            tailscale: LearnedEndpoint(endpoint: manualTS, autoLearned: false),
            routeOverride: customPolicy,
            pairedAt: initialPairing.pairedAt,
            lastSeenAt: nil
        )
        try localStore.save(dir)

        MockDirectory.serve([
            AccountComputer(id: hostID.rawValue, relayHostID: "42", name: "Mac Studio", info: .init(platform: "macos", runnerVersion: "0.22.0"), fingerprint: hostID.rawValue, online: true)
        ], at: domain)

        let overview = MockData.overview(for: MockData.mac)
        let sessionKey = try #require(overview.sessions.keys.sorted().first)
        let terminalDestination = AppDestination.terminal(SessionID(host: hostID, local: sessionKey))

        let initialConn = MockConnection(overview: overview)
        let oldProbe = AsyncGate(), started = AsyncGate(), cancelled = AsyncGate()
        let created = OSAllocatedUnfairLock(initialState: 0)
        let lanProbeAttempts = OSAllocatedUnfairLock(initialState: 0)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in
                let idx = created.withLock { value -> Int in value += 1; return value }
                return idx == 1 ? initialConn : MockConnection(overview: overview)
            },
            directRouteProbe: { _, route, paired in
                guard route == .lan else { return .unreachable("Offline") }
                #expect(paired?.privateKey == initialPairing.privateKey)
                let attempt = lanProbeAttempts.withLock { value -> Int in value += 1; return value }
                if attempt == 1 {
                    await started.release()
                    _ = await oldProbe.wait(timeout: .seconds(5))
                    if Task.isCancelled { await cancelled.release() }
                    return .reachable(milliseconds: 1)
                }
                return .identityMismatch
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: hostID.rawValue)
            try? keychain.deleteDeviceCredential()
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.overview == nil
            || hosts.computer(hostID)?.computer.online != true
            || !hosts.hasUsableRelay(for: hostID.rawValue) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sessionID = SessionID(host: hostID, local: sessionKey)
        let terminalBefore = try #require(hosts.terminal(for: sessionID))
        hosts.path = [terminalDestination]

        // Host revokes this iPhone while TerminalView is onscreen.
        await initialConn.state(.unknownDevice)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .unknownDevice || terminalBefore.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.revokedPinEligibility(for: hostID) == .available)

        hosts.presentPinPairing(target: hostID)
        // Wrong PIN first must preserve .unknownDevice on BOTH host and terminal, even after Cancel!
        await hosts.pair(pin: "111111", for: hostID)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.wrongPin) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.wrongPin))
        #expect(hosts.computer(hostID)?.state == .unknownDevice)
        #expect(terminalBefore.state == .unknownDevice)

        // Cancelling the PIN sheet after wrong PIN must keep TerminalView's revoked QR+PIN recovery intact (no useless Try again).
        hosts.dismissPairing()
        #expect(hosts.computer(hostID)?.state == .unknownDevice)
        #expect(terminalBefore.state == .unknownDevice)
        do {
            let demoSession = try #require(hosts.session(sessionID))
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousKey = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            window.rootViewController = UIHostingController(rootView: TerminalPane(session: demoSession).environment(hosts))
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousKey?.makeKey()
            }
            #expect(await Self.waitUntil(in: window) {
                Self.findElement(in: window, identifier: "host.pairAgain") != nil
                    && Self.findElement(in: window, identifier: "host.pairWithPin") != nil
            })
        }

        // Re-opening PIN sheet and entering the right PIN recovers cleanly in place.
        let revokedStore = try #require(hosts.computer(hostID))
        #expect(await started.wait(timeout: .seconds(1)))
        hosts.presentPinPairing(target: hostID)
        await hosts.pair(pin: MockConnection.pairingPin, for: hostID)
        for _ in 0..<200 where hosts.pairingPresentation != nil || hosts.computer(hostID)?.state != .connected || hosts.computer(hostID) === revokedStore {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Explicitly require the dismissed sheet and connected replacement store after bounded wait.
        #expect(hosts.pairingPresentation == nil)
        #expect(hosts.computer(hostID)?.state == .connected)
        #expect(hosts.computer(hostID) !== revokedStore)
        await oldProbe.release()
        #expect(await cancelled.wait(timeout: .seconds(1)))
        for _ in 0..<100 where hosts.directReachability(for: hostID, route: .lan)?.state != .result(.identityMismatch) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.directReachability(for: hostID, route: .lan)?.state == .result(.identityMismatch))

        // Stay in place on TerminalView; cached session and custom routes/endpoints survive untouched.
        #expect(hosts.path == [terminalDestination], "Revoked PIN re-pairing must keep navigation path intact")
        #expect(hosts.openSessionsHost == hostID)
        #expect(hosts.session(sessionID) != nil)
        let entry = try #require(hosts.localDirectory.computers[hostID.rawValue])
        #expect(entry.lan == LearnedEndpoint(endpoint: manualLAN, autoLearned: false))
        #expect(entry.tailscale == LearnedEndpoint(endpoint: manualTS, autoLearned: false))
        #expect(entry.routeOverride == customPolicy)
        #expect(entry.pairedAt == initialPairing.pairedAt)
        #expect(try keychain.computer(fingerprint: hostID.rawValue)?.privateKey == initialPairing.privateKey)
        #expect(try keychain.computer(fingerprint: hostID.rawValue)?.pairedAt == initialPairing.pairedAt)
    }

    // MARK: - 2. TopologyLayout: 5 modes, #113 honesty, overflow, compact/AX fallback, Link Path

    @MainActor @Test func switchingComputersMovesTheActiveLinkAndKeepsPairedRowsInPlace() async throws {
        let account = try await MockAccount([
            .init(id: MockData.mac, name: "Mac Studio"),
            .init(id: MockData.studio, name: "Studio Linux", paired: false),
            .init(id: MockData.mini, name: "MacBook Pro"),
            .init(id: MockData.pc, name: "dev-server"),
        ]).start()
        defer { account.finish() }
        let hosts = account.hosts
        func map() -> TopologyLayout { TopologyLayout.compute(input: hosts.topologyInput(), width: 370) }

        await account.connection(MockData.mac).event(.route(.lan))
        await account.connection(MockData.mac).event(.latency(2))
        let before = map()
        let order = hosts.pairedHosts.map(\.id) + [MockData.studio]
        #expect(before.peerNodes.map(\.id) == order)
        #expect(before.overflowRow == nil)
        #expect(before.edges.first?.pillRoute == .lan)

        hosts.selectSessionsHost(MockData.pc)
        for _ in 0..<200 where hosts.computer(MockData.pc)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        await account.connection(MockData.pc).event(.route(.relay))
        await account.connection(MockData.pc).event(.latency(33))
        let after = map()
        #expect(after.peerNodes.map(\.id) == order)
        #expect(after.peerNodes.map(\.frame) == before.peerNodes.map(\.frame))
        let target = try #require(after.peerNodes.first { $0.id == MockData.pc })
        #expect(after.edges.filter(\.hasArrowhead).map(\.end.y) == [target.frame.midY])
        #expect(after.edges.compactMap(\.pillRoute) == [.relay])
        #expect(after.edges.compactMap(\.pillText) == ["33 ms"])
    }

    @Test func topologyLayoutCoversAllFiveModesOverflowAndCompactThreshold() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let seen2h = ISO8601DateFormatter().string(from: now.addingTimeInterval(-7200))

        func peer(
            id: HostID,
            name: String,
            paired: Bool = true,
            open: Bool = false,
            state: ConnectionState = .disconnected,
            activeRoute: RouteKind? = nil,
            latencyMs: Int? = nil,
            online: Bool = true,
            relay: Bool = true,
            effective: [RouteKind] = [.lan, .relay],
            directConfigured: [RouteKind] = [.lan],
            reachable: Set<RouteKind> = []
        ) -> TopologyPeerInput {
            TopologyPeerInput(
                id: id,
                name: name,
                symbol: "desktopcomputer",
                isPaired: paired,
                isOpenSessionsHost: open,
                state: state,
                activeRoute: activeRoute,
                latencyMs: latencyMs,
                onlineOnRelay: online,
                hasUsableRelay: relay,
                effectiveRoutes: effective,
                configuredDirectRoutes: directConfigured,
                lastSeenAt: online ? nil : seen2h,
                needsYouCount: 0,
                reachableDirectRoutes: reachable
            )
        }

        // 1) Mixed mode: active LAN (solid + RTT), standby TS (dashed, no RTT), standby Relay, unpaired online, offline tray.
        let mixed = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .lan, latencyMs: 2),
                    peer(id: MockData.pc, name: "dev-server", open: false, state: .disconnected, activeRoute: .tailscale, latencyMs: 99, effective: [.tailscale, .relay], directConfigured: [.tailscale], reachable: [.tailscale]),
                    peer(id: MockData.mini, name: "MacBook Pro", open: false, state: .disconnected, effective: [.relay], directConfigured: []),
                    peer(id: MockData.studio, name: "Studio Linux", paired: false, online: true, relay: true, effective: [], directConfigured: []),
                    peer(id: HostID(rawValue: "aaaa bbbb cccc dddd eeee"), name: "Windows PC", online: false, effective: [.lan, .relay]),
                ],
                now: now
            ),
            width: 370
        )
        #expect(mixed.mode == .mixed)
        #expect(abs(mixed.phoneFrame.midY - mixed.wellSize.height / 2) <= 1.0)
        #expect(mixed.phoneBadges == [.lan, .tailscale, .relay])
        #expect(mixed.activePhoneRoute == .lan)
        #expect(mixed.peerNodes.count == 4)
        #expect(mixed.overflowRow == nil)
        #expect(mixed.offlinePeers.count == 1)
        #expect(mixed.offlinePeers.first?.label == "Windows PC · 2h")
        let activeNode = mixed.peerNodes.first { $0.id == MockData.mac }
        let standbyNode = mixed.peerNodes.first { $0.id == MockData.pc }
        let standbyRelayNode = mixed.peerNodes.first { $0.id == MockData.mini }
        let unpairedNode = mixed.peerNodes.first { $0.id == MockData.studio }
        #expect(activeNode?.edgeStyle == .solidActive && activeNode?.tone == .accent && activeNode?.statusText == "Active · LAN" && activeNode?.rttLabel == "2 ms")
        #expect(mixed.edges.first?.pillRoute == .lan && mixed.edges.first?.pillText == "2 ms" && mixed.edges.first?.hasArrowhead == true)
        // #113 honesty: standby peers never expose live RTT even if stale values were supplied.
        #expect(standbyNode?.edgeStyle == .dashedStandby && standbyNode?.tone == .neutral && standbyNode?.statusText == "Standby · Tailscale" && standbyNode?.rttLabel == nil)
        #expect(standbyRelayNode?.edgeStyle == .dashedStandby && standbyRelayNode?.tone == .neutral && standbyRelayNode?.statusText == "Standby · Relay" && standbyRelayNode?.rttLabel == nil)
        #expect(unpairedNode?.edgeStyle == .dottedUnpaired && unpairedNode?.trailingBadge == "Pair")

        // 1b) Tailscale active and Relay active share the exact same .accent tone and distinguish by route icon & label.
        let tsActive = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .tailscale, latencyMs: 14, effective: [.lan, .tailscale, .relay], directConfigured: [.lan, .tailscale], reachable: [.lan, .tailscale]),
                    peer(id: MockData.pc, name: "dev-server", open: false, state: .disconnected, effective: [.tailscale, .relay], directConfigured: [.tailscale], reachable: [.tailscale]),
                ],
                now: now
            ),
            width: 370
        )
        #expect(tsActive.activePhoneRoute == .tailscale)
        #expect(tsActive.phoneBadges == [.lan, .tailscale, .relay])
        #expect(tsActive.peerNodes.first?.tone == .accent && tsActive.peerNodes.first?.statusText == "Active · Tailscale")
        #expect(tsActive.edges.first?.tone == .accent && tsActive.edges.first?.pillRoute == .tailscale && tsActive.edges.first?.pillText == "14 ms")

        // 1c) Active route without measured latency omits RTT pill (never invents latency).
        let noLatency = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .relay, latencyMs: nil, effective: [.relay], directConfigured: []),
                ],
                now: now
            ),
            width: 370
        )
        #expect(noLatency.peerNodes.first?.statusText == "Active · Relay")
        #expect(noLatency.peerNodes.first?.rttLabel == nil)
        #expect(noLatency.edges.first?.pillText == nil && noLatency.edges.first?.pillRoute == nil && noLatency.edges.first?.pillCenter == nil)

        // 1d) Connected open host with unknown (nil) activeRoute stays pending/neutral (not offline) with no live route, solid edge, highlight or RTT.
        let unknownRoutePeer = peer(
            id: MockData.mac, name: "Mac Studio", open: true, state: .connected,
            activeRoute: nil, latencyMs: 12, effective: [.relay], directConfigured: []
        )
        #expect(unknownRoutePeer.liveRoute == nil && unknownRoutePeer.liveLatencyMs == nil)
        let unknownRouteLayout = TopologyLayout.compute(
            input: TopologyInput(isSignedIn: true, peers: [unknownRoutePeer], now: now),
            width: 370
        )
        #expect(unknownRouteLayout.mode != .allOffline)
        #expect(unknownRouteLayout.offlinePeers.isEmpty)
        #expect(unknownRouteLayout.activePhoneRoute == nil)
        #expect(unknownRouteLayout.peerNodes.first?.kind == .connecting(reconnecting: false))
        #expect(unknownRouteLayout.peerNodes.first?.rttLabel == nil)
        #expect(unknownRouteLayout.edges.allSatisfy { $0.style != .solidActive && !$0.hasArrowhead && $0.pillText == nil && $0.pillRoute == nil })
        let unknownLink = HostLinkPathState.resolve(peer: unknownRoutePeer)
        #expect(unknownLink == .connecting(reconnecting: false, route: nil))
        #expect(unknownLink.pillText == "Connecting…")
        #expect(HostDetailView.highlightedPriorityRoute(for: unknownLink) == nil)

        // 2) RelayOnly mode with direct fallback badge, centered iPhone and no intermediary relay box.
        let relayOnly = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                isCellularOnly: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .relay, latencyMs: 38, effective: [.lan, .relay], directConfigured: [.lan]),
                    peer(id: MockData.pc, name: "MacBook Pro", open: false, state: .disconnected, effective: [.tailscale, .relay], directConfigured: [.tailscale]),
                ],
                now: now
            ),
            width: 370
        )
        #expect(relayOnly.mode == .relayOnly)
        #expect(relayOnly.activePhoneRoute == .relay)
        #expect(relayOnly.phoneBadges == [.relay])
        #expect(relayOnly.phoneSubtitle == "Away · Cellular")
        #expect(relayOnly.footerRight == "Auto-upgrades on Wi-Fi")
        #expect(abs(relayOnly.phoneFrame.midY - relayOnly.wellSize.height / 2) <= 1.0)
        #expect(relayOnly.peerNodes.first { $0.id == MockData.mac }?.trailingBadge == "Fallback")
        #expect(relayOnly.peerNodes.first { $0.id == MockData.mac }?.tone == .accent)
        #expect(relayOnly.edges.first?.pillRoute == .relay && relayOnly.edges.first?.pillText == "38 ms")
        #expect(relayOnly.peerNodes.first { $0.id == MockData.pc }?.statusText == "Standby · Relay")

        // 2b) Normal active Relay uses the same theme accent as LAN and Tailscale.
        let normalRelay = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .relay, latencyMs: 31, effective: [.relay], directConfigured: []),
                ],
                now: now
            ),
            width: 370
        )
        #expect(normalRelay.mode == .relayOnly)
        #expect(normalRelay.activePhoneRoute == .relay)
        #expect(normalRelay.peerNodes.first?.tone == .accent)
        #expect(normalRelay.headerTitle == "This iPhone · Connected")
        #expect(normalRelay.headerTone == .accent)

        // 2c) Active host on Relay + standby peer with Relay skipped stays mixed and keeps peer's direct standby!
        let activeRelayWithSkippedRelayPeer = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .relay, latencyMs: 34, effective: [.relay], directConfigured: []),
                    peer(id: MockData.pc, name: "LAN Box", open: false, state: .disconnected, online: true, relay: true, effective: [.lan], directConfigured: [.lan], reachable: [.lan]),
                ],
                now: now
            ),
            width: 370
        )
        #expect(activeRelayWithSkippedRelayPeer.mode == .mixed)
        let lanSkippedRelayPeer = activeRelayWithSkippedRelayPeer.peerNodes.first { $0.id == MockData.pc }
        #expect(lanSkippedRelayPeer?.kind == .standby(route: .lan, onlineOnRelay: false))
        #expect(lanSkippedRelayPeer?.statusText == "Standby · LAN")

        // 2d) Signed-in with off-account direct-only peer honors direct standby without inventing online status.
        let signedInOffAccountDirect = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Off-Account LAN", open: false, state: .disconnected, online: false, relay: false, effective: [.lan], directConfigured: [.lan], reachable: [.lan]),
                ],
                now: now
            ),
            width: 370
        )
        #expect(signedInOffAccountDirect.mode == .mixed)
        #expect(signedInOffAccountDirect.peerNodes.first?.kind == .standby(route: .lan, onlineOnRelay: false))
        #expect(signedInOffAccountDirect.peerNodes.first?.statusText == "Standby · LAN")

        // 2e) Open host with terminal error + online Hub listing NEVER becomes standby.
        let openTerminalError = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Key Changed", open: true, state: .keyMismatch, online: true, relay: true, effective: [.relay], directConfigured: []),
                ],
                now: now
            ),
            width: 370
        )
        #expect(openTerminalError.peerNodes.first?.kind == .error(label: "Key mismatch", isDanger: true))
        #expect(openTerminalError.headerTitle == "This iPhone · Needs attention")
        #expect(openTerminalError.headerTone == .danger)

        // 3) DirectOnly (account-free): omits Relay badge completely and centers iPhone.
        let directOnly = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: false,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .connected, activeRoute: .lan, latencyMs: 2, online: false, relay: false, effective: [.lan], directConfigured: [.lan]),
                    peer(id: MockData.pc, name: "dev-server", open: false, state: .disconnected, online: false, relay: false, effective: [.tailscale], directConfigured: [.tailscale], reachable: [.tailscale]),
                ],
                now: now
            ),
            width: 370
        )
        #expect(directOnly.mode == .directOnly)
        #expect(directOnly.phoneBadges == [.lan, .tailscale])
        #expect(directOnly.activePhoneRoute == .lan)
        #expect(abs(directOnly.phoneFrame.midY - directOnly.wellSize.height / 2) <= 1.0)
        #expect(directOnly.footerLeft == "Account-free" && directOnly.footerRight == "Zero cloud hop")
        #expect(directOnly.peerNodes.count == 2)

        // 4) AllOffline mode.
        let allOffline = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    peer(id: MockData.mac, name: "Mac Studio", open: true, state: .offline, online: false),
                    peer(id: MockData.mini, name: "Mac mini", open: false, state: .disconnected, online: false),
                ],
                now: now
            ),
            width: 370
        )
        #expect(allOffline.mode == .allOffline)
        #expect(allOffline.peerNodes.isEmpty)
        #expect(allOffline.offlinePeers.count == 2)
        #expect(allOffline.phoneSubtitle == "No active links right now")

        var switchedOff = peer(id: MockData.mac, name: "Mac Studio", open: true, effective: [])
        switchedOff.turnedOff = true
        let unpairedOffline = peer(id: MockData.studio, name: "Unpaired Off", paired: false, online: false, relay: true, effective: [], directConfigured: [])
        let mixedOff = TopologyLayout.compute(
            input: TopologyInput(
                isSignedIn: true,
                peers: [
                    switchedOff,
                    peer(id: HostID(rawValue: "aaaa bbbb cccc dddd eeee"), name: "Windows PC", online: false),
                    peer(id: MockData.mini, name: "Mac mini", online: false),
                    peer(id: HostID(rawValue: "bbbb cccc dddd eeee ffff"), name: "Build server", online: false),
                    unpairedOffline,
                ],
                now: now
            ),
            width: 370
        )
        #expect(mixedOff.headerSubtitle == "1 turned off · 3 offline")
        #expect(mixedOff.edges.isEmpty)
        #expect(mixedOff.activePhoneRoute == nil)
        #expect(mixedOff.peerNodes.first?.statusText == "Turned off")
        #expect(mixedOff.peerNodes.first?.statusSymbol == "power")
        // Counts ONLY offline paired computers in exact Paired list order (excludes turned-off and unpaired offline).
        #expect(mixedOff.offlinePeers.map(\.name) == ["Windows PC", "Mac mini", "Build server"])

        // 5) Empty mode.
        let empty = TopologyLayout.compute(input: TopologyInput(isSignedIn: false, peers: [], now: now), width: 370)
        #expect(empty.mode == .empty)
        #expect(empty.emptySlots.map(\.action) == [.scanQR, .signIn])

        let emptySignedIn = TopologyLayout.compute(input: TopologyInput(isSignedIn: true, peers: [], now: now), width: 370)
        #expect(emptySignedIn.mode == .empty)
        #expect(emptySignedIn.emptySlots.map(\.action) == [.scanQR])

        // 6) Overflow cap at 4 rows (3 visible peers + 1 overflow row) and Revoked edge.
        let fourth = HostID(rawValue: "1111 2222 3333 4444 5555")
        var densePeers = [
            peer(id: MockData.mac, name: "Mac Studio", open: true, state: .unknownDevice, online: true),
            peer(id: MockData.pc, name: "Box 2", online: true, effective: [.relay]),
            peer(id: MockData.mini, name: "Box 3", online: true, effective: [.relay]),
            peer(id: fourth, name: "Box 4", online: true, effective: [.relay]),
            peer(id: MockData.studio, name: "Unpaired Box", paired: false, online: true, relay: true, effective: [], directConfigured: []),
        ]
        let dense = TopologyLayout.compute(input: TopologyInput(isSignedIn: true, peers: densePeers, now: now), width: 370)
        #expect(dense.peerNodes.map(\.id) == [MockData.mac, MockData.pc, MockData.mini])
        #expect(dense.peerNodes.first?.edgeStyle == .dottedRevoked)
        #expect(dense.peerNodes.first?.trailingBadge == "Re-pair")
        #expect(dense.overflowRow?.hiddenCount == 2)
        #expect(dense.overflowRow?.hiddenUnpairedCount == 1)
        #expect(dense.overflowRow?.label == "+2 more (1 pair)")

        densePeers[0] = peer(id: MockData.mac, name: "Mac Studio", state: .unknownDevice)
        densePeers[3] = peer(id: fourth, name: "Box 4", open: true, state: .connecting)
        let opening = TopologyLayout.compute(input: TopologyInput(isSignedIn: true, peers: densePeers), width: 370)
        #expect(opening.peerNodes.map(\.id) == [MockData.mac, MockData.pc, fourth])
        #expect(opening.overflowRow == dense.overflowRow)

        densePeers[3] = peer(id: fourth, name: "Box 4", open: true, state: .connected, activeRoute: .lan, latencyMs: 4)
        let opened = TopologyLayout.compute(input: TopologyInput(isSignedIn: true, peers: densePeers), width: 370)
        #expect(opened.peerNodes.map(\.id) == opening.peerNodes.map(\.id))
        #expect(opened.edges.first(where: \.hasArrowhead)?.pillText == "4 ms")
        #expect(opened.overflowRow == dense.overflowRow)

        // 7) Compact / AX threshold.
        #expect(TopologyLayout.shouldUseCompactStrip(availableWidth: 339, isAccessibilityDynamicType: false))
        #expect(!TopologyLayout.shouldUseCompactStrip(availableWidth: 340, isAccessibilityDynamicType: false))
        #expect(TopologyLayout.shouldUseCompactStrip(availableWidth: 390, isAccessibilityDynamicType: true))

        // 8) Single-host Link Path states.
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .connected, activeRoute: .lan, latencyMs: 3)) == .activeDirect(route: .lan, latencyMs: 3))
        let normalRelayLink = HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .connected, activeRoute: .relay, latencyMs: 31, effective: [.relay]))
        #expect(normalRelayLink == .activeRelay(latencyMs: 31, isFallback: false))
        #expect(normalRelayLink.tone == .accent)
        let fallbackRelayLink = HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .connected, activeRoute: .relay, latencyMs: 42, effective: [.lan, .relay]))
        #expect(fallbackRelayLink == .activeRelay(latencyMs: 42, isFallback: true))
        #expect(fallbackRelayLink.tone == .accent)
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: false, state: .disconnected, online: true, effective: [.tailscale, .relay], reachable: [.tailscale])) == .standby(route: .tailscale, onlineOnRelay: true))
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: false, state: .disconnected, online: false, relay: false, effective: [.lan], reachable: [.lan])) == .standby(route: .lan, onlineOnRelay: false))
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .unknownDevice, online: true)) == .revoked)
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .keyMismatch, online: true)) == .error(label: "Key mismatch", isDanger: true))
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .unsupportedVersion, online: true)) == .error(label: "Update Runner", isDanger: false))
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: true, state: .offline, online: true)) == .offline)
        #expect(HostLinkPathState.resolve(peer: peer(id: MockData.mac, name: "A", open: false, state: .disconnected, online: false)) == .offline)

        // 9) Priority highlight follows only actual live route (never .connecting, .standby or .turnedOff).
        #expect(HostDetailView.highlightedPriorityRoute(for: .activeDirect(route: .lan, latencyMs: 2)) == .lan)
        #expect(HostDetailView.highlightedPriorityRoute(for: .activeDirect(route: .tailscale, latencyMs: 14)) == .tailscale)
        #expect(HostDetailView.highlightedPriorityRoute(for: .activeRelay(latencyMs: 38, isFallback: false)) == .relay)
        #expect(HostDetailView.highlightedPriorityRoute(for: .connecting(reconnecting: false, route: .tailscale)) == nil)
        #expect(HostDetailView.highlightedPriorityRoute(for: .standby(route: .lan, onlineOnRelay: true)) == nil)
        #expect(HostDetailView.highlightedPriorityRoute(for: .turnedOff) == nil)
        #expect(HostDetailView.highlightedPriorityRoute(for: .offline) == nil)
    }

    @MainActor @Test func adaptiveOfflineTrayAndLinkPathAdaptCleanlyAcrossWidthsPeersAndDynamicType() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let seen2h = ISO8601DateFormatter().string(from: now.addingTimeInterval(-7200))
        let seen8m = ISO8601DateFormatter().string(from: now.addingTimeInterval(-480))
        let seen1h = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600))

        func activePeer() -> TopologyPeerInput {
            TopologyPeerInput(
                id: MockData.mac, name: "Mac Studio", symbol: "desktopcomputer",
                isPaired: true, isOpenSessionsHost: true, state: .connected,
                activeRoute: .relay, latencyMs: 38, onlineOnRelay: true, hasUsableRelay: true,
                effectiveRoutes: [.relay], configuredDirectRoutes: [], lastSeenAt: nil, needsYouCount: 0
            )
        }
        func offlinePeer(_ id: String, _ name: String, seen: String) -> TopologyPeerInput {
            TopologyPeerInput(
                id: HostID(rawValue: id), name: name, symbol: "desktopcomputer",
                isPaired: true, isOpenSessionsHost: false, state: .disconnected,
                activeRoute: nil, latencyMs: nil, onlineOnRelay: false, hasUsableRelay: true,
                effectiveRoutes: [.relay], configuredDirectRoutes: [], lastSeenAt: seen, needsYouCount: 0
            )
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        var selectedHost: HostID?
        var scrollCalls = 0
        func mount(_ peers: [TopologyPeerInput], cardWidth: CGFloat = 370, dynamicType: DynamicTypeSize = .large) {
            selectedHost = nil
            scrollCalls = 0
            let card = RemoteTopologyCard(
                input: TopologyInput(isSignedIn: true, peers: peers, now: now),
                onSelectHost: { selectedHost = $0 },
                onPairPIN: { _ in },
                onScanQR: {},
                onSignIn: {},
                onScrollToList: { scrollCalls += 1 }
            )
            .frame(width: cardWidth)
            .environment(\.dynamicTypeSize, dynamicType)
            window.rootViewController = UIHostingController(rootView: VStack { card; Spacer() })
        }

        // 1) Zero offline -> no offline tray, no relay box.
        mount([activePeer()])
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "topology.peer.\(MockData.mac.rawValue)") != nil })
        #expect(Self.findElement(in: window, identifier: "topology.relay") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.offlineTray") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.offlineOverflow") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.offlineTotal") == nil)

        // 2) Single offline peer: shows full name without overflow at 370 pt, shrinks to "1 offline" at 240 pt.
        let singleWin = offlinePeer("off-single", "Windows PC", seen: seen2h)
        mount([activePeer(), singleWin], cardWidth: 370)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offline.off-single") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offlineOverflow") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.offlineTotal") == nil)
        let singlePill = try #require(Self.findElement(in: window, identifier: "topology.offline.off-single"))
        let singleLegend = try #require(Self.findElement(in: window, identifier: "topology.offlineLegend"))
        #expect(singlePill.accessibilityFrame.maxX < singleLegend.accessibilityFrame.minX)

        mount([activePeer(), singleWin], cardWidth: 240)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offlineTotal") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offline.off-single") == nil)
        let singleTotal = try #require(Self.findElement(in: window, identifier: "topology.offlineTotal"))
        #expect(singleTotal.accessibilityLabel?.contains("1 offline") == true)

        // 3) Two short peers fit both with zero overflow at 370 pt; tapping a pill opens that host.
        let imac = offlinePeer("off-imac", "iMac", seen: seen8m)
        let air = offlinePeer("off-air", "Air", seen: seen1h)
        mount([activePeer(), imac, air], cardWidth: 370)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offline.off-imac") != nil
                && Self.findElement(in: window, identifier: "topology.offline.off-air") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offlineOverflow") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.offlineTotal") == nil)
        let imacBtn = try #require(Self.findElement(in: window, identifier: "topology.offline.off-imac"))
        let airBtn = try #require(Self.findElement(in: window, identifier: "topology.offline.off-air"))
        let twoLegend = try #require(Self.findElement(in: window, identifier: "topology.offlineLegend"))
        #expect(imacBtn.accessibilityFrame.maxX < airBtn.accessibilityFrame.minX)
        #expect(airBtn.accessibilityFrame.maxX < twoLegend.accessibilityFrame.minX)
        #expect(imacBtn.accessibilityActivate())
        #expect(selectedHost == imac.id)

        // Same two peers across widths: wide fits both (0 overflow) -> medium shrinks to 1 + "+1 more" -> narrow shrinks to "2 offline".
        let mbp = offlinePeer("off-mbp", "MacBook Pro", seen: seen1h)
        mount([activePeer(), imac, mbp], cardWidth: 390)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offline.off-imac") != nil
                && Self.findElement(in: window, identifier: "topology.offline.off-mbp") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offlineOverflow") == nil)

        mount([activePeer(), imac, mbp], cardWidth: 340)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offline.off-imac") != nil
                && Self.findElement(in: window, identifier: "topology.offlineOverflow") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offline.off-mbp") == nil)
        let oneMoreBtn = try #require(Self.findElement(in: window, identifier: "topology.offlineOverflow"))
        let mediumLegend = try #require(Self.findElement(in: window, identifier: "topology.offlineLegend"))
        #expect(oneMoreBtn.accessibilityFrame.maxX < mediumLegend.accessibilityFrame.minX)
        #expect(oneMoreBtn.accessibilityLabel?.contains("+1 more") == true)

        mount([activePeer(), imac, mbp], cardWidth: 240)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offlineTotal") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offline.off-imac") == nil)

        // 4) Three offline peers in Paired order: 370 pt fits 1st name ("Windows PC · 2h") + "+2 more" with non-overlapping legend.
        let win = offlinePeer("off-win", "Windows PC", seen: seen2h)
        let mini = offlinePeer("off-mini", "Mac mini", seen: seen2h)
        let build = offlinePeer("off-build", "Build server", seen: seen2h)
        mount([activePeer(), win, mini, build], cardWidth: 370)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offline.off-win") != nil
                && Self.findElement(in: window, identifier: "topology.offlineOverflow") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offline.off-mini") == nil)
        let overflowBtn = try #require(Self.findElement(in: window, identifier: "topology.offlineOverflow"))
        let threeLegend = try #require(Self.findElement(in: window, identifier: "topology.offlineLegend"))
        #expect(overflowBtn.accessibilityFrame.maxX < threeLegend.accessibilityFrame.minX)
        #expect(overflowBtn.accessibilityLabel?.contains("+2 more") == true)
        #expect(overflowBtn.accessibilityActivate())
        #expect(scrollCalls == 1)

        // 5) Twelve offline peers fit 1 complete name + "+11 more" overflow button.
        let twelve = [offlinePeer("off-1", "Mac mini", seen: seen2h)]
            + (2...12).map { offlinePeer("off-\($0)", "Host \($0)", seen: seen2h) }
        mount([activePeer()] + twelve, cardWidth: 370)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offline.off-1") != nil
                && Self.findElement(in: window, identifier: "topology.offlineOverflow") != nil
        })
        let twelveOverflow = try #require(Self.findElement(in: window, identifier: "topology.offlineOverflow"))
        #expect(twelveOverflow.accessibilityLabel?.contains("+11 more") == true)

        // 6) Long first name shrinks to total button ("3 offline"); tapping scrolls to Paired.
        let longPeer = offlinePeer("off-long", "Production Render Workstation Alpha", seen: seen2h)
        mount([activePeer(), longPeer, mini, build], cardWidth: 370)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offlineTotal") != nil
        })
        #expect(Self.findElement(in: window, identifier: "topology.offline.off-long") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.offlineOverflow") == nil)
        let totalBtn = try #require(Self.findElement(in: window, identifier: "topology.offlineTotal"))
        #expect(totalBtn.accessibilityLabel?.contains("3 offline") == true)
        #expect(totalBtn.accessibilityActivate())
        #expect(scrollCalls == 1)

        // 7) Larger text (AX5) collapses cleanly to total-only button and omits Relay intermediary hop in compact strip.
        mount([activePeer(), win, mini, build], cardWidth: 370, dynamicType: .accessibility5)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.offlineTotal") != nil
                && Self.findElement(in: window, identifier: "topology.compact.active") != nil
        })
        let compactActive = try #require(Self.findElement(in: window, identifier: "topology.compact.active"))
        #expect(compactActive.accessibilityLabel?.contains("Relay →") != true)

        // 8) Detail HostLinkPathCard at 370 pt (402 pt iPhone) fits "Relay · 38 ms" and "Standby · Relay" cleanly with arrow clearance.
        for state in [
            HostLinkPathState.activeRelay(latencyMs: 38, isFallback: false),
            HostLinkPathState.standby(route: .relay, onlineOnRelay: true),
        ] {
            let linkCard = HostLinkPathWell(hostName: "Mac Studio", hostSymbol: "desktopcomputer", state: state)
                .frame(width: 370)
            window.rootViewController = UIHostingController(rootView: VStack { linkCard; Spacer() })
            #expect(await Self.waitUntil(in: window) {
                guard let pill = Self.findElement(in: window, identifier: "host.linkPath.pill") else { return false }
                return !pill.accessibilityFrame.isEmpty
            })
            let pill = try #require(Self.findElement(in: window, identifier: "host.linkPath.pill"))
            let cardOriginX = (window.bounds.width - 370) / 2
            // Left card ends at origin + 92; right card starts at origin + 248 (arrowhead spans 242..248).
            #expect(pill.accessibilityFrame.minX >= cardOriginX + 100)
            #expect(pill.accessibilityFrame.maxX <= cardOriginX + 236)
            #expect(pill.accessibilityFrame.width >= 95)
        }
    }

    @MainActor @Test func linkPathPillRendersVisibleLabelForStandbyOfflineAndActiveInLightAndDark() async throws {
        defer { Palette.apply(.runner) }

        func linear(_ channel: UInt8) -> Double {
            let s = Double(channel) / 255.0
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: (UInt8, UInt8, UInt8)) -> Double {
            0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
        }
        func contrast(_ a: (UInt8, UInt8, UInt8), _ b: (UInt8, UInt8, UInt8)) -> Double {
            let l1 = max(luminance(a), luminance(b))
            let l2 = min(luminance(a), luminance(b))
            return (l1 + 0.05) / (l2 + 0.05)
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 300)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let cases: [(width: CGFloat, state: HostLinkPathState, label: String)] = [
            (370, .standby(route: .lan, onlineOnRelay: false), "standby-horizontal"),
            (370, .offline, "offline-horizontal"),
            (370, .connecting(reconnecting: false, route: nil), "connecting-horizontal"),
            (370, .activeRelay(latencyMs: 18, isFallback: false), "active-relay-horizontal"),
            (300, .standby(route: .lan, onlineOnRelay: false), "standby-compact"),
            (300, .offline, "offline-compact"),
            (300, .turnedOff, "turnedOff-compact"),
        ]

        for theme in [TerminalThemeID.runnerLight, TerminalThemeID.runner] {
            Palette.apply(theme)
            let uiStyle: UIUserInterfaceStyle = theme.isLight ? .light : .dark
            window.overrideUserInterfaceStyle = uiStyle

            for item in cases {
                let controller = UIHostingController(rootView:
                    VStack {
                        HostLinkPathWell(hostName: "Mac Studio", hostSymbol: "desktopcomputer", state: item.state)
                            .frame(width: item.width)
                        Spacer()
                    }
                    .environment(\.colorScheme, theme.isLight ? .light : .dark)
                    .environment(\.dynamicTypeSize, .large)
                )
                controller.overrideUserInterfaceStyle = uiStyle
                window.rootViewController = controller
                controller.view.frame = window.bounds
                #expect(await Self.waitUntil(in: window) {
                    guard let pill = Self.findElement(in: window, identifier: "host.linkPath.pill") else { return false }
                    return pill.accessibilityFrame.width > 20 && pill.accessibilityFrame.height > 10
                })
                let pill = try #require(Self.findElement(in: window, identifier: "host.linkPath.pill"))
                let frame = pill.accessibilityFrame

                let scale: CGFloat = 2
                let format = UIGraphicsImageRendererFormat()
                format.scale = scale
                format.opaque = true
                format.preferredRange = .standard
                let image = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let cgImage = try #require(image.cgImage)
                let w = cgImage.width, h = cgImage.height
                var bytes = [UInt8](repeating: 0, count: w * h * 4)
                let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
                try bytes.withUnsafeMutableBytes { buffer in
                    let ctx = try #require(CGContext(
                        data: buffer.baseAddress,
                        width: w,
                        height: h,
                        bitsPerComponent: 8,
                        bytesPerRow: w * 4,
                        space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                    ))
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                }

                // Sample the pill interior (inset to exclude the 1 pt border stroke) and verify text glyphs render on top of the fill.
                let inset = frame.insetBy(dx: 5, dy: 3)
                let minX = max(0, Int(floor(inset.minX * scale)))
                let maxX = min(w - 1, Int(ceil(inset.maxX * scale)))
                let minY = max(0, Int(floor(inset.minY * scale)))
                let maxY = min(h - 1, Int(ceil(inset.maxY * scale)))
                #expect(maxX > minX && maxY > minY, "\(theme.rawValue) \(item.label) interior rect empty")

                var histogram: [UInt32: Int] = [:]
                var samples: [(UInt8, UInt8, UInt8)] = []
                for y in minY...maxY {
                    for x in minX...maxX {
                        let off = (y * w + x) * 4
                        let rgb = (bytes[off], bytes[off + 1], bytes[off + 2])
                        samples.append(rgb)
                        let key = (UInt32(rgb.0) << 16) | (UInt32(rgb.1) << 8) | UInt32(rgb.2)
                        histogram[key, default: 0] += 1
                    }
                }
                let bgKey = try #require(histogram.max(by: { $0.value < $1.value })?.key)
                let bg = (UInt8((bgKey >> 16) & 0xFF), UInt8((bgKey >> 8) & 0xFF), UInt8(bgKey & 0xFF))
                let maxContrast = samples.map { contrast($0, bg) }.max() ?? 1.0
                let glyphPixels = samples.filter { contrast($0, bg) >= 2.2 }.count
                #expect(
                    maxContrast >= 4.0 && glyphPixels >= 12,
                    "\(theme.rawValue) \(item.label): pill label hidden/low-contrast (maxContrast=\(maxContrast), glyphPixels=\(glyphPixels))"
                )
            }
        }
    }

    @MainActor @Test func hostDetailPriorityHeaderTracksLiveRouteAndHandleGestureBeatsScrollView() async throws {
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac Studio", online: true)]).start()
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(MockData.mac))
        try store.applyTestRouteUpdate(
            for: MockData.mac,
            lan: DirectEndpoint(address: "192.168.1.42"),
            tailscale: DirectEndpoint(address: "mac-studio.tail1a2b.ts.net")
        )
        try store.setRoutePolicy(.init(disabled: [.relay]), for: MockData.mac)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: NavigationStack { HostDetailView(id: MockData.mac) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        // 1) While connecting, no Priority pill is marked Active.
        await account.connection(MockData.mac).state(.connecting)
        #expect(await Self.waitUntil(in: window) {
            let lan = Self.findElement(in: window, identifier: "host.routes.priority.lan")
            let ts = Self.findElement(in: window, identifier: "host.routes.priority.tailscale")
            let relay = Self.findElement(in: window, identifier: "host.routes.priority.relay")
            return lan != nil && lan?.accessibilityValue != "Active"
                && ts?.accessibilityValue != "Active"
                && relay?.accessibilityValue == "Off"
        })

        // 2) Once Tailscale connects in 2nd position, the Priority header highlights Tailscale (not LAN).
        await account.connection(MockData.mac).event(.route(.tailscale))
        await account.connection(MockData.mac).state(.connected)
        await account.connection(MockData.mac).event(.latency(14))
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.routes.priority.tailscale")?.accessibilityValue == "Active"
        })
        #expect(Self.findElement(in: window, identifier: "host.routes.priority.lan")?.accessibilityValue != "Active")
        #expect(Self.findElement(in: window, identifier: "host.routes.priority.relay")?.accessibilityValue == "Off")

        // 3) Reorder handles install a single-touch UIPanGestureRecognizer that beats UIScrollView pan but yields to edge-back.
        func findHandlePans(in view: UIView) -> [UIPanGestureRecognizer] {
            var found: [UIPanGestureRecognizer] = []
            for gr in view.gestureRecognizers ?? [] {
                if let pan = gr as? UIPanGestureRecognizer, pan.name == "route.reorder.pan" {
                    found.append(pan)
                }
            }
            for sub in view.subviews { found.append(contentsOf: findHandlePans(in: sub)) }
            return found
        }
        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
        }
        let pans = findHandlePans(in: window)
        let scrollView = try #require(findScrollView(in: window))
        #expect(pans.count == 3)
        let firstPan = try #require(pans.first)
        let delegate = try #require(firstPan.delegate)
        let edgePan = UIScreenEdgePanGestureRecognizer()
        #expect(delegate.gestureRecognizer?(firstPan, shouldBeRequiredToFailBy: scrollView.panGestureRecognizer) == true)
        #expect(delegate.gestureRecognizer?(firstPan, shouldBeRequiredToFailBy: edgePan) == false)
        #expect(delegate.gestureRecognizer?(firstPan, shouldRequireFailureOf: edgePan) == true)
        #expect(host.lanEndpoint == DirectEndpoint(address: "192.168.1.42"))
        #expect(host.tailscaleEndpoint == DirectEndpoint(address: "mac-studio.tail1a2b.ts.net"))
        #expect(store.isRouteDisabled(.relay, for: MockData.mac))
    }

    // MARK: - 3. Probe mismatch (ChannelReject), honest Relay probe, and Auto-learn toggle

    @Test func directProbeReturnsIdentityMismatchOnChannelRejectWithoutTouchingKeychain() async throws {
        let suite = "DirectProbeMismatch.\(UUID().uuidString)"
        let keychain = KeychainStore(service: suite)
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let pairing = PairedComputer(
            privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            publicKey: hostKey.publicKey.rawRepresentation,
            name: "Mac Studio",
            pairedAt: Date()
        )
        try keychain.saveComputer(pairing)
        defer { try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }

        // Localhost WebSocket server that accepts WS upgrade then immediately responds with ChannelReject.badHandshake.
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "ProbeMismatch.\(UUID().uuidString)")
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            ready.withLock { $0 = cont }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue {
                        ready.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: p)
                    }
                case .failed(let err):
                    ready.withLock { slot in defer { slot = nil }; return slot }?.resume(throwing: err)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard let data, let text = String(data: data, encoding: .utf8) else { return }
                    let keyLine = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    let key = keyLine?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                    let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                    let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                    conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 2, maximumLength: 4096) { _, _, _, _ in
                            let payload = ChannelReject.badHandshake.frame
                            var wsFrame = Data([0x82, UInt8(payload.count)])
                            wsFrame.append(payload)
                            conn.send(content: wsFrame, completion: .contentProcessed { _ in })
                        }
                    })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let result = await DirectRoute.probeReachability(
            endpoint: DirectEndpoint(address: "127.0.0.1", port: port),
            route: .lan,
            pairing: pairing,
            timeout: 3
        )
        #expect(result == .identityMismatch)
        #expect(try keychain.computer(fingerprint: pairing.fingerprint) == pairing, "Probe mismatch must never modify Keychain")

        // Distinguish explicit .busy and .unknownDevice from .badHandshake — never claim fingerprint mismatch, leave Keychain untouched.
        for (reject, expected) in [
            (ChannelReject.busy, DirectProbeResult.rejected(ConnectionState.busy.message)),
            (ChannelReject.unknownDevice, DirectProbeResult.rejected(ConnectionState.unknownDevice.message)),
        ] {
            let listener2 = try NWListener(using: .tcp, on: .any)
            let queue2 = DispatchQueue(label: "ProbeReject.\(reject.rawValue).\(UUID().uuidString)")
            let ready2 = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
            let port2: UInt16 = try await withCheckedThrowingContinuation { cont in
                ready2.withLock { $0 = cont }
                listener2.stateUpdateHandler = { state in
                    if case .ready = state, let p = listener2.port?.rawValue {
                        ready2.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: p)
                    } else if case .failed(let err) = state {
                        ready2.withLock { slot in defer { slot = nil }; return slot }?.resume(throwing: err)
                    }
                }
                listener2.newConnectionHandler = { conn in
                    conn.start(queue: queue2)
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                        guard let data, let text = String(data: data, encoding: .utf8) else { return }
                        let keyLine = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                        let key = keyLine?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                        let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                        conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in
                            conn.receive(minimumIncompleteLength: 2, maximumLength: 4096) { _, _, _, _ in
                                let payload = reject.frame
                                var wsFrame = Data([0x82, UInt8(payload.count)])
                                wsFrame.append(payload)
                                conn.send(content: wsFrame, completion: .contentProcessed { _ in })
                            }
                        })
                    }
                }
                listener2.start(queue: queue2)
            }
            defer { listener2.cancel() }
            let probeResult = await DirectRoute.probeReachability(
                endpoint: DirectEndpoint(address: "127.0.0.1", port: port2),
                route: .lan,
                pairing: pairing,
                timeout: 3
            )
            #expect(probeResult == expected)
            #expect(probeResult != .identityMismatch)
            #expect(try keychain.computer(fingerprint: pairing.fingerprint) == pairing)
        }
    }

    @MainActor @Test func relayTestsProbeTheActiveRouteOrUseThePairedStandbyIdentity() async throws {
        let id = Self.makeIdentity()
        let hostID = HostID(rawValue: id.fingerprint)
        let suite = "RelayProbe.\(UUID().uuidString)"
        let domain = "rprobe-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")
        try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 2, count: 32), publicKey: id.hostPub, name: "Mac", pairedAt: Date()))

        let standbyID = MockData.pc
        try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 3, count: 32), publicKey: MockData.pcKey, name: "Standby", pairedAt: Date()))

        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "10", name: "Mac", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true),
            AccountComputer(id: standbyID.rawValue, relayHostID: "11", name: "Standby", info: .init(platform: "linux"), fingerprint: standbyID.rawValue, online: true),
        ], at: domain)

        let relayProbeCalls = OSAllocatedUnfairLock(initialState: 0)
        let connActive = MockConnection()
        let connStandby = MockConnection(connects: false)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { info, _ in info.id == id.fingerprint ? connActive : connStandby },
            directRouteProbe: stubDirectProbe,
            relayProbe: { _, _, _, _ in
                relayProbeCalls.withLock { $0 += 1 }
                return .reachable(milliseconds: 27)
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteComputer(fingerprint: standbyID.rawValue)
            try? keychain.deleteDeviceCredential()
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        await connActive.event(.route(.relay))
        await connActive.event(.latency(999))
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .relay || hosts.computer(hostID)?.latencyMs != 999 {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Open host connected on Relay uses bounded non-mutating active-route probe and returns ITS measured RTT (ignoring stale 999 ms).
        await connActive.setActiveRouteProbeHandler { route, _ in
            #expect(route == .relay)
            return .reachable(milliseconds: 41)
        }
        let liveResult = await hosts.testRelayRoute(for: hostID)
        #expect(liveResult == .reachable(milliseconds: 41))
        #expect(await connActive.activeRouteProbeCalls == 1)
        #expect(relayProbeCalls.withLock { $0 } == 0)

        // When active-route probe fails/times out, return failure even while connected with stale latency — never infer success or disconnect!
        await connActive.setActiveRouteProbeHandler { _, _ in
            .unreachable("Timed out reaching Runner relay after 6 s.")
        }
        let failedLive = await hosts.testRelayRoute(for: hostID)
        #expect(failedLive == .unreachable("Timed out reaching Runner relay after 6 s."))
        #expect(hosts.computer(hostID)?.state == .connected)
        #expect(hosts.computer(hostID)?.latencyMs == 999)
        #expect(relayProbeCalls.withLock { $0 } == 0)

        // Standby host invokes standalone ephemeral relayProbe without disrupting open host.
        let standbyResult = await hosts.testRelayRoute(for: standbyID)
        #expect(standbyResult == .reachable(milliseconds: 27))
        #expect(relayProbeCalls.withLock { $0 } == 1)
        #expect(hosts.computer(hostID)?.state == .connected)

    }

    @MainActor @Test func routeSwitchPreservesSavedTailscaleEndpointOverWelcomeHint() async throws {
        let id = Self.makeIdentity()
        let hostID = HostID(rawValue: id.fingerprint)
        let suite = "TailscaleSole.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 0x44, count: 32), publicKey: id.hostPub, name: "TS Box", pairedAt: Date()))

        let manualTS = DirectEndpoint(address: "100.64.0.10", port: 41920)
        let welcomeHintTS = DirectEndpoint(address: "ts-other.tail1a2b.ts.net", port: 41920)
        var dir = LocalComputerDirectory()
        dir.upsert(
            fingerprint: id.fingerprint,
            name: "TS Box",
            info: .init(platform: "linux"),
            relay: nil,
            lan: nil,
            tailscale: LearnedEndpoint(endpoint: manualTS, autoLearned: false),
            routeOverride: nil,
            pairedAt: Date(),
            lastSeenAt: nil
        )
        try localStore.save(dir)

        let conn = MockConnection()
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://tssole.test")!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in conn },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Host connects on manual TS endpoint A while Welcome advertises a different TS interface B.
        let welcomeWithDifferentTS = Companion.Welcome(
            version: 1,
            name: "TS Box",
            runnerVersion: "0.22.0",
            platform: "linux",
            features: [],
            lan: nil,
            tailscale: welcomeHintTS
        )
        await conn.event(.routeSwitched(.tailscale, nil, welcomeWithDifferentTS))
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .tailscale {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(hosts.localDirectory.computers[id.fingerprint]?.tailscale?.endpoint == manualTS)
        #expect(hosts.computer(hostID)?.tailscaleEndpoint == manualTS)
        #expect(hosts.computer(hostID)?.activeRoute == .tailscale)
    }

    @Test func hostClientProbeActiveRouteReturnsMeasuredPongAndDoesNotRetireOnTimeout() async throws {
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let phonePriv = Curve25519.KeyAgreement.PrivateKey()
        let pairing = PairedComputer(
            privateKey: phonePriv.rawRepresentation,
            publicKey: hostPriv.publicKey.rawRepresentation,
            name: "Relay Box",
            pairedAt: Date()
        )
        let route = ActiveRelayProbeScriptedRoute(hostPrivateKey: hostPriv.rawRepresentation)
        let client = HostClient(
            route: route,
            routeKind: .relay,
            livenessTimeout: 30,
            pingInterval: 30,
            probeTimeout: 1
        )
        let connected = OSAllocatedUnfairLock(initialState: false)
        let disconnectedAfterReady = OSAllocatedUnfairLock(initialState: false)
        let runTask = Task {
            await client.run(secret: nil, pairing: pairing, name: "Relay Box", fingerprint: pairing.fingerprint) { event in
                if case .state(let state) = event {
                    if state == .connected {
                        connected.withLock { $0 = true }
                    } else if connected.withLock({ $0 }) {
                        disconnectedAfterReady.withLock { $0 = true }
                    }
                }
            }
        }
        defer {
            Task { await client.stop() }
            runTask.cancel()
        }

        for _ in 0..<200 where !connected.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let isConnected = connected.withLock { $0 }
        #expect(isConnected)

        // 1) Answering pong returns measured .reachable without closing the channel.
        let ok = await client.probeActiveRoute(.relay, timeout: 1.0)
        if case .reachable = ok {} else { Issue.record("Expected reachable active probe, got \(String(describing: ok))") }
        #expect(await route.closeCount == 0)
        let dropped1 = disconnectedAfterReady.withLock { $0 }
        #expect(!dropped1)

        // 2) Dropping pong times out cleanly WITHOUT retiring/closing the active channel.
        await route.setAnswerPings(false)
        let timedOut = await client.probeActiveRoute(.relay, timeout: 0.15)
        #expect(timedOut?.isTimedOut == true)
        #expect(await route.closeCount == 0)
        let dropped2 = disconnectedAfterReady.withLock { $0 }
        #expect(!dropped2)

        // 3) Re-enabling pong proves the exact same channel is still healthy and uninterrupted.
        await route.setAnswerPings(true)
        let recovered = await client.probeActiveRoute(.relay, timeout: 1.0)
        if case .reachable = recovered {} else { Issue.record("Expected channel to remain alive after probe timeout, got \(String(describing: recovered))") }
        #expect(await route.closeCount == 0)

        await client.stop()
        _ = await runTask.result
    }

    // MARK: - 4. UI verification: ComputersView topology & HostDetailView C1 drawers / revoked promotion

    @MainActor @Test func computersViewRendersTopologyWithoutDefaultRouteOrderBar() async throws {
        let account = try await MockAccount.sample()
        defer { account.finish() }
        await account.connection(MockData.mac).event(.route(.relay))
        let store = account.hosts

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: NavigationStack { ScrollView { ComputersView() } }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "computers.topology.header") != nil
                && Self.findElement(in: window, identifier: "topology.peer.\(MockData.mac.rawValue)") != nil
        })
        #expect(Self.findElement(in: window, identifier: "computers.defaultRoute.lan") == nil)
        #expect(Self.findElement(in: window, identifier: "computers.defaultRoute.relay") == nil)
        #expect(Self.findElement(in: window, identifier: "host.\(MockData.mac.rawValue)") != nil)
        #expect(Self.findElement(in: window, identifier: "pair.\(MockData.studio.rawValue)") != nil)
    }

    @MainActor @Test func hostDetailOpensRelayAndPromotesRevokedCardWithPin() async throws {
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac Studio", online: true)]).start()
        defer { account.finish() }
        let store = account.hosts

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1000)
        window.rootViewController = UIHostingController(rootView: NavigationStack { HostDetailView(id: MockData.mac) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.linkPath") != nil })
        let relayRow = try #require(Self.findElement(in: window, identifier: "host.routes.row.relay"))
        #expect(relayRow.accessibilityActivate())
        #expect(store.path.last == .route(MockData.mac, .relay))
        #expect(store.effectiveRoutes(for: MockData.mac) == [.relay])
        store.path = []

        // Revoked host: RevokedDeviceCard with QR + Pair with PIN promoted above ROUTES.
        await account.connection(MockData.mac).state(.unknownDevice)
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.pairAgain") != nil
                && Self.findElement(in: window, identifier: "host.pairWithPin") != nil
        })
        let pinButton = try #require(Self.findElement(in: window, identifier: "host.pairWithPin"))
        #expect(pinButton.accessibilityActivate())
        #expect(store.pairingPresentation?.start == .pin(MockData.mac))
    }

    @MainActor @Test func computersViewAXCompactStripDoesNotDuplicateFourPeerRows() async throws {
        let account = try await MockAccount.sample()
        defer { account.finish() }
        await account.connection(MockData.mac).event(.route(.relay))
        let store = account.hosts

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { ScrollView { ComputersView() } }
                .environment(store)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "topology.compact.active") != nil
        })
        // Must not duplicate individual graph peer cards above the Paired/Not paired lists.
        #expect(Self.findElement(in: window, identifier: "topology.peer.\(MockData.mac.rawValue)") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.peer.\(MockData.pc.rawValue)") == nil)
        #expect(Self.findElement(in: window, identifier: "topology.peer.\(MockData.studio.rawValue)") == nil)
        #expect(Self.findElement(in: window, identifier: "host.\(MockData.mac.rawValue)") != nil)
    }

    @MainActor @Test func routePageRejectsFailedAndStaleDraftsAndCancelsRelayTestsOnExit() async throws {
        let hostID = MockData.mac
        let hostPub = try #require(MockData.publicKey(for: hostID))
        let suite = "HostDetailEdgeCases.\(UUID().uuidString)"
        let domain = "hd-edge-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-tok")
        try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 7, count: 32), publicKey: hostPub, name: "Mac Studio", pairedAt: Date()))

        let savedLAN = DirectEndpoint(address: "192.168.1.42", port: 41920)
        var dir = LocalComputerDirectory()
        dir.upsert(
            fingerprint: hostID.rawValue,
            name: "Mac Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "42", origin: origin),
            lan: LearnedEndpoint(endpoint: savedLAN, autoLearned: false),
            tailscale: nil,
            routeOverride: nil,
            pairedAt: Date(),
            lastSeenAt: nil
        )
        try localStore.save(dir)
        MockDirectory.serve([
            AccountComputer(id: hostID.rawValue, relayHostID: "42", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: hostID.rawValue, online: true)
        ], at: domain)

        let conn = MockConnection(overview: MockData.overview(for: MockData.mac))
        let probeGate = OSAllocatedUnfairLock<CheckedContinuation<DirectProbeResult, Never>?>(initialState: nil)
        let holdProbe = OSAllocatedUnfairLock<String?>(initialState: nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let store = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in conn },
            directRouteProbe: { endpoint, _, pairing in
                #expect(pairing?.fingerprint == hostID.rawValue)
                if holdProbe.withLock({ address in
                    guard address == endpoint.address else { return false }
                    address = nil
                    return true
                }) {
                    return await withCheckedContinuation { cont in
                        probeGate.withLock { $0 = cont }
                    }
                }
                if endpoint.address == "192.168.1.99" {
                    return .identityMismatch
                }
                if endpoint.address == "192.168.1.98" {
                    return .rejected(ConnectionState.busy.message)
                }
                if endpoint.address == "192.168.1.97" {
                    return .unreachable("Timed out after 5 s.")
                }
                return .reachable(milliseconds: 2)
            }
        )
        defer {
            probeGate.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: .unreachable("cancelled"))
            store.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: hostID.rawValue)
            try? keychain.deleteDeviceCredential()
        }

        store.setActive(true)
        for _ in 0..<200 where store.computer(hostID)?.state != .connected || !store.hasUsableRelay(for: hostID.rawValue) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await conn.event(.route(.relay))
        for _ in 0..<200 where store.computer(hostID)?.activeRoute != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1100)
        window.rootViewController = UIHostingController(rootView: NavigationStack { HostDetailView(id: hostID) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        // 1) Active on Relay with LAN ahead must NOT fabricate "Timed out" or "unreachable" without a probe.
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.row.lan") != nil })
        let lanRow = try #require(Self.findElement(in: window, identifier: "host.routes.row.lan"))
        let lanRowLabel = lanRow.accessibilityLabel ?? ""
        #expect(!lanRowLabel.localizedCaseInsensitiveContains("Timed out"))
        #expect(!lanRowLabel.localizedCaseInsensitiveContains("unreachable"))

        func show(_ route: RouteKind) {
            window.rootViewController = UIHostingController(rootView: NavigationStack { RouteDetailView(id: hostID, route: route) }.environment(store))
        }
        show(.lan)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.test") != nil })
        #expect(Self.findElement(in: window, identifier: "host.routes.lan.useFirst") == nil)
        // Put Relay first so LAN and Tailscale are lower in priority order, confirming Use first is absent on all route pages.
        try store.setRoutePolicy(.init(useDefault: false, order: [.relay, .lan, .tailscale]), for: hostID)
        show(.lan)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.test") != nil })
        #expect(Self.findElement(in: window, identifier: "host.routes.lan.useFirst") == nil)
        show(.tailscale)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.tailscale.testAndSave") != nil })
        #expect(Self.findElement(in: window, identifier: "host.routes.tailscale.useFirst") == nil)
        try store.setRoutePolicy(.init(), for: hostID)
        show(.relay)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.relay.test") != nil })
        #expect(Self.findElement(in: window, identifier: "host.routes.relay.useFirst") == nil)
        show(.lan)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.test") != nil })
        func findTextFields(in view: UIView) -> [UITextField] {
            var found: [UITextField] = []
            if let tf = view as? UITextField { found.append(tf) }
            for sub in view.subviews { found.append(contentsOf: findTextFields(in: sub)) }
            return found
        }
        let lanField = try #require(findTextFields(in: window).first { $0.text == savedLAN.address })
        for draft in ["192.168.1.99", "192.168.1.98", "192.168.1.97"] {
            lanField.text = draft
            lanField.sendActions(for: .editingChanged)
            try await Task.sleep(for: .milliseconds(40))
            let test = try #require(Self.findElement(in: window, identifier: "host.routes.lan.testAndSave"))
            #expect(test.accessibilityActivate())
            #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.probeResult") != nil })
            #expect(Self.findElement(in: window, identifier: "host.routes.lan.saveAnyway") == nil)
            #expect(store.computer(hostID)?.lanEndpoint == savedLAN)
            #expect(store.directReachability(for: hostID, route: .lan)?.state == .result(.reachable(milliseconds: 2)))
        }
        let cancel = try #require(Self.findElement(in: window, identifier: "host.routes.lan.edit"))
        #expect(cancel.accessibilityActivate())
        #expect(await Self.waitUntil(in: window) { lanField.text == savedLAN.address })

        for hold in [false, true] {
            if hold { holdProbe.withLock { $0 = savedLAN.address } }
            let test = try #require(Self.findElement(in: window, identifier: "host.routes.lan.test"))
            #expect(test.accessibilityActivate())
            try #require(await Self.waitUntil(in: window) {
                hold ? probeGate.withLock { $0 != nil } : Self.findElement(in: window, identifier: "host.routes.lan.probeResult") != nil
            })
            if hold {
                let edit = try #require(Self.findElement(in: window, identifier: "host.routes.lan.edit"))
                #expect(edit.accessibilityActivate())
            } else {
                #expect(lanField.becomeFirstResponder())
            }
            try #require(await Self.waitUntil(in: window) {
                Self.findElement(in: window, identifier: "host.routes.lan.testAndSave") != nil
            })
            probeGate.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: .reachable(milliseconds: 99))
            try await Task.sleep(for: .milliseconds(40))
            #expect(Self.findElement(in: window, identifier: "host.routes.lan.probeResult") == nil)
            #expect(store.directReachability(for: hostID, route: .lan)?.state == .result(.reachable(milliseconds: 2)))
            if !hold {
                lanField.insertText("1")
                try #require(await Self.waitUntil(in: window) { lanField.text != savedLAN.address })
            }
            let cancelEdit = try #require(Self.findElement(in: window, identifier: "host.routes.lan.edit"))
            #expect(cancelEdit.accessibilityActivate())
            try #require(await Self.waitUntil(in: window) {
                lanField.text == savedLAN.address && !lanField.isFirstResponder
                    && Self.findElement(in: window, identifier: "host.routes.lan.test") != nil
            })
        }

        holdProbe.withLock { $0 = savedLAN.address }
        let testBtn = try #require(Self.findElement(in: window, identifier: "host.routes.lan.test"))
        #expect(testBtn.accessibilityActivate())
        for _ in 0..<100 where probeGate.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let refreshedLAN = DirectEndpoint(address: "192.168.1.88", port: 41921)
        #expect(await store.verifyAndSaveManualDirectEndpoint(for: hostID, route: .lan, address: refreshedLAN.address, port: String(refreshedLAN.port)) == .saved(endpoint: refreshedLAN, milliseconds: 2))
        // The old test finishes after a different address has been saved.
        probeGate.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: .reachable(milliseconds: 2))
        try await Task.sleep(for: .milliseconds(60))
        #expect(store.computer(hostID)?.lanEndpoint == refreshedLAN)
        let addressField = try #require(Self.findElement(in: window, identifier: "host.routes.lan.address"))
        #expect((addressField.accessibilityValue ?? "").contains("192.168.1.88"))

        let editedField = try #require(findTextFields(in: window).first { $0.text == refreshedLAN.address })
        func testDraft(_ address: String) async throws {
            editedField.text = address
            editedField.sendActions(for: .editingChanged)
            try await Task.sleep(for: .milliseconds(40))
            let test = try #require(Self.findElement(in: window, identifier: "host.routes.lan.testAndSave"))
            #expect(test.accessibilityActivate())
        }

        // Resume the draft in the same turn that advances the generation, before SwiftUI redraws.
        let draft = "192.168.1.87"
        holdProbe.withLock { $0 = draft }
        try await testDraft(draft)
        try #require(await Self.waitUntil(in: window) { probeGate.withLock { $0 != nil } })
        store.handleForegroundReturn()
        probeGate.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: .reachable(milliseconds: 99))
        #expect(await Self.waitUntil(in: window) {
            store.directReachability(for: hostID, route: .lan)?.state == .result(.reachable(milliseconds: 2))
        })
        #expect(store.computer(hostID)?.lanEndpoint == refreshedLAN)
        #expect(Self.findElement(in: window, identifier: "host.routes.lan.probeResult") == nil)

        try await testDraft("192.168.1.86")
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.probeResult") != nil })
        #expect(store.computer(hostID)?.lanEndpoint?.address == "192.168.1.86")
        #expect(store.directReachability(for: hostID, route: .lan)?.endpoint.address == "192.168.1.86")
        store.handleForegroundReturn()
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.lan.probeResult") == nil })

        let relayGate = OSAllocatedUnfairLock<CheckedContinuation<DirectProbeResult?, Never>?>(initialState: nil)
        await conn.setActiveRouteProbeHandler { _, _ in
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    relayGate.withLock { $0 = cont }
                }
            } onCancel: {
                relayGate.withLock { slot in defer { slot = nil }; return slot }?.resume(returning: .unreachable("cancelled"))
            }
        }
        show(.relay)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.relay.test") != nil })
        let relayTestBtn = try #require(Self.findElement(in: window, identifier: "host.routes.relay.test"))
        #expect(relayTestBtn.accessibilityActivate())
        for _ in 0..<100 where relayGate.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        show(.lan)
        #expect(await Self.waitUntil(in: window) { relayGate.withLock { $0 == nil } })
        await conn.setActiveRouteProbeHandler { _, _ in .reachable(milliseconds: 22) }
        show(.relay)
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.relay.test") != nil })
        let relayTestAgain = try #require(Self.findElement(in: window, identifier: "host.routes.relay.test"))
        #expect(relayTestAgain.accessibilityActivate())
        #expect(await Self.waitUntil(in: window) { Self.findElement(in: window, identifier: "host.routes.relay.probeResult") != nil })

        store.path = [.host(hostID), .route(hostID, .relay)]
        await store.signOut()
        #expect(store.path == [.host(hostID)])
        window.rootViewController = UIHostingController(rootView: NavigationStack { HostDetailView(id: hostID) }.environment(store))
        #expect(await Self.waitUntil(in: window) {
            Self.findElement(in: window, identifier: "host.routes.signIn") != nil
                && Self.findElement(in: window, identifier: "host.routes.relay.account") == nil
        })

        // 4) Open host with terminal error (.keyMismatch) shows actual error in host.connection (never Standby).
        await conn.state(.keyMismatch)
        #expect(await Self.waitUntil(in: window) {
            let connEl = Self.findElement(in: window, identifier: "host.connection")
            return connEl?.accessibilityLabel?.localizedCaseInsensitiveContains("identity") == true
        })
    }

    @Test func compactOfflineAgesFormatAcrossThresholdsAndLocales() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func ts(_ secondsAgo: TimeInterval) -> String {
            ISO8601DateFormatter().string(from: now.addingTimeInterval(-secondsAgo))
        }

        AppLocale.$override.withValue(Locale(identifier: "en")) {
            #expect(TopologyLayout.shortOfflineAge(seen: ts(30), now: now) == "now")
            #expect(TopologyLayout.shortOfflineAge(seen: ts(5 * 60), now: now) == "5m")
            #expect(TopologyLayout.shortOfflineAge(seen: ts(2 * 3600), now: now) == "2h")
            #expect(TopologyLayout.shortOfflineAge(seen: ts(3 * 86_400), now: now) == "3d")
            #expect(TopologyLayout.shortOfflineAge(seen: "2027-01-15T07:59:30.456Z", now: ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!) == "now")
            #expect(TopologyLayout.shortOfflineAge(seen: nil, now: now) == nil)
            #expect(TopologyLayout.shortOfflineAge(seen: "not-a-date", now: now) == nil)

            let peer = TopologyPeerInput(
                id: MockData.mini, name: "Mac mini", symbol: "macmini",
                isPaired: true, isOpenSessionsHost: false, state: .disconnected,
                activeRoute: nil, latencyMs: nil, onlineOnRelay: false, hasUsableRelay: true,
                effectiveRoutes: [.relay], configuredDirectRoutes: [], lastSeenAt: ts(5 * 60), needsYouCount: 0
            )
            let layout = TopologyLayout.compute(input: TopologyInput(isSignedIn: true, peers: [peer], now: now), width: 370)
            #expect(layout.offlinePeers.first?.shortAge == "5m")
            #expect(layout.offlinePeers.first?.label == "Mac mini · 5m")
        }

        AppLocale.$override.withValue(Locale(identifier: "zh-Hans")) {
            #expect(TopologyLayout.shortOfflineAge(seen: ts(30), now: now) == "刚刚")
            #expect(TopologyLayout.shortOfflineAge(seen: ts(5 * 60), now: now) == "5分钟")
            #expect(TopologyLayout.shortOfflineAge(seen: ts(2 * 3600), now: now) == "2小时")
            #expect(TopologyLayout.shortOfflineAge(seen: ts(3 * 86_400), now: now) == "3天")
            #expect(TopologyLayout.shortOfflineAge(seen: "2027-01-15T07:59:30.456Z", now: ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!) == "刚刚")
            #expect(TopologyLayout.shortOfflineAge(seen: nil, now: now) == nil)
            #expect(TopologyLayout.shortOfflineAge(seen: "not-a-date", now: now) == nil)

            let peer = TopologyPeerInput(
                id: MockData.mini, name: "Mac mini", symbol: "macmini",
                isPaired: true, isOpenSessionsHost: false, state: .disconnected,
                activeRoute: nil, latencyMs: nil, onlineOnRelay: false, hasUsableRelay: true,
                effectiveRoutes: [.relay], configuredDirectRoutes: [], lastSeenAt: ts(5 * 60), needsYouCount: 0
            )
            let layout = TopologyLayout.compute(input: TopologyInput(isSignedIn: true, peers: [peer], now: now), width: 370)
            #expect(layout.offlinePeers.first?.shortAge == "5分钟")
            #expect(layout.offlinePeers.first?.label == "Mac mini · 5分钟")
        }
    }
}

actor ActiveRelayProbeScriptedRoute: ChannelRoute {
    private let hostPrivateKey: Data
    private let features: [String]
    private var records: Records?
    private var frames: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = true
    private var phase = 0
    private(set) var closeCount = 0
    private var answerPings = true

    init(hostPrivateKey: Data, features: [String] = ["ping"]) {
        self.hostPrivateKey = hostPrivateKey
        self.features = features
    }

    func setAnswerPings(_ value: Bool) { answerPings = value }

    func open() async throws {
        closed = false
        phase = 0
        frames = []
        records = nil
    }

    func send(_ frame: Data) async throws {
        guard !closed else { throw RouteFailure(state: .disconnected) }
        if phase == 0 {
            phase = 1
            let body = try ChannelFrame.body(frame, kind: .connect)
            var noise = try NoiseHandshake(pairing: nil, privateKey: hostPrivateKey)
            noise.mixHash(noise.local.publicKey.rawRepresentation)
            let remoteE = body.subdata(in: 0..<32)
            noise.mixHash(remoteE)
            try noise.dh(noise.local, remoteE)
            let remoteS = try noise.decrypt(body.subdata(in: 32..<80))
            try noise.dh(noise.local, remoteS)
            _ = try noise.decrypt(body.subdata(in: 80..<96))
            let e = noise.ephemeral.publicKey.rawRepresentation
            noise.mixHash(e)
            try noise.dh(noise.ephemeral, remoteE)
            try noise.dh(noise.ephemeral, remoteS)
            let tag = try noise.encrypt(Data())
            let transport = noise.split()
            records = Records(NoiseTransport(sending: transport.receiving, receiving: transport.sending))
            deliver(ChannelFrame.make(.accept, e + tag))
            return
        }
        guard var transport = records else { throw RouteFailure(state: .disconnected) }
        let received = try transport.receive(frame)
        if let received {
            let msg = try JSONDecoder().decode(Companion.ClientMessage.self, from: received.data)
            transport.handled(received.receipt)
            records = transport
            switch msg {
            case .hello:
                let welcome = Companion.HostMessage.welcome(.init(version: 1, name: "Relay Box", runnerVersion: "0.22.0", platform: "macos", features: features))
                try sendEncrypted(welcome)
            case .ping(let ping):
                if answerPings {
                    try sendEncrypted(.pong(.init(id: ping.id)))
                }
            default:
                break
            }
        } else {
            records = transport
        }
    }

    private func sendEncrypted(_ message: Companion.HostMessage) throws {
        guard var transport = records else { return }
        try transport.queue(try JSONEncoder().encode(message))
        while let next = try transport.nextFrame() {
            deliver(next)
        }
        records = transport
    }

    private func deliver(_ frame: Data) {
        if let pending = waiter {
            waiter = nil
            pending.resume(returning: frame)
        } else {
            frames.append(frame)
        }
    }

    func receive() async throws -> Data {
        if !frames.isEmpty { return frames.removeFirst() }
        guard !closed else { throw RouteFailure(state: .disconnected) }
        return try await withCheckedThrowingContinuation { cont in
            waiter = cont
        }
    }

    func sendPing() async -> Bool { answerPings }

    func close() async {
        guard !closed else { return }
        closed = true
        closeCount += 1
        if let pending = waiter {
            waiter = nil
            pending.resume(throwing: RouteFailure(state: .disconnected))
        }
    }
}
