import CryptoKit
import Foundation
import os
import Testing
@testable import Runner

private actor ClientEvents {
    var states: [ConnectionState] = []
    var pair: PairedComputer?
    var latencies: [Int] = []
    var eventOrder: [String] = []
    var messages: [Companion.HostMessage] = []
    var heldReceipts: [AppliedMessage] = []
    var timeline: [String] = []
    private var holding = false
    private var pausingDelivery = false
    var deliveryPaused = false
    private var deliveryGate: CheckedContinuation<Void, Never>?
    func holdMessages() { holding = true }
    func mark(_ label: String) { timeline.append(label) }
    func pauseNextDelivery() { pausingDelivery = true }
    func resumeDelivery() {
        pausingDelivery = false
        deliveryPaused = false
        deliveryGate?.resume()
        deliveryGate = nil
    }
    func applyNext() async { if !heldReceipts.isEmpty { await heldReceipts.removeFirst().applied() } }
    func receive(_ event: HostEvent) async {
        switch event {
        case .state(let state):
            states.append(state)
            eventOrder.append("state:\(state)")
        case .route, .routeSwitching, .routeSwitched:
            break
        case .paired(let pairing, _): pair = pairing
        case .latency(let milliseconds):
            latencies.append(milliseconds)
            eventOrder.append("latency:\(milliseconds)")
        case .message(let message, let receipt):
            if pausingDelivery {
                pausingDelivery = false
                deliveryPaused = true
                await withCheckedContinuation { deliveryGate = $0 }
            }
            messages.append(message)
            if case .status = message { timeline.append("status") }
            if holding { heldReceipts.append(receipt) } else { await receipt.applied() }
        }
    }
}
private actor RejectRoute: ChannelRoute {
    let rejection: ChannelReject
    init(_ rejection: ChannelReject) { self.rejection = rejection }
    func open() {}
    func send(_ frame: Data) {}
    func receive() -> Data { rejection.frame }
    func sendPing() -> Bool { false }
    func close() {}
}
private actor VectorRoute: ChannelRoute {
    let reply: Data
    let initial: Records
    var records: Records
    var frames: [Data] = []
    var heldFrames: [Data] = []
    var stagedFrames: [Data] = []
    var unappliedReceipts: [Records.Receipt] = []
    var creditGrants: [Int] = []
    var waiter: CheckedContinuation<Data, Error>?
    var requests: [Companion.ClientMessage] = []
    var connections: [[Companion.ClientMessage]] = []
    var wireBytes = 0
    var receivedBytes = 0
    var phase = 0
    var sentFrameKinds: [UInt8] = []
    var closed = true
    var grantsCredit: Bool
    var responds: Bool
    var pingResponses = true
    var pingResult = true
    var pingDelay: Duration?
    var blockingWebSocketPing = false
    private var webSocketPingGate: CheckedContinuation<Bool, Never>?
    var pingCount = 0
    var blockingOutgoing = false
    var blockedOutgoingCount = 0
    private var outgoingGate: CheckedContinuation<Void, Error>?
    var closeCleanlyCount = 0
    var shutdownCount = 0
    var teardownTimeline: [String] = []
    private var closeCleanlyGate: AsyncGate?
    let welcome: Data
    init(welcome: Data, grantsCredit: Bool = true, responds: Bool = true) throws {
        let vector = try JSONSerialization.jsonObject(with: CompanionFixtures.data("channel")) as! [String: Any]
        let inputs = vector["inputs"] as! [String: String], pair = vector["pair"] as! [String]
        reply = Data(hex: pair[1]); self.welcome = welcome; self.grantsCredit = grantsCredit; self.responds = responds
        var (browser, _) = try BrowserPair.start(mode: .pin, privateKey: Data(hex: inputs["browserStatic"]!), secret: inputs["pin"]!, sid: Data(hex: inputs["sid"]!), scalar: Data(hex: inputs["browserScalar"]!), fixedEphemeral: Data(hex: inputs["browserEphemeral"]!))
        let (transport, _, _) = try browser.finish(reply, name: "iPhone")
        initial = Records(NoiseTransport(sending: transport.receiving, receiving: transport.sending))
        records = initial
    }
    var isWaiting: Bool { waiter != nil }
    func setResponds(_ value: Bool) { responds = value }
    func setGrantsCredit(_ value: Bool) { grantsCredit = value }
    func setPing(responds: Bool = true, webSocketResult: Bool = true, delay: Duration? = nil, blockWebSocket: Bool = false) {
        pingResponses = responds
        pingResult = webSocketResult
        pingDelay = delay
        blockingWebSocketPing = blockWebSocket
    }
    func finishBlockedWebSocketPing(_ result: Bool) {
        blockingWebSocketPing = false
        webSocketPingGate?.resume(returning: result)
        webSocketPingGate = nil
    }
    func blockOutgoing() { blockingOutgoing = true }
    func unblockOutgoing() {
        blockingOutgoing = false
        outgoingGate?.resume()
        outgoingGate = nil
    }
    func sendPing() async -> Bool {
        pingCount += 1
        if blockingWebSocketPing {
            return await withCheckedContinuation { webSocketPingGate = $0 }
        }
        if let pingDelay { try? await Task.sleep(for: pingDelay) }
        return pingResult
    }
    func open() {
        records = initial; frames = []; heldFrames = []; stagedFrames = []; unappliedReceipts = []; creditGrants = []; phase = 0; closed = false; wireBytes = 0; receivedBytes = 0
        connections.append([])
        outgoingGate?.resume(throwing: RouteFailure(state: .disconnected)); outgoingGate = nil
    }
    func stage(_ message: Companion.HostMessage) throws {
        try records.queue(JSONEncoder().encode(message))
        while let frame = try records.nextFrame() { stagedFrames.append(frame) }
    }
    func stageAndRelease(_ message: Companion.HostMessage) throws {
        try stage(message)
        while releaseStagedFrame() {}
    }
    func releaseStagedFrame() -> Bool {
        guard !stagedFrames.isEmpty else { return false }
        emit(stagedFrames.removeFirst()); return true
    }
    func restoreCredit() {
        grantsCredit = true
        let held = heldFrames; heldFrames = []
        for frame in held { emit(frame) }
        let receipts = unappliedReceipts; unappliedReceipts = []
        for receipt in receipts { records.handled(receipt) }
        while let frame = try? records.nextFrame() { emit(frame) }
    }
    func releaseOneFrame() -> Bool {
        guard !heldFrames.isEmpty else { return false }
        emit(heldFrames.removeFirst()); return true
    }
    private func emit(_ frame: Data) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) } else { frames.append(frame) }
    }
    func send(_ frame: Data) async throws {
        guard !closed else { throw RouteFailure(state: .disconnected) }
        if let kind = frame.first { sentFrameKinds.append(kind) }
        if phase == 0 { phase = 1; emit(reply); return }
        if phase == 1 { phase = 2; return }
        if blockingOutgoing {
            blockedOutgoingCount += 1
            try await withCheckedThrowingContinuation { outgoingGate = $0 }
            guard !closed else { throw RouteFailure(state: .disconnected) }
        }
        wireBytes += frame.count
        var hello = false
        let beforeCredit = records.sendCredit
        let received = try records.receive(frame)
        if records.sendCredit > beforeCredit { creditGrants.append(records.sendCredit - beforeCredit) }
        if let received {
            receivedBytes += received.data.count
            let request = try JSONDecoder().decode(Companion.ClientMessage.self, from: received.data)
            requests.append(request); connections[connections.count - 1].append(request)
            if grantsCredit || request.requestName == "hello" { records.handled(received.receipt) }
            else { unappliedReceipts.append(received.receipt) }
            let response: Data?
            if case .hello = request { hello = true; response = welcome }
            else if case .ping(let value) = request {
                if let pingDelay { try? await Task.sleep(for: pingDelay) }
                response = pingResponses ? try JSONEncoder().encode(Companion.HostMessage.pong(.init(id: value.id))) : nil
            } else if responds {
                let id: UInt64, result: JSONValue
                switch request {
                case .uploadChunk(let value): id = value.id; result = .null
                case .uploadCancel(let value): id = value.id; result = .null
                case .overview(let value): id = value.id; result = .object(["ok": .bool(true)])
                case .input(let value): id = value.id; result = .object([:])
                case .detach(let value): id = value.id; result = .object([:])
                default: return
                }
                response = try JSONEncoder().encode(Companion.HostMessage.result(.init(id: id, result: result)))
            } else { response = nil }
            if let response { try records.queue(response) }
        }
        while let frame = try records.nextFrame() {
            if hello || grantsCredit { emit(frame) } else { heldFrames.append(frame) }
        }
    }
    func receive() async throws -> Data {
        guard !closed else { throw RouteFailure(state: .disconnected) }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func setCloseCleanlyGate(_ gate: AsyncGate?) { closeCleanlyGate = gate }
    func close() {
        closed = true
        waiter?.resume(throwing: RouteFailure(state: .disconnected)); waiter = nil
        outgoingGate?.resume(throwing: RouteFailure(state: .disconnected)); outgoingGate = nil
    }
    func closeCleanly() async {
        closeCleanlyCount += 1
        teardownTimeline.append("closeCleanly.start")
        close()
        if let gate = closeCleanlyGate {
            _ = await gate.wait(timeout: .seconds(5))
        }
        teardownTimeline.append("closeCleanly.done")
    }
    func shutdown() async {
        shutdownCount += 1
        teardownTimeline.append("shutdown")
        close()
    }
    func dropTransiently() {
        closed = true
        waiter?.resume(throwing: RouteFailure(state: .reconnecting)); waiter = nil
        outgoingGate?.resume(throwing: RouteFailure(state: .reconnecting)); outgoingGate = nil
    }
}

