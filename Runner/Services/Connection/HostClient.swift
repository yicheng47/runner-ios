import CryptoKit
import Foundation
import OSLog

struct EchoLatency {
    private var pending: [String: ContinuousClock.Instant] = [:]
    private var samples: [Int] = []
    private var lastReport: ContinuousClock.Instant?
    private var hasNewSamples = false
    var sampleCount: Int { samples.count }
    var median: Int? { samples.isEmpty ? nil : samples.sorted()[(samples.count - 1) / 2] }

    mutating func input(_ session: String, at now: ContinuousClock.Instant) {
        if pending[session] == nil { pending[session] = now }
    }
    mutating func output(_ session: String, at now: ContinuousClock.Instant) {
        guard let began = pending.removeValue(forKey: session) else { return }
        if samples.count == 5 { samples.removeFirst() }
        samples.append(HostClient.milliseconds(from: began, to: now))
        hasNewSamples = true
    }
    mutating func forget(_ session: String) { pending.removeValue(forKey: session) }
    mutating func report(at now: ContinuousClock.Instant) -> (milliseconds: Int, samples: Int)? {
        guard hasNewSamples, let median, lastReport.map({ $0.duration(to: now) >= .seconds(60) }) ?? true else { return nil }
        lastReport = now; hasNewSamples = false
        return (median, sampleCount)
    }
}

enum DialTarget: Equatable, Hashable, Sendable {
    case lan(DirectEndpoint)
    case tailscale(DirectEndpoint)
    case relay(url: URL, hostID: String, credential: String)
    case custom(RouteKind)

    var kind: RouteKind {
        switch self {
        case .lan: .lan
        case .tailscale: .tailscale
        case .relay: .relay
        case .custom(let kind): kind
        }
    }

    var directEndpoint: DirectEndpoint? {
        switch self {
        case .lan(let endpoint), .tailscale(let endpoint): endpoint
        case .relay, .custom: nil
        }
    }

    var isDirect: Bool {
        kind != .relay
    }
}

struct RoutePlan: Equatable, Sendable {
    var targets: [DialTarget]

    init(targets: [DialTarget]) {
        self.targets = targets
    }

    func allows(_ target: DialTarget) -> Bool {
        targets.contains(target)
    }

    func higherTargets(than current: DialTarget) -> [DialTarget] {
        guard let index = targets.firstIndex(of: current) else { return targets }
        return index > 0 ? Array(targets.prefix(index)) : []
    }
}

