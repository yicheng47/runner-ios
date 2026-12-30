import Foundation
import os
import Security
import SwiftUI
import Testing
@testable import Runner

extension KeychainStore {
    static func failingOnce(service: String, account: String) -> KeychainStore {
        let armed = OSAllocatedUnfairLock(initialState: true)
        @Sendable func shouldFail(_ query: CFDictionary) -> Bool {
            guard (query as NSDictionary)[kSecAttrAccount] as? String == account else { return false }
            return armed.withLock { value in
                defer { value = false }
                return value
            }
        }
        return KeychainStore(
            service: service,
            updateItem: { shouldFail($0) ? errSecInteractionNotAllowed : SecItemUpdate($0, $1) },
            deleteItem: { shouldFail($0) ? errSecInteractionNotAllowed : SecItemDelete($0) }
        )
    }
}

/// A signed-in account that reaches the real `Hosts` through its own seams: the directory over a stubbed URLSession,
/// credentials in a private Keychain service and one `MockConnection` per computer. Call `finish()` to clear them.
@MainActor final class MockAccount {
    struct Computer {
        var id: HostID
        var name: String
        var platform = "macos"
        var online = true
        var paired = true
        var overview = MockData.empty
        var feeds: [String: Companion.FeedPage] = [:]
        var features = MockConnection.features
    }
    let hosts: Hosts
    private let computers: [Computer]
    private let connections: [String: MockConnection]
    private let keychain: KeychainStore
    private let domain: String
    private let directory: [AccountComputer]

    init(
        _ computers: [Computer],
        defaults: UserDefaults? = nil,
        telemetry: TelemetryStore = TelemetryStore(),
        now: Date = Date(),
        connection: (Computer) -> MockConnection = { MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features) },
        pathUpdates: (@Sendable () -> AsyncStream<NetworkPathSnapshot>)? = nil,
        directRouteProbe: @escaping @Sendable (DirectEndpoint, RouteKind, PairedComputer?) async -> DirectProbeResult = stubDirectProbe,
        syncsAppLocale: Bool = false
    ) throws {
        let name = "mock-\(UUID().uuidString.lowercased())", keychain = KeychainStore(service: name)
        var directory: [AccountComputer] = []
        var table: [String: MockConnection] = [:]
        try keychain.saveDeviceCredential("mock")
        for (index, computer) in computers.enumerated() {
            let publicKey = MockData.publicKey(for: computer.id) ?? Data(repeating: UInt8((index % 200) + 50), count: 32)
            let fingerprint = ComputerFingerprint.format(publicKey)
            var info = AccountComputer(
                id: fingerprint,
                relayHostID: String(index + 1),
                name: computer.name,
                info: .init(platform: computer.platform, runnerVersion: "0.18.0"),
                fingerprint: fingerprint,
                online: computer.online
            )
            if !computer.online { info.lastSeenAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-2 * 3600)) }
            directory.append(info)
            table[fingerprint] = connection(computer)
            if computer.paired { try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: computer.name, pairedAt: now)) }
        }
        MockDirectory.serve(directory, at: name)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockDirectory.self]
        hosts = Hosts(defaults: defaults ?? UserDefaults(suiteName: name)!, service: AccountService(origin: URL(string: "https://\(name).test")!, session: URLSession(configuration: config)),
                      keychain: keychain, telemetry: telemetry, connectionFactory: { info, _ in table[info.id]! }, pathUpdates: pathUpdates, directRouteProbe: directRouteProbe, syncsAppLocale: syncsAppLocale)
        self.computers = computers; self.keychain = keychain; domain = name; self.directory = directory; connections = table
    }
    func connection(_ id: HostID) -> MockConnection { connections[id.rawValue]! }
    func pairingLink(for id: HostID, secret: String = MockConnection.pairingSecret) -> PairingLink {
        let entry = directory.first { $0.id == id.rawValue }
        return PairingLink(
            fingerprint: id.rawValue,
            secret: secret,
            name: entry?.name,
            relayHostID: entry?.relayHostID ?? "99",
            origin: hosts.account.service.canonicalOrigin
        )
    }

    /// Goes to the foreground and returns once the directory has loaded and the open computer (if paired and online) has its first overview.
    @discardableResult func start() async throws -> MockAccount {
        hosts.setActive(true)
        func ready() -> Bool {
            guard !hosts.isLoadingDirectory && hosts.computers.count == computers.count else { return false }
            guard let openID = hosts.openSessionsHost,
                  let host = hosts.computer(openID),
                  let computer = computers.first(where: { $0.id == openID }),
                  host.pairing != nil && computer.online else { return true }
            return host.overview != nil && host.features == Set(computer.features)
        }
        for _ in 0..<400 where !ready() { try await Task.sleep(for: .milliseconds(5)) }
        let loaded = ready()
        if !loaded { finish() }
        try #require(loaded, "The open computer didn't load its first overview")
        return self
    }
    func finish() {
        hosts.setActive(false)
        try? keychain.deleteDeviceCredential(); try? keychain.savePendingSignOuts([])
        for computer in directory { try? keychain.deleteComputer(fingerprint: computer.fingerprint) }
        MockDirectory.remove(domain)
    }

    /// The sample account: a MacBook, a Windows PC, an offline Mac mini, and a Mac Studio that's signed in but not paired.
    static func sample(defaults: UserDefaults? = nil, now: Date = Date()) async throws -> MockAccount {
        let account = try await MockAccount([
            .init(id: MockData.mac, name: "MacBook Pro", overview: MockData.overview(for: MockData.mac), feeds: MockData.feeds(for: MockData.mac)),
            .init(id: MockData.pc, name: "DEMO-PC", platform: "windows", overview: MockData.overview(for: MockData.pc)),
            .init(id: MockData.mini, name: "Mac mini", online: false, overview: MockData.overview(for: MockData.mini), feeds: MockData.feeds(for: MockData.mini)),
            .init(id: MockData.studio, name: "Mac Studio", paired: false),
        ], defaults: defaults, now: now).start()
        let expected: Int = if let openID = account.hosts.openSessionsHost,
                               account.hosts.computer(openID)?.computer.online == true {
            MockData.overview(for: openID).sessions.count
        } else {
            0
        }
        let complete = account.hosts.sessions.count == expected
        if !complete { account.finish() }
        try #require(complete, "The sample account didn't load the open computer's sessions")
        return account
    }
}

