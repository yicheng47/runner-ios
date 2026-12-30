import CryptoKit
import Foundation
import Security

struct PairedComputer: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let privateKey: Data
    let publicKey: Data
    var name: String
    let pairedAt: Date
    var fingerprint: String { ComputerFingerprint.format(publicKey) }
    var description: String { "PairedComputer([redacted])" }
    var debugDescription: String { description }
}

enum ComputerFingerprint {
    static func format(_ publicKey: Data) -> String {
        let hex = SHA256.hash(data: publicKey).prefix(10).map { String(format: "%02x", $0) }.joined()
        return stride(from: 0, to: 20, by: 4).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return String(hex[start..<hex.index(start, offsetBy: 4)])
        }.joined(separator: " ")
    }

    static func isValid(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 24 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index % 5 == 4 {
                if byte != 0x20 { return false }
            } else {
                let isLowerHex = (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
                if !isLowerHex { return false }
            }
        }
        return true
    }

    static func compact(_ value: String) -> String? {
        guard isValid(value) else { return nil }
        return String(value.filter { $0 != " " })
    }

    static func expand(_ hex: String) -> String? {
        let bytes = Array(hex.utf8)
        guard bytes.count == 20,
              bytes.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
        else { return nil }
        return stride(from: 0, to: 20, by: 4).map { offset in
            String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
        }.joined(separator: " ")
    }
}

struct KeychainStore {
    enum StoreError: Error, Equatable { case status(OSStatus), invalidKey }
    private let service: String
    private let copyItem: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    private let updateItem: @Sendable (CFDictionary, CFDictionary) -> OSStatus
    private let deleteItem: @Sendable (CFDictionary) -> OSStatus
    init(
        service: String = "com.wycstudios.runner.ios.credentials",
        copyItem: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching,
        updateItem: @escaping @Sendable (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate,
        deleteItem: @escaping @Sendable (CFDictionary) -> OSStatus = SecItemDelete
    ) {
        self.service = service
        self.copyItem = copyItem
        self.updateItem = updateItem
        self.deleteItem = deleteItem
    }

    func deviceCredential() throws -> String? {
        guard let data = try read(account: "device") else { return nil }
        guard let credential = String(data: data, encoding: .utf8) else { throw StoreError.status(errSecDecode) }
        return credential
    }
    func saveDeviceCredential(_ credential: String) throws { try write(Data(credential.utf8), account: "device") }
    func deleteDeviceCredential() throws {
        try delete(account: "device")
        // Once the credential is gone, startup ignores any leftover identity and sign-in replaces it.
        try? delete(account: "deviceIdentity")
    }
    func deviceIdentity() throws -> DeviceIdentity? {
        try read(account: "deviceIdentity").map { try JSONDecoder().decode(DeviceIdentity.self, from: $0) }
    }
    func saveDeviceIdentity(_ identity: DeviceIdentity) throws { try write(JSONEncoder().encode(identity), account: "deviceIdentity") }
    func pendingSignOuts() throws -> [String] {
        try read(account: "pendingSignOuts").map { try JSONDecoder().decode([String].self, from: $0) } ?? []
    }
    func savePendingSignOuts(_ credentials: [String]) throws {
        if credentials.isEmpty { try delete(account: "pendingSignOuts") }
        else { try write(JSONEncoder().encode(credentials), account: "pendingSignOuts") }
    }

    func computer(fingerprint: String) throws -> PairedComputer? {
        guard let data = try read(account: "computer.\(fingerprint)") else { return nil }
        let computer = try JSONDecoder().decode(PairedComputer.self, from: data)
        guard computer.privateKey.count == 32, computer.publicKey.count == 32, computer.fingerprint == fingerprint else {
            throw StoreError.invalidKey
        }
        return computer
    }
    func saveComputer(_ computer: PairedComputer) throws {
        guard computer.privateKey.count == 32, computer.publicKey.count == 32 else { throw StoreError.invalidKey }
        try write(JSONEncoder().encode(computer), account: "computer.\(computer.fingerprint)")
    }
    func deleteComputer(fingerprint: String) throws { try delete(account: "computer.\(fingerprint)") }

    func heartbeatBinding() throws -> Data? { try read(account: "heartbeatBinding") }
    func setHeartbeatBinding(_ digest: Data?) throws {
        if let digest { try write(digest, account: "heartbeatBinding") }
        else { try delete(account: "heartbeatBinding") }
    }

    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }
    private func read(account: String) throws -> Data? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = copyItem(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StoreError.status(status) }
        guard let data = result as? Data else { throw StoreError.status(errSecDecode) }
        return data
    }
    private func write(_ data: Data, account: String) throws {
        let query = query(account: account)
        let attributes = [kSecValueData as String: data,
                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as [String: Any]
        let status = updateItem(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            guard status == errSecSuccess else { throw StoreError.status(status) }
        } else if status != errSecSuccess { throw StoreError.status(status) }
    }
    private func delete(account: String) throws {
        let status = deleteItem(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StoreError.status(status) }
    }
}
