import Foundation

struct HostID: Hashable, Codable, Sendable, Identifiable {
    var id: String { rawValue }
    let rawValue: String
}

struct ScopedID<Kind>: Hashable, Codable, Sendable {
    let host: HostID
    let local: String
}

enum ProjectTag {}
enum MissionTag {}
enum SlotTag {}
enum SessionTag {}
enum FeedTag {}
enum InteractionTag {}
enum CrewTag {}
enum RoleTag {}
typealias ProjectID = ScopedID<ProjectTag>
typealias MissionID = ScopedID<MissionTag>
typealias SlotID = ScopedID<SlotTag>
typealias SessionID = ScopedID<SessionTag>
typealias FeedID = ScopedID<FeedTag>
typealias InteractionID = ScopedID<InteractionTag>
typealias CrewID = ScopedID<CrewTag>
typealias RoleID = ScopedID<RoleTag>

struct SlotDestination: Hashable, Sendable {
    let host: HostID
    let crewID: String
    let crewName: String
    let slot: Companion.CrewSlotDetail
}

enum HostConnection: String, Sendable {
    case lan, tailscale, relay, offline
    var label: String {
        switch self {
        case .lan: AppLocale.string("LAN")
        case .tailscale: "Tailscale"
        case .relay: AppLocale.string("Connected")
        case .offline: AppLocale.string("Offline")
        }
    }
}

struct DemoRoute: Identifiable, Sendable {
    var id: String { name + address }
    let name: String
    let address: String
    let status: String
    let symbol: String
}

struct DemoHost: Identifiable, Sendable {
    let id: HostID
    let name: String
    let symbol: String
    let platform: String
    let version: String
    let connection: HostConnection
    var routes: [DemoRoute]
    let key: String
    var isOnline: Bool { connection != .offline }
}

struct DemoProject: Identifiable, Sendable {
    let id: ProjectID
    let name: String
}

enum Runtime: String, Sendable {
    case claude = "Claude Code", codex = "Codex", antigravity = "Antigravity CLI", pi = "pi"
    case copilot = "GitHub Copilot CLI", trae = "TRAE CLI", cursor = "Cursor", grok = "Grok", opencode = "OpenCode"
    case shell = "zsh", other = "Agent"
    init(key: String?) {
        switch key?.lowercased() {
        case "claude-code", "claude": self = .claude
        case "codex": self = .codex
        case "antigravity": self = .antigravity
        case "pi": self = .pi
        case "copilot": self = .copilot
        case "trae": self = .trae
        case "cursor": self = .cursor
        case "grok": self = .grok
        case "opencode": self = .opencode
        case "shell": self = .shell
        default: self = .other
        }
    }
    var asset: String? {
        switch self {
        case .claude: "ClaudeMark"
        case .codex: "CodexMark"
        case .antigravity: "AntigravityMark"
        case .pi: "PiMark"
        case .copilot: "CopilotMark"
        case .trae: "TraeMark"
        case .cursor: "CursorMark"
        case .grok: "GrokMark"
        case .opencode: "OpenCodeMark"
        case .shell, .other: nil
        }
    }
    var usesOriginalColors: Bool { self == .antigravity || self == .pi || self == .opencode }
    var displayName: String { self == .other ? AppLocale.string("Agent") : rawValue }
}

enum AgentState: Sendable { case needsYou, working, idle, stopped }
enum ShellState: Sendable { case working, idle, stopped }
enum SessionState: Sendable {
    case agent(AgentState)
    case shell(ShellState)
    var isWorking: Bool {
        switch self {
        case .agent(.working), .shell(.working): true
        default: false
        }
    }
    var needsYou: Bool {
        if case .agent(.needsYou) = self { true } else { false }
    }
    var isStopped: Bool {
        switch self {
        case .agent(.stopped), .shell(.stopped): true
        default: false
        }
    }
}

extension Companion.Session {
    var chatAvatarSeed: String? {
        kind.effective == .agent ? nil : TeamCatalog.nonEmpty(roleHandle)
    }
}

enum SessionKind: String, Sendable { case agent, chat, shell }
struct DemoSession: Identifiable, Sendable {
    let id: SessionID
    let projectID: ProjectID
    let missionID: MissionID?
    let slotID: SlotID?
    let title: String
    let runtime: Runtime
    let avatarSeed: String?
    let kind: SessionKind
    var state: SessionState
    var unread: Bool
    let age: String
    let detail: String
    var attentionSection: InboxSection {
        state.needsYou ? .needsYou : unread ? .finished : state.isWorking ? .working : .idle
    }
    var statusGlyph: StatusGlyphKind {
        state.isStopped ? .stopped : state.needsYou ? .needsYou : state.isWorking ? .working : unread ? .unread : .idle
    }
}

struct DemoSlot: Identifiable, Equatable, Sendable {
    let id: SlotID
    let handle: String
    let sessionID: SessionID
    let runtime: Runtime
}

struct DemoMission: Identifiable, Equatable, Sendable {
    let id: MissionID
    let projectID: ProjectID
    let title: String
    let crew: String
    let age: String
    let slots: [DemoSlot]
}

