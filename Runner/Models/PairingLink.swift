import Darwin
import Foundation

enum CanonicalOrigin {
    static let defaultOrigin = "https://runner.yeelinks.com.cn"

    static func canonicalize(_ value: String) -> String? {
        guard !value.isEmpty,
              !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f }),
              let components = URLComponents(string: value),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil
        else { return nil }

        let path = components.percentEncodedPath
        guard path.isEmpty || path == "/" else { return nil }

        let host = rawHost.lowercased()
        let isLocalhost = host == "localhost" || host == "127.0.0.1"
        guard rawScheme == "https" || (rawScheme == "http" && isLocalhost) else { return nil }

        if rawHost.contains(":") {
            // IPv6 literals are valid only under https and must be bracketed in the authority.
            guard rawScheme == "https", value.contains("[\(rawHost)]") || value.lowercased().contains("[\(host)]") else { return nil }
        }

        // Reject empty explicit port like "https://example.com:".
        if let schemeRange = value.range(of: "://") {
            let afterScheme = value[schemeRange.upperBound...]
            let authority = afterScheme.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if authority.hasSuffix(":") { return nil }
        }

        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = components.port {
            let isDefaultPort = (rawScheme == "https" && port == 443) || (rawScheme == "http" && port == 80)
            if !isDefaultPort {
                return "\(rawScheme)://\(formattedHost):\(port)"
            }
        }
        return "\(rawScheme)://\(formattedHost)"
    }
}

enum RelayHostID {
    static func isValid(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
            && UInt64(value) != nil
    }
}

enum PairingLinkError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
    case invalidFormat
    case unsupportedVersion
    case invalidFingerprint
    case invalidSecret
    case missingRoute
    case invalidName
    case invalidLanAddress
    case invalidTailscaleAddress
    case invalidPort
    case invalidRelayHostId
    case invalidOrigin
    case duplicateParameter

    var message: String {
        switch self {
        case .invalidFormat: AppLocale.string("Enter a valid runner://pair link.")
        case .unsupportedVersion: AppLocale.string("This pairing link uses an unsupported version.")
        case .invalidFingerprint: AppLocale.string("This pairing link has an invalid host fingerprint.")
        case .invalidSecret: AppLocale.string("This pairing link has an invalid pairing secret.")
        case .missingRoute: AppLocale.string("This pairing link does not include any connection route.")
        case .invalidName: AppLocale.string("This pairing link has an invalid computer name.")
        case .invalidLanAddress: AppLocale.string("This pairing link has an invalid host address.")
        case .invalidTailscaleAddress: AppLocale.string("This pairing link has an invalid host address.")
        case .invalidPort: AppLocale.string("This pairing link has an invalid port.")
        case .invalidRelayHostId: AppLocale.string("This pairing link has an invalid relay host ID.")
        case .invalidOrigin: AppLocale.string("This pairing link has an invalid relay service origin.")
        case .duplicateParameter: AppLocale.string("This pairing link has duplicate parameters.")
        }
    }

    var errorDescription: String? { message }
    var description: String { message }
    var debugDescription: String { "PairingLinkError.\(caseName)" }

    private var caseName: String {
        switch self {
        case .invalidFormat: "invalidFormat"
        case .unsupportedVersion: "unsupportedVersion"
        case .invalidFingerprint: "invalidFingerprint"
        case .invalidSecret: "invalidSecret"
        case .missingRoute: "missingRoute"
        case .invalidName: "invalidName"
        case .invalidLanAddress: "invalidLanAddress"
        case .invalidTailscaleAddress: "invalidTailscaleAddress"
        case .invalidPort: "invalidPort"
        case .invalidRelayHostId: "invalidRelayHostId"
        case .invalidOrigin: "invalidOrigin"
        case .duplicateParameter: "duplicateParameter"
        }
    }
}

typealias PairingRouteKind = RouteKind

