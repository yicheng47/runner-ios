import Foundation
import Testing
@testable import Runner

actor HeldConnection: CompanionConnection {
    var messages: [Companion.ClientMessage] = []
    var held: [CheckedContinuation<JSONValue, Error>] = []
    var lifetime: CheckedContinuation<Void, Never>?
    var stopped = true
    var starts = 0
    let holding: Set<String>
    init(holding: Set<String> = []) { self.holding = holding }
    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        stopped = false; starts += 1
        await deliver(.state(.connected))
        guard !stopped else { return }
        await withCheckedContinuation { lifetime = $0 }
    }
    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        let message = make(UInt64(messages.count + 1)); messages.append(message)
        if holding.contains(message.requestName) { return try await withCheckedThrowingContinuation { held.append($0) } }
        if case .overview = message, case .result(let result) = try CompanionFixtures.host("result_overview") { return result.result }
        return .object([:])
    }
    func release(result: JSONValue = .object([:]), failure: ServiceFailure? = nil) {
        for pending in held {
            if let failure { pending.resume(throwing: failure) }
            else { pending.resume(returning: result) }
        }
        held = []
    }
    func stop(detaching: [String]) {
        stopped = true
        for pending in held { pending.resume(throwing: RouteFailure(state: .disconnected)) }; held = []
        lifetime?.resume(); lifetime = nil
    }
}
@MainActor struct LifecycleTests {
    private func host(_ connection: HeldConnection) -> HostStore {
        HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
    }
    private func connected(_ store: HostStore) async throws {
        for _ in 0..<200 where store.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.state == .connected)
    }
    @Test func firstOverviewLoadingLastsThroughConnectedRequestAndEndsOnSuccessOrFailure() async throws {
        for fails in [false, true] {
            let connection = HeldConnection(holding: ["overview"]), store = host(connection)
            #expect(!store.isLoadingOverview)
            store.start()
            #expect(store.isLoadingOverview)
            try await connected(store)
            for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
            #expect(store.state == .connected && store.overview == nil && store.isLoadingOverview)
            let empty = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Companion.Overview(projects: [], tabs: [], missions: [], sessions: [:], sidebar: nil)))
            await connection.release(result: empty, failure: fails ? ServiceFailure(code: "failed", message: "Overview failed") : nil)
            for _ in 0..<200 where store.isLoadingOverview { await Task.yield() }
            #expect(!store.isLoadingOverview && store.state == .connected)
            #expect((store.overview == nil) == fails)
            #expect((store.error != nil) == fails)
            if fails {
                let retry = Task { await store.refreshOverview() }
                for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
                await connection.release(result: empty)
                await retry.value
                #expect(store.overview != nil && store.error == nil)
            }
            await store.stop()
            #expect(!store.isLoadingOverview)
        }
    }
    @Test func retiredFeedFailureDoesNotPoisonMissionAfterForeground() async throws {
        let connection = HeldConnection(holding: ["feed"]), store = host(connection)
        store.start(); try await connected(store)
        let loading = Task { await store.loadFeed("562") }
        for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
        await store.stop(); await loading.value
        #expect(store.error == nil && store.missionErrors["562"] == nil)
        store.start(); try await connected(store)
        for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
        let page = try CompanionFixtures.json(Companion.FeedPage(entries: [], before: nil))
        await connection.release(result: page)
        for _ in 0..<200 where store.feeds["562"] == nil { await Task.yield() }
        #expect(store.feeds["562"] != nil && store.error == nil && store.missionErrors["562"] == nil)
        await store.stop()
    }
    @Test func feedPostAndAnswerErrorsStayWithTheirMissionAndClearOnSuccess() async throws {
        let connection = HeldConnection(holding: ["feed", "post", "answer"]), store = host(connection)
        store.start(); try await connected(store)
        let failed = Task { await store.loadFeed("562") }
        for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
        await connection.release(failure: .init(code: "failed", message: "Feed refused")); await failed.value
        #expect(store.missionErrors["562"] == "Feed refused" && store.error == nil)
        let other = Task { await store.loadFeed("701") }
        for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
        await connection.release(result: try CompanionFixtures.json(Companion.FeedPage(entries: [], before: nil))); await other.value
        #expect(store.missionErrors["701"] == nil && store.missionErrors["562"] == "Feed refused" && store.error == nil)
        let posted = Task { await store.post(mission: "562", text: "Continue", to: []) }
        for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
        await connection.release(failure: .init(code: "failed", message: "Post refused"))
        #expect(!(await posted.value))
        #expect(store.missionErrors["562"] == "Post refused" && store.missionErrors["701"] == nil && store.error == nil)
        let answered = Task { await store.answer(mission: "562", question: "q", text: "Ship") }
        for _ in 0..<200 where await connection.held.isEmpty { await Task.yield() }
        await connection.release()
        #expect(await answered.value)
        #expect(store.missionErrors["562"] == nil && store.error == nil)
        await store.stop()
    }
    @Test func visibleTerminalReattachesAtPhoneSizeWithoutAViewTaskAfterBackground() async throws {
        let connection = HeldConnection(), store = host(connection)
        store.start(); try await connected(store)
        let terminal = store.terminal("s")
        terminal.attach(columns: 52, rows: 36); await terminal.drainCommands()
        guard case .snapshot(let snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        await store.stop()
        #expect(terminal.wantsAttachment && !terminal.isAttached && !terminal.canInput)
        store.start(); try await connected(store); await terminal.drainCommands()
        let requests = await connection.messages.compactMap { if case .attach(let request) = $0 { request } else { nil as Companion.AttachRequest? } }
        #expect(requests.count == 2)
        #expect(requests.last?.control.effective == .ifFree)
        #expect(requests.last?.cols == 52 && requests.last?.rows == 36)
        terminal.detach(); await terminal.drainCommands(); await store.stop()
        store.start(); try await connected(store)
        #expect(!terminal.wantsAttachment && !terminal.isAttached)
        await store.stop()
    }
    @Test func stalledActionDoesNotHoldShutdownOrTheNextForeground() async throws {
        let connection = HeldConnection(holding: ["post"]), store = host(connection)
        store.start(); try await connected(store)
        let post = Task { await store.post(mission: "m", text: "held", to: []) }
        for _ in 0..<200 where await connection.held.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let clock = ContinuousClock(), start = clock.now
        await store.stop()
        #expect(start.duration(to: clock.now) < .seconds(1))
        #expect(!(await post.value))
        #expect(store.error == nil && store.missionErrors["m"] == nil)
        store.start(); try await connected(store); await store.stop()
    }
    @Test func linkRejectionsCanBeDismissedAndRetried() async throws {
        for (secret, expected) in [(MockConnection.expiredSecret, PairingFailure.expired), (MockConnection.wrongSecret, .replaced)] {
            let account = try await MockAccount.sample(), hosts = account.hosts
            defer { account.finish() }
            let id = MockData.studio
            await hosts.pair(link: account.pairingLink(for: id, secret: secret))
            for _ in 0..<200 where hosts.pairingAttempt != .failed(expected) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(hosts.pairingAttempt == .failed(expected))
            hosts.clearPairingAttempt()
            #expect(hosts.pairingAttempt == .idle)
            await hosts.pair(link: account.pairingLink(for: id, secret: MockConnection.pairingSecret))
            for _ in 0..<200 where !hosts.isPaired(id) || hosts.computer(id)?.isRunning == true { try await Task.sleep(for: .milliseconds(5)) }
            let store = try #require(hosts.computer(id))
            #expect(hosts.isPaired(id) && !store.isRunning && store.state == .disconnected && store.overview == nil)
        }
    }
    @Test func mockShutdownReleasesSnapshotAndRetiresOldPushes() async throws {
        let events = MockEvents()
        let connection = MockConnection(transcripts: ["s": Data("hello".utf8)])
        let first = Task { await connection.run(secret: nil, pairing: nil, name: "iPhone", fingerprint: "mock", deliver: { await events.receive($0) }) }
        for _ in 0..<200 where await events.connections == 0 { await Task.yield() }
        let attach = Task { try? await connection.request { .attach(.init(id: $0, session: "s", cols: 52, rows: 36, control: WireValue(.take), history: nil)) } }
        for _ in 0..<200 where await events.snapshots == 0 { await Task.yield() }
        #expect(await events.snapshots == 1)
        await connection.stop(); await first.value
        #expect(await attach.value == nil)
        await events.allowSnapshots()
        let second = Task { await connection.run(secret: nil, pairing: nil, name: "iPhone", fingerprint: "mock", deliver: { await events.receive($0) }) }
        for _ in 0..<200 where await events.connections < 2 { await Task.yield() }
        _ = try await connection.request { .attach(.init(id: $0, session: "s", cols: 52, rows: 36, control: WireValue(.take), history: nil)) }
        #expect(await events.resizes == 1)
        await connection.stop(); await second.value
    }
    @Test func delayedPostAndAnswerRejectDuplicateSubmissions() async throws {
        let connection = HeldConnection(holding: ["post", "answer"]), store = host(connection)
        let post = Task { await store.post(mission: "m", text: "draft A", to: []) }
        for _ in 0..<200 where !store.posting.contains("m") { await Task.yield() }
        #expect(!(await store.post(mission: "m", text: "draft A", to: [])))
        let answer = Task { await store.answer(mission: "m", question: "q", text: "yes") }
        for _ in 0..<200 where !store.answering.contains("q") { await Task.yield() }
        #expect(!(await store.answer(mission: "m", question: "q", text: "yes")))
        for _ in 0..<200 where await connection.held.count != 2 { await Task.yield() }
        await connection.release()
        let posted = await post.value, answered = await answer.value
        #expect(posted && answered)
        #expect(await connection.messages.filter { $0.requestName == "post" }.count == 1)
        #expect(await connection.messages.filter { $0.requestName == "answer" }.count == 1)
    }
}

private actor MockEvents {
    var connections = 0
    var snapshots = 0
    var resizes = 0
    var holding = true
    func allowSnapshots() { holding = false }
    func receive(_ event: HostEvent) async {
        switch event {
        case .state(.connected): connections += 1
        case .message(let message, let receipt):
            if case .snapshot = message { snapshots += 1; if holding { return } }
            if case .resized = message { resizes += 1 }
            await receipt.applied()
        default: break
        }
    }
}
