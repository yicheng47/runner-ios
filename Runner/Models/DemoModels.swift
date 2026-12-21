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
        case .lan: "LAN"
        case .tailscale: "Tailscale"
        case .relay: "Connected"
        case .offline: "Offline"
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
}

struct DemoFeedAsk: Equatable, Sendable {
    let question: InteractionID
    let choices: [String]
    let open: Bool
    let answer: String?
}

enum InboxSection: String, CaseIterable, Sendable {
    case needsYou = "Needs you", finished = "Finished", working = "Working", idle = "Idle"
}

enum InboxDestination: Hashable, Sendable {
    case mission(MissionID), session(SessionID)
}
enum SettingsPage: String, Hashable {
    case account = "Account"
    case computers = "Computers"
    case appearance = "Appearance"
    case terminal = "Terminal"
    case about = "About"
    case font = "Font"
    case keyRow = "Key row"
    case licenses = "Open source licenses"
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
