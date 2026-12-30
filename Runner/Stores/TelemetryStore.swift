import CryptoKit
import Foundation
import Observation

struct HeartbeatIdentity: Codable {
    var id = UUID().uuidString.lowercased()
    var lastUsed: [RouteKind: Date] = [:]

    var binding: Data { Data(SHA256.hash(data: Data(id.utf8))) }
}

struct HeartbeatStorage {
    let defaults: UserDefaults
    let directory: URL
    let keychain: KeychainStore

    var file: URL { directory.appending(path: "install.json") }
    var optedOut: Bool {
        get { defaults.bool(forKey: "heartbeatOptOut.v1") }
        nonmutating set { defaults.set(newValue, forKey: "heartbeatOptOut.v1") }
    }
    var lastSuccess: Date? {
        get { defaults.object(forKey: "heartbeatSuccess.v1") as? Date }
        nonmutating set { defaults.set(newValue, forKey: "heartbeatSuccess.v1") }
    }

    func load() throws -> HeartbeatIdentity {
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            // Backup exclusion alone doesn't guarantee that a direct device transfer skips the file.
            if let identity = try? JSONDecoder().decode(HeartbeatIdentity.self, from: data),
               identity.id.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil,
               try keychain.heartbeatBinding() == identity.binding {
                return identity
            }
        }
        let identity = HeartbeatIdentity()
        try save(identity, rotating: true)
        return identity
    }

    func save(_ identity: HeartbeatIdentity, rotating: Bool) throws {
        var folder = directory
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try folder.setResourceValues(values)
        try JSONEncoder().encode(identity).write(to: url, options: .atomic)
        try url.setResourceValues(values)
        if rotating { try keychain.setHeartbeatBinding(identity.binding) }
    }

    func clear() {
        try? FileManager.default.removeItem(at: file)
        try? keychain.setHeartbeatBinding(nil)
    }
}

@MainActor @Observable
final class TelemetryStore {
    struct Routes {
        var paired = false
        var enabled: Set<RouteKind> = []
        var connected: Set<RouteKind> = []
    }

    let build: HeartbeatBuild
    private var identity: HeartbeatIdentity?
    var installID: String? { identity?.id }
    var enabled: Bool { identity != nil }

    @ObservationIgnored var routes: () -> Routes = { Routes() }
    private let storage: HeartbeatStorage?
    private let now: () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let post: @Sendable (HeartbeatPayload) async throws -> Bool
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var lastSuccess: Date?
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var midnight: Task<Void, Never>?
    @ObservationIgnored private(set) var request: Task<Void, Never>?

    static func live() -> TelemetryStore {
        let storage = HeartbeatStorage(
            defaults: .standard,
            directory: URL.applicationSupportDirectory.appending(path: "Runner/Heartbeat", directoryHint: .isDirectory),
            keychain: KeychainStore(service: "com.wycstudios.runner.ios.heartbeat")
        )
        return TelemetryStore(storage: storage, post: HeartbeatClient().post)
    }

    init(
        storage: HeartbeatStorage? = nil,
        build: HeartbeatBuild = .current,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        post: @escaping @Sendable (HeartbeatPayload) async throws -> Bool = { _ in false }
    ) {
        self.storage = storage
        self.build = build
        self.now = now
        self.sleep = sleep
        self.post = post
        lastSuccess = storage?.lastSuccess
        if let storage {
            if !storage.optedOut { identity = try? storage.load() }
        } else {
            identity = HeartbeatIdentity()
        }
    }

    deinit {
        midnight?.cancel()
        request?.cancel()
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        if value {
            let fresh = HeartbeatIdentity()
            do { try storage?.save(fresh, rotating: true) } catch { return }
            identity = fresh
            storage?.optedOut = false
        } else {
            request?.cancel()
            storage?.optedOut = true
            identity = nil
            storage?.clear()
        }
        schedule()
    }

    func resetInstallID() {
        guard var identity else { return }
        identity.id = UUID().uuidString.lowercased()
        do { try storage?.save(identity, rotating: true) } catch { return }
        self.identity = identity
    }

    func record(_ route: RouteKind) {
        guard enabled else { return }
        updateUsage([route], at: now())
    }

    private func updateUsage(_ routes: Set<RouteKind>, at date: Date) {
        guard var identity else { return }
        let window = date.addingTimeInterval(-7 * 86_400)...date
        var recent = identity.lastUsed.filter { window.contains($0.value) }
        for kind in routes {
            if let previous = recent[kind], date.timeIntervalSince(previous) < 60 { continue }
            recent[kind] = date
        }
        guard recent != identity.lastUsed else { return }
        identity.lastUsed = recent
        self.identity = identity
        try? storage?.save(identity, rotating: false)
    }

    func setForeground(_ active: Bool) {
        guard foreground != active else { return }
        foreground = active
        schedule()
    }

    private static func utcDay(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 86_400) * 86_400)
    }

    private func schedule() {
        midnight?.cancel()
        midnight = nil
        guard foreground, enabled else { return }
        let date = now()
        let day = Self.utcDay(date)
        let delay = day.addingTimeInterval(86_400).timeIntervalSince(date)
        midnight = Task { [weak self, sleep] in
            do { try await sleep(.seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.schedule()
        }

        let snapshot = routes()
        updateUsage(snapshot.connected, at: date)
        guard build.delivery == .enabled, let identity, request == nil,
              date >= retryAfter, day > (lastSuccess ?? .distantPast) else { return }
        let payload = HeartbeatPayload(
            installID: identity.id, version: build.version, buildStamp: build.stamp, channel: build.channel,
            remoteEnabled: snapshot.paired,
            meta: .init(
                remoteRoutesEnabled: snapshot.enabled.map(\.rawValue).sorted(),
                remoteRoutesUsed7d: identity.lastUsed.keys.map(\.rawValue).sorted()
            )
        )
        request = Task { [weak self, post] in
            let sent = !Task.isCancelled && self?.foreground == true && self?.installID == payload.installID
            let success = sent ? (try? await post(payload)) == true : false
            guard let self else { return }
            request = nil
            if success {
                lastSuccess = Self.utcDay(now())
                storage?.lastSuccess = lastSuccess
            } else if Task.isCancelled || !sent {
                // Re-enabling while cancellation drains must not start an overlapping request.
                schedule()
            } else {
                retryAfter = now().addingTimeInterval(3600)
            }
        }
    }
}