struct PairingLink: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let version: UInt8 = 1
    static let defaultDirectPort: UInt16 = 41920
    static let secretMinBytes = 16
    static let secretMaxBytes = 64
    static let defaultOrigin = CanonicalOrigin.defaultOrigin

    var fingerprint: String
    var secret: String
    var name: String?
    var lan: String?
    var tailscale: String?
    var port: UInt16
    var relayHostID: String?
    var origin: String

    init(
        fingerprint: String,
        secret: String,
        name: String? = nil,
        lan: String? = nil,
        tailscale: String? = nil,
        port: UInt16 = Self.defaultDirectPort,
        relayHostID: String? = nil,
        origin: String = Self.defaultOrigin
    ) {
        self.fingerprint = fingerprint
        self.secret = secret
        self.name = name
        self.lan = lan
        self.tailscale = tailscale
        self.port = port
        self.relayHostID = relayHostID
        self.origin = origin
    }

    var routes: [PairingRouteKind] {
        var result: [PairingRouteKind] = []
        if lan != nil { result.append(.lan) }
        if tailscale != nil { result.append(.tailscale) }
        if relayHostID != nil { result.append(.relay) }
        return result
    }

    var displayName: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return fingerprint
    }

    var description: String { debugDescription }

    var debugDescription: String {
        "PairingLink(fingerprint: \(String(reflecting: fingerprint)), secret: [redacted], name: \(String(reflecting: name)), lan: \(String(reflecting: lan)), tailscale: \(String(reflecting: tailscale)), port: \(port), relayHostID: \(String(reflecting: relayHostID)), origin: \(String(reflecting: origin)))"
    }

    func encode() throws -> String {
        guard let fpHex = ComputerFingerprint.compact(fingerprint) else {
            throw PairingLinkError.invalidFingerprint
        }
        try Self.validateSecret(secret)
        guard port != 0 else { throw PairingLinkError.invalidPort }
        guard lan != nil || tailscale != nil || relayHostID != nil else {
            throw PairingLinkError.missingRoute
        }
        guard let canonicalOrigin = CanonicalOrigin.canonicalize(origin) else {
            throw PairingLinkError.invalidOrigin
        }
        if let name { try Self.validateName(name) }
        if let lan { try Self.validateLan(lan) }
        if let tailscale { try Self.validateTailscale(tailscale) }
        if let relayHostID { try Self.validateRelayHostID(relayHostID) }

        var uri = "runner://pair?v=1"
        Self.appendParam(&uri, key: "fp", value: fpHex)
        Self.appendParam(&uri, key: "k", value: secret)
        if let name { Self.appendParam(&uri, key: "n", value: name) }
        if let lan { Self.appendParam(&uri, key: "lan", value: lan) }
        if let tailscale { Self.appendParam(&uri, key: "ts", value: tailscale) }
        if port != Self.defaultDirectPort { Self.appendParam(&uri, key: "p", value: String(port)) }
        if let relayHostID { Self.appendParam(&uri, key: "r", value: relayHostID) }
        if canonicalOrigin != Self.defaultOrigin { Self.appendParam(&uri, key: "o", value: canonicalOrigin) }
        return uri
    }

    static func parse(_ input: String) throws -> PairingLink {
        guard !input.isEmpty,
              !input.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f })
        else { throw PairingLinkError.invalidFormat }

        guard let schemeRange = input.range(of: "://") else {
            throw PairingLinkError.invalidFormat
        }
        let scheme = input[..<schemeRange.lowerBound].lowercased()
        guard scheme == "runner" else { throw PairingLinkError.invalidFormat }

        let remainder = input[schemeRange.upperBound...]
        guard !remainder.contains("#") else { throw PairingLinkError.invalidFormat }
        guard let queryMark = remainder.firstIndex(of: "?") else {
            throw PairingLinkError.invalidFormat
        }
        let authorityAndPath = remainder[..<queryMark]
        guard authorityAndPath == "pair" else {
            throw PairingLinkError.invalidFormat
        }

        let rawQuery = remainder[remainder.index(after: queryMark)...]

        var version: String?
        var fp: String?
        var secret: String?
        var name: String?
        var lan: String?
        var tailscale: String?
        var port: UInt16?
        var relayHostID: String?
        var origin: String?

        func setOnce<T>(_ slot: inout T?, _ value: T) throws {
            guard slot == nil else { throw PairingLinkError.duplicateParameter }
            slot = value
        }

        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: false) {
            if pair.isEmpty { continue }
            let rawKey: Substring
            let rawValue: Substring
            if let eq = pair.firstIndex(of: "=") {
                rawKey = pair[..<eq]
                rawValue = pair[pair.index(after: eq)...]
            } else {
                rawKey = pair
                rawValue = ""
            }
            let key = decodeFormComponent(rawKey)
            let value = decodeFormComponent(rawValue)
            switch key {
            case "v":
                try setOnce(&version, value)
            case "fp":
                guard let expanded = ComputerFingerprint.expand(value) else {
                    throw PairingLinkError.invalidFingerprint
                }
                try setOnce(&fp, expanded)
            case "k":
                try validateSecret(value)
                try setOnce(&secret, value)
            case "n":
                try validateName(value)
                try setOnce(&name, value)
            case "lan":
                try validateLan(value)
                try setOnce(&lan, value)
            case "ts":
                try validateTailscale(value)
                try setOnce(&tailscale, value)
            case "p":
                let parsedPort = try parsePort(value)
                try setOnce(&port, parsedPort)
            case "r":
                try validateRelayHostID(value)
                try setOnce(&relayHostID, value)
            case "o":
                guard let canonical = CanonicalOrigin.canonicalize(value) else {
                    throw PairingLinkError.invalidOrigin
                }
                try setOnce(&origin, canonical)
            default:
                break
            }
        }

        switch version {
        case "1": break
        case .some: throw PairingLinkError.unsupportedVersion
        case .none: throw PairingLinkError.invalidFormat
        }
        guard let fingerprint = fp else { throw PairingLinkError.invalidFingerprint }
        guard let secret else { throw PairingLinkError.invalidSecret }
        guard lan != nil || tailscale != nil || relayHostID != nil else {
            throw PairingLinkError.missingRoute
        }

        return PairingLink(
            fingerprint: fingerprint,
            secret: secret,
            name: name,
            lan: lan,
            tailscale: tailscale,
            port: port ?? defaultDirectPort,
            relayHostID: relayHostID,
            origin: origin ?? defaultOrigin
        )
    }

    static func redact(_ value: String) -> String {
        var out = ""
        var remaining = value[...]
        while let range = remaining.range(of: "rhc_") {
            out.append(contentsOf: remaining[..<range.lowerBound])
            out.append("[redacted]")
            let token = remaining[range.upperBound...]
            let end = token.firstIndex { character in
                guard let ascii = character.asciiValue else { return true }
                let isAlnum = (ascii >= 48 && ascii <= 57) || (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
                return !isAlnum && ascii != 95 && ascii != 45
            } ?? token.endIndex
            remaining = token[end...]
        }
        out.append(contentsOf: remaining)
        return redactPairingSecrets(out)
    }

    private static func redactPairingSecrets(_ value: String) -> String {
        var out = ""
        var remaining = value[...]
        let needle = "runner://pair?"
        while let start = remaining.range(of: needle, options: .caseInsensitive) {
            out.append(contentsOf: remaining[..<start.lowerBound])
            let rest = remaining[start.lowerBound...]
            let uriEnd = rest.firstIndex { character in
                character.isWhitespace || character == "\"" || character == "'" || character == ")" || character == "]" || character == ">"
            } ?? rest.endIndex
            let uri = rest[..<uriEnd]
            let queryStart = uri.index(uri.startIndex, offsetBy: needle.count)
            out.append(contentsOf: uri[..<queryStart])
            let queryAndFrag = uri[queryStart...]
            let query: Substring
            let frag: Substring
            if let hash = queryAndFrag.firstIndex(of: "#") {
                query = queryAndFrag[..<hash]
                frag = queryAndFrag[hash...]
            } else {
                query = queryAndFrag
                frag = ""
            }
            for (index, segment) in query.split(separator: "&", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { out.append("&") }
                if let eq = segment.firstIndex(of: "=") {
                    let rawKey = segment[..<eq]
                    if decodePercentBytes(rawKey) == Data("k".utf8) {
                        out.append(contentsOf: rawKey)
                        out.append("=[redacted]")
                        continue
                    }
                }
                out.append(contentsOf: segment)
            }
            out.append(contentsOf: frag)
            remaining = rest[uriEnd...]
        }
        out.append(contentsOf: remaining)
        return out
    }

    private static func decodeFormComponent(_ input: Substring) -> String {
        let bytes = decodePercentBytes(input, plusAsSpace: true)
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func decodePercentBytes(_ input: Substring, plusAsSpace: Bool = false) -> Data {
        let raw = Array(input.utf8)
        var out = Data()
        out.reserveCapacity(raw.count)
        var index = 0
        while index < raw.count {
            let byte = raw[index]
            if plusAsSpace && byte == 0x2b {
                out.append(0x20)
                index += 1
            } else if byte == 0x25, index + 2 < raw.count,
                      let hi = hexNibble(raw[index + 1]),
                      let lo = hexNibble(raw[index + 2]) {
                out.append((hi << 4) | lo)
                index += 3
            } else {
                out.append(byte)
                index += 1
            }
        }
        return out
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    private static func appendParam(_ uri: inout String, key: String, value: String) {
        uri.append("&")
        uri.append(key)
        uri.append("=")
        let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
        for byte in value.utf8 {
            let isUnreserved = (byte >= 48 && byte <= 57)
                || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122)
                || byte == 45 || byte == 46 || byte == 95 || byte == 126
            if isUnreserved {
                uri.append(Character(UnicodeScalar(byte)))
            } else {
                uri.append("%")
                uri.append(Character(UnicodeScalar(hex[Int(byte >> 4)])))
                uri.append(Character(UnicodeScalar(hex[Int(byte & 0x0f)])))
            }
        }
    }

    private static func validateSecret(_ value: String) throws {
        guard !value.isEmpty,
              let decoded = decodeBase64URLNoPad(value),
              (secretMinBytes...secretMaxBytes).contains(decoded.count)
        else { throw PairingLinkError.invalidSecret }
    }

    static func decodeBase64URLNoPad(_ value: String) -> Data? {
        let bytes = Array(value.utf8)
        let remainder = bytes.count % 4
        guard !bytes.isEmpty, remainder != 1 else { return nil }

        var values = [UInt8]()
        values.reserveCapacity(bytes.count)
        for byte in bytes {
            let decoded: UInt8
            switch byte {
            case 65...90: decoded = byte - 65
            case 97...122: decoded = byte - 71
            case 48...57: decoded = byte + 4
            case 45: decoded = 62 // '-'
            case 95: decoded = 63 // '_'
            default: return nil
            }
            values.append(decoded)
        }

        // Reject non-canonical trailing bits, matching Rust base64 URL_SAFE_NO_PAD.
        if remainder == 2 && (values[values.count - 1] & 0x0f) != 0 { return nil }
        if remainder == 3 && (values[values.count - 1] & 0x03) != 0 { return nil }

        var out = Data()
        out.reserveCapacity((values.count / 4) * 3 + (remainder == 0 ? 0 : remainder - 1))
        var index = 0
        while index + 4 <= values.count {
            let a = values[index], b = values[index + 1], c = values[index + 2], d = values[index + 3]
            out.append((a << 2) | (b >> 4))
            out.append(((b & 0x0f) << 4) | (c >> 2))
            out.append(((c & 0x03) << 6) | d)
            index += 4
        }
        if remainder == 2 {
            let a = values[index], b = values[index + 1]
            out.append((a << 2) | (b >> 4))
        } else if remainder == 3 {
            let a = values[index], b = values[index + 1], c = values[index + 2]
            out.append((a << 2) | (b >> 4))
            out.append(((b & 0x0f) << 4) | (c >> 2))
        }
        return out
    }

    static func encodeBase64URLNoPad(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func validateName(_ value: String) throws {
        guard !value.isEmpty,
              value.utf8.count <= 255,
              !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw PairingLinkError.invalidName }
    }

    private static func isIPAddress(_ value: String) -> Bool {
        guard !value.isEmpty, !value.utf8.contains(0) else { return false }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, value, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, value, &ipv6) == 1
    }

    private static func validateLan(_ value: String) throws {
        guard isIPAddress(value) else { throw PairingLinkError.invalidLanAddress }
    }

    private static func validateTailscale(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 253 else {
            throw PairingLinkError.invalidTailscaleAddress
        }
        if isIPAddress(value) { return }
        guard !value.hasPrefix("."), !value.hasSuffix(".") else {
            throw PairingLinkError.invalidTailscaleAddress
        }
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty,
                  label.utf8.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.utf8.allSatisfy({ byte in
                      (byte >= 48 && byte <= 57)
                          || (byte >= 65 && byte <= 90)
                          || (byte >= 97 && byte <= 122)
                          || byte == 45
                  })
            else { throw PairingLinkError.invalidTailscaleAddress }
        }
    }

    private static func parsePort(_ value: String) throws -> UInt16 {
        guard !value.isEmpty,
              value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let parsed = UInt16(value),
              parsed != 0,
              String(parsed) == value
        else { throw PairingLinkError.invalidPort }
        return parsed
    }

    private static func validateRelayHostID(_ value: String) throws {
        guard RelayHostID.isValid(value) else { throw PairingLinkError.invalidRelayHostId }
    }
}