protocol PhotoChannel: Sendable {
    func submit(on generation: UInt64, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> Task<JSONValue, Error>
}

protocol CompanionConnection: PhotoChannel {
    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String,
             deliver: @escaping @Sendable (HostEvent) async -> Void) async
    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue
    func submit(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error>
    func submitScroll(_ scroll: ScrollDispatch, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error>
    func probe() async
    func probeActiveRoute(_ route: RouteKind, timeout: Double) async -> DirectProbeResult?
    func notifyPolicyChanged() async
    func stop(detaching: [String]) async
    func stop(detaching: [String], cleanClose: Bool) async
}

extension CompanionConnection {
    func submit(on generation: UInt64, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> Task<JSONValue, Error> {
        throw RouteFailure(state: .disconnected)
    }
    func submitScroll(_ scroll: ScrollDispatch, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        guard scroll.isCurrent else { return Task { .null } }
        return await submit(make)
    }
    func probe() async {}
    func probeActiveRoute(_ route: RouteKind, timeout: Double) async -> DirectProbeResult? { nil }
    func notifyPolicyChanged() async {}
    func stop(detaching: [String], cleanClose: Bool) async {
        await stop(detaching: detaching)
    }
}

enum HostEvent: Sendable {
    case state(ConnectionState)
    case route(RouteKind?, DirectEndpoint? = nil)
    case routeSwitching
    case routeSwitched(RouteKind, DirectEndpoint?, Companion.Welcome)
    case paired(PairedComputer, Companion.Welcome?)
    case latency(Int)
    case message(Companion.HostMessage, AppliedMessage)
}

actor AppliedMessage {
    private var continuation: CheckedContinuation<Void, Never>?
    private var done = false
    private let onApplied: (@Sendable () -> Void)?
    init(onApplied: (@Sendable () -> Void)? = nil) { self.onApplied = onApplied }
    var isApplied: Bool { done }
    func wait() async {
        if done { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func applied() {
        guard !done else { return }
        done = true
        continuation?.resume()
        continuation = nil
        onApplied?()
    }
}

extension CompanionConnection {
    func stop() async { await stop(detaching: []) }
    func submit(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        do { let value = try await request(make); return Task { value } }
        catch { return Task { throw error } }
    }
}

actor HostClient: CompanionConnection {
    private static let logger = Logger(subsystem: "com.wycstudios.runner.ios", category: "remote")
    private static let maxPendingPings = 8
    static let defaultDirectBudget: Double = 2
    static let defaultTailscaleBudget: Double = 3
    static let defaultDirectRelayHeadStart: Double = 0.5
    static let defaultHigherProbeIntervals: [Double] = [30, 60, 120]

    static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: end).components
        return max(0, Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
    }

    static func defaultRouteFactory(_ target: DialTarget) -> any ChannelRoute {
        switch target {
        case .lan(let endpoint), .tailscale(let endpoint):
            DirectRoute(endpoint: endpoint)
        case .relay(let url, let hostID, let credential):
            RelayRoute(url: url, host: hostID, credential: credential)
        case .custom:
            DirectRoute(endpoint: DirectEndpoint(address: "", port: 0))
        }
    }

    struct PairingEntropy: Sendable { var privateKey: Data; var sid: Data; var scalar: Data; var ephemeral: Data }

    private enum RaceEvent: Sendable {
        case completed(index: Int, target: DialTarget, route: any ChannelRoute, result: Result<EstablishedRoute, RouteFailure>)
        case headStartElapsed
        case policyChanged
    }

    private final class RaceEventChannel: @unchecked Sendable {
        private struct State {
            var buffer: [RaceEvent] = []
            var waiter: CheckedContinuation<RaceEvent?, Never>?
            var finished = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        @discardableResult
        func yield(_ event: RaceEvent) -> Bool {
            enum Action { case delivered(CheckedContinuation<RaceEvent?, Never>), buffered, terminated }
            let action: Action = state.withLock { state in
                guard !state.finished else { return .terminated }
                if let waiter = state.waiter {
                    state.waiter = nil
                    return .delivered(waiter)
                }
                state.buffer.append(event)
                return .buffered
            }
            switch action {
            case .delivered(let waiter):
                waiter.resume(returning: event)
                return true
            case .buffered:
                return true
            case .terminated:
                return false
            }
        }

        @discardableResult
        func finish() -> [RaceEvent] {
            let (waiter, leftover): (CheckedContinuation<RaceEvent?, Never>?, [RaceEvent]) = state.withLock { state in
                guard !state.finished else { return (nil, []) }
                state.finished = true
                let pending = state.waiter
                state.waiter = nil
                let remaining = state.buffer
                state.buffer.removeAll()
                return (pending, remaining)
            }
            waiter?.resume(returning: nil)
            return leftover
        }

        func next() async -> RaceEvent? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    enum Immediate { case value(RaceEvent?), wait }
                    let immediate: Immediate = state.withLock { state in
                        if Task.isCancelled {
                            return .value(nil)
                        }
                        if !state.buffer.isEmpty {
                            return .value(state.buffer.removeFirst())
                        }
                        if state.finished {
                            return .value(nil)
                        }
                        state.waiter = continuation
                        return .wait
                    }
                    if case .value(let event) = immediate {
                        continuation.resume(returning: event)
                    }
                }
            } onCancel: {
                let waiter: CheckedContinuation<RaceEvent?, Never>? = state.withLock { state in
                    let pending = state.waiter
                    state.waiter = nil
                    return pending
                }
                waiter?.resume(returning: nil)
            }
        }
    }

    private struct RunningDial: Sendable {
        let id: UUID
        let target: DialTarget
        let route: any ChannelRoute
        let task: Task<Void, Never>
    }

    private struct PendingHigherRace: Sendable {
        let winnerIndex: Int
        let channel: RaceEventChannel
        let remaining: [Int: RunningDial]
    }

    private struct EstablishedRoute: Sendable {
        var target: DialTarget
        var route: any ChannelRoute
        var channel: SecureChannel
        var welcome: Companion.Welcome
        var welcomeReceipt: Records.Receipt?
        var paired: PairedComputer?
        var pendingHigher: PendingHigherRace? = nil
    }

    private enum LoopTermination: Sendable {
        case switched(EstablishedRoute)
        case routeDisabled(skipRoute: RouteKind?, localInitiated: Bool)
        case paused
        case stopped
        case failed(RouteFailure)
    }

    private enum DialPlanOutcome: Sendable {
        case connected(EstablishedRoute)
        case replan
        case empty
        case failed(RouteFailure, shouldRetry: Bool, directOfflineEligible: Bool = false)
    }

    private let entropy: PairingEntropy?
    private let singleRoute: (any ChannelRoute)?
    private let planProvider: @Sendable () async -> RoutePlan
    private let routeFactory: @Sendable (DialTarget) -> any ChannelRoute
    private let requestTimeout: Double
    private let livenessTimeout: Double
    private let pingInterval: Double
    private let probeTimeout: Double
    private let directBudget: Double
    private let tailscaleBudget: Double
    private let directRelayHeadStart: Double
    private let higherProbeIntervals: [Double]
    private let reconnectDelay: @Sendable (Int, TimeInterval?) -> TimeInterval

    private var activeRoute: (any ChannelRoute)?
    private var activeTarget: DialTarget?
    private var activeDials: [UUID: (target: DialTarget, route: any ChannelRoute, cancel: @Sendable () -> Void)] = [:]
    private var policyCancelledDials: Set<UUID> = []
    private var activeRaceChannel: RaceEventChannel?
    private var inFlightHigherDials: [Int: RunningDial] = [:]
    private var inFlightHigherChannel: RaceEventChannel?
    private var policyEpoch: UInt64 = 0
    private var cachedRelayRoute: (target: DialTarget, route: any ChannelRoute)?
    private var currentPairing: PairedComputer?
    private var currentFingerprint: String = ""
    private var immediateReconnectAfterProbe = false

    private var channel: SecureChannel?
    private var generation: UInt64 = 0
    private var runSequence: UInt64 = 0
    private var nextID: UInt64 = 1
    private var features: Set<String> = []
    private var ready = false
    private var stopped = false
    private var paused = false
    private var pending: [UInt64: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var timeouts: [UInt64: Task<Void, Never>] = [:]
    private struct QueuedScroll {
        let id: UInt64
        let dispatch: ScrollDispatch
    }
    private var outgoing: [(bytes: Data, pingID: UInt64?, scroll: QueuedScroll?)] = []
    private var sendingScroll: QueuedScroll?
    private var queuedBytes = 0
    private var sendingMessage = false
    private var sendingPingID: UInt64?
    private var writer: (id: UInt64, task: Task<Void, Never>)?
    private var flushingDetach = false
    private var detachProgressWaiter: CheckedContinuation<Void, Never>?
    private var channelProgress: UInt64 = 0
    private var nextWriter: UInt64 = 0
    private enum Delivery: Sendable {
        case event(HostEvent)
        case reply(AsyncThrowingStream<JSONValue, Error>.Continuation, Result<JSONValue, Error>)
    }
    private var pendingDeliveries: [Delivery] = []
    private var deliveryTask: Task<Void, Never>?
    private var livenessDeadline: Task<Void, Never>?
    private var livenessToken: UInt64 = 0
    private var pingTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var higherProbeTimer: Task<Void, Never>?
    private var higherProbeTask: Task<Void, Never>?
    private var higherProbeSequence: UInt64 = 0
    private var higherProbeRoute: (any ChannelRoute)?
    private var higherProbeIndex = 0
    private var consecutiveDirectDialFailures = 0
    private var offlineRetrying = false
    private var dialRoundToken: UInt64 = 0
    private var inDialPlan = false
    private var pendingImmediateRetryToken: UInt64?
    private var backoffSleep: Task<Void, Error>?
    private var retryDeadline: ContinuousClock.Instant?
    private var relayRetryDeadline: ContinuousClock.Instant?
    private var wakeBackoff = false
    private var pendingPings: [(id: UInt64, sentAt: ContinuousClock.Instant)] = []
    private var activeRouteProbeWaiters: [UInt64: ActiveRouteProbeWaiter] = [:]
    private var fallbackPingSequence: UInt64 = 0
    private var latestFallbackPongSequence: UInt64 = 0
    private var echoLogDeadline: Task<Void, Never>?
    private(set) var echo = EchoLatency()
    var queuedMessageCount: Int { outgoing.count }
    private var retirement: RouteFailure?
    private var pendingSwitch: EstablishedRoute?
    private var pendingRouteClose: Task<Void, Never>?
    private var closingRoute: (any ChannelRoute)?
    private var localRouteDisabledSkip: RouteKind??
    #if DEBUG
    private var writeObserver: (blocked: Bool, action: @Sendable () async -> Void)?
    func observeNextWrite(blocked: Bool, _ observe: @escaping @Sendable () async -> Void) { writeObserver = (blocked, observe) }
    var hasPendingChannelOutgoingMessage: Bool { channel?.hasOutgoingMessage == true }
    #endif

    init(
        route: any ChannelRoute,
        routeKind: RouteKind = .relay,
        pairingEntropy: PairingEntropy? = nil,
        requestTimeout: Double = 20,
        livenessTimeout: Double = 15,
        pingInterval: Double = 5,
        probeTimeout: Double = 2,
        directBudget: Double = HostClient.defaultDirectBudget,
        tailscaleBudget: Double = HostClient.defaultTailscaleBudget,
        directRelayHeadStart: Double = HostClient.defaultDirectRelayHeadStart,
        higherProbeIntervals: [Double] = HostClient.defaultHigherProbeIntervals,
        reconnectDelay: @escaping @Sendable (Int, TimeInterval?) -> TimeInterval = HostClient.reconnectDelay
    ) {
        self.singleRoute = route
        self.planProvider = { RoutePlan(targets: [.custom(routeKind)]) }
        self.routeFactory = { _ in route }
        self.entropy = pairingEntropy
        self.requestTimeout = requestTimeout
        self.livenessTimeout = livenessTimeout
        self.pingInterval = pingInterval
        self.probeTimeout = probeTimeout
        self.directBudget = directBudget
        self.tailscaleBudget = tailscaleBudget
        self.directRelayHeadStart = max(0, directRelayHeadStart)
        self.higherProbeIntervals = higherProbeIntervals.isEmpty ? Self.defaultHigherProbeIntervals : higherProbeIntervals
        self.reconnectDelay = reconnectDelay
    }

    init(
        planProvider: @escaping @Sendable () async -> RoutePlan,
        routeFactory: @escaping @Sendable (DialTarget) -> any ChannelRoute = HostClient.defaultRouteFactory,
        pairingEntropy: PairingEntropy? = nil,
        requestTimeout: Double = 20,
        livenessTimeout: Double = 15,
        pingInterval: Double = 5,
        probeTimeout: Double = 2,
        directBudget: Double = HostClient.defaultDirectBudget,
        tailscaleBudget: Double = HostClient.defaultTailscaleBudget,
        directRelayHeadStart: Double = HostClient.defaultDirectRelayHeadStart,
        higherProbeIntervals: [Double] = HostClient.defaultHigherProbeIntervals,
        reconnectDelay: @escaping @Sendable (Int, TimeInterval?) -> TimeInterval = HostClient.reconnectDelay
    ) {
        self.singleRoute = nil
        self.planProvider = planProvider
        self.routeFactory = routeFactory
        self.entropy = pairingEntropy
        self.requestTimeout = requestTimeout
        self.livenessTimeout = livenessTimeout
        self.pingInterval = pingInterval
        self.probeTimeout = probeTimeout
        self.directBudget = directBudget
        self.tailscaleBudget = tailscaleBudget
        self.directRelayHeadStart = max(0, directRelayHeadStart)
        self.higherProbeIntervals = higherProbeIntervals.isEmpty ? Self.defaultHigherProbeIntervals : higherProbeIntervals
        self.reconnectDelay = reconnectDelay
    }

    private func budget(for target: DialTarget) -> Double {
        switch target.kind {
        case .lan: directBudget
        case .tailscale: tailscaleBudget
        case .relay: 20
        }
    }

    private func resetDirectRetries() {
        consecutiveDirectDialFailures = 0
        offlineRetrying = false
        pendingImmediateRetryToken = nil
    }

    func run(secret initialSecret: PairingSecret?, pairing initialPairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        resetDirectRetries()
        defer { resetDirectRetries() }
        runSequence &+= 1
        stopped = false
        paused = false
        retryDeadline = nil
        relayRetryDeadline = nil
        currentPairing = initialSecret == nil ? initialPairing : nil
        currentFingerprint = fingerprint
        var secret = initialSecret
        var pairing = initialPairing
        var attempt = 0
        var localNetworkDenied = false
        var skipNextRoute: RouteKind?
        var prepared: EstablishedRoute?

        runLoop: while !stopped && !Task.isCancelled {
            let isRouteSwitch = prepared != nil
            let established: EstablishedRoute
            if let incoming = prepared {
                prepared = nil
                established = incoming
            } else {
                resetChannel()
                retirement = nil
                localRouteDisabledSkip = nil
                if !paused && !localNetworkDenied && !offlineRetrying {
                    await drainDeliveries()
                    let firstAttempt = attempt == 0 && consecutiveDirectDialFailures == 0
                    await deliver(.state(firstAttempt ? .connecting : .reconnecting))
                }
                guard !stopped, !Task.isCancelled else { break runLoop }

                let skip = skipNextRoute
                skipNextRoute = nil

                dialRoundToken &+= 1
                inDialPlan = true
                let dialOutcome = await dialPlan(
                    skipRoute: skip,
                    secret: secret,
                    pairing: pairing,
                    name: name,
                    fingerprint: fingerprint
                )
                inDialPlan = false
                let postDialEpoch = policyEpoch
                let retryRequested = pendingImmediateRetryToken == dialRoundToken
                pendingImmediateRetryToken = nil
                switch dialOutcome {
                case .connected(let route):
                    resetDirectRetries()
                    established = route
                case .replan:
                    resetDirectRetries()
                    attempt = 0
                    continue runLoop
                case .empty:
                    guard !stopped, !Task.isCancelled else { break runLoop }
                    if !paused {
                        localNetworkDenied = false
                        await drainDeliveries()
                        await deliver(.route(nil))
                        await deliver(.state(.offline))
                    }
                    break runLoop
                case .failed(let failure, let shouldRetry, let directOfflineEligible):
                    guard !stopped, !Task.isCancelled else { break runLoop }
                    if paused {
                        if !shouldRetry && (failure.state == .offline || failure.state == .signedOut || failure.state == .unknownDevice || failure.state == .notFound || failure.state == .localNetworkDenied) {
                            if failure.state != .offline {
                                paused = false
                                localNetworkDenied = (failure.state == .localNetworkDenied)
                                await drainDeliveries()
                                await deliver(.state(failure.state))
                            }
                            break runLoop
                        }
                        let shouldContinue = await waitBackoff(attempt: &attempt, retryAfter: failure.retryAfter, sinceEpoch: postDialEpoch)
                        if !shouldContinue { break runLoop }
                        continue runLoop
                    }
                    let alreadyDenied = localNetworkDenied && failure.state == .localNetworkDenied
                    localNetworkDenied = (failure.state == .localNetworkDenied)
                    let wasOffline = offlineRetrying
                    if directOfflineEligible {
                        consecutiveDirectDialFailures += 1
                        offlineRetrying = consecutiveDirectDialFailures >= 2
                    } else {
                        resetDirectRetries()
                    }
                    if !alreadyDenied && !(wasOffline && offlineRetrying) {
                        let state = offlineRetrying ? ConnectionState.offline : failure.state
                        await drainDeliveries()
                        await deliver(.route(nil))
                        await deliver(.state(state))
                    }
                    if secret != nil || !shouldRetry { break runLoop }
                    if directOfflineEligible && retryRequested { continue runLoop }
                    let shouldContinue = await waitBackoff(attempt: &attempt, retryAfter: failure.retryAfter, sinceEpoch: postDialEpoch)
                    if !shouldContinue { break runLoop }
                    continue runLoop
                }
            }

            guard !stopped, !Task.isCancelled else {
                await disposePendingHigher(established.pendingHigher)
                await disposeRoute(established.route, target: established.target)
                break runLoop
            }

            // Re-check policy before installing a freshly dialed or switched route so a concurrent
            // disable or sign-out (including an empty remaining plan) never publishes a disallowed route.
            guard let livePlan = await currentPlan() else {
                await disposePendingHigher(established.pendingHigher)
                await disposeRoute(established.route, target: established.target)
                break runLoop
            }
            if !livePlan.allows(established.target) {
                await disposePendingHigher(established.pendingHigher)
                await disposeRoute(established.route, target: established.target)
                if livePlan.targets.isEmpty {
                    if !paused {
                        await drainDeliveries()
                        await deliver(.route(nil))
                        await deliver(.state(.offline))
                    }
                    break runLoop
                }
                attempt = 0
                continue runLoop
            }

            resetChannel()
            retirement = nil
            localRouteDisabledSkip = nil
            immediateReconnectAfterProbe = false
            paused = false
            localNetworkDenied = false
            let token = generation
            activeRoute = established.route
            activeTarget = established.target
            channel = established.channel
            var welcome = established.welcome
            welcome.channelGeneration = token
            features = Set(welcome.features)
            ready = true
            attempt = 0
            retryDeadline = nil
            if !established.target.isDirect {
                relayRetryDeadline = nil
            }
            higherProbeIndex = 0

            if let newlyPaired = established.paired {
                pairing = newlyPaired
                currentPairing = newlyPaired
                secret = nil
                enqueueDelivery(.event(.paired(newlyPaired, established.welcome)), deliver: deliver)
            }

            if isRouteSwitch {
                if let receipt = established.welcomeReceipt {
                    try? creditHandled(receipt, token: token)
                }
                enqueueDelivery(.event(.routeSwitched(established.target.kind, established.target.directEndpoint, welcome)), deliver: deliver)
            } else {
                enqueueDelivery(.event(.route(established.target.kind, established.target.directEndpoint)), deliver: deliver)
                enqueueDelivery(.event(.state(.connected)), deliver: deliver)
                if let receipt = established.welcomeReceipt {
                    let applied = AppliedMessage { [weak self] in
                        Task { try? await self?.creditHandled(receipt, token: token) }
                    }
                    enqueueDelivery(.event(.message(.welcome(welcome), applied)), deliver: deliver)
                }
            }

            startLiveness(token, deliver: deliver)
            let higherTargets = livePlan.higherTargets(than: established.target)
            if let pendingHigher = established.pendingHigher {
                if !higherTargets.isEmpty {
                    attachPendingHigherWatch(pendingHigher, token: token, currentTarget: established.target)
                } else {
                    await disposePendingHigher(pendingHigher)
                }
            } else if !higherTargets.isEmpty {
                scheduleHigherRouteProbeIfNeeded(token: token, immediate: false, higherTargets: higherTargets)
            }

            let outcome = await runConnectedLoop(
                token: token,
                route: established.route,
                target: established.target,
                deliver: deliver
            )

            switch outcome {
            case .switched(let nextRoute):
                // #1263 Step 1: pause terminal input while the old route finishes closing cleanly
                // (so the host parks streams in LingerStore and releases control) BEFORE activating the new route.
                let writing = resetChannel()
                await writing?.value
                await drainDeliveries()
                await deliver(.routeSwitching)
                await finishPendingClose(fallback: established.route, clean: true)
                await disposeIfNotCached(established.route, target: established.target)
                await drainDeliveries()
                guard !stopped, !Task.isCancelled else {
                    await disposePendingHigher(nextRoute.pendingHigher)
                    await disposeRoute(nextRoute.route, target: nextRoute.target)
                    break runLoop
                }
                prepared = nextRoute
                continue runLoop

            case .routeDisabled(let skip, let localInitiated):
                let writing = resetChannel()
                await writing?.value
                await drainDeliveries()
                if localInitiated {
                    await deliver(.state(.reconnecting))
                }
                await finishPendingClose(fallback: established.route, clean: localInitiated)
                await disposeIfNotCached(established.route, target: established.target)
                await drainDeliveries()
                guard !stopped, !Task.isCancelled else { break runLoop }
                skipNextRoute = skip
                attempt = 0
                continue runLoop

            case .paused:
                let writing = resetChannel()
                await established.route.close()
                await disposeIfNotCached(established.route, target: established.target)
                await writing?.value
                await drainDeliveries()
                guard !stopped, !Task.isCancelled else { break runLoop }
                guard let planNow = await currentPlan() else { break runLoop }
                let planEpoch = policyEpoch
                if planNow.targets.isEmpty {
                    await deliver(.route(nil))
                    await deliver(.state(.offline))
                    break runLoop
                }
                paused = true
                await deliver(.route(nil))
                await deliver(.state(.paused))
                attempt = 0
                let shouldContinue = await waitBackoff(attempt: &attempt, retryAfter: nil, sinceEpoch: planEpoch)
                if !shouldContinue { break runLoop }
                continue runLoop

            case .stopped:
                break runLoop

            case .failed(let rawFailure):
                let reconnectImmediately = immediateReconnectAfterProbe
                immediateReconnectAfterProbe = false
                let writing = resetChannel()
                await established.route.close()
                await disposeIfNotCached(established.route, target: established.target)
                await writing?.value
                await drainDeliveries()
                guard !stopped, !Task.isCancelled else { break runLoop }
                if !established.target.isDirect {
                    recordRelayRetryAfter(rawFailure.retryAfter)
                }
                guard let planNow = await currentPlan() else { break runLoop }
                let planEpoch = policyEpoch
                if planNow.targets.isEmpty {
                    await deliver(.route(nil))
                    await deliver(.state(.offline))
                    break runLoop
                }
                let hasOtherRoute = planNow.targets.contains(where: { $0 != established.target })
                let hasDirectNow = planNow.targets.contains(where: \.isDirect)
                let failure: RouteFailure
                if established.target.isDirect {
                    // Direct route drops stay neutral: never classify as revoked/unpaired.
                    failure = (established.target.kind == .lan && rawFailure.state == .localNetworkDenied)
                        ? rawFailure
                        : RouteFailure(state: .reconnecting)
                } else {
                    failure = rawFailure
                }
                let isRecoverableRelayDrop = !established.target.isDirect
                    && (failure.state == .reconnecting || failure.state == .offline || failure.state == .notFound || failure.state == .signedOut || failure.state == .tooManyChannels)
                if hasOtherRoute && (established.target.isDirect || isRecoverableRelayDrop) {
                    // Immediately fail over to the remaining route without backoff delay.
                    skipNextRoute = established.target.kind
                    attempt = 0
                    continue runLoop
                }
                let reportedFailure: RouteFailure = if hasDirectNow && isRecoverableRelayDrop {
                    RouteFailure(state: .reconnecting, retryAfter: nil)
                } else {
                    failure
                }
                await deliver(.route(nil))
                await deliver(.state(reportedFailure.state))
                if secret != nil || !reportedFailure.state.retries { break runLoop }
                let canImmediateProbeReconnect = reconnectImmediately
                    && reportedFailure.state == .reconnecting
                    && (established.target.isDirect || remainingRelayRetryAfter() == nil)
                if canImmediateProbeReconnect {
                    attempt = 0
                    continue runLoop
                }
                let shouldContinue = await waitBackoff(attempt: &attempt, retryAfter: reportedFailure.retryAfter, sinceEpoch: planEpoch)
                if !shouldContinue { break runLoop }
            }
        }

        if !stopped {
            let activeToShutdown = activeRoute
            let writing = resetChannel()
            retryDeadline = nil
            relayRetryDeadline = nil
            pendingRouteClose?.cancel()
            pendingRouteClose = nil
            if let closing = closingRoute {
                closingRoute = nil
                await closing.shutdown()
            }
            if let stray = pendingSwitch {
                pendingSwitch = nil
                await disposePendingHigher(stray.pendingHigher)
                await disposeRoute(stray.route, target: stray.target)
            }
            await activeToShutdown?.shutdown()
            await shutdownAllRoutes()
            await writing?.value
            await drainDeliveries()
        }
    }

    private func runConnectedLoop(
        token: UInt64,
        route: any ChannelRoute,
        target: DialTarget,
        deliver: @escaping @Sendable (HostEvent) async -> Void
    ) async -> LoopTermination {
        do {
            while (!stopped || flushingDetach) && !Task.isCancelled {
                let frame = try await route.receive()
                guard token == generation, (!stopped || flushingDetach), !Task.isCancelled else {
                    throw RouteFailure(state: .reconnecting)
                }
                if flushingDetach {
                    _ = try channel!.receive(frame)
                    channelProgress += 1
                    wakeDetachFlush()
                    continue
                }
                resetLiveness(token)
                let event = try channel!.receive(frame)
                channelProgress += 1
                if case .message(let received) = event, let received {
                    let message = try JSONDecoder().decode(Companion.HostMessage.self, from: received.data)
                    if case .output(let output) = message {
                        echo.output(output.session, at: .now)
                        reportEcho()
                    } else if case .closed(let closed) = message {
                        echo.forget(closed.session)
                    }
                    switch message {
                    case .closing(let closing):
                        try? creditHandled(received.receipt, token: token)
                        switch closing.reason.effective {
                        case .paused:
                            return .paused
                        case .routeDisabled:
                            return .routeDisabled(skipRoute: target.kind, localInitiated: false)
                        case .unknown:
                            break
                        }
                    case .result(let result):
                        if let reply = takePending(result.id) {
                            enqueueDelivery(.reply(reply, .success(result.result)), deliver: deliver)
                        }
                        try creditHandled(received.receipt, token: token)
                    case .error(let error):
                        if error.code.effective == .unsupportedVersion { throw RouteFailure(state: .unsupportedVersion) }
                        if let id = error.id, let reply = takePending(id) {
                            let failure = ServiceFailure(code: error.code.rawValue, message: error.message)
                            enqueueDelivery(.reply(reply, .failure(failure)), deliver: deliver)
                        }
                        try creditHandled(received.receipt, token: token)
                    case .pong(let pong):
                        let probeWaiter = activeRouteProbeWaiters.removeValue(forKey: pong.id)
                        if let began = takePing(pong.id) {
                            let ms = Self.milliseconds(from: began, to: .now)
                            probeWaiter?.resolve(.reachable(milliseconds: ms))
                            enqueueDelivery(.event(.latency(ms)), deliver: deliver)
                        } else if let probeWaiter {
                            probeWaiter.resolve(.reachable(milliseconds: Self.milliseconds(from: probeWaiter.sentAt, to: .now)))
                        }
                        try creditHandled(received.receipt, token: token)
                    default:
                        let applied = AppliedMessage { [weak self] in
                            Task { try? await self?.creditHandled(received.receipt, token: token) }
                        }
                        enqueueDelivery(.event(.message(message, applied)), deliver: deliver)
                    }
                }
                wakeWriter(token)
            }
            if stopped {
                return .stopped
            }
            if let switched = pendingSwitch {
                pendingSwitch = nil
                return .switched(switched)
            }
            if let skip = localRouteDisabledSkip {
                localRouteDisabledSkip = nil
                return .routeDisabled(skipRoute: skip, localInitiated: true)
            }
            return .failed(RouteFailure(state: .disconnected))
        } catch {
            if flushingDetach {
                endDetachFlush()
            }
            if stopped {
                return .stopped
            }
            if let switched = pendingSwitch {
                pendingSwitch = nil
                return .switched(switched)
            }
            if let skip = localRouteDisabledSkip {
                localRouteDisabledSkip = nil
                return .routeDisabled(skipRoute: skip, localInitiated: true)
            }
            return .failed(retirement ?? Self.failure(error))
        }
    }

    private func recordRelayRetryAfter(_ retryAfter: TimeInterval?) {
        guard let retryAfter, retryAfter > 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(retryAfter))
        if relayRetryDeadline.map({ deadline > $0 }) ?? true {
            relayRetryDeadline = deadline
        }
    }

    private func remainingRelayRetryAfter() -> TimeInterval? {
        guard let deadline = relayRetryDeadline, ContinuousClock.now < deadline else { return nil }
        return Self.remainingSeconds(until: deadline)
    }

    private func filteredTargets(from plan: RoutePlan, skipRoute: RouteKind?) -> [DialTarget] {
        var targets = plan.targets
        if let skipped = skipRoute, targets.contains(where: { $0.kind != skipped }) {
            targets.removeAll { $0.kind == skipped }
        }
        return targets
    }

    private enum RaceOutcome: Sendable {
        case connected(EstablishedRoute)
        case replan
        case empty
        case stopped
        case stopPlan(RouteFailure)
        case allFailed([(DialTarget, RouteFailure)])
    }

    private func currentPlan() async -> RoutePlan? {
        while !stopped && !Task.isCancelled {
            let epoch = policyEpoch
            let plan = await planProvider()
            guard !stopped, !Task.isCancelled else { return nil }
            if policyEpoch == epoch {
                return plan
            }
        }
        return nil
    }

    private func dialPlan(
        skipRoute: RouteKind?,
        secret: PairingSecret?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String
    ) async -> DialPlanOutcome {
        if let secret {
            return await dialPlanSequential(
                secret: secret,
                pairing: pairing,
                name: name,
                fingerprint: fingerprint
            )
        }
        return await dialPlanConcurrent(
            skipRoute: skipRoute,
            pairing: pairing,
            name: name,
            fingerprint: fingerprint
        )
    }

    private func dialPlanSequential(
        secret: PairingSecret,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String
    ) async -> DialPlanOutcome {
        let isPinPairing = secret.mode == .pin
        var attempted: Set<DialTarget> = []
        var sawLocalNetworkDenied = false
        var lastFailure: RouteFailure?

        while !stopped && !Task.isCancelled {
            guard let plan = await currentPlan() else {
                return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
            }
            let candidates = isPinPairing ? plan.targets.filter { !$0.isDirect } : plan.targets
            if candidates.isEmpty {
                return .empty
            }
            let remaining = candidates.filter { !attempted.contains($0) }
            guard let target = remaining.first else {
                break
            }
            attempted.insert(target)

            if !target.isDirect, let remainingDelay = remainingRelayRetryAfter() {
                lastFailure = RouteFailure(state: .reconnecting, retryAfter: remainingDelay)
                continue
            }

            let targetBudget = budget(for: target)
            let route = obtainRoute(for: target)
            let dialID = UUID()
            let dialTask = Task<Result<EstablishedRoute, RouteFailure>, Never> {
                await self.dialSingleRoute(
                    target: target,
                    route: route,
                    budget: targetBudget,
                    secret: secret,
                    pairing: pairing,
                    name: name,
                    fingerprint: fingerprint
                )
            }
            activeDials[dialID] = (target, route, { dialTask.cancel() })
            let result = await dialTask.value
            activeDials.removeValue(forKey: dialID)
            policyCancelledDials.remove(dialID)

            switch result {
            case .success(let established):
                if !target.isDirect {
                    relayRetryDeadline = nil
                }
                return .connected(established)

            case .failure(let rawFailure):
                await route.close()
                await disposeIfNotCached(route, target: target)
                guard !stopped, !Task.isCancelled else {
                    return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
                }

                if !target.isDirect {
                    recordRelayRetryAfter(rawFailure.retryAfter)
                }

                guard let afterPlan = await currentPlan() else {
                    return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
                }
                let afterCandidates = isPinPairing ? afterPlan.targets.filter { !$0.isDirect } : afterPlan.targets
                if afterCandidates.isEmpty {
                    return .empty
                }

                let stillHasMore = afterCandidates.contains { !attempted.contains($0) }

                if target.isDirect {
                    let normalizedDirectFailure: RouteFailure = (target.kind == .tailscale && rawFailure.state == .localNetworkDenied)
                        ? RouteFailure(state: .reconnecting)
                        : rawFailure
                    if target.kind == .lan && normalizedDirectFailure.state == .localNetworkDenied {
                        sawLocalNetworkDenied = true
                    }
                    if stillHasMore {
                        lastFailure = normalizedDirectFailure
                        continue
                    }
                    // Direct unknownDevice on direct-only pairing must not classify as device revocation.
                    let pairingFailure = normalizedDirectFailure.state == .unknownDevice
                        ? RouteFailure(state: .offline)
                        : normalizedDirectFailure
                    return .failed(pairingFailure, shouldRetry: false)
                } else {
                    lastFailure = rawFailure
                    continue
                }
            }
        }

        guard let finalPlan = await currentPlan() else {
            return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
        }
        return finalizeDialFailure(
            isPairing: true,
            finalPlan: finalPlan,
            sawLocalNetworkDenied: sawLocalNetworkDenied,
            sawRetryableRelayFailure: false,
            lastFailure: lastFailure
        )
    }

    private func dialPlanConcurrent(
        skipRoute: RouteKind?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String
    ) async -> DialPlanOutcome {
        let entryEpoch = policyEpoch
        var failures: [(DialTarget, RouteFailure)] = []

        guard let plan = await currentPlan() else {
            return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
        }
        let lastEpoch = policyEpoch
        let effectiveSkipRoute = lastEpoch == entryEpoch ? skipRoute : nil
        let rawCandidates = filteredTargets(from: plan, skipRoute: effectiveSkipRoute)
        if rawCandidates.isEmpty {
            return .empty
        }

        let hasDirectInPlan = plan.targets.contains(where: \.isDirect)
        let activeRelayCooldown = remainingRelayRetryAfter()
        let skippedCoolingRelay = activeRelayCooldown != nil && rawCandidates.contains { !$0.isDirect }
        let candidates: [DialTarget]
        if activeRelayCooldown != nil {
            candidates = rawCandidates.filter(\.isDirect)
        } else {
            candidates = rawCandidates
        }

        if candidates.isEmpty {
            guard let finalPlan = await currentPlan() else {
                return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
            }
            if policyEpoch != lastEpoch {
                return finalPlan.targets.isEmpty ? .empty : .replan
            }
            return finalizeDialFailure(
                isPairing: false,
                finalPlan: finalPlan,
                sawLocalNetworkDenied: false,
                sawRetryableRelayFailure: true,
                lastFailure: RouteFailure(state: .reconnecting, retryAfter: hasDirectInPlan ? nil : activeRelayCooldown)
            )
        }

        let relayIndex = candidates.firstIndex(where: { !$0.isDirect })
        let preferredDirects: [DialTarget]
        let eligibleRelay: DialTarget?
        let trailingDirects: [DialTarget]
        if let relayIndex {
            preferredDirects = Array(candidates[..<relayIndex])
            eligibleRelay = candidates[relayIndex]
            trailingDirects = Array(candidates[(relayIndex + 1)...])
        } else {
            preferredDirects = candidates
            eligibleRelay = nil
            trailingDirects = []
        }

        var attempted: Set<DialTarget> = Set(preferredDirects)

        if !preferredDirects.isEmpty || eligibleRelay != nil {
            let phaseA = await raceDirectAndOptionalRelay(
                directs: preferredDirects,
                relay: eligibleRelay,
                startEpoch: lastEpoch,
                pairing: pairing,
                name: name,
                fingerprint: fingerprint
            )
            switch phaseA {
            case .connected(let established):
                return .connected(established)
            case .replan:
                return .replan
            case .empty:
                return .empty
            case .stopped:
                return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
            case .stopPlan(let failure):
                return .failed(failure, shouldRetry: false)
            case .allFailed(let phaseFailures):
                if let eligibleRelay, phaseFailures.contains(where: { $0.0 == eligibleRelay }) {
                    attempted.insert(eligibleRelay)
                }
                failures += phaseFailures
            }
        }

        guard !stopped, !Task.isCancelled else {
            return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
        }

        if !trailingDirects.isEmpty {
            guard let livePlan = await currentPlan() else {
                return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
            }
            let epochAfterA = policyEpoch
            if livePlan.targets.isEmpty { return .empty }
            let remainingTrailing = trailingDirects.filter { livePlan.allows($0) && !attempted.contains($0) }
            if !remainingTrailing.isEmpty {
                for target in remainingTrailing { attempted.insert(target) }
                let phaseB = await raceDirectAndOptionalRelay(
                    directs: remainingTrailing,
                    relay: nil,
                    startEpoch: epochAfterA,
                    pairing: pairing,
                    name: name,
                    fingerprint: fingerprint
                )
                switch phaseB {
                case .connected(let established):
                    return .connected(established)
                case .replan:
                    return .replan
                case .empty:
                    return .empty
                case .stopped:
                    return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
                case .stopPlan(let failure):
                    return .failed(failure, shouldRetry: false)
                case .allFailed(let phaseFailures):
                    failures += phaseFailures
                }
            }
        }

        guard let finalPlan = await currentPlan() else {
            return .failed(RouteFailure(state: .disconnected), shouldRetry: false)
        }
        if finalPlan.targets.isEmpty {
            return .empty
        }
        if policyEpoch != lastEpoch && finalPlan.targets.contains(where: { target in
            !attempted.contains(target) && (target.isDirect || remainingRelayRetryAfter() == nil)
        }) {
            return .replan
        }

        // Keep raw causes from both phases until the final policy is known. A neutral
        // direct rejection or a masked Relay capacity error is not a connectivity miss.
        let applicable = failures.filter { finalPlan.allows($0.0) }
        let denied = applicable.contains { $0.kind == .lan && $1.state == .localNetworkDenied }
        let relayFailure = applicable.first { !$0.0.isDirect }?.1
        let connectivityOnly = !applicable.isEmpty && applicable.allSatisfy { target, failure in
            switch failure.state {
            case .reconnecting, .offline, .disconnected: true
            case .notFound, .signedOut: !target.isDirect
            default: false
            }
        }
        return finalizeDialFailure(
            isPairing: false,
            finalPlan: finalPlan,
            sawLocalNetworkDenied: denied,
            sawRetryableRelayFailure: skippedCoolingRelay || relayFailure?.state.retries == true || (relayFailure?.retryAfter ?? 0) > 0,
            lastFailure: relayFailure ?? RouteFailure(state: .reconnecting),
            connectivityOnly: connectivityOnly
        )
    }

    private func raceDirectAndOptionalRelay(
        directs: [DialTarget],
        relay: DialTarget?,
        startEpoch: UInt64,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String
    ) async -> RaceOutcome {
        let eventChannel = RaceEventChannel()
        activeRaceChannel = eventChannel

        var running: [Int: RunningDial] = [:]
        var headStartTask: Task<Void, Never>?
        var handedOffHigher = false

        defer {
            if activeRaceChannel === eventChannel {
                activeRaceChannel = nil
            }
            headStartTask?.cancel()
            if !handedOffHigher {
                for entry in running.values {
                    evictCachedRelayIfMatches(entry.route)
                }
                finishRaceChannel(eventChannel)
                for entry in running.values {
                    activeDials.removeValue(forKey: entry.id)
                    policyCancelledDials.remove(entry.id)
                    entry.task.cancel()
                    let route = entry.route
                    let target = entry.target
                    Task { await self.disposeRoute(route, target: target) }
                }
            }
        }

        for (idx, target) in directs.enumerated() {
            running[idx] = spawnRaceDial(
                index: idx,
                target: target,
                eventChannel: eventChannel,
                pairing: pairing,
                name: name,
                fingerprint: fingerprint
            )
        }

        var pendingDirects = directs.count
        var relayStarted = false
        var relayDisallowed = false
        let relayIndex = Int.max
        let headStartDeadline: ContinuousClock.Instant? = (pendingDirects > 0 && relay != nil)
            ? ContinuousClock.now.advanced(by: .seconds(directRelayHeadStart))
            : nil

        if pendingDirects > 0 && relay != nil {
            let headStart = directRelayHeadStart
            headStartTask = Task {
                if headStart > 0 {
                    do { try await Task.sleep(for: .seconds(headStart)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                eventChannel.yield(.headStartElapsed)
            }
        } else if let relayTarget = relay {
            if await isRelayEligibleNow(relayTarget) {
                relayStarted = true
                running[relayIndex] = spawnRaceDial(
                    index: relayIndex,
                    target: relayTarget,
                    eventChannel: eventChannel,
                    pairing: pairing,
                    name: name,
                    fingerprint: fingerprint
                )
            } else {
                relayDisallowed = true
            }
        }

        var failures: [(DialTarget, RouteFailure)] = []
        var pendingStopPlanFailure: (target: DialTarget, failure: RouteFailure)?

        while !running.isEmpty || (relay != nil && !relayStarted && !relayDisallowed) {
            guard !stopped, !Task.isCancelled else {
                return .stopped
            }
            guard let event = await eventChannel.next() else { break }

            switch event {
            case .headStartElapsed:
                headStartTask = nil
                if !relayStarted, !relayDisallowed, let relayTarget = relay {
                    if await isRelayEligibleNow(relayTarget) {
                        relayStarted = true
                        running[relayIndex] = spawnRaceDial(
                            index: relayIndex,
                            target: relayTarget,
                            eventChannel: eventChannel,
                            pairing: pairing,
                            name: name,
                            fingerprint: fingerprint
                        )
                    } else {
                        relayDisallowed = true
                    }
                }

            case .policyChanged:
                guard let livePlan = await currentPlan() else {
                    return .stopped
                }
                let planEpoch = policyEpoch
                if livePlan.targets.isEmpty {
                    return .empty
                }
                if let pendingStop = pendingStopPlanFailure, !livePlan.allows(pendingStop.target) {
                    pendingStopPlanFailure = nil
                }
                if let relayTarget = relay {
                    if !livePlan.allows(relayTarget) {
                        relayDisallowed = true
                        headStartTask?.cancel()
                        headStartTask = nil
                    } else if relayDisallowed && !relayStarted {
                        let remainingHeadStart = headStartDeadline.map { Self.remainingSeconds(until: $0) } ?? 0
                        if pendingDirects == 0 || remainingHeadStart <= 0 {
                            if remainingRelayRetryAfter() == nil {
                                relayDisallowed = false
                                relayStarted = true
                                running[relayIndex] = spawnRaceDial(
                                    index: relayIndex,
                                    target: relayTarget,
                                    eventChannel: eventChannel,
                                    pairing: pairing,
                                    name: name,
                                    fingerprint: fingerprint
                                )
                            }
                        } else {
                            relayDisallowed = false
                            headStartTask?.cancel()
                            headStartTask = Task {
                                do { try await Task.sleep(for: .seconds(remainingHeadStart)) } catch { return }
                                guard !Task.isCancelled else { return }
                                eventChannel.yield(.headStartElapsed)
                            }
                        }
                    }
                }
                for (idx, entry) in Array(running) where !livePlan.allows(entry.target) {
                    guard !stopped, !Task.isCancelled else { return .stopped }
                    guard policyEpoch == planEpoch else { break }
                    guard running[idx] != nil else { continue }
                    policyCancelledDials.insert(entry.id)
                    evictCachedRelayIfMatches(entry.route)
                    entry.task.cancel()
                    await entry.route.close()
                }

            case .completed(let index, let target, let route, let result):
                let completedEntry = running.removeValue(forKey: index)
                let wasCancelledByPolicy: Bool
                if let entry = completedEntry {
                    activeDials.removeValue(forKey: entry.id)
                    wasCancelledByPolicy = policyCancelledDials.remove(entry.id) != nil
                } else {
                    wasCancelledByPolicy = false
                }

                switch result {
                case .success(var established):
                    guard !stopped, !Task.isCancelled else {
                        await disposeRoute(established.route, target: target)
                        return .stopped
                    }
                    if wasCancelledByPolicy || policyEpoch != startEpoch {
                        guard let latest = await currentPlan() else {
                            await disposeRoute(established.route, target: target)
                            return .stopped
                        }
                        if wasCancelledByPolicy || !latest.allows(target) {
                            await disposeRoute(established.route, target: target)
                            if latest.targets.isEmpty { return .empty }
                            if target.isDirect {
                                pendingDirects = max(0, pendingDirects - 1)
                                if pendingDirects == 0, !relayStarted, !relayDisallowed, let relayTarget = relay {
                                    headStartTask?.cancel()
                                    headStartTask = nil
                                    if await isRelayEligibleNow(relayTarget) {
                                        relayStarted = true
                                        running[relayIndex] = spawnRaceDial(
                                            index: relayIndex,
                                            target: relayTarget,
                                            eventChannel: eventChannel,
                                            pairing: pairing,
                                            name: name,
                                            fingerprint: fingerprint
                                        )
                                    } else {
                                        relayDisallowed = true
                                    }
                                }
                            }
                            continue
                        }
                    }

                    if !target.isDirect {
                        relayRetryDeadline = nil
                    }
                    headStartTask?.cancel()
                    headStartTask = nil
                    if activeRaceChannel === eventChannel {
                        activeRaceChannel = nil
                    }

                    var higherRemaining: [Int: RunningDial] = [:]
                    for (otherIdx, otherEntry) in running {
                        activeDials.removeValue(forKey: otherEntry.id)
                        let otherCancelledByPolicy = policyCancelledDials.remove(otherEntry.id) != nil
                        if otherIdx < index && !otherCancelledByPolicy {
                            higherRemaining[otherIdx] = otherEntry
                        } else {
                            // Evict a losing relay before cancelling so a late teardown never closes a reused fallback relay.
                            evictCachedRelayIfMatches(otherEntry.route)
                            otherEntry.task.cancel()
                            await otherEntry.route.close()
                            await disposeIfNotCached(otherEntry.route, target: otherEntry.target)
                        }
                    }
                    running.removeAll()

                    if !higherRemaining.isEmpty {
                        handedOffHigher = true
                        established.pendingHigher = PendingHigherRace(
                            winnerIndex: index,
                            channel: eventChannel,
                            remaining: higherRemaining
                        )
                    } else {
                        finishRaceChannel(eventChannel)
                    }
                    return .connected(established)

                case .failure(let rawFailure):
                    await route.close()
                    await disposeIfNotCached(route, target: target)
                    guard !stopped, !Task.isCancelled else {
                        return .stopped
                    }
                    let policyChangedDuringDial = policyEpoch != startEpoch
                    let livePlan: RoutePlan?
                    if policyChangedDuringDial {
                        guard let plan = await currentPlan() else {
                            return .stopped
                        }
                        livePlan = plan
                    } else {
                        livePlan = nil
                    }
                    if let livePlan, livePlan.targets.isEmpty {
                        return .empty
                    }
                    let targetWasDisallowed = wasCancelledByPolicy || (livePlan.map { !$0.allows(target) } ?? false)

                    if !targetWasDisallowed {
                        failures.append((target, rawFailure))
                        if !target.isDirect { recordRelayRetryAfter(rawFailure.retryAfter) }
                    }
                    if target.isDirect {
                        pendingDirects = max(0, pendingDirects - 1)
                        if pendingDirects == 0 {
                            if let pendingStop = pendingStopPlanFailure {
                                guard let latestPlan = await currentPlan() else {
                                    return .stopped
                                }
                                if latestPlan.targets.isEmpty {
                                    return .empty
                                }
                                if latestPlan.allows(pendingStop.target) {
                                    return .stopPlan(pendingStop.failure)
                                }
                                pendingStopPlanFailure = nil
                            }
                            if !relayStarted, !relayDisallowed, let relayTarget = relay {
                                headStartTask?.cancel()
                                headStartTask = nil
                                if await isRelayEligibleNow(relayTarget) {
                                    relayStarted = true
                                    running[relayIndex] = spawnRaceDial(
                                        index: relayIndex,
                                        target: relayTarget,
                                        eventChannel: eventChannel,
                                        pairing: pairing,
                                        name: name,
                                        fingerprint: fingerprint
                                    )
                                } else {
                                    relayDisallowed = true
                                }
                            }
                        }
                    } else {
                        let stopsPlan = !targetWasDisallowed && (
                            rawFailure.state == .unknownDevice
                                || rawFailure.state == .unsupportedVersion
                                || rawFailure.state == .keyMismatch
                                || rawFailure.state == .badHandshake
                        )
                        if stopsPlan {
                            if pendingDirects == 0 {
                                return .stopPlan(rawFailure)
                            }
                            pendingStopPlanFailure = (target, rawFailure)
                        }
                    }
                }
            }
        }

        if let pendingStop = pendingStopPlanFailure {
            guard let latestPlan = await currentPlan() else {
                return .stopped
            }
            if latestPlan.targets.isEmpty {
                return .empty
            }
            if latestPlan.allows(pendingStop.target) {
                return .stopPlan(pendingStop.failure)
            }
        }
        return .allFailed(failures)
    }

    private func spawnRaceDial(
        index: Int,
        target: DialTarget,
        eventChannel: RaceEventChannel,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String
    ) -> RunningDial {
        let route = obtainRoute(for: target)
        let dialID = UUID()
        let targetBudget = budget(for: target)
        let task = Task { [weak self] in
            guard let self else { return }
            let result = await self.dialSingleRoute(
                target: target,
                route: route,
                budget: targetBudget,
                secret: nil,
                pairing: pairing,
                name: name,
                fingerprint: fingerprint
            )
            if !eventChannel.yield(.completed(index: index, target: target, route: route, result: result)) {
                await self.evictAndDisposeStaleDial(route: route, target: target, result: result)
            }
        }
        activeDials[dialID] = (target, route, { task.cancel() })
        return RunningDial(id: dialID, target: target, route: route, task: task)
    }

    private func isRelayEligibleNow(_ relayTarget: DialTarget) async -> Bool {
        guard let livePlan = await currentPlan() else { return false }
        return livePlan.allows(relayTarget) && remainingRelayRetryAfter() == nil
    }

    private func finalizeDialFailure(
        isPairing: Bool,
        finalPlan: RoutePlan,
        sawLocalNetworkDenied: Bool,
        sawRetryableRelayFailure: Bool,
        lastFailure: RouteFailure?,
        connectivityOnly: Bool = false
    ) -> DialPlanOutcome {
        if finalPlan.targets.isEmpty {
            return .empty
        }
        let finalHasDirect = finalPlan.targets.contains(where: \.isDirect)
        let finalHasTailscale = finalPlan.targets.contains { $0.kind == .tailscale }
        let finalHasRelay = finalPlan.targets.contains(where: { !$0.isDirect })
        let relayDelay = remainingRelayRetryAfter()

        if sawLocalNetworkDenied {
            let shouldMask = lastFailure == nil
                || lastFailure?.state == .localNetworkDenied
                || lastFailure?.state == .reconnecting
                || lastFailure?.state == .busy
                || lastFailure?.state == .offline
                || (!isPairing && (lastFailure?.state == .notFound || lastFailure?.state == .signedOut || lastFailure?.state == .tooManyChannels))
            if shouldMask {
                let retryOther = !isPairing && (finalHasTailscale || (finalHasRelay && (sawRetryableRelayFailure || relayDelay != nil)))
                let maskDelay = finalHasTailscale ? nil : relayDelay
                return .failed(RouteFailure(state: .localNetworkDenied, retryAfter: maskDelay), shouldRetry: retryOther)
            }
        }
        if !isPairing && finalHasDirect, let lf = lastFailure {
            switch lf.state {
            case .notFound, .signedOut, .offline, .tooManyChannels, .reconnecting:
                // Keep relayRetryDeadline on Relay itself while allowing direct routes to retry on ordinary backoff.
                return .failed(
                    RouteFailure(state: .reconnecting, retryAfter: nil),
                    shouldRetry: true,
                    directOfflineEligible: connectivityOnly
                )
            default:
                break
            }
        }
        var finalFailure = lastFailure ?? RouteFailure(state: .offline)
        if !isPairing && finalHasDirect {
            finalFailure.retryAfter = nil
        } else if let relayDelay {
            finalFailure.retryAfter = maxDelay(finalFailure.retryAfter, relayDelay)
        }
        let retries = !isPairing && (finalFailure.state.retries || (finalHasDirect && finalFailure.state == .offline))
        let eligible = retries && finalHasDirect && connectivityOnly
            && (finalFailure.state == .offline || finalFailure.state == .reconnecting)
        return .failed(finalFailure, shouldRetry: retries, directOfflineEligible: eligible)
    }

    private func maxDelay(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> TimeInterval? {
        switch (lhs, rhs) {
        case (.some(let a), .some(let b)): max(a, b)
        case (.some(let a), .none): a
        case (.none, .some(let b)): b
        case (.none, .none): nil
        }
    }

    private func dialSingleRoute(
        target: DialTarget,
        route: any ChannelRoute,
        budget: Double,
        secret: PairingSecret?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String
    ) async -> Result<EstablishedRoute, RouteFailure> {
        if secret?.mode == .pin, target.isDirect {
            return .failure(RouteFailure(state: .badHandshake))
        }
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(budget)) } catch { return }
            timedOut.withLock { $0 = true }
            await route.close()
        }
        defer { deadline.cancel() }

        do {
            try Task.checkCancellation()
            try await route.open()
            try Task.checkCancellation()

            let privateKey = pairing?.privateKey ?? entropy?.privateKey ?? Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            let start: (SecureChannel, Data)
            if let secret {
                start = try SecureChannel.pair(
                    mode: secret.mode,
                    privateKey: privateKey,
                    secret: secret.value,
                    name: name,
                    expectedFingerprint: fingerprint,
                    fixedSID: entropy?.sid,
                    fixedScalar: entropy?.scalar,
                    fixedEphemeral: entropy?.ephemeral
                )
            } else if let pairing {
                start = try SecureChannel.connect(privateKey: pairing.privateKey, hostKey: pairing.publicKey)
            } else {
                throw RouteFailure(state: .unknownDevice)
            }

            var localChannel = start.0
            try await route.send(start.1)
            try Task.checkCancellation()

            let handshakeReply = try await route.receive()
            try Task.checkCancellation()
            let handshakeEvent = try localChannel.receive(handshakeReply)
            switch handshakeEvent {
            case .send(let finish):
                try await route.send(finish)
            case .connected:
                break
            default:
                throw RouteFailure(state: .badHandshake)
            }
            try Task.checkCancellation()

            let helloBytes = try JSONEncoder().encode(Companion.ClientMessage.hello(.ios()))
            try localChannel.queue(helloBytes)
            while let outFrame = try localChannel.nextFrame() {
                try await route.send(outFrame)
            }

            while !Task.isCancelled {
                let frame = try await route.receive()
                try Task.checkCancellation()
                let event = try localChannel.receive(frame)
                while let outFrame = try localChannel.nextFrame() {
                    try await route.send(outFrame)
                }
                if case .message(let received) = event, let received {
                    let message = try JSONDecoder().decode(Companion.HostMessage.self, from: received.data)
                    if case .error(let error) = message, error.code.effective == .unsupportedVersion {
                        throw RouteFailure(state: .unsupportedVersion)
                    }
                    guard case .welcome(let welcome) = message, welcome.version == 1 else {
                        throw RouteFailure(state: .unsupportedVersion)
                    }
                    var paired: PairedComputer?
                    if secret != nil {
                        guard let key = localChannel.trustedHostKey, ComputerFingerprint.format(key) == fingerprint else {
                            throw HostKeyMismatchError()
                        }
                        let hostName = welcome.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        paired = PairedComputer(
                            privateKey: privateKey,
                            publicKey: key,
                            name: hostName.isEmpty ? fingerprint : hostName,
                            pairedAt: pairing?.pairedAt ?? Date()
                        )
                    }
                    return .success(EstablishedRoute(
                        target: target,
                        route: route,
                        channel: localChannel,
                        welcome: welcome,
                        welcomeReceipt: received.receipt,
                        paired: paired
                    ))
                }
            }
            return .failure(RouteFailure(state: .reconnecting))
        } catch {
            if timedOut.withLock({ $0 }) {
                return .failure(RouteFailure(state: .reconnecting))
            }
            return .failure(Self.failure(error))
        }
    }

    private func obtainRoute(for target: DialTarget) -> any ChannelRoute {
        if let singleRoute { return singleRoute }
        if case .relay = target {
            if let cached = cachedRelayRoute, cached.target == target {
                return cached.route
            }
            if let old = cachedRelayRoute {
                cachedRelayRoute = nil
                Task { await old.route.shutdown() }
            }
            let created = routeFactory(target)
            cachedRelayRoute = (target, created)
            return created
        }
        return routeFactory(target)
    }

    private func disposeIfNotCached(_ route: any ChannelRoute, target: DialTarget) async {
        if singleRoute != nil { return }
        if let cached = cachedRelayRoute, cached.route as AnyObject === route as AnyObject {
            return
        }
        await route.shutdown()
    }

    private func disposeRoute(_ route: any ChannelRoute, target: DialTarget) async {
        await route.close()
        await disposeIfNotCached(route, target: target)
    }

    private func evictCachedRelayIfMatches(_ route: any ChannelRoute) {
        if let cached = cachedRelayRoute, cached.route as AnyObject === route as AnyObject {
            cachedRelayRoute = nil
        }
    }

    private func evictAndDisposeStaleDial(
        route: any ChannelRoute,
        target: DialTarget,
        result: Result<EstablishedRoute, RouteFailure>
    ) async {
        evictCachedRelayIfMatches(route)
        switch result {
        case .success(let established):
            evictCachedRelayIfMatches(established.route)
            await disposeRoute(established.route, target: target)
        case .failure:
            await route.close()
            await disposeIfNotCached(route, target: target)
        }
    }

    private func finishRaceChannel(_ channel: RaceEventChannel) {
        let leftover = channel.finish()
        guard !leftover.isEmpty else { return }
        for event in leftover {
            if case .completed(_, let target, let route, let result) = event {
                evictCachedRelayIfMatches(route)
                if case .success(let established) = result {
                    evictCachedRelayIfMatches(established.route)
                }
                Task { await self.evictAndDisposeStaleDial(route: route, target: target, result: result) }
            }
        }
    }

    private func disposePendingHigher(_ pending: PendingHigherRace?) async {
        guard let pending else { return }
        for entry in pending.remaining.values {
            evictCachedRelayIfMatches(entry.route)
        }
        finishRaceChannel(pending.channel)
        for entry in pending.remaining.values {
            entry.task.cancel()
            await disposeRoute(entry.route, target: entry.target)
        }
    }

    private func cancelInFlightHigherWatch() {
        let dials = Array(inFlightHigherDials.values)
        inFlightHigherDials.removeAll()
        for entry in dials {
            evictCachedRelayIfMatches(entry.route)
        }
        if let channel = inFlightHigherChannel {
            inFlightHigherChannel = nil
            finishRaceChannel(channel)
        }
        for entry in dials {
            entry.task.cancel()
            let route = entry.route
            let target = entry.target
            Task { await self.disposeRoute(route, target: target) }
        }
    }

    private func attachPendingHigherWatch(
        _ pending: PendingHigherRace,
        token: UInt64,
        currentTarget: DialTarget
    ) {
        cancelInFlightHigherWatch()
        higherProbeTimer?.cancel()
        higherProbeTimer = nil
        higherProbeTask?.cancel()
        higherProbeSequence &+= 1
        let probeID = higherProbeSequence
        inFlightHigherChannel = pending.channel
        inFlightHigherDials = pending.remaining
        higherProbeTask = Task { [weak self] in
            guard let self else { return }
            await self.watchPendingHigherRace(
                pending,
                token: token,
                probeID: probeID,
                currentTarget: currentTarget
            )
        }
    }

    private func watchPendingHigherRace(
        _ pending: PendingHigherRace,
        token: UInt64,
        probeID: UInt64,
        currentTarget: DialTarget
    ) async {
        defer {
            if generation == token, higherProbeSequence == probeID {
                higherProbeTask = nil
            }
        }
        var watching = pending.remaining
        while !watching.isEmpty {
            guard token == generation, ready, !stopped, !Task.isCancelled else {
                if inFlightHigherChannel === pending.channel {
                    inFlightHigherChannel = nil
                }
                finishRaceChannel(pending.channel)
                for (idx, entry) in watching {
                    inFlightHigherDials.removeValue(forKey: idx)
                    entry.task.cancel()
                    await disposeRoute(entry.route, target: entry.target)
                }
                return
            }
            guard let event = await pending.channel.next() else { break }
            guard case .completed(let index, let target, let route, let result) = event else {
                continue
            }
            watching.removeValue(forKey: index)
            inFlightHigherDials.removeValue(forKey: index)

            guard index < pending.winnerIndex else {
                if case .success(let established) = result {
                    await disposeRoute(established.route, target: target)
                } else {
                    await route.close()
                    await disposeIfNotCached(route, target: target)
                }
                continue
            }

            switch result {
            case .failure:
                await route.close()
                await disposeIfNotCached(route, target: target)

            case .success(var better):
                guard token == generation, ready, !stopped, !Task.isCancelled else {
                    await disposeRoute(better.route, target: target)
                    if inFlightHigherChannel === pending.channel {
                        inFlightHigherChannel = nil
                    }
                    finishRaceChannel(pending.channel)
                    return
                }
                guard let latestPlan = await currentPlan() else {
                    await disposeRoute(better.route, target: target)
                    if inFlightHigherChannel === pending.channel {
                        inFlightHigherChannel = nil
                    }
                    finishRaceChannel(pending.channel)
                    return
                }
                let stillHigher = latestPlan.higherTargets(than: currentTarget).contains(target)
                guard token == generation, ready, !stopped, !Task.isCancelled, stillHigher else {
                    await disposeRoute(better.route, target: target)
                    continue
                }

                var stillHigherRemaining: [Int: RunningDial] = [:]
                for (otherIdx, otherEntry) in watching {
                    inFlightHigherDials.removeValue(forKey: otherIdx)
                    if otherIdx < index {
                        stillHigherRemaining[otherIdx] = otherEntry
                    } else {
                        otherEntry.task.cancel()
                        await disposeRoute(otherEntry.route, target: otherEntry.target)
                    }
                }
                watching.removeAll()
                if inFlightHigherChannel === pending.channel {
                    inFlightHigherChannel = nil
                }

                if !stillHigherRemaining.isEmpty {
                    better.pendingHigher = PendingHigherRace(
                        winnerIndex: index,
                        channel: pending.channel,
                        remaining: stillHigherRemaining
                    )
                } else {
                    finishRaceChannel(pending.channel)
                }
                await commitHigherRouteSwitch(better, fromToken: token)
                return
            }
        }

        if inFlightHigherChannel === pending.channel {
            inFlightHigherChannel = nil
        }
        finishRaceChannel(pending.channel)

        guard token == generation, ready, !stopped, !Task.isCancelled else { return }
        guard let latestPlan = await currentPlan() else { return }
        let latestHigher = latestPlan.higherTargets(than: currentTarget)
        guard token == generation, ready, !stopped, !Task.isCancelled, !latestHigher.isEmpty else { return }
        scheduleHigherRouteProbeIfNeeded(token: token, immediate: false, higherTargets: latestHigher)
    }

    private func shutdownAllRoutes() async {
        if let channel = activeRaceChannel {
            activeRaceChannel = nil
            finishRaceChannel(channel)
        }
        let dials = Array(activeDials.values)
        activeDials.removeAll()
        policyCancelledDials.removeAll()
        for dial in dials {
            dial.cancel()
            await dial.route.shutdown()
        }
        if let channel = inFlightHigherChannel {
            inFlightHigherChannel = nil
            finishRaceChannel(channel)
        }
        let higherDials = Array(inFlightHigherDials.values)
        inFlightHigherDials.removeAll()
        for dial in higherDials {
            dial.task.cancel()
            await dial.route.shutdown()
        }
        if let probeRoute = higherProbeRoute {
            higherProbeRoute = nil
            await probeRoute.shutdown()
        }
        if let active = activeRoute {
            activeRoute = nil
            await active.shutdown()
        }
        if let cached = cachedRelayRoute {
            cachedRelayRoute = nil
            await cached.route.shutdown()
        }
        if let singleRoute {
            await singleRoute.shutdown()
        }
    }

    private func waitBackoff(attempt: inout Int, retryAfter rawRetryAfter: TimeInterval?, sinceEpoch: UInt64? = nil) async -> Bool {
        guard !stopped, !Task.isCancelled else {
            retryDeadline = nil
            return false
        }
        let retryAfter = rawRetryAfter.flatMap { $0 > 0 ? $0 : nil }
        if let retryAfter {
            let deadline = ContinuousClock.now.advanced(by: .seconds(retryAfter))
            if retryDeadline.map({ deadline > $0 }) ?? true { retryDeadline = deadline }
        }
        if let sinceEpoch, policyEpoch != sinceEpoch {
            guard let plan = await currentPlan() else {
                retryDeadline = nil
                return false
            }
            let hasDirect = plan.targets.contains(where: \.isDirect)
            if plan.targets.isEmpty || hasDirect || retryDeadline.map({ ContinuousClock.now >= $0 }) ?? true {
                retryDeadline = nil
                attempt = 0
                return true
            }
        }
        let remaining = retryDeadline.map { Self.remainingSeconds(until: $0) } ?? 0
        let delay = max(reconnectDelay(attempt, retryAfter), remaining)
        attempt += 1
        wakeBackoff = false
        let sleep = Task { try await Task.sleep(for: .seconds(delay)) }
        backoffSleep = sleep
        do {
            try await withTaskCancellationHandler {
                try await sleep.value
            } onCancel: {
                sleep.cancel()
            }
        } catch {
            backoffSleep = nil
            guard wakeBackoff, !stopped, !Task.isCancelled else {
                retryDeadline = nil
                return false
            }
            retryDeadline = nil
            attempt = 0
            return true
        }
        backoffSleep = nil
        retryDeadline = nil
        return !stopped && !Task.isCancelled
    }

    private func scheduleHigherRouteProbeIfNeeded(token: UInt64, immediate: Bool, higherTargets: [DialTarget]? = nil) {
        higherProbeTimer?.cancel()
        higherProbeTimer = nil
        guard token == generation, ready, !stopped, activeTarget != nil, currentPairing != nil else { return }

        let onlyRelayHigher = higherTargets.map { !$0.isEmpty && $0.allSatisfy { !$0.isDirect } } ?? false
        let relayDelay = onlyRelayHigher ? remainingRelayRetryAfter() : nil

        if immediate {
            higherProbeIndex = 0
            if let relayDelay {
                higherProbeTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(relayDelay)) } catch { return }
                    await self?.higherProbeTimerFired(token: token)
                }
                return
            }
            startHigherRouteProbe(token: token)
            return
        }

        let baseDelay = higherProbeIntervals[min(higherProbeIndex, higherProbeIntervals.count - 1)]
        let delay = max(baseDelay, relayDelay ?? 0)
        higherProbeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.higherProbeTimerFired(token: token)
        }
    }

    private func higherProbeTimerFired(token: UInt64) async {
        guard !Task.isCancelled else { return }
        higherProbeTimer = nil
        guard token == generation, ready, !stopped else { return }
        startHigherRouteProbe(token: token)
    }

    private func startHigherRouteProbe(token: UInt64) {
        guard token == generation, ready, !stopped, higherProbeTask == nil else { return }
        guard let currentTarget = activeTarget, let pairing = currentPairing else { return }
        let fingerprint = currentFingerprint
        higherProbeSequence &+= 1
        let probeID = higherProbeSequence
        higherProbeTask = Task { [weak self] in
            guard let self else { return }
            await self.performHigherRouteProbe(
                token: token,
                probeID: probeID,
                currentTarget: currentTarget,
                pairing: pairing,
                fingerprint: fingerprint
            )
        }
    }

    private func performHigherRouteProbe(
        token: UInt64,
        probeID: UInt64,
        currentTarget: DialTarget,
        pairing: PairedComputer,
        fingerprint: String
    ) async {
        defer {
            if generation == token, higherProbeSequence == probeID {
                higherProbeTask = nil
            }
        }
        guard token == generation, ready, !stopped, !Task.isCancelled else { return }
        guard let plan = await currentPlan() else { return }
        guard token == generation, ready, !stopped, !Task.isCancelled else { return }
        let candidates = plan.higherTargets(than: currentTarget)
        guard !candidates.isEmpty else { return }

        var deferredByRelayRetry = false
        for target in candidates {
            guard token == generation, ready, !stopped, !Task.isCancelled else { return }
            if !target.isDirect, remainingRelayRetryAfter() != nil {
                deferredByRelayRetry = true
                continue
            }
            let targetBudget = budget(for: target)
            let candidateRoute = routeFactory(target)
            higherProbeRoute = candidateRoute
            let result = await dialSingleRoute(
                target: target,
                route: candidateRoute,
                budget: targetBudget,
                secret: nil,
                pairing: pairing,
                name: "",
                fingerprint: fingerprint
            )
            if higherProbeRoute as AnyObject? === candidateRoute as AnyObject? {
                higherProbeRoute = nil
            }
            switch result {
            case .success(let established):
                if !target.isDirect {
                    relayRetryDeadline = nil
                }
                guard token == generation, ready, !stopped, !Task.isCancelled else {
                    await candidateRoute.shutdown()
                    return
                }
                guard let latestPlan = await currentPlan() else {
                    await candidateRoute.shutdown()
                    return
                }
                let stillHigher = latestPlan.higherTargets(than: currentTarget).contains(target)
                guard token == generation, ready, !stopped, !Task.isCancelled, stillHigher else {
                    await candidateRoute.shutdown()
                    return
                }
                await commitHigherRouteSwitch(established, fromToken: token)
                return
            case .failure(let failure):
                if !target.isDirect {
                    recordRelayRetryAfter(failure.retryAfter)
                }
                await candidateRoute.shutdown()
            }
        }

        guard token == generation, ready, !stopped, !Task.isCancelled else { return }
        guard let latestPlan = await currentPlan() else { return }
        let latestHigher = latestPlan.higherTargets(than: currentTarget)
        guard token == generation, ready, !stopped, !Task.isCancelled, !latestHigher.isEmpty else { return }
        if deferredByRelayRetry && latestHigher.allSatisfy({ !$0.isDirect }), let remaining = remainingRelayRetryAfter() {
            higherProbeTimer?.cancel()
            higherProbeTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                await self?.higherProbeTimerFired(token: token)
            }
            return
        }
        higherProbeIndex = min(higherProbeIndex + 1, max(0, higherProbeIntervals.count - 1))
        scheduleHigherRouteProbeIfNeeded(token: token, immediate: false, higherTargets: latestHigher)
    }

    private func commitHigherRouteSwitch(_ established: EstablishedRoute, fromToken token: UInt64) async {
        guard token == generation, ready, !stopped, !Task.isCancelled else {
            await disposePendingHigher(established.pendingHigher)
            await established.route.shutdown()
            return
        }
        higherProbeTimer?.cancel()
        higherProbeTimer = nil
        pendingSwitch = established
        // Start the clean close outside `higherProbeTask` so `resetChannel()` never cancels it,
        // and `run()` awaits its completion before installing the new route or sending Attach.
        if let oldRoute = activeRoute {
            beginRouteClose(oldRoute)
        }
    }

    private func beginRouteClose(_ route: any ChannelRoute) {
        pendingRouteClose?.cancel()
        closingRoute = route
        pendingRouteClose = Task {
            await route.closeCleanly()
        }
    }

    private func finishPendingClose(fallback route: any ChannelRoute, clean: Bool) async {
        if let closeTask = pendingRouteClose {
            await closeTask.value
            if pendingRouteClose == closeTask {
                pendingRouteClose = nil
                closingRoute = nil
            }
        } else if clean {
            closingRoute = route
            await route.closeCleanly()
            if closingRoute as AnyObject? === route as AnyObject? {
                closingRoute = nil
            }
        } else {
            await route.close()
        }
    }

    private static func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline)
        return max(0, Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    static func reconnectDelay(attempt: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        if let retryAfter { return retryAfter }
        let cap = min(30.0, pow(2.0, Double(min(attempt, 5))))
        return Double.random(in: (cap / 2)...cap)
    }

    static func failure(_ error: Error) -> RouteFailure {
        if let failure = error as? RouteFailure { return failure }
        if error is HostKeyMismatchError { return RouteFailure(state: .keyMismatch) }
        if let reject = error as? ChannelReject {
            return RouteFailure(state: [.noPin: .noPin, .pinLocked: .pinLocked, .wrongPin: .wrongPin,
                                        .unknownDevice: .unknownDevice, .busy: .busy, .badHandshake: .badHandshake][reject] ?? .badHandshake)
        }
        return RouteFailure(state: .reconnecting)
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        try await submit(make).value
    }

    // Queues before returning, so callers keep their order without waiting for each reply. It stays async so
    // calls here resolve to this method, not to the protocol's async default, which calls back into request.
    func submit(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        do { return try dispatch(make) }
        catch { return Task { throw error } }
    }

    func submitScroll(_ scroll: ScrollDispatch, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        guard scroll.isCurrent else { return Task { .null } }
        do { return try dispatch(make, scroll: scroll) }
        catch { return Task { throw error } }
    }

    func submit(on generation: UInt64, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> Task<JSONValue, Error> {
        try check(generation)
        return try dispatch(make)
    }

    // A thrown error precedes enqueue. Once returned, the reply task may fail after delivery.
    private func dispatch(_ make: @Sendable (UInt64) -> Companion.ClientMessage, scroll: ScrollDispatch? = nil) throws -> Task<JSONValue, Error> {
        guard ready, !stopped else { throw RouteFailure(state: .disconnected) }
        let id = nextID; nextID += 1
        let message = make(id), token = generation
        guard message.supported(by: features) else {
            throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("The computer does not serve \(message.requestName)."))
        }
        try enqueue(message, scroll: scroll.map { QueuedScroll(id: id, dispatch: $0) })
        let (reply, continuation) = AsyncThrowingStream<JSONValue, Error>.makeStream()
        pending[id] = continuation
        let timeout = message.uploadTimeout ? max(requestTimeout, 30) : requestTimeout
        timeouts[id] = Task {
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            self.expire(id, generation: token)
        }
        wakeWriter(token)
        return Task {
            for try await value in reply { return value }
            throw RouteFailure(state: .disconnected)
        }
    }

    private func expire(_ id: UInt64, generation token: UInt64) {
        guard generation == token, pending[id] != nil else { return }
        finish(id, .failure(ServiceFailure(code: "timeout", message: AppLocale.string("The computer didn’t answer in time."))))
    }

    private func retire(_ failure: RouteFailure = RouteFailure(state: .reconnecting), token: UInt64? = nil, waitForWriter: Bool = true) async {
        if let token, token != generation { return }
        // An intentional clean route close already owns teardown; don't cancel its close handshake/settle.
        if pendingRouteClose != nil { return }
        retirement = failure
        let routeToClose = activeRoute
        let writing = resetChannel()
        await routeToClose?.close()
        if waitForWriter { await writing?.value }
    }

    private func takePending(_ id: UInt64) -> AsyncThrowingStream<JSONValue, Error>.Continuation? {
        timeouts.removeValue(forKey: id)?.cancel()
        return pending.removeValue(forKey: id)
    }

    private func finish(_ id: UInt64, _ result: Result<JSONValue, Error>) {
        guard let reply = takePending(id) else { return }
        reply.yield(with: result); reply.finish()
    }

    private func failPending() {
        for id in Array(pending.keys) { finish(id, .failure(RouteFailure(state: .disconnected))) }
    }

    @discardableResult private func resetChannel() -> Task<Void, Never>? {
        let oldWriter = writer?.task
        generation += 1; ready = false; features = []
        activeRoute = nil; activeTarget = nil
        livenessDeadline?.cancel(); livenessDeadline = nil; livenessToken += 1
        pingTask?.cancel(); pingTask = nil
        probeTask?.cancel(); probeTask = nil
        higherProbeTimer?.cancel(); higherProbeTimer = nil
        higherProbeTask?.cancel(); higherProbeTask = nil
        cancelInFlightHigherWatch()
        if let probeRoute = higherProbeRoute {
            higherProbeRoute = nil
            Task { await probeRoute.shutdown() }
        }
        pendingPings = []; fallbackPingSequence = 0; latestFallbackPongSequence = 0
        let staleProbes = activeRouteProbeWaiters
        activeRouteProbeWaiters = [:]
        for waiter in staleProbes.values {
            waiter.resolve(.unreachable(AppLocale.string("Couldn’t verify Runner relay connection.")))
        }
        echoLogDeadline?.cancel(); echoLogDeadline = nil; echo = EchoLatency()
        endDetachFlush()
        writer?.task.cancel(); writer = nil
        outgoing = []; queuedBytes = 0; sendingMessage = false; sendingPingID = nil; sendingScroll = nil; channel = nil; channelProgress = 0
        failPending()
        return oldWriter
    }

    private func enqueueDelivery(_ delivery: Delivery, deliver: @escaping @Sendable (HostEvent) async -> Void) {
        pendingDeliveries.append(delivery)
        guard deliveryTask == nil else { return }
        deliveryTask = Task {
            while !self.pendingDeliveries.isEmpty {
                switch self.pendingDeliveries.removeFirst() {
                case .event(let event): await deliver(event)
                case .reply(let reply, let result): reply.yield(with: result); reply.finish()
                }
            }
            self.deliveryTask = nil
        }
    }

    private func drainDeliveries() async {
        while let task = deliveryTask {
            await task.value
        }
    }

    private func creditHandled(_ receipt: Records.Receipt, token: UInt64) throws {
        guard token == generation, !stopped, channel != nil else { return }
        try channel?.handled(receipt)
        channelProgress += 1
        wakeWriter(token)
    }

    private func startLiveness(_ token: UInt64, deliver: @escaping @Sendable (HostEvent) async -> Void) {
        resetLiveness(token)
        pingTask?.cancel()
        sendKeepalive(token: token, deliver: deliver)
        pingTask = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(pingInterval)) } catch { return }
                guard self.generation == token, self.ready, !self.stopped else { return }
                self.sendKeepalive(token: token, deliver: deliver)
            }
        }
    }

    private func resetLiveness(_ token: UInt64) {
        guard token == generation else { return }
        livenessDeadline?.cancel()
        livenessToken += 1
        let expected = livenessToken
        livenessDeadline = Task {
            do { try await Task.sleep(for: .seconds(livenessTimeout)) } catch { return }
            guard !Task.isCancelled, self.generation == token, self.livenessToken == expected else { return }
            await self.retire(RouteFailure(state: .reconnecting), token: token)
        }
    }

    private func recordPing(_ id: UInt64, at now: ContinuousClock.Instant) {
        if pendingPings.count >= Self.maxPendingPings { pendingPings.removeFirst() }
        pendingPings.append((id, now))
    }

    private func takePing(_ id: UInt64) -> ContinuousClock.Instant? {
        guard let index = pendingPings.firstIndex(where: { $0.id == id }) else { return nil }
        let sentAt = pendingPings[index].sentAt
        pendingPings.removeSubrange(0...index)
        return sentAt
    }

    private func sendKeepalive(token: UInt64, deliver: @escaping @Sendable (HostEvent) async -> Void) {
        guard token == generation, ready, !stopped, let route = activeRoute else { return }
        let hasCompanionPing = features.contains("ping")
        if hasCompanionPing {
            let id = nextID; nextID += 1
            if (try? enqueue(.ping(.init(id: id)))) != nil {
                wakeWriter(token)
            }
        }
        fallbackPingSequence += 1
        let sequence = fallbackPingSequence
        Task {
            let began = ContinuousClock.now
            guard await route.sendPing() else { return }
            let ms = Self.milliseconds(from: began, to: .now)
            self.pongReceived(token: token, sequence: sequence, milliseconds: ms, emitLatency: !hasCompanionPing, deliver: deliver)
        }
    }

    private func pongReceived(token: UInt64, sequence: UInt64, milliseconds: Int, emitLatency: Bool, deliver: @escaping @Sendable (HostEvent) async -> Void) {
        guard token == generation, ready, !stopped else { return }
        resetLiveness(token)
        guard emitLatency, sequence > latestFallbackPongSequence else { return }
        latestFallbackPongSequence = sequence
        enqueueDelivery(.event(.latency(milliseconds)), deliver: deliver)
    }

    func probe() async {
        guard !stopped, !Task.isCancelled else { return }
        if let sleep = backoffSleep {
            let startRun = runSequence
            let expectedEpoch = policyEpoch
            let plan = await planProvider()
            guard !stopped, !Task.isCancelled, runSequence == startRun, policyEpoch == expectedEpoch else { return }
            if backoffSleep == sleep {
                let hasDirect = plan.targets.contains(where: \.isDirect)
                if !hasDirect, let retryDeadline, ContinuousClock.now < retryDeadline { return }
                wakeBackoff = true
                sleep.cancel()
                return
            }
        }
        guard ready else {
            if backoffSleep == nil && inDialPlan { pendingImmediateRetryToken = dialRoundToken }
            return
        }
        if let existing = probeTask {
            await existing.value
            return
        }
        let token = generation
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performProbe(token: token)
        }
        probeTask = task
        await task.value
    }

    func probeActiveRoute(_ expected: RouteKind, timeout: Double = 6) async -> DirectProbeResult? {
        let currentKind = activeTarget?.kind ?? (singleRoute != nil ? .relay : nil)
        guard !stopped, ready, currentKind == expected, let route = activeRoute else { return nil }
        let effectiveTimeout = max(0.05, timeout)
        let token = generation

        if features.contains("ping") {
            let pingID = nextID
            nextID += 1
            do {
                try enqueue(.ping(.init(id: pingID)))
            } catch {
                return .unreachable(AppLocale.string("Couldn’t verify Runner relay connection."))
            }
            let sentAt = ContinuousClock.now
            let waiter = ActiveRouteProbeWaiter(sentAt: sentAt)
            activeRouteProbeWaiters[pingID] = waiter
            wakeWriter(token)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard waiter.install(continuation: continuation) else { return }
                    let deadline = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(effectiveTimeout)) } catch { return }
                        await self?.expireActiveRouteProbe(pingID, timeout: effectiveTimeout)
                    }
                    waiter.attach(deadline: deadline)
                }
            } onCancel: {
                waiter.resolve(.unreachable(AppLocale.string("Verification cancelled.")))
                Task { [weak self] in
                    await self?.removeActiveRouteProbe(pingID)
                }
            }
        }

        let start = ContinuousClock.now
        let holder = ProbeOutcomeHolder()
        let alive = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let state = ProbeOutcome(continuation: continuation)
                if holder.set(state) {
                    state.resolve(false)
                    return
                }
                let ping = Task { state.resolve(await route.sendPing()) }
                let deadline = Task {
                    do { try await Task.sleep(for: .seconds(effectiveTimeout)) } catch { return }
                    state.resolve(false)
                }
                state.attach(ping: ping, deadline: deadline)
            }
        } onCancel: {
            holder.cancel()
        }
        if Task.isCancelled {
            return .unreachable(AppLocale.string("Verification cancelled."))
        }
        let elapsed = Self.milliseconds(from: start, to: .now)
        if alive {
            return .reachable(milliseconds: elapsed)
        }
        if elapsed >= Int(effectiveTimeout * 900) {
            let seconds = Int(ceil(effectiveTimeout))
            return .timedOut(AppLocale.string("Timed out reaching Runner relay after \(seconds) s."))
        }
        return .unreachable(AppLocale.string("Couldn’t verify Runner relay connection."))
    }

    private func expireActiveRouteProbe(_ pingID: UInt64, timeout: Double) {
        guard let waiter = activeRouteProbeWaiters.removeValue(forKey: pingID) else { return }
        let seconds = Int(ceil(timeout))
        waiter.resolve(.timedOut(AppLocale.string("Timed out reaching Runner relay after \(seconds) s.")))
    }

    private func removeActiveRouteProbe(_ pingID: UInt64) {
        activeRouteProbeWaiters.removeValue(forKey: pingID)
    }

    func notifyPolicyChanged() async {
        guard !stopped, !Task.isCancelled else { return }
        resetDirectRetries()
        policyEpoch &+= 1
        let expectedEpoch = policyEpoch
        let startGeneration = generation
        let startBackoffSleep = backoffSleep
        let plan = await planProvider()
        guard !stopped, !Task.isCancelled, policyEpoch == expectedEpoch, generation == startGeneration else { return }

        if !activeDials.isEmpty || activeRaceChannel != nil {
            let dials = Array(activeDials)
            for (dialID, dial) in dials where !plan.allows(dial.target) {
                guard !stopped, !Task.isCancelled, policyEpoch == expectedEpoch, generation == startGeneration else { return }
                guard activeDials[dialID] != nil else { continue }
                policyCancelledDials.insert(dialID)
                evictCachedRelayIfMatches(dial.route)
                dial.cancel()
                await dial.route.close()
            }
            guard !stopped, !Task.isCancelled, policyEpoch == expectedEpoch, generation == startGeneration else { return }
            activeRaceChannel?.yield(.policyChanged)
            return
        }

        if let backoffSleep {
            guard startBackoffSleep == nil || backoffSleep == startBackoffSleep else { return }
            let hasDirect = plan.targets.contains(where: \.isDirect)
            if !plan.targets.isEmpty, !hasDirect, let retryDeadline, ContinuousClock.now < retryDeadline { return }
            wakeBackoff = true
            backoffSleep.cancel()
            return
        }
        guard ready, let currentTarget = activeTarget else { return }

        if !plan.allows(currentTarget) {
            // Active route was disabled, signed out, or its manual endpoint changed.
            // Move immediately without paused state or backoff, awaiting clean close first.
            localRouteDisabledSkip = .some(nil)
            if let routeToClose = activeRoute {
                beginRouteClose(routeToClose)
            }
            return
        }

        let higher = plan.higherTargets(than: currentTarget)
        higherProbeTimer?.cancel()
        higherProbeTimer = nil
        higherProbeTask?.cancel()
        higherProbeTask = nil
        cancelInFlightHigherWatch()
        if let probeRoute = higherProbeRoute {
            higherProbeRoute = nil
            Task { await probeRoute.shutdown() }
        }
        if !higher.isEmpty {
            scheduleHigherRouteProbeIfNeeded(token: startGeneration, immediate: true, higherTargets: higher)
        }
    }

    private func performProbe(token: UInt64) async {
        defer { if generation == token { probeTask = nil } }
        guard token == generation, ready, !stopped else { return }
        let alive = await raceTransportPing(timeout: probeTimeout)
        guard token == generation, ready, !stopped else { return }
        if alive {
            resetLiveness(token)
            if let currentTarget = activeTarget {
                let expectedEpoch = policyEpoch
                let plan = await planProvider()
                guard token == generation, policyEpoch == expectedEpoch, ready, !stopped, !Task.isCancelled else { return }
                let higher = plan.higherTargets(than: currentTarget)
                if !higher.isEmpty {
                    higherProbeTimer?.cancel()
                    higherProbeTimer = nil
                    higherProbeTask?.cancel()
                    higherProbeTask = nil
                    cancelInFlightHigherWatch()
                    if let probeRoute = higherProbeRoute {
                        higherProbeRoute = nil
                        Task { await probeRoute.shutdown() }
                    }
                    scheduleHigherRouteProbeIfNeeded(token: token, immediate: true, higherTargets: higher)
                }
            }
        } else {
            immediateReconnectAfterProbe = true
            await retire(RouteFailure(state: .reconnecting), token: token)
        }
    }

    private func raceTransportPing(timeout: Double) async -> Bool {
        guard let route = self.activeRoute else { return false }
        return await withCheckedContinuation { continuation in
            let state = ProbeOutcome(continuation: continuation)
            let ping = Task { state.resolve(await route.sendPing()) }
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                state.resolve(false)
            }
            state.attach(ping: ping, deadline: deadline)
        }
    }

    private func check(_ token: UInt64) throws {
        guard token == generation, !stopped, !Task.isCancelled else { throw RouteFailure(state: .reconnecting) }
    }

    private func enqueue(_ message: Companion.ClientMessage, scroll: QueuedScroll? = nil) throws {
        let bytes = try JSONEncoder().encode(message)
        guard queuedBytes + bytes.count <= 1_048_576 else { throw RouteFailure(state: .busy) }
        let pingID: UInt64? = if case .ping(let ping) = message { ping.id } else { nil }
        outgoing.append((bytes, pingID, scroll)); queuedBytes += bytes.count
        switch message {
        case .input(let input): echo.input(input.session, at: .now)
        case .attach(let attach): echo.forget(attach.session)
        case .detach(let detach): echo.forget(detach.session)
        default: break
        }
    }

    private func reportEcho() {
        guard let report = echo.report(at: .now) else { return }
        Self.logger.info("echo_ms=\(report.milliseconds) samples=\(report.samples)")
        echoLogDeadline?.cancel()
        let token = generation
        echoLogDeadline = Task {
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard self.generation == token else { return }
            self.echoLogDeadline = nil
            self.reportEcho()
        }
    }

    private func wakeWriter(_ token: UInt64) {
        guard token == generation, !stopped, channel != nil, writer == nil else { return }
        nextWriter += 1
        let id = nextWriter
        writer = (id, Task { await self.runWriter(id: id, token: token) })
    }

    private func runWriter(id: UInt64, token: UInt64) async {
        while generation == token, !stopped, channel != nil, !Task.isCancelled {
            let startProgress = channelProgress
            let blocked: Bool
            do {
                blocked = try await writeFrames(token)
            } catch is CancellationError {
                break
            } catch {
                await retire(Self.failure(error), token: token, waitForWriter: false)
                break
            }
            guard generation == token, !stopped, channel != nil, !Task.isCancelled else { break }
            if startProgress != channelProgress || (!blocked && (!outgoing.isEmpty || sendingMessage)) {
                continue
            }
            if writer?.id == id { writer = nil }
            #if DEBUG
            if let observe = writeObserver, observe.blocked == blocked {
                writeObserver = nil
                await observe.action()
            }
            #endif
            return
        }
        if writer?.id == id { writer = nil }
    }

    private func writeFrames(_ token: UInt64) async throws -> Bool {
        while token == generation, channel != nil, let route = activeRoute, !Task.isCancelled {
            if !sendingMessage, !outgoing.isEmpty {
                let item = outgoing.removeFirst(); queuedBytes -= item.bytes.count
                try channel?.queue(item.bytes); sendingMessage = true; sendingPingID = item.pingID
                sendingScroll = item.scroll
            }
            // Credit can stall the writer after submission. Once the first byte leaves, finish the message.
            if let scroll = sendingScroll, !scroll.dispatch.isCurrent {
                channel?.discardUnsentOutgoing()
                sendingScroll = nil
                sendingMessage = false
                finish(scroll.id, .success(.null))
                continue
            }
            let queuedBefore = channel?.outgoingMessageBytes ?? 0
            guard let frame = try channel?.nextFrame() else {
                if sendingMessage, channel?.hasOutgoingMessage == false { sendingMessage = false; sendingPingID = nil; continue }
                return sendingMessage
            }
            let queuedAfter = channel?.outgoingMessageBytes ?? 0
            if queuedAfter < queuedBefore { sendingScroll = nil }
            if queuedAfter < queuedBefore, let pingID = sendingPingID {
                sendingPingID = nil
                recordPing(pingID, at: .now)
            }
            try await route.send(frame)
            guard token == generation else { throw CancellationError() }
            if channel?.hasOutgoingMessage == false { sendingMessage = false; sendingPingID = nil }
        }
        throw CancellationError()
    }

    func stop(detaching sessions: [String]) async {
        await stop(detaching: sessions, cleanClose: false)
    }

    func stop(detaching sessions: [String], cleanClose: Bool) async {
        resetDirectRetries()
        stopped = true; ready = false; policyEpoch &+= 1; failPending()
        wakeBackoff = false; retryDeadline = nil; relayRetryDeadline = nil; backoffSleep?.cancel(); backoffSleep = nil
        higherProbeTimer?.cancel(); higherProbeTimer = nil
        higherProbeTask?.cancel(); higherProbeTask = nil

        if cleanClose {
            // Preserve the route's clean close handshake and settle window without sending Detach
            // so the host parks streams in LingerStore and releases control immediately.
            let stray = pendingSwitch
            pendingSwitch = nil
            let routeToClose = activeRoute ?? closingRoute
            if pendingRouteClose == nil, let routeToClose {
                beginRouteClose(routeToClose)
            }
            let writing = resetChannel()
            retryDeadline = nil
            relayRetryDeadline = nil
            if let stray {
                await disposePendingHigher(stray.pendingHigher)
                await disposeRoute(stray.route, target: stray.target)
            }
            if let routeToClose {
                await finishPendingClose(fallback: routeToClose, clean: true)
                await routeToClose.shutdown()
            } else if let closeTask = pendingRouteClose {
                await closeTask.value
                if pendingRouteClose == closeTask {
                    pendingRouteClose = nil
                    closingRoute = nil
                }
            }
            await shutdownAllRoutes()
            await writing?.value
            await drainDeliveries()
            return
        }

        pendingRouteClose?.cancel(); pendingRouteClose = nil
        if let closing = closingRoute {
            closingRoute = nil
            await closing.shutdown()
        }
        if let stray = pendingSwitch {
            pendingSwitch = nil
            await disposePendingHigher(stray.pendingHigher)
            await disposeRoute(stray.route, target: stray.target)
        }
        outgoing = []; queuedBytes = 0; sendingPingID = nil
        if channel != nil, !sessions.isEmpty, let route = activeRoute {
            let token = generation
            flushingDetach = true
            let deadline = Task {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                await self.expireDetachFlush(token: token, route: route)
            }
            defer {
                deadline.cancel()
                endDetachFlush()
            }
            if let activeWriter = writer {
                writer = nil
                activeWriter.task.cancel()
                await activeWriter.task.value
            }
            if generation == token, flushingDetach, channel != nil, activeRoute != nil {
                channel?.discardUnsentOutgoing()
                sendingMessage = channel?.hasOutgoingMessage == true
                sendingPingID = nil; sendingScroll = nil
                outgoing = []; queuedBytes = 0
                for session in sessions { let id = nextID; nextID += 1; try? enqueue(.detach(.init(id: id, session: session))) }
                nextWriter += 1
                let detachWriter = Task { await self.flushDetaches(token: token) }
                writer = (nextWriter, detachWriter)
                await detachWriter.value
            }
        }
        let activeToShutdown = activeRoute
        let writing = resetChannel()
        retryDeadline = nil
        relayRetryDeadline = nil
        await activeToShutdown?.shutdown()
        await shutdownAllRoutes()
        await writing?.value
        await drainDeliveries()
    }

    private func flushDetaches(token: UInt64) async {
        while generation == token, flushingDetach, channel != nil, activeRoute != nil, !Task.isCancelled {
            let startProgress = channelProgress
            let blocked: Bool
            do {
                blocked = try await writeFrames(token)
            } catch {
                return
            }
            guard generation == token, flushingDetach, channel != nil, activeRoute != nil, !Task.isCancelled else {
                return
            }
            if !blocked && outgoing.isEmpty && !sendingMessage {
                return
            }
            if startProgress != channelProgress {
                continue
            }
            await waitForDetachProgress(token: token, since: startProgress)
        }
    }

    private func waitForDetachProgress(token: UInt64, since progress: UInt64) async {
        guard generation == token, flushingDetach, channelProgress == progress, !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard self.generation == token, self.flushingDetach, self.channelProgress == progress, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                self.detachProgressWaiter?.resume()
                self.detachProgressWaiter = continuation
            }
        } onCancel: {
            Task { await self.wakeDetachFlush() }
        }
    }

    private func wakeDetachFlush() {
        let waiter = detachProgressWaiter
        detachProgressWaiter = nil
        waiter?.resume()
    }

    private func endDetachFlush() {
        flushingDetach = false
        wakeDetachFlush()
    }

    private func expireDetachFlush(token: UInt64, route: any ChannelRoute) async {
        guard generation == token else { return }
        endDetachFlush()
        await route.close()
    }
}

