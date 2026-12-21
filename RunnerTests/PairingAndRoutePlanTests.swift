import CryptoKit
import Foundation
import os
import Testing
@testable import Runner

private actor ControlledPlanProvider {
    private struct Trap {
        let returnedPlan: RoutePlan
        let arrived: AsyncGate
        let release: AsyncGate
    }

    private var current: RoutePlan
    private var traps: [Trap] = []
    private var activeReleases: [AsyncGate] = []
    private(set) var lookupCount = 0

    init(_ initial: RoutePlan) {
        self.current = initial
    }

    func set(_ plan: RoutePlan) {
        current = plan
    }

    func holdNextLookup(returning plan: RoutePlan? = nil) -> (arrived: AsyncGate, release: AsyncGate) {
        let arrived = AsyncGate()
        let release = AsyncGate()
        traps.append(Trap(returnedPlan: plan ?? current, arrived: arrived, release: release))
        activeReleases.append(release)
        return (arrived, release)
    }

    func releaseAll() async {
        traps.removeAll()
        let pending = activeReleases
        activeReleases.removeAll()
        for gate in pending {
            await gate.release()
        }
    }

    func fetch() async -> RoutePlan {
        lookupCount += 1
        if !traps.isEmpty {
            let trap = traps.removeFirst()
            await trap.arrived.release()
            await trap.release.wait()
            return trap.returnedPlan
        }
        return current
    }
}

private actor PlanTestEvents {
    private(set) var states: [ConnectionState] = []
    private(set) var routes: [RouteKind?] = []
    private(set) var switches: [RouteKind] = []
    private(set) var routeSwitchingCount = 0
    private(set) var paired: PairedComputer?

    var currentRoute: RouteKind? {
        for eventRoute in routes.reversed() {
            return eventRoute
        }
        return nil
    }

    func receive(_ event: HostEvent) async {
        switch event {
        case .state(let state):
            states.append(state)
        case .route(let route, _):
            routes.append(route)
        case .routeSwitching:
            routeSwitchingCount += 1
        case .routeSwitched(let route, _, _):
            routes.append(route)
            switches.append(route)
        case .paired(let pairing, _):
            paired = pairing
        case .latency:
            break
        case .message(_, let applied):
            await applied.applied()
        }
    }
}

struct PairingAndRoutePlanTests {
    private static func makeIdentity() -> (hostPriv: Data, pairing: PairedComputer, fingerprint: String) {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let pairing = PairedComputer(
            privateKey: clientKey.rawRepresentation,
            publicKey: hostKey.publicKey.rawRepresentation,
            name: "Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        return (hostKey.rawRepresentation, pairing, pairing.fingerprint)
    }

    private func waitUntil(
        _ condition: () async -> Bool,
        timeoutIterations: Int = 300,
        location: SourceLocation = #_sourceLocation
    ) async {
        for _ in 0..<timeoutIterations {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for expected condition", sourceLocation: location)
    }

    private func waitForExit(
        _ task: Task<Void, Never>,
        client: HostClient,
        timeout: Duration = .seconds(1),
        location: SourceLocation = #_sourceLocation
    ) async -> Bool {
        let finished = AsyncGate()
        let watcher = Task {
            await task.value
            await finished.release()
        }
        let exited = await finished.wait(timeout: timeout)
        if !exited {
            Issue.record("Timed out waiting for client.run to exit", sourceLocation: location)
            await client.stop()
            await task.value
        }
        await watcher.value
        return exited
    }

    private let lanTarget = DialTarget.lan(DirectEndpoint(address: "192.168.1.42", port: 41920))
    private let tsTarget = DialTarget.tailscale(DirectEndpoint(address: "mac-studio.tail1a2b.ts.net", port: 41920))
    private let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")

    // MARK: - Stale planProvider / policy notification races

    @Test func stalePolicyChangeWithinOneConnectionCannotCloseAllowedRoute() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview", "input", "post", "terminalResume"]
        )
        let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
        let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let events = PlanTestEvents()

        let client = HostClient(
            planProvider: { await plans.fetch() },
            routeFactory: { target in
                target.kind == .lan ? lanRoute : relayRoute
            },
            directBudget: 1,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )

        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
        }
        let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
        defer {
            run.cancel()
            Task {
                if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                await plans.releaseAll()
            }
        }

