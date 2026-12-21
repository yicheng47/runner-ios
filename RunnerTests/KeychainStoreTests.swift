import CryptoKit
import Foundation
import Testing
@testable import Runner

struct KeychainStoreTests {
    @Test func credentialAndComputersRoundTripUpdateDeleteAndStayIsolated() throws {
        let service = "RunnerTests.Keychain.\(UUID().uuidString)"
        let store = KeychainStore(service: service)
        let other = KeychainStore(service: service + ".other")
        let a = PairedComputer(privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                               publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                               name: "Mac Studio", pairedAt: Date(timeIntervalSince1970: 1_792_987_200))
        let b = PairedComputer(privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                               publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                               name: "PC", pairedAt: a.pairedAt)
        defer {
            try? store.deleteDeviceCredential()
            try? other.deleteDeviceCredential()
            try? store.deleteComputer(fingerprint: a.fingerprint)
            try? store.deleteComputer(fingerprint: b.fingerprint)
        }
        #expect(try store.deviceCredential() == nil)
        #expect(try store.computer(fingerprint: a.fingerprint) == nil)
        try store.saveDeviceCredential("first")
        try store.saveDeviceCredential("replacement")
        try other.saveDeviceCredential("other")
        #expect(try store.deviceCredential() == "replacement")
        #expect(try other.deviceCredential() == "other")
        try store.saveComputer(a)
        try store.saveComputer(b)
        #expect(try store.computer(fingerprint: a.fingerprint) == a)
        #expect(try store.computer(fingerprint: b.fingerprint) == b)
        #expect(try other.computer(fingerprint: a.fingerprint) == nil)
        var renamed = a
        renamed.name = "Renamed Mac"
        try store.saveComputer(renamed)
        #expect(try store.computer(fingerprint: a.fingerprint) == renamed)
        try store.deleteComputer(fingerprint: a.fingerprint)
        try store.deleteComputer(fingerprint: a.fingerprint)
        #expect(try store.computer(fingerprint: a.fingerprint) == nil)
        #expect(try store.computer(fingerprint: b.fingerprint) == b)
        try store.deleteComputer(fingerprint: b.fingerprint)
        try store.deleteDeviceCredential()
        #expect(try store.deviceCredential() == nil)
        #expect(try other.deviceCredential() == "other")
        try other.deleteDeviceCredential()
        #expect(try other.deviceCredential() == nil)
    }

    @Test func invalidKeysAreNotStored() throws {
        let store = KeychainStore(service: "RunnerTests.Keychain.\(UUID().uuidString)")
        let computer = PairedComputer(privateKey: Data([1]), publicKey: Data(repeating: 2, count: 32), name: "Bad", pairedAt: Date())
        defer { try? store.deleteComputer(fingerprint: computer.fingerprint) }
        #expect(throws: KeychainStore.StoreError.invalidKey) { try store.saveComputer(computer) }
        #expect(try store.computer(fingerprint: computer.fingerprint) == nil)
    }

    @Test func fingerprintMatchesPinnedChannelExample() {
        let key = Data(hex: "ce8d3ad1ccb633ec7b70c17814a5c76ecd029685050d344745ba05870e587d59")
        #expect(ComputerFingerprint.format(key) == "cfa5 70c6 53bd 212b 10a9")
    }

    @Test func upstreamFingerprintFindsPairedComputerByDirectoryValue() throws {
        let store = KeychainStore(service: "RunnerTests.Keychain.\(UUID().uuidString)")
        let key = Data((0..<32).map(UInt8.init))
        let directoryFingerprint = "630d cd29 66c4 3366 9112"
        #expect(ComputerFingerprint.format(key) == directoryFingerprint)
        let computer = PairedComputer(privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                                      publicKey: key, name: "Directory Mac", pairedAt: Date())
        defer { try? store.deleteComputer(fingerprint: directoryFingerprint) }
        try store.saveComputer(computer)
        #expect(try store.computer(fingerprint: directoryFingerprint) == computer)
        try store.deleteComputer(fingerprint: directoryFingerprint)
        #expect(try store.computer(fingerprint: directoryFingerprint) == nil)
    }
}
