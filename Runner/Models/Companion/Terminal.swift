import Foundation

extension Companion {
    struct Snapshot: Codable, Equatable, Sendable {
        var session: String
        var seq: UInt64
        var cols: UInt16
        var rows: UInt16
        var data: TerminalBytes
        var more: Bool
        @WireOptional var precedingChar: String?
        var unfinishedLen: UInt

        private enum CodingKeys: String, CodingKey { case session, seq, cols, rows, data, more, precedingChar, unfinishedLen }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            session = try c.decode(String.self, forKey: .session)
            seq = try c.decode(UInt64.self, forKey: .seq)
            cols = try c.decode(UInt16.self, forKey: .cols)
            rows = try c.decode(UInt16.self, forKey: .rows)
            data = try c.decode(TerminalBytes.self, forKey: .data)
            more = try c.decode(Bool.self, forKey: .more)
            precedingChar = try c.decodeIfPresent(String.self, forKey: .precedingChar)
            unfinishedLen = c.contains(.unfinishedLen) ? try c.decode(UInt.self, forKey: .unfinishedLen) : 0
            if let precedingChar, precedingChar.unicodeScalars.count != 1 {
                throw DecodingError.dataCorruptedError(forKey: .precedingChar, in: c, debugDescription: "Expected one Unicode scalar")
            }
        }
    }
    struct Output: Codable, Equatable, Sendable { var session: String; var seq: UInt64; var data: TerminalBytes }
    struct Resized: Codable, Equatable, Sendable {
        var session: String; var seq: UInt64; var cols: UInt16; var rows: UInt16; var controller: Controller
    }
    enum Controller: Codable, Equatable, Sendable {
        case you, desktop, browser(String), none, unknown(JSONValue)
        var effective: Controller { if case .unknown = self { .none } else { self } }
        private enum Keys: String, CodingKey { case kind, name }
        init(from decoder: Decoder) throws {
            guard let c = try? decoder.container(keyedBy: Keys.self) else {
                self = .unknown(try JSONValue(from: decoder))
                return
            }
            switch try? c.decode(String.self, forKey: .kind) {
            case "you": self = .you
            case "desktop": self = .desktop
            case "none": self = .none
            case "browser":
                if let name = try? c.decode(String.self, forKey: .name) { self = .browser(name) }
                else { self = .unknown(try JSONValue(from: decoder)) }
            default: self = .unknown(try JSONValue(from: decoder))
            }
        }
        func encode(to encoder: Encoder) throws {
            if case .unknown(let value) = self {
                try value.encode(to: encoder)
                return
            }
            var c = encoder.container(keyedBy: Keys.self)
            switch self {
            case .you: try c.encode("you", forKey: .kind)
            case .desktop: try c.encode("desktop", forKey: .kind)
            case .none: try c.encode("none", forKey: .kind)
            case .browser(let name): try c.encode("browser", forKey: .kind); try c.encode(name, forKey: .name)
            case .unknown: break
            }
        }
    }
    struct Closed: Codable, Equatable, Sendable { var session: String; var reason: WireValue<ClosedReason> }
}
