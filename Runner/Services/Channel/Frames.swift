import Foundation

enum ChannelLimits {
    static let maxFrame = 65_536
    static let maxRecordBody = 65_518
    static let maxMessage = 1_048_576
    static let initialCredit = 512 * 1024
    static let creditThreshold = 64 * 1024
    static let maxInFlight = 768 * 1024
    static let pairPrologue = Data("runner-pair-v1".utf8)
    static let pairLinkPrologue = Data("runner-pair-link-v1".utf8)
}

enum PairMode: Equatable, Hashable, Sendable {
    /// 0.21-compatible relay PIN pairing (`0x03`, `runner-pair-v1`).
    case pin
    /// One-time QR/link pairing over any route (`0x08`, `runner-pair-link-v1`).
    case link

    var kind: ChannelFrame.Kind {
        switch self {
        case .pin: .pair
        case .link: .pairLink
        }
    }

    var prologue: Data {
        switch self {
        case .pin: ChannelLimits.pairPrologue
        case .link: ChannelLimits.pairLinkPrologue
        }
    }
}

struct PairingSecret: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let mode: PairMode
    let value: String

    var description: String { "PairingSecret(mode: \(mode), value: [redacted])" }
    var debugDescription: String { description }
}

enum ChannelReject: String, Error, CaseIterable {
    case noPin, pinLocked, wrongPin, unknownDevice, busy, badHandshake
    var frame: Data { ChannelFrame.make(.reject, Data(rawValue.utf8)) }
}

enum ChannelFrame {
    enum Kind: UInt8 { case connect = 1, accept, pair, pairReply, pairFinish, data, reject, pairLink }

    static func make(_ kind: Kind, _ body: Data) -> Data { Data([kind.rawValue]) + body }

    static func body(_ frame: Data, kind: Kind) throws -> Data {
        guard frame.count <= ChannelLimits.maxFrame, frame.first == kind.rawValue else { throw ChannelReject.badHandshake }
        return Data(frame.dropFirst())
    }

    static func rejection(_ frame: Data) throws -> ChannelReject? {
        guard frame.first == Kind.reject.rawValue else { return nil }
        let body = try body(frame, kind: .reject)
        guard let reason = String(data: body, encoding: .ascii), let reject = ChannelReject(rawValue: reason) else {
            throw ChannelReject.badHandshake
        }
        return reject
    }
}