private actor WritePause {
    var paused = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { paused = true; await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

struct HostClientTests {
    @Test func echoMeasuresOneSamplePerTerminalBurstAndKeepsLastFive() {
        var echo = EchoLatency()
        let began = ContinuousClock.now
        #expect(echo.median == nil)
        for (index, milliseconds) in [10, 80, 30, 50, 40, 90].enumerated() {
            echo.input("s", at: began)
            echo.input("s", at: began.advanced(by: .milliseconds(1)))
            echo.output("other", at: began.advanced(by: .seconds(1)))
            #expect(echo.sampleCount == min(index, 5))
            echo.output("s", at: began.advanced(by: .milliseconds(milliseconds)))
            echo.output("s", at: began.advanced(by: .seconds(2)))
            #expect(echo.sampleCount == min(index + 1, 5))
        }
        #expect(echo.median == 50)
        echo.input("s", at: began)
        echo.forget("s")
        echo.output("s", at: began.advanced(by: .seconds(30)))
        #expect(echo.median == 50)
    }
    @Test func echoReportsNewSamplesOnceAMinuteAndAfterQuiet() {
        var echo = EchoLatency()
        let began = ContinuousClock.now
        #expect(echo.report(at: began) == nil)
        echo.input("a", at: began)
        echo.output("a", at: began.advanced(by: .milliseconds(40)))
        let first = echo.report(at: began.advanced(by: .seconds(1)))
        #expect(first?.milliseconds == 40 && first?.samples == 1)
        echo.input("b", at: began.advanced(by: .seconds(2)))
        echo.output("b", at: began.advanced(by: .milliseconds(2_080)))
        #expect(echo.report(at: began.advanced(by: .seconds(60))) == nil)
        let second = echo.report(at: began.advanced(by: .seconds(61)))
        #expect(second?.milliseconds == 40 && second?.samples == 2)
        #expect(echo.report(at: began.advanced(by: .seconds(121))) == nil)
        echo.input("a", at: began.advanced(by: .seconds(180)))
        echo.output("a", at: began.advanced(by: .milliseconds(180_060)))
        let afterQuiet = echo.report(at: began.advanced(by: .milliseconds(180_060)))
        #expect(afterQuiet?.milliseconds == 60 && afterQuiet?.samples == 3)
    }
    private func entropy() -> HostClient.PairingEntropy {
        .init(privateKey: Data(repeating: 1, count: 32), sid: Data(repeating: 5, count: 16), scalar: Data(repeating: 6, count: 32), ephemeral: Data(repeating: 3, count: 32))
    }
    @Test func helloWelcomePairTrustRequestIDsAndFeatureGating() async throws {
        let route = try VectorRoute(welcome: Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview"]}"#.utf8)), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy())
        let run = Task { await client.run(secret: PairingSecret(mode: .pin, value: "012345"), pairing: nil, name: "iPhone", fingerprint: "cfa5 70c6 53bd 212b 10a9", deliver: { await events.receive($0) }) }
        for _ in 0..<200 {
            if await events.states.contains(.connected) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await events.states.contains(.connected))
        #expect(await events.pair?.fingerprint == "cfa5 70c6 53bd 212b 10a9")
        let first = try await client.request { .overview(.init(id: $0)) }
        #expect(first == .object(["ok": .bool(true)]))
        _ = try await client.request { .overview(.init(id: $0)) }
        do { _ = try await client.request { .post(.init(id: $0, mission: "m", to: [], text: "unsupported")) }; Issue.record("Unsupported feature was sent") }
        catch let error as ServiceFailure { #expect(error.code == "unknownRequest") }
        let messages = await route.requests
        #expect(messages.first == .hello(.ios()))
        #expect(messages.dropFirst() == [.overview(.init(id: 1)), .overview(.init(id: 2))])
        await client.stop(); await run.value
    }
    @Test func unsupportedWelcomeDoesNotPersistKeys() async throws {
        let route = try VectorRoute(welcome: CompanionFixtures.data("unsupported_version")), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy())
        await client.run(secret: PairingSecret(mode: .pin, value: "012345"), pairing: nil, name: "iPhone", fingerprint: "cfa5 70c6 53bd 212b 10a9", deliver: { await events.receive($0) })
        #expect(await events.states.last == .unsupportedVersion)
        #expect(await events.pair == nil)
    }
    @Test func hostKeyMismatchRejectsBeforeSendingPairFinish() async throws {
        let route = try VectorRoute(welcome: Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview"]}"#.utf8)), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy())
        let wrongFingerprint = ComputerFingerprint.format(Data(repeating: 0xef, count: 32))
        await client.run(secret: PairingSecret(mode: .pin, value: "012345"), pairing: nil, name: "iPhone", fingerprint: wrongFingerprint, deliver: { await events.receive($0) })
        #expect(await events.states.last == .keyMismatch)
        #expect(await events.pair == nil)
        #expect(await route.sentFrameKinds == [3])
    }
    @Test func pairedClientReconnectsWithNoiseIKInsteadOfReusingPairingSecret() async throws {
        let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), reconnectDelay: { _, _ in 0.01 })
        let run = try await start(client, events: events)
        #expect(await route.sentFrameKinds.first == 3)
        await route.dropTransiently()
        for _ in 0..<200 where !(await route.sentFrameKinds.contains(1)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let kinds = await route.sentFrameKinds
        #expect(kinds.filter { $0 == 3 }.count == 1)
        #expect(kinds.contains(1))
        await client.stop(); await run.value
    }
    @Test func allChannelRejectsHaveStatesAndKeepPinnedKey() async throws {
        for reject in ChannelReject.allCases {
            let events = ClientEvents(), client = HostClient(route: RejectRoute(reject))
            let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(repeating: 2, count: 32), name: "Mac", pairedAt: Date())
            await client.run(secret: PairingSecret(mode: .pin, value: "012345"), pairing: pairing, name: "iPhone", fingerprint: pairing.fingerprint, deliver: { await events.receive($0) })
            #expect(await events.states.last == HostClient.failure(reject).state)
            #expect(pairing.publicKey == Data(repeating: 2, count: 32))
        }
    }
    private var fullWelcome: Data { Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview","input","detach"]}"#.utf8) }
    private func start(_ client: HostClient, events: ClientEvents) async throws -> Task<Void, Never> {
        let before = await events.states.filter { $0 == .connected }.count
        let task = Task { await client.run(secret: PairingSecret(mode: .pin, value: "012345"), pairing: nil, name: "iPhone", fingerprint: "cfa5 70c6 53bd 212b 10a9", deliver: { await events.receive($0) }) }
        for _ in 0..<200 {
            if await events.states.filter({ $0 == .connected }).count > before { return task }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Client never welcomed")
        return task
    }
    @Test func uploadsUseAdvertisedCapabilityAndOriginalChannel() async throws {
        let route = try VectorRoute(welcome: Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"1","platform":"macos","features":["upload"]}"#.utf8))
        let client = HostClient(route: route, pairingEntropy: entropy()), events = ClientEvents()
        let run = try await start(client, events: events)
        let generation = try #require(await events.messages.compactMap { message -> UInt64? in
            if case .welcome(let welcome) = message { return welcome.channelGeneration }
            return nil
        }.first)
        let chunk = try await client.submit(on: generation) {
            .uploadChunk(.init(id: $0, uploadId: "a", offset: 0, data: .init(Data([1]))))
        }
        #expect(try await chunk.value == .null)
        do {
            _ = try await client.submit(on: generation - 1) { .uploadCancel(.init(id: $0, uploadId: "stale")) }
            Issue.record("Accepted stale generation")
        } catch is RouteFailure {}
        do {
            _ = try await client.submit(on: generation) { .terminalPasteUploads(.init(id: $0, session: "s", uploads: ["a"])) }
            Issue.record("Accepted unsupported paste")
        } catch let error as ServiceFailure { #expect(error.code == "unknownRequest") }
        let cancel = try await client.submit(on: generation) { .uploadCancel(.init(id: $0, uploadId: "a")) }
        #expect(try await cancel.value == .null)
        #expect(await route.requests.map(\.requestName) == ["hello", "uploadChunk", "uploadCancel"])
        await client.stop(); await run.value
    }
    @Test func connectionMeasuresOnlyTheFirstOutputAfterInputToThatTerminal() async throws {
        let route = try VectorRoute(welcome: fullWelcome), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy())
        let run = try await start(client, events: events)
        for text in ["a", "b"] { _ = try await client.request { .input(.init(id: $0, session: "s", data: .init(Data(text.utf8)))) } }
        #expect(await client.echo.sampleCount == 0)
        for (session, count) in [("other", 0), ("s", 1), ("s", 1)] {
            try await route.stage(.output(.init(session: session, seq: 1, data: .init(Data("echo".utf8)))))
            #expect(await route.releaseStagedFrame())
            for _ in 0..<200 where !(await route.isWaiting) { try await Task.sleep(for: .milliseconds(2)) }
            #expect(await client.echo.sampleCount == count)
        }
        await client.stop(); await run.value
        #expect(await client.echo.sampleCount == 0)
    }
    @Test func shutdownDoesNotWaitForStalledRequestAcknowledgements() async throws {
        let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy())
        let run = try await start(client, events: events)
        let pending = Task { try? await client.request { .overview(.init(id: $0)) } }
        for _ in 0..<200 {
            if await route.requests.contains(where: { $0.requestName == "overview" }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let clock = ContinuousClock(), began = clock.now
        await client.stop(detaching: ["s"])
        #expect(began.duration(to: clock.now) < .seconds(1))
        #expect(await pending.value == nil)
        await run.value
        #expect(await route.closed)
    }

    @Test func explicitStopFlushesDetachEvenWithActiveWriterOrMultiFrameOutgoingMessage() async throws {
        // 1) Active writer blocked in route.send on a single-frame message: stop(detaching:) waits for writer and flushes detach frames.
        do {
            let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
            let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
            let run = try await start(client, events: events)
            await route.blockOutgoing()
            _ = await client.submit { .overview(.init(id: $0)) }
            for _ in 0..<200 where await route.blockedOutgoingCount < 1 {
                try await Task.sleep(for: .milliseconds(2))
            }
            let stopTask = Task { await client.stop(detaching: ["s1", "s2"]) }
            try await Task.sleep(for: .milliseconds(20))
            await route.unblockOutgoing()
            await stopTask.value
            await run.value
            let detached = await route.requests.compactMap { if case .detach(let req) = $0 { req.session } else { nil } }
            #expect(detached == ["s1", "s2"])
        }

        // 2) Active multi-frame outgoing message (channel.hasOutgoingMessage == true, offset > 0):
        //    80_000 bytes base64-encode to ~106.7 KB (> 65_518-byte maxRecordBody), leaving partial outgoing data in Records.
        do {
            let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
            let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
            let run = try await start(client, events: events)
            await route.blockOutgoing()
            let multiFramePayload = Data(repeating: 65, count: 80_000)
            _ = await client.submit { .input(.init(id: $0, session: "s1", data: .init(multiFramePayload))) }
            for _ in 0..<200 where await route.blockedOutgoingCount < 1 {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(await route.blockedOutgoingCount == 1)
            #expect(await client.hasPendingChannelOutgoingMessage, "first record must leave partial outgoing message in channel")
            let stopTask = Task { await client.stop(detaching: ["s1"]) }
            try await Task.sleep(for: .milliseconds(20))
            await route.unblockOutgoing()
            await stopTask.value
            await run.value
            let inputs = await route.requests.compactMap { if case .input(let req) = $0 { req.data.data } else { nil } }
            let detached = await route.requests.compactMap { if case .detach(let req) = $0 { req.session } else { nil } }
            #expect(inputs == [multiFramePayload])
            #expect(detached == ["s1"])
        }

        // 3) Credit-blocked outgoing message (512 KiB window exhausted): stop(detaching:) keeps receiving credit
        //    within the 200 ms budget, finishes the in-flight input, and flushes Detach.
        do {
            let route = try VectorRoute(welcome: fullWelcome, grantsCredit: false, responds: false), events = ClientEvents()
            let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
            let run = try await start(client, events: events)
            let blockedProbe = ActorFlag()
            await client.observeNextWrite(blocked: true) { await blockedProbe.set() }
            let largePayload = Data(repeating: 120, count: 420_000)
            let pending = Task { try? await client.request { .input(.init(id: $0, session: "s1", data: .init(largePayload))) } }
            for _ in 0..<200 where !(await blockedProbe.value) {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(await blockedProbe.value, "writer must actually block on send credit before stop begins")
            #expect(await client.hasPendingChannelOutgoingMessage)
            let stopTask = Task { await client.stop(detaching: ["s1"]) }
            try await Task.sleep(for: .milliseconds(25))
            await route.restoreCredit()
            await stopTask.value
            await run.value
            #expect(await pending.value == nil)
            let inputs = await route.requests.compactMap { if case .input(let req) = $0 { req.data.data } else { nil } }
            let detached = await route.requests.compactMap { if case .detach(let req) = $0 { req.session } else { nil } }
            #expect(inputs == [largePayload])
            #expect(detached == ["s1"])
        }

        // 4) Permanently stalled active writer still aborts at the 200 ms deadline instead of hanging stop(detaching:).
        do {
            let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
            let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
            let run = try await start(client, events: events)
            await route.blockOutgoing()
            _ = await client.submit { .overview(.init(id: $0)) }
            for _ in 0..<200 where await route.blockedOutgoingCount < 1 {
                try await Task.sleep(for: .milliseconds(2))
            }
            let clock = ContinuousClock(), began = clock.now
            await client.stop(detaching: ["s1"])
            #expect(began.duration(to: clock.now) < .seconds(1))
            await run.value
            #expect(await route.closed)
        }

        // 5) Permanently credit-blocked outgoing message without restored credit aborts at the 200 ms deadline.
        do {
            let route = try VectorRoute(welcome: fullWelcome, grantsCredit: false, responds: false), events = ClientEvents()
            let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
            let run = try await start(client, events: events)
            let blockedProbe = ActorFlag()
            await client.observeNextWrite(blocked: true) { await blockedProbe.set() }
            _ = await client.submit { .input(.init(id: $0, session: "s1", data: .init(Data(repeating: 120, count: 420_000)))) }
            for _ in 0..<200 where !(await blockedProbe.value) {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(await blockedProbe.value)
            let clock = ContinuousClock(), began = clock.now
            await client.stop(detaching: ["s1"])
            #expect(began.duration(to: clock.now) < .seconds(1))
            await run.value
            #expect(await route.closed)
        }
    }

    @MainActor @Test func cleanCloseStopCallsCloseCleanlyWithoutSendingDetachAndPreservesSettleBeforeShutdown() async throws {
        let attachWelcome = Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview","attach","input","detach","terminalResume"]}"#.utf8)
        let route = try VectorRoute(welcome: attachWelcome, responds: true)
        let closeGate = AsyncGate()
        await route.setCloseCleanlyGate(closeGate)
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let host = HostStore(
            computer: .init(id: "host", name: "Mac", info: .init(platform: "macos"), fingerprint: "cfa5 70c6 53bd 212b 10a9", online: true),
            pairing: nil,
            connection: client
        )
        host.start(secret: PairingSecret(mode: .pin, value: "012345"))
        for _ in 0..<200 where host.state != .connected || !host.features.contains("attach") {
            try await Task.sleep(for: .milliseconds(5))
        }
        let terminal = host.terminal("s1")
        terminal.attach(columns: 52, rows: 36)
        for _ in 0..<200 where !(await route.requests.contains(where: { $0.requestName == "attach" })) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(terminal.isAttached)

        // Background clean close must preserve closeCleanly() settle window before shutdown() and send zero Detach frames.
        let stopTask = host.beginStop(releaseState: false, cleanClose: true)
        for _ in 0..<200 where await route.closeCleanlyCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await route.shutdownCount == 0, "run() must not call shutdown() while stop(cleanClose: true) is still settling closeCleanly()")
        await closeGate.release()
        await stopTask.value

        let timeline = await route.teardownTimeline
        let doneIdx = try #require(timeline.firstIndex(of: "closeCleanly.done"))
        let shutdownIdx = try #require(timeline.firstIndex(of: "shutdown"))
        #expect(doneIdx < shutdownIdx)
        let detached = await route.requests.compactMap { if case .detach(let req) = $0 { req.session } else { nil } }
        #expect(detached.isEmpty)

        // Contrast with explicit HostStore stop (cleanClose: false): sends ClientMessage::Detach for the attached terminal.
        let route2 = try VectorRoute(welcome: attachWelcome, responds: true)
        let client2 = HostClient(route: route2, pairingEntropy: entropy(), requestTimeout: 5)
        let host2 = HostStore(
            computer: .init(id: "host2", name: "Mac", info: .init(platform: "macos"), fingerprint: "cfa5 70c6 53bd 212b 10a9", online: true),
            pairing: nil,
            connection: client2
        )
        host2.start(secret: PairingSecret(mode: .pin, value: "012345"))
        for _ in 0..<200 where host2.state != .connected || !host2.features.contains("attach") {
            try await Task.sleep(for: .milliseconds(5))
        }
        let terminal2 = host2.terminal("s2")
        terminal2.attach(columns: 52, rows: 36)
        for _ in 0..<200 where !(await route2.requests.contains(where: { $0.requestName == "attach" })) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await host2.stop(releaseState: true)
        let detached2 = await route2.requests.compactMap { if case .detach(let req) = $0 { req.session } else { nil } }
        #expect(detached2 == ["s2"])
        #expect(await route2.closeCleanlyCount == 0)
    }
    @Test(arguments: [false, true])
    func creditBlockedInputIsDiscardedOnStopOrTimeout(_ timeout: Bool) async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: timeout ? 0.2 : 20)
        let run = try await start(client, events: events)
        let large = Data(repeating: 120, count: 500_000)
        let first = Task { try? await client.request { .input(.init(id: $0, session: "s", data: .init(large))) } }
        for _ in 0..<200 {
            if await route.wireBytes > 500_000 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await route.wireBytes > 500_000)
        let old = Task { try? await client.request { .input(.init(id: $0, session: "s", data: .init(Data("old queued input".utf8)))) } }
        for _ in 0..<100 {
            if await client.queuedMessageCount > 0 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await client.queuedMessageCount > 0)
        if timeout {
            _ = await first.value
            #expect(!(await route.closed))
            await client.stop(); await run.value
        } else {
            await Task.yield(); await client.stop(); await run.value
        }
        let firstValue = await first.value, oldValue = await old.value
        #expect(firstValue == nil && oldValue == nil)
        await route.restoreCredit()
        let restarted = try await start(client, events: events)
        _ = try await client.request { .input(.init(id: $0, session: "s", data: .init(Data("fresh".utf8)))) }
        await client.stop(); await restarted.value
        let second = await route.connections.last ?? []
        #expect(second.first == .hello(.ios()))
        let inputs = second.compactMap { if case .input(let request) = $0 { request.data.data } else { nil as Data? } }
        #expect(inputs == [Data("fresh".utf8)])
    }
    @Test func sameChannelCreditResumesLargeAndQueuedInput() async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 2)
        let run = try await start(client, events: events)
        let large = Data(repeating: 120, count: 500_000), marker = Data("queued after credit".utf8)
        let first = Task { try? await client.request { .input(.init(id: $0, session: "s", data: .init(large))) } }
        for _ in 0..<200 where await route.wireBytes <= 500_000 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.wireBytes > 500_000)
        let second = Task { try? await client.request { .input(.init(id: $0, session: "s", data: .init(marker))) } }
        for _ in 0..<200 where await client.queuedMessageCount == 0 { await Task.yield() }
        #expect(await client.queuedMessageCount == 1)
        await route.restoreCredit()
        let firstResult = await first.value, secondResult = await second.value
        #expect(firstResult != nil && secondResult != nil)
        let inputs = await route.requests.compactMap { if case .input(let request) = $0 { request.data.data } else { nil as Data? } }
        #expect(inputs == [large, marker])
        #expect(await route.connections.count == 1)
        await client.stop(); await run.value
    }
    @Test func blockedWriterDropsCancelledScrollBeforeNextKey() async throws {
        let route = try VectorRoute(welcome: fullWelcome), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        await route.blockOutgoing()
        let paste = await client.submit { .input(.init(id: $0, session: "s", data: .init(Data("paste".utf8)))) }
        for _ in 0..<200 where await route.blockedOutgoingCount == 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.blockedOutgoingCount == 1)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let expired = await client.submitScroll(ScrollDispatch(cancelled: cancelled, deadline: .now - .seconds(1))) {
            .input(.init(id: $0, session: "s", data: .init(Data("expired".utf8))))
        }
        #expect(await client.queuedMessageCount == 0)
        let wheel = await client.submitScroll(ScrollDispatch(cancelled: cancelled, deadline: .now + .seconds(5))) {
            .input(.init(id: $0, session: "s", data: .init(Data("wheel".utf8))))
        }
        #expect(await client.queuedMessageCount == 1)
        cancelled.withLock { $0 = true }
        let enter = await client.submit { .input(.init(id: $0, session: "s", data: .init(Data([13])))) }
        await route.unblockOutgoing()
        _ = try await (paste.value, expired.value, wheel.value, enter.value)
        let inputs = await route.requests.compactMap { if case .input(let req) = $0 { req.data.data } else { nil as Data? } }
        #expect(inputs == [Data("paste".utf8), Data([13])])
        await client.stop(); await run.value
    }

    @Test func submittedInputReachesTheWireInOrderBeforeAnyReply() async throws {
        let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        var replies: [Task<JSONValue, Error>] = []
        for text in ["a", "b", "c"] { replies.append(await client.submit { .input(.init(id: $0, session: "s", data: .init(Data(text.utf8)))) }) }
        for _ in 0..<200 where await route.requests.count < 4 { try await Task.sleep(for: .milliseconds(2)) }
        let inputs = await route.requests.compactMap { if case .input(let request) = $0 { request.data.data } else { nil as Data? } }
        #expect(inputs == ["a", "b", "c"].map { Data($0.utf8) })
        await client.stop(); await run.value
        for reply in replies { #expect((try? await reply.value) == nil) }
    }
    @Test func creditBetweenBlockedWriterCompletionAndCleanupRepumpsImmediately() async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: false, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        let pause = WritePause()
        await client.observeNextWrite(blocked: true) { await pause.pause() }
        let large = Data(repeating: 120, count: 420_000)
        let pending = Task { try? await client.request { .input(.init(id: $0, session: "s", data: .init(large))) } }
        for _ in 0..<200 where !(await pause.paused) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await pause.paused)
        #expect(await route.requests.count == 1)
        #expect(await route.releaseOneFrame())
        for _ in 0..<200 where await route.requests.count == 1 { try await Task.sleep(for: .milliseconds(2)) }
        // No second frame, request, timeout or waiter cleanup may be needed to use this credit.
        let inputs = await route.requests.compactMap { if case .input(let request) = $0 { request.data.data } else { nil as Data? } }
        #expect(inputs == [large])
        #expect(await pause.paused)
        #expect(await route.connections.count == 1)
        await pause.resume()
        await client.stop(); await run.value
        #expect(await pending.value == nil)
    }
    @Test(arguments: [false, true])
    func idleWriterReturnsCreditAfterReceiveOrApplicationProgress(_ applicationBoundary: Bool) async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: false, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        for _ in 0..<200 where !(await route.isWaiting) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.isWaiting)
        if applicationBoundary { await events.holdMessages() }
        let data = Data(repeating: 120, count: applicationBoundary ? 49_080 : 150_000)
        try await route.stage(.output(.init(session: "s", seq: 1, data: .init(data))))
        #expect(await route.releaseStagedFrame())
        if applicationBoundary {
            for _ in 0..<200 where await events.heldReceipts.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            #expect(await events.heldReceipts.count == 1)
        } else {
            for _ in 0..<200 where !(await route.isWaiting) { try await Task.sleep(for: .milliseconds(2)) }
            #expect(await route.isWaiting)
        }
        let beforeCredit = await route.creditGrants.count
        let pause = WritePause()
        await client.observeNextWrite(blocked: false) { await pause.pause() }
        let pending = Task { try? await client.request { .overview(.init(id: $0)) } }
        for _ in 0..<200 where !(await pause.paused) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await pause.paused)
        if applicationBoundary { await events.applyNext() }
        else { #expect(await route.releaseStagedFrame()) }
        for _ in 0..<200 where await route.creditGrants.count == beforeCredit { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.creditGrants.count == beforeCredit + 1)
        #expect(await route.requests.map(\.requestName) == ["hello", "overview"])
        #expect(await route.connections.count == 1)
        #expect(await pause.paused)
        await pause.resume()
        await client.stop(); await run.value
        #expect(await pending.value == nil)
    }
    @Test func reconnectingRouteFailureHasReadableDescription() {
        #expect(RouteFailure(state: .reconnecting).localizedDescription == "Reconnecting")
    }
    @Test func unreachableRouteFailureHasReadableDescription() {
        #expect(RouteFailure(state: .offline).localizedDescription == "Can’t reach the computer")
        #expect(RouteFailure(state: .disconnected).localizedDescription == "Can’t reach the computer")
    }
    @Test func relayRefusalAndCloseStates() {
        #expect(RouteFailure.http(401).state == .signedOut)
        #expect(RouteFailure.http(403).state == .badHandshake)
        #expect(RouteFailure.http(404).state == .notFound)
        let http429 = RouteFailure.http(429, retryAfter: "12")
        #expect(http429.state == .reconnecting && http429.retryAfter == 12)
        #expect(RouteFailure.http(503).state == .reconnecting)
        #expect(RouteFailure.close(4409).state == .offline)
        #expect(!ConnectionState.offline.retries && !ConnectionState.signedOut.retries && !ConnectionState.notFound.retries && ConnectionState.reconnecting.retries)
        #expect(RouteFailure.close(4401).state == .signedOut)
        #expect(RouteFailure.close(4404).state == .notFound)
        #expect(RouteFailure.close(4426).state == .unsupportedVersion)
        #expect(RouteFailure.close(4429).state == .tooManyChannels)
        #expect(RouteFailure.close(4410).state == .reconnecting)
        #expect(RouteFailure.close(1012).state == .reconnecting)
    }
    @Test func relayUsesReturnedEndpointWithoutOriginOrCookies() async {
        let route = RelayRoute(url: URL(string: "wss://relay.example:9443/phone/client?route=one")!, host: "123", credential: "fixture")
        let request = await route.request()
        #expect(request.url?.absoluteString == "wss://relay.example:9443/phone/client?route=one&host=123")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == "runner-client.v1")
        #expect(request.value(forHTTPHeaderField: "Origin") == nil && request.value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test func readAheadDeliversNextFrameWhileTerminalMessageIsUnappliedAndCreditsAfterApplication() async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: true, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        await events.holdMessages()
        let firstPayload = Data(repeating: 65, count: 49_080)
        try await route.stageAndRelease(.output(.init(session: "s", seq: 1, data: .init(firstPayload))))
        try await route.stageAndRelease(.output(.init(session: "s", seq: 2, data: .init(Data("second".utf8)))))
        for _ in 0..<200 where await events.heldReceipts.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await events.heldReceipts.count == 2)
        #expect(!(await events.heldReceipts[0].isApplied))
        #expect(await route.creditGrants.isEmpty)
        await events.applyNext()
        for _ in 0..<200 where await route.creditGrants.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.creditGrants.count == 1)
        await client.stop(); await run.value
    }

    @Test func blockedRouteSendDoesNotStopReceivingOrDelivering() async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: true, responds: true), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        await route.blockOutgoing()
        let blockedRequest = Task { try? await client.request { .overview(.init(id: $0)) } }
        for _ in 0..<200 where await route.blockedOutgoingCount == 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.blockedOutgoingCount == 1)
        try await route.stageAndRelease(.status(.init(session: "s", status: WireValue(.idle), reason: nil, unread: false)))
        for _ in 0..<200 where !(await events.messages.contains(where: { if case .status = $0 { true } else { false } })) {
            try await Task.sleep(for: .milliseconds(2))
        }
        let receivedStatus = await events.messages.contains { if case .status = $0 { true } else { false } }
        #expect(receivedStatus)
        #expect(await route.blockedOutgoingCount == 1)
        await route.unblockOutgoing()
        #expect(await blockedRequest.value == .object(["ok": .bool(true)]))
        await client.stop(); await run.value
    }

    @Test func repliesDoNotOvertakeEarlierDelayedPushes() async throws {
        let route = try VectorRoute(welcome: fullWelcome, grantsCredit: true, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5)
        let run = try await start(client, events: events)
        await events.pauseNextDelivery()
        let reply = Task {
            let value = try await client.request { .overview(.init(id: $0)) }
            await events.mark("result")
            return value
        }
        for _ in 0..<200 where await route.requests.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        try await route.stageAndRelease(.status(.init(session: "s", status: WireValue(.working), reason: nil, unread: false)))
        for _ in 0..<200 where !(await events.deliveryPaused) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await events.deliveryPaused)
        try await route.stageAndRelease(.result(.init(id: 1, result: .object(["ordered": .bool(true)]))))
        try await Task.sleep(for: .milliseconds(40))
        #expect(await events.timeline.isEmpty)
        await events.resumeDelivery()
        #expect(try await reply.value == .object(["ordered": .bool(true)]))
        #expect(await events.timeline == ["status", "result"])

        // Closing the route while a push delivery is held still preserves an already-received reply while failing unresolved requests.
        await events.pauseNextDelivery()
        let resolvedTask = await client.submit { .overview(.init(id: $0)) }
        let unresolved = await client.submit { .overview(.init(id: $0)) }
        let resolvedBeforeClose = Task {
            let value = try await resolvedTask.value
            await events.mark("survivedClose")
            return value
        }
        for _ in 0..<200 where await route.requests.count < 4 { try await Task.sleep(for: .milliseconds(2)) }
        try await route.stageAndRelease(.status(.init(session: "s", status: WireValue(.idle), reason: nil, unread: false)))
        for _ in 0..<200 where !(await events.deliveryPaused) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await events.deliveryPaused)
        try await route.stageAndRelease(.result(.init(id: 2, result: .object(["survived": .bool(true)]))))
        for _ in 0..<200 where !(await route.isWaiting) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await route.isWaiting)
        await route.close()
        #expect((try? await unresolved.value) == nil)
        await events.resumeDelivery()
        #expect(try await resolvedBeforeClose.value == .object(["survived": .bool(true)]))
        await run.value
        #expect(await events.timeline.suffix(3) == ["result", "status", "survivedClose"])
    }

    @Test func livenessDeadlineEndsSilentConnectionAndKeepalivesResetIt() async throws {
        let vectorSilent = try VectorRoute(welcome: fullWelcome, responds: false), silentEvents = ClientEvents()
        let silentClient = HostClient(route: vectorSilent, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 0.2, pingInterval: 10, reconnectDelay: { _, _ in 10 })
        let silentRun = try await start(silentClient, events: silentEvents)
        for _ in 0..<200 where !(await silentEvents.states.contains(.reconnecting)) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await silentEvents.states.last == .reconnecting)
        #expect(await vectorSilent.closed)
        await silentClient.stop(); await silentRun.value

        let pingWelcome = Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview","ping"]}"#.utf8)
        let pingRoute = try VectorRoute(welcome: pingWelcome, responds: false), pingEvents = ClientEvents()
        await pingRoute.setPing(responds: true)
        let pingClient = HostClient(route: pingRoute, pairingEntropy: entropy(), requestTimeout: 0.15, livenessTimeout: 0.35, pingInterval: 0.08)
        let pingRun = try await start(pingClient, events: pingEvents)
        try await Task.sleep(for: .milliseconds(450))
        #expect(!(await pingEvents.states.contains(.reconnecting)))
        #expect(await pingRoute.connections.count == 1)
        #expect(await pingRoute.requests.filter { $0.requestName == "ping" }.count >= 2)
        await pingClient.stop(); await pingRun.value

        let wsRoute = try VectorRoute(welcome: fullWelcome, responds: false), wsEvents = ClientEvents()
        await wsRoute.setPing(responds: false, webSocketResult: true)
        let wsClient = HostClient(route: wsRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 0.35, pingInterval: 0.08)
        let wsRun = try await start(wsClient, events: wsEvents)
        try await Task.sleep(for: .milliseconds(450))
        #expect(!(await wsEvents.states.contains(.reconnecting)))
        #expect(await wsRoute.connections.count == 1)
        #expect(await wsRoute.pingCount >= 2)
        await wsClient.stop(); await wsRun.value

        // Unanswered ping does not itself fail the connection when other traffic resets liveness near expiry.
        let unansweredRoute = try VectorRoute(welcome: pingWelcome, responds: false), unansweredEvents = ClientEvents()
        await unansweredRoute.setPing(responds: false)
        let unansweredClient = HostClient(route: unansweredRoute, pairingEntropy: entropy(), requestTimeout: 0.05, livenessTimeout: 0.25, pingInterval: 0.06)
        let unansweredRun = try await start(unansweredClient, events: unansweredEvents)
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(180))
            try await unansweredRoute.stageAndRelease(.status(.init(session: "s", status: WireValue(.working), reason: nil, unread: false)))
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(!(await unansweredEvents.states.contains(.reconnecting)))
        #expect(await unansweredRoute.connections.count == 1)
        await unansweredClient.stop()
        // Stopping before the liveness deadline cancels the silence timer so no late retire fires.
        try await Task.sleep(for: .milliseconds(300))
        await unansweredRun.value
        #expect(await unansweredEvents.states.last == .connected)
    }

    @Test func timedOutRequestFailsAloneAndDropsLateReplyWithoutDroppingConnection() async throws {
        let route = try VectorRoute(welcome: fullWelcome, responds: false), events = ClientEvents()
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 0.12)
        let run = try await start(client, events: events)
        do {
            _ = try await client.request { .overview(.init(id: $0)) }
            Issue.record("Expected timeout")
        } catch let error as ServiceFailure {
            #expect(error.code == "timeout")
        }
        #expect(!(await route.closed))
        #expect(await route.connections.count == 1)
        // Late reply for id 1 is ignored, and a new request on the same connection succeeds.
        try await route.stageAndRelease(.result(.init(id: 1, result: .object(["late": .bool(true)]))))
        await route.setResponds(true)
        let fresh = try await client.request { .overview(.init(id: $0)) }
        #expect(fresh == .object(["ok": .bool(true)]))
        #expect(await route.connections.count == 1)
        await client.stop(); await run.value
    }

    @Test func jitteredReconnectDelaysStayWithinHalfToFullStepAndHonorRetryAfter() {
        let expectedCaps: [Double] = [1, 2, 4, 8, 16, 30, 30]
        for (attempt, cap) in expectedCaps.enumerated() {
            var samples = [Double]()
            for _ in 0..<40 {
                let delay = HostClient.reconnectDelay(attempt: attempt)
                #expect(delay >= cap / 2 && delay <= cap)
                samples.append(delay)
            }
            #expect(samples.min()! < samples.max()!)
        }
        #expect(HostClient.reconnectDelay(attempt: 4, retryAfter: 12) == 12)
    }

    @Test func keepaliveProbesEmitLatencyImmediatelyOnWelcomeAndFilterStaleOrUnknownPongs() async throws {
        let pingWelcome = Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview","ping"]}"#.utf8)
        let route = try VectorRoute(welcome: pingWelcome, responds: false), events = ClientEvents()
        await route.setPing(responds: true, delay: .milliseconds(25))
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 30)
        let run = try await start(client, events: events)
        for _ in 0..<200 where await events.latencies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let initialLatencies = await events.latencies
        #expect(initialLatencies.count == 1)
        #expect(initialLatencies[0] >= 20)
        let order = await events.eventOrder
        let connectedIndex = try #require(order.firstIndex(of: "state:connected"))
        let latencyIndex = try #require(order.firstIndex { $0.hasPrefix("latency:") })
        #expect(connectedIndex < latencyIndex, "connected state arrives before the initial RTT sample")
        await client.stop(); await run.value

        // Unknown, duplicate, evicted (>8 pending), older superseded, and prior-generation pong IDs are ignored.
        let filterRoute = try VectorRoute(welcome: pingWelcome, responds: false), filterEvents = ClientEvents()
        await filterRoute.setPing(responds: false)
        let filterClient = HostClient(route: filterRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 0.025)
        let filterRun = try await start(filterClient, events: filterEvents)
        for _ in 0..<400 where await filterRoute.requests.filter({ $0.requestName == "ping" }).count < 10 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pingIDs = await filterRoute.requests.compactMap { if case .ping(let p) = $0 { p.id } else { nil } }
        #expect(pingIDs.count >= 10)
        try await filterRoute.stageAndRelease(.pong(.init(id: 999_999)))
        try await filterRoute.stageAndRelease(.pong(.init(id: pingIDs[0])))
        try await Task.sleep(for: .milliseconds(15))
        #expect(await filterEvents.latencies.isEmpty)

        let freshPingIDs = await filterRoute.requests.compactMap { if case .ping(let p) = $0 { p.id } else { nil } }
        let recentMid = freshPingIDs[freshPingIDs.count - 2]
        let recentOlder = freshPingIDs[freshPingIDs.count - 3]
        try await filterRoute.stageAndRelease(.pong(.init(id: recentMid)))
        for _ in 0..<200 where await filterEvents.latencies.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await filterEvents.latencies.count == 1)
        // Duplicate of recentMid and older superseded recentOlder must both be ignored.
        try await filterRoute.stageAndRelease(.pong(.init(id: recentMid)))
        try await filterRoute.stageAndRelease(.pong(.init(id: recentOlder)))
        try await Task.sleep(for: .milliseconds(15))
        #expect(await filterEvents.latencies.count == 1)

        // Resetting the channel clears pending ping instants from the prior generation.
        let lastBeforeStop = (await filterRoute.requests.compactMap { if case .ping(let p) = $0 { p.id } else { nil } }).last!
        await filterClient.stop(); await filterRun.value
        let secondEvents = ClientEvents()
        let secondRun = try await start(filterClient, events: secondEvents)
        for _ in 0..<200 where (await filterRoute.connections.last ?? []).filter({ $0.requestName == "ping" }).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await filterRoute.stageAndRelease(.pong(.init(id: lastBeforeStop)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(await secondEvents.latencies.isEmpty)
        let freshID = try #require((await filterRoute.connections.last ?? []).compactMap { if case .ping(let p) = $0 { p.id } else { nil } }.first)
        try await filterRoute.stageAndRelease(.pong(.init(id: freshID)))
        for _ in 0..<200 where await secondEvents.latencies.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await secondEvents.latencies.count == 1)
        await filterClient.stop(); await secondRun.value
    }

    @Test func webSocketPingFallbackMeasuresLatencyOnlyWhenTrueAndIgnoresRetiredGenerations() async throws {
        let okRoute = try VectorRoute(welcome: fullWelcome, responds: false), okEvents = ClientEvents()
        await okRoute.setPing(responds: false, webSocketResult: true, delay: .milliseconds(25))
        let okClient = HostClient(route: okRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 30)
        let okRun = try await start(okClient, events: okEvents)
        for _ in 0..<200 where await okEvents.latencies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let measured = await okEvents.latencies
        #expect(measured.count == 1 && measured[0] >= 20)
        #expect(await okRoute.pingCount == 1)
        await okClient.stop(); await okRun.value

        let failRoute = try VectorRoute(welcome: fullWelcome, responds: false), failEvents = ClientEvents()
        await failRoute.setPing(responds: false, webSocketResult: false)
        let failClient = HostClient(route: failRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 30)
        let failRun = try await start(failClient, events: failEvents)
        for _ in 0..<200 where await failRoute.pingCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(25))
        #expect(await failEvents.latencies.isEmpty)
        await failClient.stop(); await failRun.value

        let staleRoute = try VectorRoute(welcome: fullWelcome, responds: false), staleEvents = ClientEvents()
        await staleRoute.setPing(responds: false, webSocketResult: true, blockWebSocket: true)
        let staleClient = HostClient(route: staleRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 30)
        let staleRun = try await start(staleClient, events: staleEvents)
        for _ in 0..<200 where await staleRoute.pingCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let stopTask = Task { await staleClient.stop() }
        try await Task.sleep(for: .milliseconds(15))
        await staleRoute.finishBlockedWebSocketPing(true)
        await stopTask.value; await staleRun.value
        #expect(await staleEvents.latencies.isEmpty)
    }

    @Test func companionPingMeasuresDispatchToPongExcludingWriterAndCreditQueueWait() async throws {
        let pingWelcome = Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview","input","ping"]}"#.utf8)

        // 1) Preceding request blocked in route.send holds ping in HostClient.outgoing; queue wait must not inflate RTT.
        let blockedRoute = try VectorRoute(welcome: pingWelcome, responds: true), blockedEvents = ClientEvents()
        await blockedRoute.setPing(responds: true, delay: .milliseconds(20))
        let blockedClient = HostClient(route: blockedRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 0.06)
        let blockedRun = try await start(blockedClient, events: blockedEvents)
        for _ in 0..<200 where await blockedEvents.latencies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await blockedEvents.latencies.count == 1)
        await blockedRoute.blockOutgoing()
        let blockedOverview = await blockedClient.submit { .overview(.init(id: $0)) }
        for _ in 0..<200 where await blockedRoute.blockedOutgoingCount == 0 { try await Task.sleep(for: .milliseconds(2)) }
        for _ in 0..<200 where await blockedClient.queuedMessageCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        await blockedRoute.unblockOutgoing()
        _ = try await blockedOverview.value
        for _ in 0..<200 where await blockedEvents.latencies.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let afterWriterBlock = try #require(await blockedEvents.latencies.dropFirst().first)
        #expect(afterWriterBlock >= 15 && afterWriterBlock < 70)
        await blockedClient.stop(); await blockedRun.value

        // 2) Records send-credit stall holds ping behind a large input; credit wait must not inflate RTT.
        let creditRoute = try VectorRoute(welcome: pingWelcome, grantsCredit: true, responds: true), creditEvents = ClientEvents()
        await creditRoute.setPing(responds: true, delay: .milliseconds(20))
        let creditClient = HostClient(route: creditRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 0.06)
        let creditRun = try await start(creditClient, events: creditEvents)
        for _ in 0..<200 where await creditEvents.latencies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await creditEvents.latencies.count == 1)
        await creditRoute.setGrantsCredit(false)
        let large = Data(repeating: 120, count: 500_000)
        let largeInput = await creditClient.submit { .input(.init(id: $0, session: "s", data: .init(large))) }
        for _ in 0..<200 where await creditRoute.wireBytes <= 500_000 { try await Task.sleep(for: .milliseconds(2)) }
        for _ in 0..<200 where await creditClient.queuedMessageCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        await creditRoute.restoreCredit()
        _ = try await largeInput.value
        for _ in 0..<200 where await creditEvents.latencies.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let afterCreditBlock = try #require(await creditEvents.latencies.dropFirst().first)
        #expect(afterCreditBlock >= 15 && afterCreditBlock < 70)
        await creditClient.stop(); await creditRun.value

        // 3) Current ping itself is credit-blocked inside Records; inbound traffic triggers an outgoing credit-only frame
        //    while credit stays withheld, then send credit returns and the ping is sent and answered.
        let controlRoute = try VectorRoute(welcome: pingWelcome, grantsCredit: true, responds: false), controlEvents = ClientEvents()
        await controlRoute.setPing(responds: true, delay: .milliseconds(20))
        let controlClient = HostClient(route: controlRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 0.14)
        let controlRun = try await start(controlClient, events: controlEvents)
        for _ in 0..<200 where await controlEvents.latencies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await controlEvents.latencies.count == 1)

        await controlRoute.setGrantsCredit(false)
        var remaining = ChannelLimits.initialCredit - (await controlRoute.receivedBytes)
        var inputCount = 0
        @Sendable func exactInput(id: UInt64, encodedBytes: Int) -> Companion.ClientMessage {
            let base = (try! JSONEncoder().encode(Companion.ClientMessage.input(.init(id: id, session: "s", data: .init(Data()))))).count
            let needed = encodedBytes - base
            let session = String(repeating: "s", count: 1 + (needed % 4))
            let payload = Data(repeating: 120, count: (needed / 4) * 3)
            return .input(.init(id: id, session: session, data: .init(payload)))
        }
        while remaining > 0 {
            let chunk = min(remaining, 65_000)
            _ = await controlClient.submit { exactInput(id: $0, encodedBytes: chunk) }
            remaining -= chunk
            inputCount += 1
        }
        for _ in 0..<400 where await controlRoute.requests.filter({ $0.requestName == "input" }).count < inputCount {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await controlRoute.receivedBytes == ChannelLimits.initialCredit)

        let blockedProbe = ActorFlag()
        await controlClient.observeNextWrite(blocked: true) { await blockedProbe.set() }
        for _ in 0..<200 where !(await blockedProbe.value) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await controlRoute.creditGrants.isEmpty)

        // Inbound >64 KB triggers a wire credit-only frame from client while ping #2 stays credit-blocked in Records.
        try await controlRoute.stageAndRelease(.output(.init(session: "s", seq: 1, data: .init(Data(repeating: 65, count: 70_000)))))
        for _ in 0..<200 where await controlRoute.creditGrants.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await controlEvents.latencies.count == 1)
        #expect(await controlRoute.requests.filter { $0.requestName == "ping" }.count == 1)

        await controlRoute.restoreCredit()
        for _ in 0..<200 where await controlEvents.latencies.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let afterControlFrame = try #require(await controlEvents.latencies.dropFirst().first)
        #expect(afterControlFrame >= 15 && afterControlFrame < 70)
        await controlClient.stop(); await controlRun.value
    }

    @Test func transportKeepalivePreventsFalseLivenessTimeoutWhileSendCreditIsStarved() async throws {
        let pingWelcome = Data(#"{"type":"welcome","version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos","features":["overview","input","ping"]}"#.utf8)
        let route = try VectorRoute(welcome: pingWelcome, grantsCredit: true, responds: false), events = ClientEvents()
        await route.setPing(responds: false, webSocketResult: true)
        let client = HostClient(route: route, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 0.25, pingInterval: 0.06)
        let run = try await start(client, events: events)

        // Exhaust send credit with a large outbound input so companion pings cannot leave Records,
        // and confirm transport sendPing() still resets liveness past livenessTimeout.
        await route.setGrantsCredit(false)
        let huge = Data(repeating: 65, count: ChannelLimits.initialCredit)
        _ = await client.submit { .input(.init(id: $0, session: "s", data: .init(huge))) }
        try await Task.sleep(for: .milliseconds(420))
        #expect(!(await events.states.contains(.reconnecting)))
        #expect(await route.connections.count == 1)
        #expect(await route.pingCount >= 4)

        // Once transport ping stops answering as well, livenessDeadline expires promptly.
        await route.setPing(responds: false, webSocketResult: false)
        for _ in 0..<200 where !(await events.states.contains(.reconnecting)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await events.states.contains(.reconnecting))
        await client.stop(); await run.value
    }

    @Test func probeDetectsHungSocketImmediatelyAndWakesOrdinaryBackoff() async throws {
        // 1) Hung WebSocket ping retires immediately on probeTimeout rather than waiting for livenessTimeout.
        let hungRoute = try VectorRoute(welcome: fullWelcome, responds: false), hungEvents = ClientEvents()
        await hungRoute.setPing(responds: false, webSocketResult: true, blockWebSocket: true)
        let hungClient = HostClient(route: hungRoute, pairingEntropy: entropy(), requestTimeout: 5, livenessTimeout: 5, pingInterval: 30, probeTimeout: 0.06)
        let hungRun = try await start(hungClient, events: hungEvents)
        for _ in 0..<200 where await hungRoute.pingCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await hungRoute.finishBlockedWebSocketPing(true)

        await hungRoute.setPing(responds: false, webSocketResult: true, blockWebSocket: true)
        let clock = ContinuousClock(), startProbe = clock.now
        await hungClient.probe()
        #expect(startProbe.duration(to: .now) < .seconds(1))
        for _ in 0..<200 where !(await hungEvents.states.contains(.reconnecting)) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await hungEvents.states.contains(.reconnecting))
        await hungRoute.finishBlockedWebSocketPing(false)
        await hungClient.stop(); await hungRun.value

        // 2) Probe wakes ordinary reconnect backoff immediately (no Retry-After deadline).
        let paired = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(repeating: 2, count: 32), name: "Mac", pairedAt: Date())
        let backoffRoute = ProbeBackoffRoute(firstFailure: RouteFailure(state: .reconnecting)), backoffEvents = ClientEvents()
        let backoffClient = HostClient(
            route: backoffRoute,
            pairingEntropy: entropy(),
            requestTimeout: 5,
            livenessTimeout: 5,
            pingInterval: 10,
            probeTimeout: 0.2,
            reconnectDelay: { _, retryAfter in retryAfter ?? 20 }
        )
        let run = Task { await backoffClient.run(secret: nil, pairing: paired, name: "Mac", fingerprint: paired.fingerprint) { await backoffEvents.receive($0) } }
        for _ in 0..<200 where await backoffRoute.openAttempts < 1 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await backoffEvents.states.contains(.reconnecting))
        #expect(await backoffRoute.openAttempts == 1)

        let wakeStart = clock.now
        await backoffClient.probe()
        await run.value
        #expect(wakeStart.duration(to: .now) < .seconds(1))
        #expect(await backoffRoute.openAttempts == 2)
        #expect(await backoffEvents.states.last == .signedOut)
    }

    @Test func repeatedProbesDoNotShortenServerRetryAfterBackoff() async throws {
        let paired = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(repeating: 2, count: 32), name: "Mac", pairedAt: Date())
        let route = ProbeBackoffRoute(firstFailure: RouteFailure.http(429, retryAfter: "1")), events = ClientEvents()
        let client = HostClient(
            route: route,
            pairingEntropy: entropy(),
            requestTimeout: 5,
            livenessTimeout: 5,
            pingInterval: 10,
            probeTimeout: 0.2,
            reconnectDelay: { _, retryAfter in retryAfter ?? 0.05 }
        )
        let startedAt = ContinuousClock.now
        let run = Task { await client.run(secret: nil, pairing: paired, name: "Mac", fingerprint: paired.fingerprint) { await events.receive($0) } }
        for _ in 0..<200 where !(await events.states.contains(.reconnecting)) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await route.openAttempts == 1)

        for _ in 0..<3 {
            await client.probe()
            try await Task.sleep(for: .milliseconds(80))
        }
        // Repeated probes must not bypass or shorten the 1s server Retry-After window.
        #expect(await route.openAttempts == 1)

        await run.value
        let elapsed = startedAt.duration(to: .now)
        #expect(await route.openAttempts == 2)
        #expect(await events.states.last == .signedOut)
        #expect(elapsed >= .milliseconds(900))
    }

    @Test func relayRetryAfterPersistsAcrossLanFallbackAndHigherRouteProbes() async throws {
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let paired = PairedComputer(
            privateKey: clientPriv.rawRepresentation,
            publicKey: hostPriv.publicKey.rawRepresentation,
            name: "Mac",
            pairedAt: Date()
        )
        let lanTarget = DialTarget.lan(DirectEndpoint(address: "192.168.1.42", port: 41920))
        let relayTarget = DialTarget.relay(url: URL(string: "wss://relay.example.test/client")!, hostID: "7", credential: "tok")

        // 1) Relay-first [relay, lan]: Relay HTTP 429 Retry-After: 1 + LAN miss preserves Retry-After
        // across repeated probe() calls without opening Relay early.
        let relayRoute1 = ProbeBackoffRoute(firstFailure: RouteFailure.http(429, retryAfter: "1"))
        let lanFail1 = ProbeBackoffRoute(firstFailure: RouteFailure(state: .reconnecting), subsequentFailure: RouteFailure(state: .reconnecting))
        let events1 = ClientEvents()
        let client1 = HostClient(
            planProvider: { RoutePlan(targets: [relayTarget, lanTarget]) },
            routeFactory: { target in
                switch target {
                case .relay: relayRoute1
                default: lanFail1
                }
            },
            pairingEntropy: entropy(),
            requestTimeout: 5,
            livenessTimeout: 5,
            pingInterval: 10,
            probeTimeout: 0.2,
            directBudget: 0.2,
            reconnectDelay: { _, retryAfter in retryAfter ?? 0.05 }
        )
        let started1 = ContinuousClock.now
        let run1 = Task { await client1.run(secret: nil, pairing: paired, name: "Mac", fingerprint: paired.fingerprint) { await events1.receive($0) } }
        for _ in 0..<200 where await lanFail1.openAttempts < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await relayRoute1.openAttempts == 1)

        for _ in 0..<3 {
            await client1.probe()
            try await Task.sleep(for: .milliseconds(80))
        }
        // Repeated probes may retry LAN, but must NOT open Relay again before Retry-After elapses.
        #expect(await relayRoute1.openAttempts == 1)

        // Wait until Relay's 2nd attempt fires after Retry-After (~1s).
        for _ in 0..<300 where await relayRoute1.openAttempts < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let elapsed1 = started1.duration(to: .now)
        #expect(await relayRoute1.openAttempts == 2)
        #expect(elapsed1 >= .milliseconds(900))
        await client1.stop()
        await run1.value

        // 2) Relay-first [relay, lan]: Relay HTTP 429 Retry-After: 1 + LAN succeeding connects on LAN immediately,
        // and higher-route / foreground probes still wait for Retry-After before probing Relay.
        let relayRoute2 = ProbeBackoffRoute(firstFailure: RouteFailure.http(429, retryAfter: "1"))
        let lanConnect = HostClientRetryLanRoute(hostPrivateKey: hostPriv.rawRepresentation)
        let events2 = ClientEvents()
        let client2 = HostClient(
            planProvider: { RoutePlan(targets: [relayTarget, lanTarget]) },
            routeFactory: { target in
                switch target {
                case .relay: relayRoute2
                default: lanConnect
                }
            },
            pairingEntropy: entropy(),
            requestTimeout: 5,
            livenessTimeout: 5,
            pingInterval: 10,
            probeTimeout: 0.2,
            directBudget: 0.2,
            higherProbeIntervals: [0.05, 0.05, 0.05]
        )
        let started2 = ContinuousClock.now
        let run2 = Task { await client2.run(secret: nil, pairing: paired, name: "Mac", fingerprint: paired.fingerprint) { await events2.receive($0) } }
        for _ in 0..<200 where !(await events2.states.contains(.connected)) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(started2.duration(to: .now) < .milliseconds(500))
        #expect(await relayRoute2.openAttempts == 1)

        for _ in 0..<3 {
            await client2.probe()
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(await relayRoute2.openAttempts == 1, "higher-route and foreground probes must not bypass Relay Retry-After")

        for _ in 0..<300 where await relayRoute2.openAttempts < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let elapsed2 = started2.duration(to: .now)
        #expect(await relayRoute2.openAttempts == 2)
        #expect(elapsed2 >= .milliseconds(900))
        await client2.stop()
        await run2.value
    }
}

