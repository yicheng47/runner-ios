import Foundation
import os

protocol ChannelRoute: Sendable {
    func open() async throws
    func send(_ frame: Data) async throws
    func receive() async throws -> Data
    func sendPing() async -> Bool
    func close() async
    func closeCleanly() async
    func shutdown() async
}

extension ChannelRoute {
    func closeCleanly() async { await close() }
    func shutdown() async { await close() }
}

enum ConnectionState: Equatable, Sendable {
    case disconnected, connecting, connected, reconnecting, paused, localNetworkDenied, offline, unknownDevice, noPin, pinLocked, wrongPin, busy, badHandshake, keyMismatch, unsupportedVersion, signedOut, notFound, tooManyChannels
    var message: String {
        switch self {
        case .connected: AppLocale.string("Connected")
        case .connecting: AppLocale.string("Connecting…")
        case .reconnecting: AppLocale.string("Reconnecting")
        case .paused: AppLocale.string("Remote access is paused on this computer.")
        case .localNetworkDenied: AppLocale.string("Local network access is off for Runner. Allow it in iOS Settings to connect over Wi-Fi.")
        case .offline, .disconnected: AppLocale.string("Can’t reach the computer")
        case .unknownDevice: AppLocale.string("This computer no longer recognizes this iPhone")
        case .noPin: AppLocale.string("Pairing isn’t active on this computer.")
        case .pinLocked: AppLocale.string("Pairing is locked on this computer.")
        case .wrongPin: AppLocale.string("Pairing credentials were rejected.")
        case .busy: AppLocale.string("This computer is busy. Try again.")
        case .badHandshake: AppLocale.string("The encrypted connection couldn’t be verified. Check the computer’s fingerprint.")
        case .keyMismatch: AppLocale.string("This computer’s identity didn’t match.")
        case .unsupportedVersion: AppLocale.string("Update Runner on this computer to connect.")
        case .signedOut: AppLocale.string("This iPhone was removed from the account. Sign in again.")
        case .notFound: AppLocale.string("This computer is no longer on the account.")
        case .tooManyChannels: AppLocale.string("The account’s 32 connections are in use. Close another connection and try again.")
        }
    }
    var retries: Bool { self == .reconnecting || self == .busy || self == .tooManyChannels }
    var isTerminalError: Bool {
        switch self {
        case .unknownDevice, .badHandshake, .keyMismatch, .unsupportedVersion, .signedOut, .notFound, .noPin, .pinLocked, .wrongPin: true
        default: false
        }
    }
}
struct RouteFailure: Error, LocalizedError, Sendable {
    var state: ConnectionState
    var retryAfter: Double?
    var errorDescription: String? { state.message }
    static func http(_ status: Int, retryAfter: String? = nil) -> Self {
        Self(state: status == 401 ? .signedOut : status == 403 ? .badHandshake : status == 404 ? .notFound : .reconnecting,
             retryAfter: AccountService.retryAfter(retryAfter))
    }
    static func close(_ code: Int) -> Self {
        Self(state: [4401: .signedOut, 4404: .notFound, 4409: .offline, 4426: .unsupportedVersion, 4429: .tooManyChannels][code] ?? .reconnecting)
    }
}

