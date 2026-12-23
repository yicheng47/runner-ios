import Foundation

enum Companion {}

protocol WireFallback: RawRepresentable, Sendable where RawValue == String {
    static var fallback: Self { get }
}

struct WireValue<Value: WireFallback>: Codable, Equatable, Hashable, Sendable {
    let rawValue: String
    var effective: Value { Value(rawValue: rawValue) ?? Value.fallback }

    init(_ value: Value) { rawValue = value.rawValue }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// Rust Option fields normally serialize as null; only explicitly skipped fields disappear.
@propertyWrapper struct WireOptional<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    var wrappedValue: Value?
    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try container.decode(Value.self)
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

extension WireOptional: Hashable where Value: Hashable {}

extension KeyedDecodingContainer {
    func decode<T>(_ type: WireOptional<T>.Type, forKey key: Key) throws -> WireOptional<T> {
        try decodeIfPresent(type, forKey: key) ?? WireOptional(wrappedValue: nil)
    }
}

indirect enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), integer(Int64), unsigned(UInt64), number(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(UInt64.self) { self = .unsigned(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        if case .object(let fields) = self {
            try fields.encode(to: encoder)
            return
        }
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .unsigned(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object: break
        }
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

extension Companion {
    enum Status: String, WireFallback { case needsYou, working, idle, starting, stopped, error; static let fallback = Self.idle }
    enum NeedsYouReason: String, WireFallback { case approval, answer, unknown; static let fallback = Self.unknown }
    enum MissionState: String, WireFallback { case running, stopped; static let fallback = Self.stopped }
    enum MissionPhase: String, WireFallback { case needsYou, failed, interrupted, working, settled, ended, unknown; static let fallback = Self.unknown }
    enum SessionKind: String, WireFallback { case chat, agent, shell; static let fallback = Self.chat }
    enum SplitDirection: String, WireFallback { case row, column; static let fallback = Self.row }
    enum SidebarNodeKind: String, WireFallback { case project, tab, mission; static let fallback = Self.tab }
    enum CheckoutKind: String, WireFallback { case main, linked; static let fallback = Self.main }
    enum MissingBranchState: String, WireFallback { case surviving, ambiguous, gone; static let fallback = Self.gone }
    enum ControlMode: String, WireFallback { case take, ifFree; static let fallback = Self.ifFree }
    enum ClosedReason: String, WireFallback { case exited, stopped, archived, unknown; static let fallback = Self.unknown }
    enum ClosingReason: String, WireFallback { case paused, routeDisabled, unknown; static let fallback = Self.unknown }
    enum QuestionUpdateStatus: String, WireFallback { case dismissed, reopened, withdrawn, unknown; static let fallback = Self.unknown }
    enum RolePermissionMode: String, WireFallback { case `default`, acceptEdits, auto, bypass; static let fallback = Self.default }
    enum ErrorCode: String, WireFallback {
        case unsupportedVersion, badRequest, unknownRequest, notFound, notRunning, failed
        static let fallback = Self.failed
    }

    struct TerminalBytes: Codable, Equatable, Sendable {
        var data: Data
        init(_ data: Data) { self.data = data }
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            guard let bytes = Data(base64Encoded: text), bytes.base64EncodedString() == text else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected standard padded base64")
            }
            data = bytes
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(data.base64EncodedString())
        }
    }
}
