import Foundation
import Network
import os
import Testing
@testable import Runner

struct HeartbeatClientTests {
    @Test func isolatedPOSTRejectsRedirectsAndTimesOutWithoutRetry() async throws {
        let queue = DispatchQueue(label: "HeartbeatLoopback")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let ready = AsyncGate()
        let connections = OSAllocatedUnfairLock(initialState: [NWConnection]())
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        defer {
            listener.cancel()
            connections.withLock { $0 }.forEach { $0.cancel() }
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { Task { await ready.release() } }
        }
        listener.newConnectionHandler = { connection in
            connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            Self.readHeaders(connection) { headers in
                requests.withLock { $0.append(headers) }
                let response: String
                if headers.hasPrefix("POST /redirect ") {
                    response = "307 Temporary Redirect\r\nLocation: /unexpected"
                } else if headers.hasPrefix("POST /error ") {
                    response = "500 Internal Server Error"
                } else if headers.hasPrefix("POST /stall ") {
                    let partial = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\na"
                    connection.send(content: Data(partial.utf8), completion: .idempotent)
                    queue.asyncAfter(deadline: .now() + 3) {
                        connection.send(content: Data("b".utf8), completion: .idempotent)
                    }
                    return
                } else {
                    response = "204 No Content"
                }
                let reply = "HTTP/1.1 \(response)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        try #require(await ready.wait(timeout: .seconds(5)))
        let port = try #require(listener.port)
        let payload = HeartbeatPayload(
            installID: UUID().uuidString.lowercased(), version: "1.0.0", buildStamp: "20261223.1120",
            channel: "production", remoteEnabled: false, meta: .init(remoteRoutesEnabled: [], remoteRoutesUsed7d: [])
        )
        func send(_ path: String) async throws -> Bool {
            let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/\(path)"))
            return try await HeartbeatClient(endpoint: url).post(payload)
        }
        #expect(try await send("ok"))
        #expect(try await !send("redirect"))
        #expect(try await !send("error"))
        let start = ContinuousClock.now
        do {
            _ = try await send("stall")
            Issue.record("Expected a total timeout even with a partial response")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        #expect((Duration.seconds(4)...Duration.seconds(7)).contains(start.duration(to: .now)))
        let headers = requests.withLock { $0 }
        #expect(headers.count == 4)
        for request in headers {
            #expect(request.hasPrefix("POST /"))
            #expect(request.lowercased().contains("content-type: application/json"))
            #expect(!request.lowercased().contains("cookie:"))
            #expect(!request.lowercased().contains("authorization:"))
        }
    }

    private static func readHeaders(_ connection: NWConnection, data: Data = Data(), reply: @escaping @Sendable (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, complete, error in
            guard let chunk, error == nil else { return }
            let bytes = data + chunk
            if let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                reply(String(decoding: bytes[..<end.lowerBound], as: UTF8.self))
            } else if !complete {
                readHeaders(connection, data: bytes, reply: reply)
            }
        }
    }
}
