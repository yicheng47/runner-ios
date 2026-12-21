import CryptoKit
import Foundation
import Testing
@testable import Runner

extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}

private struct ChannelVector: Decodable {
    struct Record: Decodable { let frame: String; let plaintext: String; let from: String }
    struct Route: Decodable { let channel: UInt32; let pair: String }
    let format: Int
    let inputs: [String: String]
    let suites: [String: String]
    let pair: [String]
    let connect: [String]
    let wrongPin: [String]
    let unknownDevice: [String]
    let records: [Record]
    let rejects: [String: String]
    let route: Route
    let isk: String
    let psk: String
    let hostPublic: String
    let browserPublic: String

    static func load() throws -> Self { try JSONDecoder().decode(Self.self, from: CompanionFixtures.data("channel")) }
    func input(_ name: String) -> Data { Data(hex: inputs[name]!) }
    func start(mode: PairMode = .pin, wrong: Bool = false) throws -> (BrowserPair, Data) {
        try BrowserPair.start(mode: mode, privateKey: input("browserStatic"), secret: inputs[wrong ? "wrongPin" : "pin"]!,
                              sid: input("sid"), scalar: input("browserScalar"), fixedEphemeral: input("browserEphemeral"))
    }
    func transport() throws -> NoiseTransport {
        var (browser, _) = try start()
        return try browser.finish(Data(hex: pair[1]), name: inputs["name"]!).0
    }
    func peers() throws -> (Records, Records) {
        let t = try transport()
        return (Records(t), Records(NoiseTransport(sending: t.receiving, receiving: t.sending)))
    }
    func channel(mode: PairMode = .pin, wrong: Bool = false, expectedFingerprint: String? = nil) throws -> (SecureChannel, Data) {
        try SecureChannel.pair(mode: mode, privateKey: input("browserStatic"), secret: inputs[wrong ? "wrongPin" : "pin"]!, name: inputs["name"]!,
                               expectedFingerprint: expectedFingerprint,
                               fixedSID: input("sid"), fixedScalar: input("browserScalar"), fixedEphemeral: input("browserEphemeral"))
    }
}

