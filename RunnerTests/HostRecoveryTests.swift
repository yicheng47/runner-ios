import Foundation
import Testing
@testable import Runner

private actor RecoveryTestConnection: CompanionConnection {
    struct RecordedRequest: Sendable, Equatable {
        let tag: String
        let name: String
    }

    struct HeldRequest {
        let id: Int
        let tag: String
        let message: Companion.ClientMessage
        let continuation: CheckedContinuation<JSONValue, Error>
    }

    private(set) var requests: [RecordedRequest] = []

    private var overview: Companion.Overview
    private var feeds: [String: Companion.FeedPage]
    private var catalog: Companion.Catalog
    private var canonicalFolders: [String: String] = [:]
    private let features: [String]
    private let autoConnect: Bool
    private var preserveHeldAcrossStop = false
    private var holdNextCount: [String: Int] = [:]
    private var overviewFailures: [ServiceFailure] = []
    private var heldRequests: [HeldRequest] = []
    private var nextHoldID = 1
    private var nextMessageID: UInt64 = 1

    private var deliver: (@Sendable (HostEvent) async -> Void)?
    private var lifetime: CheckedContinuation<Void, Never>?
    private var stopped = false
    private var runGeneration = 0

    init(
        overview: Companion.Overview = MockData.overview(for: MockData.mac),
        feeds: [String: Companion.FeedPage] = MockData.feeds(for: MockData.mac),
        features: [String] = MockConnection.features + ["terminalResume"],
        autoConnect: Bool = true
    ) {
        self.overview = overview
        self.feeds = feeds
        self.features = features
        self.autoConnect = autoConnect
        self.catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "default",
            crews: [],
            projects: overview.projects.map { .init(id: $0.id, name: $0.name, path: "/Users/demo/repos/\($0.name)") },
            recentFolders: []
        )
    }

    func setOverview(_ value: Companion.Overview) {
        overview = value
        catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "default",
            crews: [],
            projects: value.projects.map { .init(id: $0.id, name: $0.name, path: "/Users/demo/repos/\($0.name)") },
            recentFolders: []
        )
    }

    func setCatalog(_ value: Companion.Catalog) { catalog = value }
    func setCanonicalFolders(_ value: [String: String]) { canonicalFolders = value }
    func setFeed(_ page: Companion.FeedPage, for mission: String) { feeds[mission] = page }
    func setPreserveHeldAcrossStop(_ value: Bool) { preserveHeldAcrossStop = value }
    func failNextOverviews(_ count: Int, with failure: ServiceFailure) {
        overviewFailures.append(contentsOf: Array(repeating: failure, count: max(0, count)))
    }
    func clearOverviewFailures() { overviewFailures.removeAll() }

    func holdNext(_ name: String, count: Int = 1) {
        holdNextCount[name, default: 0] += count
    }

    func clearRecordedRequests() {
        requests = []
    }

    func heldIDs(named name: String) -> [Int] {
        heldRequests.filter { $0.message.requestName == name }.map(\.id)
    }
    func heldIDs(matching predicate: @Sendable (String) -> Bool) -> [Int] {
        heldRequests.filter { predicate($0.tag) }.map(\.id)
    }

    func resolveHeld(id: Int, result: JSONValue? = nil) throws {
        guard let index = heldRequests.firstIndex(where: { $0.id == id }) else { return }
        let item = heldRequests.remove(at: index)
        if let result {
            item.continuation.resume(returning: result)
        } else {
            item.continuation.resume(returning: try defaultReply(for: item.message))
        }
    }

    func failHeld(id: Int, error: Error) {
        guard let index = heldRequests.firstIndex(where: { $0.id == id }) else { return }
        let item = heldRequests.remove(at: index)
        item.continuation.resume(throwing: error)
    }

    func send(_ event: HostEvent) async {
        await deliver?(event)
    }

    func sendMessage(_ message: Companion.HostMessage) async {
        let applied = AppliedMessage()
        await deliver?(.message(message, applied))
        await applied.wait()
    }

    var hasDeliver: Bool { deliver != nil }

    func run(
        secret: PairingSecret?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String,
        deliver: @escaping @Sendable (HostEvent) async -> Void
    ) async {
        runGeneration += 1
        let token = runGeneration
        stopped = false
        self.deliver = deliver
        if autoConnect {
            let welcome = Companion.Welcome(
                version: 1,
                name: "Test Mac",
                runnerVersion: "0.24.0",
                platform: "macos",
                features: features
            )
            if secret != nil {
                let key = MockData.publicKey(for: HostID(rawValue: fingerprint)) ?? Data(repeating: 7, count: 32)
                await deliver(.paired(PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: key, name: "Test Mac", pairedAt: Date()), welcome))
                guard !stopped, token == runGeneration else { return }
            }
            await deliver(.route(.relay, nil))
            guard !stopped, token == runGeneration else { return }
            await deliver(.state(.connected))
            guard !stopped, token == runGeneration else { return }
            let applied = AppliedMessage()
            await deliver(.message(.welcome(welcome), applied))
            await applied.wait()
        }
        guard !stopped, token == runGeneration else { return }
        await withCheckedContinuation { lifetime = $0 }
    }

    func stop(detaching: [String]) async {
        runGeneration += 1
        stopped = true
        deliver = nil
        if !preserveHeldAcrossStop {
            let pending = heldRequests
            heldRequests = []
            for item in pending {
                item.continuation.resume(throwing: RouteFailure(state: .disconnected))
            }
        }
        lifetime?.resume()
        lifetime = nil
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        let message = make(nextMessageID)
        nextMessageID += 1
        let tag = Self.tag(for: message)
        requests.append(RecordedRequest(tag: tag, name: message.requestName))

        if let remaining = holdNextCount[message.requestName], remaining > 0 {
            holdNextCount[message.requestName] = remaining - 1
            let id = nextHoldID
            nextHoldID += 1
            return try await withCheckedThrowingContinuation { continuation in
                heldRequests.append(HeldRequest(id: id, tag: tag, message: message, continuation: continuation))
            }
        }
        return try defaultReply(for: message)
    }

    private func defaultReply(for message: Companion.ClientMessage) throws -> JSONValue {
        switch message {
        case .overview:
            if !overviewFailures.isEmpty {
                throw overviewFailures.removeFirst()
            }
            return try CompanionFixtures.json(overview)
        case .catalog:
            return try CompanionFixtures.json(catalog)
        case .folders(let req):
            let requested = req.path ?? "/Users/demo"
            let resolved = canonicalFolders[requested] ?? requested
            return try CompanionFixtures.json(Companion.FolderPage(path: resolved, parent: nil, folders: []))
        case .follow, .unfollow:
            return .object([:])
        case .feed(let req):
            let all = feeds[req.mission]?.entries ?? []
            let end = req.before.flatMap { cursor in all.firstIndex { $0.id == cursor } } ?? all.count
            let start = max(0, end - Int(req.limit))
            let before = start > 0 ? all[start].id : feeds[req.mission]?.before
            return try CompanionFixtures.json(Companion.FeedPage(entries: Array(all[start..<end]), before: before))
        case .attach(let req):
            return req.resume != nil ? .object(["resumed": .bool(true)]) : .object([:])
        case .markViewed:
            return .null
        default:
            return .object([:])
        }
    }

    private static func tag(for message: Companion.ClientMessage) -> String {
        switch message {
        case .attach(let req):
            let resume = req.resume.map(String.init) ?? "nil"
            return "attach(\(req.session),resume:\(resume),control:\(req.control.rawValue))"
        case .overview:
            return "overview"
        case .follow(let req):
            return "follow(\(req.mission))"
        case .unfollow(let req):
            return "unfollow(\(req.mission))"
        case .feed(let req):
            return "feed(\(req.mission),before:\(req.before ?? "nil"))"
        case .folders(let req):
            return "folders(\(req.path ?? "home"))"
        case .catalog:
            return "catalog"
        case .markViewed(let req):
            return "markViewed(\(req.session))"
        default:
            return message.requestName
        }
    }
}

