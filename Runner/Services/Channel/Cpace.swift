import CryptoKit
import Foundation
import Clibsodium

struct Cpace: CustomStringConvertible, CustomDebugStringConvertible {
    private let scalar: [UInt8]
    let share: Data
    var description: String { "Cpace([redacted])" }
    var debugDescription: String { description }

    init(password: Data, context: Data, sid: Data, scalar: Data) throws {
        guard scalar.count == 32, sodium_init() >= 0 else { throw ChannelReject.badHandshake }
        var scalar = [UInt8](scalar)
        scalar[31] &= 15
        guard scalar.contains(where: { $0 != 0 }) else { throw ChannelReject.badHandshake }
        self.scalar = scalar
        share = try Self.multiply(scalar: Data(scalar), point: Self.generator(password: password, context: context, sid: sid))
    }

    static func generator(password: Data, context: Data, sid: Data) throws -> Data {
        guard sodium_init() >= 0 else { throw ChannelReject.badHandshake }
        let dsi = Data("CPaceRistretto255".utf8)
        let padding = Data(repeating: 0, count: max(0, 127 - lv([dsi, password]).count))
        let hash = [UInt8](SHA512.hash(data: lv([dsi, password, padding, context, sid])))
        var point = [UInt8](repeating: 0, count: 32)
        guard crypto_core_ristretto255_from_hash(&point, hash) == 0 else { throw ChannelReject.badHandshake }
        return Data(point)
    }

    static func multiply(scalar: Data, point: Data) throws -> Data {
        guard scalar.count == 32, point.count == 32, sodium_init() >= 0 else { throw ChannelReject.badHandshake }
        var product = [UInt8](repeating: 0, count: 32)
        guard crypto_scalarmult_ristretto255(&product, [UInt8](scalar), [UInt8](point)) == 0 else {
            throw ChannelReject.badHandshake
        }
        return Data(product)
    }

    func sharedPoint(peer: Data) throws -> Data { try Self.multiply(scalar: Data(scalar), point: peer) }

    func isk(peer: Data, sid: Data, initiator: Bool = true, ada: Data = Data(), adb: Data = Data()) throws -> Data {
        let k = try sharedPoint(peer: peer)
        let (a, b) = initiator ? (share, peer) : (peer, share)
        return Data(SHA512.hash(data: Self.lv([Data("CPaceRistretto255_ISK".utf8), sid, k]) + Self.lv([a, ada, b, adb])))
    }

    private static func lv(_ fields: [Data]) -> Data {
        var out = Data()
        for field in fields {
            var length = field.count
            repeat {
                out.append(UInt8(length & 127) | (length >= 128 ? 128 : 0))
                length >>= 7
            } while length != 0
            out.append(field)
        }
        return out
    }
}