struct DemoQuestion: Identifiable, Equatable, Sendable {
    let id: InteractionID
    let missionID: MissionID
    let slotID: SlotID
    let text: String
    let choices: [String]
    var answer: String?
}

struct DemoFeedEvent: Identifiable, Equatable, Sendable {
    let id: FeedID
    let sender: String?
    let recipient: SlotID?
    let kind: String?
    let text: String
    let time: String
    var ask: DemoFeedAsk? = nil
    var attachmentCount = 0
    var attachments: [Companion.FeedAttachment] = []

    var images: [Companion.FeedAttachment] { attachments.filter { $0.kind.effective == .image } }
    var otherCount: Int { max(attachmentCount, attachments.count) - images.count }
    var attachmentHeight: CGFloat {
        let row = images.map(\.previewSize.height).max() ?? 0
        return (row > 0 ? row + 5 : 0) + (otherCount > 0 ? 49 : 0)
    }
}

enum DemoFeedAskOutcome: Equatable, Sendable {
    case answered(choice: String, note: String? = nil)
    case dismissed
    case withdrawn(reason: String)
    case replaced(replacement: String, reason: String)
    case unknown

    static func formatAnswerText(choice: String, note: String?) -> String {
        if let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return "\(choice) — \(trimmed)"
        }
        return choice
    }

    var answerChoice: String? {
        if case .answered(let choice, _) = self { return choice }
        return nil
    }

    var formattedAnswer: String? {
        if case .answered(let choice, let note) = self {
            return Self.formatAnswerText(choice: choice, note: note)
        }
        return nil
    }
}

struct DemoFeedAsk: Equatable, Sendable {
    let question: InteractionID
    let choices: [String]
    var open: Bool
    var outcome: DemoFeedAskOutcome? = nil
    var isPartial: Bool = false

    init(
        question: InteractionID,
        choices: [String],
        open: Bool,
        outcome: DemoFeedAskOutcome? = nil,
        isPartial: Bool = false
    ) {
        self.question = question
        self.choices = choices
        self.open = open
        self.outcome = outcome
        self.isPartial = isPartial
    }

    init(
        question: InteractionID,
        choices: [String],
        open: Bool,
        answer: String?
    ) {
        self.question = question
        self.choices = choices
        self.open = open
        self.outcome = answer.map { .answered(choice: $0, note: nil) }
        self.isPartial = false
    }

    var answerChoice: String? { outcome?.answerChoice }
    var answer: String? { outcome?.formattedAnswer }
}

struct PendingMissionQuestion: Identifiable, Equatable, Sendable {
    let question: InteractionID
    let missionID: MissionID
    let feedEventID: FeedID?
    let sender: String?
    let prompt: String
    let choices: [String]
    let time: String?

    var id: InteractionID { question }
    var isOffPage: Bool { feedEventID == nil }
    var isFreeText: Bool { choices.isEmpty }
}

enum InboxSection: String, CaseIterable, Sendable {
    case needsYou = "Needs you", finished = "Finished", working = "Working", idle = "Idle"

    var title: String {
        switch self {
        case .needsYou: AppLocale.string("Needs you")
        case .finished: AppLocale.string("Finished")
        case .working: AppLocale.string("Working")
        case .idle: AppLocale.string("Idle")
        }
    }
}

enum InboxDestination: Hashable, Sendable {
    case mission(MissionID), session(SessionID)
}
enum SettingsPage: String, Hashable {
    case account = "Account"
    case computers = "Computers"
    case appearance = "Appearance"
    case terminal = "Terminal"
    case language = "Language"
    case privacy = "Privacy"
    case about = "About"
    case font = "Font"
    case keyRow = "Key row"
    case licenses = "Open source licenses"

    var title: String {
        switch self {
        case .account: AppLocale.string("Account")
        case .computers: AppLocale.string("Computers")
        case .appearance: AppLocale.string("Appearance")
        case .terminal: AppLocale.string("Terminal")
        case .language: AppLocale.string("Language")
        case .privacy: AppLocale.string("Privacy")
        case .about: AppLocale.string("About")
        case .font: AppLocale.string("Font")
        case .keyRow: AppLocale.string("Key row")
        case .licenses: AppLocale.string("Open source licenses")
        }
    }
}
enum AppDestination: Hashable {
    case mission(MissionID)
    case terminal(SessionID)
    case crew(CrewID)
    case slot(SlotDestination)
    case role(RoleID, backLabel: String)
    case host(HostID)
    case route(HostID, RouteKind)
    case settings
    case settingsPage(SettingsPage)
}

extension Companion.FeedAttachment {
    var previewSize: CGSize {
        guard let width, let height, width > 0, height > 0 else { return CGSize(width: 128, height: 128) }
        let ratio = min(238 / CGFloat(width), 276 / CGFloat(height))
        return CGSize(width: max(44, CGFloat(width) * ratio), height: max(44, CGFloat(height) * ratio))
    }
}
