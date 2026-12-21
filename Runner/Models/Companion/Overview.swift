import Foundation

extension Companion {
    struct Overview: Codable, Equatable, Sendable {
        var projects: [Project]
        var tabs: [Tab]
        var missions: [Mission]
        var sessions: [String: Session]
        var sidebar: [SidebarNode]?
        var terminalPalette: TerminalPalette? = nil
    }

    struct TerminalPalette: Codable, Equatable, Sendable {
        var background: [UInt8]
        var foreground: [UInt8]
        var cursor: [UInt8]
        var cursorAccent: [UInt8]
        var selection: [UInt8]
        var ansi: [[UInt8]]
    }

    struct Project: Codable, Equatable, Sendable { var id: String; var name: String }

    struct SidebarNode: Codable, Equatable, Sendable {
        var kind: WireValue<SidebarNodeKind>
        var id: String
        @WireOptional var parent: String?
        var position: Int64
        @WireOptional var pinnedPosition: Int64?
    }

    struct Tab: Codable, Equatable, Sendable {
        var id: String
        @WireOptional var project: String?
        var name: String
        var pinned: Bool
        var panes: Pane
        var shells: [String]
    }

    indirect enum Pane: Codable, Equatable, Sendable {
        case split(WireValue<SplitDirection>, [Double], Pane, Pane)
        case leaf(String?)
        case unknown(JSONValue)

        var effective: Pane { if case .unknown = self { .leaf(nil) } else { self } }

        func actionPane(idGenerator: () -> String = SessionPlacement.newID) -> ActionPane {
            switch effective {
            case .leaf(let session):
                return .leaf(idGenerator(), session)
            case .split(let direction, let sizes, let a, let b):
                let validSizes = sizes.count == 2 && sizes.allSatisfy { $0.isFinite && $0 > 0 } ? sizes : [50, 50]
                return .split(idGenerator(), direction, validSizes, a.actionPane(idGenerator: idGenerator), b.actionPane(idGenerator: idGenerator))
            case .unknown:
                return .leaf(idGenerator(), nil)
            }
        }

        func insertingRight(_ newSession: String, beside targetSession: String, newLeafID: String? = nil, idGenerator: () -> String = SessionPlacement.newID) -> ActionPane {
            var inserted = false
            func replace(_ pane: Pane) -> ActionPane {
                switch pane.effective {
                case .leaf(let existing):
                    if !inserted, existing == targetSession {
                        inserted = true
                        return .split(idGenerator(), WireValue(.row), [50, 50], .leaf(idGenerator(), existing), .leaf(newLeafID ?? idGenerator(), newSession))
                    }
                    return .leaf(idGenerator(), existing)
                case .split(let direction, let sizes, let a, let b):
                    let validSizes = sizes.count == 2 && sizes.allSatisfy { $0.isFinite && $0 > 0 } ? sizes : [50, 50]
                    return .split(idGenerator(), direction, validSizes, replace(a), replace(b))
                case .unknown:
                    return .leaf(idGenerator(), nil)
                }
            }
            let updated = replace(self)
            if inserted { return updated }
            if case .leaf(nil) = effective { return .leaf(newLeafID ?? idGenerator(), newSession) }
            return .split(idGenerator(), WireValue(.row), [50, 50], updated, .leaf(newLeafID ?? idGenerator(), newSession))
        }

        var hasEmptySlot: Bool {
            switch effective {
            case .leaf(let session): session == nil
            case .split(_, _, let a, let b): a.hasEmptySlot || b.hasEmptySlot
            case .unknown: true
            }
        }

        func pruning(_ session: String) -> Pane? {
            pruning { $0 == session }
        }

        func pruningEmptySlots(andRemoving session: String? = nil) -> Pane? {
            pruning { $0 == nil || (session != nil && $0 == session) }
        }

        private func pruning(_ shouldRemove: (String?) -> Bool) -> Pane? {
            switch self {
            case .leaf(let existing):
                return shouldRemove(existing) ? nil : self
            case .split(let direction, let sizes, let a, let b):
                switch (a.pruning(shouldRemove), b.pruning(shouldRemove)) {
                case (nil, nil): return nil
                case (let kept?, nil), (nil, let kept?): return kept
                case (let keptA?, let keptB?): return .split(direction, sizes, keptA, keptB)
                }
            case .unknown:
                return shouldRemove(nil) ? nil : .leaf(nil)
            }
        }
        private enum Keys: String, CodingKey { case split, sizes, a, b, session }
        init(from decoder: Decoder) throws {
            if let c = try? decoder.container(keyedBy: Keys.self) {
                if let split = try? c.decode(WireValue<SplitDirection>.self, forKey: .split),
                   let sizes = try? c.decode([Double].self, forKey: .sizes), sizes.count == 2,
                   let a = try? c.decode(Pane.self, forKey: .a), let b = try? c.decode(Pane.self, forKey: .b) {
                    self = .split(split, sizes, a, b)
                    return
                }
                if c.contains(.session), let session = try? c.decode(WireOptional<String>.self, forKey: .session) {
                    self = .leaf(session.wrappedValue)
                    return
                }
            }
            self = .unknown(try JSONValue(from: decoder))
        }
        func encode(to encoder: Encoder) throws {
            switch self {
            case .split(let split, let sizes, let a, let b):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(split, forKey: .split); try c.encode(sizes, forKey: .sizes)
                try c.encode(a, forKey: .a); try c.encode(b, forKey: .b)
            case .leaf(let session):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(session, forKey: .session)
            case .unknown(let value): try value.encode(to: encoder)
            }
        }
    }