        await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .lan
        }

        // 1) Disable LAN -> notify #1 suspends inside planProvider holding stale [relay].
        await plans.set(RoutePlan(targets: [relayTarget]))
        let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
        staleRelease.withLock { $0 = trap.release }
        let notify1 = Task { await client.notifyPolicyChanged() }
        #expect(await trap.arrived.wait(timeout: .seconds(2)))

        // 2) Re-enable LAN before notify #1 returns -> notify #2 applies [lan, relay] immediately.
        await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
        await client.notifyPolicyChanged()

        // 3) Release stale notify #1 ([relay]) after newer policy [lan, relay] is established.
        await trap.release.release()
        await notify1.value
        try await Task.sleep(for: .milliseconds(50))

        #expect(await lanRoute.closeCount == 0, "stale policy lookup must not close an allowed route")
        #expect(await lanRoute.closeCleanlyCount == 0)
        #expect(await relayRoute.openCount == 0)
        #expect(await events.currentRoute == .lan)
        #expect(await events.states == [.connecting, .connected])

        let reply = try await client.request { .overview(.init(id: $0)) }
        #expect(reply != .null)

        await client.stop()
        await run.value
    }

    @Test func stalePolicyChangeWithinOneConnectionCannotCancelNewerHigherProbeOrRestartDisabledProbe() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview", "terminalResume"]
        )

        // Part A: Superseded disable [relay] must not cancel a newer re-enabled [lan, relay] higher-route probe.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanProbeGate = AsyncGate()
            let lanProbeOpened = AsyncGate()
            let lanProbeRoute = ScriptedNoiseRoute(
                mode: .gatedConnect(lanProbeGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
                onOpen: { await lanProbeOpened.release() }
            )
            let lanAttempts = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    guard target.kind == .lan else { return relayRoute }
                    let attempt = lanAttempts.withLock { $0 += 1; return $0 }
                    return attempt == 1 ? ScriptedNoiseRoute(mode: .failOpen(.reconnecting)) : lanProbeRoute
                },
                directBudget: 1,
                directRelayHeadStart: 0.05,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    await lanProbeGate.release()
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }

            // Hold notify #1 with stale [relay] (LAN disabled).
            await plans.set(RoutePlan(targets: [relayTarget]))
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let notify1 = Task { await client.notifyPolicyChanged() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            // Re-enable LAN -> notify #2 starts the immediate LAN higher probe.
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()
            #expect(await lanProbeOpened.wait(timeout: .seconds(2)))

            // Release stale notify #1 ([relay]) while the newer LAN probe is in flight.
            await trap.release.release()
            await notify1.value
            try await Task.sleep(for: .milliseconds(40))
            #expect(await lanProbeRoute.shutdownCount == 0, "stale disable must not shut down a newer higher-route probe")

            // Complete the LAN probe and confirm upgrade succeeds.
            await lanProbeGate.release()
            await waitUntil { await events.currentRoute == .lan }
            #expect(await events.switches == [.lan])

            await client.stop()
            await run.value
        }

        // Part B: Superseded enable [lan, relay] must not trigger a probe after LAN was disabled again [relay].
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [relayTarget]))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    target.kind == .lan ? lanRoute : relayRoute
                },
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }

            // Hold notify #1 returning stale [lan, relay].
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let notify1 = Task { await client.notifyPolicyChanged() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            // Disable LAN again -> notify #2 establishes [relay].
            await plans.set(RoutePlan(targets: [relayTarget]))
            await client.notifyPolicyChanged()
            let lookupsAfterNotify2 = await plans.lookupCount

            // Release stale notify #1 ([lan, relay]).
            await trap.release.release()
            await notify1.value
            try await Task.sleep(for: .milliseconds(50))

            #expect(await lanRoute.openCount == 0)
            #expect(await plans.lookupCount == lookupsAfterNotify2, "stale enable must not start a higher probe task after LAN was disabled")
            #expect(await events.currentRoute == .relay)

            await client.stop()
            await run.value
        }
    }

    @Test func stalePolicyChangeCannotCancelAllowedActiveDial() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])
        let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
        let lanGate = AsyncGate()
        let lanOpened = AsyncGate()
        let lanRoute = ScriptedNoiseRoute(
            mode: .gatedConnect(lanGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
            onOpen: { await lanOpened.release() }
        )
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let events = PlanTestEvents()

        let client = HostClient(
            planProvider: { await plans.fetch() },
            routeFactory: { target in
                target.kind == .lan ? lanRoute : relayRoute
            },
            directBudget: 5,
            directRelayHeadStart: 5,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )

        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
        }
        let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
        defer {
            run.cancel()
            Task {
                await lanGate.release()
                if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                await plans.releaseAll()
            }
        }

        #expect(await lanOpened.wait(timeout: .seconds(2)))

        // Disable LAN -> notify #1 holds stale [relay].
        await plans.set(RoutePlan(targets: [relayTarget]))
        let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
        staleRelease.withLock { $0 = trap.release }
        let notify1 = Task { await client.notifyPolicyChanged() }
        #expect(await trap.arrived.wait(timeout: .seconds(2)))

        // Re-enable LAN -> notify #2 applies [lan, relay].
        await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
        await client.notifyPolicyChanged()

        // Release stale notify #1 ([relay]) while LAN is still dialing.
        await trap.release.release()
        await notify1.value
        try await Task.sleep(for: .milliseconds(40))

        #expect(await lanRoute.closeCount == 0, "stale policy lookup must not cancel an allowed active dial")

        await lanGate.release()
        await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .lan
        }
        #expect(await relayRoute.openCount == 0)

        await client.stop()
        await run.value
    }

    @Test func stalePolicyChangeCannotCloseNewerReplacedConnection() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])

        // Part A: Connection #1 drops and reconnects as Connection #2 (new generation, same run) before notify #1 releases.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lan1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let lan2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let lanCalls = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    guard target.kind == .lan else { return relayRoute }
                    let n = lanCalls.withLock { $0 += 1; return $0 }
                    return n == 1 ? lan1 : lan2
                },
                directBudget: 1,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 0.01 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
                let state = await events.states.last
                let opens = await lan1.openCount
                return state == .connected && opens == 1
            }

            // Start notify #1 holding stale [relay] (no second notifyPolicyChanged occurs).
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let notify1 = Task { await client.notifyPolicyChanged() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            // Replace connection: drop lan1 while current plan is [lan] so lan2 establishes on a newer generation.
            await plans.set(RoutePlan(targets: [lanTarget]))
            await lan1.close()
            await waitUntil {
                let opens = await lan2.openCount
                let connectedCount = await events.states.filter { $0 == .connected }.count
                return opens == 1 && connectedCount >= 2
            }

            // Release old notify #1 from generation #1.
            await trap.release.release()
            await notify1.value
            try await Task.sleep(for: .milliseconds(50))

            #expect(await lan2.closeCount == 0, "stale policy lookup from an older connection must not close a newer generation")
            #expect(await lan2.closeCleanlyCount == 0)
            #expect(await events.currentRoute == .lan)

            let reply = try await client.request { .overview(.init(id: $0)) }
            #expect(reply != .null)

            await client.stop()
            await run.value
        }

        // Part B: Client stops and starts a brand-new run() on the same HostClient before notify #1 releases.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lan1 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let lan2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let lanCalls = OSAllocatedUnfairLock(initialState: 0)
            let events1 = PlanTestEvents()
            let events2 = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    guard target.kind == .lan else { return relayRoute }
                    let n = lanCalls.withLock { $0 += 1; return $0 }
                    return n == 1 ? lan1 : lan2
                },
                directBudget: 1,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run1 = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events1.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run1.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
                let state = await events1.states.last
                let opens = await lan1.openCount
                return state == .connected && opens == 1
            }

            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let notify1 = Task { await client.notifyPolicyChanged() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            // Stop run #1 and establish run #2 on lan2.
            await client.stop()
            await run1.value

            let run2 = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events2.receive($0)
                }
            }
            defer { run2.cancel() }
            await waitUntil {
                let state = await events2.states.last
                let opens = await lan2.openCount
                return state == .connected && opens == 1
            }

            // Release stale notify #1 from stopped run #1.
            await trap.release.release()
            await notify1.value
            try await Task.sleep(for: .milliseconds(50))

            #expect(await lan2.closeCount == 0, "stale policy lookup from a stopped run must not close a restarted run")
            #expect(await lan2.closeCleanlyCount == 0)
            #expect(await relayRoute.openCount == 0)

            let reply = try await client.request { .overview(.init(id: $0)) }
            #expect(reply != .null)

            await client.stop()
            await run2.value
        }
    }

    @Test func stalePreInstallPlanCannotPublishDisabledAllOffOrStoppedRoute() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])

        // Part A: Policy disables LAN while run()'s pre-install planProvider() is held.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(
                mode: .gatedConnect(lanGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
                onOpen: { await lanOpened.release() }
            )
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    target.kind == .lan ? lanRoute : relayRoute
                },
                directBudget: 5,
                directRelayHeadStart: 5,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let preInstallRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    if let gate = preInstallRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            // Next planProvider() lookup will be run()'s pre-install check after LAN succeeds.
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            preInstallRelease.withLock { $0 = trap.release }
            await lanGate.release()
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            // Disable LAN and notify policy changed while pre-install lookup is held.
            await plans.set(RoutePlan(targets: [relayTarget]))
            await client.notifyPolicyChanged()

            // Release stale pre-install lookup ([lan, relay]).
            await trap.release.release()
            await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }

            #expect(!(await events.routes.contains(.lan)), "disabled LAN must never be published from a stale pre-install lookup")
            #expect(await lanRoute.shutdownCount >= 1)

            await client.stop()
            await run.value
        }

        // Part B: All routes turned off ([]) while run()'s pre-install planProvider() is held.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(
                mode: .gatedConnect(lanGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
                onOpen: { await lanOpened.release() }
            )
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { _ in lanRoute },
                directBudget: 5,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let preInstallRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    if let gate = preInstallRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            preInstallRelease.withLock { $0 = trap.release }
            await lanGate.release()
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            await plans.set(RoutePlan(targets: []))
            await client.notifyPolicyChanged()

            await trap.release.release()
            let exited = await waitForExit(run, client: client)

            #expect(exited, "all-off plan must exit run() instead of installing the route")
            #expect(!(await events.states.contains(.connected)), "all-off plan must prevent publishing .connected")
            #expect(await events.states.last == .offline)
            #expect(await lanRoute.shutdownCount >= 1)
        }

        // Part C: stop() called while run()'s pre-install planProvider() is held.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(
                mode: .gatedConnect(lanGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
                onOpen: { await lanOpened.release() }
            )
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { _ in lanRoute },
                directBudget: 5,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let preInstallRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    if let gate = preInstallRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            preInstallRelease.withLock { $0 = trap.release }
            await lanGate.release()
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            await client.stop()
            await trap.release.release()
            let exited = await waitForExit(run, client: client)

            #expect(exited)
            #expect(!(await events.states.contains(.connected)), "stopped client must never publish .connected after pre-install lookup releases")
            #expect(await lanRoute.shutdownCount >= 1)
        }
    }

    @Test func staleInitialDialPlanCannotDialDisabledOrAllOffRoute() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])

        // Hold initial dialPlanConcurrent lookup returning [lan, relay], disable LAN before release.
        let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
        let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
        let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let events = PlanTestEvents()

        let client = HostClient(
            planProvider: { await plans.fetch() },
            routeFactory: { target in
                target.kind == .lan ? lanRoute : relayRoute
            },
            directBudget: 1,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )

        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
        }
        defer {
            run.cancel()
            Task {
                await trap.release.release()
                await plans.releaseAll()
            }
        }

        #expect(await trap.arrived.wait(timeout: .seconds(2)))
        await plans.set(RoutePlan(targets: [relayTarget]))
        await client.notifyPolicyChanged()
        await trap.release.release()

        await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }
        #expect(await lanRoute.openCount == 0, "disabled LAN must never be dialed from a stale initial dial plan")

        await client.stop()
        await run.value
    }

    @Test func staleHigherRouteProbePlanCannotSwitchToDisabledRouteOrCloseActiveRoute() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview", "terminalResume"]
        )
        let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let lanProbeGate = AsyncGate()
        let lanProbeOpened = AsyncGate()
        let lanProbeRoute = ScriptedNoiseRoute(
            mode: .gatedConnect(lanProbeGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            onOpen: { await lanProbeOpened.release() }
        )
        let lanCalls = OSAllocatedUnfairLock(initialState: 0)
        let events = PlanTestEvents()

        let client = HostClient(
            planProvider: { await plans.fetch() },
            routeFactory: { target in
                guard target.kind == .lan else { return relayRoute }
                let n = lanCalls.withLock { $0 += 1; return $0 }
                return n == 1 ? ScriptedNoiseRoute(mode: .failOpen(.reconnecting)) : lanProbeRoute
            },
            directBudget: 1,
            directRelayHeadStart: 0.05,
            higherProbeIntervals: [0.05],
            reconnectDelay: { _, _ in 60 }
        )

        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
        }
        let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
        defer {
            run.cancel()
            Task {
                await lanProbeGate.release()
                if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                await plans.releaseAll()
            }
        }

        await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }
        #expect(await lanProbeOpened.wait(timeout: .seconds(2)))

        // Hold performHigherRouteProbe's post-handshake planProvider() lookup returning stale [lan, relay].
        let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
        staleRelease.withLock { $0 = trap.release }
        await lanProbeGate.release()
        #expect(await trap.arrived.wait(timeout: .seconds(2)))

        // Disable LAN -> notifyPolicyChanged() cancels higherProbeTask and keeps Relay active.
        await plans.set(RoutePlan(targets: [relayTarget]))
        await client.notifyPolicyChanged()

        // Release stale probe lookup ([lan, relay]).
        await trap.release.release()
        try await Task.sleep(for: .milliseconds(60))

        #expect(await relayRoute.closeCleanlyCount == 0, "stale higher-route probe lookup must not close the active Relay route")
        #expect(await relayRoute.closeCount == 0)
        #expect(await events.switches.isEmpty)
        #expect(await events.currentRoute == .relay)
        #expect(await lanProbeRoute.shutdownCount >= 1)

        await client.stop()
        await run.value
    }

    @Test func stalePolicyAndProbeLookupsCannotBypassRelayRetryAfterBackoff() async throws {
        let id = Self.makeIdentity()
        let plans = ControlledPlanProvider(RoutePlan(targets: [relayTarget]))
        let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let relayRoute = ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure.http(429, retryAfter: "2")))
        let sleepCount = OSAllocatedUnfairLock(initialState: 0)
        let events = PlanTestEvents()

        let client = HostClient(
            planProvider: { await plans.fetch() },
            routeFactory: { target in
                target.kind == .lan ? lanRoute : relayRoute
            },
            directBudget: 0.5,
            directRelayHeadStart: 0.05,
            reconnectDelay: { _, retryAfter in
                sleepCount.withLock { $0 += 1 }
                return retryAfter ?? 2
            }
        )

        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
        }
        let staleNotifyRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
        let staleProbeRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
        defer {
            run.cancel()
            Task {
                if let gate = staleNotifyRelease.withLock({ $0 }) { await gate.release() }
                if let gate = staleProbeRelease.withLock({ $0 }) { await gate.release() }
                await plans.releaseAll()
            }
        }

        await waitUntil {
            let sleeps = sleepCount.withLock { $0 }
            let relayOpens = await relayRoute.openCount
            return sleeps == 1 && relayOpens == 1
        }

        // Hold both notify #1 (transiently enabling LAN) and probe() with stale [lan, relay] while in Relay Retry-After backoff.
        await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
        let notifyTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
        staleNotifyRelease.withLock { $0 = notifyTrap.release }
        let notify1 = Task { await client.notifyPolicyChanged() }
        #expect(await notifyTrap.arrived.wait(timeout: .seconds(2)))

        let probeTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
        staleProbeRelease.withLock { $0 = probeTrap.release }
        let probeTask = Task { await client.probe() }
        #expect(await probeTrap.arrived.wait(timeout: .seconds(2)))

        // Supersede with Relay-only [relay] while Retry-After is still active.
        await plans.set(RoutePlan(targets: [relayTarget]))
        await client.notifyPolicyChanged()

        // Release both stale [lan, relay] lookups.
        await notifyTrap.release.release()
        await notify1.value
        await probeTrap.release.release()
        await probeTask.value
        try await Task.sleep(for: .milliseconds(80))

        #expect(sleepCount.withLock { $0 } == 1, "stale lookups must not wake backoffSleep early during Relay Retry-After")
        #expect(await lanRoute.openCount == 0, "stale lookups must not dial disabled LAN during Relay Retry-After")
        #expect(await relayRoute.openCount == 1, "stale lookups must not wake Relay Retry-After backoff early")

        // Turning all routes off while in Relay Retry-After backoff must exit cleanly without waiting 2 s.
        let startedAllOff = ContinuousClock.now
        await plans.set(RoutePlan(targets: []))
        await client.notifyPolicyChanged()
        let exited = await waitForExit(run, client: client, timeout: .seconds(1))
        #expect(exited && ContinuousClock.now - startedAllOff < .seconds(1), "all-off policy must wake Relay backoff immediately")
        #expect(await events.states.last == .offline)
    }

    @Test func stalePendingHigherRaceAndPerformProbeLookupsCannotSwitchToDisabledRoute() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview", "terminalResume"]
        )

        // Part A: watchPendingHigherRace holds planProvider() after in-flight LAN wins while LAN gets disabled.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(
                mode: .gatedConnect(lanGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
                onOpen: { await lanOpened.release() }
            )
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    target.kind == .lan ? lanRoute : relayRoute
                },
                directBudget: 5,
                directRelayHeadStart: 0.05,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }

            // Next lookup is watchPendingHigherRace's planProvider() after LAN completes its handshake.
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            await lanGate.release()
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            await plans.set(RoutePlan(targets: [relayTarget]))
            await client.notifyPolicyChanged()

            await trap.release.release()
            try await Task.sleep(for: .milliseconds(50))

            #expect(await relayRoute.closeCleanlyCount == 0)
            #expect(await relayRoute.closeCount == 0)
            #expect(await events.switches.isEmpty)
            #expect(await events.currentRoute == .relay)
            #expect(await lanRoute.shutdownCount >= 1)

            await client.stop()
            await run.value
        }

        // Part B: performProbe holds planProvider() on live Relay while LAN gets disabled.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanProbeRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanCalls = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    guard target.kind == .lan else { return relayRoute }
                    let n = lanCalls.withLock { $0 += 1; return $0 }
                    return n == 1 ? ScriptedNoiseRoute(mode: .failOpen(.reconnecting)) : lanProbeRoute
                },
                directBudget: 1,
                directRelayHeadStart: 0.05,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )

            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }

            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let probeTask = Task { await client.probe() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            await plans.set(RoutePlan(targets: [relayTarget]))
            await client.notifyPolicyChanged()

            await trap.release.release()
            await probeTask.value
            try await Task.sleep(for: .milliseconds(50))

            #expect(await lanProbeRoute.openCount == 0, "stale performProbe lookup must not dial a disabled higher route")
            #expect(await relayRoute.closeCleanlyCount == 0)
            #expect(await events.currentRoute == .relay)

            await client.stop()
            await run.value
        }
    }

    @Test func cancellationAndStopDuringHeldPlanProviderAndConcurrentRaceCleanUpRoutes() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])

        // Part A: Cancelling a notifyPolicyChanged task while held ignores stale plan when lookup returns.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in target.kind == .lan ? lanRoute : relayRoute },
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .lan
            }

            let notifyTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
            staleRelease.withLock { $0 = notifyTrap.release }
            let notifyTask = Task { await client.notifyPolicyChanged() }
            #expect(await notifyTrap.arrived.wait(timeout: .seconds(2)))
            notifyTask.cancel()
            await notifyTrap.release.release()
            await notifyTask.value
            try await Task.sleep(for: .milliseconds(40))

            #expect(await lanRoute.closeCount == 0)
            #expect(await lanRoute.closeCleanlyCount == 0)
            #expect(await relayRoute.openCount == 0)

            await client.stop()
            await run.value
        }

        // Part B: Cancelling run() mid-concurrent race (LAN + Tailscale + Relay after head start) cleans up every route.
        do {
            let lanGate = AsyncGate()
            let tsGate = AsyncGate()
            let relayGate = AsyncGate()
            let lanOpened = AsyncGate()
            let tsOpened = AsyncGate()
            let relayOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(mode: .gatedFailOpen(lanGate, RouteFailure(state: .reconnecting)), onOpen: { await lanOpened.release() })
            let tsRoute = ScriptedNoiseRoute(mode: .gatedFailOpen(tsGate, RouteFailure(state: .reconnecting)), onOpen: { await tsOpened.release() })
            let relayRoute = ScriptedNoiseRoute(mode: .gatedFailOpen(relayGate, RouteFailure(state: .reconnecting)), onOpen: { await relayOpened.release() })
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { RoutePlan(targets: [lanTarget, tsTarget, relayTarget]) },
                routeFactory: { target in
                    switch target.kind {
                    case .lan: lanRoute
                    case .tailscale: tsRoute
                    case .relay: relayRoute
                    }
                },
                directBudget: 5,
                tailscaleBudget: 5,
                directRelayHeadStart: 0.04,
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    await tsGate.release()
                    await relayGate.release()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            #expect(await tsOpened.wait(timeout: .seconds(2)))
            #expect(await relayOpened.wait(timeout: .seconds(2)))

            run.cancel()
            let exited = await waitForExit(run, client: client, timeout: .seconds(2))
            #expect(exited)
            await waitUntil {
                let lanShut = await lanRoute.shutdownCount
                let tsShut = await tsRoute.shutdownCount
                let relayShut = await relayRoute.shutdownCount
                return lanShut >= 1 && tsShut >= 1 && relayShut >= 1
            }
        }

        // Part C: Stopping while notifyPolicyChanged() is held in backoff does not dial or emit after stop.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget]))
            let lanAttempts = OSAllocatedUnfairLock(initialState: 0)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { _ in
                    lanAttempts.withLock { $0 += 1 }
                    return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                },
                reconnectDelay: { _, _ in
                    sleeps.withLock { $0 += 1 }
                    return 30
                }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil { sleeps.withLock { $0 } == 1 }
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let notify = Task { await client.notifyPolicyChanged() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            await client.stop()
            await run.value
            let statesAtStop = await events.states
            let attemptsAtStop = lanAttempts.withLock { $0 }

            await trap.release.release()
            await notify.value
            try await Task.sleep(for: .milliseconds(40))

            #expect(await events.states == statesAtStop)
            #expect(lanAttempts.withLock { $0 } == attemptsAtStop)
        }
    }

    // MARK: - Policy changes during in-flight actions, ordering, backpressure and no replay

    @Test func policyChangeDuringInFlightActionAndInputPreservesOrderBackpressureAndNoReplay() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview", "input", "post", "terminalResume"]
        )

        // Part A: Superseded stale policy change does not disrupt in-flight actions or reorder replies.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in target.kind == .lan ? lanRoute : relayRoute },
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .lan
            }

            let first = await client.submit { .input(.init(id: $0, session: "s1", data: .init(Data("first\n".utf8)))) }
            let second = await client.submit { .post(.init(id: $0, mission: "m1", to: ["coder"], text: "action-1")) }
            await waitUntil { await lanRoute.receivedRequests.count >= 3 }

            await plans.set(RoutePlan(targets: [relayTarget]))
            let trap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
            staleRelease.withLock { $0 = trap.release }
            let notify1 = Task { await client.notifyPolicyChanged() }
            #expect(await trap.arrived.wait(timeout: .seconds(2)))

            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()
            await trap.release.release()
            await notify1.value

            let wireRequests = await lanRoute.receivedRequests
            let inputID: UInt64 = try #require(wireRequests.compactMap {
                if case .input(let req) = $0 { req.id } else { nil }
            }.first)
            let postID: UInt64 = try #require(wireRequests.compactMap {
                if case .post(let req) = $0 { req.id } else { nil }
            }.first)
            #expect(inputID < postID)

            try await lanRoute.push(.result(.init(id: inputID, result: .object(["step": .integer(1)]))))
            try await lanRoute.push(.result(.init(id: postID, result: .object(["step": .integer(2)]))))

            #expect(try await first.value == .object(["step": .integer(1)]))
            #expect(try await second.value == .object(["step": .integer(2)]))
            #expect(await relayRoute.openCount == 0)

            await client.stop()
            await run.value
        }

        // Part B: Legitimate active-route disable during in-flight action & input fails them cleanly with no replay on Relay.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in target.kind == .lan ? lanRoute : relayRoute },
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer { run.cancel() }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .lan
            }

            let inFlightInput = await client.submit { .input(.init(id: $0, session: "s1", data: .init(Data("once-only\n".utf8)))) }
            let inFlightPost = await client.submit { .post(.init(id: $0, mission: "m1", to: ["coder"], text: "once-action")) }
            await waitUntil { await lanRoute.receivedRequests.count >= 3 }

            await plans.set(RoutePlan(targets: [relayTarget]))
            await client.notifyPolicyChanged()

            do {
                _ = try await inFlightInput.value
                Issue.record("Expected in-flight input to fail on route disable")
            } catch let failure as RouteFailure {
                #expect(failure.state == .disconnected)
            }
            do {
                _ = try await inFlightPost.value
                Issue.record("Expected in-flight action to fail on route disable")
            } catch let failure as RouteFailure {
                #expect(failure.state == .disconnected)
            }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }
            #expect(await lanRoute.closeCleanlyCount == 1)
            #expect(await relayRoute.receivedRequests == [.hello(.ios())], "switching routes must never replay earlier input or actions")

            let fresh1 = await client.submit { .input(.init(id: $0, session: "s1", data: .init(Data("fresh-1\n".utf8)))) }
            let fresh2 = await client.submit { .input(.init(id: $0, session: "s1", data: .init(Data("fresh-2\n".utf8)))) }
            await waitUntil { await relayRoute.receivedRequests.count >= 3 }
            let relayInputs = await relayRoute.receivedRequests.compactMap { req -> (UInt64, String)? in
                if case .input(let value) = req {
                    return (value.id, String(decoding: value.data.data, as: UTF8.self))
                }
                return nil
            }
            try #require(relayInputs.count == 2)
            #expect(relayInputs.map(\.1) == ["fresh-1\n", "fresh-2\n"])
            try await relayRoute.push(.result(.init(id: relayInputs[0].0, result: .object(["ok": .bool(true)]))))
            try await relayRoute.push(.result(.init(id: relayInputs[1].0, result: .object(["ok": .bool(true)]))))
            #expect(try await fresh1.value == .object(["ok": .bool(true)]))
            #expect(try await fresh2.value == .object(["ok": .bool(true)]))

            await client.stop()
            await run.value
        }

        // Part C: Legitimate higher-route switch (Relay -> LAN) during in-flight action fails it cleanly with no replay,
        // and turning all routes off closes the active route and exits offline.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [relayTarget]))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in target.kind == .lan ? lanRoute : relayRoute },
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer { run.cancel() }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }

            let relayAction = await client.submit { .post(.init(id: $0, mission: "m1", to: ["coder"], text: "no-replay-switch")) }
            await waitUntil { await relayRoute.receivedRequests.count >= 2 }

            // Enable LAN above Relay -> immediate higher probe switches Relay -> LAN cleanly.
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()

            do {
                _ = try await relayAction.value
                Issue.record("Expected in-flight action to fail cleanly on higher-route switch")
            } catch let failure as RouteFailure {
                #expect(failure.state == .disconnected)
            }

            await waitUntil {
                let route = await events.currentRoute
                let switches = await events.switches
                return route == .lan && switches == [.lan]
            }
            #expect(await events.routeSwitchingCount == 1)
            #expect(await relayRoute.closeCleanlyCount == 1)
            #expect(await lanRoute.receivedRequests == [.hello(.ios())], "higher-route switch must not replay earlier actions")

            // Backpressure guard (1 MiB queue cap) remains intact on the switched route.
            let oversized = Data(repeating: 0x41, count: 1_100_000)
            do {
                _ = try await client.request { .input(.init(id: $0, session: "s1", data: .init(oversized))) }
                Issue.record("Expected queue backpressure rejection")
            } catch let failure as RouteFailure {
                #expect(failure.state == .busy)
            }

            // Turning all routes off closes active LAN cleanly and exits offline without dialing Relay.
            await plans.set(RoutePlan(targets: []))
            await client.notifyPolicyChanged()
            let exited = await waitForExit(run, client: client, timeout: .seconds(2))
            #expect(exited)
            #expect(await lanRoute.closeCleanlyCount == 1)
            #expect(await events.states.last == .offline)
        }
    }

    // MARK: - Sequential pairing path contracts & concurrent reconnect parity

    @Test func sequentialPairingPreservesPinRelayOnlyAndOrderedLinkAttempts() async throws {
        let id = Self.makeIdentity()
        let linkSecret = "QkJCQkJCQkJCQkJCQkJCQg"
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])

        // 1) Link pairing dials LAN -> Tailscale -> Relay strictly sequentially (next route never opens until previous finishes).
        let timeline = OSAllocatedUnfairLock<[String]>(initialState: [])
        let lanGate = AsyncGate()
        let lanOpened = AsyncGate()
        let tsGate = AsyncGate()
        let tsOpened = AsyncGate()

        let lanRoute = ScriptedNoiseRoute(
            mode: .gatedFailOpen(lanGate, RouteFailure(state: .reconnecting)),
            onOpen: {
                timeline.withLock { $0.append("lan") }
                await lanOpened.release()
            }
        )
        let tsRoute = ScriptedNoiseRoute(
            mode: .gatedFailOpen(tsGate, RouteFailure(state: .reconnecting)),
            onOpen: {
                timeline.withLock { $0.append("tailscale") }
                await tsOpened.release()
            }
        )
        let relayRoute = ScriptedNoiseRoute(
            mode: .pair(hostPrivateKey: id.hostPriv, secret: linkSecret, welcome: welcome, mode: .link),
            onOpen: { timeline.withLock { $0.append("relay") } }
        )
        let events = PlanTestEvents()
        let client = HostClient(
            planProvider: { RoutePlan(targets: [lanTarget, tsTarget, relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directBudget: 2,
            tailscaleBudget: 3,
            directRelayHeadStart: 0.02,
            higherProbeIntervals: [60]
        )
        let run = Task {
            await client.run(
                secret: PairingSecret(mode: .link, value: linkSecret),
                pairing: nil,
                name: "iPhone",
                fingerprint: id.fingerprint
            ) { await events.receive($0) }
        }
        defer {
            run.cancel()
            Task {
                await lanGate.release()
                await tsGate.release()
            }
        }

        #expect(await lanOpened.wait(timeout: .seconds(2)))
        try await Task.sleep(for: .milliseconds(60))
        #expect(await tsRoute.openCount == 0, "link pairing must stay sequential and not start Tailscale while LAN is dialing")
        #expect(await relayRoute.openCount == 0, "link pairing must not start Relay at directRelayHeadStart while LAN is dialing")

        await lanGate.release()
        #expect(await tsOpened.wait(timeout: .seconds(2)))
        try await Task.sleep(for: .milliseconds(60))
        #expect(await relayRoute.openCount == 0, "link pairing must stay sequential and not start Relay while Tailscale is dialing")

        await tsGate.release()
        await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }
        #expect(timeline.withLock { $0 } == ["lan", "tailscale", "relay"])
        #expect(await relayRoute.sentFrameKinds.first == 0x08)
        #expect(await events.paired?.fingerprint == id.fingerprint)

        await client.stop()
        await run.value

        // 2) PIN pairing skips both LAN and Tailscale completely and dials only Relay with 0x03.
        let pinLan = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let pinTs = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let pinRelay = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: "246810", welcome: welcome, mode: .pin))
        let pinEvents = PlanTestEvents()
        let pinClient = HostClient(
            planProvider: { RoutePlan(targets: [lanTarget, tsTarget, relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: pinLan
                case .tailscale: pinTs
                case .relay: pinRelay
                }
            },
            higherProbeIntervals: [60]
        )
        let pinRun = Task {
            await pinClient.run(
                secret: PairingSecret(mode: .pin, value: "246810"),
                pairing: nil,
                name: "iPhone",
                fingerprint: id.fingerprint
            ) { await pinEvents.receive($0) }
        }
        await waitUntil { await pinEvents.states.last == .connected }
        #expect(await pinLan.openCount == 0)
        #expect(await pinTs.openCount == 0)
        #expect(await pinRelay.openCount == 1)
        #expect(await pinRelay.sentFrameKinds.first == 0x03)
        await pinClient.stop()
        await pinRun.value
    }

    @Test func sequentialPairingPreservesDirectFailuresLanDenialTailscaleDifferencesAndRelayCooldown() async throws {
        let id = Self.makeIdentity()
        let linkSecret = PairingSecret(mode: .link, value: "QkJCQkJCQkJCQkJCQkJCQg")

        // 1) Direct-only pairing unknownDevice -> .offline (both LAN-only and Tailscale-only), never .unknownDevice, no retry.
        for target in [lanTarget, tsTarget] {
            let route = ScriptedNoiseRoute(mode: .reject(.unknownDevice))
            let events = PlanTestEvents()
            let client = HostClient(
                planProvider: { RoutePlan(targets: [target]) },
                routeFactory: { _ in route }
            )
            await client.run(secret: linkSecret, pairing: nil, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
            #expect(await route.openCount == 1)
            #expect(await events.states.last == .offline)
            #expect(!(await events.states.contains(.unknownDevice)))
        }

        // 2) LAN-only localNetworkDenied surfaces .localNetworkDenied; Tailscale-only localNetworkDenied normalizes to .reconnecting.
        do {
            let lanRoute = ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
            let lanEvents = PlanTestEvents()
            let lanClient = HostClient(planProvider: { RoutePlan(targets: [lanTarget]) }, routeFactory: { _ in lanRoute })
            await lanClient.run(secret: linkSecret, pairing: nil, name: "iPhone", fingerprint: id.fingerprint) {
                await lanEvents.receive($0)
            }
            #expect(await lanRoute.openCount == 1)
            #expect(await lanEvents.states.last == .localNetworkDenied)

            let tsRoute = ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
            let tsEvents = PlanTestEvents()
            let tsClient = HostClient(planProvider: { RoutePlan(targets: [tsTarget]) }, routeFactory: { _ in tsRoute })
            await tsClient.run(secret: linkSecret, pairing: nil, name: "iPhone", fingerprint: id.fingerprint) {
                await tsEvents.receive($0)
            }
            #expect(await tsRoute.openCount == 1)
            #expect(await tsEvents.states.last == .reconnecting)
        }

        // 3) [LAN, Relay] link pairing: LAN denied masks Relay offline/reconnecting/busy, but NOT Relay signedOut/notFound.
        for (relayFailure, expectedState) in [
            (RouteFailure(state: .offline), ConnectionState.localNetworkDenied),
            (RouteFailure(state: .reconnecting), ConnectionState.localNetworkDenied),
            (RouteFailure(state: .busy), ConnectionState.localNetworkDenied),
            (RouteFailure.http(401), ConnectionState.signedOut),
            (RouteFailure.http(404), ConnectionState.notFound),
        ] {
            let events = PlanTestEvents()
            let client = HostClient(
                planProvider: { RoutePlan(targets: [lanTarget, relayTarget]) },
                routeFactory: { target in
                    target.kind == .lan
                        ? ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
                        : ScriptedNoiseRoute(mode: .failOpenFailure(relayFailure))
                }
            )
            await client.run(secret: linkSecret, pairing: nil, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
            #expect(await events.states.last == expectedState)
        }

        // 4) Pairing Relay HTTP 429 Retry-After fails once without retrying, and skips a second Relay target while in cooldown.
        do {
            let relayTarget2 = DialTarget.relay(url: URL(string: "wss://relay2.example.test/client")!, hostID: "8", credential: "tok")
            let relayRoute1 = ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure.http(429, retryAfter: "5")))
            let relayRoute2 = ScriptedNoiseRoute(mode: .failOpen(.offline))
            let events1 = PlanTestEvents()
            let client = HostClient(
                planProvider: { RoutePlan(targets: [relayTarget, relayTarget2]) },
                routeFactory: { target in
                    target == relayTarget ? relayRoute1 : relayRoute2
                },
                reconnectDelay: { _, _ in 0.01 }
            )
            await client.run(secret: PairingSecret(mode: .pin, value: "246810"), pairing: nil, name: "iPhone", fingerprint: id.fingerprint) {
                await events1.receive($0)
            }
            #expect(await relayRoute1.openCount == 1, "pairing must not retry on Relay 429")
            #expect(await relayRoute2.openCount == 0, "pairing must honor recorded Relay Retry-After cooldown for subsequent Relay targets")
            #expect(await events1.states.last == .reconnecting)
        }
    }

    @Test func ordinaryReconnectStillRacesConcurrentDirectsWithSharedHeadStartAndRelayCooldown() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])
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
        let events = PlanTestEvents()

        let client = HostClient(
            planProvider: { RoutePlan(targets: [lanTarget, tsTarget, relayTarget]) },
            routeFactory: { target in
                switch target.kind {
                case .lan: lanRoute
                case .tailscale: tsRoute
                case .relay: relayRoute
                }
            },
            directBudget: 2,
            tailscaleBudget: 3,
            directRelayHeadStart: 0.12,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 60 }
        )

        let began = ContinuousClock.now
        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                await events.receive($0)
            }
        }
        defer {
            run.cancel()
            Task {
                await lanGate.release()
                await tsGate.release()
            }
        }

        // Both LAN and Tailscale open concurrently while Relay waits for directRelayHeadStart.
        #expect(await lanOpened.wait(timeout: .seconds(2)))
        #expect(await tsOpened.wait(timeout: .seconds(2)))
        #expect(await relayRoute.openCount == 0)

        await waitUntil {
            let state = await events.states.last
            let route = await events.currentRoute
            return state == .connected && route == .relay
        }
        let relayDelay = try #require(relayOpenedAt.withLock { $0 }) - began
        #expect(relayDelay >= .milliseconds(90) && relayDelay < .seconds(1))

        await lanGate.release()
        await tsGate.release()
        await client.stop()
        await run.value
    }

    @Test func supersededForegroundProbeCannotCancelNewerHigherProbeOrProbeRestartedRun() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview", "terminalResume"]
        )

        // Part A: Start on [relay], hold probe()'s post-ping lookup returning [relay], then enable [lan, relay]
        // via notifyPolicyChanged() starting a gated LAN probe. Releasing the old probe must NOT cancel or re-dial LAN.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [relayTarget]))
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanProbeGate = AsyncGate()
            let lanProbeOpened = AsyncGate()
            let lanProbe1 = ScriptedNoiseRoute(
                mode: .gatedConnect(lanProbeGate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
                onOpen: { await lanProbeOpened.release() }
            )
            let lanProbe2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let lanFactoryCalls = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    guard target.kind == .lan else { return relayRoute }
                    let n = lanFactoryCalls.withLock { $0 += 1; return $0 }
                    return n == 1 ? lanProbe1 : lanProbe2
                },
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run.cancel()
                Task {
                    await lanProbeGate.release()
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }

            // Hold performProbe()'s post-ping plan lookup returning stale [relay].
            let probeTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [relayTarget]))
            staleRelease.withLock { $0 = probeTrap.release }
            let probeTask = Task { await client.probe() }
            #expect(await probeTrap.arrived.wait(timeout: .seconds(2)))

            // Enable LAN -> notifyPolicyChanged() starts gated lanProbe1.
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()
            #expect(await lanProbeOpened.wait(timeout: .seconds(2)))
            #expect(lanFactoryCalls.withLock { $0 } == 1)

            // Release superseded probe() lookup -> must NOT cancel lanProbe1 or open a second LAN route.
            await probeTrap.release.release()
            await probeTask.value
            try await Task.sleep(for: .milliseconds(50))

            #expect(await lanProbe1.shutdownCount == 0, "superseded foreground probe must not shut down newer higher-route probe")
            #expect(await lanProbe1.closeCount == 0)
            #expect(lanFactoryCalls.withLock { $0 } == 1)
            #expect(await lanProbe2.openCount == 0)

            // Releasing lanProbe1 completes the single LAN upgrade cleanly.
            await lanProbeGate.release()
            await waitUntil {
                let route = await events.currentRoute
                let switches = await events.switches
                return route == .lan && switches == [.lan]
            }
            #expect(await lanProbe1.openCount == 1)
            #expect(await lanProbe2.openCount == 0)

            await client.stop()
            await run.value
        }

        // Part B: Held backoff probe() from run #1 must not fall through to probe a restarted run #2 after stop().
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget]))
            let lan1Fail = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
            let lan2Live = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let shouldConnect = OSAllocatedUnfairLock(initialState: false)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let events1 = PlanTestEvents()
            let events2 = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { _ in
                    shouldConnect.withLock { $0 } ? lan2Live : lan1Fail
                },
                pingInterval: 60,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in
                    sleeps.withLock { $0 += 1 }
                    return 30
                }
            )
            let run1 = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events1.receive($0)
                }
            }
            let staleRelease = OSAllocatedUnfairLock<AsyncGate?>(initialState: nil)
            defer {
                run1.cancel()
                Task {
                    if let gate = staleRelease.withLock({ $0 }) { await gate.release() }
                    await plans.releaseAll()
                }
            }

            await waitUntil { sleeps.withLock { $0 } == 1 }

            let probeTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            staleRelease.withLock { $0 = probeTrap.release }
            let probeTask = Task { await client.probe() }
            #expect(await probeTrap.arrived.wait(timeout: .seconds(2)))

            await client.stop()
            await run1.value

            shouldConnect.withLock { $0 = true }
            let run2 = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events2.receive($0)
                }
            }
            defer { run2.cancel() }

            await waitUntil {
                let state = await events2.states.last
                let pings = await lan2Live.pingCount
                return state == .connected && pings >= 1
            }
            let pingsBeforeRelease = await lan2Live.pingCount

            // Release stale backoff probe() from stopped run #1 -> must NOT probe restarted run #2.
            await probeTrap.release.release()
            await probeTask.value
            try await Task.sleep(for: .milliseconds(50))

            #expect(await lan2Live.pingCount == pingsBeforeRelease, "held backoff probe from stopped run must not probe restarted client")

            await client.stop()
            await run2.value
        }
    }

    @Test func relayRestoredDuringInFlightDirectRaceRecoversAfterDisableInsteadOfStickingDenied() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.24.0", platform: "macos", features: ["overview"])

        // Part A: Disable Relay ([lan]) is consumed before head start, then [lan, relay] is restored while LAN is still in flight;
        // releasing LAN with .localNetworkDenied must connect via the restored Relay instead of exiting denied.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(
                mode: .gatedFailOpen(lanGate, RouteFailure(state: .localNetworkDenied)),
                onOpen: { await lanOpened.release() }
            )
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in target.kind == .lan ? lanRoute : relayRoute },
                directBudget: 5,
                directRelayHeadStart: 0.4,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            #expect(await relayRoute.openCount == 0)

            // 1) Disable Relay -> wait until raceDirectAndOptionalRelay's .policyChanged handler consumes [lan].
            await plans.set(RoutePlan(targets: [lanTarget]))
            let notifyDisableTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let raceDisableTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let disableTask = Task { await client.notifyPolicyChanged() }
            #expect(await notifyDisableTrap.arrived.wait(timeout: .seconds(2)))
            await notifyDisableTrap.release.release()
            await disableTask.value
            #expect(await raceDisableTrap.arrived.wait(timeout: .seconds(2)))
            await raceDisableTrap.release.release()

            // 2) Restore [lan, relay] while LAN is still in flight -> wait until race's .policyChanged consumes [lan, relay].
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            let notifyRestoreTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            let raceRestoreTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            let restoreTask = Task { await client.notifyPolicyChanged() }
            #expect(await notifyRestoreTrap.arrived.wait(timeout: .seconds(2)))
            await notifyRestoreTrap.release.release()
            await restoreTask.value
            #expect(await raceRestoreTrap.arrived.wait(timeout: .seconds(2)))
            await raceRestoreTrap.release.release()

            // Still inside the 400 ms head start, so Relay should not have jumped the head start yet.
            #expect(await relayRoute.openCount == 0)

            // 3) Release LAN with .localNetworkDenied -> restored Relay must dial immediately and connect.
            await lanGate.release()
            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }
            #expect(await relayRoute.openCount == 1)
            #expect(!(await events.states.contains(.localNetworkDenied)))

            await client.stop()
            await run.value
        }

        // Part B: Disable Relay ([lan]) before head start, let head start elapse, then restore [lan, relay] while LAN is still gated ->
        // Relay starts immediately without waiting for LAN to fail.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let lanRoute = ScriptedNoiseRoute(
                mode: .gatedFailOpen(lanGate, RouteFailure(state: .reconnecting)),
                onOpen: { await lanOpened.release() }
            )
            let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in target.kind == .lan ? lanRoute : relayRoute },
                directBudget: 5,
                directRelayHeadStart: 0.06,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            await plans.set(RoutePlan(targets: [lanTarget]))
            let notifyDisableTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let raceDisableTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let disableTask = Task { await client.notifyPolicyChanged() }
            #expect(await notifyDisableTrap.arrived.wait(timeout: .seconds(2)))
            await notifyDisableTrap.release.release()
            await disableTask.value
            #expect(await raceDisableTrap.arrived.wait(timeout: .seconds(2)))
            await raceDisableTrap.release.release()

            // Wait past the 60 ms head start while Relay is disabled: Relay must not open.
            try await Task.sleep(for: .milliseconds(90))
            #expect(await relayRoute.openCount == 0)

            // Restore Relay while LAN is still gated: head start already elapsed, so Relay connects immediately.
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()
            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }
            #expect(await relayRoute.openCount == 1)

            await lanGate.release()
            await client.stop()
            await run.value
        }

        // Part C: Relay starts after head start, is disabled and its cancelled dial is consumed while [lan] is current,
        // then [lan, relay] is restored before LAN fails .localNetworkDenied -> replans and connects on a fresh Relay.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let relay1Opened = AsyncGate()
            let relay1Gate = AsyncGate()
            let lanRoute1 = ScriptedNoiseRoute(
                mode: .gatedFailOpen(lanGate, RouteFailure(state: .localNetworkDenied)),
                onOpen: { await lanOpened.release() }
            )
            let lanRoute2 = ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
            let relayRoute1 = ScriptedNoiseRoute(
                mode: .gatedFailOpen(relay1Gate, RouteFailure(state: .reconnecting)),
                onOpen: { await relay1Opened.release() }
            )
            let relayRoute2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let lanCalls = OSAllocatedUnfairLock(initialState: 0)
            let relayCalls = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    if target.kind == .lan {
                        let n = lanCalls.withLock { $0 += 1; return $0 }
                        return n == 1 ? lanRoute1 : lanRoute2
                    }
                    let n = relayCalls.withLock { $0 += 1; return $0 }
                    return n == 1 ? relayRoute1 : relayRoute2
                },
                directBudget: 5,
                directRelayHeadStart: 0.04,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    await relay1Gate.release()
                    await plans.releaseAll()
                }
            }

            // Wait for LAN and the first Relay dial (after head start) to both be open.
            #expect(await lanOpened.wait(timeout: .seconds(2)))
            #expect(await relay1Opened.wait(timeout: .seconds(2)))
            #expect(await relayRoute1.openCount == 1)

            // Disable Relay -> wait until both notifyPolicyChanged and race's .policyChanged / cancelled relay1 failure
            // are consumed while [lan] is current.
            await plans.set(RoutePlan(targets: [lanTarget]))
            let notifyDisableTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let racePolicyTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let relayFailureTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget]))
            let disableTask = Task { await client.notifyPolicyChanged() }
            #expect(await notifyDisableTrap.arrived.wait(timeout: .seconds(2)))
            await notifyDisableTrap.release.release()
            await disableTask.value
            #expect(await racePolicyTrap.arrived.wait(timeout: .seconds(2)))
            await racePolicyTrap.release.release()
            #expect(await relayFailureTrap.arrived.wait(timeout: .seconds(2)))
            await relayFailureTrap.release.release()
            #expect(await relayRoute1.shutdownCount >= 1)

            // Restore [lan, relay], then let LAN fail with .localNetworkDenied.
            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()
            await lanGate.release()

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }
            #expect(await relayRoute2.openCount == 1)
            #expect(!(await events.states.contains(.localNetworkDenied)))

            await client.stop()
            await run.value
        }
    }

    @Test func policyCancelledBufferedSuccessAndHigherEntryAreDiscardedEvenIfRestored() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: ["overview"]
        )

        // Part A: Relay completes and buffers .success while race consumer is paused in .policyChanged,
        // then Relay is disabled (closing relay1) and restored before consumer resumes. Closed relay1 must be
        // discarded and replaced by fresh relay2 rather than published as connected.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lanGate = AsyncGate()
            let lanOpened = AsyncGate()
            let relay1Gate = AsyncGate()
            let relay1Opened = AsyncGate()
            let lanRoute1 = ScriptedNoiseRoute(
                mode: .gatedFailOpen(lanGate, RouteFailure(state: .localNetworkDenied)),
                onOpen: { await lanOpened.release() }
            )
            let lanRoute2 = ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
            let relayRoute1 = ScriptedNoiseRoute(
                mode: .gatedConnect(relay1Gate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
                onOpen: { await relay1Opened.release() }
            )
            let relayRoute2 = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let lanCalls = OSAllocatedUnfairLock(initialState: 0)
            let relayCalls = OSAllocatedUnfairLock(initialState: 0)
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    if target.kind == .lan {
                        let n = lanCalls.withLock { $0 += 1; return $0 }
                        return n == 1 ? lanRoute1 : lanRoute2
                    }
                    let n = relayCalls.withLock { $0 += 1; return $0 }
                    return n == 1 ? relayRoute1 : relayRoute2
                },
                directBudget: 5,
                directRelayHeadStart: 0.04,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer {
                run.cancel()
                Task {
                    await lanGate.release()
                    await relay1Gate.release()
                    await plans.releaseAll()
                }
            }

            #expect(await lanOpened.wait(timeout: .seconds(2)))
            #expect(await relay1Opened.wait(timeout: .seconds(2)))

            // Pause the race consumer inside case .policyChanged.
            let notifyHoldTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            let raceHoldTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            let holdNotify = Task { await client.notifyPolicyChanged() }
            #expect(await notifyHoldTrap.arrived.wait(timeout: .seconds(2)))
            await notifyHoldTrap.release.release()
            await holdNotify.value
            #expect(await raceHoldTrap.arrived.wait(timeout: .seconds(2)))

            // Let relay1 finish its handshake and buffer .completed(.success) while still in activeDials.
            await relay1Gate.release()
            await waitUntil { await relayRoute1.receivedRequests.contains(.hello(.ios())) }
            try await Task.sleep(for: .milliseconds(25))

            // Disable Relay (closing relay1's socket and recording its policy-cancelled ID), then restore [lan, relay].
            await plans.set(RoutePlan(targets: [lanTarget]))
            await client.notifyPolicyChanged()
            #expect(await relayRoute1.closeCount >= 1)

            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()

            // Resume the race consumer and let LAN fail denied: closed relay1 must be discarded and relay2 must connect.
            await raceHoldTrap.release.release()
            await lanGate.release()

            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                let r2Opens = await relayRoute2.openCount
                return state == .connected && route == .relay && r2Opens == 1
            }
            #expect(await relayRoute1.shutdownCount >= 1)
            #expect(await relayRoute2.closeCount == 0)
            let reply = try await client.request { .overview(.init(id: $0)) }
            #expect(reply != .null)

            await client.stop()
            await run.value
        }

        // Part B: Lower-priority Relay buffers .success first while higher-priority LAN is paused;
        // LAN is then disabled (closing lan1) and restored before consumer resumes. Relay must win without
        // passing the closed lan1 into pendingHigher.
        do {
            let plans = ControlledPlanProvider(RoutePlan(targets: [lanTarget, relayTarget]))
            let lan1Gate = AsyncGate()
            let lan1Opened = AsyncGate()
            let relay1Gate = AsyncGate()
            let relay1Opened = AsyncGate()
            let lanRoute1 = ScriptedNoiseRoute(
                mode: .gatedConnect(lan1Gate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
                onOpen: { await lan1Opened.release() }
            )
            let relayRoute1 = ScriptedNoiseRoute(
                mode: .gatedConnect(relay1Gate, hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false),
                onOpen: { await relay1Opened.release() }
            )
            let events = PlanTestEvents()

            let client = HostClient(
                planProvider: { await plans.fetch() },
                routeFactory: { target in
                    target.kind == .lan ? lanRoute1 : relayRoute1
                },
                directBudget: 5,
                directRelayHeadStart: 0.04,
                higherProbeIntervals: [60],
                reconnectDelay: { _, _ in 60 }
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) {
                    await events.receive($0)
                }
            }
            defer {
                run.cancel()
                Task {
                    await lan1Gate.release()
                    await relay1Gate.release()
                    await plans.releaseAll()
                }
            }

            #expect(await lan1Opened.wait(timeout: .seconds(2)))
            #expect(await relay1Opened.wait(timeout: .seconds(2)))

            // Pause the race consumer inside case .policyChanged.
            let notifyHoldTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            let raceHoldTrap = await plans.holdNextLookup(returning: RoutePlan(targets: [lanTarget, relayTarget]))
            let holdNotify = Task { await client.notifyPolicyChanged() }
            #expect(await notifyHoldTrap.arrived.wait(timeout: .seconds(2)))
            await notifyHoldTrap.release.release()
            await holdNotify.value
            #expect(await raceHoldTrap.arrived.wait(timeout: .seconds(2)))

            // Buffer relay1 .success first, then let lan1 complete and buffer .success too, then disable and restore LAN.
            await relay1Gate.release()
            await waitUntil { await relayRoute1.receivedRequests.contains(.hello(.ios())) }
            try await Task.sleep(for: .milliseconds(25))
            await lan1Gate.release()
            await waitUntil { await lanRoute1.receivedRequests.contains(.hello(.ios())) }
            try await Task.sleep(for: .milliseconds(25))

            await plans.set(RoutePlan(targets: [relayTarget]))
            await client.notifyPolicyChanged()
            #expect(await lanRoute1.closeCount >= 1)

            await plans.set(RoutePlan(targets: [lanTarget, relayTarget]))
            await client.notifyPolicyChanged()

            // Resume consumer: relay1 wins cleanly; closed lan1 is disposed and must not switch away from relay1.
            await raceHoldTrap.release.release()
            await waitUntil {
                let state = await events.states.last
                let route = await events.currentRoute
                return state == .connected && route == .relay
            }
            try await Task.sleep(for: .milliseconds(60))

            #expect(await lanRoute1.shutdownCount >= 1)
            #expect(await relayRoute1.closeCleanlyCount == 0, "closed policy-cancelled LAN must not enter pendingHigher and switch off Relay")
            #expect(await relayRoute1.closeCount == 0)
            #expect(await events.switches.isEmpty)
            let reply = try await client.request { .overview(.init(id: $0)) }
            #expect(reply != .null)

            await client.stop()
            await run.value
        }
    }
}
