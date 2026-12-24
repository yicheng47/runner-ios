import dnssd
import Foundation
import Network
import os

enum DirectProbeResult: Equatable, Sendable {
    case reachable(milliseconds: Int)
    case localNetworkDenied
    case identityMismatch
    case rejected(String)
    case timedOut(String)
    case unreachable(String)

    var isTimedOut: Bool {
        if case .timedOut = self { return true }
        if case .unreachable(let message) = self {
            return message.localizedCaseInsensitiveContains("timed out")
        }
        return false
    }

    static func fromChannelReject(_ reject: ChannelReject) -> DirectProbeResult {
        switch reject {
        case .badHandshake:
            return .identityMismatch
        case .busy:
            return .rejected(ConnectionState.busy.message)
        case .unknownDevice:
            return .rejected(ConnectionState.unknownDevice.message)
        case .noPin, .pinLocked, .wrongPin:
            return .rejected(AppLocale.string("The computer rejected the verification probe."))
        }
    }
}

actor DirectRoute: ChannelRoute {
    static let maxFrameSize = 65_536
    static let channelPath = "/runner/v1/channel"

    let endpoint: DirectEndpoint
    private let queue = DispatchQueue(label: "com.wycstudios.runner.direct-route")
    private var active: (connection: NWConnection, state: DirectConnectionState)?
    private var inFlightClose: Task<Void, Never>?

    init(endpoint: DirectEndpoint) {
        self.endpoint = endpoint
    }

    static func websocketURL(for endpoint: DirectEndpoint) -> URL? {
        guard endpoint.isValid else { return nil }
        let host = endpoint.address.contains(":") ? "[\(endpoint.address)]" : endpoint.address
        return URL(string: "ws://\(host):\(endpoint.port)\(Self.channelPath)")
    }

    func open() async throws {
        cancelActive()
        guard let url = Self.websocketURL(for: endpoint) else {
            throw RouteFailure(state: .reconnecting)
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let wsOptions = NWProtocolWebSocket.Options(.version13)
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = Self.maxFrameSize

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let connection = NWConnection(to: .url(url), using: parameters)
        let state = DirectConnectionState()
        active = (connection, state)

        connection.stateUpdateHandler = { [weak connection] newState in
            let path = connection?.currentPath
            switch newState {
            case .ready:
                state.didOpen()
            case .waiting(let error):
                if state.isOpen {
                    state.didFail(RouteFailure(state: .reconnecting))
                    connection?.cancel()
                } else if Self.isLocalNetworkDenied(error: error, path: path) {
                    state.didFail(RouteFailure(state: .localNetworkDenied))
                    connection?.cancel()
                } else if Self.shouldFailFast(waitingError: error) {
                    state.didFail(RouteFailure(state: .reconnecting))
                    connection?.cancel()
                }
            case .failed(let error):
                let failure = Self.isLocalNetworkDenied(error: error, path: path)
                    ? RouteFailure(state: .localNetworkDenied)
                    : RouteFailure(state: .reconnecting)
                state.didFail(failure)
                connection?.cancel()
            case .cancelled:
                state.didCancel()
            default:
                break
            }
        }

        connection.start(queue: queue)
        do {
            try await state.waitForOpen {
                state.cancelLocally()
                connection.cancel()
            }
        } catch {
            if active?.connection === connection {
                active = nil
                connection.stateUpdateHandler = nil
                connection.cancel()
            }
            throw error
        }
    }

    func send(_ frame: Data) async throws {
        guard let current = active else { throw RouteFailure(state: .disconnected) }
        guard frame.count <= Self.maxFrameSize else { throw RouteFailure(state: .badHandshake) }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "runner-direct-binary", metadata: [metadata])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            current.connection.send(content: frame, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                if let error {
                    let failure = Self.isLocalNetworkDenied(error: error, path: current.connection.currentPath)
                        ? RouteFailure(state: .localNetworkDenied)
                        : RouteFailure(state: .reconnecting)
                    continuation.resume(throwing: failure)
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    func receive() async throws -> Data {
        while true {
            guard let current = active else { throw RouteFailure(state: .disconnected) }
            let received = try await receiveOnce(current.connection)
            switch received {
            case .binary(let data):
                guard data.count <= Self.maxFrameSize else { throw RouteFailure(state: .badHandshake) }
                return data
            case .ignore:
                continue
            }
        }
    }

    private enum ReceiveChunk: Sendable {
        case binary(Data)
        case ignore
    }

    private func receiveOnce(_ connection: NWConnection) async throws -> ReceiveChunk {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ReceiveChunk, Error>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                connection.receiveMessage { content, context, _, error in
                    guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    if let error {
                        let failure = Self.isLocalNetworkDenied(error: error, path: connection.currentPath)
                            ? RouteFailure(state: .localNetworkDenied)
                            : RouteFailure(state: .reconnecting)
                        continuation.resume(throwing: failure)
                        return
                    }
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    switch metadata?.opcode {
                    case .binary:
                        continuation.resume(returning: .binary(content ?? Data()))
                    case .pong, .ping:
                        continuation.resume(returning: .ignore)
                    case .close:
                        continuation.resume(throwing: RouteFailure(state: .reconnecting))
                    case .none:
                        if let content, !content.isEmpty {
                            continuation.resume(returning: .binary(content))
                        } else {
                            continuation.resume(throwing: RouteFailure(state: .reconnecting))
                        }
                    default:
                        continuation.resume(throwing: RouteFailure(state: .badHandshake))
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func sendPing() async -> Bool {
        guard let current = active else { return false }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        let queue = self.queue
        let pingID = UUID()
        let state = current.state
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resolved = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable (Bool) -> Void = { ok in
                    guard resolved.withLock({ done in defer { done = true }; return !done }) else { return }
                    state.unregisterPing(pingID)
                    continuation.resume(returning: ok)
                }
                guard !Task.isCancelled, state.registerPing(pingID, fail: { finish(false) }) else {
                    finish(false)
                    return
                }
                metadata.setPongHandler(queue) { error in
                    finish(error == nil)
                }
                let context = NWConnection.ContentContext(identifier: "runner-direct-ping", metadata: [metadata])
                current.connection.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { error in
                    if error != nil {
                        finish(false)
                    }
                })
            }
        } onCancel: {
            state.cancelPing(pingID)
        }
    }

    func close() async {
        cancelActive()
    }

    func closeCleanly() async {
        if let existing = inFlightClose {
            await existing.value
            return
        }
        guard let current = active else { return }
        active = nil
        current.state.cancelLocally()
        let connection = current.connection
        let task = Task {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = .protocolCode(.normalClosure)
            let context = NWConnection.ContentContext(identifier: "runner-direct-close", metadata: [metadata])

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable () -> Void = {
                    guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume()
                }
                let timeout = Task {
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    finish()
                }
                connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
                    timeout.cancel()
                    finish()
                })
            }
            // Drain the host's Close echo or EOF so direct_listener finishes parking streams in LingerStore.
            await Self.drainPeerClose(connection: connection, timeoutMs: 400)
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        inFlightClose = task
        await task.value
        if inFlightClose == task { inFlightClose = nil }
    }

    private static func drainPeerClose(connection: NWConnection, timeoutMs: Int) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let done: Bool = await withCheckedContinuation { continuation in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable (Bool) -> Void = { value in
                    guard resumed.withLock({ sent in defer { sent = true }; return !sent }) else { return }
                    continuation.resume(returning: value)
                }
                let timeout = Task {
                    do { try await Task.sleep(for: remaining) } catch { return }
                    finish(true)
                }
                connection.receiveMessage { _, context, _, error in
                    timeout.cancel()
                    if error != nil || context?.isFinal == true {
                        finish(true)
                        return
                    }
                    if let ws = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
                       ws.opcode == .close {
                        finish(true)
                        return
                    }
                    finish(false)
                }
            }
            if done { return }
        }
    }

    func shutdown() async {
        cancelActive()
    }

    private func cancelActive() {
        inFlightClose?.cancel()
        inFlightClose = nil
        guard let current = active else { return }
        active = nil
        current.state.cancelLocally()
        current.connection.stateUpdateHandler = nil
        current.connection.cancel()
    }

    nonisolated static func isLocalNetworkDenied(error: NWError?, path: NWPath?) -> Bool {
        if path?.unsatisfiedReason == .localNetworkDenied {
            return true
        }
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            return true
        }
        return false
    }

    nonisolated private static func shouldFailFast(waitingError: NWError) -> Bool {
        switch waitingError {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED, .EADDRNOTAVAIL:
                return true
            default:
                return false
            }
        case .dns(let code):
            return code != DNSServiceErrorType(kDNSServiceErr_NoError)
        default:
            return false
        }
    }

    static func probeReachability(
        endpoint: DirectEndpoint,
        route: RouteKind = .lan,
        pairing: PairedComputer? = nil,
        timeout: Double? = nil
    ) async -> DirectProbeResult {
        let resolvedTimeout = timeout ?? (route == .tailscale ? HostClient.defaultTailscaleBudget : HostClient.defaultDirectBudget)
        guard endpoint.isValid else {
            return .unreachable(
                route == .tailscale
                    ? AppLocale.string("Enter a valid MagicDNS hostname or Tailscale IP and port.")
                    : AppLocale.string("Enter a valid local IP address or hostname and port.")
            )
        }
        let directRoute = DirectRoute(endpoint: endpoint)
        return await withTaskCancellationHandler {
            await directRoute.probe(route: route, pairing: pairing, timeout: resolvedTimeout)
        } onCancel: {
            Task { await directRoute.close() }
        }
    }

    private func probe(route: RouteKind, pairing: PairedComputer?, timeout resolvedTimeout: Double) async -> DirectProbeResult {
        let start = ContinuousClock.now
        let deadlineTask = Task {
            do { try await Task.sleep(for: .seconds(resolvedTimeout)) } catch { return }
            await self.close()
        }
        defer {
            deadlineTask.cancel()
        }
        do {
            try Task.checkCancellation()
            try await open()
            if let pairing {
                var (channel, first) = try SecureChannel.connect(privateKey: pairing.privateKey, hostKey: pairing.publicKey)
                try await send(first)
                let reply = try await receive()
                let event = try channel.receive(reply)
                guard case .connected = event else {
                    await self.close()
                    return .identityMismatch
                }
                let hello = try JSONEncoder().encode(Companion.ClientMessage.hello(.ios()))
                try channel.queue(hello)
                while let frame = try channel.nextFrame() {
                    try await send(frame)
                }
                var welcomed = false
                while !welcomed {
                    let next = try await receive()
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
            await closeCleanly()
            return .reachable(milliseconds: ms)
        } catch let failure as RouteFailure where failure.state == .localNetworkDenied && route == .lan {
            await self.close()
            return .localNetworkDenied
        } catch let reject as ChannelReject {
            await self.close()
            return .fromChannelReject(reject)
        } catch {
            await self.close()
            let elapsed = HostClient.milliseconds(from: start, to: .now)
            if elapsed >= Int(resolvedTimeout * 900) {
                let seconds = Int(resolvedTimeout)
                return .timedOut(AppLocale.string("Timed out after \(seconds) s."))
            }
            return .unreachable(
                route == .tailscale
                    ? AppLocale.string("Unreachable over Tailscale. Make sure Tailscale is on for both devices.")
                    : AppLocale.string("Unreachable on the local network.")
            )
        }
    }
}

private final class DirectConnectionState: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var terminalFailure: RouteFailure?
    private var openWaiter: CheckedContinuation<Void, Error>?
    private var pingFailers: [UUID: @Sendable () -> Void] = [:]

    var isOpen: Bool {
        lock.withLock { opened }
    }

    func registerPing(_ id: UUID, fail: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard terminalFailure == nil else { return false }
            pingFailers[id] = fail
            return true
        }
    }

    func unregisterPing(_ id: UUID) {
        lock.withLock { _ = pingFailers.removeValue(forKey: id) }
    }

    func cancelPing(_ id: UUID) {
        let fail = lock.withLock { pingFailers.removeValue(forKey: id) }
        fail?()
    }

    func didOpen() {
        let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
            guard terminalFailure == nil else { return nil }
            opened = true
            let current = openWaiter
            openWaiter = nil
            return current
        }
        waiter?.resume(returning: ())
    }

    func didFail(_ failure: RouteFailure) {
        let (waiter, pings): (CheckedContinuation<Void, Error>?, [@Sendable () -> Void]) = lock.withLock {
            if terminalFailure == nil { terminalFailure = failure }
            let current = openWaiter
            openWaiter = nil
            let activePings = Array(pingFailers.values)
            pingFailers.removeAll()
            return (current, activePings)
        }
        waiter?.resume(throwing: failure)
        for fail in pings { fail() }
    }

    func didCancel() {
        didFail(RouteFailure(state: .reconnecting))
    }

    func cancelLocally() {
        didFail(RouteFailure(state: .reconnecting))
    }

    func waitForOpen(onCancel: @escaping @Sendable () -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Immediate { case open, fail(RouteFailure), wait }
                let outcome: Immediate = lock.withLock {
                    if opened { return .open }
                    if let failure = terminalFailure { return .fail(failure) }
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
}