    struct Mission: Codable, Equatable, Sendable {
        var id: String
        @WireOptional var project: String?
        var title: String
        var crew: String
        var state: WireValue<MissionState>
        var pinned: Bool
        var members: [Member]
        var asks: [Ask]
        var shells: [String]
        var linkedChat: LinkedChat? = nil
        var phase: WireValue<MissionPhase>? = nil
        var cwd: String? = nil
        var checkout: Checkout? = nil
    }
    struct LinkedChat: Codable, Equatable, Sendable { var sessionId: String; var title: String; var archived: Bool; var reports: Bool }
    struct Member: Codable, Equatable, Sendable { var handle: String; var session: String; var lead: Bool }
    struct Ask: Codable, Equatable, Sendable {
        var question: String
        var from: String
        var prompt: String
        @WireOptional var choices: [String]?
    }
    struct Session: Codable, Equatable, Sendable {
        var kind: WireValue<SessionKind>
        var title: String
        @WireOptional var runtime: String?
        var roleHandle: String? = nil
        @WireOptional var cwd: String?
        var status: WireValue<Status>
        @WireOptional var reason: WireValue<NeedsYouReason>?
        var unread: Bool
        var errorAcknowledged: Bool? = nil
        var checkout: Checkout? = nil
    }
    enum Checkout: Codable, Equatable, Sendable {
        struct Git: Equatable, Sendable {
            var top: String
            var mainCheckout: String
            var kind: WireValue<CheckoutKind>
            var managed: Bool
            var branch: String?
            var commit: String?
            var missing: Bool
            var missingBranch: WireValue<MissingBranchState>?
            var candidateBranches: [String]
            var autoBase: String?

            init(
                top: String,
                mainCheckout: String,
                kind: WireValue<CheckoutKind>,
                managed: Bool,
                branch: String? = nil,
                commit: String? = nil,
                missing: Bool = false,
                missingBranch: WireValue<MissingBranchState>? = nil,
                candidateBranches: [String] = [],
                autoBase: String? = nil
            ) {
                self.top = top
                self.mainCheckout = mainCheckout
                self.kind = kind
                self.managed = managed
                self.branch = branch
                self.commit = commit
                self.missing = missing
                self.missingBranch = missingBranch
                self.candidateBranches = candidateBranches
                self.autoBase = autoBase
            }
        }

        case git(Git)
        case plain(missing: Bool)
        case unknown(JSONValue)

        private enum Keys: String, CodingKey {
            case status, top, mainCheckout, kind, managed, branch, commit, missing, missingBranch, candidateBranches, autoBase
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            let status = try c.decode(String.self, forKey: .status)
            switch status {
            case "git":
                self = .git(Git(
                    top: try c.decode(String.self, forKey: .top),
                    mainCheckout: try c.decode(String.self, forKey: .mainCheckout),
                    kind: try c.decode(WireValue<CheckoutKind>.self, forKey: .kind),
                    managed: try c.decode(Bool.self, forKey: .managed),
                    branch: try c.decodeIfPresent(String.self, forKey: .branch),
                    commit: try c.decodeIfPresent(String.self, forKey: .commit),
                    missing: try c.decodeIfPresent(Bool.self, forKey: .missing) ?? false,
                    missingBranch: try c.decodeIfPresent(WireValue<MissingBranchState>.self, forKey: .missingBranch),
                    candidateBranches: try c.decodeIfPresent([String].self, forKey: .candidateBranches) ?? [],
                    autoBase: try c.decodeIfPresent(String.self, forKey: .autoBase)
                ))
            case "plain":
                self = .plain(missing: try c.decodeIfPresent(Bool.self, forKey: .missing) ?? false)
            default:
                self = .unknown(try JSONValue(from: decoder))
            }
        }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .git(let git):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("git", forKey: .status)
                try c.encode(git.top, forKey: .top)
                try c.encode(git.mainCheckout, forKey: .mainCheckout)
                try c.encode(git.kind, forKey: .kind)
                try c.encode(git.managed, forKey: .managed)
                try c.encodeIfPresent(git.branch, forKey: .branch)
                try c.encodeIfPresent(git.commit, forKey: .commit)
                if git.missing { try c.encode(true, forKey: .missing) }
                try c.encodeIfPresent(git.missingBranch, forKey: .missingBranch)
                if !git.candidateBranches.isEmpty { try c.encode(git.candidateBranches, forKey: .candidateBranches) }
                try c.encodeIfPresent(git.autoBase, forKey: .autoBase)
            case .plain(let missing):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("plain", forKey: .status)
                try c.encode(missing, forKey: .missing)
            case .unknown(let value):
                try value.encode(to: encoder)
            }
        }
    }
    struct StatusPush: Codable, Equatable, Sendable {
        var session: String
        var status: WireValue<Status>
        @WireOptional var reason: WireValue<NeedsYouReason>?
        var unread: Bool
        var errorAcknowledged: Bool? = nil
    }
}
