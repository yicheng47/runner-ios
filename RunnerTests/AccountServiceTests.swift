import Foundation
import Testing
@testable import Runner

final class StubHTTP: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, headers, data) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
@Suite(.serialized) struct AccountServiceTests {
    private func service(protocolClass: AnyClass = StubHTTP.self) -> AccountService {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [protocolClass]
        return AccountService(origin: URL(string: "http://localhost:7777")!, session: URLSession(configuration: config))
    }
    private static func body(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; result.append(contentsOf: buffer.prefix(count)) }
        return result
    }
    @Test func startUsesClientShapeAndPollReadsApproval() async throws {
        StubHTTP.handler = { request in
            #expect(request.url?.host == "localhost")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            if request.url!.path.hasSuffix("StartEnrollment") {
                let body = try JSONSerialization.jsonObject(with: Self.body(request)) as! [String: Any]
                #expect(Set(body.keys) == ["kind", "client"])
                #expect(body["kind"] as? String == "ENROLLMENT_KIND_CLIENT")
                let client = try #require(body["client"] as? [String: String])
                #expect(Set(client.keys) == ["name", "platform", "osVersion", "runnerVersion"])
                #expect(client["platform"] == "ios")
                #expect(client["name"] == "iPhone")
                #expect(client["runnerVersion"] == Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")
                #expect(client["osVersion"]!.wholeMatch(of: /\d+\.\d+/) != nil)
                return (200, [:], Data(#"{"deviceCode":"device","userCode":"BCDF-GHJK","verificationUri":"http://localhost:7777/add","verificationUriComplete":"http://localhost:7777/add?code=BCDF-GHJK","expiresIn":600,"interval":5}"#.utf8))
            }
            #expect(request.url?.path == "/api/runner_server.v1.HostEnrollmentService/PollEnrollment")
            #expect(try JSONSerialization.jsonObject(with: Self.body(request)) as? [String: String] == ["deviceCode": "device"])
            return (200, [:], Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000001","credential":"secret","relayUrl":"wss://localhost:7777/relay/client","account":{"username":"demo","displayName":"Demo"},"claimExpiresAt":"2026-10-26T14:10:00Z"}"#.utf8))
        }
        defer { StubHTTP.handler = nil }
        let service = service(), start = try await service.start()
        #expect(start.interval == 5 && start.userCode == "BCDF-GHJK")
        let poll = try await service.poll(start.deviceCode)
        #expect(poll.credential == "secret" && poll.account?.username == "demo")
        #expect(poll.clientId == "108000000000000001" && poll.relayUrl?.path == "/relay/client")
    }
    @Test func directoryAllowsOmittedDefaultsAndSendsBearer() async throws {
        StubHTTP.handler = { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            #expect(request.url?.path.hasSuffix("HostClientService/ListAccountHosts") == true)
            return (200, [:], Data(#"{"hosts":[{"id":"1","name":"Mac","fingerprint":"630d cd29 66c4 3366 9112","info":{"platform":"macos"}}]}"#.utf8))
        }
        defer { StubHTTP.handler = nil }
        let hosts = try await service().computers("secret")
        #expect(hosts.count == 1 && !hosts[0].online && !hosts[0].isSelf)
        #expect(hosts[0].id == "630d cd29 66c4 3366 9112" && hosts[0].relayHostID == "1")
    }
    @Test func emptyDirectoryAllowsOmittedHosts() async throws {
        StubHTTP.handler = { _ in (200, [:], Data("{}".utf8)) }
        defer { StubHTTP.handler = nil }
        #expect(try await service().computers("secret").isEmpty)
    }
    @MainActor @Test(arguments: ["empty", "offline", "failure"])
    func initialDirectoryLoadsBeforeShowingUnpairedGuidanceAndSettles(_ result: String) async throws {
        let suite = "RunnerDirectoryLoading.\(UUID().uuidString)", keychain = KeychainStore(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(pairing)
        defer { defaults.removePersistentDomain(forName: suite); try? keychain.deleteDeviceCredential(); try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }
        let requests = HTTPRequestCount(), release = DispatchSemaphore(value: 0)
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            requests.increment()
            _ = release.wait(timeout: .now() + 5)
            if result == "failure" { return (503, [:], Data(#"{"code":"unavailable","message":"Offline"}"#.utf8)) }
            let body = result == "offline" ? #"{"hosts":[{"id":"1","name":"Mac","fingerprint":"630d cd29 66c4 3366 9112","online":false,"info":{}}]}"# : "{}"
            return (200, [:], Data(body.utf8))
        }
        defer { release.signal(); StubHTTP.handler = nil }
        let hosts = Hosts(defaults: defaults, service: service(), keychain: keychain)
        #expect(hosts.computers.isEmpty && hosts.isLoadingDirectory && hosts.isLoadingSessions)
        #expect(!hosts.needsPairing && !hosts.isDirectoryUnavailable)
        hosts.setActive(true)
        for _ in 0..<200 where requests.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(requests.value == 1 && hosts.isLoadingDirectory && hosts.isLoadingSessions && !hosts.needsPairing && !hosts.isDirectoryUnavailable)
        release.signal()
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!hosts.isLoadingDirectory && !hosts.isLoadingSessions)
        #expect((hosts.directoryError != nil) == (result == "failure"))
        #expect(hosts.needsPairing == (result == "empty"))
        #expect(hosts.isDirectoryUnavailable == (result == "failure"))
        #expect(hosts.computerPillStatus(nil).text == (result == "failure" ? "Unavailable" : result == "offline" ? "None online" : "Pair a computer to start"))
        #expect(hosts.computersSummary == (result == "failure" ? "Unavailable" : result == "offline" ? "1 paired" : "None paired"))
        if result == "offline" {
            #expect(hosts.computers.count == 1 && hosts.isPaired(HostID(rawValue: pairing.fingerprint)))
            #expect(hosts.computers.first?.state == .disconnected)
        } else { #expect(hosts.computers.isEmpty) }
        hosts.setActive(false)
        #expect(!hosts.isLoadingDirectory)
        await hosts.signOut()
        #expect(!hosts.isLoadingDirectory && !hosts.isLoadingSessions && !hosts.hasContent && !hosts.needsPairing && !hosts.isDirectoryUnavailable && hosts.directoryError == nil)
    }

    @MainActor @Test(arguments: [(false, false), (true, false), (true, true)])
    func initialDirectoryFailureWithSavedPairingAvoidsGuideAndRecovers(_ remembered: Bool, _ transportFailure: Bool) async throws {
        let suite = "RunnerDirectoryRecovery.\(UUID().uuidString)", keychain = KeychainStore(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        if remembered {
            defaults.set("1", forKey: "sessionsComputer.v1")
            defaults.set("Mac", forKey: "sessionsComputerName.v1")
        }
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(pairing)
        defer { defaults.removePersistentDomain(forName: suite); try? keychain.deleteDeviceCredential(); try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }

        let phase = DirectoryStubState(failing: true)
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            if phase.failing {
                if transportFailure { throw URLError(.notConnectedToInternet) }
                return (503, [:], Data(#"{"code":"unavailable","message":"Offline"}"#.utf8))
            }
            return (200, [:], Data("{\"hosts\":[{\"id\":\"1\",\"name\":\"Mac\",\"fingerprint\":\"\(pairing.fingerprint)\",\"online\":true,\"info\":{}}]}".utf8))
        }
        defer { StubHTTP.handler = nil }

        let connection = MockConnection(overview: MockData.overview(for: MockData.mac))
        let hosts = Hosts(defaults: defaults, service: service(), keychain: keychain, connectionFactory: { _, _ in connection })
        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }

        #expect(!hosts.isLoadingDirectory && !hosts.isLoadingSessions)
        #expect(!hosts.needsPairing && hosts.isDirectoryUnavailable)
        #expect(hosts.directoryError != nil && hosts.computers.isEmpty && hosts.openSessionsHost == nil)
        #expect(hosts.sessionsComputerName == (remembered ? "Mac" : nil))
        #expect(hosts.computerPillStatus(nil).text == "Unavailable")
        #expect(hosts.computersSummary == "Unavailable")

        phase.setFailing(false)
        await hosts.refreshComputers()
        for _ in 0..<200 where hosts.computers.first?.state != .connected || hosts.computers.first?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        let hostID = HostID(rawValue: pairing.fingerprint)
        #expect(hosts.directoryError == nil && !hosts.isDirectoryUnavailable && !hosts.needsPairing)
        #expect(hosts.openSessionsHost == hostID && hosts.isPaired(hostID))
        #expect(hosts.sessionsComputerName == "Mac")
        #expect(hosts.sessions.count == MockData.overview(for: MockData.mac).sessions.count)
        #expect(hosts.computerPillStatus(hostID).text == "Online")
        #expect(hosts.computersSummary == "1 paired")
        await hosts.suspend()
    }

    @MainActor @Test(arguments: [true, false])
    func unpairedAccountShowsGuideOnlyAfterSuccessfulDirectoryAndKeepsItAcrossLaterFailures(_ emptyDirectory: Bool) async throws {
        let suite = "RunnerUnpairedDirectory.\(UUID().uuidString)", keychain = KeychainStore(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        try keychain.saveDeviceCredential("secret")
        defer { defaults.removePersistentDomain(forName: suite); try? keychain.deleteDeviceCredential() }

        let phase = DirectoryStubState(failing: true)
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            if phase.failing { return (503, [:], Data(#"{"code":"unavailable","message":"Offline"}"#.utf8)) }
            let body = emptyDirectory ? "{}" : #"{"hosts":[{"id":"1","name":"Mac","fingerprint":"630d cd29 66c4 3366 9112","online":true,"info":{}}]}"#
            return (200, [:], Data(body.utf8))
        }
        defer { StubHTTP.handler = nil }

        let hosts = Hosts(defaults: defaults, service: service(), keychain: keychain)
        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }

        #expect(!hosts.isLoadingDirectory && !hosts.needsPairing && hosts.isDirectoryUnavailable)
        #expect(hosts.computerPillStatus(nil).text == "Unavailable")
        #expect(hosts.computersSummary == "Unavailable")

        phase.setFailing(false)
        await hosts.refreshComputers()
        #expect(hosts.directoryError == nil && !hosts.isDirectoryUnavailable && hosts.needsPairing)
        #expect(hosts.computerPillStatus(nil).text == "Pair a computer to start")
        #expect(hosts.computersSummary == (emptyDirectory ? "None paired" : "None paired · 1 not paired"))

        phase.setFailing(true)
        await hosts.refreshComputers()
        #expect(hosts.directoryError != nil && !hosts.isDirectoryUnavailable && hosts.needsPairing)
        #expect(hosts.computerPillStatus(nil).text == "Pair a computer to start")
        await hosts.suspend()
    }

    @MainActor @Test func transientDirectoryAndRelayFailureRetainsKnownHostAndSessions() async throws {
        let suite = "RunnerTransientFailure.\(UUID().uuidString)", keychain = KeychainStore(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(pairing)
        defer { defaults.removePersistentDomain(forName: suite); try? keychain.deleteDeviceCredential(); try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }

        let phase = DirectoryStubState(failing: false)
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            if phase.failing { throw URLError(.notConnectedToInternet) }
            return (200, [:], Data("{\"hosts\":[{\"id\":\"1\",\"name\":\"Mac\",\"fingerprint\":\"\(pairing.fingerprint)\",\"online\":true,\"info\":{}}]}".utf8))
        }
        defer { StubHTTP.handler = nil }

        let connection = MockConnection(overview: MockData.overview(for: MockData.mac))
        let hosts = Hosts(defaults: defaults, service: service(), keychain: keychain, connectionFactory: { _, _ in connection })
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computers.first?.state != .connected || hosts.computers.first?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        let hostID = HostID(rawValue: pairing.fingerprint)
        let initialSessions = hosts.sessions.count
        #expect(initialSessions > 0 && hosts.canAct(on: hostID) && hosts.openSessionsHost == hostID)

        phase.setFailing(true)
        await hosts.refreshComputers()
        #expect(hosts.directoryError != nil && !hosts.isDirectoryUnavailable && !hosts.needsPairing)
        #expect(hosts.computers.count == 1 && hosts.openSessionsHost == hostID && hosts.sessions.count == initialSessions)
        #expect(hosts.canAct(on: hostID) && hosts.computerPillStatus(hostID).text == "Online")

        await connection.state(.reconnecting)
        #expect(!hosts.canAct(on: hostID) && hosts.sessions.count == initialSessions)
        #expect(hosts.computerPillStatus(hostID).text == "Reconnecting")
        #expect(!hosts.isLoadingSessions && !hosts.needsPairing)

        await connection.state(.offline)
        #expect(!hosts.canAct(on: hostID) && hosts.sessions.count == initialSessions)
        #expect(hosts.computerPillStatus(hostID).text == "Offline")

        phase.setFailing(false)
        await connection.state(.connected)
        await hosts.refreshComputers()
        #expect(hosts.directoryError == nil && hosts.canAct(on: hostID))
        #expect(hosts.computerPillStatus(hostID).text == "Online")
        await hosts.suspend()
    }
    @Test func relayEndpointRequiresServiceHostAndSecureTransport() {
        let production = AccountService()
        #expect(production.acceptsRelayURL(URL(string: "wss://runner.yeelinks.com.cn/relay/client")!))
        #expect(!production.acceptsRelayURL(URL(string: "ws://runner.yeelinks.com.cn/relay/client")!))
        #expect(!production.acceptsRelayURL(URL(string: "wss://foreign.example/relay/client")!))
        #expect(!production.acceptsRelayURL(URL(string: "wss://runner.yeelinks.com.cn:9443/relay/client")!))
        #expect(service().acceptsRelayURL(URL(string: "ws://localhost:7777/relay/client")!))
        #expect(!service().acceptsRelayURL(URL(string: "wss://localhost:7777/relay/client")!))
    }
    @MainActor @Test(arguments: ["wss://foreign.example/relay/client", "https://localhost:7777/relay/client", "ws://localhost:7778/relay/client"])
    func approvalRejectsUntrustedRelayBeforeSavingCredential(_ relayURL: String) async throws {
        let scenario = PollScenario(relayURL: relayURL)
        StubHTTP.handler = { scenario.respond($0) }
        defer { StubHTTP.handler = nil }
        let keychain = KeychainStore(service: "RunnerUntrustedRelay.\(UUID().uuidString)")
        defer { try? keychain.deleteDeviceCredential() }
        let account = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { _ in })
        account.signIn()
        for _ in 0..<200 where account.message == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(account.credential == nil && account.identity == nil && account.enrollment == nil)
        #expect(account.message != nil && account.showingSignIn)
        #expect(try keychain.deviceCredential() == nil && keychain.deviceIdentity() == nil)
        account.cancel()
    }
    @Test func rateLimitAndRetryAfterAndOrigin() async throws {
        StubHTTP.handler = { _ in (429, ["Retry-After": "9"], Data(#"{"code":"resource_exhausted","message":"Wait"}"#.utf8)) }
        defer { StubHTTP.handler = nil }
        do { _ = try await service().poll("device"); Issue.record("Expected refusal") }
        catch let error as ServiceFailure { #expect(error.code == "resource_exhausted" && error.retryAfter == 9) }
        #expect(AccountService.retryAfter("Mon, 26 Oct 2026 00:00:10 GMT", now: Date(timeIntervalSince1970: 1792972800)) == 10)
        #expect(AccountService.launchOrigin(["--service-origin", "http://evil.example"]) == AccountService.production)
        #expect(AccountService.launchOrigin(["--service-origin", "http://localhost:7777"]).host == "localhost")
    }
    @MainActor @Test func failedSignOutRetainsRevocationAcrossRestartAndKeepsKeys() async throws {
        let keychain = KeychainStore(service: "RunnerAccountTests.\(UUID().uuidString)")
        let computer = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(computer)
        defer { try? keychain.deleteDeviceCredential(); try? keychain.savePendingSignOuts([]); try? keychain.deleteComputer(fingerprint: computer.fingerprint) }
        StubHTTP.handler = { request in
            #expect(request.url?.path == "/api/runner_server.v1.HostEnrollmentService/SignOutClient")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            #expect(Self.body(request) == Data("{}".utf8))
            return (503, [:], Data(#"{"code":"unavailable","message":"Offline"}"#.utf8))
        }
        defer { StubHTTP.handler = nil }
        let account = AccountStore(service: service(), keychain: keychain)
        #expect(account.credential == "secret")
        await account.signOut()
        #expect(account.credential == nil)
        #expect(try keychain.deviceCredential() == nil)
        #expect(try keychain.pendingSignOuts() == ["secret"])
        #expect(try keychain.computer(fingerprint: computer.fingerprint) == computer)
        let restored = AccountStore(service: service(), keychain: keychain)
        #expect(restored.credential == nil)
        StubHTTP.handler = { _ in (200, [:], Data("{}".utf8)) }
        restored.retrySignOuts()
        for _ in 0..<200 where try !keychain.pendingSignOuts().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try keychain.pendingSignOuts().isEmpty)
    }
    @MainActor @Test func stalledRevocationDoesNotBlockForegroundAndStopsBeforeSignIn() async throws {
        let suite = "RunnerStalledRevocation.\(UUID().uuidString)", keychain = KeychainStore(service: "RunnerStalledRevocation.\(UUID().uuidString)")
        try keychain.saveDeviceCredential("active"); try keychain.savePendingSignOuts(["old", "active"])
        defer { try? keychain.deleteDeviceCredential(); try? keychain.savePendingSignOuts([]) }
        let traffic = RevocationTraffic()
        HeldSignOutHTTP.traffic = traffic
        defer { HeldSignOutHTTP.traffic = nil }
        let hosts = Hosts(defaults: UserDefaults(suiteName: suite)!, service: service(protocolClass: HeldSignOutHTTP.self), keychain: keychain)
        hosts.setActive(true)
        for _ in 0..<200 where traffic.directories == 0 || traffic.revocations == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(traffic.directories == 1)
        #expect(traffic.revocations == 1)
        #expect(traffic.stopped == 0)
        hosts.setActive(false)
        hosts.account.signIn()
        for _ in 0..<200 where traffic.enrollments == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(traffic.stopped == 1 && traffic.enrollments == 1)
        #expect(!traffic.signInOverlapped && !traffic.revokedActiveCredential)
        hosts.account.cancel()
    }
    @MainActor @Test func revokedSignOutDiscardsPendingCredential() async throws {
        let keychain = KeychainStore(service: "RunnerRevokedSignOut.\(UUID().uuidString)")
        try keychain.saveDeviceCredential("secret")
        defer { try? keychain.deleteDeviceCredential(); try? keychain.savePendingSignOuts([]) }
        StubHTTP.handler = { _ in (401, [:], Data(#"{"code":"unauthenticated","message":"private server detail"}"#.utf8)) }
        defer { StubHTTP.handler = nil }
        let account = AccountStore(service: service(), keychain: keychain)
        await account.signOut()
        #expect(account.credential == nil && account.identity == nil)
        #expect(try keychain.pendingSignOuts().isEmpty)
    }
    @MainActor @Test func hubRemovalClearsSessionShowsMessageAndKeepsPairing() async throws {
        let suite = "RunnerRemoval.\(UUID().uuidString)", keychain = KeychainStore(service: "RunnerRemoval.\(UUID().uuidString)")
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(pairing)
        defer { try? keychain.deleteDeviceCredential(); try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }
        StubHTTP.handler = { request in
            #expect(request.url?.path.hasSuffix("ListAccountHosts") == true)
            return (401, [:], Data("unauthorized".utf8))
        }
        defer { StubHTTP.handler = nil }
        let hosts = Hosts(defaults: UserDefaults(suiteName: suite)!, service: service(), keychain: keychain)
        hosts.setActive(true)
        for _ in 0..<200 where hosts.account.credential != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!hosts.hasContent && hosts.computers.isEmpty)
        #expect(!hosts.isLoadingDirectory && !hosts.needsPairing && !hosts.isDirectoryUnavailable && hosts.directoryError == nil)
        #expect(hosts.account.showingSignIn && hosts.account.message == ConnectionState.signedOut.message)
        #expect(try keychain.deviceCredential() == nil && keychain.pendingSignOuts().isEmpty)
        #expect(try keychain.computer(fingerprint: pairing.fingerprint) == pairing)
        hosts.setActive(false)
    }
    @MainActor @Test func pollingUsesIntervalBacksOffAndClosesOnApproval() async throws {
        let scenario = PollScenario(), delays = PollDelays()
        StubHTTP.handler = { request in scenario.respond(request) }
        defer { StubHTTP.handler = nil }
        let keychain = KeychainStore(service: "RunnerAccountTests.\(UUID().uuidString)")
        defer { try? keychain.deleteDeviceCredential() }
        let account = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { await delays.record($0) })
        account.signIn()
        for _ in 0..<300 where account.credential == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(account.credential == "approved")
        #expect(try keychain.deviceCredential() == "approved")
        let savedIdentity = try keychain.deviceIdentity()
        let identity = try #require(savedIdentity)
        #expect(identity.clientId == "108000000000000001" && identity.relayUrl.absoluteString == "ws://localhost:7777/phone/client")
        let restored = AccountStore(service: service(), keychain: keychain)
        #expect(restored.identity == identity && restored.account?.username == "demo")
        #expect(await delays.values == [1, 7, 7])
        #expect(account.enrollment == nil && !account.showingSignIn)
        await account.signOut()
    }
    @MainActor @Test func signedOutForegroundNeverUsesHTTPOrRelay() async throws {
        let count = HTTPRequestCount()
        StubHTTP.handler = { _ in
            count.increment()
            return (200, [:], Data(#"{"hosts":[{"id":"1","name":"Mac","fingerprint":"630d cd29 66c4 3366 9112","online":true,"info":{}}]}"#.utf8))
        }
        defer { StubHTTP.handler = nil }
        var connections = 0
        let suite = "RunnerSignedOut.\(UUID().uuidString)"
        let store = Hosts(defaults: UserDefaults(suiteName: suite)!, service: service(), keychain: KeychainStore(service: suite), connectionFactory: { _, _ in connections += 1; return MockConnection(scripted: true) })
        store.setActive(true); store.setActive(false); store.setActive(true)
        await store.refreshComputers()
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.account.credential == nil && !store.hasContent)
        #expect(count.value == 0 && connections == 0)
        store.setActive(false)
    }
    @MainActor @Test func foregroundAndSignOutFinishWhileAnActionNeverAnswers() async throws {
        let connection = HeldConnection(holding: ["post"]), suite = "RunnerStalledLifecycle.\(UUID().uuidString)"
        let keychain = KeychainStore(service: suite)
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(pairing)
        defer { try? keychain.deleteDeviceCredential(); try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            return (200, [:], Data(#"{"hosts":[{"id":"1","name":"Mac","fingerprint":"630d cd29 66c4 3366 9112","online":true,"info":{}}]}"#.utf8))
        }
        defer { StubHTTP.handler = nil }
        let hosts = Hosts(defaults: UserDefaults(suiteName: suite)!, service: service(), keychain: keychain, connectionFactory: { _, _ in connection })
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computers.first?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        let host = try #require(hosts.computers.first)
        let first = Task { await host.post(mission: "m", text: "held", to: []) }
        for _ in 0..<200 where await connection.held.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        hosts.setActive(false)
        for _ in 0..<200 where !(await connection.stopped) { try await Task.sleep(for: .milliseconds(5)) }
        hosts.setActive(true)
        for _ in 0..<200 where await connection.starts < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connection.starts == 2)
        #expect(!(await first.value))
        let second = Task { await host.post(mission: "m", text: "held again", to: []) }
        for _ in 0..<200 where await connection.held.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let clock = ContinuousClock(), began = clock.now
        let logout = Task { await hosts.signOut() }
        for _ in 0..<200 where hosts.account.credential != nil { await Task.yield() }
        #expect(hosts.account.credential == nil)
        #expect(try keychain.deviceCredential() == nil)
        await logout.value
        #expect(began.duration(to: clock.now) < .seconds(1))
        #expect(!(await second.value))
    }
    @MainActor @Test func returningKeepsALiveConnectionAndReopensAClosedOneWithoutTheDirectory() async throws {
        let connection = HeldConnection(), suite = "RunnerForeground.\(UUID().uuidString)"
        let keychain = KeychainStore(service: suite)
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret"); try keychain.saveComputer(pairing)
        defer { try? keychain.deleteDeviceCredential(); try? keychain.deleteComputer(fingerprint: pairing.fingerprint) }
        let requests = HTTPRequestCount()
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            requests.increment()
            if requests.value > 1 { return (503, [:], Data(#"{"code":"unavailable","message":"Offline"}"#.utf8)) }
            return (200, [:], Data(#"{"hosts":[{"id":"1","name":"Mac","fingerprint":"630d cd29 66c4 3366 9112","online":true,"info":{}}]}"#.utf8))
        }
        defer { StubHTTP.handler = nil }
        let hosts = Hosts(defaults: UserDefaults(suiteName: suite)!, service: service(), keychain: keychain, connectionFactory: { _, _ in connection })
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computers.first?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        let host = try #require(hosts.computers.first)
        hosts.setActive(true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(requests.value == 1)
        #expect(await connection.starts == 1)
        #expect(!(await connection.stopped))
        #expect(host.state == .connected)
        await hosts.suspend()
        #expect(await connection.stopped)
        #expect(host.state == .disconnected)
        hosts.setActive(true)
        for _ in 0..<200 where host.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connection.starts == 2)
        #expect(host.state == .connected)
        await hosts.signOut()
    }
    @MainActor @Test func localSignOutDistinguishesAnAbsentCredentialFromFailure() throws {
        let keychain = KeychainStore(service: "RunnerSignOut.\(UUID().uuidString)")
        try keychain.saveDeviceCredential("secret")
        defer { try? keychain.deleteDeviceCredential(); try? keychain.savePendingSignOuts([]) }
        let account = AccountStore(service: service(), keychain: keychain)
        #expect(account.beginSignOut() == .signedOut("secret"))
        #expect(account.credential == nil)
        #expect(account.beginSignOut() == .signedOut(nil))
        #expect(try keychain.pendingSignOuts() == ["secret"])
        #expect(try keychain.deviceCredential() == nil)
    }

    @MainActor @Test func failedQueueRollbackProtectsActiveCredentialUntilReplacement() async throws {
        let suite = "SignOutRollback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }
        let requests = HTTPRequestCount(), enrollment = PollScenario()
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") {
                let stored = try keychain.deviceCredential()
                #expect(stored == "approved")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer active")
                requests.increment()
                return (200, [:], Data("{}".utf8))
            }
            if request.url!.path.hasSuffix("ListAccountHosts") { return (200, [:], Data("{}".utf8)) }
            return enrollment.respond(request)
        }
        defer { StubHTTP.handler = nil }
        let withoutCredential = AccountStore(service: service(), keychain: keychain)
        try keychain.saveDeviceCredential("active")
        let locked = KeychainStore(service: suite, deleteItem: { _ in errSecInteractionNotAllowed })
        let account = AccountStore(service: service(), keychain: locked, presentWebSession: false, sleep: { _ in })
        await account.signOut()
        #expect(account.credential == "active" && account.signOutMessage != nil)
        #expect(try keychain.pendingSignOuts() == ["active"])
        account.retrySignOuts()
        withoutCredential.retrySignOuts()
        let restored = Hosts(defaults: defaults, service: service(), keychain: keychain)
        restored.setActive(true)
        for _ in 0..<200 where !restored.hasLoadedDirectory { try await Task.sleep(for: .milliseconds(5)) }
        #expect(restored.hasLoadedDirectory && restored.account.credential == "active")
        await restored.suspend()
        #expect(requests.value == 0)
        try keychain.savePendingSignOuts(["older", "active"])
        account.signIn()
        for _ in 0..<200 where try keychain.pendingSignOuts() != ["older"] { try await Task.sleep(for: .milliseconds(5)) }
        #expect(account.credential == "approved" && account.signOutMessage == nil)
        #expect(try keychain.pendingSignOuts() == ["older"])
        #expect(requests.value == 1)
    }

    @MainActor @Test(arguments: ["pendingSignOuts", "device", "deviceIdentity"])
    func localSignOutKeepsComputersConsistentAcrossRetryAndRestart(_ failure: String) async throws {
        let suite = "LocalSignOut.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let identity = DeviceIdentity(clientId: "first", relayUrl: URL(string: "ws://localhost:7777/relay/client")!, account: Account(username: "first"))
        let relay = MockData.mac, direct = MockData.pc
        let keys = [MockData.macKey, MockData.pcKey].map {
            PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: $0, name: "Test", pairedAt: Date())
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            for key in keys { try? keychain.deleteComputer(fingerprint: key.fingerprint) }
        }
        try keychain.saveDeviceIdentity(identity)
        try keychain.saveDeviceCredential("active")
        for key in keys { try keychain.saveComputer(key) }

        let directory = Data(#"{"hosts":[{"id":"1","name":"Relay","fingerprint":"\#(relay.rawValue)","online":true},{"id":"2","name":"Direct","fingerprint":"\#(direct.rawValue)","online":true}]}"#.utf8)
        let requests = HTTPRequestCount(), revocations = HTTPRequestCount()
        let release = DispatchSemaphore(value: 0)
        let enrollment = PollScenario()
        StubHTTP.handler = { request in
            let path = request.url!.path
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            if path.hasSuffix("ListAccountHosts") {
                requests.increment()
                #expect(bearer == "Bearer active" || bearer == "Bearer approved")
                return (200, [:], directory)
            }
            if path.hasSuffix("SignOutClient") {
                if bearer == "Bearer older" { return (200, [:], Data("{}".utf8)) }
                #expect(bearer == "Bearer active")
                let stored = try keychain.deviceCredential()
                #expect(stored != "active")
                revocations.increment()
                if revocations.value == 1 {
                    _ = release.wait(timeout: .now() + 5)
                    return (503, [:], Data())
                }
                return (200, [:], Data("{}".utf8))
            }
            return enrollment.respond(request)
        }
        defer { release.signal(); StubHTTP.handler = nil }
        let connection = MockConnection(overview: MockData.overview(for: relay))
        let hosts = Hosts(
            defaults: defaults, service: service(), keychain: .failingOnce(service: suite, account: failure),
            connectionFactory: { info, _ in info.id == relay.rawValue ? connection : MockConnection() },
            pathUpdates: { AsyncStream { $0.finish() } }
        )
        defer { hosts.setActive(false) }
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(relay)?.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        hosts.selectSessionsHost(relay)
        let relayHost = try #require(hosts.computer(relay))
        let directHost = try #require(hosts.computer(direct))
        let endpoint = DirectEndpoint(address: "192.168.1.20")
        try hosts.applyTestRouteUpdate(for: direct, lan: endpoint)
        try hosts.setRoutePolicy(.init(disabled: [.relay]), for: direct)
        let policy = try #require(directHost.routeOverride)
        let terminal = relayHost.terminal("shell")
        terminal.attach(columns: 52, rows: 36)
        for _ in 0..<200 where !terminal.canInput {
            terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(terminal.canInput)
        let generation = hosts.networkGeneration
        hosts.recordDirectProbe(.reachable(milliseconds: 4), endpoint: endpoint, route: .lan, for: direct, generation: generation)
        hosts.path = [.settings, .settingsPage(.account)]
        hosts.presentPairing(target: direct)
        let pairing = hosts.pairingPresentation
        try keychain.savePendingSignOuts(["older"])

        if failure != "deviceIdentity" {
            await hosts.signOut()
            hosts.handleCredentialChanged()
            #expect(hosts.account.signOutMessage == "Couldn’t remove the device credential. Try signing out again.")
            #expect(hosts.account.message == nil && !hosts.account.showingSignIn)
            #expect(hosts.account.credential == "active" && hosts.account.identity == identity && hosts.account.account == identity.account)
            #expect(try keychain.deviceCredential() == "active" && keychain.deviceIdentity() == identity)
            #expect(try keychain.pendingSignOuts() == ["older"])
            #expect(hosts.hasLoadedDirectory && hosts.isDirectoryPollingActive)
            #expect(hosts.sessionsHost == relay && hosts.openSessionsHost == relay)
            #expect(hosts.path == [.settings, .settingsPage(.account)] && hosts.pairingPresentation == pairing)
            #expect(hosts.networkGeneration == generation)
            #expect(hosts.directReachability(for: direct, route: .lan)?.state == .result(.reachable(milliseconds: 4)))
            await hosts.refreshComputers()
            #expect(requests.value == 2)
            #expect(hosts.computer(relay) === relayHost && hosts.computer(direct) === directHost)
            #expect(hosts.canAct(on: relay) && !directHost.isRunning)
            #expect(relayHost.terminal("shell") === terminal && terminal.canInput)
            terminal.send(Array("ok".utf8), allowed: true)
            await connection.expectInputs(["ok"], from: terminal)
            let restored = Hosts(defaults: defaults, service: service(), keychain: keychain, connectionFactory: { _, _ in MockConnection() })
            #expect(restored.account.credential == "active" && restored.account.identity == identity)
            #expect(restored.sessionsHost == relay && restored.openSessionsHost == relay && restored.isPaired(relay))
            #expect(restored.computer(direct)?.lanEndpoint == endpoint && restored.computer(direct)?.routeOverride == policy)
            #expect(revocations.value == 0)
        }

        let logout = Task { await hosts.signOut() }
        for _ in 0..<200 where revocations.value == 0 || directHost.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(revocations.value == 1)
        #expect(hosts.account.credential == nil && hosts.account.account == nil && hosts.account.identity == nil)
        #expect(hosts.account.signOutMessage == nil && !hosts.isDirectoryPollingActive)
        #expect(try keychain.deviceCredential() == nil)
        #expect(try keychain.deviceIdentity() == (failure == "deviceIdentity" ? identity : nil))
        #expect(try keychain.pendingSignOuts() == ["older", "active"])
        #expect(hosts.path == [.settings] && hosts.pairingPresentation == nil)
        #expect(hosts.computer(relay) == nil && !terminal.isAttached && !relayHost.isRunning)
        #expect(hosts.openSessionsHost == direct && hosts.canAct(on: direct))
        #expect(hosts.effectiveRoutes(for: direct) == [.lan] && directHost.computer.relayHostID == nil)
        #expect(directHost.lanEndpoint == endpoint && directHost.routeOverride == policy)
        for key in keys { #expect(try keychain.computer(fingerprint: key.fingerprint) == key) }
        release.signal()
        await logout.value
        #expect(try keychain.pendingSignOuts() == ["older", "active"])
        await hosts.suspend()

        let account = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { _ in })
        let restarted = Hosts(defaults: defaults, account: account, connectionFactory: { _, _ in MockConnection() })
        defer { restarted.setActive(false) }
        #expect(account.credential == nil && account.identity == nil && account.account == nil)
        #expect(restarted.computer(relay) == nil && restarted.openSessionsHost == direct)
        #expect(restarted.computer(direct)?.lanEndpoint == endpoint && restarted.computer(direct)?.routeOverride == policy)
        restarted.setActive(true)
        for _ in 0..<200 where try !keychain.pendingSignOuts().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try keychain.pendingSignOuts().isEmpty)
        #expect(revocations.value == 2)
        account.signIn()
        for _ in 0..<200 where account.credential == nil { try await Task.sleep(for: .milliseconds(5)) }
        restarted.handleCredentialChanged()
        for _ in 0..<200 where !restarted.hasLoadedDirectory { try await Task.sleep(for: .milliseconds(5)) }
        #expect(account.credential == "approved" && account.account?.username == "demo")
        #expect(try keychain.deviceIdentity() == account.identity && keychain.deviceCredential() == "approved")
        #expect(restarted.isPaired(relay) && restarted.effectiveRoutes(for: direct) == [.lan])
        await restarted.suspend()
    }
    enum AccountLoss: CaseIterable, Sendable {
        case observed, directoryRejected, signedOut, pairingRejected
    }

    @MainActor @Test(arguments: AccountLoss.allCases, [MockData.mac, MockData.pc, MockData.mini])
    func accountLossKeepsPairedDirectComputers(_ cause: AccountLoss, _ selected: HostID) async throws {
        let suite = "AccountLoss.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let local = LocalComputerStore.testIsolated(for: defaults)
        let mixed = MockData.mac, relay = MockData.pc, off = MockData.mini, direct = MockData.studio
        let keys = [MockData.macKey, MockData.pcKey, MockData.miniKey, MockData.studioKey].map {
            PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: $0, name: "Test", pairedAt: Date())
        }
        let pending = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: Data(0..<32), name: "Pending", pairedAt: Date())
        let unpaired = HostID(rawValue: pending.fingerprint)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            for key in keys + [pending] { try? keychain.deleteComputer(fingerprint: key.fingerprint) }
        }
        try keychain.saveDeviceCredential("active")
        for key in keys { try keychain.saveComputer(key) }
        defaults.set(selected.rawValue, forKey: "sessionsComputer.v1")
        var saved = LocalComputerDirectory()
        saved.upsert(fingerprint: direct.rawValue, name: "Direct", info: .init(), relay: nil,
                     tailscale: .init(endpoint: .init(address: "100.64.0.10")), pairedAt: Date(), lastSeenAt: nil)
        try local.save(saved)

        let directory = Data(#"""
        {"hosts":[
            {"id":"1","name":"Mixed","fingerprint":"\#(mixed.rawValue)","online":true,"connectedAt":"2026-12-15T01:00:00Z"},
            {"id":"2","name":"Relay","fingerprint":"\#(relay.rawValue)","online":true},
            {"id":"3","name":"Off","fingerprint":"\#(off.rawValue)","online":true},
            {"id":"4","name":"Pending","fingerprint":"\#(unpaired.rawValue)","online":true},
            {"id":"5","name":"Old","fingerprint":"\#(mixed.rawValue)"}
        ]}
        """#.utf8)
        let requests = HTTPRequestCount()
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            requests.increment()
            switch requests.value {
            case 1: return (200, [:], directory)
            case 2: return (503, [:], Data(#"{"code":"unavailable","message":"Offline"}"#.utf8))
            default: return (401, [:], Data(#"{"code":"unauthenticated","message":"Removed"}"#.utf8))
            }
        }
        defer { StubHTTP.handler = nil }
        let mixedClient = MockConnection(), relayClient = MockConnection(), pairing = MockConnection(connects: false)
        let hosts = Hosts(defaults: defaults, service: service(), keychain: keychain, connectionFactory: { info, _ in
            switch info.id {
            case mixed.rawValue: mixedClient
            case relay.rawValue: relayClient
            case unpaired.rawValue: pairing
            default: MockConnection()
            }
        }, pathUpdates: { AsyncStream { $0.finish() } })
        defer { hosts.setActive(false) }
        hosts.setActive(true)
        for _ in 0..<200 where !hosts.hasLoadedDirectory || !hosts.canAct(on: selected) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hosts.computers.count == 5 && hosts.openSessionsHost == selected && hosts.canAct(on: selected))
        let mixedStore = try #require(hosts.computer(mixed))
        let relayStore = try #require(hosts.computer(relay))
        let directStore = try #require(hosts.computer(direct))
        let offStore = try #require(hosts.computer(off))
        try #require(mixedStore.computer.relayHostAliases == ["5"] && mixedStore.computer.online)
        try #require(directStore.computer.relayHostID == nil && !hosts.isPaired(unpaired))
        try hosts.applyTestRouteUpdate(
            for: mixed,
            lan: DirectEndpoint(address: "192.168.1.10", port: 41923),
            tailscale: DirectEndpoint(address: "100.64.0.20", port: 41924)
        )
        try hosts.setRoutePolicy(.init(useDefault: false, order: [.tailscale, .relay, .lan], disabled: [.lan]), for: mixed)
        try hosts.applyTestRouteUpdate(for: off, lan: DirectEndpoint(address: "192.168.1.11"))
        try hosts.setRoutePolicy(.init(disabled: [.lan, .relay]), for: off)
        await offStore.waitForStop()
        let before = hosts.localDirectory
        await hosts.refreshComputers()
        try #require(hosts.directoryError != nil && hosts.hasLoadedDirectory && hosts.isDirectoryPollingActive)
        try #require(hosts.account.credential == "active" && hosts.openSessionsHost == selected)
        let validPath: [AppDestination] = [.settings, .settingsPage(.computers), .host(mixed)]
        hosts.path = validPath + [.route(mixed, .relay)]
        hosts.presentPinPairing(target: unpaired)
        let presentation = hosts.pairingPresentation
        await hosts.pair(pin: MockConnection.pairingPin, for: unpaired)
        for _ in 0..<200 where !(await pairing.hasClient) { try await Task.sleep(for: .milliseconds(5)) }
        let lateResult = try #require(await pairing.deliver)
        let changes = await mixedClient.policyChanges
        try #require(hosts.activePairingRunning)
        #expect(hosts.computers.filter(\.isRunning).count == (selected == off ? 0 : 1))

        switch cause {
        case .observed:
            hosts.account.clearInvalidCredential()
            hosts.handleCredentialChanged()
        case .directoryRejected:
            await hosts.refreshComputers()
        case .signedOut:
            await hosts.signOut()
        case .pairingRejected:
            await pairing.state(.signedOut)
        }
        for _ in 0..<200 where await pairing.hasClient { try await Task.sleep(for: .milliseconds(5)) }
        await relayStore.waitForStop()
        #expect(!hosts.activePairingRunning && hosts.activePairingHost == nil)
        #expect(!(await pairing.hasClient))
        #expect(!relayStore.isRunning && relayStore.overview == nil)
        #expect(!(await relayClient.hasClient))
        await lateResult(.paired(pending, nil))
        await lateResult(.state(.connected))
        #expect(try keychain.computer(fingerprint: pending.fingerprint) == nil)
        #expect(hosts.account.credential == nil && !hosts.isDirectoryPollingActive)
        #expect(!hosts.hasLoadedDirectory && hosts.directoryError == nil && hosts.leftAccountHostIDs.isEmpty)
        #expect(hosts.account.showingSignIn == (cause == .directoryRejected))
        #expect(hosts.account.message == (cause == .directoryRejected ? ConnectionState.signedOut.message : nil))
        #expect(hosts.pairingPresentation == (cause == .observed || cause == .pairingRejected ? presentation : nil))
        #expect(hosts.pairingAttempt == (cause == .pairingRejected ? .failed(.notSignedIn) : .idle))
        #expect(hosts.path == validPath)
        #expect(hosts.computers.map(\.computer.id) == [mixed.rawValue, off.rawValue, direct.rawValue])
        #expect(hosts.computer(mixed) === mixedStore && hosts.computer(off) === offStore && hosts.computer(direct) === directStore)
        #expect(hosts.sessionsHost == (selected == relay ? nil : selected))
        #expect(hosts.openSessionsHost == (selected == relay ? mixed : selected))
        let persisted = try local.load()
        for key in keys { #expect(try keychain.computer(fingerprint: key.fingerprint) == key) }
        for store in hosts.computers {
            let id = store.computer.id
            let entry = try #require(before.computers[id])
            #expect(store.computer.relayHostID == nil && store.computer.relayHostAliases.isEmpty)
            #expect(!store.computer.online && store.computer.connectedAt == nil)
            #expect(store.lanEndpoint == entry.lan?.endpoint && store.tailscaleEndpoint == entry.tailscale?.endpoint)
            #expect(store.routeOverride == entry.routeOverride)
            #expect(persisted.computers[id]?.lan == entry.lan && persisted.computers[id]?.tailscale == entry.tailscale)
            #expect(persisted.computers[id]?.routeOverride == entry.routeOverride)
        }
        #expect(hosts.effectiveRoutes(for: mixed) == [.tailscale] && hosts.effectiveRoutes(for: direct) == [.tailscale])
        #expect(hosts.routesTurnedOff(for: off) && hosts.dialPlan(for: off.rawValue).targets.isEmpty && !offStore.isRunning)
        if selected == mixed {
            for _ in 0..<200 where await mixedClient.policyChanges == changes { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await mixedClient.policyChanges > changes)
        }
        if selected != off {
            for _ in 0..<200 where !hosts.canAct(on: mixed) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(hosts.canAct(on: mixed))
        }
        #expect(hosts.computers.filter(\.isRunning).count == (selected == off ? 0 : 1))
        await hosts.suspend()
        hosts.setActive(true)
        if selected != off {
            for _ in 0..<200 where !hosts.canAct(on: mixed) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(hosts.canAct(on: mixed))
        }
        #expect(hosts.openSessionsHost == (selected == off ? off : mixed))
        #expect(!hosts.isDirectoryPollingActive && !offStore.isRunning && !directStore.isRunning)
        await hosts.suspend()
    }

    @MainActor @Test func signedOutDuringRepairPreservesRevokedComputerAndRetry() async throws {
        let id = MockData.mac
        let client = MockConnection(connects: false)
        let account = try MockAccount([.init(id: id, name: "Mac")], connection: { _ in client })
        defer { account.finish() }
        let hosts = account.hosts
        hosts.setActive(true)
        for _ in 0..<200 where !(await client.hasClient) { try await Task.sleep(for: .milliseconds(5)) }
        let revoked = try #require(hosts.computer(id))
        try hosts.applyTestRouteUpdate(for: id, lan: DirectEndpoint(address: "192.168.1.20"))
        await client.state(.unknownDevice)
        let destination = AppDestination.terminal(SessionID(host: id, local: "shell"))
        hosts.path = [destination]
        hosts.presentPinPairing(target: id)
        await hosts.pair(pin: MockConnection.pairingPin, for: id)
        for _ in 0..<200 where await client.lastPairMode != .pin { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hosts.activePairingRunning)
        await client.state(.signedOut)
        #expect(hosts.pairingAttempt == .failed(.notSignedIn) && hosts.pairingPresentation?.targetHost == id)
        #expect(hosts.computer(id) === revoked && revoked.state == .unknownDevice)
        #expect(hosts.path == [destination] && hosts.openSessionsHost == id)
        hosts.dismissPairing()
        #expect(hosts.pairingAttempt == .idle && hosts.pairingPresentation == nil)
        #expect(hosts.path == [destination] && !revoked.isRunning)
        await hosts.suspend()
    }

    enum AccountChange: CaseIterable, Sendable {
        case signInFromDirect, replacementBeforePairingSuccess, replacementBeforePairingRejection
    }

    @MainActor @Test(arguments: AccountChange.allCases)
    func staleResultsCannotReplaceNewAccount(_ change: AccountChange) async throws {
        let suite = "NewAccount.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let mixed = MockData.mac, pending = MockData.pc
        let key = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Mac", pairedAt: Date())
        let pendingKey = PairedComputer(privateKey: Data(repeating: 2, count: 32), publicKey: MockData.pcKey, name: "PC", pairedAt: Date())
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: mixed.rawValue)
            try? keychain.deleteComputer(fingerprint: pending.rawValue)
        }
        try keychain.saveDeviceCredential("old")
        try keychain.saveComputer(key)
        let requests = HTTPRequestCount(), release = DispatchSemaphore(value: 0)
        let enrollment = PollScenario()
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            guard request.url!.path.hasSuffix("ListAccountHosts") else { return enrollment.respond(request) }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer approved" {
                return (200, [:], Data(#"{"hosts":[{"id":"7","name":"New","fingerprint":"\#(mixed.rawValue)","online":true}]}"#.utf8))
            }
            requests.increment()
            if requests.value > 1 { _ = release.wait(timeout: .now() + 5) }
            return (200, [:], Data(#"{"hosts":[{"id":"1","name":"Old","fingerprint":"\#(mixed.rawValue)","online":true},{"id":"2","name":"Pending","fingerprint":"\#(pending.rawValue)","online":true}]}"#.utf8))
        }
        defer { release.signal(); StubHTTP.handler = nil }
        let account = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { _ in })
        let original = MockConnection(), replacement = MockConnection(), pairing = MockConnection(connects: false)
        let hosts = Hosts(defaults: defaults, account: account, connectionFactory: { info, credential in
            if info.id == pending.rawValue { return pairing }
            return credential == "old" ? original : replacement
        }, pathUpdates: { AsyncStream { $0.finish() } })
        defer { hosts.setActive(false) }
        hosts.setActive(true)
        for _ in 0..<200 where !hosts.canAct(on: mixed) { try await Task.sleep(for: .milliseconds(5)) }
        let old = try #require(hosts.computer(mixed))
        try hosts.applyTestRouteUpdate(for: mixed, lan: DirectEndpoint(address: "192.168.1.30"))
        await original.event(.route(.lan, old.lanEndpoint))
        await hosts.pair(pin: MockConnection.pairingPin, for: pending)
        for _ in 0..<200 where !(await pairing.hasClient) { try await Task.sleep(for: .milliseconds(5)) }
        let lateResult = try #require(await pairing.deliver)

        let stopGate = AsyncGate()
        var signOut: Task<Void, Never>?
        if change == .signInFromDirect {
            await pairing.holdStop(until: stopGate)
            let stale = Task { await hosts.refreshComputers() }
            for _ in 0..<200 where requests.value < 2 { try await Task.sleep(for: .milliseconds(5)) }
            try #require(requests.value == 2)
            signOut = Task { await hosts.signOut() }
            for _ in 0..<200 where await pairing.hasClient { try await Task.sleep(for: .milliseconds(5)) }
            try #require(account.credential == nil)
            release.signal()
            await stale.value
            try #require(!hosts.hasLoadedDirectory && hosts.computer(pending) == nil)
            #expect(old.activeRoute == .lan && old.isRunning && old.computer.relayHostID == nil)
        }

        account.signIn()
        for _ in 0..<200 where account.credential != "approved" { try await Task.sleep(for: .milliseconds(5)) }
        try #require(account.credential == "approved")
        // The credential has changed, but SwiftUI may not have run its observer yet.
        if change == .replacementBeforePairingSuccess {
            await lateResult(.paired(pendingKey, nil))
            await lateResult(.state(.connected))
        } else {
            await lateResult(.state(.signedOut))
        }
        hosts.handleCredentialChanged()
        try #require(account.credential == "approved")
        for _ in 0..<200 where !hosts.hasLoadedDirectory || !hosts.canAct(on: mixed) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hosts.hasLoadedDirectory && hosts.canAct(on: mixed))
        await stopGate.release()
        await signOut?.value
        for _ in 0..<200 where try !keychain.pendingSignOuts().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try keychain.pendingSignOuts().isEmpty)
        let current = try #require(hosts.computer(mixed))
        #expect(current.computer.relayHostID == "7" && current.computer.name == "New")
        #expect(hosts.computer(pending) == nil && !hosts.activePairingRunning)
        #expect(hosts.pairingAttempt == .idle)
        #expect(try keychain.computer(fingerprint: pending.rawValue) == nil)
        #expect(hosts.isDirectoryPollingActive && hosts.canAct(on: mixed))
        #expect(hosts.effectiveRoutes(for: mixed) == [.lan, .relay])
        if change == .signInFromDirect {
            #expect(current === old && current.activeRoute == .lan)
        } else {
            #expect(current !== old && !old.isRunning)
            #expect(!(await original.hasClient))
        }
        await hosts.suspend()
    }

    @MainActor @Test func signInShowsItsCodeCancelsReopensDeniesAndApproves() async throws {
        let enrollment = Data(#"{"deviceCode":"code","userCode":"BCDF-GHJK","verificationUri":"http://localhost:7777/add","verificationUriComplete":"http://localhost:7777/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8)
        let poll = PollResponse()
        StubHTTP.handler = { request in
            if request.url!.path.hasSuffix("StartEnrollment") { return (200, [:], enrollment) }
            if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
            return (200, [:], poll.body)
        }
        defer { StubHTTP.handler = nil }
        let keychain = KeychainStore(service: "RunnerAccountTests.\(UUID().uuidString)")
        defer { try? keychain.deleteDeviceCredential(); try? keychain.savePendingSignOuts([]) }
        let waiting = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        for _ in 0..<2 {
            waiting.signIn()
            for _ in 0..<200 where waiting.enrollment == nil { try await Task.sleep(for: .milliseconds(5)) }
            #expect(waiting.enrollment?.userCode == "BCDF-GHJK" && waiting.showingSignIn)
            waiting.openPage()
            #expect(waiting.message == nil && waiting.enrollment != nil, "the same page opens again from the code screen")
            waiting.cancel()
            #expect(waiting.enrollment == nil && !waiting.showingSignIn && waiting.credential == nil)
        }
        let denied = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { _ in })
        poll.set(Data(#"{"state":"ENROLLMENT_STATE_DENIED"}"#.utf8))
        denied.signIn()
        for _ in 0..<200 where denied.message == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(denied.message?.contains("denied") == true && denied.enrollment == nil && denied.credential == nil && denied.showingSignIn)
        let approved = AccountStore(service: service(), keychain: keychain, presentWebSession: false, sleep: { _ in })
        poll.set(Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000001","credential":"approved","relayUrl":"ws://localhost:7777/phone/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
        approved.signIn()
        for _ in 0..<200 where approved.credential == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(approved.credential == "approved" && !approved.showingSignIn && approved.enrollment == nil)
        #expect(approved.account?.displayName == "Demo" && approved.account?.username == "demo")
        await approved.signOut()
        #expect(approved.credential == nil && approved.account == nil)
    }
}

private actor PollDelays {
    var values: [Double] = []
    func record(_ value: Double) { values.append(value) }
}
private final class PollScenario: @unchecked Sendable {
    private let lock = NSLock()
    private var polls = 0
    private let relayURL: String
    init(relayURL: String = "ws://localhost:7777/phone/client") { self.relayURL = relayURL }
    func respond(_ request: URLRequest) -> (Int, [String: String], Data) {
        if request.url!.path.hasSuffix("StartEnrollment") {
            return (200, [:], Data(#"{"deviceCode":"code","userCode":"BCDF-GHJK","verificationUri":"http://localhost:7777/add","verificationUriComplete":"http://localhost:7777/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
        }
        lock.lock(); polls += 1; let count = polls; lock.unlock()
        if count == 1 { return (429, ["Retry-After": "7"], Data(#"{"code":"resource_exhausted","message":"slow down"}"#.utf8)) }
        if count == 2 { return (200, [:], Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8)) }
        if request.url!.path.hasSuffix("SignOutClient") { return (200, [:], Data("{}".utf8)) }
        return (200, [:], Data("{\"state\":\"ENROLLMENT_STATE_APPROVED\",\"clientId\":\"108000000000000001\",\"credential\":\"approved\",\"relayUrl\":\"\(relayURL)\",\"account\":{\"username\":\"demo\",\"displayName\":\"Demo\"}}".utf8))
    }
}

private final class PollResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8)
    func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
    var body: Data { lock.lock(); defer { lock.unlock() }; return data }
}

private final class DirectoryStubState: @unchecked Sendable {
    private let lock = NSLock()
    private var isFailing: Bool
    init(failing: Bool) { self.isFailing = failing }
    var failing: Bool { lock.lock(); defer { lock.unlock() }; return isFailing }
    func setFailing(_ value: Bool) { lock.lock(); isFailing = value; lock.unlock() }
}

private final class HTTPRequestCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class RevocationTraffic: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (revocations: 0, stopped: 0, directories: 0, enrollments: 0, signInOverlapped: false, revokedActiveCredential: false)
    private var snapshot: (revocations: Int, stopped: Int, directories: Int, enrollments: Int, signInOverlapped: Bool, revokedActiveCredential: Bool) {
        lock.lock(); defer { lock.unlock() }; return counts
    }
    var revocations: Int { snapshot.revocations }
    var stopped: Int { snapshot.stopped }
    var directories: Int { snapshot.directories }
    var enrollments: Int { snapshot.enrollments }
    var signInOverlapped: Bool { snapshot.signInOverlapped }
    var revokedActiveCredential: Bool { snapshot.revokedActiveCredential }
    func respond(_ request: URLRequest) -> Data? {
        lock.lock(); defer { lock.unlock() }
        if request.url!.path.hasSuffix("SignOutClient") {
            counts.revocations += 1
            counts.revokedActiveCredential = counts.revokedActiveCredential || request.value(forHTTPHeaderField: "Authorization") == "Bearer active"
            return nil
        }
        if request.url!.path.hasSuffix("ListAccountHosts") {
            counts.directories += 1
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer active")
            return Data("{}".utf8)
        }
        if request.url!.path.hasSuffix("StartEnrollment") {
            counts.enrollments += 1
            counts.signInOverlapped = counts.revocations != counts.stopped
            return Data(#"{"deviceCode":"code","userCode":"BCDF-GHJK","verificationUri":"http://localhost:7777/add","verificationUriComplete":"http://localhost:7777/add?code=BCDF-GHJK","expiresIn":600,"interval":5}"#.utf8)
        }
        return Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8)
    }
    func stop() { lock.lock(); counts.stopped += 1; lock.unlock() }
}

private final class HeldSignOutHTTP: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var traffic: RevocationTraffic?
    private var held: RevocationTraffic?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let traffic = Self.traffic else { return }
        guard let data = traffic.respond(request) else { held = traffic; return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { held?.stop(); held = nil }
}
