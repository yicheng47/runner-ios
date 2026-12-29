import Foundation

extension Companion {
    struct FeedPage: Codable, Equatable, Sendable {
        var goal: String? = nil
        var entries: [FeedEntry]
        @WireOptional var before: String?

        private enum CodingKeys: String, CodingKey { case goal, entries, before }

        init(goal: String? = nil, entries: [FeedEntry], before: String?) {
            self.goal = goal
            self.entries = entries
            self._before = WireOptional(wrappedValue: before)
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            goal = try c.decodeIfPresent(String.self, forKey: .goal)
            entries = try c.decode([FeedEntry].self, forKey: .entries)
            _before = try c.decode(WireOptional<String>.self, forKey: .before)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(goal, forKey: .goal)
            try c.encode(entries, forKey: .entries)
            try c.encode(_before, forKey: .before)
        }
    }
    struct FeedAppended: Codable, Equatable, Sendable { var mission: String; var entries: [FeedEntry] }
    struct FeedEntry: Codable, Equatable, Sendable {
        var id: String
        var ts: String
        var from: String
        var to: [String]
        var attachmentCount: UInt32?
        var attachments: [FeedAttachment]?
        var content: FeedContent

        private enum Keys: String, CodingKey { case id, ts, from, to, attachmentCount, attachments }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: .id)
            ts = try c.decode(String.self, forKey: .ts)
            from = try c.decode(String.self, forKey: .from)
            to = try c.decode([String].self, forKey: .to)
            attachmentCount = try c.decodeIfPresent(UInt32.self, forKey: .attachmentCount)
            attachments = try c.decodeIfPresent([FeedAttachment].self, forKey: .attachments)
            content = try FeedContent(from: decoder)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(id, forKey: .id); try c.encode(ts, forKey: .ts)
            try c.encode(from, forKey: .from); try c.encode(to, forKey: .to)
            try c.encodeIfPresent(attachmentCount, forKey: .attachmentCount)
            try c.encodeIfPresent(attachments, forKey: .attachments)
            try content.encode(to: encoder)
        }
    }
    enum QuestionOutcome: Codable, Equatable, Sendable {
        case answered(choice: String, note: String? = nil)
        case dismissed
        case withdrawn(reason: String)
        case replaced(replacement: String, reason: String)
        case unknown(JSONValue)

        private enum Keys: String, CodingKey { case kind, choice, note, reason, replacement }

        init(from decoder: Decoder) throws {
            if let c = try? decoder.container(keyedBy: Keys.self),
               let kind = try? c.decode(String.self, forKey: .kind) {
                do {
                    switch kind {
                    case "answered":
                        let choice = try c.decode(String.self, forKey: .choice)
                        let note = try c.decodeIfPresent(String.self, forKey: .note)
                        self = .answered(choice: choice, note: note)
                        return
                    case "dismissed":
                        self = .dismissed
                        return
                    case "withdrawn":
                        let reason = try c.decode(String.self, forKey: .reason)
                        self = .withdrawn(reason: reason)
                        return
                    case "replaced":
                        let replacement = try c.decode(String.self, forKey: .replacement)
                        let reason = try c.decode(String.self, forKey: .reason)
                        self = .replaced(replacement: replacement, reason: reason)
                        return
                    default:
                        break
                    }
                } catch {}
            }
            self = .unknown(try JSONValue(from: decoder))
        }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .answered(let choice, let note):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("answered", forKey: .kind)
                try c.encode(choice, forKey: .choice)
                try c.encodeIfPresent(note, forKey: .note)
            case .dismissed:
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("dismissed", forKey: .kind)
            case .withdrawn(let reason):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("withdrawn", forKey: .kind)
                try c.encode(reason, forKey: .reason)
            case .replaced(let replacement, let reason):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("replaced", forKey: .kind)
                try c.encode(replacement, forKey: .replacement)
                try c.encode(reason, forKey: .reason)
            case .unknown(let value):
                try value.encode(to: encoder)
            }
        }
    }
    enum FeedContent: Codable, Equatable, Sendable {
        case message(String)
        case ask(
            question: String,
            prompt: String,
            choices: [String]?,
            replaces: String? = nil,
            reason: String? = nil,
            outcome: QuestionOutcome? = nil
        )
        case questionUpdate(
            question: String,
            status: WireValue<QuestionUpdateStatus>,
            reason: String? = nil,
            asker: String? = nil,
            prompt: String? = nil
        )
        case answer(question: String, text: String, note: String? = nil)
        case signal(String, JSONValue)
        case unknown(JSONValue)

        private enum Keys: String, CodingKey {
            case kind, text, question, prompt, choices, replaces, reason, outcome, status, asker, note, signal, payload
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            do {
                switch try c.decode(String.self, forKey: .kind) {
                case "message":
                    let text = try c.decode(String.self, forKey: .text)
                    self = .message(text)
                    return
                case "ask":
                    let q = try c.decode(String.self, forKey: .question)
                    let p = try c.decode(String.self, forKey: .prompt)
                    let choices = try c.decode(WireOptional<[String]>.self, forKey: .choices)
                    let replaces = try c.decodeIfPresent(String.self, forKey: .replaces)
                    let reason = try c.decodeIfPresent(String.self, forKey: .reason)
                    let outcome = try c.decodeIfPresent(QuestionOutcome.self, forKey: .outcome)
                    self = .ask(
                        question: q,
                        prompt: p,
                        choices: choices.wrappedValue,
                        replaces: replaces,
                        reason: reason,
                        outcome: outcome
                    )
                    return
                case "questionUpdate":
                    let q = try c.decode(String.self, forKey: .question)
                    let status = try c.decode(WireValue<QuestionUpdateStatus>.self, forKey: .status)
                    let reason = try c.decodeIfPresent(String.self, forKey: .reason)
                    let asker = try c.decodeIfPresent(String.self, forKey: .asker)
                    let prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
                    self = .questionUpdate(
                        question: q,
                        status: status,
                        reason: reason,
                        asker: asker,
                        prompt: prompt
                    )
                    return
                case "answer":
                    let q = try c.decode(String.self, forKey: .question)
                    let text = try c.decode(String.self, forKey: .text)
                    let note = try c.decodeIfPresent(String.self, forKey: .note)
                    self = .answer(question: q, text: text, note: note)
                    return
                case "signal":
                    let s = try c.decode(String.self, forKey: .signal)
                    let p = try c.decode(JSONValue.self, forKey: .payload)
                    self = .signal(s, p)
                    return
                default:
                    break
                }
            } catch {}
            var fields = try [String: JSONValue](from: decoder)
            for key in ["id", "ts", "from", "to", "attachments", "attachmentCount"] { fields.removeValue(forKey: key) }
            self = .unknown(.object(fields))
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            switch self {
            case .message(let text):
                try c.encode("message", forKey: .kind)
                try c.encode(text, forKey: .text)
            case .ask(let q, let p, let choices, let replaces, let reason, let outcome):
                try c.encode("ask", forKey: .kind)
                try c.encode(q, forKey: .question)
                try c.encode(p, forKey: .prompt)
                try c.encode(choices, forKey: .choices)
                try c.encodeIfPresent(replaces, forKey: .replaces)
                try c.encodeIfPresent(reason, forKey: .reason)
                try c.encodeIfPresent(outcome, forKey: .outcome)
            case .questionUpdate(let q, let status, let reason, let asker, let prompt):
                try c.encode("questionUpdate", forKey: .kind)
                try c.encode(q, forKey: .question)
                try c.encode(status, forKey: .status)
                try c.encodeIfPresent(reason, forKey: .reason)
                try c.encodeIfPresent(asker, forKey: .asker)
                try c.encodeIfPresent(prompt, forKey: .prompt)
            case .answer(let q, let text, let note):
                try c.encode("answer", forKey: .kind)
                try c.encode(q, forKey: .question)
                try c.encode(text, forKey: .text)
                try c.encodeIfPresent(note, forKey: .note)
            case .signal(let s, let p):
                try c.encode("signal", forKey: .kind)
                try c.encode(s, forKey: .signal)
                try c.encode(p, forKey: .payload)
            case .unknown(let v):
                try v.encode(to: encoder)
            }
        }
    }
}
