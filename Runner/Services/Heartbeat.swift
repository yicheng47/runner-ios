import Foundation

struct HeartbeatBuild: Sendable {
    enum Delivery { case development, unavailable, enabled }

    let version: String
    let stamp: String
    let channel: String
    let delivery: Delivery

    static let current: Self = {
        #if DEBUG || targetEnvironment(simulator) || !arch(arm64)
        let development = true
        #else
        let development = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #endif
        let info = Bundle.main.infoDictionary ?? [:]
        return Self(
            version: info["CFBundleShortVersionString"] as? String ?? "",
            stamp: info["RunnerBuildStamp"] as? String ?? "",
            channel: info["RunnerReleaseChannel"] as? String ?? "",
            development: development,
            approved: info["RunnerHeartbeatApproved"] as? String == "YES"
        )
    }()

    init(version: String, stamp: String, channel: String, development: Bool, approved: Bool) {
        self.version = version
        self.stamp = stamp
        self.channel = channel
        guard !development, channel == "production",
              version.wholeMatch(of: /(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)/) != nil,
              stamp.wholeMatch(of: /[0-9]{8}\.[0-9]{4}/) != nil else {
            delivery = .development
            return
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyyMMdd.HHmm"
        guard let date = formatter.date(from: stamp), formatter.string(from: date) == stamp else {
            delivery = .development
            return
        }
        delivery = approved ? .enabled : .unavailable
    }
}

struct HeartbeatPayload: Encodable, Sendable {
    struct Meta: Encodable {
        let remoteRoutesEnabled: [String]
        let remoteRoutesUsed7d: [String]

        enum CodingKeys: String, CodingKey {
            case remoteRoutesEnabled = "remote_routes_enabled"
            case remoteRoutesUsed7d = "remote_routes_used_7d"
        }
    }

    let installID: String
    let version: String
    let buildStamp: String
    let channel: String
    let os = "ios"
    let arch = "aarch64"
    let remoteEnabled: Bool
    let meta: Meta

    enum CodingKeys: String, CodingKey {
        case installID = "install_id", version, buildStamp = "build_stamp", channel, os, arch
        case remoteEnabled = "remote_enabled", meta
    }
}

struct HeartbeatClient: Sendable {
    var endpoint = URL(string: "https://runnersh.dev/api/heartbeat")!

    func post(_ payload: HeartbeatPayload) async throws -> Bool {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpoint, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Runner", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(payload)
        let (_, response) = try await session.data(for: request, delegate: HeartbeatDelegate())
        guard let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}

private final class HeartbeatDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
    }
}
