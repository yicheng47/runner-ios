import CryptoKit
import Foundation
import Network
import os
import Testing
@testable import Runner

actor AsyncGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cancellableWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitCancellable() async -> Bool {
        if released { return true }
        if Task.isCancelled { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if released {
                    cont.resume(returning: true)
                } else if Task.isCancelled {
                    cont.resume(returning: false)
                } else {
                    cancellableWaiters[id] = cont
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func wait(timeout: Duration) async -> Bool {
        if released { return true }
        let waitTask = Task { await self.waitCancellable() }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            waitTask.cancel()
        }
        let result = await waitTask.value
        timer.cancel()
        return result
    }

    private func cancelWaiter(_ id: UUID) {
        if let cont = cancellableWaiters.removeValue(forKey: id) {
            cont.resume(returning: false)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
        let pendingCancellable = cancellableWaiters.values
        cancellableWaiters.removeAll()
        for waiter in pendingCancellable { waiter.resume(returning: true) }
    }
}

private final class GatedLanDirectoryProtocol: URLProtocol, @unchecked Sendable {
    private struct Entry: Sendable {
        let data: Data
        let gate: DispatchSemaphore
        let arrived: AsyncGate
    }
    private static let entries = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])

    static func register(domain: String, data: Data) -> (arrived: AsyncGate, release: DispatchSemaphore) {
        let gate = DispatchSemaphore(value: 0)
        let arrived = AsyncGate()
        entries.withLock { $0["\(domain).test"] = Entry(data: data, gate: gate, arrived: arrived) }
        return (arrived, gate)
    }

    static func remove(domain: String) {
        let entry = entries.withLock { $0.removeValue(forKey: "\(domain).test") }
        entry?.gate.signal()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let entry = Self.entries.withLock { $0[host] }
        let url = request.url!
        let client = self.client
        let req = self
        DispatchQueue.global().async {
            if let entry {
                Task { await entry.arrived.release() }
                _ = entry.gate.wait(timeout: .now() + 5)
            }
            let data = entry?.data ?? Data("{\"hosts\":[]}".utf8)
            client?.urlProtocol(req, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(req, didLoad: data)
            client?.urlProtocolDidFinishLoading(req)
        }
    }
    override func stopLoading() {}
}

actor ScriptedNoiseRoute: ChannelRoute {
    enum PingMode: Sendable {
        case normal
        case fail
        case hang
    }

    enum Mode: Sendable {
        case connect(hostPrivateKey: Data, welcome: Companion.Welcome, resumeSupported: Bool)
        case gatedConnect(AsyncGate, hostPrivateKey: Data, welcome: Companion.Welcome, resumeSupported: Bool)
        case failThenConnect(firstFailure: RouteFailure, hostPrivateKey: Data, welcome: Companion.Welcome, resumeSupported: Bool)
        case pair(hostPrivateKey: Data, secret: String, welcome: Companion.Welcome, mode: PairMode = .link)
        case hangOpen
        case hangAfterOpen
        case failOpen(ConnectionState)
        case failOpenFailure(RouteFailure)
        case gatedFailOpen(AsyncGate, RouteFailure)
        case gatedFailIgnoreCancel(AsyncGate, RouteFailure)
        case reject(ChannelReject)
    }

    private let mode: Mode
    private let onOpen: (@Sendable () async -> Void)?
    private let onCloseCleanly: (@Sendable () async -> Void)?
    private let closeCleanlyGate: AsyncGate?
    private let onCloseCleanlyFinished: (@Sendable () async -> Void)?
    private let onRequest: (@Sendable (Companion.ClientMessage) async -> Void)?
    private var records: Records?
    private var pairResponder: PairResponder?
    private var frames: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = true
    private var phase = 0
    private var pingMode: PingMode = .normal
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private(set) var closeCleanlyCount = 0
    private(set) var shutdownCount = 0
    private(set) var pingCount = 0
    private(set) var sentFrameKinds: [UInt8] = []
    private(set) var pairedClientPublicKeys: [Data] = []
    private(set) var receivedRequests: [Companion.ClientMessage] = []
    private var resumeResult: Bool

    init(
        mode: Mode,
        resumeResult: Bool = true,
        pingMode: PingMode = .normal,
        onOpen: (@Sendable () async -> Void)? = nil,
        onCloseCleanly: (@Sendable () async -> Void)? = nil,
        closeCleanlyGate: AsyncGate? = nil,
        onCloseCleanlyFinished: (@Sendable () async -> Void)? = nil,
        onRequest: (@Sendable (Companion.ClientMessage) async -> Void)? = nil
    ) {
        self.mode = mode
        self.resumeResult = resumeResult
        self.pingMode = pingMode
        self.onOpen = onOpen
        self.onCloseCleanly = onCloseCleanly
        self.closeCleanlyGate = closeCleanlyGate
        self.onCloseCleanlyFinished = onCloseCleanlyFinished
        self.onRequest = onRequest
    }

    func setPingMode(_ next: PingMode) {
        pingMode = next
    }

    func open() async throws {
        openCount += 1
        closed = false
        phase = 0
        frames = []
        records = nil
        pairResponder = nil
        await onOpen?()
        switch mode {
        case .hangOpen:
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                waiter = nil
                Task {
                    // Suspend until closed or cancelled.
                    while !self.closed && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    cont.resume(throwing: RouteFailure(state: .reconnecting))
                }
            }
        case .failOpen(let state):
            closed = true
            throw RouteFailure(state: state)
        case .failOpenFailure(let failure):
            closed = true
            throw failure
        case .gatedConnect(let gate, _, _, _):
            let proceeded = await gate.waitCancellable()
            guard proceeded, !closed, !Task.isCancelled else {
                closed = true
                throw RouteFailure(state: .reconnecting)
            }
        case .gatedFailOpen(let gate, let failure):
            _ = await gate.waitCancellable()
            closed = true
            throw failure
        case .gatedFailIgnoreCancel(let gate, let failure):
            await gate.wait()
            closed = true
            throw failure
        case .failThenConnect(let firstFailure, _, _, _):
            if openCount == 1 {
                closed = true
                throw firstFailure
            }
        default:
            break
        }
    }

    func send(_ frame: Data) async throws {
        guard !closed else { throw RouteFailure(state: .disconnected) }
        if let kind = frame.first { sentFrameKinds.append(kind) }
        switch mode {
        case .hangAfterOpen:
            return
        case .reject(let reject):
            emit(reject.frame)
            return
        case .failOpen(let state):
            throw RouteFailure(state: state)
        case .failOpenFailure(let failure):
            throw failure
        case .gatedFailOpen(_, let failure),
             .gatedFailIgnoreCancel(_, let failure):
            throw failure
        case .hangOpen:
            throw RouteFailure(state: .disconnected)
        case .connect(let hostPrivateKey, let welcome, _),
             .gatedConnect(_, let hostPrivateKey, let welcome, _),
             .failThenConnect(_, let hostPrivateKey, let welcome, _):
            if phase == 0 {
                phase = 1
                let (reply, transport) = try Self.acceptIK(frame: frame, hostPrivateKey: hostPrivateKey)
                records = Records(NoiseTransport(sending: transport.receiving, receiving: transport.sending))
                emit(reply)
                return
            }
            try await handleTransportFrame(frame, welcome: welcome)
        case .pair(let hostPrivateKey, let secret, let welcome, let pairMode):
            if phase == 0 {
                phase = 1
                let (responder, reply) = try PairResponder.reply(mode: pairMode, frame: frame, hostPrivateKey: hostPrivateKey, secret: secret)
                pairResponder = responder
                emit(reply)
                return
            }
            if phase == 1 {
                phase = 2
                guard var responder = pairResponder else { throw ChannelReject.badHandshake }
                let (transport, clientPublicKey) = try responder.finish(frame: frame)
                pairResponder = nil
                pairedClientPublicKeys.append(clientPublicKey)
                records = Records(NoiseTransport(sending: transport.receiving, receiving: transport.sending))
                return
            }
            try await handleTransportFrame(frame, welcome: welcome)
        }
    }

    private func handleTransportFrame(_ frame: Data, welcome: Companion.Welcome) async throws {
        guard var recs = records else { throw ChannelReject.badHandshake }
        let received = try recs.receive(frame)
        if let received {
            let request = try JSONDecoder().decode(Companion.ClientMessage.self, from: received.data)
            receivedRequests.append(request)
            recs.handled(received.receipt)
            await onRequest?(request)
            let reply: Companion.HostMessage? = switch request {
            case .hello:
                .welcome(welcome)
            case .overview(let req):
                .result(.init(id: req.id, result: try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(MockData.empty))))
            case .attach(let req):
                if req.resume != nil && resumeResult {
                    .result(.init(id: req.id, result: .object(["resumed": .bool(true)])))
                } else {
                    .result(.init(id: req.id, result: .null))
                }
            case .ping(let req):
                .pong(.init(id: req.id))
            default:
                nil
            }
            if let reply {
                try recs.queue(JSONEncoder().encode(reply))
            }
        }
        while let out = try recs.nextFrame() {
            emit(out)
        }
        records = recs
    }

    func push(_ message: Companion.HostMessage) throws {
        guard var recs = records else { return }
        try recs.queue(JSONEncoder().encode(message))
        while let out = try recs.nextFrame() {
            emit(out)
        }
        records = recs
    }

    func receive() async throws -> Data {
        guard !closed else { throw RouteFailure(state: .disconnected) }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func sendPing() async -> Bool {
        pingCount += 1
        guard !closed else { return false }
        switch pingMode {
        case .normal:
            return true
        case .fail:
            return false
        case .hang:
            while !closed && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
            }
            return false
        }
    }

    func close() async {
        closeCount += 1
        closed = true
        waiter?.resume(throwing: RouteFailure(state: .disconnected))
        waiter = nil
    }

    func shutdown() async {
        shutdownCount += 1
        await close()
    }

    func closeCleanly() async {
        closeCleanlyCount += 1
        await onCloseCleanly?()
        await close()
        if let closeCleanlyGate {
            await closeCleanlyGate.wait()
        }
        await onCloseCleanlyFinished?()
    }

    private func emit(_ frame: Data) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: frame)
        } else {
            frames.append(frame)
        }
    }

    private static func acceptIK(frame: Data, hostPrivateKey: Data) throws -> (Data, NoiseTransport) {
        let body = try ChannelFrame.body(frame, kind: .connect)
        guard body.count == 96 else { throw ChannelReject.badHandshake }
        var noise = try NoiseHandshake(pairing: nil, privateKey: hostPrivateKey)
        noise.mixHash(noise.local.publicKey.rawRepresentation)
        let remoteE = body.subdata(in: 0..<32)
        noise.mixHash(remoteE)
        try noise.dh(noise.local, remoteE)
        let remoteS = try noise.decrypt(body.subdata(in: 32..<80))
        try noise.dh(noise.local, remoteS)
        guard try noise.decrypt(body.subdata(in: 80..<96)).isEmpty else { throw ChannelReject.badHandshake }
        let e = noise.ephemeral.publicKey.rawRepresentation
        noise.mixHash(e)
        try noise.dh(noise.ephemeral, remoteE)
        try noise.dh(noise.ephemeral, remoteS)
        let tag = try noise.encrypt(Data())
        return (ChannelFrame.make(.accept, e + tag), noise.split())
    }

    private struct PairResponder: Sendable {
        var noise: NoiseHandshake
        var cpace: Cpace
        var sid: Data
        var clientShare: Data
        var remoteE: Data

        static func reply(mode: PairMode, frame: Data, hostPrivateKey: Data, secret: String) throws -> (Self, Data) {
            let body = try ChannelFrame.body(frame, kind: mode.kind)
            guard body.count == 96 else { throw ChannelReject.badHandshake }
            let sid = body.subdata(in: 0..<16)
            let clientShare = body.subdata(in: 16..<48)
            let remoteE = body.subdata(in: 48..<80)
            let emptyCiphertext = body.subdata(in: 80..<96)
            var noise = try NoiseHandshake(pairing: mode, privateKey: hostPrivateKey)
            noise.mixHash(remoteE)
            noise.mixKey(remoteE)
            guard try noise.decrypt(emptyCiphertext).isEmpty else { throw ChannelReject.badHandshake }
            let e = noise.ephemeral.publicKey.rawRepresentation
            noise.mixHash(e)
            noise.mixKey(e)
            try noise.dh(noise.ephemeral, remoteE)
            let encS = try noise.encrypt(noise.local.publicKey.rawRepresentation)
            try noise.dh(noise.local, remoteE)
            let emptyTag = try noise.encrypt(Data())
            let cpace = try Cpace(password: Data(secret.utf8), context: mode.prologue, sid: sid, scalar: Data(repeating: 7, count: 32))
            let reply = ChannelFrame.make(.pairReply, cpace.share + e + encS + emptyTag)
            return (Self(noise: noise, cpace: cpace, sid: sid, clientShare: clientShare, remoteE: remoteE), reply)
        }

        mutating func finish(frame: Data) throws -> (NoiseTransport, Data) {
            let body = try ChannelFrame.body(frame, kind: .pairFinish)
            guard body.count >= 48 else { throw ChannelReject.badHandshake }
            let remoteS = try noise.decrypt(body.subdata(in: 0..<48))
            try noise.dh(noise.ephemeral, remoteS)
            let isk = try cpace.isk(peer: clientShare, sid: sid, initiator: false)
            noise.mixPSK(Data(isk.prefix(32)))
            _ = try noise.decrypt(body.subdata(in: 48..<body.count))
            return (noise.split(), remoteS)
        }
    }
}