@MainActor
struct HostRecoveryTests {
    private let mac = MockData.mac

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition(), "Timed out waiting for condition")
    }

    private func makeHost(
        id: String = MockData.mac.rawValue,
        name: String = "MacBook Pro",
        connection: RecoveryTestConnection,
        overviewRetryDelay: @escaping @MainActor (Int) -> Duration = { _ in .milliseconds(15) }
    ) -> HostStore {
        HostStore(
            computer: .init(id: id, name: name, info: .init(platform: "macos"), fingerprint: id, online: true),
            pairing: PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: name, pairedAt: Date()),
            connection: connection,
            overviewRetryDelay: overviewRetryDelay
        )
    }

    private func primeAttachedTerminal(
        _ host: HostStore,
        session: String = "shell",
        seq: UInt64 = 42,
        controller: Companion.Controller = .you
    ) async throws -> TerminalSession {
        let terminal = host.terminal(session)
        terminal.attach(columns: 60, rows: 24)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            throw ServiceFailure(code: "failed", message: "Missing snapshot fixture")
        }
        snapshot.session = session
        snapshot.seq = seq
        snapshot.cols = 60
        snapshot.rows = 24
        snapshot.data = .init(Data("prior output\r\n".utf8))
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: session, seq: seq, cols: 60, rows: 24, controller: controller)), applied: AppliedMessage())
        return terminal
    }

    private func feedPage(mission: String, entries: [(id: String, text: String, kind: String)], before: String? = nil) throws -> Companion.FeedPage {
        let decoded: [Companion.FeedEntry] = try entries.enumerated().map { index, item in
            let json: JSONValue
            if item.kind == "ask" {
                json = .object([
                    "id": .string(item.id),
                    "ts": .string("2026-12-17T10:\(String(format: "%02d", index)):00Z"),
                    "from": .string("lead"),
                    "to": .array([]),
                    "kind": .string("ask"),
                    "question": .string(item.text),
                    "prompt": .string("Proceed?"),
                    "choices": .array([.string("Yes")])
                ])
            } else {
                json = .object([
                    "id": .string(item.id),
                    "ts": .string("2026-12-17T10:\(String(format: "%02d", index)):00Z"),
                    "from": .string("coder"),
                    "to": .array([]),
                    "kind": .string("message"),
                    "text": .string(item.text)
                ])
            }
            return try json.decode(Companion.FeedEntry.self)
        }
        return Companion.FeedPage(entries: decoded, before: before)
    }

    private func recoveryOrder(from requests: [RecoveryTestConnection.RecordedRequest]) -> [String] {
        requests.map(\.tag).filter { !$0.hasPrefix("catalog") && !$0.hasPrefix("markViewed") }
    }

    // MARK: - 1. Request order across all four recovery modes

    @Test func coldConnectionPreservesNonBlockingColdAttachAndOrdersOverviewBeforeFeeds() async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(features: features, autoConnect: false)
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        // Open a terminal (cold: no seq yet) and follow a mission before connecting.
        let terminal = host.terminal("shell")
        terminal.attach(columns: 60, rows: 24)
        await host.loadFeed("562")
        #expect(await conn.requests.isEmpty, "loadFeed while disconnected records subscription without sending requests")

        await conn.holdNext("attach", count: 1)
        await conn.holdNext("overview", count: 1)

        host.start()
        try await waitUntil { await conn.hasDeliver }
        await conn.send(.route(.relay))
        await conn.send(.state(.connected))
        #expect(host.isLoadingOverview)

        // Cold attach has no resume task, so overview dispatches even while cold attach is held.
        try await waitUntil {
            let names = await conn.requests.map(\.name)
            return names.contains("attach") && names.contains("overview")
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await conn.heldIDs(named: "attach").count == 1)
        #expect(await conn.heldIDs(named: "overview").count == 1)
        #expect(await conn.requests.filter { $0.name == "follow" || $0.name == "feed" }.isEmpty, "feeds wait for overview")

        // Connection events keep flowing while recovery is suspended on overview.
        await conn.send(.latency(19))
        await conn.sendMessage(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.24.0", platform: "macos", features: features)))
        #expect(host.latencyMs == 19)
        #expect(host.features == Set(features))

        // Release overview while cold attach is STILL held: follow -> feed proceed immediately after overview.
        let overviewID = try #require(await conn.heldIDs(named: "overview").first)
        try await conn.resolveHeld(id: overviewID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(562,before:nil)" } && host.feeds["562"] != nil }
        #expect(await conn.heldIDs(named: "attach").count == 1, "cold attach never blocked overview or feeds")

        let attachID = try #require(await conn.heldIDs(named: "attach").first)
        try await conn.resolveHeld(id: attachID)
        await terminal.drainCommands()

        let order = recoveryOrder(from: await conn.requests)
        let overviewIdx = try #require(order.firstIndex(of: "overview"))
        let followIdx = try #require(order.firstIndex(of: "follow(562)"))
        let feedIdx = try #require(order.firstIndex(of: "feed(562,before:nil)"))
        #expect(order.contains("attach(shell,resume:nil,control:take)"))
        #expect(overviewIdx < followIdx && followIdx < feedIdx)
    }

    @Test func resumedConnectionHoldsResumeBeforeOverviewAndFeedsWhileHandlingEvents() async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(
            feeds: [
                "562": try feedPage(mission: "562", entries: [("m562-1", "Alpha", "message")]),
                "701": try feedPage(mission: "701", entries: [("m701-1", "Beta", "message")])
            ],
            features: features
        )
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil && host.features == Set(features) }
        let terminal = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
        let revisionBefore = terminal.revision
        let replayBefore = terminal.replay
        await host.loadFeed("562")
        await host.loadFeed("701")

        // Stop without releasing state (background suspend), then start again (resumed connection).
        await host.stop(releaseState: false)
        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        await conn.holdNext("overview", count: 1)

        host.start()
        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        try await Task.sleep(for: .milliseconds(35))
        #expect(await conn.requests.map(\.tag) == ["attach(shell,resume:42,control:ifFree)"], "overview must wait for held terminal resume")

        // Events keep being handled while recovery waits on terminal resume.
        await conn.send(.latency(11))
        await conn.sendMessage(.status(.init(session: "shortcuts", status: WireValue(.working), reason: nil, unread: false, errorAcknowledged: nil)))
        #expect(host.latencyMs == 11)
        #expect(host.overview?.sessions["shortcuts"]?.status.effective == .working)

        let attachID = try #require(await conn.heldIDs(named: "attach").first)
        try await conn.resolveHeld(id: attachID)
        try await waitUntil { await conn.heldIDs(named: "overview").count == 1 }
        try await Task.sleep(for: .milliseconds(25))
        #expect(terminal.revision == revisionBefore)
        #expect(terminal.replay == replayBefore)
        #expect(!terminal.canInput && !terminal.canTakeControl && terminal.controller == .none, "background-suspend resume waits for replayed Resized instead of flashing .you")
        await conn.sendMessage(.resized(.init(session: "shell", seq: 43, cols: 60, rows: 24, controller: .you)))
        #expect(terminal.canInput)
        #expect(await conn.requests.filter { $0.name == "follow" || $0.name == "feed" }.isEmpty, "feeds must wait for overview")

        let overviewID = try #require(await conn.heldIDs(named: "overview").first)
        try await conn.resolveHeld(id: overviewID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(701,before:nil)" } }

        let order = recoveryOrder(from: await conn.requests)
        #expect(order == [
            "attach(shell,resume:42,control:ifFree)",
            "overview",
            "follow(562)",
            "feed(562,before:nil)",
            "follow(701)",
            "feed(701,before:nil)"
        ])
    }

    @Test func routeUpgradeHoldsAttachBeforeOverviewAndFeedsAndPreservesEventSpecifics() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["retry"]?.unread = true
        let initialFeatures = ["overview", "attach", "follow", "feed", "terminalResume"]
        let upgradedFeatures = initialFeatures + ["markViewed"]
        let conn = RecoveryTestConnection(overview: overview, features: initialFeatures)
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        var welcomeCount = 0
        var connectedEndpoints: [DirectEndpoint?] = []
        host.onWelcome = { welcomeCount += 1 }
        host.onRouteConnected = { _, endpoint in connectedEndpoints.append(endpoint) }

        host.start()
        try await waitUntil { host.overview != nil && host.features == Set(initialFeatures) }
        let terminal = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
        let revisionBefore = terminal.revision
        let replayBefore = terminal.replay
        await host.loadFeed("562")

        // View an unread session while markViewed is not yet advertised; route upgrade will add markViewed.
        let viewToken = UUID()
        host.beginViewing("retry", token: viewToken)
        defer { host.endViewing(token: viewToken) }
        try await Task.sleep(for: .milliseconds(20))
        #expect(await conn.requests.filter { $0.name == "markViewed" }.isEmpty)

        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        await conn.holdNext("overview", count: 1)

        let lan = DirectEndpoint(address: "192.168.1.42", port: 41920)
        await conn.send(.routeSwitching)
        #expect(!terminal.canInput && terminal.inputPaused)

        let upgradedWelcome = Companion.Welcome(version: 1, name: "Test Mac", runnerVersion: "0.24.0", platform: "macos", features: upgradedFeatures)
        await conn.send(.routeSwitched(.lan, lan, upgradedWelcome))
        #expect(host.activeRoute == .lan)
        #expect(host.features == Set(upgradedFeatures))
        #expect(welcomeCount >= 2)
        #expect(connectedEndpoints.last == lan)

        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        try await Task.sleep(for: .milliseconds(35))
        #expect(await conn.requests.filter { $0.name == "overview" }.isEmpty, "overview must wait for route-switch attach")

        // Events continue to be handled while route-switch recovery waits.
        await conn.send(.latency(3))
        #expect(host.latencyMs == 3)

        let attachID = try #require(await conn.heldIDs(named: "attach").first)
        try await conn.resolveHeld(id: attachID)
        try await waitUntil { await conn.heldIDs(named: "overview").count == 1 }
        #expect(terminal.revision == revisionBefore && terminal.replay == replayBefore && terminal.canInput)
        #expect(await conn.requests.filter { $0.name == "follow" || $0.name == "feed" }.isEmpty)

        let overviewID = try #require(await conn.heldIDs(named: "overview").first)
        try await conn.resolveHeld(id: overviewID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(562,before:nil)" } }

        let order = recoveryOrder(from: await conn.requests)
        #expect(order == [
            "attach(shell,resume:42,control:take)",
            "overview",
            "follow(562)",
            "feed(562,before:nil)"
        ])
        #expect(await conn.requests.contains { $0.tag == "markViewed(retry)" }, "capability gain on route switch acknowledges viewed session")

        // Capability loss on a subsequent route switch falls back to non-resume attach while keeping order.
        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        let downgradedWelcome = Companion.Welcome(version: 1, name: "Test Mac", runnerVersion: "0.24.0", platform: "macos", features: ["overview", "attach", "follow", "feed"])
        await conn.send(.routeSwitching)
        await conn.send(.routeSwitched(.relay, nil, downgradedWelcome))
        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        try await Task.sleep(for: .milliseconds(25))
        #expect(await conn.requests.filter { $0.name == "overview" }.isEmpty)
        let downgradeAttachID = try #require(await conn.heldIDs(named: "attach").first)
        try await conn.resolveHeld(id: downgradeAttachID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(562,before:nil)" } }
        #expect(recoveryOrder(from: await conn.requests) == [
            "attach(shell,resume:nil,control:take)",
            "overview",
            "follow(562)",
            "feed(562,before:nil)"
        ])
    }

    @Test func fullReconnectAfterDropOrdersResumeOverviewAndFeedsAndReloadsProjectPaths() async throws {
        let features = ["overview", "attach", "follow", "feed", "catalog", "terminalResume"]
        let conn = RecoveryTestConnection(features: features)
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil && !host.projectPaths.isEmpty }
        let terminal = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
        let replayBefore = terminal.replay
        await host.loadFeed("562")

        // Drop within the same run(), then reconnect (.connected followed by .welcome).
        await conn.send(.state(.reconnecting))
        #expect(host.state == .reconnecting && !host.overviewCurrent && host.features.isEmpty)
        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        await conn.holdNext("overview", count: 1)

        await conn.send(.route(.relay))
        await conn.send(.state(.connected))
        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await conn.requests.filter { $0.name == "overview" }.isEmpty, "full reconnect holds overview behind resume attach")

        // Welcome arrives while resume attach is held: still handled immediately and triggers projectPaths reload.
        await conn.sendMessage(.welcome(.init(version: 1, name: "Test Mac", runnerVersion: "0.24.0", platform: "macos", features: features)))
        try await waitUntil { await conn.requests.contains { $0.name == "catalog" } }
        #expect(host.features == Set(features))
        #expect(await conn.requests.filter { $0.name == "overview" }.isEmpty)

        let attachID = try #require(await conn.heldIDs(named: "attach").first)
        try await conn.resolveHeld(id: attachID)
        try await waitUntil { await conn.heldIDs(named: "overview").count == 1 }
        #expect(terminal.canInput && terminal.replay == replayBefore)
        #expect(await conn.requests.filter { $0.name == "follow" || $0.name == "feed" }.isEmpty)

        let overviewID = try #require(await conn.heldIDs(named: "overview").first)
        try await conn.resolveHeld(id: overviewID)
        try await waitUntil {
            let hasFeed = await conn.requests.contains { $0.tag == "feed(562,before:nil)" }
            return host.overviewCurrent && hasFeed
        }

        #expect(recoveryOrder(from: await conn.requests) == [
            "attach(shell,resume:42,control:take)",
            "overview",
            "follow(562)",
            "feed(562,before:nil)"
        ])
    }

    // MARK: - 2. Stop or switch computers during each recovery step + late completions

    private enum RecoveryStep: CaseIterable, Sendable {
        case attach, overview, follow, feed
        var requestName: String {
            switch self {
            case .attach: "attach"
            case .overview: "overview"
            case .follow: "follow"
            case .feed: "feed"
            }
        }
    }

    @Test(arguments: RecoveryStep.allCases)
    private func switchingComputersDuringRecoveryStepDropsLateCompletion(_ step: RecoveryStep) async throws {
        for deliverFailure in [false, true] {
            let suite = "RecoverySwitch.\(step.requestName).\(deliverFailure).\(UUID().uuidString)"
            let domain = "recsw-\(UUID().uuidString.lowercased())"
            let defaults = UserDefaults(suiteName: suite)!
            let keychain = KeychainStore(service: suite)
            let pairingA = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Alpha", pairedAt: Date())
            let pairingB = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.pcKey, name: "Beta", pairedAt: Date())
            try keychain.saveDeviceCredential("secret")
            try keychain.saveComputer(pairingA)
            try keychain.saveComputer(pairingB)

            let idA = MockData.mac
            let idB = MockData.pc
            MockDirectory.serve([
                AccountComputer(id: idA.rawValue, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: idA.rawValue, online: true),
                AccountComputer(id: idB.rawValue, relayHostID: "2", name: "Beta", info: .init(platform: "windows"), fingerprint: idB.rawValue, online: true),
            ], at: domain)

            let connA = RecoveryTestConnection(
                overview: MockData.overview(for: idA),
                feeds: ["562": try feedPage(mission: "562", entries: [("stale-1", "Stale entry", "message")], before: "cursor-stale")],
                features: ["overview", "attach", "follow", "feed", "terminalResume"]
            )
            let connB = RecoveryTestConnection(
                overview: MockData.overview(for: idB),
                feeds: [:],
                features: ["overview", "attach", "follow", "feed", "terminalResume"]
            )
            let conns = [idA.rawValue: connA, idB.rawValue: connB]
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockDirectory.self]
            let hosts = Hosts(
                defaults: defaults,
                service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
                keychain: keychain,
                connectionFactory: { info, _ in conns[info.id]! }
            )
            defer {
                hosts.setActive(false)
                MockDirectory.remove(domain)
                defaults.removePersistentDomain(forName: suite)
                try? keychain.deleteDeviceCredential()
                try? keychain.deleteComputer(fingerprint: idA.rawValue)
                try? keychain.deleteComputer(fingerprint: idB.rawValue)
            }

            hosts.setActive(true)
            try await waitUntil { hosts.computer(idA)?.overview != nil && hosts.computer(idA)?.state == .connected }
            let hostA = try #require(hosts.computer(idA))
            let hostB = try #require(hosts.computer(idB))
            #expect(hosts.computers.filter(\.isRunning).count == 1)

            let terminalA = try await primeAttachedTerminal(hostA, session: "shell", seq: 42, controller: .you)
            await hostA.loadFeed("562")

            // Prepare a reconnect recovery on A that suspends on `step`, preserving the held request across stop().
            await connA.setPreserveHeldAcrossStop(true)
            await connA.send(.state(.reconnecting))
            await connA.clearRecordedRequests()
            await connA.holdNext(step.requestName, count: 1)
            await connA.send(.state(.connected))
            try await waitUntil { await connA.heldIDs(named: step.requestName).count == 1 }
            let heldID = try #require(await connA.heldIDs(named: step.requestName).first)

            // Switch from A to B while A is suspended in `step`.
            hosts.selectSessionsHost(idB)
            try await waitUntil { hostB.state == .connected && hostB.overview != nil }
            #expect(hosts.openSessionsHost == idB)
            #expect(!hostA.isRunning && hostA.state == .disconnected && !hostA.hasCachedState)
            #expect(!terminalA.isAttached)
            #expect(hosts.computers.filter(\.isRunning).count == 1)

            let requestsOnAAtSwitch = await connA.requests.count
            let requestsOnBAtSwitch = await connB.requests.count

            // Deliver late completion (success or failure) to A's suspended request.
            if deliverFailure {
                await connA.failHeld(id: heldID, error: ServiceFailure(code: "failed", message: "Late failure"))
            } else {
                try await connA.resolveHeld(id: heldID)
            }
            try await Task.sleep(for: .milliseconds(50))

            #expect(!hostA.hasCachedState, "late \(step.requestName) completion must not repopulate released state")
            #expect(hostA.overview == nil && hostA.feeds.isEmpty && hostA.feedBefore.isEmpty)
            #expect(hostA.error == nil && hostA.missionErrors.isEmpty)
            #expect(await connA.requests.count == requestsOnAAtSwitch, "late \(step.requestName) completion must not issue follow-up requests on A")
            #expect(await connB.requests.count == requestsOnBAtSwitch, "late \(step.requestName) completion must not touch B")
            #expect(hostB.state == .connected && hostB.overview != nil)
        }
    }

    @Test(arguments: RecoveryStep.allCases)
    private func stoppingWithReleaseDuringRouteSwitchDropsLateCompletion(_ step: RecoveryStep) async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(
            feeds: ["562": try feedPage(mission: "562", entries: [("stale-1", "Stale", "message")], before: "cursor-1")],
            features: features
        )
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }
        _ = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
        await host.loadFeed("562")

        await conn.setPreserveHeldAcrossStop(true)
        await conn.clearRecordedRequests()
        await conn.holdNext(step.requestName, count: 1)

        await conn.send(.routeSwitching)
        let welcome = Companion.Welcome(version: 1, name: "Mac", runnerVersion: "0.24.0", platform: "macos", features: features)
        await conn.send(.routeSwitched(.lan, DirectEndpoint(address: "192.168.1.42", port: 41920), welcome))
        try await waitUntil { await conn.heldIDs(named: step.requestName).count == 1 }
        let heldID = try #require(await conn.heldIDs(named: step.requestName).first)

        await host.stop(releaseState: true)
        #expect(!host.hasCachedState)
        let countAtStop = await conn.requests.count

        try await conn.resolveHeld(id: heldID)
        try await Task.sleep(for: .milliseconds(50))

        #expect(!host.hasCachedState && host.overview == nil && host.feeds.isEmpty && host.error == nil && host.missionErrors.isEmpty)
        #expect(await conn.requests.count == countAtStop)
    }

    // MARK: - 3. Same-store reconnect and route-switch race guards

    @Test(arguments: RecoveryStep.allCases)
    private func sameStoreReconnectRejectsLateCompletionsAndPreservesSubscriptions(_ step: RecoveryStep) async throws {
        for viaStopStart in [false, true] {
            let features = ["overview", "attach", "follow", "feed", "terminalResume"]
            let conn = RecoveryTestConnection(
                feeds: ["562": try feedPage(mission: "562", entries: [("old-1", "Initial", "message")])],
                features: features
            )
            let host = makeHost(connection: conn)
            defer { Task { await host.stop() } }

            host.start()
            try await waitUntil { host.overview != nil }
            let terminal = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
            let revisionBefore = terminal.revision
            await host.loadFeed("562")

            // Attempt 1: reconnect and suspend on `step`.
            await conn.setPreserveHeldAcrossStop(true)
            await conn.send(.state(.reconnecting))
            await conn.clearRecordedRequests()
            await conn.holdNext(step.requestName, count: 1)
            await conn.send(.state(.connected))
            try await waitUntil { await conn.heldIDs(named: step.requestName).count == 1 }
            let staleID = try #require(await conn.heldIDs(named: step.requestName).first)

            // Update remote data for attempt 2 so we can distinguish stale vs fresh responses.
            var freshOverview = MockData.overview(for: mac)
            freshOverview.sessions["shortcuts"]?.title = "Fresh Overview Title"
            await conn.setOverview(freshOverview)
            await conn.setFeed(try feedPage(mission: "562", entries: [("fresh-1", "Fresh Entry", "message")]), for: "562")

            // Hold attempt 2's attach so attempt 2 stays at step 1 while we deliver attempt 1's late completion.
            await conn.holdNext("attach", count: 1)
            if viaStopStart {
                await host.stop(releaseState: false)
                host.start()
            } else {
                await conn.send(.state(.reconnecting))
                await conn.send(.state(.connected))
            }
            try await waitUntil {
                let ids = await conn.heldIDs(named: "attach")
                return ids.contains { $0 != staleID }
            }
            let freshAttachID = try #require(await conn.heldIDs(named: "attach").first { $0 != staleID })
            let requestsBeforeLate = await conn.requests.count

            // Deliver attempt 1's late completion (stale data) while attempt 2 is STILL waiting on attach!
            switch step {
            case .attach:
                try await conn.resolveHeld(id: staleID, result: .object(["resumed": .bool(true)]))
            case .overview:
                var staleOverview = MockData.overview(for: mac)
                staleOverview.sessions["shortcuts"]?.title = "STALE OVERVIEW"
                try await conn.resolveHeld(id: staleID, result: try CompanionFixtures.json(staleOverview))
            case .follow:
                try await conn.resolveHeld(id: staleID, result: .object([:]))
            case .feed:
                let stalePage = try feedPage(mission: "562", entries: [("stale-99", "STALE FEED", "message")], before: "stale-cursor")
                try await conn.resolveHeld(id: staleID, result: try CompanionFixtures.json(stalePage))
            }
            try await Task.sleep(for: .milliseconds(35))

            // Stale completion must NOT dispatch follow-up requests on attempt 2 or apply stale data.
            #expect(await conn.requests.count == requestsBeforeLate, "stale \(step.requestName) completion dispatched work on new connection (viaStopStart=\(viaStopStart))")
            #expect(host.overview?.sessions["shortcuts"]?.title != "STALE OVERVIEW")
            #expect(host.feeds["562"]?.contains(where: { $0.id == "stale-99" }) != true)
            #expect(host.feedBefore["562"] != "stale-cursor")
            #expect(host.error == nil && host.missionErrors.isEmpty)

            // Now complete attempt 2's attach and verify full recovery + preserved subscription.
            try await conn.resolveHeld(id: freshAttachID)
            if viaStopStart {
                await conn.sendMessage(.resized(.init(session: "shell", seq: 43, cols: 60, rows: 24, controller: .you)))
            }
            try await waitUntil {
                host.overview?.sessions["shortcuts"]?.title == "Fresh Overview Title"
                    && host.feeds["562"]?.contains(where: { $0.id == "fresh-1" }) == true
            }
            #expect(terminal.canInput && terminal.revision == revisionBefore)
            #expect(host.overviewCurrent && host.error == nil && host.missionErrors.isEmpty)
        }
    }

    @Test func routeSwitchCancelsOldOverviewRetryAndStaleRecoveryBeforeNewAttach() async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(
            feeds: ["562": try feedPage(mission: "562", entries: [("e1", "Entry 1", "message")])],
            features: features
        )
        let retryDelays = RetryDelayRecorder(delay: .milliseconds(15))
        let host = makeHost(connection: conn, overviewRetryDelay: { failures in
            retryDelays.recorded.append(failures)
            return retryDelays.delay
        })
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }
        let terminal = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
        await host.loadFeed("562")

        // 1. Trigger a failing overview on Relay so overviewRetryTask is actively scheduled.
        let timeout = ServiceFailure(code: "timeout", message: "Timed out")
        await conn.send(.state(.reconnecting))
        await conn.failNextOverviews(5, with: timeout)
        await conn.send(.state(.connected))
        try await waitUntil { host.error != nil && !retryDelays.recorded.isEmpty }
        #expect(!host.overviewCurrent)

        // Route switch to LAN while overviewRetryTask is sleeping: hold LAN attach longer than retry delay!
        await conn.clearOverviewFailures()
        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)

        let lan = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let welcome = Companion.Welcome(version: 1, name: "Mac", runnerVersion: "0.24.0", platform: "macos", features: features)
        await conn.send(.routeSwitching)
        await conn.send(.routeSwitched(.lan, lan, welcome))

        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await conn.requests.filter { $0.name == "overview" }.isEmpty, "old overviewRetryTask must not fire overview before LAN attach completes")

        // 2. Now fail LAN's initial overview once and verify overview retry recovers cleanly on LAN.
        await conn.failNextOverviews(1, with: timeout)
        let lanAttachID = try #require(await conn.heldIDs(named: "attach").first)
        try await conn.resolveHeld(id: lanAttachID)
        try await waitUntil {
            let hasFeed = await conn.requests.contains { $0.tag == "feed(562,before:nil)" }
            return host.overviewCurrent && host.error == nil && hasFeed
        }
        #expect(terminal.canInput)
        #expect(await conn.requests.filter { $0.name == "overview" }.count == 2)
    }

    @Test func routeSwitchRejectsLateOldRouteOverviewAndFollowCompletions() async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(
            feeds: ["562": try feedPage(mission: "562", entries: [("e1", "Entry 1", "message")])],
            features: features
        )
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }
        let terminal = try await primeAttachedTerminal(host, session: "shell", seq: 42, controller: .you)
        await host.loadFeed("562")

        // Start a reload on Relay that suspends inside `follow(562)`.
        await conn.holdNext("follow", count: 1)
        let oldLoad = Task { await host.loadFeed("562") }
        try await waitUntil { await conn.heldIDs(named: "follow").count == 1 }
        let oldFollowID = try #require(await conn.heldIDs(named: "follow").first)

        // Route switch to LAN and hold LAN's attach.
        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        let lan = DirectEndpoint(address: "192.168.1.42", port: 41920)
        let welcome = Companion.Welcome(version: 1, name: "Mac", runnerVersion: "0.24.0", platform: "macos", features: features)
        await conn.send(.routeSwitching)
        await conn.send(.routeSwitched(.lan, lan, welcome))
        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        let lanAttachID = try #require(await conn.heldIDs(named: "attach").first)

        // Old Relay `follow` completes late while LAN `attach` is STILL held: must NOT send `feed` on LAN!
        try await conn.resolveHeld(id: oldFollowID, result: .object([:]))
        await oldLoad.value
        try await Task.sleep(for: .milliseconds(30))
        #expect(await conn.requests.map(\.tag) == ["attach(shell,resume:42,control:take)"], "stale old-route follow must not dispatch feed ahead of LAN attach")

        // Also test late failure of an old-route refreshOverview across a direct routeSwitched without routeSwitching.
        try await conn.resolveHeld(id: lanAttachID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(562,before:nil)" } }

        await conn.holdNext("overview", count: 1)
        let oldOverviewTask = Task { await host.refreshOverview() }
        try await waitUntil { await conn.heldIDs(named: "overview").count == 1 }
        let oldOverviewID = try #require(await conn.heldIDs(named: "overview").first)

        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        await conn.send(.routeSwitched(.relay, nil, welcome))
        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        let relayAttachID = try #require(await conn.heldIDs(named: "attach").first)

        // Old LAN overview fails with RouteFailure late while Relay attach is held: must NOT set host.error or start retry.
        await conn.failHeld(id: oldOverviewID, error: RouteFailure(state: .reconnecting))
        await oldOverviewTask.value
        try await Task.sleep(for: .milliseconds(40))
        #expect(host.error == nil, "stale old-route overview failure must not pollute new route error")
        #expect(await conn.requests.map(\.tag) == ["attach(shell,resume:42,control:take)"])

        try await conn.resolveHeld(id: relayAttachID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(562,before:nil)" } }
        #expect(terminal.canInput && host.error == nil)

        // Old-route recovery suspended on overview must NOT apply stale overview or advance to feeds after routeSwitched.
        await conn.send(.state(.reconnecting))
        await conn.clearRecordedRequests()
        await conn.holdNext("overview", count: 1)
        await conn.send(.state(.connected))
        try await waitUntil { await conn.heldIDs(named: "overview").count == 1 }
        let staleRecoveryOverviewID = try #require(await conn.heldIDs(named: "overview").first)

        await conn.clearRecordedRequests()
        await conn.holdNext("attach", count: 1)
        await conn.send(.routeSwitching)
        await conn.send(.routeSwitched(.lan, lan, welcome))
        try await waitUntil { await conn.heldIDs(named: "attach").count == 1 }
        let secondLanAttachID = try #require(await conn.heldIDs(named: "attach").first)

        var staleOverview = MockData.overview(for: mac)
        staleOverview.sessions["shortcuts"]?.title = "STALE ROUTE OVERVIEW"
        try await conn.resolveHeld(id: staleRecoveryOverviewID, result: try CompanionFixtures.json(staleOverview))
        try await Task.sleep(for: .milliseconds(35))
        #expect(host.overview?.sessions["shortcuts"]?.title != "STALE ROUTE OVERVIEW")
        #expect(await conn.requests.map(\.tag) == ["attach(shell,resume:42,control:take)"], "stale recovery must not advance to feeds ahead of new route attach")

        try await conn.resolveHeld(id: secondLanAttachID)
        try await waitUntil { await conn.requests.contains { $0.tag == "feed(562,before:nil)" } }
        #expect(terminal.canInput && host.overviewCurrent)
    }

    @Test func cancelledRefreshOverviewDoesNotStartRetryLoop() async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(features: features)
        let retryDelays = RetryDelayRecorder(delay: .milliseconds(15))
        let host = makeHost(connection: conn, overviewRetryDelay: { failures in
            retryDelays.recorded.append(failures)
            return retryDelays.delay
        })
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }
        await conn.clearRecordedRequests()
        await conn.holdNext("overview", count: 1)

        let refreshTask = Task { await host.refreshOverview() }
        try await waitUntil { await conn.heldIDs(named: "overview").count == 1 }
        let heldID = try #require(await conn.heldIDs(named: "overview").first)

        refreshTask.cancel()
        await conn.failHeld(id: heldID, error: ServiceFailure(code: "timeout", message: "Cancelled timeout"))
        await refreshTask.value
        try await Task.sleep(for: .milliseconds(50))

        #expect(retryDelays.recorded.isEmpty, "cancelled refreshOverview must not schedule overview retries")
        #expect(host.error == nil)
        #expect(await conn.requests.filter { $0.name == "overview" }.count == 1)
    }

    @Test func unfollowingDuringRecoverySkipsMissionAndStaleUnfollowNeverDropsNewSubscription() async throws {
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(
            feeds: [
                "562": try feedPage(mission: "562", entries: [("m562-1", "Alpha", "message")]),
                "701": try feedPage(mission: "701", entries: [("m701-1", "Beta", "message")])
            ],
            features: features
        )
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }
        await host.loadFeed("562")
        await host.loadFeed("701")

        // Reconnect and hold feed(562); unfollow 701 while 562 is loading.
        await conn.send(.state(.reconnecting))
        await conn.clearRecordedRequests()
        await conn.holdNext("feed", count: 1)
        await conn.send(.state(.connected))
        try await waitUntil { await conn.heldIDs(named: "feed").count == 1 }

        host.unfollow("701")
        let feed562ID = try #require(await conn.heldIDs(named: "feed").first)
        try await conn.resolveHeld(id: feed562ID)
        try await Task.sleep(for: .milliseconds(40))

        #expect(await conn.requests.filter { $0.tag == "follow(701)" || $0.tag == "feed(701,before:nil)" }.isEmpty, "recovery must not re-follow a mission unfollowed mid-recovery")

        // Verify a queued unfollow before stop/restart cannot send unfollow against the restarted connection.
        await conn.clearRecordedRequests()
        host.unfollow("562")
        await host.stop(releaseState: false)
        host.start()
        try await waitUntil { host.state == .connected && host.overviewCurrent }
        await host.loadFeed("562")
        try await Task.sleep(for: .milliseconds(30))
        #expect(await conn.requests.filter { $0.tag == "unfollow(562)" }.isEmpty, "stale unfollow from previous epoch must not hit restarted connection")
    }

    @Test func staleOlderFeedDoesNotOverwriteFreshCursorAcrossReconnect() async throws {
        let overview = MockData.overview(for: mac)
        // Mission 562 has an open ask "release-question" that is NOT in page 1; loadFeed stays at 1 page without auto-paging.
        let page1 = try feedPage(mission: "562", entries: [("e2", "Latest message", "message")], before: "e2")
        let staleOlderPage = try feedPage(mission: "562", entries: [("e1", "Stale earlier message", "message")], before: "stale-cursor")
        let features = ["overview", "attach", "follow", "feed", "terminalResume"]
        let conn = RecoveryTestConnection(overview: overview, feeds: ["562": page1], features: features)
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }

        // Initial loadFeed fetches only page 1 and does not auto-issue olderFeed for the off-page ask.
        await conn.clearRecordedRequests()
        await host.loadFeed("562")
        #expect(host.feedBefore["562"] == "e2")
        #expect(await conn.requests.filter { $0.tag == "feed(562,before:e2)" }.isEmpty)

        // Start an explicit olderFeed(before: e2) and hold it in flight.
        await conn.holdNext("feed", count: 1)
        let oldOlder = Task { await host.olderFeed("562") }
        try await waitUntil { await conn.heldIDs(matching: { $0 == "feed(562,before:e2)" }).count == 1 }
        let oldOlderID = try #require(await conn.heldIDs(matching: { $0 == "feed(562,before:e2)" }).first)

        // While explicit olderFeed is suspended, reconnect with a fresh page 1 whose cursor is "e10".
        let newPage = try feedPage(mission: "562", entries: [("e10", "Fresh message", "message")], before: "e10")
        await conn.setFeed(newPage, for: "562")
        await conn.setPreserveHeldAcrossStop(true)
        await conn.send(.state(.reconnecting))
        await conn.clearRecordedRequests()
        await conn.send(.state(.connected))
        try await waitUntil { host.feedBefore["562"] == "e10" }
        #expect(await conn.requests.filter { $0.tag == "feed(562,before:e10)" }.isEmpty)

        // Resolving the stale olderFeed from the previous recovery generation must be ignored completely.
        try await conn.resolveHeld(id: oldOlderID, result: try CompanionFixtures.json(staleOlderPage))
        await oldOlder.value
        try await Task.sleep(for: .milliseconds(35))

        #expect(host.feedBefore["562"] == "e10", "stale olderFeed must not overwrite fresh feedBefore cursor across reconnect")
        #expect(host.feeds["562"]?.contains(where: { $0.id == "e1" }) == false, "stale olderFeed must not merge entries across reconnect")
    }

    @Test func newestFirstHeadAdoptsCursorOverCachedTailAndRetainsOlderPrefix() async throws {
        var overview = MockData.overview(for: mac)
        overview.missions[0].asks = [.init(question: "q-old", from: "lead", prompt: "Earlier ask?", choices: ["Yes", "No"])]

        func raw(_ object: [String: JSONValue]) throws -> Companion.FeedEntry {
            try JSONValue.object(object).decode(Companion.FeedEntry.self)
        }
        let e105 = try raw(["id": .string("e105"), "ts": .string("2026-12-23T02:05:00Z"), "from": .string("coder"), "to": .array([]), "kind": .string("message"), "text": .string("Newest 105")])
        let e104 = try raw(["id": .string("e104"), "ts": .string("2026-12-23T02:04:00Z"), "from": .string("coder"), "to": .array([]), "kind": .string("message"), "text": .string("Msg 104")])
        let e006 = try raw(["id": .string("e006"), "ts": .string("2026-12-23T01:06:00Z"), "from": .string("coder"), "to": .array([]), "kind": .string("message"), "text": .string("Head oldest 006")])
        let e001 = try raw(["id": .string("e001"), "ts": .string("2026-12-23T01:01:00Z"), "from": .string("lead"), "to": .array([]), "kind": .string("ask"), "question": .string("q-old"), "prompt": .string("Earlier ask?"), "choices": .array([.string("Yes"), .string("No")])])
        let e000 = try raw(["id": .string("e000"), "ts": .string("2026-12-23T01:00:00Z"), "from": .string("system"), "to": .array([]), "kind": .string("signal"), "signal": .string("mission_start"), "payload": .object(["title": .string("Start")])])
        let e106 = try raw(["id": .string("e106"), "ts": .string("2026-12-23T02:06:00Z"), "from": .string("coder"), "to": .array([]), "kind": .string("message"), "text": .string("After reconnect 106")])

        // Desktop wire order is newest-first ([e105, e104, e006], before: "e006").
        let newestFirstHead = Companion.FeedPage(entries: [e105, e104, e006], before: "e006")
        let features = ["overview", "follow", "feed", "answer", "dismissQuestion", "reopenQuestion"]
        let conn = RecoveryTestConnection(overview: overview, feeds: ["562": newestFirstHead], features: features)
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil }

        // 1. Follow succeeds and live e105 arrives, but the first head load fails — leaving cached [e105] with no cursor.
        await conn.holdNext("feed", count: 1)
        let interruptedLoad = Task { await host.loadFeed("562") }
        try await waitUntil { await conn.heldIDs(named: "feed").count == 1 }
        let failedFeedID = try #require(await conn.heldIDs(named: "feed").first)
        await conn.sendMessage(.feedAppended(.init(mission: "562", entries: [e105])))
        await conn.failHeld(id: failedFeedID, error: ServiceFailure(code: "failed", message: "interrupted"))
        await interruptedLoad.value
        #expect(host.feeds["562"]?.map(\.id) == ["e105"])
        #expect(host.feedBefore["562"] == nil)

        // 2. Re-enter with real newest-first head [e105, e104, e006], before="e006":
        // overlap keeps e105 and MUST adopt before="e006" so Load older reaches e001.
        await host.loadFeed("562")
        #expect(host.feeds["562"]?.map(\.id) == ["e006", "e104", "e105"])
        #expect(host.feedBefore["562"] == "e006")
        #expect(host.feedProjection(for: "562").hasEarlier)
        #expect(host.pendingQuestions(for: "562").first?.isOffPage == true)

        // 3. Explicit olderFeed pages in e001 + e000 and transitions q-old on-page.
        await conn.setFeed(.init(entries: [e001, e000], before: nil), for: "562")
        await host.olderFeed("562")
        #expect(host.feeds["562"]?.map(\.id) == ["e000", "e001", "e006", "e104", "e105"])
        #expect(host.feedBefore["562"] == nil)
        #expect(host.pendingQuestions(for: "562").first?.feedEventID?.local == "e001")

        // 4. Subsequent overlapping newest-first head [e106, e105, e104] with before="e104" retains the already-paged older prefix (feedBefore stays nil).
        await conn.setFeed(.init(entries: [e106, e105, e104], before: "e104"), for: "562")
        await host.loadFeed("562")
        #expect(host.feeds["562"]?.map(\.id) == ["e000", "e001", "e006", "e104", "e105", "e106"])
        #expect(host.feedBefore["562"] == nil)
    }

    @Test func pairingSecondComputerRetiresWithoutRunningRecoveryWhileOpenComputerStaysConnected() async throws {
        let suite = "RecoveryPairing.\(UUID().uuidString)"
        let domain = "recpair-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairingA = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Alpha", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)

        let idA = MockData.mac
        let idB = MockData.pc
        MockDirectory.serve([
            AccountComputer(id: idA.rawValue, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: idA.rawValue, online: true),
            AccountComputer(id: idB.rawValue, relayHostID: "2", name: "Beta", info: .init(platform: "windows"), fingerprint: idB.rawValue, online: true),
        ], at: domain)

        let connA = RecoveryTestConnection(overview: MockData.overview(for: idA))
        let connB = RecoveryTestConnection(overview: MockData.overview(for: idB))
        let conns = [idA.rawValue: connA, idB.rawValue: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id]! }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: idA.rawValue)
            try? keychain.deleteComputer(fingerprint: idB.rawValue)
        }

        hosts.setActive(true)
        try await waitUntil { hosts.computer(idA)?.state == .connected && hosts.computer(idA)?.overview != nil }

        let linkB = PairingLink(fingerprint: idB.rawValue, secret: MockConnection.pairingSecret, name: "Beta", relayHostID: "2", origin: hosts.account.service.canonicalOrigin)
        hosts.presentPairing(target: idB)
        await hosts.pair(link: linkB)
        try await waitUntil { hosts.isPaired(idB) && hosts.computer(idB)?.isRunning == false }
        try await Task.sleep(for: .milliseconds(35))

        #expect(hosts.openSessionsHost == idA)
        #expect(hosts.computer(idA)?.isRunning == true && hosts.computer(idA)?.state == .connected)
        #expect(hosts.computer(idB)?.overview == nil && hosts.computer(idB)?.hasCachedState == false)
        #expect(await connB.requests.isEmpty, "retired second-computer pairing store must not run overview/feed recovery")
    }

    @Test func routeSwitchPreservesInFlightCatalogAndFolderAliasResolution() async throws {
        let features = ["overview", "attach", "follow", "feed", "catalog", "folders", "terminalResume"]
        let conn = RecoveryTestConnection(features: features)
        let host = makeHost(connection: conn)
        defer { Task { await host.stop() } }

        host.start()
        try await waitUntil { host.overview != nil && host.catalog != nil && host.projectPaths["runner"] == "/Users/demo/repos/runner" }

        // 1. Reconnect with a cached catalog, hold the reconnect welcome's catalog fetch, upgrade Relay -> LAN,
        // then complete the held catalog fetch: updated paths must apply instead of being dropped or stranded.
        let updatedCatalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "default",
            crews: [],
            projects: [.init(id: "runner", name: "runner", path: "/Volumes/work/runner")],
            recentFolders: []
        )
        await conn.setCatalog(updatedCatalog)
        await conn.send(.state(.reconnecting))
        await conn.holdNext("catalog", count: 1)
        await conn.send(.route(.relay))
        await conn.send(.state(.connected))
        let welcome = Companion.Welcome(version: 1, name: "Test Mac", runnerVersion: "0.24.0", platform: "macos", features: features)
        await conn.sendMessage(.welcome(welcome))
        try await waitUntil { await conn.heldIDs(named: "catalog").count == 1 }
        let heldCatalogID = try #require(await conn.heldIDs(named: "catalog").first)

        await conn.send(.routeSwitching)
        await conn.send(.routeSwitched(.lan, DirectEndpoint(address: "192.168.1.42", port: 41920), welcome))
        try await waitUntil { host.activeRoute == .lan && host.overviewCurrent }

        try await conn.resolveHeld(id: heldCatalogID)
        try await waitUntil { host.projectPaths["runner"] == "/Volumes/work/runner" }
        #expect(host.catalog?.projects.first?.path == "/Volumes/work/runner")
        #expect(!host.isLoadingCatalog && host.catalogError == nil)

        // 2. Hold folders lookups in resolveProjectFolderAliases across a route switch:
        // a completed lookup still records its alias, and a failed lookup removes its key so a retry resolves it.
        await conn.setCanonicalFolders([
            "/Users/demo/link-a": "/Volumes/real/a",
            "/Users/demo/link-b": "/Volumes/real/b"
        ])
        await conn.holdNext("folders", count: 2)
        let aliasTask = Task {
            await host.resolveProjectFolderAliases(for: ["/Users/demo/link-a", "/Users/demo/link-b"])
        }
        try await waitUntil { await conn.heldIDs(named: "folders").count == 2 }
        let heldA = try #require(await conn.heldIDs(matching: { $0 == "folders(/Users/demo/link-a)" }).first)
        let heldB = try #require(await conn.heldIDs(matching: { $0 == "folders(/Users/demo/link-b)" }).first)

        await conn.send(.routeSwitching)
        await conn.send(.routeSwitched(.relay, nil, welcome))
        try await waitUntil { host.activeRoute == .relay }

        try await conn.resolveHeld(id: heldA)
        await conn.failHeld(id: heldB, error: RouteFailure(state: .reconnecting))
        await aliasTask.value

        let keyA = SessionPlace.normalizedComparisonKey("/Users/demo/link-a")
        let keyB = SessionPlace.normalizedComparisonKey("/Users/demo/link-b")
        #expect(host.folderAliases[keyA] == SessionPlace.normalizedComparisonKey("/Volumes/real/a"))
        #expect(host.folderAliases[keyB] == nil)

        // Retrying alias resolution for link-b must not be skipped as already checked.
        await host.resolveProjectFolderAliases(for: ["/Users/demo/link-b"])
        #expect(host.folderAliases[keyB] == SessionPlace.normalizedComparisonKey("/Volumes/real/b"))
    }
}

@MainActor
private final class RetryDelayRecorder {
    var recorded: [Int] = []
    var delay: Duration
    init(delay: Duration) { self.delay = delay }
}
