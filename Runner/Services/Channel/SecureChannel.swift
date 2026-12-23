import CryptoKit
import Foundation
import Security

struct HostKeyMismatchError: Error, Equatable, Sendable {}

struct SecureChannel: CustomStringConvertible, CustomDebugStringConvertible {
    enum Event: Equatable { case send(Data), connected, message(Records.Received?) }
    private enum State {
        case pairing(BrowserPair, String, expectedFingerprint: String?)
        case connecting(BrowserConnect, Data)
        case transport(Records, pendingKey: Data?)
        case failed
    }
    private var state: State
    var hasOutgoingMessage: Bool {
        if case .transport(let records, _) = state { return records.sending }
        return false
    }
    var outgoingMessageBytes: Int {
        if case .transport(let records, _) = state { return records.queuedBytes }
        return 0
    }
    private(set) var trustedHostKey: Data?
    var description: String { "SecureChannel([redacted])" }
    var debugDescription: String { description }

    static func pair(mode: PairMode, privateKey: Data, secret: String, name: String, expectedFingerprint: String? = nil, fixedSID: Data? = nil, fixedScalar: Data? = nil, fixedEphemeral: Data? = nil) throws -> (Self, Data) {
        let (pair, frame) = try BrowserPair.start(mode: mode, privateKey: privateKey, secret: secret, sid: fixedSID ?? random(16), scalar: fixedScalar ?? random(32), fixedEphemeral: fixedEphemeral)
        return (Self(state: .pairing(pair, name, expectedFingerprint: expectedFingerprint)), frame)
    }

    static func connect(privateKey: Data, hostKey: Data) throws -> (Self, Data) {
        let (connect, frame) = try BrowserConnect.start(privateKey: privateKey, hostKey: hostKey)
        return (Self(state: .connecting(connect, hostKey), trustedHostKey: hostKey), frame)
    }

    mutating func receive(_ frame: Data) throws -> Event {
        do {
            if let reject = try ChannelFrame.rejection(frame) { throw reject }
            switch state {
            case .pairing(var pair, let name, let expectedFingerprint):
                let (transport, finish, candidate) = try pair.finish(frame, name: name)
                // Check the host's static key against the link's fingerprint before sending pairFinish.
                if let expectedFingerprint, ComputerFingerprint.format(candidate) != expectedFingerprint {
                    throw HostKeyMismatchError()
                }
                state = .transport(Records(transport), pendingKey: candidate)
                return .send(finish)
            case .connecting(var connect, _):
                state = .transport(Records(try connect.accept(frame)), pendingKey: nil)
                return .connected
            case .transport(var records, let pendingKey):
                let message = try records.receive(frame)
                if let pendingKey { trustedHostKey = pendingKey }
                state = .transport(records, pendingKey: nil)
                return .message(message)
            case .failed: throw ChannelReject.badHandshake
            }
        } catch {
            state = .failed
            if error is HostKeyMismatchError { throw error }
            throw (error as? ChannelReject) ?? ChannelReject.badHandshake
        }
    }

    mutating func queue(_ message: Data) throws {
        guard case .transport(var records, let pendingKey) = state else { throw ChannelReject.badHandshake }
        try records.queue(message)
        state = .transport(records, pendingKey: pendingKey)
    }

    mutating func discardUnsentOutgoing() {
        guard case .transport(var records, let pendingKey) = state else { return }
        records.discardUnsentOutgoing()
        state = .transport(records, pendingKey: pendingKey)
    }

    mutating func nextFrame() throws -> Data? {
        guard case .transport(var records, let pendingKey) = state else { throw ChannelReject.badHandshake }
        do {
            let frame = try records.nextFrame()
            state = .transport(records, pendingKey: pendingKey)
            return frame
        } catch {
            state = .failed
            throw ChannelReject.badHandshake
        }
    }

    mutating func handled(_ receipt: Records.Receipt) throws {
        guard case .transport(var records, let pendingKey) = state else { throw ChannelReject.badHandshake }
        records.handled(receipt)
        state = .transport(records, pendingKey: pendingKey)
    }

    private static func random(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw ChannelReject.badHandshake }
        return Data(bytes)
    }
}