private actor TimelineRecorder {
    private(set) var entries: [String] = []
    func record(_ entry: String) { entries.append(entry) }
}

private actor RouteEventLog {
    private(set) var states: [ConnectionState] = []
    private(set) var routes: [RouteKind?] = []
    private(set) var switches: [RouteKind] = []
    private(set) var paired: PairedComputer?

    func receive(_ event: HostEvent) async {
        switch event {
        case .state(let state): states.append(state)
        case .route(let route, _): routes.append(route)
        case .routeSwitching: break
        case .routeSwitched(let route, _, _): switches.append(route)
        case .paired(let pairing, _): paired = pairing
        case .latency: break
        case .message(_, let applied): await applied.applied()
        }
    }
}

struct LanRouteTests {
    private static func makeIdentity() -> (hostPriv: Data, hostPub: Data, fingerprint: String, pairing: PairedComputer) {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let hostPriv = hostKey.rawRepresentation
        let hostPub = hostKey.publicKey.rawRepresentation
        let clientPriv = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let pairing = PairedComputer(privateKey: clientPriv, publicKey: hostPub, name: "Studio", pairedAt: Date())
        return (hostPriv, hostPub, pairing.fingerprint, pairing)
    }

    @Test func wireProtocolRoundTripsWelcomeLanAttachResumeAndClosingReasons() throws {
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "terminalResume"],
            lan: DirectEndpoint(address: "192.168.1.42", port: 41920),
            tailscale: nil
        )
        let encodedWelcome = try JSONEncoder().encode(Companion.HostMessage.welcome(welcome))
        let decodedWelcome = try JSONDecoder().decode(Companion.HostMessage.self, from: encodedWelcome)
        #expect(decodedWelcome == .welcome(welcome))

        let attachWithResume = Companion.AttachRequest(
            id: 7,
            session: "s1",
            cols: 80,
            rows: 24,
            control: WireValue(.take),
            history: nil,
            resume: 142
        )
        let attachJSON = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Companion.ClientMessage.attach(attachWithResume)))
        guard case .object(let fields) = attachJSON else { Issue.record("Expected object"); return }
        #expect(fields["resume"] == .integer(142))

        let attachWithoutResume = Companion.AttachRequest(
            id: 8,
            session: "s1",
            cols: 80,
            rows: 24,
            control: WireValue(.ifFree),
            history: nil
        )
        let omitJSON = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Companion.ClientMessage.attach(attachWithoutResume)))
        guard case .object(let omitFields) = omitJSON else { Issue.record("Expected object"); return }
        #expect(omitFields["resume"] == nil)

        for (raw, expected) in [("paused", Companion.ClosingReason.paused), ("routeDisabled", .routeDisabled), ("futureReason", .unknown)] {
            let data = Data(#"{"type":"closing","reason":"\#(raw)"}"#.utf8)
            guard case .closing(let closing) = try JSONDecoder().decode(Companion.HostMessage.self, from: data) else {
                Issue.record("Expected closing"); return
            }
            #expect(closing.reason.effective == expected)
        }
    }

    @Test func legacyAddressesSurviveAllOffPolicyRoundTrip() throws {
        let id = Self.makeIdentity()
        var directory = LocalComputerDirectory()
        directory.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "7", origin: CanonicalOrigin.defaultOrigin),
            pairedAt: Date(),
            lastSeenAt: nil
        )

        let lan = DirectEndpoint(address: "192.168.1.42")
        let ts = DirectEndpoint(address: "mac.tail.ts.net", port: 41921)
        directory.computers[id.fingerprint]?.lan = .init(endpoint: lan, autoLearned: true)
        directory.computers[id.fingerprint]?.tailscale = .init(endpoint: ts, autoLearned: false)
        let policy = ComputerRoutePolicy(useDefault: false, order: [.tailscale, .relay, .lan], disabled: RouteKind.supportedRoutes)
        try directory.setRouteOverride(fingerprint: id.fingerprint, policy: policy)
        let data = try JSONEncoder().encode(directory)
        let restored = try JSONDecoder().decode(LocalComputerDirectory.self, from: data)
        #expect(restored.isValid)
        #expect(restored.computers[id.fingerprint]?.routeOverride == policy)
        #expect(restored.computers[id.fingerprint]?.lan?.endpoint == lan)
        #expect(restored.computers[id.fingerprint]?.tailscale?.endpoint == ts)
        #expect(restored.effectiveRoutes(for: id.fingerprint, globalOrder: [], hasUsableRelay: true).isEmpty)
    }

    @MainActor @Test func customizingAndResettingOrderOnlyNotifiesWhenEffectiveRoutesChange() async throws {
        let id = MockData.mac
        let account = try await MockAccount([.init(id: id, name: "Mac")]).start()
        defer { account.finish() }
        let hosts = account.hosts
        let host = try #require(hosts.computer(id))
        let connection = account.connection(id)
        let before = await connection.policyChanges
        try hosts.setRoutePolicy(.init(useDefault: false, order: [.relay, .lan, .tailscale]), for: id)
        #expect(host.routeOverride?.useDefault == false)
        #expect(hosts.effectiveRoutes(for: id) == [.relay])
        try hosts.setRoutePolicy(.init(), for: id)
        #expect(host.routeOverride == nil)
        await Task.yield()
        #expect(await connection.policyChanges == before)
        try hosts.applyTestRouteUpdate(for: id, lan: DirectEndpoint(address: "192.168.1.2"))
        for _ in 0..<50 where await connection.policyChanges == before { await Task.yield() }
        #expect(await connection.policyChanges == before + 1)
        try hosts.setRoutePolicy(.init(useDefault: false, order: [.relay, .lan, .tailscale]), for: id)
        for _ in 0..<50 where await connection.policyChanges == before + 1 { await Task.yield() }
        #expect(await connection.policyChanges == before + 2)
        #expect(hosts.effectiveRoutes(for: id) == [.relay, .lan])
    }

    @Test func routeOrderAllowsEveryConfiguredRouteOffAndReset() throws {
        let id = Self.makeIdentity()
        var directory = LocalComputerDirectory()
        directory.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "7", origin: CanonicalOrigin.defaultOrigin),
            lan: LearnedEndpoint(endpoint: .init(address: "192.168.1.42", port: 41920), autoLearned: true),
            pairedAt: Date(),
            lastSeenAt: nil
        )

        #expect(directory.effectiveRoutes(for: id.fingerprint, globalOrder: [.lan, .relay], hasUsableRelay: true) == [.lan, .relay])
        #expect(directory.effectiveRoutes(for: id.fingerprint, globalOrder: [.relay, .lan], hasUsableRelay: true) == [.relay, .lan])
        #expect(directory.effectiveRoutes(for: id.fingerprint, globalOrder: [.relay, .lan], hasUsableRelay: false) == [.lan])

        // Turning off relay keeps LAN usable.
        try directory.setRouteOverride(
            fingerprint: id.fingerprint,
            policy: ComputerRoutePolicy(useDefault: false, order: [.lan, .relay], disabled: [.relay])
        )
        #expect(directory.effectiveRoutes(for: id.fingerprint, globalOrder: [.relay, .lan], hasUsableRelay: true) == [.lan])

        try directory.setRouteOverride(fingerprint: id.fingerprint, policy: .init(disabled: [.lan, .relay]))
        #expect(directory.effectiveRoutes(for: id.fingerprint, globalOrder: [], hasUsableRelay: true).isEmpty)
        try directory.setRouteOverride(fingerprint: id.fingerprint, policy: .init(disabled: [.lan]))
        #expect(directory.effectiveRoutes(for: id.fingerprint, globalOrder: [], hasUsableRelay: false).isEmpty)

        // Restoring default clears the override.
        try directory.setRouteOverride(
            fingerprint: id.fingerprint,
            policy: ComputerRoutePolicy(useDefault: true, order: [], disabled: [])
        )
        #expect(directory.computers[id.fingerprint]?.routeOverride == nil)

        // PR 1 paired-computers.json without lan/tailscale/route_override still decodes cleanly.
        let pr1JSON = Data("""
        {
          "version": 1,
          "computers": {
            "\(id.fingerprint)": {
              "name": "Studio",
              "info": {"hostname": "Studio", "platform": "macos", "runnerVersion": "0.19.0"},
              "relay": {"host_id": "7", "origin": "\(CanonicalOrigin.defaultOrigin)"},
              "paired_at": "2026-10-24T00:00:00Z"
            }
          }
        }
        """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(LocalComputerDirectory.self, from: pr1JSON)
        #expect(decoded.isValid)
        #expect(decoded.computers[id.fingerprint]?.lan == nil)
        #expect(decoded.computers[id.fingerprint]?.routeOverride == nil)
    }

    @Test func lanBudgetTimesOutAndFallsThroughToRelay() async throws {
        let id = Self.makeIdentity()
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"])
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!

        let hangingLan = ScriptedNoiseRoute(mode: .hangAfterOpen)
        let workingRelay = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let log = RouteEventLog()

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan: hangingLan
                default: workingRelay
                }
            },
            directBudget: 0.12,
            higherProbeIntervals: [60, 60, 120]
        )

        let started = ContinuousClock.now
        let runTask = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await log.receive(event)
            }
        }
        for _ in 0..<200 where !(await log.states.contains(.connected)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsedMs = HostClient.milliseconds(from: started, to: .now)
        #expect(await log.states.contains(.connected))
        #expect(await log.routes.last == .relay)
        #expect(await hangingLan.openCount == 1)
        #expect(elapsedMs >= 100 && elapsedMs < 1_500)

        await client.stop()
        await runTask.value
    }

    @Test func directFailuresStayNeutralPreserveKeychainAndAvoidRevokedState() async throws {
        let id = Self.makeIdentity()
        let wrongHostKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"])
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!

        // 1) Direct unknownDevice + wrong host key on LAN fall through to Relay without emitting .unknownDevice or .keyMismatch.
        for badMode in [
            ScriptedNoiseRoute.Mode.reject(.unknownDevice),
            ScriptedNoiseRoute.Mode.connect(hostPrivateKey: wrongHostKey, welcome: welcome, resumeSupported: false)
        ] {
            let badLan = ScriptedNoiseRoute(mode: badMode)
            let goodRelay = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
            let log = RouteEventLog()
            let client = HostClient(
                planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
                routeFactory: { target in
                    switch target {
                    case .lan: badLan
                    default: goodRelay
                    }
                },
                directBudget: 0.2,
                higherProbeIntervals: [60]
            )
            let run = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                    await log.receive(event)
                }
            }
            for _ in 0..<200 where !(await log.states.contains(.connected)) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let states = await log.states
            #expect(states.contains(.connected))
            #expect(!states.contains(.unknownDevice))
            #expect(!states.contains(.keyMismatch))
            #expect(!states.contains(.badHandshake))
            #expect(await log.routes.last == .relay)
            await client.stop()
            await run.value
        }

        // 2) LAN-only unknownDevice stays neutral (.reconnecting), never revoked, and localNetworkDenied surfaces cleanly.
        let suite = "LanNeutral.\(UUID().uuidString)"
        let keychain = KeychainStore(service: suite)
        try keychain.saveComputer(id.pairing)
        defer { try? keychain.deleteComputer(fingerprint: id.fingerprint) }

        let deniedLan = ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
        let deniedLog = RouteEventLog()
        let deniedClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint)]) },
            routeFactory: { _ in deniedLan },
            directBudget: 0.2
        )
        await deniedClient.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
            await deniedLog.receive(event)
        }
        #expect(await deniedLog.states.last == .localNetworkDenied)
        #expect(!(await deniedLog.states.contains(.unknownDevice)))
        #expect(try keychain.computer(fingerprint: id.fingerprint) == id.pairing)
    }

    @MainActor @Test func higherRouteProbeBackoffAnd1263SwitchOrderWithTerminalResume() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "attach", "input", "viewport", "terminalResume"],
            lan: lanEndpoint
        )

        let timeline = TimelineRecorder()
        let lanAttempts = OSAllocatedUnfairLock(initialState: 0)
        let relayRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            onCloseCleanly: { await timeline.record("relay.closeCleanly") }
        )
        let lanSuccessRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            resumeResult: true,
            onRequest: { request in
                switch request {
                case .attach(let req):
                    await timeline.record("lan.attach(resume:\(req.resume.map(String.init) ?? "nil"))")
                case .overview:
                    await timeline.record("lan.overview")
                default:
                    break
                }
            }
        )

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan:
                    let attempt = lanAttempts.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    // Fail initial dial + first two scheduled probes (verifying probe escalation), succeed on probe #3 (4th LAN attempt).
                    if attempt < 4 {
                        return ScriptedNoiseRoute(mode: .failOpen(.reconnecting), onOpen: {
                            await timeline.record("lan.fail.\(attempt)")
                        })
                    }
                    return lanSuccessRoute
                default:
                    return relayRoute
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [0.04, 0.08, 0.12]
        )

        let info = AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        let host = HostStore(computer: info, pairing: id.pairing, connection: client)
        host.start()
        for _ in 0..<200 where host.state != .connected || host.activeRoute != .relay || host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.activeRoute == .relay)

        // Attach a terminal on Relay and give it snapshot + output + .you control.
        let terminal = host.terminal("s1")
        terminal.attach(columns: 60, rows: 24)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "s1"
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s1", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        let revisionBeforeSwitch = terminal.revision
        let replayBeforeSwitch = terminal.replay
        #expect(terminal.canInput)

        // Wait for escalating probe to succeed and switch to LAN via #1263.
        for _ in 0..<300 where host.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<100 where !(await timeline.entries.contains("lan.overview")) {
            try await Task.sleep(for: .milliseconds(10))
        }

        let events = await timeline.entries
        #expect(host.state == .connected)
        #expect(host.activeRoute == .lan)
        #expect(terminal.revision == revisionBeforeSwitch, "terminalResume must not reset Ghostty document or scroll position")
        #expect(terminal.replay == replayBeforeSwitch)
        #expect(terminal.canInput, "control must remain .you after resumed route switch")

        let closeIdx = try #require(events.firstIndex(of: "relay.closeCleanly"))
        let attachIdx = try #require(events.firstIndex(of: "lan.attach(resume:\(snapshot.seq))"))
        let overviewIdx = try #require(events.firstIndex(of: "lan.overview"))
        #expect(closeIdx < attachIdx, "#1263: close old channel cleanly before reattaching on new route")
        #expect(attachIdx < overviewIdx, "#1263: reattach terminals with terminalResume before refreshing overview")

        await host.stop()
    }

    @MainActor @Test func closingRouteDisabledFailsOverWithoutPausedWhileClosingPausedEntersPaused() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "terminalResume"]
        )

        // 1) Closing(.routeDisabled) on LAN moves directly to Relay without ever emitting .paused.
        let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let log = RouteEventLog()
        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan: lanRoute
                default: relayRoute
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [60]
        )
        let run = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await log.receive(event)
            }
        }
        for _ in 0..<200 where await log.routes.last != .lan {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await lanRoute.push(.closing(.init(reason: WireValue(.routeDisabled))))
        for _ in 0..<200 where await log.routes.last != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log.routes.last == .relay)
        #expect(!(await log.states.contains(.paused)))

        // 2) Closing(.paused) transitions cleanly into .paused state without flashing .reconnecting.
        try await relayRoute.push(.closing(.init(reason: WireValue(.paused))))
        for _ in 0..<200 where await log.states.last != .paused {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log.states.last == .paused)

        await client.stop()
        await run.value
    }

    @MainActor @Test func pairingOverLanWorksSignedOutAndAccountFreeLifecycleSurvivesSignOut() async throws {
        let id = Self.makeIdentity()
        let suite = "LanPairSignedOut.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let secret = "AbCdEfGhIjKlMnOpQrStUv"
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "terminalResume"],
            lan: DirectEndpoint(address: "invalid address")
        )

        let lanPairRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome))
        let lanConnectRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let pairAttemptCount = OSAllocatedUnfairLock(initialState: 0)

        let hosts = Hosts(
            defaults: defaults,
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            routeFactory: { target in
                guard case .lan = target else {
                    return ScriptedNoiseRoute(mode: .failOpen(.offline))
                }
                let idx = pairAttemptCount.withLock { v -> Int in v += 1; return v }
                return idx == 1 ? lanPairRoute : lanConnectRoute
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        // Fresh signed-out launch has no content (leads with FirstLaunchView -> Pair a computer).
        #expect(hosts.account.credential == nil)
        #expect(!hosts.hasContent)
        #expect(hosts.defaultRouteOrder == RouteKind.defaultPriority)

        hosts.setActive(true)
        let lanOnlyLink = PairingLink(
            fingerprint: id.fingerprint,
            secret: secret,
            name: "Studio",
            lan: lanEndpoint.address,
            port: lanEndpoint.port,
            relayHostID: nil
        )
        #expect(hosts.pairingValidationFailure(for: lanOnlyLink) == nil)
        await hosts.pair(link: lanOnlyLink)
        for _ in 0..<200 where hosts.pairedHosts.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }

        let hostID = HostID(rawValue: id.fingerprint)
        #expect(hosts.hasContent)
        #expect(hosts.isPaired(hostID))
        #expect(hosts.openSessionsHost == hostID)
        #expect(hosts.localDirectory.computers[id.fingerprint]?.lan == LearnedEndpoint(endpoint: lanEndpoint, autoLearned: true))
        #expect(hosts.computer(hostID)?.activeRoute == .lan)
        #expect(hosts.computersSummary == "1 paired · LAN")
        #expect(hosts.hostDetailStatus(hostID).text.contains("LAN"))

        // Signing out from a real signed-in session keeps paired LAN computers available and pops Account from navigation path.
        let signedInSuite = "LanSignOutPop.\(UUID().uuidString)"
        let signedInDomain = "lansignout-\(UUID().uuidString.lowercased())"
        let signedInOrigin = "https://\(signedInDomain).test"
        let signedInDefaults = UserDefaults(suiteName: signedInSuite)!
        let signedInKeychain = KeychainStore(service: signedInSuite)
        try signedInKeychain.saveDeviceCredential("cred-tok")
        try signedInKeychain.saveComputer(id.pairing)
        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        ], at: signedInDomain)
        let signedInConfig = URLSessionConfiguration.ephemeral
        signedInConfig.protocolClasses = [MockDirectory.self]
        let signedInService = AccountService(origin: URL(string: signedInOrigin)!, session: URLSession(configuration: signedInConfig))
        let signedInStore = LocalComputerStore.testIsolated(for: signedInDefaults)
        try signedInStore.save(hosts.localDirectory)
        let signedInHosts = Hosts(
            defaults: signedInDefaults,
            service: signedInService,
            keychain: signedInKeychain,
            localDirectoryStore: signedInStore,
            routeFactory: { _ in ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true)) },
            directRouteProbe: stubDirectProbe
        )
        defer {
            signedInHosts.setActive(false)
            MockDirectory.remove(signedInDomain)
            signedInDefaults.removePersistentDomain(forName: signedInSuite)
            try? signedInKeychain.deleteComputer(fingerprint: id.fingerprint)
            try? signedInKeychain.deleteDeviceCredential()
        }
        signedInHosts.setActive(true)
        for _ in 0..<200 where !signedInHosts.hasLoadedDirectory || signedInHosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(signedInHosts.computer(hostID)?.activeRoute == .lan)
        #expect(signedInHosts.account.credential != nil)
        signedInHosts.path = [.settings, .settingsPage(.account)]
        await signedInHosts.signOut()
        #expect(signedInHosts.account.credential == nil)
        #expect(signedInHosts.hasContent)
        #expect(signedInHosts.isPaired(hostID))
        #expect(signedInHosts.openSessionsHost == hostID)
        #expect(signedInHosts.path == [.settings], "signing out while staying in account-free mode must pop Account")

        // Forgetting the last computer while signed out clears stale navigation path and returns to first launch.
        hosts.path = [.settings, .settingsPage(.computers), .host(hostID)]
        let localImages = try #require(hosts.computer(hostID)?.feedImages)
        let epoch = localImages.epoch
        await hosts.forgetHost(hostID)
        #expect(localImages.epoch > epoch)
        #expect(!hosts.hasContent)
        #expect(hosts.path.isEmpty)
        #expect(hosts.pairedHosts.isEmpty)
        #expect(try keychain.computer(fingerprint: id.fingerprint) == nil)
    }

    @MainActor @Test func pairingLinkWithLanAndRelayFallsThroughToRelayWhenLanFails() async throws {
        let id = Self.makeIdentity()
        let suite = "LanPairFallback.\(UUID().uuidString)"
        let domain = "lanpair-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("cred-tok")
        let secret = "AbCdEfGhIjKlMnOpQrStUv"
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview"],
            lan: lanEndpoint
        )

        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        ], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        let badLan = ScriptedNoiseRoute(mode: .reject(.noPin))
        let goodRelay = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome))
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            routeFactory: { target in
                switch target {
                case .lan: badLan
                default: goodRelay
                }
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
        let link = PairingLink(
            fingerprint: id.fingerprint,
            secret: secret,
            name: "Studio",
            lan: lanEndpoint.address,
            port: lanEndpoint.port,
            relayHostID: "7",
            origin: origin
        )
        await hosts.pair(link: link)
        for _ in 0..<200 where hosts.pairedHosts.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let hostID = HostID(rawValue: id.fingerprint)
        #expect(await badLan.openCount >= 1)
        #expect(hosts.isPaired(hostID))
        #expect(hosts.computer(hostID)?.activeRoute == .relay)
        #expect(hosts.availableRoutes(for: hostID) == [.lan, .relay], "signed-in computer with learned LAN exposes both routes")
    }

    @Test func directRouteConnectsOverLocalhostWithoutOriginHeaderOnExactPath() async throws {
        let capturedHeader = OSAllocatedUnfairLock<String?>(initialState: nil)
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "LanDirectLoopback.\(UUID().uuidString)")
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            ready.withLock { $0 = cont }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue {
                        ready.withLock { state in defer { state = nil }; return state }?.resume(returning: p)
                    }
                case .failed(let err):
                    ready.withLock { state in defer { state = nil }; return state }?.resume(throwing: err)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard let data, let text = String(data: data, encoding: .utf8) else { return }
                    capturedHeader.withLock { $0 = text }
                    let keyLine = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    let key = keyLine?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                    let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                    let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                    conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in
                        // Send a single unmasked binary WebSocket frame carrying [0x01, 0x02, 0x03].
                        let frame = Data([0x82, 0x03, 0x01, 0x02, 0x03])
                        conn.send(content: frame, completion: .contentProcessed { _ in })
                    })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let route = DirectRoute(endpoint: DirectEndpoint(address: "127.0.0.1", port: port))
        try await route.open()
        let payload = try await route.receive()
        await route.closeCleanly()

        #expect(payload == Data([0x01, 0x02, 0x03]))
        let header = try #require(capturedHeader.withLock { $0 })
        #expect(header.hasPrefix("GET /runner/v1/channel HTTP/1.1\r\n"))
        #expect(!header.lowercased().contains("\r\norigin:"))
    }

    @MainActor @Test func welcomeDoesNotAddLANAndDisablingSavedLANFallsBackToRelay() async throws {
        let id = Self.makeIdentity()
        let suite = "LanUpgradeAndBadManual.\(UUID().uuidString)"
        let domain = "lanupgrade-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("cred-tok")
        try keychain.saveComputer(id.pairing)

        let goodLan = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let welcomeWithLan = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "terminalResume"],
            lan: goodLan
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
                case .lan(let endpoint) where endpoint == goodLan:
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcomeWithLan, resumeSupported: true))
                case .lan:
                    return ScriptedNoiseRoute(mode: .reject(.unknownDevice))
                default:
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcomeWithLan, resumeSupported: true))
                }
            },
            directRouteProbe: { endpoint, route, _ in
                route == .lan && endpoint == goodLan ? .reachable(milliseconds: 2) : .unreachable("Offline")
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
        #expect(hosts.localDirectory.computers[id.fingerprint]?.lan == nil)
        let savedLan = await hosts.verifyAndSaveManualDirectEndpoint(for: hostID, route: .lan, address: goodLan.address, port: String(goodLan.port))
        #expect(savedLan == .saved(endpoint: goodLan, milliseconds: 2))
        for _ in 0..<300 where hosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .lan)
        try hosts.setRoutePolicy(.init(disabled: [.lan]), for: hostID)
        #expect(hosts.dialPlan(for: hostID.rawValue).targets.map(\.kind) == [.relay])
        for _ in 0..<300 where hosts.computer(hostID)?.activeRoute != .relay {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .relay)
        #expect(hosts.computer(hostID)?.state == .connected)
        #expect(try keychain.computer(fingerprint: id.fingerprint) == id.pairing)
    }

    @MainActor @Test func probeTriggersImmediateHigherRouteSwitchAndResumeFallbackAppliesSnapshot() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "attach", "terminalResume"],
            lan: lanEndpoint
        )

        let allowLan = OSAllocatedUnfairLock(initialState: false)
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
        let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true), resumeResult: false)
        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan:
                    return allowLan.withLock { $0 } ? lanRoute : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    return relayRoute
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [60, 60, 120]
        )

        let info = AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        let host = HostStore(computer: info, pairing: id.pairing, connection: client)
        host.start()
        for _ in 0..<200 where host.activeRoute != .relay || host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        let terminal = host.terminal("s1")
        terminal.attach(columns: 60, rows: 24)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "s1"
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s1", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())
        let revisionBefore = terminal.revision

        // Scheduled timer is 60 s away, so enabling LAN + calling probe() (network/foreground change) must switch immediately.
        allowLan.withLock { $0 = true }
        await host.probe()
        for _ in 0..<200 where host.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(host.activeRoute == .lan)

        // When host cannot resume (returns null) and pushes a fresh snapshot, TerminalSession cleanly resets and applies it.
        var freshSnapshot = snapshot
        freshSnapshot.seq = snapshot.seq + 10
        try await lanRoute.push(.snapshot(freshSnapshot))
        try await lanRoute.push(.resized(.init(session: "s1", seq: freshSnapshot.seq, cols: freshSnapshot.cols, rows: freshSnapshot.rows, controller: .desktop)))
        for _ in 0..<200 where terminal.revision == revisionBefore || !terminal.canTakeControl {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(terminal.revision > revisionBefore)
        #expect(terminal.canTakeControl)

        await host.stop()
    }

    @Test func infoPlistDeclaresLocalNetworkUsageAndLocalNetworkingATS() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let usage = info["NSLocalNetworkUsageDescription"] as? String
        #expect(usage?.isEmpty == false)
        let ats = info["NSAppTransportSecurity"] as? [String: Any]
        #expect(ats?["NSAllowsLocalNetworking"] as? Bool == true)
    }

    @Test func policyChangeDuringDialSkipsRemovedRelayAndEmptyPlanDiscardsLateDial() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let relayTarget = DialTarget.relay(url: relayURL, hostID: "7", credential: "tok")

        // 1) Removing Relay while LAN is mid-dial must prevent dialing Relay after LAN fails.
        let gate = AsyncGate()
        let planBox = OSAllocatedUnfairLock(initialState: RoutePlan(targets: [.lan(lanEndpoint), relayTarget]))
        let lanRoute = ScriptedNoiseRoute(mode: .gatedFailOpen(gate, RouteFailure(state: .reconnecting)))
        let relayRoute = ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
        let log = RouteEventLog()

        let client = HostClient(
            planProvider: { planBox.withLock { $0 } },
            routeFactory: { target in
                switch target {
                case .lan: lanRoute
                default: relayRoute
                }
            },
            directBudget: 2,
            reconnectDelay: { _, _ in 10 }
        )
        let runTask = Task {
            await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await log.receive(event)
            }
        }
        for _ in 0..<200 where await lanRoute.openCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Disable Relay / sign out while LAN is still dialing.
        planBox.withLock { $0 = RoutePlan(targets: [.lan(lanEndpoint)]) }
        await client.notifyPolicyChanged()
        await gate.release()
        for _ in 0..<200 where !(await log.states.contains(.reconnecting)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await relayRoute.openCount == 0, "removed Relay route must never be dialed with stale policy")
        await client.stop()
        await runTask.value

        // 2) Emptying the plan while Relay is dialing aborts the dial and stops offline cleanly.
        let emptyPlanBox = OSAllocatedUnfairLock(initialState: RoutePlan(targets: [relayTarget]))
        let hangingRelay = ScriptedNoiseRoute(mode: .hangOpen)
        let emptyLog = RouteEventLog()
        let emptyClient = HostClient(
            planProvider: { emptyPlanBox.withLock { $0 } },
            routeFactory: { _ in hangingRelay },
            directBudget: 2,
            reconnectDelay: { _, _ in 10 }
        )
        let emptyRun = Task {
            await emptyClient.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await emptyLog.receive(event)
            }
        }
        for _ in 0..<200 where await hangingRelay.openCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        emptyPlanBox.withLock { $0 = RoutePlan(targets: []) }
        await emptyClient.notifyPolicyChanged()
        await emptyRun.value
        let emptyStates = await emptyLog.states
        #expect(!emptyStates.contains(.connected))
        #expect(emptyStates.last == .offline)
    }

    @MainActor @Test func relayAccountErrorsKeepLanRecoverableAndUnifiedRefreshHandlesReEnrollment() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"], lan: lanEndpoint)

        // 1) With LAN enabled, temporary LAN miss + Relay 404 or 401 stays recoverable and connects once LAN returns.
        for (status, forbiddenState) in [(404, ConnectionState.notFound), (401, ConnectionState.signedOut)] {
            let lanHealthy = OSAllocatedUnfairLock(initialState: false)
            let relayRoute = ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure.http(status)))
            let log = RouteEventLog()
            let client = HostClient(
                planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
                routeFactory: { target in
                    switch target {
                    case .lan:
                        if lanHealthy.withLock({ $0 }) {
                            return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
                        }
                        return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                    default:
                        return relayRoute
                    }
                },
                directBudget: 0.2,
                reconnectDelay: { _, _ in 0.03 }
            )
            let runTask = Task {
                await client.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                    await log.receive(event)
                }
            }
            for _ in 0..<200 {
                if await relayRoute.openCount >= 1, await log.states.contains(.reconnecting) { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await relayRoute.openCount >= 1, "Relay HTTP \(status) failure must actually execute")
            let midStates = await log.states
            #expect(!midStates.contains(forbiddenState), "Relay HTTP \(status) must not brick a host that has an enabled LAN route")
            lanHealthy.withLock { $0 = true }
            for _ in 0..<200 where !(await log.states.contains(.connected)) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await log.routes.last == .lan)
            await client.stop()
            await runTask.value
        }

        // 2) Unified refreshComputers: active LAN store survives relayHostID change without interruption,
        // while a stopped relay-only .notFound store is replaced cleanly when re-enrolled under a new relayHostID.
        let suite = "UnifiedRefresh.\(UUID().uuidString)"
        let domain = "unified-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("cred-tok")
        try keychain.saveComputer(id.pairing)
        let relayOnlyHost = AccountComputer(id: id.fingerprint, relayHostID: "10", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        MockDirectory.serve([relayOnlyHost], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let relayOnlyWelcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"])
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            routeFactory: { target in
                switch target {
                case .relay(_, let hostID, _):
                    if hostID == "10" {
                        return ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure.http(404)))
                    }
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: relayOnlyWelcome, resumeSupported: false))
                default:
                    return ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
                }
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
        let hostID = HostID(rawValue: id.fingerprint)
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .notFound {
            try await Task.sleep(for: .milliseconds(5))
        }
        let staleStore = try #require(hosts.computer(hostID))
        #expect(staleStore.state == .notFound && !staleStore.isRunning)

        // Re-enrollment under relayHostID "42" replaces the stopped .notFound store and connects.
        let reenacted = AccountComputer(id: id.fingerprint, relayHostID: "42", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        MockDirectory.serve([reenacted], at: domain)
        await hosts.refreshComputers()
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        let activeStore = try #require(hosts.computer(hostID))
        #expect(activeStore !== staleStore)
        #expect(activeStore.state == .connected && activeStore.activeRoute == .relay)

        // Once actively connected on LAN, a relayHostID rotation keeps the live LAN store uninterrupted.
        try hosts.applyTestRouteUpdate(for: hostID, lan: lanEndpoint)
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(5))
        }
        let rotated = AccountComputer(id: id.fingerprint, relayHostID: "99", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        MockDirectory.serve([rotated], at: domain)
        await hosts.refreshComputers()
        #expect(hosts.computer(hostID) === activeStore)
        #expect(activeStore.isRunning && activeStore.activeRoute == .lan)
        #expect(activeStore.computer.relayHostID == "99")
    }

    @MainActor @Test func postPairingReconcilesAgainstRealPolicyInBothDirections() async throws {
        for (mode, relayFirst) in [(PairMode.link, true), (.link, false), (.pin, true)] {
            let id = Self.makeIdentity()
            let suite = "PostPairRelayFirst.\(UUID().uuidString)"
            let domain = "postpair-rf-\(UUID().uuidString.lowercased())"
            let origin = "https://\(domain).test"
            let defaults = UserDefaults(suiteName: suite)!
            let keychain = KeychainStore(service: suite)
            let localStore = LocalComputerStore.testIsolated(for: defaults)
            try keychain.saveDeviceCredential("cred-tok")
            try keychain.saveComputer(id.pairing)
            let secret = mode == .pin ? "246810" : "AbCdEfGhIjKlMnOpQrStUv"
            let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
            let priorLAN = DirectEndpoint(address: "192.168.1.12")
            let priorTS = DirectEndpoint(address: "studio.tail.ts.net")
            let policy = ComputerRoutePolicy(useDefault: false, order: [.relay, .lan, .tailscale])
            var savedDir = LocalComputerDirectory()
            savedDir.upsert(
                fingerprint: id.fingerprint,
                name: "Studio",
                info: .init(platform: "macos"),
                relay: .init(hostID: "7", origin: origin),
                lan: relayFirst ? .init(endpoint: priorLAN) : nil,
                tailscale: relayFirst ? .init(endpoint: priorTS) : nil,
                routeOverride: relayFirst ? policy : nil,
                pairedAt: Date(timeIntervalSince1970: 1_790_000_000),
                lastSeenAt: nil
            )
            try localStore.save(savedDir)
            let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview", "terminalResume"],
                                            lan: .init(address: "192.168.1.80"), tailscale: .init(address: "other.tail.ts.net"))
            MockDirectory.serve([
                AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
            ], at: domain)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockDirectory.self]
            let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

            let revokedRelayRoute = ScriptedNoiseRoute(mode: .reject(.unknownDevice))
            let lanPairRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome))
            let relayConnectRoute = ScriptedNoiseRoute(mode: mode == .pin
                ? .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome, mode: .pin)
                : .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let relayDialCount = OSAllocatedUnfairLock(initialState: 0)
            let hosts = Hosts(
                defaults: defaults,
                service: service,
                keychain: keychain,
                localDirectoryStore: localStore,
                routeFactory: { target in
                    switch target {
                    case .lan:
                        return lanPairRoute
                    default:
                        let attempt = relayDialCount.withLock { value -> Int in value += 1; return value }
                        return attempt == 1 ? revokedRelayRoute : relayConnectRoute
                    }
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
            let hostID = HostID(rawValue: id.fingerprint)
            for _ in 0..<300 where hosts.computer(hostID)?.state != .unknownDevice || !hosts.hasLoadedDirectory {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(hosts.computer(hostID)?.state == .unknownDevice)
            if mode == .pin {
                await hosts.pair(pin: secret, for: hostID)
            } else {
                let link = PairingLink(fingerprint: id.fingerprint, secret: secret, name: "Studio", lan: lanEndpoint.address, port: lanEndpoint.port, relayHostID: "7", origin: origin)
                await hosts.pair(link: link, target: hostID)
            }
            let expected: RouteKind = relayFirst ? .relay : .lan
            for _ in 0..<300 where hosts.computer(hostID)?.activeRoute != expected || hosts.computer(hostID)?.state != .connected {
                try await Task.sleep(for: .milliseconds(10))
            }
            let host = try #require(hosts.computer(hostID))
            await host.notifyPolicyChanged()
            #expect(host.state == .connected && host.activeRoute == expected)
            #expect(host.lanEndpoint == (mode == .pin ? priorLAN : lanEndpoint))
            #expect(host.tailscaleEndpoint == (relayFirst ? priorTS : nil))
            #expect(host.routeOverride == (relayFirst ? policy : nil))
            #expect(await lanPairRoute.openCount == (mode == .pin ? 0 : 1))
            if !relayFirst {
                #expect(hosts.dialPlan(for: id.fingerprint).targets.first == .lan(lanEndpoint))
                #expect(await lanPairRoute.closeCount == 0)
            }
        }

        // 2) Default order LAN-first + relay-only link learning Welcome.lan automatically upgrades to LAN.
        do {
            let id = Self.makeIdentity()
            let suite = "PostPairLanUpgrade.\(UUID().uuidString)"
            let domain = "postpair-lu-\(UUID().uuidString.lowercased())"
            let origin = "https://\(domain).test"
            let defaults = UserDefaults(suiteName: suite)!
            let keychain = KeychainStore(service: suite)
            try keychain.saveDeviceCredential("cred-tok")
            let secret = "AbCdEfGhIjKlMnOpQrStUv"
            let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
            let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview", "terminalResume"], lan: lanEndpoint)
            MockDirectory.serve([
                AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
            ], at: domain)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockDirectory.self]
            let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

            let relayPairRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome))
            let lanConnectRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true))
            let hosts = Hosts(
                defaults: defaults,
                service: service,
                keychain: keychain,
                localDirectoryStore: .testIsolated(for: defaults),
                routeFactory: { target in
                    switch target {
                    case .lan: lanConnectRoute
                    default: relayPairRoute
                    }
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
            let link = PairingLink(fingerprint: id.fingerprint, secret: secret, name: "Studio", lan: nil, port: 41920, relayHostID: "7", origin: origin)
            await hosts.pair(link: link)
            let hostID = HostID(rawValue: id.fingerprint)
            for _ in 0..<300 where hosts.computer(hostID)?.activeRoute != .lan {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await relayPairRoute.openCount == 1)
            #expect(hosts.computer(hostID)?.activeRoute == .lan, "relay-only pairing whose Welcome advertises LAN must upgrade to LAN without manual probe")
        }
    }

    @Test func localNetworkDeniedPreservedWhenRelayExhaustedAndLanOnlyPairingUnknownDeviceIsNeutral() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"])

        // 1) LAN .localNetworkDenied + Relay offline/unreachable surfaces .localNetworkDenied instead of .offline/.reconnecting.
        let deniedExhaustLog = RouteEventLog()
        let deniedExhaustClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan: ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
                default: ScriptedNoiseRoute(mode: .failOpen(.offline))
                }
            },
            directBudget: 0.2
        )
        await deniedExhaustClient.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
            await deniedExhaustLog.receive(event)
        }
        #expect(await deniedExhaustLog.states.last == .localNetworkDenied)

        // 2) LAN .localNetworkDenied + healthy Relay falls through and connects on Relay.
        let deniedFallbackLog = RouteEventLog()
        let deniedFallbackClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan: ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
                default: ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [60]
        )
        let fallbackRun = Task {
            await deniedFallbackClient.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await deniedFallbackLog.receive(event)
            }
        }
        for _ in 0..<200 where !(await deniedFallbackLog.states.contains(.connected)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await deniedFallbackLog.routes.last == .relay)
        await deniedFallbackClient.stop()
        await fallbackRun.value

        // 3) LAN-only pairing hitting direct ChannelReject.unknownDevice must stay neutral (.offline), never .unknownDevice.
        let pairUnknownLog = RouteEventLog()
        let pairUnknownClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint)]) },
            routeFactory: { _ in ScriptedNoiseRoute(mode: .reject(.unknownDevice)) },
            directBudget: 0.2
        )
        await pairUnknownClient.run(secret: PairingSecret(mode: .link, value: "AbCdEfGhIjKlMnOpQrStUv"), pairing: nil, name: "iPhone", fingerprint: id.fingerprint) { event in
            await pairUnknownLog.receive(event)
        }
        let pairStates = await pairUnknownLog.states
        #expect(!pairStates.contains(.unknownDevice))
        #expect(pairStates.last == .offline)
    }

    @MainActor @Test func gatedDirectoryHydrationDuringColdLaunchLanDialDoesNotRestartLan() async throws {
        let id = Self.makeIdentity()
        let suite = "ColdHydration.\(UUID().uuidString)"
        let domain = "coldhydrate-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        try keychain.saveDeviceCredential("cred-tok")
        try keychain.saveComputer(id.pairing)

        // Seed local directory with both saved LAN and saved relay host ID "7" before launch.
        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos", runnerVersion: "0.20.0"),
            relay: .init(hostID: "7", origin: origin),
            lan: LearnedEndpoint(endpoint: lanEndpoint, autoLearned: true),
            pairedAt: id.pairing.pairedAt,
            lastSeenAt: "2026-10-24T00:00:00Z"
        )
        try localStore.save(initialLocal)

        let directoryPayload = Data("""
        {"hosts":[{"id":"7","name":"Studio","info":{"platform":"macos","runnerVersion":"0.20.0"},"fingerprint":"\(id.fingerprint)","online":true,"self":false}]}
        """.utf8)
        let (dirArrived, dirRelease) = GatedLanDirectoryProtocol.register(domain: domain, data: directoryPayload)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedLanDirectoryProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        let lanGate = AsyncGate()
        let lanAttempts = OSAllocatedUnfairLock(initialState: 0)
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"], lan: lanEndpoint)
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .lan:
                    lanAttempts.withLock { $0 += 1 }
                    return ScriptedNoiseRoute(mode: .gatedFailOpen(lanGate, RouteFailure(state: .reconnecting)))
                default:
                    return relayRoute
                }
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            GatedLanDirectoryProtocol.remove(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        let hostID = HostID(rawValue: id.fingerprint)
        let seededStore = try #require(hosts.computer(hostID))
        #expect(seededStore.computer.relayHostID == nil)

        // Start foreground: seeded store starts dialing LAN immediately while directory request is held.
        hosts.setActive(true)
        for _ in 0..<200 where lanAttempts.withLock({ $0 }) < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await dirArrived.wait()
        #expect(seededStore.isRunning && seededStore.activeRoute == nil)

        // Release directory hydration confirming the same relay ID "7" mid-LAN-dial.
        dirRelease.signal()
        for _ in 0..<200 where hosts.isLoadingDirectory {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.computer(hostID) === seededStore, "hydrating the same relay ID mid-LAN-dial must preserve the running seeded store")
        #expect(seededStore.computer.relayHostID == "7")
        #expect(lanAttempts.withLock({ $0 }) == 1)

        // Release the stalled LAN dial: must fall straight through to Relay with only one LAN attempt total.
        await lanGate.release()
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .relay)
        #expect(lanAttempts.withLock({ $0 }) == 1, "directory hydration must not restart LAN for a second 2 s budget")
    }

    @Test func localNetworkDeniedWithTransientRelayFailureKeepsBackoffAndRetryAfterUntilRelayRecovers() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.20.0", platform: "macos", features: ["overview"])

        // 1) LAN denied + transient Relay failure preserves .localNetworkDenied state AND auto-recovers on Relay backoff.
        let transientRelay = ScriptedNoiseRoute(
            mode: .failThenConnect(
                firstFailure: RouteFailure(state: .reconnecting),
                hostPrivateKey: id.hostPriv,
                welcome: welcome,
                resumeSupported: false
            )
        )
        let transientLog = RouteEventLog()
        let transientClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan: ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
                default: transientRelay
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [60],
            reconnectDelay: { _, _ in 0.04 }
        )
        let transientRun = Task {
            await transientClient.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await transientLog.receive(event)
            }
        }
        for _ in 0..<200 where !(await transientLog.states.contains(.connected)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let transientStates = await transientLog.states
        #expect(transientStates.contains(.localNetworkDenied), "Settings recovery state must still surface during Relay backoff")
        #expect(await transientLog.routes.last == .relay)
        #expect(await transientRelay.openCount == 2)
        await transientClient.stop()
        await transientRun.value

        // 2) LAN denied + Relay HTTP 429 Retry-After: 1 preserves .localNetworkDenied AND honors Retry-After across probes.
        let retryAfterRelay = ScriptedNoiseRoute(
            mode: .failThenConnect(
                firstFailure: RouteFailure.http(429, retryAfter: "1"),
                hostPrivateKey: id.hostPriv,
                welcome: welcome,
                resumeSupported: false
            )
        )
        let retryAfterLog = RouteEventLog()
        let retryAfterClient = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan: ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
                default: retryAfterRelay
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [60],
            reconnectDelay: { _, retryAfter in retryAfter ?? 0.04 }
        )
        let started = ContinuousClock.now
        let retryAfterRun = Task {
            await retryAfterClient.run(secret: nil, pairing: id.pairing, name: "iPhone", fingerprint: id.fingerprint) { event in
                await retryAfterLog.receive(event)
            }
        }
        for _ in 0..<200 where !(await retryAfterLog.states.contains(.localNetworkDenied)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await retryAfterRelay.openCount == 1)

        // Probes during the 1 s Retry-After window may re-check LAN, but must not open Relay early.
        for _ in 0..<3 {
            await retryAfterClient.probe()
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(await retryAfterRelay.openCount == 1)

        for _ in 0..<300 where !(await retryAfterLog.states.contains(.connected)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = started.duration(to: .now)
        #expect(await retryAfterRelay.openCount == 2)
        #expect(await retryAfterLog.routes.last == .relay)
        #expect(elapsed >= .milliseconds(900))
        await retryAfterClient.stop()
        await retryAfterRun.value
    }

    @MainActor @Test func higherRouteSwitchWaitsForOldChannelCloseCompletionBeforeAnyAttachOnNewRoute() async throws {
        let id = Self.makeIdentity()
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let relayURL = URL(string: "wss://relay.example.test/client")!
        let welcome = Companion.Welcome(
            version: 1,
            name: "Studio",
            runnerVersion: "0.20.0",
            platform: "macos",
            features: ["overview", "attach", "input", "viewport", "terminalResume"],
            lan: lanEndpoint
        )

        let timeline = TimelineRecorder()
        let closeGate = AsyncGate()
        let allowLan = OSAllocatedUnfairLock(initialState: false)
        let relayRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            onCloseCleanly: { await timeline.record("relay.closeCleanly.started") },
            closeCleanlyGate: closeGate,
            onCloseCleanlyFinished: { await timeline.record("relay.closeCleanly.finished") }
        )
        let lanRoute = ScriptedNoiseRoute(
            mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: true),
            resumeResult: true,
            onRequest: { request in
                switch request {
                case .attach(let req):
                    await timeline.record("lan.attach(resume:\(req.resume.map(String.init) ?? "nil"))")
                case .overview:
                    await timeline.record("lan.overview")
                default:
                    break
                }
            }
        )

        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(lanEndpoint), .relay(url: relayURL, hostID: "7", credential: "tok")]) },
            routeFactory: { target in
                switch target {
                case .lan:
                    return allowLan.withLock { $0 } ? lanRoute : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    return relayRoute
                }
            },
            directBudget: 0.2,
            higherProbeIntervals: [60, 60, 120]
        )

        let info = AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        let host = HostStore(computer: info, pairing: id.pairing, connection: client)
        host.start()
        for _ in 0..<200 where host.state != .connected || host.activeRoute != .relay || host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        let terminal = host.terminal("s1")
        terminal.attach(columns: 60, rows: 24)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "s1"
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s1", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        let revisionBefore = terminal.revision
        #expect(terminal.canInput)

        // Trigger higher-route switch-back to LAN while Relay's closeCleanly() is gated after socket interrupt.
        allowLan.withLock { $0 = true }
        await host.probe()
        for _ in 0..<200 where !(await timeline.entries.contains("relay.closeCleanly.started")) {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Hold the old channel close open briefly: HostClient must pause terminal input and
        // NOT install LAN or send Attach before the old channel finishes closing, even if a layout resize fires.
        for _ in 0..<100 where terminal.canInput {
            try await Task.sleep(for: .milliseconds(5))
        }
        terminal.attach(columns: 61, rows: 24)
        try await Task.sleep(for: .milliseconds(80))
        let midEvents = await timeline.entries
        #expect(!terminal.canInput, "terminal input must be paused while awaiting old route close")
        #expect(terminal.inputPaused && terminal.keepsInputPresented, "pause must preserve keyboard, control and scroll")
        #expect(!terminal.canTakeControl, "must not flash took-control card during route switch")
        #expect(terminal.revision == revisionBefore)
        #expect(!midEvents.contains(where: { $0.hasPrefix("lan.attach") }), "must not send Attach on new route before old channel finishes closing")
        #expect(host.activeRoute == .relay, "must not activate new route before old channel finishes closing")

        // Finish closing the old Relay channel: LAN now activates, resumes terminal, then refreshes overview.
        await closeGate.release()
        for _ in 0..<200 where !(await timeline.entries.contains("lan.overview")) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let finalEvents = await timeline.entries
        let startIdx = try #require(finalEvents.firstIndex(of: "relay.closeCleanly.started"))
        let finishIdx = try #require(finalEvents.firstIndex(of: "relay.closeCleanly.finished"))
        let attachIdx = try #require(finalEvents.firstIndex(of: "lan.attach(resume:\(snapshot.seq))"))
        let overviewIdx = try #require(finalEvents.firstIndex(of: "lan.overview"))
        #expect(startIdx < finishIdx)
        #expect(finishIdx < attachIdx, "#1263: old channel close must FINISH before any Attach on the new route")
        #expect(attachIdx < overviewIdx, "#1263: terminal resume Attach must run before overview refresh")
        #expect(host.activeRoute == .lan)
        #expect(terminal.revision == revisionBefore)
        #expect(terminal.canInput)

        await host.stop()
    }

    @Test func relayAndDirectCloseCleanlySendCloseFramesAndWaitForPropagation() async throws {
        // 1) DirectRoute.closeCleanly() sends a WebSocket Close frame (opcode 0x8) and waits for peer Close echo.
        let directSawClose = OSAllocatedUnfairLock(initialState: false)
        let directEchoDelayMs = 80
        let directListener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "CloseCleanlyLoopback.\(UUID().uuidString)")
        let directReady = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
        let directPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            directReady.withLock { $0 = cont }
            directListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = directListener.port?.rawValue {
                        directReady.withLock { s in defer { s = nil }; return s }?.resume(returning: p)
                    }
                case .failed(let err):
                    directReady.withLock { s in defer { s = nil }; return s }?.resume(throwing: err)
                default:
                    break
                }
            }
            directListener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard let data, let text = String(data: data, encoding: .utf8) else { return }
                    let keyLine = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    let key = keyLine?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                    let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                    let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                    conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 2, maximumLength: 1024) { frameData, _, _, _ in
                            if let first = frameData?.first, (first & 0x0F) == 0x08 {
                                directSawClose.withLock { $0 = true }
                                // Send a final binary frame before the delayed Close echo to exercise drainPeerClose's loop.
                                conn.send(content: Data([0x82, 0x02, 0xAB, 0xCD]), completion: .contentProcessed { _ in
                                    queue.asyncAfter(deadline: .now() + .milliseconds(directEchoDelayMs)) {
                                        conn.send(content: Data([0x88, 0x02, 0x03, 0xe8]), completion: .contentProcessed { _ in
                                            conn.cancel()
                                        })
                                    }
                                })
                            }
                        }
                    })
                }
            }
            directListener.start(queue: queue)
        }
        defer { directListener.cancel() }

        let directRoute = DirectRoute(endpoint: DirectEndpoint(address: "127.0.0.1", port: directPort))
        try await directRoute.open()
        let directCloseStart = ContinuousClock.now
        await directRoute.closeCleanly()
        let directCloseMs = HostClient.milliseconds(from: directCloseStart, to: .now)
        #expect(directSawClose.withLock { $0 }, "DirectRoute.closeCleanly must send RFC 6455 Close frame")
        #expect(directCloseMs >= 60, "DirectRoute.closeCleanly must wait for peer Close echo before returning")

        // 2) RelayRoute.closeCleanly() sends a WebSocket Close frame and enforces the close propagation settle window.
        let relaySawClose = OSAllocatedUnfairLock(initialState: false)
        let relayListener = try NWListener(using: .tcp, on: .any)
        let relayReady = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
        let relayPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            relayReady.withLock { $0 = cont }
            relayListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = relayListener.port?.rawValue {
                        relayReady.withLock { s in defer { s = nil }; return s }?.resume(returning: p)
                    }
                case .failed(let err):
                    relayReady.withLock { s in defer { s = nil }; return s }?.resume(throwing: err)
                default:
                    break
                }
            }
            relayListener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard let data, let text = String(data: data, encoding: .utf8) else { return }
                    let keyLine = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    let key = keyLine?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                    let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                    let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Protocol: runner-client.v1\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                    conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 2, maximumLength: 1024) { frameData, _, _, _ in
                            if let first = frameData?.first, (first & 0x0F) == 0x08 {
                                relaySawClose.withLock { $0 = true }
                            }
                            conn.cancel()
                        }
                    })
                }
            }
            relayListener.start(queue: queue)
        }
        defer { relayListener.cancel() }

        let relayRoute = RelayRoute(url: URL(string: "http://127.0.0.1:\(relayPort)/relay/client")!, host: "7", credential: "tok")
        try await relayRoute.open()
        let relayCloseStart = ContinuousClock.now
        await relayRoute.closeCleanly()
        let relayCloseMs = HostClient.milliseconds(from: relayCloseStart, to: .now)
        #expect(relaySawClose.withLock { $0 }, "RelayRoute.closeCleanly must transmit Close frame to relay server")
        #expect(relayCloseMs >= 450, "RelayRoute.closeCleanly must allow Relay CHANNEL_CLOSE propagation before returning")
        await relayRoute.shutdown()
    }

    @MainActor @Test func resumeAttachRestoresViewportWhenBannerGrowthArrivesDuringResume() async throws {
        actor HoldResumeConnection: CompanionConnection {
            private(set) var messages: [Companion.ClientMessage] = []
            private var holdNextAttach = false
            private var attachWaiter: CheckedContinuation<JSONValue, Error>?

            func holdAttach() { holdNextAttach = true }
            var isHoldingAttach: Bool { attachWaiter != nil }
            func releaseAttach(_ value: JSONValue) {
                let w = attachWaiter
                attachWaiter = nil
                holdNextAttach = false
                w?.resume(returning: value)
            }

            func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String,
                     deliver: @escaping @Sendable (HostEvent) async -> Void) async {}
            func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
                let msg = make(UInt64(messages.count + 1))
                messages.append(msg)
                if case .attach = msg, holdNextAttach {
                    return try await withCheckedThrowingContinuation { attachWaiter = $0 }
                }
                return .null
            }
            func stop(detaching: [String]) async {}
        }

        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "s1"
        snapshot.cols = 52
        snapshot.rows = 31

        // Test both wire orderings: (a) {"resumed": true} before Resized(27), and (b) Resized(27) before {"resumed": true}.
        for resizedBeforeResult in [false, true] {
            let connection = HoldResumeConnection()
            let terminal = TerminalSession(id: "s1", connection: connection)
            terminal.setCanResume(true)
            terminal.connectionChanged(.connected)
            terminal.attach(columns: 52, rows: 31)
            await terminal.drainCommands()
            terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: "s1", seq: snapshot.seq, cols: 52, rows: 31, controller: .you)), applied: AppliedMessage())
            #expect(terminal.columns == 52 && terminal.rows == 31 && terminal.canInput)

            // Simulate LAN->Relay failover: Reconnecting banner shrinks grid 31 -> 27,
            // Attach { resume, rows: 27 } is sent, then banner clears (27 -> 31) while Attach is in flight.
            terminal.connectionChanged(.connecting)
            terminal.attach(columns: 52, rows: 27)
            await connection.holdAttach()
            terminal.connectionChanged(.connected)
            for _ in 0..<200 where !(await connection.isHoldingAttach) {
                try await Task.sleep(for: .milliseconds(5))
            }
            // Banner disappears during resumingAttach: grid grows back from 27 -> 31.
            terminal.attach(columns: 52, rows: 31)
            #expect(terminal.desiredRows == 31)

            if resizedBeforeResult {
                terminal.receive(.resized(.init(session: "s1", seq: snapshot.seq + 1, cols: 52, rows: 27, controller: .you)), applied: AppliedMessage())
                await connection.releaseAttach(.object(["resumed": .bool(true)]))
            } else {
                await connection.releaseAttach(.object(["resumed": .bool(true)]))
                await terminal.drainCommands()
                terminal.receive(.resized(.init(session: "s1", seq: snapshot.seq + 1, cols: 52, rows: 27, controller: .you)), applied: AppliedMessage())
            }
            await terminal.drainCommands()

            let requests = await connection.messages
            let restoredViewport = requests.contains { req in
                if case .viewport(let vp) = req { return vp.session == "s1" && vp.cols == 52 && vp.rows == 31 }
                return false
            }
            #expect(restoredViewport, "growing grid back during resumingAttach must send viewport(52, 31) (resizedBeforeResult=\(resizedBeforeResult))")
            #expect(terminal.canInput)
        }
    }

    @MainActor @Test func absentCurrentAccountRelayCannotOverrideLastRouteOffOrUseColdStartHint() async throws {
        let id = Self.makeIdentity()
        let suite = "AbsentRelay.\(UUID().uuidString)"
        let domain = "absentrelay-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        try keychain.saveDeviceCredential("cred-account-b")
        try keychain.saveComputer(id.pairing)

        // Saved same-origin relay ID "7" from previous account + manual LAN endpoint.
        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos", runnerVersion: "0.22.0"),
            relay: .init(hostID: "7", origin: origin),
            lan: LearnedEndpoint(endpoint: lanEndpoint, autoLearned: false),
            pairedAt: id.pairing.pairedAt,
            lastSeenAt: "2026-10-24T00:00:00Z"
        )
        try localStore.save(initialLocal)

        // Account B's directory omits Studio (empty hosts).
        let (dirArrived, dirRelease) = GatedLanDirectoryProtocol.register(domain: domain, data: Data(#"{"hosts":[]}"#.utf8))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedLanDirectoryProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        // Welcome advertises a different LAN interface B while the manual LAN route is connected on A.
        let advertisedOtherLAN = DirectEndpoint(address: "10.0.0.99", port: 41920)
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.22.0", platform: "macos", features: ["overview"], lan: advertisedOtherLAN)
        let lanEnabled = OSAllocatedUnfairLock(initialState: false)
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let lanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))

        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .lan(let ep) where ep == lanEndpoint:
                    return lanEnabled.withLock { $0 } ? lanRoute : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                case .lan:
                    return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    return relayRoute
                }
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            dirRelease.signal()
            hosts.setActive(false)
            GatedLanDirectoryProtocol.remove(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        let hostID = HostID(rawValue: id.fingerprint)
        #expect(!hosts.hasUsableRelay(for: id.fingerprint))
        #expect(hosts.availableRoutes(for: hostID) == [.lan])
        #expect(hosts.dialPlan(for: id.fingerprint).targets.contains(where: { $0.kind == .relay }))
        try hosts.setRoutePolicy(.init(disabled: [.lan]), for: hostID)
        #expect(hosts.dialPlan(for: id.fingerprint).targets.isEmpty)
        try hosts.setRoutePolicy(.init(), for: hostID)

        // Start foreground while directory is held: connects via cold-start Relay hint while LAN fails.
        hosts.setActive(true)
        await dirArrived.wait()
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .relay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .relay)

        lanEnabled.withLock { $0 = true }
        dirRelease.signal()
        for _ in 0..<200 where hosts.isLoadingDirectory || hosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.hasLoadedDirectory)
        #expect(hosts.computer(hostID)?.activeRoute == .lan)
        #expect(!hosts.hasUsableRelay(for: id.fingerprint))
        #expect(hosts.availableRoutes(for: hostID) == [.lan])
        #expect(hosts.dialPlan(for: id.fingerprint).targets == [.lan(lanEndpoint)])
        #expect(hosts.isMissingFromCurrentAccount(hostID))
        #expect(hosts.hasLeftCurrentAccount(hostID))
        #expect(hosts.accountMembershipNotice?.contains("Studio") == true)

        try hosts.setRoutePolicy(.init(disabled: [.lan]), for: hostID)
        #expect(hosts.routesTurnedOff(for: hostID))
        #expect(hosts.dialPlan(for: id.fingerprint).targets.isEmpty)
        #expect(hosts.computer(hostID)?.lanEndpoint == lanEndpoint)
        #expect(hosts.hostDetailStatus(hostID).text == "Turned off")
    }

    @MainActor @Test func dualRouteLanPairingAfterEmptyDirectoryDoesNotPromoteUnverifiedRelayID() async throws {
        let id = Self.makeIdentity()
        let suite = "DualLanNoRelay.\(UUID().uuidString)"
        let domain = "duallannorelay-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveDeviceCredential("cred-account-b")

        // Signed-in directory succeeds with an empty list (computer is NOT on this account).
        MockDirectory.serve([], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        let secret = "AbCdEfGhIjKlMnOpQrStUv"
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.22.0", platform: "macos", features: ["overview"], lan: lanEndpoint)
        let lanPairRoute = ScriptedNoiseRoute(mode: .pair(hostPrivateKey: id.hostPriv, secret: secret, welcome: welcome))
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .lan: lanPairRoute
                default: ScriptedNoiseRoute(mode: .failOpen(.notFound))
                }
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

        // Load empty successful directory first.
        hosts.setActive(true)
        for _ in 0..<200 where !hosts.hasLoadedDirectory {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.hasLoadedDirectory && hosts.computers.isEmpty)

        // Pair a dual-route link (LAN + same-origin Relay ID "7") where LAN wins.
        let link = PairingLink(
            fingerprint: id.fingerprint,
            secret: secret,
            name: "Studio",
            lan: lanEndpoint.address,
            port: lanEndpoint.port,
            relayHostID: "7",
            origin: origin
        )
        await hosts.pair(link: link)
        let hostID = HostID(rawValue: id.fingerprint)
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Before any further poll, Relay must NOT be treated as verified current-account membership;
        // disabling LAN must stop the connection.
        #expect(hosts.computer(hostID)?.computer.relayHostID == nil)
        #expect(!hosts.hasUsableRelay(for: id.fingerprint))
        #expect(hosts.availableRoutes(for: hostID) == [.lan])
        #expect(hosts.dialPlan(for: id.fingerprint).targets == [.lan(lanEndpoint)])
        #expect(hosts.localDirectory.relayHostID(for: id.fingerprint, origin: origin) == "7")
        try hosts.setRoutePolicy(.init(disabled: [.lan]), for: hostID)
        #expect(hosts.routesTurnedOff(for: hostID))
        #expect(hosts.dialPlan(for: hostID.rawValue).targets.isEmpty)

        // Also cover a listed unpaired host that leaves the account AFTER LAN pairing starts
        // and BEFORE `.paired` completes: LAN success must not restore the stale pre-handshake relay ID.
        let id2 = Self.makeIdentity()
        let hostID2 = HostID(rawValue: id2.fingerprint)
        let suite2 = "DualLanMidPairLeave.\(UUID().uuidString)"
        let domain2 = "duallanleave-\(UUID().uuidString.lowercased())"
        let origin2 = "https://\(domain2).test"
        let defaults2 = UserDefaults(suiteName: suite2)!
        let keychain2 = KeychainStore(service: suite2)
        try keychain2.saveDeviceCredential("cred-leave")
        MockDirectory.serve([
            AccountComputer(id: id2.fingerprint, relayHostID: "9", name: "Studio2", info: .init(platform: "macos"), fingerprint: id2.fingerprint, online: true)
        ], at: domain2)
        let config2 = URLSessionConfiguration.ephemeral
        config2.protocolClasses = [MockDirectory.self]
        let service2 = AccountService(origin: URL(string: origin2)!, session: URLSession(configuration: config2))
        let manualConn = MockConnection(connects: false)
        let hosts2 = Hosts(
            defaults: defaults2,
            service: service2,
            keychain: keychain2,
            localDirectoryStore: .testIsolated(for: defaults2),
            connectionFactory: { _, _ in manualConn },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts2.setActive(false)
            MockDirectory.remove(domain2)
            defaults2.removePersistentDomain(forName: suite2)
            try? keychain2.deleteComputer(fingerprint: id2.fingerprint)
            try? keychain2.deleteDeviceCredential()
        }

        hosts2.setActive(true)
        for _ in 0..<200 where hosts2.computer(hostID2)?.computer.relayHostID != "9" {
            try await Task.sleep(for: .milliseconds(5))
        }
        let link2 = PairingLink(
            fingerprint: id2.fingerprint,
            secret: secret,
            name: "Studio2",
            lan: lanEndpoint.address,
            port: lanEndpoint.port,
            relayHostID: "9",
            origin: origin2
        )
        await hosts2.pair(link: link2)
        for _ in 0..<200 where !(await manualConn.hasClient) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Directory now omits Studio2 BEFORE `.paired` fires.
        MockDirectory.serve([], at: domain2)
        await hosts2.refreshComputers()
        #expect(hosts2.computer(hostID2) == nil)

        // LAN pairing completes: must NOT restore stale pre-handshake relayHostID "9".
        let welcome2 = Companion.Welcome(version: 1, name: "Studio2", runnerVersion: "0.22.0", platform: "macos", features: ["overview"], lan: lanEndpoint)
        await manualConn.event(.paired(id2.pairing, welcome2))
        await manualConn.event(.route(.lan))
        await manualConn.event(.state(.connected))
        for _ in 0..<200 where hosts2.computer(hostID2)?.pairing == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts2.computer(hostID2)?.computer.relayHostID == nil)
        #expect(!hosts2.hasUsableRelay(for: id2.fingerprint))
        try hosts2.setRoutePolicy(.init(disabled: [.lan]), for: hostID2)
        #expect(hosts2.routesTurnedOff(for: hostID2))
        #expect(hosts2.dialPlan(for: hostID2.rawValue).targets.isEmpty)
    }

    @Test func persistedDirectoryWithLegacyHostPortRowLoadsBothRowsWithoutQuarantine() throws {
        let idA = Self.makeIdentity()
        let idB = Self.makeIdentity()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-legacy-hostport-\(UUID().uuidString).json")
        let badURL = url.appendingPathExtension("bad")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: badURL)
        }

        let payload = """
        {
          "version": 1,
          "computers": {
            "\(idA.fingerprint)": {
              "name": "Healthy Studio",
              "info": { "platform": "macos", "runner_version": "0.22.0" },
              "lan": { "endpoint": { "address": "192.168.1.42", "port": 41920 }, "auto_learned": true },
              "paired_at": "2026-10-22T00:00:00Z"
            },
            "\(idB.fingerprint)": {
              "name": "Legacy Manual Mac",
              "info": { "platform": "macos", "runner_version": "0.22.0" },
              "lan": { "endpoint": { "address": "192.168.1.50:41920", "port": 41920 }, "auto_learned": false },
              "paired_at": "2026-10-22T00:00:00Z"
            }
          }
        }
        """
        try Data(payload.utf8).write(to: url)

        let store = LocalComputerStore.file(at: url)
        let loaded = try store.load()
        #expect(!FileManager.default.fileExists(atPath: badURL.path))
        #expect(loaded.computers.count == 2)
        #expect(loaded.computers[idA.fingerprint]?.lan?.endpoint == DirectEndpoint(address: "192.168.1.42", port: 41920))
        let legacyEndpoint = try #require(loaded.computers[idB.fingerprint]?.lan?.endpoint)
        #expect(legacyEndpoint.address == "192.168.1.50:41920")
        // Transport and new saves still reject the embedded-port endpoint strictly.
        #expect(!legacyEndpoint.isValid)
        #expect(DirectRoute.websocketURL(for: legacyEndpoint) == nil)
        var mutable = loaded
        #expect(throws: RoutePolicyError.self) {
            try mutable.setManualEndpoint(
                fingerprint: idB.fingerprint,
                route: .lan,
                address: "192.168.1.50:41920",
                port: 41920
            )
        }
    }

    @MainActor @Test func terminalRouteSwitchFallbackResetsStaleControlAcrossAllReplyOrders() async throws {
        actor HoldResumeConn: CompanionConnection {
            private(set) var messages: [Companion.ClientMessage] = []
            private var attachWaiter: CheckedContinuation<JSONValue, Error>?
            var isHoldingAttach: Bool { attachWaiter != nil }

            func releaseAttach(_ value: JSONValue) {
                let w = attachWaiter
                attachWaiter = nil
                w?.resume(returning: value)
            }
            func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String,
                     deliver: @escaping @Sendable (HostEvent) async -> Void) async {}
            func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
                let msg = make(UInt64(messages.count + 1))
                messages.append(msg)
                if case .attach(let req) = msg, req.resume != nil {
                    return try await withCheckedThrowingContinuation { attachWaiter = $0 }
                }
                return .null
            }
            func stop(detaching: [String]) async {}
        }

        guard case .snapshot(var baseSnapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        baseSnapshot.session = "s1"

        // Order A (desktop null-first): result:null -> snapshot -> resized(.you / .desktop)
        for finalController in [Companion.Controller.you, .desktop] {
            let conn = HoldResumeConn()
            let terminal = TerminalSession(id: "s1", connection: conn)
            terminal.setCanResume(true)
            terminal.connectionChanged(.connected)
            terminal.attach(columns: Int(baseSnapshot.cols), rows: Int(baseSnapshot.rows))
            await terminal.drainCommands()
            terminal.receive(.snapshot(baseSnapshot), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: "s1", seq: baseSnapshot.seq, cols: baseSnapshot.cols, rows: baseSnapshot.rows, controller: .you)), applied: AppliedMessage())
            terminal.draft = "unsent draft"
            #expect(terminal.canInput && terminal.controller == .you)

            terminal.pauseForRouteSwitch()
            #expect(!terminal.canInput && terminal.inputPaused)
            _ = terminal.reattachForRouteSwitch()
            for _ in 0..<200 where !(await conn.isHoldingAttach) {
                try await Task.sleep(for: .milliseconds(5))
            }

            // Null resume reply arrives BEFORE replacement snapshot/resized: must stay paused, NOT allow stale input.
            await conn.releaseAttach(.null)
            await terminal.drainCommands()
            #expect(!terminal.canInput)
            #expect(!terminal.canTakeControl)
            #expect(terminal.inputPaused)
            #expect(terminal.controller == .none)
            terminal.send([0x61], allowed: true)
            await terminal.drainCommands()
            #expect(await conn.messages.map(\.requestName) == ["attach", "attach"])
            #expect(terminal.latestQueuedInputWriteID == 0)
            #expect(terminal.draft == "unsent draft")

            // Replacement snapshot arrives: still paused until resized arrives.
            var replacement = baseSnapshot
            replacement.seq = baseSnapshot.seq + 5
            terminal.receive(.snapshot(replacement), applied: AppliedMessage())
            #expect(!terminal.canInput && !terminal.canTakeControl && terminal.inputPaused)

            // Fresh resized arrives: restores exact fresh controller.
            terminal.receive(.resized(.init(session: "s1", seq: replacement.seq, cols: replacement.cols, rows: replacement.rows, controller: finalController)), applied: AppliedMessage())
            #expect(terminal.controller == finalController)
            #expect(terminal.canInput == (finalController == .you))
            #expect(terminal.canTakeControl == (finalController != .you))
            #expect(!terminal.inputPaused)
        }

        // Order B: snapshot -> result:null -> resized(.you)
        do {
            let conn = HoldResumeConn()
            let terminal = TerminalSession(id: "s1", connection: conn)
            terminal.setCanResume(true)
            terminal.connectionChanged(.connected)
            terminal.attach(columns: Int(baseSnapshot.cols), rows: Int(baseSnapshot.rows))
            await terminal.drainCommands()
            terminal.receive(.snapshot(baseSnapshot), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: "s1", seq: baseSnapshot.seq, cols: baseSnapshot.cols, rows: baseSnapshot.rows, controller: .you)), applied: AppliedMessage())

            terminal.pauseForRouteSwitch()
            _ = terminal.reattachForRouteSwitch()
            for _ in 0..<200 where !(await conn.isHoldingAttach) { try await Task.sleep(for: .milliseconds(5)) }

            var replacement = baseSnapshot
            replacement.seq = baseSnapshot.seq + 8
            terminal.receive(.snapshot(replacement), applied: AppliedMessage())
            await conn.releaseAttach(.null)
            await terminal.drainCommands()
            #expect(!terminal.canInput && !terminal.canTakeControl && terminal.inputPaused)

            terminal.receive(.resized(.init(session: "s1", seq: replacement.seq, cols: replacement.cols, rows: replacement.rows, controller: .you)), applied: AppliedMessage())
            #expect(terminal.canInput && !terminal.inputPaused)
        }

        // Order C: snapshot -> resized(.desktop) -> late result:null (must preserve fresh controller).
        do {
            let conn = HoldResumeConn()
            let terminal = TerminalSession(id: "s1", connection: conn)
            terminal.setCanResume(true)
            terminal.connectionChanged(.connected)
            terminal.attach(columns: Int(baseSnapshot.cols), rows: Int(baseSnapshot.rows))
            await terminal.drainCommands()
            terminal.receive(.snapshot(baseSnapshot), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: "s1", seq: baseSnapshot.seq, cols: baseSnapshot.cols, rows: baseSnapshot.rows, controller: .you)), applied: AppliedMessage())

            terminal.pauseForRouteSwitch()
            _ = terminal.reattachForRouteSwitch()
            for _ in 0..<200 where !(await conn.isHoldingAttach) { try await Task.sleep(for: .milliseconds(5)) }

            var replacement = baseSnapshot
            replacement.seq = baseSnapshot.seq + 12
            terminal.receive(.snapshot(replacement), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: "s1", seq: replacement.seq, cols: replacement.cols, rows: replacement.rows, controller: .desktop)), applied: AppliedMessage())
            await conn.releaseAttach(.null)
            await terminal.drainCommands()
            #expect(terminal.controller == .desktop && terminal.canTakeControl && !terminal.canInput)
        }
    }

    @Test func lanAddressValidationRejectsEmbeddedPortsAndInvalidColonLiterals() throws {
        // Reject embedded ports, invalid colon literals, schemes, and malformed IPv4/hostnames.
        for bad in [
            "192.168.1.42:41920",
            "studio.local:41920",
            "[::1]:41920",
            "foo:bar",
            "2001:db8::zzzz",
            "http://192.168.1.42",
            "192.168.1.42/path",
            "999.999.999.999",
            "user@192.168.1.42",
        ] {
            #expect(DirectEndpoint.validateAddress(bad) != nil, "Expected \(bad) to be rejected")
            #expect(DirectRoute.websocketURL(for: DirectEndpoint(address: bad, port: 41920)) == nil)
        }

        // Accept valid IPv4, IPv6, and hostnames.
        for good in ["192.168.1.42", "127.0.0.1", "studio.local", "localhost", "::1", "fe80::1", "2001:db8::1"] {
            #expect(DirectEndpoint.validateAddress(good) == nil, "Expected \(good) to be valid")
            #expect(DirectRoute.websocketURL(for: DirectEndpoint(address: good, port: 41920)) != nil)
        }
        #expect(DirectRoute.websocketURL(for: DirectEndpoint(address: "::1", port: 41920))?.absoluteString == "ws://[::1]:41920/runner/v1/channel")
    }

    @MainActor @Test func onlyAnExplicitEditReplacesSavedLANAfterRelayWelcome() async throws {
        let id = Self.makeIdentity()
        let suite = "ResetLanHint.\(UUID().uuidString)"
        let domain = "resethint-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let goodLan = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let badLan = DirectEndpoint(address: "192.168.1.250", port: 41920)
        try keychain.saveDeviceCredential("tok")
        try keychain.saveComputer(id.pairing)

        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "7", origin: origin),
            lan: LearnedEndpoint(endpoint: badLan, autoLearned: false),
            pairedAt: id.pairing.pairedAt,
            lastSeenAt: nil
        )
        try localStore.save(initialLocal)

        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true)
        ], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        // Relay Welcome advertises goodLan while manual badLan is configured.
        let welcome = Companion.Welcome(version: 1, name: "Studio", runnerVersion: "0.22.0", platform: "macos", features: ["overview"], lan: goodLan)
        let relayRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let goodLanRoute = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))

        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .lan(let ep) where ep == goodLan:
                    return goodLanRoute
                case .lan:
                    return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                default:
                    return relayRoute
                }
            },
            directRouteProbe: { endpoint, route, _ in
                route == .lan && endpoint == goodLan ? .reachable(milliseconds: 2) : .unreachable("Offline")
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        let hostID = HostID(rawValue: id.fingerprint)
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .relay {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .relay)
        #expect(hosts.localDirectory.computers[id.fingerprint]?.lan == LearnedEndpoint(endpoint: badLan, autoLearned: false))

        let savedLan = await hosts.verifyAndSaveManualDirectEndpoint(for: hostID, route: .lan, address: goodLan.address, port: String(goodLan.port))
        #expect(savedLan == .saved(endpoint: goodLan, milliseconds: 2))
        #expect(hosts.computer(hostID)?.lanEndpoint == goodLan)
        for _ in 0..<200 where hosts.computer(hostID)?.activeRoute != .lan {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.computer(hostID)?.activeRoute == .lan)
    }

    @MainActor @Test func probeConnectionsEnforcesCurrentHostCheckAndPreservesRelayRetryAfterDuringLanDenial() async throws {
        let id = Self.makeIdentity()
        let other = Self.makeIdentity()
        let suite = "ProbeRetryAfter.\(UUID().uuidString)"
        let domain = "proberetry-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        let lanEndpoint = DirectEndpoint(address: "192.168.1.42", port: 41920)
        try keychain.saveDeviceCredential("tok")
        try keychain.saveComputer(id.pairing)
        try keychain.saveComputer(other.pairing)

        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "7", origin: origin),
            lan: LearnedEndpoint(endpoint: lanEndpoint, autoLearned: true),
            pairedAt: id.pairing.pairedAt,
            lastSeenAt: nil
        )
        initialLocal.upsert(
            fingerprint: other.fingerprint,
            name: "Mini",
            info: .init(platform: "macos"),
            relay: .init(hostID: "8", origin: origin),
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.43", port: 41920), autoLearned: true),
            pairedAt: other.pairing.pairedAt,
            lastSeenAt: nil
        )
        try localStore.save(initialLocal)

        MockDirectory.serve([
            AccountComputer(id: id.fingerprint, relayHostID: "7", name: "Studio", info: .init(platform: "macos"), fingerprint: id.fingerprint, online: true),
            AccountComputer(id: other.fingerprint, relayHostID: "8", name: "Mini", info: .init(platform: "macos"), fingerprint: other.fingerprint, online: true),
        ], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))

        let lanAttempts = OSAllocatedUnfairLock(initialState: 0)
        let relayAttempts = OSAllocatedUnfairLock(initialState: 0)
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: localStore,
            routeFactory: { target in
                switch target {
                case .lan:
                    lanAttempts.withLock { $0 += 1 }
                    return ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied))
                default:
                    relayAttempts.withLock { $0 += 1 }
                    return ScriptedNoiseRoute(mode: .failOpenFailure(RouteFailure(state: .reconnecting, retryAfter: 60)))
                }
            },
            directRouteProbe: stubDirectProbe
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: id.fingerprint)
            try? keychain.deleteComputer(fingerprint: other.fingerprint)
            try? keychain.deleteDeviceCredential()
        }

        let hostID = HostID(rawValue: id.fingerprint)
        let otherID = HostID(rawValue: other.fingerprint)
        hosts.selectSessionsHost(hostID)
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .localNetworkDenied || relayAttempts.withLock({ $0 }) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let lanBefore = lanAttempts.withLock { $0 }
        let relayBefore = relayAttempts.withLock { $0 }
        #expect(relayBefore == 1)

        // Calling probeConnections(for:) with a non-current host is ignored.
        await hosts.probeConnections(for: otherID)
        try await Task.sleep(for: .milliseconds(50))
        #expect(lanAttempts.withLock { $0 } == lanBefore)
        #expect(relayAttempts.withLock { $0 } == relayBefore)

        // Calling probeConnections(for:) on the open host retries LAN WITHOUT clearing Relay Retry-After.
        await hosts.probeConnections(for: hostID)
        for _ in 0..<200 where lanAttempts.withLock({ $0 }) <= lanBefore {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(lanAttempts.withLock { $0 } > lanBefore)
        #expect(relayAttempts.withLock { $0 } == relayBefore, "Retry must keep Relay Retry-After intact during denied-LAN backoff")
    }

    @MainActor @Test func computerStatusOmitsPinnedForCustomRoutesAtAllLatencies() async throws {
        let id = Self.makeIdentity()
        let suite = "PinnedSlowPill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        try keychain.saveComputer(id.pairing)

        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: id.fingerprint,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: nil,
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.42", port: 41920), autoLearned: true),
            routeOverride: ComputerRoutePolicy(useDefault: false, order: [.lan, .relay], disabled: []),
            pairedAt: id.pairing.pairedAt,
            lastSeenAt: nil
        )
        try localStore.save(initialLocal)

        let conn = MockConnection(connects: true)
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: CanonicalOrigin.defaultOrigin)!),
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

        let hostID = HostID(rawValue: id.fingerprint)
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        await conn.event(.route(.lan))
        await conn.event(.latency(12))
        #expect(hosts.computerPillStatus(hostID) == ComputerPillStatus(text: "LAN · 12 ms"))
        #expect(hosts.computerStatus(hostID) == "LAN · 12 ms")
        #expect(ComputersView.pairedRowPresentation(for: hostID, store: hosts).detail == "Connected · 12 ms")
        await conn.event(.latency(240))
        for _ in 0..<200 where hosts.computer(hostID)?.latencyMs != 240 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let slowPill = hosts.computerPillStatus(hostID)
        #expect(slowPill == ComputerPillStatus(text: "LAN · ", highlight: HostLatency(milliseconds: 240)))
    }
}

