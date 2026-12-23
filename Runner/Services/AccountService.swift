import Foundation

struct Account: Codable, Equatable, Sendable {
    var id: String = ""
    var username: String = ""
    var displayName: String = ""
    enum CodingKeys: String, CodingKey { case id, username, displayName }
    init(id: String = "", username: String = "", displayName: String = "") { self.id = id; self.username = username; self.displayName = displayName }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? username
    }
}
struct AccountComputer: Codable, Identifiable, Equatable, Sendable {
    struct Info: Codable, Equatable, Sendable {
        var hostname: String = ""
        var platform: String = ""
        var runnerVersion: String = ""
        private enum CodingKeys: String, CodingKey { case hostname, platform, runnerVersion }
        init(hostname: String = "", platform: String = "", runnerVersion: String = "") {
            self.hostname = hostname; self.platform = platform; self.runnerVersion = runnerVersion
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
            platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
            runnerVersion = try c.decodeIfPresent(String.self, forKey: .runnerVersion) ?? ""
        }
    }
    var id: String
    var relayHostID: String?
    var relayHostAliases: [String]
    var name: String
    var info: Info
    var fingerprint: String
    var online: Bool
    var connectedAt: String?
    var lastSeenAt: String?
    var isSelf: Bool
    enum CodingKeys: String, CodingKey { case id, relayHostID, relayHostAliases, name, info, fingerprint, online, connectedAt, lastSeenAt; case isSelf = "self" }
    init(
        id: String,
        relayHostID: String? = nil,
        relayHostAliases: [String] = [],
        name: String,
        info: Info,
        fingerprint: String,
        online: Bool,
        connectedAt: String? = nil,
        lastSeenAt: String? = nil,
        isSelf: Bool = false
    ) {
        self.id = id
        self.relayHostID = relayHostID
        self.relayHostAliases = relayHostAliases
        self.name = name
        self.info = info
        self.fingerprint = fingerprint
        self.online = online
        self.connectedAt = connectedAt
        self.lastSeenAt = lastSeenAt
        self.isSelf = isSelf
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        relayHostID = try c.decodeIfPresent(String.self, forKey: .relayHostID)
        relayHostAliases = try c.decodeIfPresent([String].self, forKey: .relayHostAliases) ?? []
        name = try c.decode(String.self, forKey: .name)
        info = try c.decodeIfPresent(Info.self, forKey: .info) ?? Info()
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        connectedAt = try c.decodeIfPresent(String.self, forKey: .connectedAt)
        lastSeenAt = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
    }
    func matchesRelayID(_ value: String) -> Bool {
        relayHostID == value || relayHostAliases.contains(value)
    }
}
struct Enrollment: Codable, Sendable {
    var deviceCode: String
    var userCode: String
    var verificationUri: URL
    var verificationUriComplete: URL
    var expiresIn: Double
    var interval: Double
}
struct EnrollmentPoll: Codable, Sendable {
    var state: String
    var clientId: String?
    var credential: String?
    var relayUrl: URL?
    var account: Account?
}
struct DeviceIdentity: Codable, Equatable, Sendable {
    var clientId: String
    var relayUrl: URL
    var account: Account
}
struct ServiceFailure: Error, LocalizedError, Sendable {
    var code: String
    var message: String
    var retryAfter: Double?
    var errorDescription: String? {
        switch code {
        case "unauthenticated": ConnectionState.signedOut.message
        case "resource_exhausted": AppLocale.string("Runner Hub is busy. Try again shortly.")
        case "invalid_argument": AppLocale.string("Runner Hub couldn’t accept this request. Start sign-in again.")
        case "permission_denied": AppLocale.string("Runner Hub refused this request.")
        default: AppLocale.string("Runner Hub is unavailable. Try again.")
        }
    }
}
struct AccountService: Sendable {
    static let production = URL(string: "https://runner.yeelinks.com.cn")!
    var origin: URL
    var session: URLSession
    init(origin: URL = Self.production, session: URLSession = .shared) {
        self.origin = origin; self.session = session
    }
    var canonicalOrigin: String {
        CanonicalOrigin.canonicalize(origin.absoluteString) ?? CanonicalOrigin.defaultOrigin
    }
    static func launchOrigin(_ arguments: [String]) -> URL {
        #if DEBUG
        if let index = arguments.firstIndex(of: "--service-origin"), arguments.indices.contains(index + 1),
           let url = URL(string: arguments[index + 1]), url.scheme == "http", url.host == "localhost",
           url.user == nil, url.password == nil, url.query == nil, url.fragment == nil { return url }
        #endif
        return production
    }
    func acceptsRelayURL(_ url: URL) -> Bool {
        var scheme = "wss"
        #if DEBUG
        if origin.scheme == "http", origin.host == "localhost" { scheme = "ws" }
        #endif
        return url.scheme == scheme && url.host == origin.host && url.port == origin.port &&
            url.user == nil && url.password == nil && url.fragment == nil
    }
    private struct Failure: Decodable { var code: String; var message: String? }
    func call<Response: Decodable & Sendable>(_ service: String, _ method: String, body: Data = Data("{}".utf8), credential: String? = nil) async throws -> Response {
        var request = URLRequest(url: origin.appendingPathComponent("api/runner_server.v1.\(service)/\(method)"))
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        if let credential { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            let code = [400: "invalid_argument", 401: "unauthenticated", 403: "permission_denied", 404: "not_found", 429: "resource_exhausted", 500: "internal"][http.statusCode] ?? "unavailable"
            throw ServiceFailure(code: failure?.code ?? code, message: failure?.message ?? AppLocale.string("Runner Hub is unavailable."), retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After")))
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }
    func start() async throws -> Enrollment {
        struct Client: Encodable { var name: String; var platform = "ios"; var osVersion: String; var runnerVersion: String }
        struct Body: Encodable { var kind = "ENROLLMENT_KIND_CLIENT"; var client: Client }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let info = Client(name: "iPhone", osVersion: "\(os.majorVersion).\(os.minorVersion)", runnerVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")
        return try await call("HostEnrollmentService", "StartEnrollment", body: JSONEncoder().encode(Body(client: info)))
    }
    func poll(_ code: String) async throws -> EnrollmentPoll {
        struct Body: Encodable { var deviceCode: String }
        return try await call("HostEnrollmentService", "PollEnrollment", body: JSONEncoder().encode(Body(deviceCode: code)))
    }
    private struct RelayHost: Decodable, Sendable {
        var id: String
        var name: String
        var info: AccountComputer.Info
        var fingerprint: String
        var online: Bool
        var connectedAt: String?
        var lastSeenAt: String?
        var isSelf: Bool
        enum CodingKeys: String, CodingKey { case id, name, info, fingerprint, online, connectedAt, lastSeenAt; case isSelf = "self" }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            info = try c.decodeIfPresent(AccountComputer.Info.self, forKey: .info) ?? .init()
            fingerprint = try c.decode(String.self, forKey: .fingerprint)
            online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
            isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
            connectedAt = try c.decodeIfPresent(String.self, forKey: .connectedAt)
            lastSeenAt = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
            guard ComputerFingerprint.isValid(fingerprint), RelayHostID.isValid(id) else {
                throw DecodingError.dataCorruptedError(forKey: .fingerprint, in: c, debugDescription: "Invalid relay computer identity")
            }
        }
    }
    func computers(_ credential: String) async throws -> [AccountComputer] {
        struct List: Decodable, Sendable { var hosts: [RelayHost]? }
        let result: List = try await call("HostClientService", "ListAccountHosts", credential: credential)
        return (result.hosts ?? []).map { host in
            AccountComputer(
                id: host.fingerprint,
                relayHostID: host.id,
                name: host.name,
                info: host.info,
                fingerprint: host.fingerprint,
                online: host.online,
                connectedAt: host.connectedAt,
                lastSeenAt: host.lastSeenAt,
                isSelf: host.isSelf
            )
        }
    }
    func signOut(_ credential: String) async throws {
        struct Empty: Decodable, Sendable {}
        let _: Empty = try await call("HostEnrollmentService", "SignOutClient", credential: credential)
    }
    static func retryAfter(_ value: String?, now: Date = Date()) -> Double? {
        guard let value else { return nil }
        if let seconds = Double(value) { return max(0, seconds) }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}