final class MockDirectory: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Data] = [:]
    static func serve(_ computers: [AccountComputer], at domain: String) {
        struct WireHost: Encodable {
            var id: String
            var name: String
            var info: AccountComputer.Info
            var fingerprint: String
            var online: Bool
            var connectedAt: String?
            var lastSeenAt: String?
            var isSelf: Bool
            enum CodingKeys: String, CodingKey { case id, name, info, fingerprint, online, connectedAt, lastSeenAt; case isSelf = "self" }
        }
        struct List: Encodable { var hosts: [WireHost] }
        let wire = computers.enumerated().map { index, computer in
            let relayID = computer.relayHostID ?? (RelayHostID.isValid(computer.id) ? computer.id : String(index + 1))
            return WireHost(
                id: relayID,
                name: computer.name,
                info: computer.info,
                fingerprint: computer.fingerprint,
                online: computer.online,
                connectedAt: computer.connectedAt,
                lastSeenAt: computer.lastSeenAt,
                isSelf: computer.isSelf
            )
        }
        let data = try! JSONEncoder().encode(List(hosts: wire))
        lock.lock(); replies["\(domain).test"] = data; lock.unlock()
    }
    static func remove(_ domain: String) { lock.lock(); replies["\(domain).test"] = nil; lock.unlock() }
    private static func reply(_ host: String?) -> Data? { lock.lock(); defer { lock.unlock() }; return host.flatMap { replies[$0] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let directory = request.url!.path.hasSuffix("ListAccountHosts")
        let data = directory ? Self.reply(request.url!.host) ?? Data("{}".utf8) : Data("{}".utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension LocalComputerStore {
    static func testIsolated(for defaults: UserDefaults) -> LocalComputerStore {
        let key = "runner.test.localDirectoryID"
        let id: String
        if let existing = defaults.string(forKey: key) {
            id = existing
        } else {
            let created = UUID().uuidString
            defaults.set(created, forKey: key)
            id = created
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-test-paired-\(id).json", isDirectory: false)
        return .file(at: url)
    }
}

let stubDirectProbe: @Sendable (DirectEndpoint, RouteKind, PairedComputer?) async -> DirectProbeResult = { _, _, _ in
    .unreachable("Offline")
}

extension Hosts {
    convenience init(
        defaults: UserDefaults,
        systemScheme: ColorScheme = .light,
        service: AccountService = AccountService(),
        keychain: KeychainStore = KeychainStore(),
        account: AccountStore? = nil,
        telemetry: TelemetryStore = TelemetryStore(),
        connectionFactory: ((AccountComputer, String) -> any CompanionConnection)? = nil,
        idleTimerHandler: (@MainActor (Bool) -> Void)? = nil,
        pathUpdates: (@Sendable () -> AsyncStream<NetworkPathSnapshot>)? = nil,
        directRouteProbe: (@Sendable (DirectEndpoint, RouteKind, PairedComputer?) async -> DirectProbeResult)? = stubDirectProbe,
        syncsAppLocale: Bool = false
    ) {
        self.init(
            defaults: defaults,
            systemScheme: systemScheme,
            service: service,
            keychain: keychain,
            account: account,
            telemetry: telemetry,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: connectionFactory,
            idleTimerHandler: idleTimerHandler,
            pathUpdates: pathUpdates,
            directRouteProbe: directRouteProbe,
            syncsAppLocale: syncsAppLocale
        )
    }

    func applyTestRouteUpdate(
        for id: HostID,
        lan: DirectEndpoint? = nil,
        tailscale: DirectEndpoint? = nil
    ) throws {
        if let lan {
            let link = PairingLink(
                fingerprint: id.rawValue,
                secret: MockConnection.pairingSecret,
                name: computer(id)?.computer.name,
                lan: lan.address,
                tailscale: nil,
                port: lan.port,
                relayHostID: computer(id)?.computer.relayHostID,
                origin: account.service.canonicalOrigin
            )
            let review = try #require(routeUpdate(for: link, target: pairingPresentation?.targetHost))
            try applyRouteUpdate(review, from: link)
        }
        if let tailscale {
            let link = PairingLink(
                fingerprint: id.rawValue,
                secret: MockConnection.pairingSecret,
                name: computer(id)?.computer.name,
                lan: nil,
                tailscale: tailscale.address,
                port: tailscale.port,
                relayHostID: computer(id)?.computer.relayHostID,
                origin: account.service.canonicalOrigin
            )
            let review = try #require(routeUpdate(for: link, target: pairingPresentation?.targetHost))
            try applyRouteUpdate(review, from: link)
        }
    }
}