extension LanRouteTests {
    private func waitForDial(_ condition: () async -> Bool, location: SourceLocation = #_sourceLocation) async {
        for _ in 0..<300 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Expected dial transition did not occur", sourceLocation: location)
    }

    @Test func connectedDropRequiresTwoMissesThenRetriesSilentlyUntilRecovery() async {
        let id = Self.makeIdentity(), log = RouteEventLog()
        let welcome = Companion.Welcome(version: 1, name: "A", runnerVersion: "1", platform: "macos", features: [])
        let live = ScriptedNoiseRoute(mode: .connect(hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false))
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let sleeps = OSAllocatedUnfairLock(initialState: 0)
        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(.init(address: "192.168.1.4"))]) },
            routeFactory: { _ in
                let n = attempts.withLock { $0 += 1; return $0 }
                return n == 1 || n == 5 ? live : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
            },
            reconnectDelay: { _, _ in sleeps.withLock { $0 += 1 }; return 30 }
        )
        let run = Task { await client.run(secret: nil, pairing: id.pairing, name: "Phone", fingerprint: id.fingerprint) { await log.receive($0) } }
        await waitForDial { await log.states.last == .connected }
        await live.close()
        await waitForDial { sleeps.withLock { $0 } == 1 }
        #expect(await log.states.last == .reconnecting)
        await client.probe()
        await waitForDial { sleeps.withLock { $0 } == 2 }
        #expect(await log.states.last == .reconnecting)
        #expect(await !log.states.contains(.offline))
        await client.probe()
        await waitForDial { sleeps.withLock { $0 } == 3 }
        let offline = await log.states
        let routes = await log.routes
        #expect(offline.last == .offline)
        await client.probe()
        await waitForDial { sleeps.withLock { $0 } == 4 }
        #expect(await log.states == offline)
        #expect(await log.routes == routes)
        await client.probe()
        await waitForDial { await log.states.last == .connected }
        #expect(await log.states == offline + [.connected])
        await client.stop()
        await run.value
    }

    @Test func relayCooldownExpiringDuringDeniedLANDialStillRetriesRelay() async {
        let id = Self.makeIdentity(), log = RouteEventLog()
        let welcome = Companion.Welcome(version: 1, name: "A", runnerVersion: "1", platform: "macos", features: [])
        let relay = ScriptedNoiseRoute(mode: .failThenConnect(
            firstFailure: .init(state: .reconnecting, retryAfter: 0.3),
            hostPrivateKey: id.hostPriv, welcome: welcome, resumeSupported: false
        ))
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let client = HostClient(
            planProvider: { RoutePlan(targets: [
                .lan(.init(address: "192.168.1.4")),
                .relay(url: URL(string: "wss://relay.test")!, hostID: "1", credential: "stub")
            ]) },
            routeFactory: { target in
                guard target.isDirect else { return relay }
                let round = attempts.withLock { $0 += 1; return $0 }
                if round == 1 { return ScriptedNoiseRoute(mode: .failOpen(.reconnecting)) }
                return ScriptedNoiseRoute(mode: .failOpen(.localNetworkDenied), onOpen: {
                    if round == 2 { try? await Task.sleep(for: .milliseconds(350)) }
                })
            },
            reconnectDelay: { _, _ in 0 }
        )
        let run = Task { await client.run(secret: nil, pairing: id.pairing, name: "Phone", fingerprint: id.fingerprint) { await log.receive($0) } }
        await waitForDial { await log.states.last == .connected }
        #expect(await log.states.contains(.localNetworkDenied))
        #expect(attempts.withLock { $0 } == 3)
        #expect(await relay.openCount == 2)
        #expect(await log.routes.last == .relay)
        await client.stop()
        await run.value
    }

    @Test func excludedRoundBreaksConsecutiveMissesAndMidDialWakeIsOneShot() async {
        let id = Self.makeIdentity(), log = RouteEventLog(), gate = AsyncGate()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let sleeps = OSAllocatedUnfairLock(initialState: 0)
        let client = HostClient(
            planProvider: { RoutePlan(targets: [.lan(.init(address: "192.168.1.4"))]) },
            routeFactory: { _ in
                let attempt = attempts.withLock { $0 += 1; return $0 }
                switch attempt {
                case 1: return ScriptedNoiseRoute(mode: .gatedFailOpen(gate, .init(state: .reconnecting)))
                case 2: return ScriptedNoiseRoute(mode: .reject(.busy))
                default: return ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                }
            },
            reconnectDelay: { _, _ in sleeps.withLock { $0 += 1 }; return 30 }
        )
        let run = Task { await client.run(secret: nil, pairing: id.pairing, name: "Phone", fingerprint: id.fingerprint) { await log.receive($0) } }
        await waitForDial { attempts.withLock { $0 } == 1 }
        await client.probe()
        await client.probe()
        await gate.release()
        await waitForDial { sleeps.withLock { $0 } == 1 }
        #expect(attempts.withLock { $0 } == 2)
        #expect(await log.states.dropFirst().allSatisfy { $0 == .reconnecting })
        await client.probe()
        await waitForDial { sleeps.withLock { $0 } == 2 }
        #expect(attempts.withLock { $0 } == 3)
        #expect(await !log.states.contains(.offline))
        await client.probe()
        await waitForDial { sleeps.withLock { $0 } == 3 }
        #expect(await log.states.last == .offline)
        await client.stop()
        await run.value
    }

    @Test func capacityAndRejectionNeverConsumeWakeOrSettleOfflineInEitherRacePhase() async {
        let id = Self.makeIdentity()
        let lan = DialTarget.lan(.init(address: "192.168.1.4"))
        let ts = DialTarget.tailscale(.init(address: "100.64.0.1"))
        let relay = DialTarget.relay(url: URL(string: "wss://relay.test")!, hostID: "1", credential: "stub")
        let scenarios: [([DialTarget], ScriptedNoiseRoute.Mode, RouteFailure)] = [
            ([lan], .reject(.busy), .close(4409)),
            ([lan], .reject(.badHandshake), .close(4409)),
            ([lan, ts], .reject(.unknownDevice), .close(4409)),
            ([lan, relay], .hangAfterOpen, .close(4429)),
            ([lan, relay], .reject(.badHandshake), .close(4409)),
            ([relay, lan], .reject(.busy), .close(4409)),
            ([lan, relay], .failOpen(.keyMismatch), .close(4409)),
            ([relay, lan], .failOpen(.unsupportedVersion), .close(4409)),
            ([relay], .failOpen(.reconnecting), .init(state: .reconnecting))
        ]
        for (targets, mode, relayFailure) in scenarios {
            let gate = AsyncGate(), log = RouteEventLog()
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let direct = ScriptedNoiseRoute(mode: mode, onOpen: { _ = await gate.waitCancellable() })
            let relayRoute = ScriptedNoiseRoute(mode: .gatedFailOpen(gate, relayFailure))
            let client = HostClient(
                planProvider: { RoutePlan(targets: targets) },
                routeFactory: { target in
                    switch target {
                    case .relay: relayRoute
                    case .tailscale: ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
                    default: direct
                    }
                },
                directBudget: 0.2,
                directRelayHeadStart: 0.025,
                reconnectDelay: { _, _ in sleeps.withLock { $0 += 1 }; return 30 }
            )
            let run = Task { await client.run(secret: nil, pairing: id.pairing, name: "Phone", fingerprint: id.fingerprint) { await log.receive($0) } }
            let first = targets.first == relay ? relayRoute : direct
            await waitForDial { await first.openCount == 1 }
            await client.probe()
            await gate.release()
            await waitForDial { sleeps.withLock { $0 } == 1 }
            #expect(await first.openCount == 1)
            await client.probe()
            await waitForDial { sleeps.withLock { $0 } == 2 }
            #expect(await first.openCount == 2)
            #expect(await direct.openCount == (targets.contains(lan) ? 2 : 0))
            #expect(await log.states.allSatisfy { $0 == .connecting || $0 == .reconnecting })
            await client.stop()
            await run.value
        }
    }

    @Test func probeRechecksSleepIdentityWhenPlanLookupOverlapsRedial() async {
        let id = Self.makeIdentity(), log = RouteEventLog()
        let holding = OSAllocatedUnfairLock(initialState: false)
        let planLookup = AsyncGate(), releaseLookup = AsyncGate(), dial = AsyncGate()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let sleeps = OSAllocatedUnfairLock(initialState: 0)
        let client = HostClient(
            planProvider: {
                if holding.withLock({ flag in defer { flag = false }; return flag }) {
                    await planLookup.release()
                    _ = await releaseLookup.wait(timeout: .seconds(2))
                }
                return RoutePlan(targets: [.lan(.init(address: "192.168.1.4"))])
            },
            routeFactory: { _ in
                let n = attempts.withLock { $0 += 1; return $0 }
                return n == 2 ? ScriptedNoiseRoute(mode: .gatedFailOpen(dial, .init(state: .reconnecting)))
                              : ScriptedNoiseRoute(mode: .failOpen(.reconnecting))
            },
            reconnectDelay: { _, _ in sleeps.withLock { $0 += 1; return $0 == 1 ? 0.25 : 30 } }
        )
        let run = Task { await client.run(secret: nil, pairing: id.pairing, name: "Phone", fingerprint: id.fingerprint) { await log.receive($0) } }
        await waitForDial { sleeps.withLock { $0 } == 1 }
        holding.withLock { $0 = true }
        let wake = Task { await client.probe() }
        #expect(await planLookup.wait(timeout: .seconds(1)))
        await waitForDial { attempts.withLock { $0 } == 2 }
        await releaseLookup.release()
        await wake.value
        await dial.release()
        await waitForDial { sleeps.withLock { $0 } == 2 }
        #expect(attempts.withLock { $0 } == 3)
        #expect(await log.states.last == .offline)
        await client.stop()
        await run.value
    }
}