private final class ProbeOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var pingTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var resolved = false

    init(continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func attach(ping: Task<Void, Never>, deadline: Task<Void, Never>) {
        let shouldCancel = lock.withLock {
            if resolved { return true }
            pingTask = ping
            deadlineTask = deadline
            return false
        }
        if shouldCancel {
            ping.cancel()
            deadline.cancel()
        }
    }

    func resolve(_ value: Bool) {
        let (cont, ping, deadline) = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !resolved else { return (nil, nil, nil) }
            resolved = true
            let c = continuation
            continuation = nil
            let p = pingTask
            let d = deadlineTask
            pingTask = nil
            deadlineTask = nil
            return (c, p, d)
        }
        deadline?.cancel()
        if !value { ping?.cancel() }
        cont?.resume(returning: value)
    }
}

private final class ProbeOutcomeHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: ProbeOutcome?
    private var cancelled = false

    func set(_ value: ProbeOutcome) -> Bool {
        lock.withLock {
            if cancelled { return true }
            outcome = value
            return false
        }
    }

    func cancel() {
        let current = lock.withLock { () -> ProbeOutcome? in
            cancelled = true
            let value = outcome
            outcome = nil
            return value
        }
        current?.resolve(false)
    }
}

private final class ActiveRouteProbeWaiter: @unchecked Sendable {
    let sentAt: ContinuousClock.Instant
    private let lock = NSLock()
    private var continuation: CheckedContinuation<DirectProbeResult, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var resolvedResult: DirectProbeResult?

