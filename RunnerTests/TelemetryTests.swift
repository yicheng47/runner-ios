import Foundation
import Testing
@testable import Runner

private func build(
    version: String = "0.1.0", stamp: String = "20261223.1120", channel: String = "production",
    development: Bool = false, approved: Bool = true
) -> HeartbeatBuild {
    HeartbeatBuild(version: version, stamp: stamp, channel: channel, development: development, approved: approved)
}

@MainActor
private final class HeartbeatFixture {
    let suite = UUID().uuidString
    let midnight = Date(timeIntervalSince1970: 20_000 * 86_400)
    lazy var date = midnight.addingTimeInterval(-10)
    lazy var storage = HeartbeatStorage(
        defaults: UserDefaults(suiteName: suite)!,
        directory: URL.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory),
        keychain: KeychainStore(service: suite)
    )
    var posts: [HeartbeatPayload] = []
    var result: Result<Bool, URLError> = .success(true)
    var gate: AsyncGate?
    var cancelled = false
    var alarm = AsyncGate()
    var delays: [Duration] = []

    func store(_ metadata: HeartbeatBuild = build()) -> TelemetryStore {
        TelemetryStore(storage: storage, build: metadata, now: { self.date }, sleep: sleep, post: post)
    }

    private func sleep(_ delay: Duration) async throws {
        delays.append(delay)
        _ = await alarm.waitCancellable()
    }

    private func post(_ payload: HeartbeatPayload) async throws -> Bool {
        posts.append(payload)
        if let gate, !(await gate.waitCancellable()) {
            cancelled = true
            throw CancellationError()
        }
        return try result.get()
    }

    func finish() {
        storage.clear()
        try? FileManager.default.removeItem(at: storage.directory)
        storage.defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
struct TelemetryTests {
    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test func onlyApprovedOfficialBuildsCanPost() async throws {
        #expect(build().delivery == .enabled)
        #expect(build(stamp: "20240229.2359").delivery == .enabled)
        #expect(HeartbeatBuild.current.delivery == .development)
        #expect(build(approved: false).delivery == .unavailable)
        let f = HeartbeatFixture()
        defer { f.finish() }
        for rejected in [
            .current, build(development: true), build(approved: false), build(stamp: ""), build(stamp: "1"),
            build(stamp: "20261223.1120\n"), build(stamp: "20260229.1120"), build(stamp: "20261223.2460"),
            build(channel: ""), build(channel: "unknown"), build(version: "1.0"), build(version: "01.0.0"),
            build(version: "0.1.0-beta")
        ] {
            let store = f.store(rejected)
            #expect(store.enabled)
            #expect(rejected.delivery != .enabled)
            store.setForeground(true)
            #expect(store.request == nil)
            store.setForeground(false)
        }
        #expect(f.posts.isEmpty)
    }

    @Test func unpairedIdentityBackupExclusionAndDailyLimitAcrossResetsAndRelaunch() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        let store = f.store()
        let first = try #require(store.installID)
        #expect(first.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil)
        #expect(store.request == nil)
        store.setForeground(true)
        await store.request?.value
        let payload = try #require(f.posts.first)
        #expect(payload.installID == first)
        #expect(!payload.remoteEnabled)
        #expect(payload.meta.remoteRoutesEnabled.isEmpty && payload.meta.remoteRoutesUsed7d.isEmpty)
        #expect(f.storage.lastSuccess == f.midnight.addingTimeInterval(-86_400))

        store.record(.lan)
        store.resetInstallID()
        let rotated = try #require(store.installID)
        #expect(rotated != first)
        #expect(f.store().installID == rotated)
        for url in [f.storage.directory, f.storage.file] {
            #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
        store.setEnabled(false)
        store.record(.relay)
        store.resetInstallID()
        #expect(!FileManager.default.fileExists(atPath: f.storage.file.path))
        #expect(try f.storage.keychain.heartbeatBinding() == nil)
        #expect(store.installID == nil)
        let cold = f.store()
        cold.setForeground(true)
        #expect(!cold.enabled)
        cold.setEnabled(true)
        let fresh = try #require(cold.installID)
        #expect(fresh != rotated && fresh != first)
        #expect(try f.storage.load().lastUsed.isEmpty)
        #expect(cold.request == nil)
        let next = f.store()
        #expect(next.installID == fresh)
        next.setForeground(true)
        #expect(next.request == nil)
        #expect(f.posts.count == 1)
        try f.storage.keychain.setHeartbeatBinding(nil)
        #expect(f.store().installID != fresh)
    }

    @Test func foregroundAndUTCMidnightShareOnePersistedLimit() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        let store = f.store()
        store.setForeground(true)
        store.setForeground(true)
        await store.request?.value
        try await wait { !f.delays.isEmpty }
        #expect(f.delays == [.seconds(10)])
        #expect(f.posts.count == 1)
        f.date = f.midnight
        let alarm = f.alarm
        f.alarm = AsyncGate()
        await alarm.release()
        try await wait { f.storage.lastSuccess == f.midnight && f.delays.count == 2 }
        #expect(f.delays.last == .seconds(86_400))
        #expect(f.posts.count == 2)
        store.setForeground(false)
        f.date.addTimeInterval(86_400)
        await f.alarm.release()
        f.alarm = AsyncGate()
        #expect(f.posts.count == 2)
        store.setForeground(true)
        await store.request?.value
        #expect(f.posts.count == 3)
        #expect(Set(f.posts.map(\.installID)).count == 1)
    }

    @Test func inFlightSuccessUsesCompletionDayAndForegroundDoesNotDuplicate() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        let gate = AsyncGate()
        f.gate = gate
        let store = f.store()
        store.setForeground(true)
        try await wait { f.posts.count == 1 }
        store.setForeground(false)
        f.date = f.midnight
        store.setForeground(true)
        store.resetInstallID()
        await gate.release()
        await store.request?.value
        #expect(f.storage.lastSuccess == f.midnight)
        #expect(!f.cancelled)
        store.setForeground(false)
        store.setForeground(true)
        #expect(store.request == nil)
        #expect(f.posts.count == 1)
    }

    @Test func errorsCoolDownAcrossMidnightButNotAcrossLaunches() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        f.result = .failure(URLError(.timedOut))
        let store = f.store()
        store.setForeground(true)
        await store.request?.value
        f.date.addTimeInterval(3599)
        store.setForeground(false)
        store.setForeground(true)
        #expect(store.request == nil)
        f.date.addTimeInterval(1)
        f.result = .success(false)
        store.setForeground(false)
        store.setForeground(true)
        await store.request?.value
        #expect(f.posts.count == 2)
        store.setEnabled(false)
        store.setEnabled(true)
        #expect(store.request == nil)
        #expect(f.storage.lastSuccess == nil)
        let cold = f.store()
        cold.setForeground(true)
        await cold.request?.value
        #expect(f.posts.count == 3)
    }

    @Test func optingOutCancelsDeliveryAndStopsSamples() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        f.gate = AsyncGate()
        let store = f.store()
        store.record(.lan)
        store.setForeground(true)
        try await wait { f.posts.count == 1 }
        store.setEnabled(false)
        await store.request?.value
        #expect(f.cancelled)
        #expect(f.storage.lastSuccess == nil && store.installID == nil)
        store.routes = { Issue.record("Sampled while opted out"); return .init() }
        store.record(.relay)
        store.setForeground(false)
        store.setForeground(true)
        #expect(!FileManager.default.fileExists(atPath: f.storage.file.path))
        f.gate = nil
        store.routes = { .init() }
        store.setEnabled(true)
        await store.request?.value
        #expect(f.posts.count == 2)
        #expect(f.posts.last?.meta.remoteRoutesUsed7d == [])
        #expect(f.posts.first?.installID != f.posts.last?.installID)
    }

    @Test func exactJSONAndSevenDayWindowAcrossLaunches() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        let first = f.store()
        first.record(.tailscale)
        f.date.addTimeInterval(1)
        first.record(.relay)
        f.date.addTimeInterval(7 * 86_400)
        let store = f.store()
        store.routes = { .init(paired: true, enabled: [.tailscale, .lan, .relay], connected: [.lan]) }
        store.setForeground(true)
        await store.request?.value
        let payload = try #require(f.posts.first)
        let expected: NSDictionary = [
            "install_id": try #require(first.installID), "version": "0.1.0", "build_stamp": "20261223.1120",
            "channel": "production", "arch": "aarch64", "os": "ios", "remote_enabled": true,
            "meta": ["remote_routes_enabled": ["lan", "relay", "tailscale"], "remote_routes_used_7d": ["lan", "relay"]]
        ]
        let actual = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? NSDictionary
        #expect(actual == expected)
        #expect(try f.storage.load().lastUsed[.tailscale] == nil)
    }

    @Test func relayOnlyPairingUsesColdHintUntilDirectoryLoadsAndSurvivesSignOut() async throws {
        let f = HeartbeatFixture()
        let telemetry = f.store()
        let domain = f.suite.lowercased()
        let origin = "https://\(domain).test"
        let keychain = KeychainStore(service: "account-\(domain)")
        let pair = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "A", pairedAt: f.date)
        defer {
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pair.fingerprint)
            MockDirectory.remove(domain)
            f.finish()
        }
        try keychain.saveDeviceCredential("mock")
        try keychain.saveComputer(pair)
        let local = LocalComputerStore.file(at: f.storage.directory.appending(path: "computers.json"))
        var directory = LocalComputerDirectory()
        directory.upsert(fingerprint: pair.fingerprint, name: pair.name, info: .init(),
                         relay: .init(hostID: "7", origin: origin), pairedAt: pair.pairedAt, lastSeenAt: nil)
        try local.save(directory)
        MockDirectory.serve([], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: f.storage.defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain, telemetry: telemetry, localDirectoryStore: local,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { hosts.setActive(false) }
        #expect(!hosts.hasLoadedDirectory)
        telemetry.setForeground(true)
        await telemetry.request?.value
        #expect(f.posts.first?.meta.remoteRoutesEnabled == ["relay"])
        telemetry.setForeground(false)
        hosts.setActive(true)
        try await wait { hosts.hasLoadedDirectory }
        #expect(telemetry.routes().paired)
        #expect(telemetry.routes().enabled.isEmpty)

        await hosts.signOut()
        #expect(hosts.computers.isEmpty)
        f.date = f.midnight
        telemetry.setForeground(true)
        await telemetry.request?.value
        #expect(f.posts.count == 2)
        #expect(f.posts.last?.remoteEnabled == true)
        #expect(f.posts.last?.meta.remoteRoutesEnabled == [])
        try keychain.deleteComputer(fingerprint: pair.fingerprint)
        #expect(!telemetry.routes().paired)
    }

    @Test func pairedPolicyAndAuthenticatedSwitchesExcludeProbesAndFailedRoutes() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        let telemetry = f.store()
        let id = MockData.mac, other = MockData.pc
        let account = try await MockAccount([
            .init(id: id, name: "A"), .init(id: other, name: "B"), .init(id: MockData.mini, name: "C", paired: false)
        ], telemetry: telemetry).start()
        defer { account.finish() }
        let hosts = account.hosts
        let lan = DirectEndpoint(address: "192.168.1.20")
        try hosts.applyTestRouteUpdate(for: id, lan: lan)
        try hosts.applyTestRouteUpdate(for: other, lan: lan, tailscale: .init(address: "100.64.1.2"))
        #expect(telemetry.routes().enabled == [.lan, .relay, .tailscale])
        try hosts.setRoutePolicy(.init(disabled: [.relay]), for: id)
        var off = ComputerRoutePolicy()
        off.turnedOff = true
        try hosts.setRoutePolicy(off, for: other)
        #expect(telemetry.routes().enabled == [.lan])
        let connection = account.connection(id)
        hosts.recordDirectProbe(.reachable(milliseconds: 3), endpoint: lan, route: .lan, for: id, generation: hosts.networkGeneration)
        await connection.state(.connecting)
        await connection.event(.route(.tailscale))
        await connection.state(.offline)
        #expect(try f.storage.load().lastUsed.isEmpty)
        await connection.event(.route(.lan, lan))
        await connection.state(.connected)
        let welcome = Companion.Welcome(version: 1, name: "A", runnerVersion: "1", platform: "macos", features: [])
        try hosts.setRoutePolicy(.init(), for: id)
        await connection.event(.routeSwitched(.relay, nil, welcome))
        await connection.event(.routeSwitched(.lan, lan, welcome))
        #expect(try Set(f.storage.load().lastUsed.keys) == [.lan, .relay])
        try hosts.setRoutePolicy(off, for: id)
        var lifecycle = SceneLifecycle()
        let grace = BackgroundGrace()
        lifecycle.handleChange(from: .inactive, to: .active, store: hosts, grace: grace)
        await telemetry.request?.value
        let payload = try #require(f.posts.first)
        #expect(payload.remoteEnabled && payload.meta.remoteRoutesEnabled.isEmpty)
        #expect(payload.meta.remoteRoutesUsed7d == ["lan", "relay"])
        lifecycle.handleChange(from: .active, to: .inactive, store: hosts, grace: grace)
    }

    @Test func successfulLinkPairingCountsEvenWhenAnotherHostStaysOpen() async throws {
        let f = HeartbeatFixture()
        defer { f.finish() }
        let account = try await MockAccount([
            .init(id: MockData.mac, name: "A"), .init(id: MockData.pc, name: "B", paired: false)
        ], telemetry: f.store(), connection: { MockConnection(connects: $0.paired) }).start()
        defer { account.finish() }
        let hosts = account.hosts
        let connection = account.connection(MockData.pc)
        await hosts.pair(link: account.pairingLink(for: MockData.pc))
        for _ in 0..<200 {
            if await connection.hasClient { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await connection.hasClient)
        let pair = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.pcKey, name: "B", pairedAt: f.date)
        await connection.event(.paired(pair, nil))
        await connection.event(.route(.relay))
        #expect(try f.storage.load().lastUsed.isEmpty)
        await connection.state(.connected)
        #expect(hosts.openSessionsHost == MockData.mac)
        #expect(hosts.isPaired(MockData.pc))
        #expect(try f.storage.load().lastUsed == [.relay: f.date])
    }
}
