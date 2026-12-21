import CryptoKit
import Foundation

struct NoiseCipher: CustomStringConvertible, CustomDebugStringConvertible {
    private var key: SymmetricKey?
    private var nonce: UInt64 = 0
    var description: String { "NoiseCipher([redacted])" }
    var debugDescription: String { description }

    init(key: Data? = nil) { self.key = key.map { SymmetricKey(data: $0) } }

    mutating func seal(_ plaintext: Data, authenticating ad: Data = Data()) throws -> Data {
        guard let key else { return plaintext }
        guard nonce < UInt64.max else { throw ChannelReject.badHandshake }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: makeNonce(), authenticating: ad)
        nonce += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ ciphertext: Data, authenticating ad: Data = Data()) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < UInt64.max, ciphertext.count >= 16 else { throw ChannelReject.badHandshake }
        do {
            let box = try ChaChaPoly.SealedBox(nonce: makeNonce(), ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
            let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonce += 1
            return plaintext
        } catch { throw ChannelReject.badHandshake }
    }

    private func makeNonce() throws -> ChaChaPoly.Nonce {
        var n = nonce.littleEndian
        return try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: &n) { Data($0) })
    }
}

struct NoiseTransport: CustomStringConvertible, CustomDebugStringConvertible {
    var sending: NoiseCipher
    var receiving: NoiseCipher
    var description: String { "NoiseTransport([redacted])" }
    var debugDescription: String { description }
}

struct NoiseHandshake: CustomStringConvertible, CustomDebugStringConvertible {
    private var ck: Data
    private var hash: Data
    private var cipher = NoiseCipher()
    let local: Curve25519.KeyAgreement.PrivateKey
    let ephemeral: Curve25519.KeyAgreement.PrivateKey
    var description: String { "NoiseHandshake([redacted])" }
    var debugDescription: String { description }

    init(pairing: PairMode?, privateKey: Data, fixedEphemeral: Data? = nil) throws {
        let name = Data((pairing != nil ? "Noise_XXpsk3_25519_ChaChaPoly_SHA256" : "Noise_IK_25519_ChaChaPoly_SHA256").utf8)
        hash = name.count <= 32 ? name + Data(repeating: 0, count: 32 - name.count) : Data(SHA256.hash(data: name))
        ck = hash
        local = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
        ephemeral = try fixedEphemeral.map { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) } ?? Curve25519.KeyAgreement.PrivateKey()
        mixHash(pairing?.prologue ?? Data("runner-connect-v1".utf8))
    }

    mutating func mixHash(_ data: Data) { hash = Data(SHA256.hash(data: hash + data)) }
    mutating func mixKey(_ data: Data) {
        let keys = Self.hkdf(ck: ck, input: data, count: 2)
        ck = keys[0]
        cipher = NoiseCipher(key: keys[1])
    }
    mutating func mixPSK(_ psk: Data) {
        let keys = Self.hkdf(ck: ck, input: psk, count: 3)
        ck = keys[0]
        mixHash(keys[1])
        cipher = NoiseCipher(key: keys[2])
    }
    mutating func encrypt(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.seal(plaintext, authenticating: hash)
        mixHash(ciphertext)
        return ciphertext
    }
    mutating func decrypt(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.open(ciphertext, authenticating: hash)
        mixHash(ciphertext)
        return plaintext
    }
    mutating func dh(_ local: Curve25519.KeyAgreement.PrivateKey, _ remote: Data) throws {
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote)
        let shared = try local.sharedSecretFromKeyAgreement(with: publicKey)
        mixKey(shared.withUnsafeBytes { Data($0) })
    }
    func split() -> NoiseTransport {
        let keys = Self.hkdf(ck: ck, input: Data(), count: 2)
        return NoiseTransport(sending: NoiseCipher(key: keys[0]), receiving: NoiseCipher(key: keys[1]))
    }
    private static func hkdf(ck: Data, input: Data, count: Int) -> [Data] {
        let temp = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: ck))))
        var previous = Data()
        return (1...count).map { n in
            previous = Data(HMAC<SHA256>.authenticationCode(for: previous + Data([UInt8(n)]), using: temp))
            return previous
        }
    }
}