struct SecureChannelTests {
    @Test func cpaceDraft21AppendixB3() throws {
        let v = try JSONSerialization.jsonObject(with: CompanionFixtures.data("cpace-b3")) as! [String: Any]
        func b(_ key: String) -> Data { Data(hex: v[key] as! String) }
        let a = try Cpace(password: b("prs"), context: b("ci"), sid: b("sid"), scalar: b("ya"))
        let z = try Cpace(password: b("prs"), context: b("ci"), sid: b("sid"), scalar: b("yb"))
        #expect(try Cpace.generator(password: b("prs"), context: b("ci"), sid: b("sid")) == b("g"))
        #expect(a.share == b("Ya") && z.share == b("Yb"))
        #expect(try a.isk(peer: z.share, sid: b("sid"), ada: Data("ADa".utf8), adb: Data("ADb".utf8)) == b("isk"))
        #expect(try z.isk(peer: a.share, sid: b("sid"), initiator: false, ada: Data("ADa".utf8), adb: Data("ADb".utf8)) == b("isk"))
        #expect(try a.sharedPoint(peer: z.share) == b("k"))
        #expect(try Cpace.multiply(scalar: b("scalar"), point: b("validPoint")) == b("validProduct"))
        for point in (v["invalidPoints"] as! [String]).map(Data.init(hex:)) + [Data(repeating: 0, count: 32), Data(repeating: 255, count: 32)] {
            #expect(throws: ChannelReject.badHandshake) { try a.isk(peer: point, sid: b("sid")) }
        }
        #expect(throws: ChannelReject.badHandshake) {
            try Cpace(password: Data("123456".utf8), context: Data(), sid: Data(), scalar: Data(repeating: 0, count: 32))
        }
    }

    @Test func sharedChannelHandshakeAndRecordVectors() throws {
        let v = try ChannelVector.load()
        #expect(v.format == 1)
        #expect(v.suites["pair"] == "Noise_XXpsk3_25519_ChaChaPoly_SHA256")
        #expect(v.suites["connect"] == "Noise_IK_25519_ChaChaPoly_SHA256")
        #expect(v.suites["pairPrologue"] == v.suites["ci"])
        #expect(Data(hex: v.suites["pairPrologue"]!) == ChannelLimits.pairPrologue)
        #expect(Data(hex: v.suites["connectPrologue"]!) == Data("runner-connect-v1".utf8))
        #expect(v.suites["ada"] == "" && v.suites["adb"] == "")
        var (pair, first) = try v.start()
        #expect(first == Data(hex: v.pair[0]))
        var (transport, finish, host) = try pair.finish(Data(hex: v.pair[1]), name: v.inputs["name"]!)
        #expect(finish == Data(hex: v.pair[2]))
        #expect(host == Data(hex: v.hostPublic))
        #expect(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: v.input("browserStatic")).publicKey.rawRepresentation == Data(hex: v.browserPublic))
        #expect(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: v.input("hostStatic")).publicKey.rawRepresentation == host)
        let cpace = try Cpace(password: Data(v.inputs["pin"]!.utf8), context: ChannelLimits.pairPrologue, sid: v.input("sid"), scalar: v.input("browserScalar"))
        let hostCpace = try Cpace(password: Data(v.inputs["pin"]!.utf8), context: ChannelLimits.pairPrologue, sid: v.input("sid"), scalar: v.input("hostScalar"))
        #expect(hostCpace.share == Data(hex: v.pair[1]).subdata(in: 1..<33))
        let isk = try cpace.isk(peer: hostCpace.share, sid: v.input("sid"))
        #expect(isk == Data(hex: v.isk) && Data(isk.prefix(32)) == Data(hex: v.psk))
        for record in v.records.prefix(2) {
            #expect(record.from == "browser")
            #expect(try ChannelFrame.make(.data, transport.sending.seal(Data(hex: record.plaintext))) == Data(hex: record.frame))
        }
        var records = Records(transport)
        let welcome = try #require(try records.receive(Data(hex: v.records[2].frame)))
        #expect(welcome.data == Data(Data(hex: v.records[2].plaintext).dropFirst()))
        records.handled(welcome.receipt)
        #expect(try records.nextFrame() == nil)
        var (connect, request) = try BrowserConnect.start(privateKey: v.input("browserStatic"), hostKey: host, fixedEphemeral: v.input("browserEphemeral"))
        #expect(request == Data(hex: v.connect[0]))
        _ = try connect.accept(Data(hex: v.connect[1]))
        #expect(throws: ChannelReject.badHandshake) { try connect.accept(Data(hex: v.connect[1])) }
        for reject in ChannelReject.allCases {
            #expect(reject.frame == Data(hex: v.rejects[reject.rawValue]!))
            #expect(try ChannelFrame.rejection(reject.frame) == reject)
        }
        var channel = v.route.channel.bigEndian
        #expect(withUnsafeBytes(of: &channel) { Data($0) } + first == Data(hex: v.route.pair))
        #expect(v.unknownDevice[0] == v.connect[0])
        #expect(Data(hex: v.unknownDevice[1]) == ChannelReject.unknownDevice.frame)
    }

    @Test func wrongPINVectorAndUnauthenticatedRejectNeverTrustCandidate() throws {
        let v = try ChannelVector.load()
        var (pair, first) = try v.start(wrong: true)
        #expect(first == Data(hex: v.wrongPin[0]))
        #expect(v.wrongPin[1] == v.pair[1])
        let (_, finish, _) = try pair.finish(Data(hex: v.wrongPin[1]), name: v.inputs["name"]!)
        #expect(finish == Data(hex: v.wrongPin[2]))
        #expect(Data(hex: v.wrongPin[3]) == ChannelReject.wrongPin.frame)
        var (channel, _) = try v.channel(wrong: true)
        #expect(try channel.receive(Data(hex: v.wrongPin[1])) == .send(finish))
        #expect(channel.trustedHostKey == nil)
        #expect(throws: ChannelReject.wrongPin) { try channel.receive(Data(hex: v.wrongPin[3])) }
        #expect(channel.trustedHostKey == nil)
        #expect(throws: ChannelReject.badHandshake) { try channel.receive(Data(hex: v.records[2].frame)) }
        var (reconnect, _) = try SecureChannel.connect(privateKey: v.input("browserStatic"), hostKey: Data(hex: v.hostPublic))
        #expect(throws: ChannelReject.unknownDevice) { try reconnect.receive(Data(hex: v.unknownDevice[1])) }
        #expect(reconnect.trustedHostKey == Data(hex: v.hostPublic))
    }

    @Test func pairingTrustWaitsForAuthenticatedDataAndFailureClosesChannel() throws {
        let v = try ChannelVector.load()
        var (channel, _) = try v.channel()
        #expect(channel.trustedHostKey == nil)
        #expect(try channel.receive(Data(hex: v.pair[1])) == .send(Data(hex: v.pair[2])))
        #expect(channel.trustedHostKey == nil)
        let hello = Data(v.records.prefix(2).flatMap { Data(hex: $0.plaintext).dropFirst() })
        try channel.queue(hello)
        #expect(try channel.nextFrame() != nil)
        let welcome = try channel.receive(Data(hex: v.records[2].frame))
        #expect(channel.trustedHostKey == Data(hex: v.hostPublic))
        guard case .message(let received?) = welcome else { Issue.record("Expected welcome message"); return }
        #expect(received.data == Data(Data(hex: v.records[2].plaintext).dropFirst()))
        try channel.handled(received.receipt)
        #expect(try channel.nextFrame() == nil)
        var (unconfirmed, _) = try v.channel()
        _ = try unconfirmed.receive(Data(hex: v.pair[1]))
        var tampered = Data(hex: v.records[2].frame)
        tampered[tampered.count - 1] ^= 1
        #expect(throws: ChannelReject.badHandshake) { try unconfirmed.receive(tampered) }
        #expect(unconfirmed.trustedHostKey == nil)
        #expect(throws: ChannelReject.badHandshake) { try unconfirmed.queue(Data()) }
    }

    @Test func malformedLengthsPointsKindsAndTamperingFail() throws {
        let v = try ChannelVector.load()
        for bytes in [Data(), Data([4]), Data(repeating: 4, count: 128), Data(repeating: 4, count: ChannelLimits.maxFrame + 1)] {
            var (pair, _) = try v.start()
            #expect(throws: ChannelReject.badHandshake) { try pair.finish(bytes, name: "Phone") }
        }
        for point in [Data(repeating: 0, count: 32), Data(repeating: 255, count: 32)] {
            var (pair, _) = try v.start()
            let reply = Data([4]) + point + Data(hex: v.pair[1]).dropFirst(33)
            #expect(throws: ChannelReject.badHandshake) { try pair.finish(reply, name: "Phone") }
        }
        var tampered = Data(hex: v.pair[1]); tampered[tampered.count - 1] ^= 1
        var (pair, _) = try v.start()
        #expect(throws: ChannelReject.badHandshake) { try pair.finish(tampered, name: "Phone") }
        for bytes in [Data([2]), Data(repeating: 2, count: 48), Data(repeating: 2, count: ChannelLimits.maxFrame + 1)] {
            var (connect, _) = try BrowserConnect.start(privateKey: v.input("browserStatic"), hostKey: Data(hex: v.hostPublic))
            #expect(throws: ChannelReject.badHandshake) { try connect.accept(bytes) }
        }
        var (_, host) = try v.peers()
        #expect(throws: ChannelReject.badHandshake) { try host.receive(Data(repeating: 6, count: ChannelLimits.maxFrame + 1)) }
        #expect(throws: ChannelReject.badHandshake) { try ChannelFrame.rejection(Data([7, 255])) }
    }

    @Test func recordCreditExhaustionResumesAndMaximumMessageCompletes() throws {
        var (client, host) = try ChannelVector.load().peers()
        let message = Data(repeating: 42, count: ChannelLimits.maxMessage)
        try client.queue(message)
        #expect(throws: ChannelReject.badHandshake) { try client.queue(Data([0])) }
        var frames = [Data]()
        while let frame = try client.nextFrame() { frames.append(frame) }
        #expect(client.sendCredit == 0 && client.sending)
        #expect(client.queuedBytes == ChannelLimits.maxMessage - ChannelLimits.initialCredit)
        #expect(frames.allSatisfy { $0.count <= ChannelLimits.maxFrame })
        for frame in frames { #expect(try host.receive(frame) == nil) }
        let credit = try host.nextFrame()
        _ = try client.receive(#require(credit))
        var received: Records.Received?
        while let frame = try client.nextFrame() { if let complete = try host.receive(frame) { received = complete } }
        let completed = try #require(received)
        #expect(completed.data == message && !client.sending)
        host.handled(completed.receipt)
        let finalCredit = try host.nextFrame()
        _ = try client.receive(#require(finalCredit))
        #expect(client.sendCredit == ChannelLimits.initialCredit)
        #expect(throws: ChannelReject.badHandshake) { try client.queue(Data(repeating: 0, count: ChannelLimits.maxMessage + 1)) }
    }

    @Test func invalidRecordsOverflowAndHandlingOrderAreRejected() throws {
        let v = try ChannelVector.load()
        for plain in [Data(), Data([9]), Data([2, 0]), Data([2, 0, 0, 0, 0]), Data([2, 255, 255, 255, 255])] {
            let t = try v.transport()
            var peer = t.receiving
            var client = Records(t)
            #expect(throws: ChannelReject.badHandshake) { try client.receive(ChannelFrame.make(.data, peer.seal(plain))) }
        }
        let t = try v.transport()
        var peer = t.receiving
        var client = Records(t)
        let first = try #require(try client.receive(ChannelFrame.make(.data, peer.seal(Data([1, 42])))))
        let second = try #require(try client.receive(ChannelFrame.make(.data, peer.seal(Data([1, 43])))))
        #expect(first.data == Data([42]) && second.data == Data([43]))
        client.handled(second.receipt)
        #expect(try client.nextFrame() == nil)
        client.handled(first.receipt)
        #expect(try client.nextFrame() == nil)
        var (_, receiver) = try v.peers()
        var sender = try v.transport().sending
        var rejected = false
        for _ in 0..<17 {
            let record = Data([0]) + Data(repeating: 42, count: ChannelLimits.maxRecordBody)
            do { _ = try receiver.receive(ChannelFrame.make(.data, sender.seal(record))) }
            catch { rejected = true; break }
            while try receiver.nextFrame() != nil {}
        }
        #expect(rejected)
        var (_, exhausted) = try v.peers()
        var malicious = try v.transport().sending
        for _ in 0..<16 {
            let record = Data([0]) + Data(repeating: 0, count: 32 * 1024)
            #expect(try exhausted.receive(ChannelFrame.make(.data, malicious.seal(record))) == nil)
        }
        #expect(throws: ChannelReject.badHandshake) { try exhausted.receive(ChannelFrame.make(.data, malicious.seal(Data([0, 1])))) }
    }

    @Test func creditThresholdHandledFlushEmptyMessagesAndAuthentication() throws {
        let t = try ChannelVector.load().transport()
        var sender = t.receiving
        var client = Records(t)
        let part = Data([0]) + Data(repeating: 0, count: 32 * 1024)
        #expect(try client.receive(ChannelFrame.make(.data, sender.seal(part))) == nil)
        #expect(try client.nextFrame() == nil)
        #expect(try client.receive(ChannelFrame.make(.data, sender.seal(part))) == nil)
        let pendingGrant = try client.nextFrame()
        let grant = try #require(pendingGrant)
        var peerRead = t.sending
        #expect(try peerRead.open(Data(grant.dropFirst())) == Data([2, 0, 1, 0, 0]))
        var (a, b) = try ChannelVector.load().peers()
        try a.queue(Data())
        let emptyFrame = try #require(try a.nextFrame())
        let emptyReceived = try #require(try b.receive(emptyFrame))
        #expect(emptyReceived.data == Data())
        b.handled(emptyReceived.receipt)
        #expect(try b.nextFrame() == nil)
        try a.queue(Data("message".utf8))
        let pendingData = try a.nextFrame()
        var data = try #require(pendingData)
        data[data.count - 1] ^= 1
        #expect(throws: ChannelReject.badHandshake) { try b.receive(data) }
        #expect(throws: ChannelReject.badHandshake) { try b.receive(Data([2])) }
    }

    @Test func frameCostCreditThresholdInFlightBoundAndOutOfOrderReceipts() throws {
        var (a, b) = try ChannelVector.load().peers()
        var pendingReceipts = [Records.Receipt]()
        // 790 * 83 = 65,570 >= 64 KiB frame cost, while payload bytes stay tiny (790 B).
        for _ in 0..<790 {
            try a.queue(Data([42]))
            let frame = try #require(try a.nextFrame())
            let rec = try #require(try b.receive(frame))
            pendingReceipts.append(rec.receipt)
        }
        #expect(try b.nextFrame() == nil)
        for receipt in pendingReceipts.reversed().dropLast() {
            b.handled(receipt)
        }
        #expect(try b.nextFrame() == nil)
        b.handled(pendingReceipts[0])
        let grant = try #require(try b.nextFrame())
        #expect(try a.receive(grant) == nil)
        #expect(a.sendCredit == ChannelLimits.initialCredit && a.inFlightCost == 0)

        // Cap uncredited frames in flight at 768 KiB of frame cost on tiny messages before sendCredit (512 KiB) runs out.
        var (sender, receiver) = try ChannelVector.load().peers()
        var receipts = [Records.Receipt]()
        while sender.inFlightCost + 83 <= ChannelLimits.maxInFlight {
            try sender.queue(Data([1]))
            let frame = try #require(try sender.nextFrame())
            let rec = try #require(try receiver.receive(frame))
            receipts.append(rec.receipt)
        }
        #expect(receipts.count == ChannelLimits.maxInFlight / 83)
        #expect(sender.sendCredit > 0)
        try sender.queue(Data([2]))
        #expect(try sender.nextFrame() == nil)
        for receipt in receipts.prefix(790) { receiver.handled(receipt) }
        let popGrant = try #require(try receiver.nextFrame())
        #expect(try sender.receive(popGrant) == nil)
        let resumed = try #require(try sender.nextFrame())
        let unpacked = try #require(try receiver.receive(resumed))
        #expect(unpacked.data == Data([2]))
    }

    @Test func secretDescriptionsAreRedacted() throws {
        let v = try ChannelVector.load()
        let (pair, _) = try v.start()
        let (channel, _) = try v.channel()
        let (records, _) = try v.peers()
        for text in [
            String(describing: pair),
            String(reflecting: pair),
            String(describing: channel),
            String(reflecting: channel),
            String(describing: records),
            String(describing: try v.transport()),
            String(reflecting: try v.transport()),
            String(describing: PairingSecret(mode: .pin, value: "012345")),
            String(reflecting: PairingSecret(mode: .pin, value: "012345")),
        ] {
            #expect(!text.contains("012345"))
            #expect(text.contains("[redacted]"))
        }
    }

    @Test func mismatchedExpectedFingerprintRejectsBeforePairFinish() throws {
        let v = try ChannelVector.load()
        let expected = ComputerFingerprint.format(Data(hex: v.hostPublic))
        let wrong = ComputerFingerprint.format(Data(repeating: 0xab, count: 32))
        #expect(expected != wrong)

        var (matching, _) = try v.channel(mode: .pin, expectedFingerprint: expected)
        #expect(try matching.receive(Data(hex: v.pair[1])) == .send(Data(hex: v.pair[2])))

        var (mismatched, _) = try v.channel(mode: .pin, expectedFingerprint: wrong)
        #expect(throws: HostKeyMismatchError()) {
            try mismatched.receive(Data(hex: v.pair[1]))
        }
        #expect(mismatched.trustedHostKey == nil)
        #expect(throws: ChannelReject.badHandshake) {
            try mismatched.queue(Data("after-mismatch".utf8))
        }
    }

    @Test func pairLinkOpenerUsesDistinctKindPrologueAndMatchesDesktopContract() throws {
        let secret = "QkJCQkJCQkJCQkJCQkJCQg"
        let browserStatic = Data(repeating: 1, count: 32)
        let hostStatic = Data(repeating: 2, count: 32)
        let browserEphemeral = Data(repeating: 3, count: 32)
        let hostEphemeral = Data(repeating: 4, count: 32)
        let sid = Data(repeating: 5, count: 16)
        let browserScalar = Data(repeating: 6, count: 32)
        let hostScalar = Data(repeating: 7, count: 32)

        let (_, pinFrame) = try BrowserPair.start(
            mode: .pin,
            privateKey: browserStatic,
            secret: secret,
            sid: sid,
            scalar: browserScalar,
            fixedEphemeral: browserEphemeral
        )
        var (clientLink, linkFrame) = try BrowserPair.start(
            mode: .link,
            privateKey: browserStatic,
            secret: secret,
            sid: sid,
            scalar: browserScalar,
            fixedEphemeral: browserEphemeral
        )
        // Full 97-byte opener expectations derived independently from RFC 9496 Ristretto255 + CPace + Noise_XXpsk3
        // for the inputs in desktop runner-core channel/tests.rs (pair_link_uses_distinct_opener_and_prologue_from_pin).
        // The same independent derivation reproduces Fixtures/companion/cpace-b3.json and Fixtures/companion/channel.json pair[0].
        let expectedPinOpener = Data(hex:
            "03"
            + "05050505050505050505050505050505"
            + "767f06109d72f9db0f60c146a26f53dae7cc991e745dc6c7a32888d9a7554943"
            + "5dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22"
            + "3d4296f324bbf70f1ad33fba43b30991"
        )
        let expectedLinkOpener = Data(hex:
            "08"
            + "05050505050505050505050505050505"
            + "aca575b298a1ca4b186f67d719cb7b6e96fc4d23bfdf56237788361c4eed8a33"
            + "5dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22"
            + "994f8ac01ed5a37914c25a07fbb2947a"
        )
        #expect(pinFrame.count == 97)
        #expect(linkFrame.count == 97)
        #expect(pinFrame.first == 0x03)
        #expect(linkFrame.first == 0x08)
        #expect(pinFrame == expectedPinOpener)
        #expect(linkFrame == expectedLinkOpener)
        // Distinct prologue yields a distinct CPace share and a distinct Noise message-1 tag.
        #expect(pinFrame.subdata(in: 17..<49) != linkFrame.subdata(in: 17..<49))
        #expect(pinFrame.subdata(in: 81..<97) != linkFrame.subdata(in: 81..<97))

        // Helper mirroring desktop HostPair::start_mode / HostPair::finish.
        struct HostPairResponder {
            var noise: NoiseHandshake
            var cpace: Cpace
            var sid: Data
            var clientShare: Data

            static func start(
                mode: PairMode,
                hostStatic: Data,
                hostEphemeral: Data,
                secret: String,
                frame: Data,
                scalar: Data
            ) throws -> (Self, Data) {
                let input = try ChannelFrame.body(frame, kind: mode.kind)
                guard input.count == 96 else { throw ChannelReject.badHandshake }
                let sid = input.subdata(in: 0..<16)
                let ya = input.subdata(in: 16..<48)
                let remoteE = input.subdata(in: 48..<80)
                let tag = input.subdata(in: 80..<96)
                let cpace = try Cpace(password: Data(secret.utf8), context: mode.prologue, sid: sid, scalar: scalar)
                var noise = try NoiseHandshake(pairing: mode, privateKey: hostStatic, fixedEphemeral: hostEphemeral)
                noise.mixHash(remoteE)
                noise.mixKey(remoteE)
                guard try noise.decrypt(tag).isEmpty else { throw ChannelReject.badHandshake }
                let e = noise.ephemeral.publicKey.rawRepresentation
                noise.mixHash(e)
                noise.mixKey(e)
                try noise.dh(noise.ephemeral, remoteE)
                let encS = try noise.encrypt(noise.local.publicKey.rawRepresentation)
                try noise.dh(noise.local, remoteE)
                let emptyTag = try noise.encrypt(Data())
                let reply = ChannelFrame.make(.pairReply, cpace.share + e + encS + emptyTag)
                return (Self(noise: noise, cpace: cpace, sid: sid, clientShare: ya), reply)
            }

            mutating func finish(frame: Data) throws -> (NoiseTransport, String) {
                let input = try ChannelFrame.body(frame, kind: .pairFinish)
                guard input.count >= 64 else { throw ChannelReject.badHandshake }
                let remoteS = try noise.decrypt(input.subdata(in: 0..<48))
                try noise.dh(noise.ephemeral, remoteS)
                let isk = try cpace.isk(peer: clientShare, sid: sid, initiator: false)
                noise.mixPSK(Data(isk.prefix(32)))
                let plain: Data
                do {
                    plain = try noise.decrypt(input.subdata(in: 48..<input.count))
                } catch {
                    throw ChannelReject.wrongPin
                }
                struct Payload: Decodable { let name: String }
                let decoded = try JSONDecoder().decode(Payload.self, from: plain)
                let split = noise.split()
                return (NoiseTransport(sending: split.receiving, receiving: split.sending), decoded.name)
            }
        }

        // Mismatched opener kinds are rejected immediately.
        #expect(throws: ChannelReject.badHandshake) {
            _ = try HostPairResponder.start(mode: .pin, hostStatic: hostStatic, hostEphemeral: hostEphemeral, secret: secret, frame: linkFrame, scalar: hostScalar)
        }
        #expect(throws: ChannelReject.badHandshake) {
            _ = try HostPairResponder.start(mode: .link, hostStatic: hostStatic, hostEphemeral: hostEphemeral, secret: secret, frame: pinFrame, scalar: hostScalar)
        }

        // Domain separation: rewriting byte 0 between 0x03 and 0x08 fails immediately on message 1.
        var forgedAsLink = pinFrame
        forgedAsLink[0] = ChannelFrame.Kind.pairLink.rawValue
        #expect(throws: ChannelReject.badHandshake) {
            _ = try HostPairResponder.start(mode: .link, hostStatic: hostStatic, hostEphemeral: hostEphemeral, secret: secret, frame: forgedAsLink, scalar: hostScalar)
        }
        var forgedAsPin = linkFrame
        forgedAsPin[0] = ChannelFrame.Kind.pair.rawValue
        #expect(throws: ChannelReject.badHandshake) {
            _ = try HostPairResponder.start(mode: .pin, hostStatic: hostStatic, hostEphemeral: hostEphemeral, secret: secret, frame: forgedAsPin, scalar: hostScalar)
        }

        // Full PairLink round-trip succeeds and establishes working bidirectional Noise transport.
        var (hostLink, reply) = try HostPairResponder.start(
            mode: .link,
            hostStatic: hostStatic,
            hostEphemeral: hostEphemeral,
            secret: secret,
            frame: linkFrame,
            scalar: hostScalar
        )
        #expect(reply.first == ChannelFrame.Kind.pairReply.rawValue)
        var (clientTransport, finish, hostPublic) = try clientLink.finish(reply, name: "Studio")
        #expect(finish.first == ChannelFrame.Kind.pairFinish.rawValue)
        let (hostTransport, clientName) = try hostLink.finish(frame: finish)
        #expect(clientName == "Studio")
        let expectedHostPublic = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hostStatic).publicKey.rawRepresentation
        #expect(hostPublic == expectedHostPublic)
        var ht = hostTransport
        let sealed = try ChannelFrame.make(.data, clientTransport.sending.seal(Data([1, 99])))
        #expect(try ht.receiving.open(Data(sealed.dropFirst())) == Data([1, 99]))

        // Wrong link secret fails with ChannelReject.wrongPin.
        var (wrongClient, wrongOpen) = try BrowserPair.start(
            mode: .link,
            privateKey: browserStatic,
            secret: "AAAAAAAAAAAAAAAAAAAAAA",
            sid: sid,
            scalar: browserScalar,
            fixedEphemeral: browserEphemeral
        )
        var (hostWrong, wrongReply) = try HostPairResponder.start(
            mode: .link,
            hostStatic: hostStatic,
            hostEphemeral: hostEphemeral,
            secret: secret,
            frame: wrongOpen,
            scalar: hostScalar
        )
        let (_, wrongFinish, _) = try wrongClient.finish(wrongReply, name: "Studio")
        #expect(throws: ChannelReject.wrongPin) {
            _ = try hostWrong.finish(frame: wrongFinish)
        }

        // Pre-pairFinish fingerprint mismatch stops PairLink before emitting pairFinish.
        let wrongFingerprint = ComputerFingerprint.format(Data(repeating: 0xef, count: 32))
        var (linkChannel, _) = try SecureChannel.pair(
            mode: .link,
            privateKey: browserStatic,
            secret: secret,
            name: "Studio",
            expectedFingerprint: wrongFingerprint,
            fixedSID: sid,
            fixedScalar: browserScalar,
            fixedEphemeral: browserEphemeral
        )
        #expect(throws: HostKeyMismatchError()) {
            _ = try linkChannel.receive(reply)
        }
        #expect(linkChannel.trustedHostKey == nil)
    }
}
