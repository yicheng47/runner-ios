import Foundation

extension Companion {
    struct FeedPage: Codable, Equatable, Sendable {
        var entries: [FeedEntry]
        @WireOptional var before: String?
    }
    struct FeedAppended: Codable, Equatable, Sendable { var mission: String; var entries: [FeedEntry] }
    struct FeedEntry: Codable, Equatable, Sendable {
        var id: String
        var ts: String
        var from: String
        var to: [String]
        var content: FeedContent

        private enum Keys: String, CodingKey { case id, ts, from, to }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: .id)
            ts = try c.decode(String.self, forKey: .ts)
            from = try c.decode(String.self, forKey: .from)
            to = try c.decode([String].self, forKey: .to)
            content = try FeedContent(from: decoder)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(id, forKey: .id); try c.encode(ts, forKey: .ts)
            try c.encode(from, forKey: .from); try c.encode(to, forKey: .to)
            try content.encode(to: encoder)
        }
    }
    enum FeedContent: Codable, Equatable, Sendable {
        case message(String), ask(question: String, prompt: String, choices: [String]?)
        case answer(question: String, text: String), signal(String, JSONValue), unknown(JSONValue)

        private enum Keys: String, CodingKey { case kind, text, question, prompt, choices, signal, payload }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            switch try? c.decode(String.self, forKey: .kind) {
            case "message":
                if let text = try? c.decode(String.self, forKey: .text) { self = .message(text); return }
            case "ask":
                if let q = try? c.decode(String.self, forKey: .question), let p = try? c.decode(String.self, forKey: .prompt),
                   let choices = try? c.decode(WireOptional<[String]>.self, forKey: .choices) {
                    self = .ask(question: q, prompt: p, choices: choices.wrappedValue); return
                }
            case "answer":
                if let q = try? c.decode(String.self, forKey: .question), let text = try? c.decode(String.self, forKey: .text) {
                    self = .answer(question: q, text: text); return
                }
            case "signal":
                if let s = try? c.decode(String.self, forKey: .signal), let p = try? c.decode(JSONValue.self, forKey: .payload) {
                    self = .signal(s, p); return
                }
            default: break
            }
            var fields = try [String: JSONValue](from: decoder)
            for key in ["id", "ts", "from", "to"] { fields.removeValue(forKey: key) }
            self = .unknown(.object(fields))
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            switch self {
            case .message(let text): try c.encode("message", forKey: .kind); try c.encode(text, forKey: .text)
            case .ask(let q, let p, let choices):
                try c.encode("ask", forKey: .kind); try c.encode(q, forKey: .question)
                try c.encode(p, forKey: .prompt); try c.encode(choices, forKey: .choices)
            case .answer(let q, let text):
                try c.encode("answer", forKey: .kind); try c.encode(q, forKey: .question); try c.encode(text, forKey: .text)
            case .signal(let s, let p):
                try c.encode("signal", forKey: .kind); try c.encode(s, forKey: .signal); try c.encode(p, forKey: .payload)
            case .unknown(let v): try v.encode(to: encoder)
            }
        }
    }
}