private actor HostClientRetryLanRoute: ChannelRoute {
    private let hostPrivateKey: Data
    private var records: Records?
    private var frames: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = true
    private var phase = 0

    init(hostPrivateKey: Data) { self.hostPrivateKey = hostPrivateKey }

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
            emit(ChannelFrame.make(.accept, e + tag))
            return
        }
        guard var recs = records else { throw ChannelReject.badHandshake }
        if let received = try recs.receive(frame) {
            let msg = try JSONDecoder().decode(Companion.ClientMessage.self, from: received.data)
            recs.handled(received.receipt)
            if case .hello = msg {
                let welcome = Companion.Welcome(version: 1, name: "Mac", runnerVersion: "0.20.0", platform: "macos", features: ["overview"])
                try recs.queue(JSONEncoder().encode(Companion.HostMessage.welcome(welcome)))
            }
        }
        while let out = try recs.nextFrame() { emit(out) }
        records = recs
    }

    func receive() async throws -> Data {
        guard !closed else { throw RouteFailure(state: .disconnected) }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func sendPing() async -> Bool { !closed }

    func close() async {
        closed = true
        waiter?.resume(throwing: RouteFailure(state: .disconnected))
        waiter = nil
    }

    private func emit(_ frame: Data) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) }
        else { frames.append(frame) }
    }
}

private actor ProbeBackoffRoute: ChannelRoute {
    private let firstFailure: RouteFailure
    private let subsequentFailure: RouteFailure
    private(set) var openAttempts = 0
    init(firstFailure: RouteFailure, subsequentFailure: RouteFailure = RouteFailure.close(4401)) {
        self.firstFailure = firstFailure
        self.subsequentFailure = subsequentFailure
    }
    func open() async throws {
        openAttempts += 1
        if openAttempts == 1 { throw firstFailure }
        throw subsequentFailure
    }
    func send(_ frame: Data) async throws {}
    func receive() async throws -> Data { throw RouteFailure(state: .disconnected) }
    func sendPing() async -> Bool { false }
    func close() async {}
}

private actor ActorFlag {
    var value = false
    func set() { value = true }
}