actor RelayRoute: ChannelRoute {
    private let url: URL
    private let host: String
    private let credential: String
    private let observer = SocketObserver()
    private let transport = SessionTransport()
    private var active: (socket: URLSessionWebSocketTask, record: SocketRecord)?
    private var pendingReceive: Task<Result<URLSessionWebSocketTask.Message, Error>, Never>?
    private var lastPingRtt: TimeInterval?
    private var inFlightClose: Task<Void, Never>?
    private(set) var sessionGeneration = 0
    var hasActiveSession: Bool { transport.hasSession }
    init(url: URL, host: String, credential: String) { self.url = url; self.host = host; self.credential = credential }
    func request() -> URLRequest {
        var url = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if url.scheme == "http" { url.scheme = "ws" }
        else if url.scheme == "https" { url.scheme = "wss" }
        url.queryItems = (url.queryItems ?? []) + [URLQueryItem(name: "host", value: host)]
        var request = URLRequest(url: url.url!); request.timeoutInterval = 20
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("runner-client.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        return request
    }
    func open() async throws {
        closeActiveSocket()
        lastPingRtt = nil
        let session = ensureSession()
        let socket = session.webSocketTask(with: request()); socket.maximumMessageSize = 65_536
        let record = SocketRecord()
        observer.register(record, for: socket)
        active = (socket, record)
        socket.resume()
        do {
            try await record.waitForOpen {
                socket.cancel(with: .goingAway, reason: nil)
                record.cancelLocally()
            }
            // Start an initial receive immediately after 101 so CFNetwork drains early server close frames
            // even while the caller is still handshaking / calling send() before receive().
            if active?.socket === socket {
                pendingReceive = Task {
                    do { return .success(try await socket.receive()) }
                    catch { return .failure(error) }
                }
            }
        } catch {
            if active?.socket === socket {
                active = nil
                observer.unregister(socket)
            }
            throw error
        }
    }
    func send(_ frame: Data) async throws {
        guard let current = active else { throw RouteFailure(state: .disconnected) }
        do { try await current.socket.send(.data(frame)) } catch { throw await failure(current.socket, record: current.record) }
    }
    func receive() async throws -> Data {
        guard let current = active else { throw RouteFailure(state: .disconnected) }
        do {
            let frame: URLSessionWebSocketTask.Message
            if let preflight = pendingReceive {
                pendingReceive = nil
                frame = try await preflight.value.get()
            } else {
                frame = try await current.socket.receive()
            }
            guard case .data(let data) = frame, data.count <= 65_536 else { throw RouteFailure(state: .badHandshake) }
            return data
        } catch let error as RouteFailure { throw error }
        catch { throw await failure(current.socket, record: current.record) }
    }
    private func failure(_ socket: URLSessionWebSocketTask, record: SocketRecord) async -> RouteFailure {
        await record.waitForTermination()
        return record.resolveFailure(response: socket.response, closeCode: socket.closeCode.rawValue)
    }
    func sendPing() async -> Bool {
        guard let socket = active?.socket else { return false }
        let began = ContinuousClock.now
        let ok: Bool = await withCheckedContinuation { continuation in
            // URLSession can call the pong handler more than once (pong, then an error on close).
            let resumed = OSAllocatedUnfairLock(initialState: false)
            socket.sendPing { error in
                guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(returning: error == nil)
            }
        }
        if ok {
            let elapsed = began.duration(to: .now).components
            lastPingRtt = max(0, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
        }
        return ok
    }

    func close() async {
        closeActiveSocket()
    }

    func closeCleanly() async {
        if let existing = inFlightClose {
            await existing.value
            return
        }
        pendingReceive?.cancel()
        pendingReceive = nil
        guard let current = active else { return }
        active = nil
        let rtt = lastPingRtt
        let observer = self.observer
        let task = Task {
            let startedAt = ContinuousClock.now
            current.socket.cancel(with: .normalClosure, reason: nil)
            await current.record.waitForTermination()
            current.record.cancelLocally()
            observer.unregister(current.socket)
            // URLSessionWebSocketTask.cancel triggers didClose/didComplete locally before the Relay
            // server finishes delivering CHANNEL_CLOSE to runnerd and parking streams in LingerStore.
            let settle = min(1.2, max(0.50, (rtt ?? 0.15) * 2.5 + 0.25))
            let elapsed = startedAt.duration(to: .now).components
            let elapsedSec = max(0, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            let remaining = settle - elapsedSec
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
        }
        inFlightClose = task
        await task.value
        if inFlightClose == task { inFlightClose = nil }
    }

    func shutdown() async {
        closeActiveSocket()
        transport.invalidate()
    }

    private func ensureSession() -> URLSession {
        if let existing = transport.session { return existing }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCache = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "RelayRoute.delegate"
        let created = URLSession(configuration: config, delegate: observer, delegateQueue: queue)
        transport.session = created
        sessionGeneration += 1
        return created
    }

    private func closeActiveSocket() {
        inFlightClose?.cancel()
        inFlightClose = nil
        pendingReceive?.cancel()
        pendingReceive = nil
        guard let current = active else { return }
        active = nil
        current.record.cancelLocally()
        observer.unregister(current.socket)
        current.socket.cancel(with: .goingAway, reason: nil)
    }

    static func probeReachability(
        url: URL,
        hostID: String,
        credential: String,
        pairing: PairedComputer? = nil,
        timeout: Double = 6
    ) async -> DirectProbeResult {
        let route = RelayRoute(url: url, host: hostID, credential: credential)
        let start = ContinuousClock.now
        let deadlineTask = Task {
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            await route.close()
        }
        defer {
            deadlineTask.cancel()
        }
        do {
            try await route.open()
            if let pairing {
                var (channel, first) = try SecureChannel.connect(privateKey: pairing.privateKey, hostKey: pairing.publicKey)
                try await route.send(first)
                let reply = try await route.receive()
                let event = try channel.receive(reply)
                guard case .connected = event else {
                    await route.shutdown()
                    return .identityMismatch
                }
                let hello = try JSONEncoder().encode(Companion.ClientMessage.hello(.ios()))
                try channel.queue(hello)
                while let frame = try channel.nextFrame() {
                    try await route.send(frame)
                }
                var welcomed = false
                while !welcomed {
                    let next = try await route.receive()
                    let decoded = try channel.receive(next)
                    if case .message(let received) = decoded, let received {
                        let hostMessage = try JSONDecoder().decode(Companion.HostMessage.self, from: received.data)
                        if case .welcome(let welcome) = hostMessage, welcome.version == 1 {
                            welcomed = true
                        }
                    }
                }
            }
            let ms = HostClient.milliseconds(from: start, to: .now)
            await route.closeCleanly()
            await route.shutdown()
            return .reachable(milliseconds: ms)
        } catch let reject as ChannelReject {
            await route.shutdown()
            return .fromChannelReject(reject)
        } catch let failure as RouteFailure {
            await route.shutdown()
            switch failure.state {
            case .offline:
                return .unreachable(AppLocale.string("Computer is offline on Runner relay."))
            case .signedOut:
                return .unreachable(AppLocale.string("Sign in to your Runner account to use Runner relay."))
            case .notFound:
                return .unreachable(AppLocale.string("This computer is no longer on this Runner account."))
            case .tooManyChannels:
                return .unreachable(ConnectionState.tooManyChannels.message)
            default:
                let elapsed = HostClient.milliseconds(from: start, to: .now)
                if elapsed >= Int(timeout * 900) {
                    let seconds = Int(timeout)
                    return .timedOut(AppLocale.string("Timed out reaching Runner relay after \(seconds) s."))
                }
                return .unreachable(AppLocale.string("Couldn’t reach this computer over Runner relay."))
            }
        } catch {
            await route.shutdown()
            let elapsed = HostClient.milliseconds(from: start, to: .now)
            if elapsed >= Int(timeout * 900) {
                let seconds = Int(timeout)
                return .timedOut(AppLocale.string("Timed out reaching Runner relay after \(seconds) s."))
            }
            return .unreachable(AppLocale.string("Couldn’t reach this computer over Runner relay."))
        }
    }
}

private final class SessionTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: URLSession?
    var hasSession: Bool {
        lock.withLock { storage != nil }
    }
    var session: URLSession? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    func invalidate() {
        let existing = lock.withLock {
            let value = storage
            storage = nil
            return value
        }
        existing?.invalidateAndCancel()
    }
    deinit {
        storage?.invalidateAndCancel()
    }
}

private final class SocketObserver: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ObjectIdentifier: SocketRecord] = [:]

    func register(_ record: SocketRecord, for task: URLSessionTask) {
        lock.withLock { records[ObjectIdentifier(task)] = record }
    }

    func unregister(_ task: URLSessionTask) {
        lock.withLock { _ = records.removeValue(forKey: ObjectIdentifier(task)) }
    }

    private func record(for task: URLSessionTask, remove: Bool = false) -> SocketRecord? {
        lock.withLock {
            let id = ObjectIdentifier(task)
            return remove ? records.removeValue(forKey: id) : records[id]
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        record(for: webSocketTask)?.didOpen()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        record(for: webSocketTask)?.didClose(code: closeCode.rawValue)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        record(for: task, remove: true)?.didComplete(response: task.response as? HTTPURLResponse)
    }
}

private final class SocketRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var httpResponse: HTTPURLResponse?
    private var recordedCloseCode: Int?
    private var completed = false
    private var localClose = false
    private var openWaiter: CheckedContinuation<Void, Error>?
    private var terminationWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func didOpen() {
        let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
            opened = true
            let current = openWaiter
            openWaiter = nil
            return current
        }
        waiter?.resume(returning: ())
    }

    func didClose(code: Int) {
        let (openWaiter, waiters, resolved) = lock.withLock {
            if code != 0 { recordedCloseCode = code }
            let open = self.openWaiter
            self.openWaiter = nil
            let pending = Array(terminationWaiters.values)
            terminationWaiters.removeAll()
            return (open, pending, resolveLocked(response: nil, closeCode: code))
        }
        openWaiter?.resume(throwing: resolved)
        for waiter in waiters { waiter.resume() }
    }

    func didComplete(response: HTTPURLResponse?) {
        let (openWaiter, waiters, resolved) = lock.withLock {
            if let response { httpResponse = response }
            completed = true
            let open = self.openWaiter
            self.openWaiter = nil
            let pending = Array(terminationWaiters.values)
            terminationWaiters.removeAll()
            let failure = resolveLocked(response: response, closeCode: 0)
            return (open, pending, failure)
        }
        openWaiter?.resume(throwing: resolved)
        for waiter in waiters { waiter.resume() }
    }

    func cancelLocally() {
        let (openWaiter, waiters) = lock.withLock {
            localClose = true
            let open = self.openWaiter
            self.openWaiter = nil
            let pending = Array(terminationWaiters.values)
            terminationWaiters.removeAll()
            return (open, pending)
        }
        openWaiter?.resume(throwing: RouteFailure(state: .reconnecting))
        for waiter in waiters { waiter.resume() }
    }

    func waitForOpen(onCancel: @escaping @Sendable () -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Immediate { case open, fail(RouteFailure), wait }
                let outcome: Immediate = lock.withLock {
                    if opened { return .open }
                    if localClose { return .fail(RouteFailure(state: .reconnecting)) }
                    if completed || recordedCloseCode != nil || (httpResponse?.statusCode ?? 101) != 101 {
                        return .fail(resolveLocked(response: nil, closeCode: 0))
                    }
                    openWaiter = continuation
                    return .wait
                }
                switch outcome {
                case .open: continuation.resume(returning: ())
                case .fail(let failure): continuation.resume(throwing: failure)
                case .wait: break
                }
            }
        } onCancel: {
            onCancel()
        }
    }

    func waitForTermination() async {
        let alreadySettled = lock.withLock {
            localClose || completed || recordedCloseCode != nil || (httpResponse?.statusCode ?? 101) != 101
        }
        if alreadySettled { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.wakeTerminationWaiter(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock {
                    if Task.isCancelled || localClose || completed || recordedCloseCode != nil || (httpResponse?.statusCode ?? 101) != 101 {
                        return true
                    }
                    terminationWaiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            self.wakeTerminationWaiter(id)
        }
        timeout.cancel()
    }

    func resolveFailure(response: URLResponse?, closeCode: Int) -> RouteFailure {
        lock.withLock { resolveLocked(response: response, closeCode: closeCode) }
    }

    private func wakeTerminationWaiter(_ id: UUID) {
        let waiter = lock.withLock { terminationWaiters.removeValue(forKey: id) }
        waiter?.resume()
    }

    private func resolveLocked(response: URLResponse?, closeCode: Int) -> RouteFailure {
        if let response = (response as? HTTPURLResponse) ?? httpResponse, response.statusCode != 101 {
            return .http(response.statusCode, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        let code = recordedCloseCode ?? (closeCode != 0 ? closeCode : 0)
        return .close(code)
    }
}