    init(sentAt: ContinuousClock.Instant) {
        self.sentAt = sentAt
    }

    func install(continuation: CheckedContinuation<DirectProbeResult, Never>) -> Bool {
        let alreadyResolved: DirectProbeResult? = lock.withLock {
            if let resolvedResult { return resolvedResult }
            self.continuation = continuation
            return nil
        }
        if let alreadyResolved {
            continuation.resume(returning: alreadyResolved)
            return false
        }
        return true
    }

    func attach(deadline: Task<Void, Never>) {
        let shouldCancel = lock.withLock { () -> Bool in
            if resolvedResult != nil { return true }
            deadlineTask = deadline
            return false
        }
        if shouldCancel { deadline.cancel() }
    }

    func resolve(_ result: DirectProbeResult) {
        let (cont, deadline) = lock.withLock { () -> (CheckedContinuation<DirectProbeResult, Never>?, Task<Void, Never>?) in
            guard resolvedResult == nil else { return (nil, nil) }
            resolvedResult = result
            let c = continuation
            continuation = nil
            let d = deadlineTask
            deadlineTask = nil
            return (c, d)
        }
        deadline?.cancel()
        cont?.resume(returning: result)
    }
}

extension Companion.ClientMessage {
    func supported(by features: Set<String>) -> Bool {
        switch self {
        case .uploadStart, .uploadChunk, .uploadCancel: features.contains("upload")
        case .terminalPasteUploads: features.canPastePhotos
        case .attachmentFetch: features.canReadPhotos
        case .post(let request) where request.uploads != nil: features.canPostPhotos
        default: features.contains(requestName)
        }
    }

