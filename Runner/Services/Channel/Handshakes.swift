import Foundation

struct BrowserPair: CustomStringConvertible, CustomDebugStringConvertible {
    private var noise: NoiseHandshake
    private let cpace: Cpace
    private let sid: Data
    private var finished = false
    var description: String { "BrowserPair([redacted])" }
    var debugDescription: String { description }

    static func start(mode: PairMode, privateKey: Data, secret: String, sid: Data, scalar: Data, fixedEphemeral: Data? = nil) throws -> (Self, Data) {
        guard sid.count == 16 else { throw ChannelReject.badHandshake }
        var noise = try NoiseHandshake(pairing: mode, privateKey: privateKey, fixedEphemeral: fixedEphemeral)
        let cpace = try Cpace(password: Data(secret.utf8), context: mode.prologue, sid: sid, scalar: scalar)
        let e = noise.ephemeral.publicKey.rawRepresentation
        noise.mixHash(e)
        noise.mixKey(e)
        let first = e + (try noise.encrypt(Data()))
        return (Self(noise: noise, cpace: cpace, sid: sid), ChannelFrame.make(mode.kind, sid + cpace.share + first))
    }

    mutating func finish(_ frame: Data, name: String) throws -> (NoiseTransport, Data, Data) {
        guard !finished else { throw ChannelReject.badHandshake }
        finished = true
        let input = try ChannelFrame.body(frame, kind: .pairReply)
        guard input.count == 128 else { throw ChannelReject.badHandshake }
        let isk = try cpace.isk(peer: input.subdata(in: 0..<32), sid: sid)
        let remoteE = input.subdata(in: 32..<64)
        noise.mixHash(remoteE)
        noise.mixKey(remoteE)
        try noise.dh(noise.ephemeral, remoteE)
        let remoteS = try noise.decrypt(input.subdata(in: 64..<112))
        try noise.dh(noise.ephemeral, remoteS)
        guard try noise.decrypt(input.subdata(in: 112..<128)).isEmpty else { throw ChannelReject.badHandshake }
        var message = try noise.encrypt(noise.local.publicKey.rawRepresentation)
        try noise.dh(noise.local, remoteE)
        noise.mixPSK(Data(isk.prefix(32)))
        struct PairPayload: Encodable { let name: String }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        message += try noise.encrypt(encoder.encode(PairPayload(name: name)))
        guard message.count + 1 <= ChannelLimits.maxFrame else { throw ChannelReject.badHandshake }
        return (noise.split(), ChannelFrame.make(.pairFinish, message), remoteS)
    }
}

struct BrowserConnect: CustomStringConvertible, CustomDebugStringConvertible {
    private var noise: NoiseHandshake
    private var finished = false
    var description: String { "BrowserConnect([redacted])" }
    var debugDescription: String { description }

    static func start(privateKey: Data, hostKey: Data, fixedEphemeral: Data? = nil) throws -> (Self, Data) {
        guard hostKey.count == 32 else { throw ChannelReject.badHandshake }
        var noise = try NoiseHandshake(pairing: nil, privateKey: privateKey, fixedEphemeral: fixedEphemeral)
        noise.mixHash(hostKey)
        let e = noise.ephemeral.publicKey.rawRepresentation
        noise.mixHash(e)
        try noise.dh(noise.ephemeral, hostKey)
        var message = e + (try noise.encrypt(noise.local.publicKey.rawRepresentation))
        try noise.dh(noise.local, hostKey)
        message += try noise.encrypt(Data())
        return (Self(noise: noise), ChannelFrame.make(.connect, message))
    }

    mutating func accept(_ frame: Data) throws -> NoiseTransport {
        guard !finished else { throw ChannelReject.badHandshake }
        finished = true
        let input = try ChannelFrame.body(frame, kind: .accept)
        guard input.count == 48 else { throw ChannelReject.badHandshake }
        let e = Data(input.prefix(32))
        noise.mixHash(e)
        try noise.dh(noise.ephemeral, e)
        try noise.dh(noise.local, e)
        guard try noise.decrypt(Data(input.suffix(16))).isEmpty else { throw ChannelReject.badHandshake }
        return noise.split()
    }
}