    var uploadTimeout: Bool {
        switch self {
        case .uploadStart, .uploadChunk, .uploadCancel, .terminalPasteUploads: true
        case .post(let request): request.uploads != nil
        default: false
        }
    }

    var requestName: String {
        switch self {
        case .uploadStart: "uploadStart"; case .uploadChunk: "uploadChunk"; case .uploadCancel: "uploadCancel"
        case .terminalPasteUploads: "terminalPasteUploads"; case .attachmentFetch: "attachmentFetch"
        case .hello: "hello"; case .overview: "overview"; case .feed: "feed"; case .follow: "follow"; case .unfollow: "unfollow"
        case .answer: "answer"; case .dismissQuestion: "dismissQuestion"; case .reopenQuestion: "reopenQuestion"; case .post: "post"; case .attach: "attach"; case .input: "input"; case .takeControl: "takeControl"; case .viewport: "viewport"; case .detach: "detach"
        case .stopMission: "stopMission"; case .resumeMission: "resumeMission"; case .linkMission: "linkMission"; case .unlinkMission: "unlinkMission"
        case .close: "close"; case .stop: "stop"; case .markViewed: "markViewed"; case .resume: "resume"; case .restart: "restart"; case .fork: "fork"
        case .rename: "rename"; case .archive: "archive"; case .pin: "pin"
        case .catalog: "catalog"; case .crew: "crew"; case .role: "role"; case .startChat: "startChat"; case .startMission: "startMission"; case .startShell: "startShell"; case .move: "move"
        case .createProject: "createProject"; case .deleteProject: "deleteProject"; case .folders: "folders"
        case .layout: "layout"; case .ping: "ping"
        }
    }
}
