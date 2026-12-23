import CoreGraphics
import Foundation

enum SidebarViewMode: String, CaseIterable, Hashable, Identifiable, Sendable {
    case projects, active, crews, roles

    var id: String { rawValue }
    var title: String {
        switch self {
        case .projects: AppLocale.string("Projects")
        case .active: AppLocale.string(LocalizedStringResource("sidebar.view.active", defaultValue: "Active", comment: "Active sessions view mode"))
        case .crews: AppLocale.string("Crews")
        case .roles: AppLocale.string("Roles")
        }
    }
    var symbol: String {
        switch self {
        case .projects: "folder"
        case .active: "waveform.path.ecg"
        case .crews: "person.2"
        case .roles: "person"
        }
    }
    var isSessionView: Bool { self == .projects || self == .active }
    var isTeamView: Bool { self == .crews || self == .roles }
    var usesAccentIconInToolbar: Bool { self != .projects }

    init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? .projects
    }
}

struct ActiveSidebarProjection {
    let pinned: [SidebarItem]
    let agents: [SidebarItem]
    let terminals: [SidebarItem]
    fileprivate let projectsByID: [String: Companion.Project]
    fileprivate let missionsByID: [String: Companion.Mission]
    fileprivate let sessions: [String: Companion.Session]
    fileprivate let homeFolder: String?
    fileprivate let online: Bool

    init(pinned: [SidebarItem], agents: [SidebarItem], terminals: [SidebarItem]) {
        self.pinned = pinned
        self.agents = agents
        self.terminals = terminals
        self.projectsByID = [:]
        self.missionsByID = [:]
        self.sessions = [:]
        self.homeFolder = nil
        self.online = false
    }

    fileprivate init(
        pinned: [SidebarItem],
        agents: [SidebarItem],
        terminals: [SidebarItem],
        projectsByID: [String: Companion.Project],
        missionsByID: [String: Companion.Mission],
        sessions: [String: Companion.Session],
        homeFolder: String?,
        online: Bool
    ) {
        self.pinned = pinned
        self.agents = agents
        self.terminals = terminals
        self.projectsByID = projectsByID
        self.missionsByID = missionsByID
        self.sessions = sessions
        self.homeFolder = homeFolder
        self.online = online
    }

    var isEmpty: Bool { pinned.isEmpty && agents.isEmpty && terminals.isEmpty }

    @MainActor func location(of row: SidebarRow, on host: HostStore) -> RowLocation {
        host.resolveLocation(
            of: row,
            projectName: row.project.flatMap { projectsByID[$0]?.name },
            mission: row.node.kind == .mission ? missionsByID[row.localID] : nil,
            sessions: sessions,
            home: homeFolder,
            online: online
        )
    }
}

struct ProjectsSidebarProjection {
    let pinned: [SidebarItem]
    let projects: [Companion.Project]
    let recents: [SidebarItem]
    let recentsRowCount: Int
    let projectItems: [String: [SidebarItem]]
    let projectSummaries: [String: ScopeSummary]
    let projectStartsOpen: [String: Bool]
    fileprivate let projectsByID: [String: Companion.Project]
    fileprivate let missionsByID: [String: Companion.Mission]
    fileprivate let sessions: [String: Companion.Session]
    fileprivate let homeFolder: String?
    fileprivate let online: Bool

    static let empty = ProjectsSidebarProjection(
        pinned: [],
        projects: [],
        recents: [],
        recentsRowCount: 0,
        projectItems: [:],
        projectSummaries: [:],
        projectStartsOpen: [:],
        projectsByID: [:],
        missionsByID: [:],
        sessions: [:],
        homeFolder: nil,
        online: false
    )

    var isEmpty: Bool { pinned.isEmpty && projects.isEmpty && recents.isEmpty }
    func items(for projectID: String) -> [SidebarItem] { projectItems[projectID] ?? [] }
    func summary(for projectID: String) -> ScopeSummary { projectSummaries[projectID] ?? .init(count: 0, state: nil, glyph: nil) }
    func startsOpen(_ projectID: String) -> Bool { projectStartsOpen[projectID] ?? false }

    @MainActor func location(of row: SidebarRow, on host: HostStore) -> RowLocation {
        host.resolveLocation(
            of: row,
            projectName: row.project.flatMap { projectsByID[$0]?.name },
            mission: row.node.kind == .mission ? missionsByID[row.localID] : nil,
            sessions: sessions,
            home: homeFolder,
            online: online
        )
    }
}

struct SidebarSearchProjection {
    let rows: [SidebarRow]
    let projects: [Companion.Project]
    fileprivate let projectsByID: [String: Companion.Project]
    fileprivate let missionsByID: [String: Companion.Mission]
    fileprivate let sessions: [String: Companion.Session]
    fileprivate let homeFolder: String?
    fileprivate let online: Bool

    static let empty = SidebarSearchProjection(
        rows: [],
        projects: [],
        projectsByID: [:],
        missionsByID: [:],
        sessions: [:],
        homeFolder: nil,
        online: false
    )

    @MainActor func location(of row: SidebarRow, on host: HostStore) -> RowLocation {
        host.resolveLocation(
            of: row,
            projectName: row.project.flatMap { projectsByID[$0]?.name },
            mission: row.node.kind == .mission ? missionsByID[row.localID] : nil,
            sessions: sessions,
            home: homeFolder,
            online: online
        )
    }
}
enum SessionsSection: String, CaseIterable {
    case projects, recents, agents, terminals
    var title: String {
        switch self {
        case .projects: AppLocale.string("Projects")
        case .recents: AppLocale.string("Recents")
        case .agents: AppLocale.string("Agents")
        case .terminals: AppLocale.string("Terminals")
        }
    }
}
// Host path helpers shared across Sessions, New Project, and pane pickers.
enum SessionPlace {
    // The host doesn't send its home folder in overview/catalog, so callers pass `home` from `folders(path: nil)` when available.
    static func compact(_ path: String) -> String {
        compact(path, home: nil)
    }
    static func compact(_ path: String, home: String?) -> String {
        let display = stripDisplayVerbatim(path)
        let sep = separator(of: display)
        var trimmed = display
        while trimmed.last == sep { trimmed.removeLast() }
        // A root keeps its separator: a bare "C:" is drive-relative on Windows.
        if let home, !home.isEmpty {
            let normPath = normalizedComparisonKey(path)
            let normHome = normalizedComparisonKey(home)
            if !normHome.isEmpty {
                if normPath == normHome { return "~" }
                let homeSep = isWindowsPath(home) ? "\\" : "/"
                let prefix = normHome.hasSuffix("/") || normHome.hasSuffix("\\") ? normHome : "\(normHome)\(homeSep)"
                if normPath.hasPrefix(prefix) {
                    let cleanHome = stripDisplayVerbatim(home)
                    let suffix = components(display).dropFirst(components(cleanHome).count).map(String.init)
                    return (["~"] + suffix).joined(separator: String(sep))
                }
            }
            return trimmed.isEmpty || trimmed.hasSuffix(":") ? display : trimmed
        }
        if trimmed.isEmpty || trimmed.hasSuffix(":") { return display }
        let parts = trimmed.split(separator: sep, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0].isEmpty || parts[0].hasSuffix(":"), ["Users", "home"].contains(parts[1]), !parts[2].isEmpty else { return trimmed }
        return (["~"] + parts.dropFirst(3)).joined(separator: String(sep))
    }
    static func expandHome(_ path: String, home: String?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let home, !home.isEmpty else { return trimmed }
        let sep = isWindowsPath(home) ? Character("\\") : Character("/")
        var base = home.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.count > 1 && !base.hasSuffix(":\\") && !base.hasSuffix(":/") && (base.last == "/" || base.last == "\\") {
            base.removeLast()
        }
        if trimmed == "~" { return base }
        if trimmed.hasPrefix("~/") || trimmed.hasPrefix("~\\") {
            var rest = trimmed.dropFirst(2).replacingOccurrences(of: sep == "\\" ? "/" : "\\", with: String(sep))
            while rest.first == sep { rest.removeFirst() }
            guard !rest.isEmpty else { return base }
            return base.last == sep ? "\(base)\(rest)" : "\(base)\(sep)\(rest)"
        }
        return trimmed
    }
    static func isWindowsPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("\\") || trimmed.hasPrefix("//?/") || trimmed.hasPrefix("//./") { return true }
        return hasDrivePrefix(trimmed.replacingOccurrences(of: "/", with: "\\"))
    }
    static func stripDisplayVerbatim(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix(#"\\?\unc\"#) || lower.hasPrefix(#"\\.\unc\"#)
            || lower.hasPrefix("//?/unc/") || lower.hasPrefix("//./unc/") {
            let sep = trimmed.contains("\\") || !trimmed.contains("/") ? "\\" : "/"
            return "\(sep)\(sep)" + String(trimmed.dropFirst(8))
        }
        if lower.hasPrefix(#"\\?\"#) || lower.hasPrefix(#"\\.\"#)
            || lower.hasPrefix("//?/") || lower.hasPrefix("//./") {
            let tail = String(trimmed.dropFirst(4))
            if hasDrivePrefix(tail.replacingOccurrences(of: "/", with: "\\")) { return tail }
        }
        return trimmed
    }
    static func normalizedComparisonKey(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if isWindowsPath(trimmed) {
            let slashed = trimmed.replacingOccurrences(of: "/", with: "\\")
            let body = stripWindowsVerbatim(slashed)
            let isUNC = body.hasPrefix(#"\\"#)
            let rest = isUNC ? String(body.dropFirst(2)) : body
            let parts = rest.split(separator: "\\", omittingEmptySubsequences: true)
            var clean = (isUNC ? #"\\"# : "") + parts.joined(separator: #"\"#)
            if hasDrivePrefix(clean), clean.count == 2, body.dropFirst(2).hasPrefix(#"\"#) {
                clean += #"\"#
            }
            return clean.lowercased()
        }
        var clean = trimmed
        while clean.count > 1 && clean.last == "/" { clean.removeLast() }
        return clean
    }
    static func canonicalComparisonKey(_ path: String, aliases: [String: String] = [:]) -> String {
        var current = normalizedComparisonKey(path)
        guard !current.isEmpty, !aliases.isEmpty else { return current }
        var visited: Set<String> = [current]
        for _ in 0..<16 {
            guard let match = longestMatchingAlias(for: current, in: aliases) else { break }
            let rewritten: String
            if current.count == match.alias.count {
                rewritten = match.canonical
            } else {
                let suffix = String(current.dropFirst(match.alias.count))
                let stripped = String(suffix.drop { $0 == "/" || $0 == "\\" })
                if stripped.isEmpty {
                    rewritten = match.canonical
                } else {
                    let sep = isWindowsPath(match.canonical) ? "\\" : "/"
                    if match.canonical.hasSuffix("/") || match.canonical.hasSuffix("\\") {
                        rewritten = match.canonical + stripped
                    } else {
                        rewritten = match.canonical + sep + stripped
                    }
                }
            }
            let normalizedRewritten = normalizedComparisonKey(rewritten)
            guard !normalizedRewritten.isEmpty, normalizedRewritten != current, visited.insert(normalizedRewritten).inserted else { break }
            current = normalizedRewritten
        }
        return current
    }
    private static func longestMatchingAlias(for key: String, in aliases: [String: String]) -> (alias: String, canonical: String)? {
        var best: (alias: String, canonical: String)?
        for (rawAlias, rawCanonical) in aliases {
            let alias = normalizedComparisonKey(rawAlias)
            let canonical = normalizedComparisonKey(rawCanonical)
            guard !alias.isEmpty, !canonical.isEmpty, alias != canonical else { continue }
            let matches: Bool
            if key == alias {
                matches = true
            } else if alias.hasSuffix("/") || alias.hasSuffix("\\") {
                matches = key.hasPrefix(alias)
            } else if key.hasPrefix(alias) {
                let next = key[key.index(key.startIndex, offsetBy: alias.count)]
                matches = next == "/" || next == "\\"
            } else {
                matches = false
            }
            if matches, best.map({ alias.count > $0.alias.count }) ?? true {
                best = (alias, canonical)
            }
        }
        return best
    }
    private static func stripWindowsVerbatim(_ backslashPath: String) -> String {
        let lower = backslashPath.lowercased()
        if lower.hasPrefix(#"\\?\unc\"#) || lower.hasPrefix(#"\\.\unc\"#) {
            return #"\\"# + String(backslashPath.dropFirst(8))
        }
        if lower.hasPrefix(#"\\?\"#) || lower.hasPrefix(#"\\.\"#) {
            let tail = String(backslashPath.dropFirst(4))
            if hasDrivePrefix(tail) { return tail }
        }
        return backslashPath
    }
    private static func hasDrivePrefix(_ backslashPath: String) -> Bool {
        let chars = Array(backslashPath)
        guard chars.count >= 2, chars[0].isASCII, chars[0].isLetter, chars[1] == ":" else { return false }
        return chars.count == 2 || chars[2] == "\\"
    }
    static func hostPathLeaf(_ path: String) -> String? {
        var trimmed = path
        while let last = trimmed.last, last == "/" || last == "\\" {
            trimmed.removeLast()
        }
        return trimmed.split { $0 == "/" || $0 == "\\" }.last.map(String.init)
    }
    static func normalizeCheckoutPath(_ path: String) -> String {
        if isWindowsPath(path) || isSlashUNC(path) {
            let converted = path.replacingOccurrences(of: "\\", with: "/")
            let lowerConverted = converted.lowercased()
            let trimmed: String
            if lowerConverted.hasPrefix("//?/unc/") || lowerConverted.hasPrefix("//./unc/") {
                trimmed = "//" + String(converted.dropFirst(8))
            } else if lowerConverted.hasPrefix("//?/") || lowerConverted.hasPrefix("//./") {
                trimmed = String(converted.dropFirst(4))
            } else {
                trimmed = converted
            }
            let unc = trimmed.hasPrefix("//")
            let rest = trimmed.drop { $0 == "/" }
            let segments = rest.split(separator: "/", omittingEmptySubsequences: false)
            let first = segments.first.map(String.init) ?? ""
            let firstChars = Array(first)
            let hasDrive = firstChars.count == 2 && firstChars[0].isASCII && firstChars[0].isLetter && firstChars[1] == ":"
            var out: [String] = []
            let drivePrefix: String?
            if hasDrive {
                drivePrefix = first.lowercased()
            } else {
                if !first.isEmpty && first != "." {
                    out.append(first.lowercased())
                }
                drivePrefix = nil
            }
            for part in segments.dropFirst() {
                switch part {
                case "", ".": break
                case "..":
                    if let last = out.last, last != ".." {
                        out.removeLast()
                    }
                default:
                    out.append(String(part).lowercased())
                }
            }
            if let drive = drivePrefix {
                return out.isEmpty ? "\(drive)/" : "\(drive)/\(out.joined(separator: "/"))"
            } else if unc {
                return "//\(out.joined(separator: "/"))"
            } else if trimmed.hasPrefix("/") {
                return "/\(out.joined(separator: "/"))"
            } else if out.isEmpty {
                return "."
            } else {
                return out.joined(separator: "/")
            }
        }
        let absolute = path.hasPrefix("/")
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: false) {
            switch part {
            case "", ".": break
            case "..":
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !absolute {
                    parts.append("..")
                }
            default:
                parts.append(part)
            }
        }
        if absolute {
            return "/" + parts.joined(separator: "/")
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
    private static func isSlashUNC(_ path: String) -> Bool {
        guard path.hasPrefix("//"), !path.hasPrefix("///") else { return false }
        let parts = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: true)
        return parts.count >= 2 && parts[0] != "." && parts[0] != ".."
    }
    private static func separator(of path: String) -> Character { path.contains("\\") && !path.contains("/") ? "\\" : "/" }
    private static func components(_ path: String) -> [Substring] { path.split { $0 == "/" || $0 == "\\" } }
}

enum RowLocationKind: Equatable, Hashable, Sendable {
    case folder
    case branch
    case detachedCommit
    case multipleCheckouts
    case missingWorktree

    var iconName: String {
        switch self {
        case .folder: "FolderClosed"
        case .branch: "GitBranch"
        case .detachedCommit: "GitCommitHorizontal"
        case .multipleCheckouts: "Layers"
        case .missingWorktree: "StatusTriangleAlert"
        }
    }

    var isWarning: Bool {
        self == .missingWorktree
    }
}

/// Resolved checkout display metadata shared by the Projects, Search, and Active views.
struct RowLocation: Equatable, Sendable {
    struct ActiveMissing: Equatable, Sendable {
        let prefix: String
        let label: String
    }

    struct PaneInput: Equatable, Sendable {
        let cwd: String?
        let checkout: Companion.Checkout?
    }

    let projectsLine: String?
    let activeLine: String
    let activeMissing: ActiveMissing?
    let kind: RowLocationKind

    static let empty = RowLocation(projectsLine: nil, activeLine: "", activeMissing: nil, kind: .folder)

    func subtitleText(active: Bool) -> String? {
        if active {
            if activeMissing != nil { return activeLine }
            return activeLine.isEmpty ? nil : activeLine
        }
        guard let projectsLine, !projectsLine.isEmpty else { return nil }
        return projectsLine
    }

    private enum CheckoutBucket: Hashable {
        case git(String)
        case plain(String)
    }

    static func resolve(
        projectName: String?,
        panes: [PaneInput],
        home: String?,
        online: Bool
    ) -> RowLocation {
        let project = projectName.flatMap { $0.isEmpty ? nil : $0 }
        let firstCwd = panes.compactMap(\.cwd).first(where: { !$0.isEmpty })
        if !online || panes.allSatisfy({ $0.checkout == nil }) {
            return RowLocation(
                projectsLine: nil,
                activeLine: fallbackActiveLabel(project: project, cwd: firstCwd, home: home),
                activeMissing: nil,
                kind: .folder
            )
        }

        var gitTops: [(norm: String, git: Companion.Checkout.Git, cwd: String?)] = []
        var distinct: Set<CheckoutBucket> = []
        for pane in panes {
            switch pane.checkout {
            case .git(let git):
                let norm = SessionPlace.normalizeCheckoutPath(git.top)
                if distinct.insert(.git(norm)).inserted {
                    gitTops.append((norm, git, pane.cwd))
                }
            case .plain:
                if let cwd = pane.cwd, !cwd.isEmpty {
                    distinct.insert(.plain(SessionPlace.normalizeCheckoutPath(cwd)))
                }
            case .unknown, nil:
                break
            }
        }

        if distinct.count > 1, !gitTops.isEmpty {
            let summary = AppLocale.string("\(distinct.count) checkouts")
            let activePrefix = project ?? sharedMainCheckout(in: gitTops).map { SessionPlace.compact($0, home: home) }
            let activeLine: String
            if let activePrefix, !activePrefix.isEmpty {
                activeLine = "\(activePrefix) › \(summary)"
            } else {
                activeLine = summary
            }
            return RowLocation(
                projectsLine: summary,
                activeLine: activeLine,
                activeMissing: nil,
                kind: .multipleCheckouts
            )
        }

        guard let firstGit = gitTops.first else {
            return RowLocation(
                projectsLine: nil,
                activeLine: fallbackActiveLabel(project: project, cwd: firstCwd, home: home),
                activeMissing: nil,
                kind: .folder
            )
        }

        let git = firstGit.git
        let paneCwd = firstGit.cwd.flatMap { $0.isEmpty ? nil : $0 } ?? firstCwd
        if git.missing {
            let label = missingBranchLabel(branch: git.branch, top: git.top, cwd: paneCwd)
            let status = AppLocale.string("missing · \(label)")
            let prefix = project ?? SessionPlace.compact(git.mainCheckout, home: home)
            let activeLine = prefix.isEmpty ? status : "\(prefix) › \(status)"
            return RowLocation(
                projectsLine: status,
                activeLine: activeLine,
                activeMissing: ActiveMissing(prefix: prefix, label: label),
                kind: .missingWorktree
            )
        }

        if git.kind.effective == .main {
            let activeLine = project ?? SessionPlace.compact(git.top, home: home)
            return RowLocation(
                projectsLine: nil,
                activeLine: activeLine,
                activeMissing: nil,
                kind: .folder
            )
        }

        let kind: RowLocationKind
        let checkoutLabel: String
        if let branch = git.branch, !branch.isEmpty {
            kind = .branch
            checkoutLabel = branch
        } else {
            kind = .detachedCommit
            checkoutLabel = (git.commit.flatMap { $0.isEmpty ? nil : $0 }) ?? "HEAD"
        }
        let prefix = project ?? SessionPlace.compact(git.mainCheckout, home: home)
        let activeLine = prefix.isEmpty ? checkoutLabel : "\(prefix) › \(checkoutLabel)"
        return RowLocation(
            projectsLine: checkoutLabel,
            activeLine: activeLine,
            activeMissing: nil,
            kind: kind
        )
    }

    private static func fallbackActiveLabel(project: String?, cwd: String?, home: String?) -> String {
        if let project { return project }
        guard let cwd, !cwd.isEmpty else { return "" }
        return SessionPlace.compact(cwd, home: home)
    }

    private static func sharedMainCheckout(in gitTops: [(norm: String, git: Companion.Checkout.Git, cwd: String?)]) -> String? {
        var shared: (raw: String, key: String)?
        for entry in gitTops {
            let key = SessionPlace.normalizeCheckoutPath(entry.git.mainCheckout)
            if let current = shared {
                if current.key != key { return nil }
            } else {
                shared = (entry.git.mainCheckout, key)
            }
        }
        return shared?.raw
    }

    private static func missingBranchLabel(branch: String?, top: String, cwd: String?) -> String {
        if let branch, !branch.isEmpty { return branch }
        if let leaf = SessionPlace.hostPathLeaf(top), !leaf.isEmpty { return leaf }
        if let cwd, let leaf = SessionPlace.hostPathLeaf(cwd), !leaf.isEmpty { return leaf }
        return ""
    }
}
enum NewSessionKind: String, CaseIterable, Identifiable {
    case chat = "New chat", mission = "New mission", terminal = "New terminal"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .chat: AppLocale.string("New chat")
        case .mission: AppLocale.string("New mission")
        case .terminal: AppLocale.string("New terminal")
        }
    }
    var request: String { switch self { case .chat: "startChat"; case .mission: "startMission"; case .terminal: "startShell" } }
    var symbol: String { switch self { case .chat: "square.and.pencil"; case .mission: "person.2"; case .terminal: "terminal" } }
    func isSupported(by features: Set<String>) -> Bool { features.contains(request) && (self == .mission || features.contains("layout")) }
}
enum SidebarAction: String, CaseIterable, Sendable {
    case rename = "Rename", pin = "Pin", move = "Move to project", fork = "Fork", moveToOwnTab = "Move to its own tab", linkToChat = "Link to chat…", unlink = "Unlink", stop = "Stop", resume = "Resume", stopAll = "Stop all", archive = "Archive", close = "Close terminal"
    var title: String {
        switch self {
        case .rename: AppLocale.string("Rename")
        case .pin: AppLocale.string(LocalizedStringResource("sidebar.action.pin", defaultValue: "Pin", comment: "Pin a session in the sidebar"))
        case .move: AppLocale.string("Move to project")
        case .fork: AppLocale.string("Fork")
        case .moveToOwnTab: AppLocale.string("Move to its own tab")
        case .linkToChat: AppLocale.string("Link to chat…")
        case .unlink: AppLocale.string("Unlink")
        case .stop: AppLocale.string("Stop")
        case .resume: AppLocale.string("Resume")
        case .stopAll: AppLocale.string("Stop all")
        case .archive: AppLocale.string("Archive")
        case .close: AppLocale.string("Close terminal")
        }
    }
    var symbol: String {
        switch self {
        case .rename: "pencil"; case .pin: "pin"; case .move: "folder"; case .fork: "arrow.triangle.branch"
        case .moveToOwnTab: "arrow.up.right.square"; case .linkToChat: "link"; case .unlink: "cable.connector.slash"
        case .stop, .stopAll: "stop"; case .resume: "play"; case .archive: "archivebox"; case .close: "xmark.circle"
        }
    }
    var changesRunState: Bool { self == .stop || self == .stopAll || self == .resume }
}
struct SidebarRow: Identifiable {
    enum Kind: String, CaseIterable { case chat = "Chats", mission = "Missions", terminal = "Terminals" }
    var id: String {
        switch destination {
        case .mission(let id): "\(id.host.rawValue)/mission/\(id.local)"
        case .terminal(let id): "\(id.host.rawValue)/tab/\(node.id)/\(isSplit ? "" : id.local)"
        default: preconditionFailure()
        }
    }
    let destination: AppDestination
    let node: Companion.ActionTarget
    let title: String
    let project: String?
    let projectName: String
    let kind: Kind
    let runtime: Runtime?
    var avatarSeed: String? = nil
    var pinned: Bool
    let stopped: Bool
    let section: InboxSection
    let active: Bool
    var isSplit = false
    var sessions: [String] = []
    var cwd: String? = nil
    var glyph: StatusGlyphKind = .idle
    var localID: String { switch destination { case .mission(let id): id.local; case .terminal(let id): id.local; default: preconditionFailure() } }
    // Live as the desktop's is_live: a tab while any pane runs, a mission while any session runs.
    var dimmed: Bool { stopped && glyph != .error && glyph != .interrupted }
    var markTint: MarkTint { .of(kind: kind, runtime: runtime, stopped: dimmed) }
}
enum MarkTint: Equatable {
    case accent, claude, copilot, trae, text, secondary, off
    static func of(kind: SidebarRow.Kind, runtime: Runtime?, stopped: Bool) -> MarkTint {
        guard !stopped else { return .off }
        switch kind {
        case .mission, .terminal: return .accent
        case .chat:
            switch runtime {
            case .claude: return .claude
            case .copilot: return .copilot
            case .trae: return .trae
            case .codex, .cursor, .grok, .antigravity, .pi, .opencode: return .text
            case .shell: return .accent
            case .other, nil: return .secondary
            }
        }
    }
}
enum StatusGlyphKind: Equatable, Hashable {
    case working
    case idle
    case unread
    case approval
    case answer
    case needsYou
    case interrupted
    case stopped
    case error

    var accessibilityLabel: String {
        switch self {
        case .working: AppLocale.string("Working")
        case .idle: AppLocale.string("Idle")
        case .unread: AppLocale.string("Unread")
        case .approval: AppLocale.string("Approval needed")
        case .answer, .needsYou: AppLocale.string("Needs you")
        case .interrupted: AppLocale.string("Interrupted")
        case .stopped: AppLocale.string("Stopped")
        case .error: AppLocale.string("Error")
        }
    }

    var rollupAccessibilityLabel: String {
        switch self {
        case .approval, .answer, .needsYou: AppLocale.string("Needs you")
        default: accessibilityLabel
        }
    }

    /// Order matches desktop `StatusRollup::priority` (higher wins).
    var rollupPriority: Int {
        switch self {
        case .error: 5
        case .approval, .answer, .needsYou: 4
        case .working, .interrupted: 3
        case .unread: 2
        case .idle, .stopped: 0
        }
    }
}
enum StoppedChatOverlay: Equatable {
    enum ResumeButton: Equatable { case hidden, disabled, enabled }
    case card(ResumeButton), resuming
}

struct StartingSessionOverlay: Equatable, Sendable {
    let label: String
    let accessibilityLabel: String

    static var chat: Self {
        StartingSessionOverlay(label: AppLocale.string("Starting chat…"), accessibilityLabel: AppLocale.string("Starting chat"))
    }
    static var terminal: Self {
        StartingSessionOverlay(label: AppLocale.string("Starting terminal…"), accessibilityLabel: AppLocale.string("Starting terminal"))
    }
}
// A row with the missions linked to its chat, drawn as one group in the tab's place.
struct SidebarItem: Identifiable {
    let head: SidebarRow
    var linked: [SidebarRow] = []
    var id: String { head.id }
    var rows: [SidebarRow] { [head] + linked }
    var isTerminal: Bool { head.kind == .terminal && linked.isEmpty }
    var linkedRollupGlyph: StatusGlyphKind? {
        let maxPriority = linked.map(\.glyph.rollupPriority).max() ?? 0
        guard maxPriority > 0 else { return nil }
        return linked.first { $0.glyph.rollupPriority == maxPriority }?.glyph
    }
}
struct ScopeSummary: Equatable {
    enum State: Equatable { case error, needsYou(Int), working, interrupted, finished, idle, stopped }
    let count: Int
    let state: State?
    let glyph: StatusGlyphKind?
    init(count: Int, state: State?, glyph: StatusGlyphKind? = nil) {
        self.count = count
        self.state = state
        self.glyph = glyph
    }
    var countText: String { count == 0 ? AppLocale.string("No sessions") : AppLocale.string("\(count) sessions") }
    var stateText: String? {
        switch state {
        case .error: AppLocale.string(LocalizedStringResource("scope.state.error", defaultValue: "error", comment: "Lowercase error status in project summary"))
        case .needsYou(let count): AppLocale.string("\(count) need you")
        case .working: AppLocale.string(LocalizedStringResource("scope.state.working", defaultValue: "working", comment: "Lowercase working status in project summary"))
        case .interrupted: AppLocale.string(LocalizedStringResource("scope.state.interrupted", defaultValue: "interrupted", comment: "Lowercase interrupted status in project summary"))
        case .finished: AppLocale.string(LocalizedStringResource("scope.state.finished", defaultValue: "finished", comment: "Lowercase finished status in project summary"))
        case .idle: AppLocale.string(LocalizedStringResource("scope.state.idle", defaultValue: "idle", comment: "Lowercase idle status in project summary"))
        case .stopped: AppLocale.string(LocalizedStringResource("scope.state.stopped", defaultValue: "stopped", comment: "Lowercase stopped status in project summary"))
        case nil: nil
        }
    }
    var text: String { [countText, stateText].compactMap(\.self).joined(separator: " · ") }
}

@MainActor extension HostStore {
    var sidebarNodes: [Companion.SidebarNode] {
        overview.map(sidebarNodes(from:)) ?? []
    }
    func orderedNodes(parent: String?) -> [Companion.SidebarNode] {
        sidebarNodes.filter { $0.parent == parent && $0.pinnedPosition == nil }.sorted { $0.position < $1.position }
    }
    private struct SidebarOverviewIndex {
        let overview: Companion.Overview
        let nodes: [Companion.SidebarNode]
        let projectsByID: [String: Companion.Project]
        let missionsByID: [String: Companion.Mission]
        let tabsByID: [String: Companion.Tab]
        let tabPaneSessionIDsByTabID: [String: [String]]
        let tabIDByPaneSession: [String: String]
    }

    private func makeSidebarOverviewIndex(includeTabSessionMap: Bool = true) -> SidebarOverviewIndex? {
        guard let overview else { return nil }
        let nodes = sidebarNodes(from: overview)
        var projectsByID: [String: Companion.Project] = [:]
        projectsByID.reserveCapacity(overview.projects.count)
        for project in overview.projects.reversed() {
            projectsByID[project.id] = project
        }
        var missionsByID: [String: Companion.Mission] = [:]
        missionsByID.reserveCapacity(overview.missions.count)
        for mission in overview.missions.reversed() {
            missionsByID[mission.id] = mission
        }
        var tabsByID: [String: Companion.Tab] = [:]
        tabsByID.reserveCapacity(overview.tabs.count)
        var tabPaneSessionIDsByTabID: [String: [String]] = [:]
        var tabIDByPaneSession: [String: String] = [:]
        if includeTabSessionMap {
            tabPaneSessionIDsByTabID.reserveCapacity(overview.tabs.count)
            tabIDByPaneSession.reserveCapacity(overview.tabs.count)
        }
        for tab in overview.tabs.reversed() {
            tabsByID[tab.id] = tab
            if includeTabSessionMap {
                let sessionIDs = tab.panes.sessionIDs
                tabPaneSessionIDsByTabID[tab.id] = sessionIDs
                for sid in sessionIDs {
                    tabIDByPaneSession[sid] = tab.id
                }
            }
        }
        return SidebarOverviewIndex(
            overview: overview,
            nodes: nodes,
            projectsByID: projectsByID,
            missionsByID: missionsByID,
            tabsByID: tabsByID,
            tabPaneSessionIDsByTabID: tabPaneSessionIDsByTabID,
            tabIDByPaneSession: tabIDByPaneSession
        )
    }

    private func sidebarNodes(from overview: Companion.Overview) -> [Companion.SidebarNode] {
        if let sidebar = overview.sidebar { return sidebar }
        var result = overview.projects.enumerated().map { index, project in
            Companion.SidebarNode(kind: WireValue(.project), id: project.id, parent: nil, position: Int64(index), pinnedPosition: nil)
        }
        for mission in overview.missions {
            result.append(.init(kind: WireValue(.mission), id: mission.id, parent: mission.project, position: Int64(result.count), pinnedPosition: mission.pinned ? Int64(result.count) : nil))
        }
        for tab in overview.tabs {
            result.append(.init(kind: WireValue(.tab), id: tab.id, parent: tab.project, position: Int64(result.count), pinnedPosition: tab.pinned ? Int64(result.count) : nil))
        }
        return result
    }

    private static func inboxSectionRank(_ section: InboxSection) -> Int {
        switch section {
        case .needsYou: 0
        case .finished: 1
        case .working: 2
        case .idle: 3
        }
    }

    private func buildSidebarRows(using index: SidebarOverviewIndex) -> [SidebarRow] {
        let sessions = index.overview.sessions
        let locallyRead = locallyReadSessions
        let connected = state == .connected
        let transitions = startingTransitions
        let host = HostID(rawValue: computer.id)
        let sortedNodes = index.nodes.sorted { $0.position < $1.position }

        func sessionIsStopped(_ session: Companion.Session?) -> Bool {
            guard let status = session?.status.effective else { return false }
            return status == .stopped || status == .error
        }

        func sessionIsUnread(_ id: String, _ session: Companion.Session?) -> Bool {
            session?.unread == true && !locallyRead.contains(id)
        }

        func sessionIsStarting(_ id: String, _ session: Companion.Session?) -> Bool {
            guard connected, let value = session else { return false }
            let status = value.status.effective
            guard status != .stopped && status != .error else { return false }
            guard status == .starting || transitions[id] != nil else { return false }
            return !isArchivingSession(id) && !resumingChats.contains(id) && !isTerminalClosed(id)
        }

        func sectionForSession(_ id: String, _ session: Companion.Session?) -> InboxSection {
            let status = session?.status.effective
            if status == .needsYou { return .needsYou }
            if sessionIsStarting(id, session) { return .working }
            if sessionIsUnread(id, session) { return .finished }
            if status == .working || status == .starting { return .working }
            return .idle
        }

        func glyphForSession(_ id: String, _ session: Companion.Session) -> StatusGlyphKind {
            if hasOpenError(session) { return .error }
            if sessionIsStopped(session) { return .stopped }
            switch session.status.effective {
            case .needsYou:
                return needsYouGlyph(for: session.reason?.effective)
            case .working, .starting:
                return .working
            case .stopped, .error:
                return .idle
            case .idle:
                if sessionIsStarting(id, session) { return .working }
                return sessionIsUnread(id, session) ? .unread : .idle
            }
        }

        func glyphForMission(
            _ mission: Companion.Mission,
            roster: [(id: String, session: Companion.Session)],
            stopped: Bool
        ) -> StatusGlyphKind {
            let phase = mission.phase?.effective
            if phase == .failed || roster.contains(where: { hasOpenError($0.session) }) { return .error }
            if !stopped {
                if !mission.asks.isEmpty { return .answer }
                if let waiting = roster.first(where: { !sessionIsStopped($0.session) && $0.session.status.effective == .needsYou }) {
                    return needsYouGlyph(for: waiting.session.reason?.effective)
                }
                if phase == .needsYou { return .needsYou }
                if roster.contains(where: { !sessionIsStopped($0.session) && ([.working, .starting].contains($0.session.status.effective) || sessionIsStarting($0.id, $0.session)) }) || phase == .working {
                    return .working
                }
            }
            if phase == .interrupted { return .interrupted }
            if stopped { return .stopped }
            if roster.contains(where: { sessionIsUnread($0.id, $0.session) }) { return .unread }
            return .idle
        }

        func missionActive(
            _ mission: Companion.Mission,
            roster: [(id: String, session: Companion.Session)]
        ) -> Bool {
            let running = mission.state.effective == .running
            if running, roster.contains(where: { !sessionIsStopped($0.session) }) { return true }
            let agents = roster.filter { $0.session.kind.effective != .shell }
            let unread = !running && agents.contains { sessionIsUnread($0.id, $0.session) }
            switch mission.phase?.effective {
            case .needsYou, .failed, .interrupted, .working: return true
            case .settled, .ended: return unread
            case .unknown, nil:
                return !mission.asks.isEmpty || unread || agents.contains { [.needsYou, .working].contains($0.session.status.effective) || hasOpenError($0.session) }
            }
        }

        func tabActive(_ panes: [(id: String, session: Companion.Session)]) -> Bool {
            let shellsOnly = panes.allSatisfy { $0.session.kind.effective == .shell }
            return panes.contains { entry in
                !sessionIsStopped(entry.session) || ((shellsOnly || entry.session.kind.effective != .shell) && (sessionIsUnread(entry.id, entry.session) || hasOpenError(entry.session)))
            }
        }

        var rows: [SidebarRow] = []
        rows.reserveCapacity(sortedNodes.count)
        for node in sortedNodes {
            switch node.kind.rawValue {
            case "mission":
                guard let mission = index.missionsByID[node.id] else { continue }
                let projectName = node.parent.flatMap { index.projectsByID[$0]?.name } ?? AppLocale.string("Recents")
                var roster: [(id: String, session: Companion.Session)] = []
                roster.reserveCapacity(mission.members.count)
                var memberSessionIDs: [String] = []
                memberSessionIDs.reserveCapacity(mission.members.count)
                var leadFallback: Companion.Session?
                var firstFallback: Companion.Session?
                var hasRunningMember = false
                for member in mission.members {
                    if let session = sessions[member.session] {
                        roster.append((member.session, session))
                        memberSessionIDs.append(member.session)
                        if firstFallback == nil { firstFallback = session }
                        if member.lead && leadFallback == nil { leadFallback = session }
                        let st = session.status.effective
                        if st != .stopped && st != .error { hasRunningMember = true }
                    }
                }
                let stopped = !hasRunningMember
                let section: InboxSection = !mission.asks.isEmpty || roster.contains { $0.session.status.effective == .needsYou }
                    ? .needsYou
                    : roster.contains { !sessionIsStopped($0.session) && sessionIsStarting($0.id, $0.session) }
                    ? .working
                    : roster.contains { sessionIsUnread($0.id, $0.session) }
                    ? .finished
                    : roster.contains { [.working, .starting].contains($0.session.status.effective) }
                    ? .working
                    : .idle
                let glyph = glyphForMission(mission, roster: roster, stopped: stopped)
                let fallbackSession = leadFallback ?? firstFallback
                let missionCwd = (mission.cwd?.isEmpty == false ? mission.cwd : nil) ?? fallbackSession?.cwd
                rows.append(.init(
                    destination: .mission(.init(host: host, local: mission.id)),
                    node: .init(kind: .mission, id: mission.id),
                    title: mission.title,
                    project: node.parent,
                    projectName: projectName,
                    kind: .mission,
                    runtime: nil,
                    pinned: node.pinnedPosition != nil,
                    stopped: stopped,
                    section: section,
                    active: missionActive(mission, roster: roster),
                    sessions: memberSessionIDs,
                    cwd: missionCwd,
                    glyph: glyph
                ))
            case "tab":
                guard let tab = index.tabsByID[node.id] else { continue }
                let rawPaneIDs = index.tabPaneSessionIDsByTabID[tab.id] ?? tab.panes.sessionIDs
                var livePanes: [(id: String, session: Companion.Session)] = []
                livePanes.reserveCapacity(rawPaneIDs.count)
                var urgentPane: (id: String, session: Companion.Session)?
                for pid in rawPaneIDs {
                    if let sess = sessions[pid] {
                        livePanes.append((pid, sess))
                        if urgentPane == nil && sess.status.effective == .needsYou {
                            urgentPane = (pid, sess)
                        }
                    }
                }
                var firstShell: (id: String, session: Companion.Session)?
                if livePanes.isEmpty {
                    for sid in tab.shells {
                        if let sess = sessions[sid] {
                            firstShell = (sid, sess)
                            break
                        }
                    }
                }
                guard let chosen = urgentPane ?? livePanes.first ?? firstShell,
                      chosen.session.kind.effective != .agent
                else { continue }
                let id = chosen.id
                let session = chosen.session
                let projectName = node.parent.flatMap { index.projectsByID[$0]?.name } ?? AppLocale.string("Recents")
                let runtime = Runtime(key: session.runtime)
                let split = livePanes.count > 1
                let memberEntries = split ? livePanes : [chosen]
                var bestSection: InboxSection = .idle
                var bestRank = Int.max
                var allStopped = true
                var glyphs: [StatusGlyphKind] = []
                glyphs.reserveCapacity(memberEntries.count)
                var memberIDs: [String] = []
                memberIDs.reserveCapacity(memberEntries.count)
                for entry in memberEntries {
                    memberIDs.append(entry.id)
                    if !sessionIsStopped(entry.session) {
                        allStopped = false
                        let candidate = sectionForSession(entry.id, entry.session)
                        let rank = Self.inboxSectionRank(candidate)
                        if rank < bestRank {
                            bestRank = rank
                            bestSection = candidate
                        }
                    }
                    glyphs.append(glyphForSession(entry.id, entry.session))
                }
                let glyph = dominantGlyph(glyphs, stopped: allStopped)
                let title: String
                if !tab.name.isEmpty {
                    title = tab.name
                } else if let firstEntry = livePanes.first ?? firstShell {
                    title = firstEntry.session.title
                } else {
                    title = AppLocale.string(LocalizedStringResource("workspace.tab", defaultValue: "Tab", comment: "Fallback title for an unnamed workspace tab"))
                }
                rows.append(.init(
                    destination: .terminal(.init(host: host, local: id)),
                    node: .init(kind: .tab, id: tab.id),
                    title: title,
                    project: node.parent,
                    projectName: projectName,
                    kind: session.kind.effective == .shell ? .terminal : .chat,
                    runtime: session.kind.effective == .shell ? .shell : runtime,
                    avatarSeed: session.chatAvatarSeed,
                    pinned: node.pinnedPosition != nil,
                    stopped: allStopped,
                    section: bestSection,
                    active: tabActive(livePanes),
                    isSplit: split,
                    sessions: memberIDs,
                    cwd: session.cwd,
                    glyph: glyph
                ))
            default:
                continue
            }
        }
        return rows
    }

    private func buildSidebarItems(rows: [SidebarRow], using index: SidebarOverviewIndex) -> [SidebarItem] {
        var tabs = Set<String>()
        tabs.reserveCapacity(rows.count)
        for row in rows where row.node.kind == .tab {
            tabs.insert(row.node.id)
        }
        var linked: [String: [SidebarRow]] = [:]
        var grouped = Set<String>()
        for row in rows {
            if let tab = linkedTab(row, using: index), tabs.contains(tab) {
                linked[tab, default: []].append(row)
                grouped.insert(row.id)
            }
        }
        var items: [SidebarItem] = []
        items.reserveCapacity(rows.count - grouped.count)
        for row in rows where !grouped.contains(row.id) {
            // A linked mission has no pin of its own: it shows and changes its group's.
            let missions = row.node.kind == .tab ? (linked[row.node.id] ?? []) : []
            let linkedRows = missions.map { mission -> SidebarRow in
                var copy = mission
                copy.pinned = row.pinned
                return copy
            }
            items.append(SidebarItem(head: row, linked: linkedRows))
        }
        return items
    }

    private func orderedProjects(using nodes: [Companion.SidebarNode], projectsByID: [String: Companion.Project]) -> [Companion.Project] {
        nodes
            .filter { $0.parent == nil && $0.pinnedPosition == nil && $0.kind.rawValue == "project" }
            .sorted { $0.position < $1.position }
            .compactMap { projectsByID[$0.id] }
    }

    var sidebarRows: [SidebarRow] {
        guard let index = makeSidebarOverviewIndex(includeTabSessionMap: false) else { return [] }
        return buildSidebarRows(using: index)
    }
    func sidebarSection(_ id: String) -> InboxSection {
        let status = overview?.sessions[id]?.status.effective
        return status == .needsYou ? .needsYou : isStartingSession(id) ? .working : isUnread(id) ? .finished : status == .working || status == .starting ? .working : .idle
    }
    var orderedProjects: [Companion.Project] {
        guard let overview else { return [] }
        var projectsByID: [String: Companion.Project] = [:]
        projectsByID.reserveCapacity(overview.projects.count)
        for project in overview.projects.reversed() {
            projectsByID[project.id] = project
        }
        return orderedProjects(using: sidebarNodes(from: overview), projectsByID: projectsByID)
    }
    var sidebarItems: [SidebarItem] {
        guard let index = makeSidebarOverviewIndex() else { return [] }
        let rows = buildSidebarRows(using: index)
        return buildSidebarItems(rows: rows, using: index)
    }
    /// Computes the full Projects sidebar snapshot once for a single render or rememberProjects pass.
    var projectsSidebar: ProjectsSidebarProjection {
        guard let index = makeSidebarOverviewIndex() else { return .empty }
        let rows = buildSidebarRows(using: index)
        let items = buildSidebarItems(rows: rows, using: index)
        let projects = orderedProjects(using: index.nodes, projectsByID: index.projectsByID)
        let pinnedOrder = rawPinnedPositions(nodes: index.nodes)

        var pinnedRaw: [(offset: Int, position: Int64, item: SidebarItem)] = []
        var recents: [SidebarItem] = []
        var recentsRowCount = 0
        var projectItems: [String: [SidebarItem]] = [:]
        projectItems.reserveCapacity(projects.count)

        for (offset, item) in items.enumerated() {
            if item.head.pinned {
                let pos = pinnedOrder["\(item.head.node.kind.rawValue)/\(item.head.node.id)"] ?? .max
                pinnedRaw.append((offset, pos, item))
            } else if let projectID = item.head.project {
                projectItems[projectID, default: []].append(item)
            } else {
                recents.append(item)
                recentsRowCount += 1 + item.linked.count
            }
        }
        let pinned = pinnedRaw.sorted {
            $0.position == $1.position ? $0.offset < $1.offset : $0.position < $1.position
        }.map(\.item)

        var projectSummaries: [String: ScopeSummary] = [:]
        projectSummaries.reserveCapacity(projects.count)
        var projectStartsOpen: [String: Bool] = [:]
        projectStartsOpen.reserveCapacity(projects.count)
        let sessions = index.overview.sessions
        let locallyRead = locallyReadSessions
        for project in projects {
            if let itemsForProject = projectItems[project.id], !itemsForProject.isEmpty {
                let projectRows = itemsForProject.flatMap(\.rows)
                projectSummaries[project.id] = summary(of: projectRows, sessions: sessions, locallyRead: locallyRead)
                projectStartsOpen[project.id] = projectRows.contains { !$0.stopped }
            } else {
                projectSummaries[project.id] = .init(count: 0, state: nil, glyph: nil)
                projectStartsOpen[project.id] = false
            }
        }

        return ProjectsSidebarProjection(
            pinned: pinned,
            projects: projects,
            recents: recents,
            recentsRowCount: recentsRowCount,
            projectItems: projectItems,
            projectSummaries: projectSummaries,
            projectStartsOpen: projectStartsOpen,
            projectsByID: index.projectsByID,
            missionsByID: index.missionsByID,
            sessions: sessions,
            homeFolder: homeFolder,
            online: state == .connected
        )
    }
    func groupHead(ofMission id: String) -> SidebarRow? {
        sidebarItems.first { $0.linked.contains { $0.node == .init(kind: .mission, id: id) } }?.head
    }
    func missionPinned(_ id: String) -> Bool { groupHead(ofMission: id)?.pinned ?? (mission(id)?.pinned == true) }
    func row(id: String) -> SidebarRow? { sidebarItems.lazy.flatMap(\.rows).first { $0.id == id } }
    func sidebarItem(for id: String) -> SidebarItem? { sidebarItems.first { $0.head.id == id } }
    var pinnedItems: [SidebarItem] {
        let order = rawPinnedPositions(nodes: sidebarNodes)
        func position(_ item: SidebarItem) -> Int64 { order["\(item.head.node.kind.rawValue)/\(item.head.node.id)"] ?? .max }
        return sidebarItems.filter(\.head.pinned).enumerated().sorted {
            position($0.element) == position($1.element) ? $0.offset < $1.offset : position($0.element) < position($1.element)
        }.map(\.element)
    }
    func unpinnedItems(_ project: String?) -> [SidebarItem] { sidebarItems.filter { !$0.head.pinned && $0.head.project == project } }
    // A project's row in Projects speaks for the rows it expands to; its pinned rows show in Pinned.
    func projectSummary(_ project: String) -> ScopeSummary { summary(of: unpinnedItems(project).flatMap(\.rows)) }
    func projectStartsOpen(_ project: String) -> Bool { unpinnedItems(project).flatMap(\.rows).contains { !$0.stopped } }
    func location(of row: SidebarRow) -> RowLocation {
        let projectName = row.project.flatMap { id in overview?.projects.first { $0.id == id }?.name }
        let missionValue = row.node.kind == .mission ? mission(row.localID) : nil
        return resolveLocation(
            of: row,
            projectName: projectName,
            mission: missionValue,
            sessions: overview?.sessions ?? [:],
            home: homeFolder,
            online: state == .connected
        )
    }
    fileprivate func resolveLocation(
        of row: SidebarRow,
        projectName: String?,
        mission: Companion.Mission?,
        sessions: [String: Companion.Session],
        home: String?,
        online: Bool
    ) -> RowLocation {
        let panes: [RowLocation.PaneInput]
        if let mission {
            let fallbackSession = mission.members.first(where: { $0.lead && sessions[$0.session] != nil })
                .flatMap { sessions[$0.session] }
                ?? mission.members.compactMap { sessions[$0.session] }.first
            let cwd = (mission.cwd?.isEmpty == false ? mission.cwd : nil) ?? fallbackSession?.cwd
            let checkout = mission.checkout ?? fallbackSession?.checkout
            panes = [.init(cwd: cwd, checkout: checkout)]
        } else {
            let sessionPanes = row.sessions.compactMap { id in
                sessions[id].map { RowLocation.PaneInput(cwd: $0.cwd, checkout: $0.checkout) }
            }
            if !sessionPanes.isEmpty {
                panes = sessionPanes
            } else if let cwd = row.cwd {
                panes = [.init(cwd: cwd, checkout: nil)]
            } else {
                panes = []
            }
        }
        return RowLocation.resolve(projectName: projectName, panes: panes, home: home, online: online)
    }
    private func summary(of rows: [SidebarRow]) -> ScopeSummary {
        summary(of: rows, sessions: overview?.sessions ?? [:], locallyRead: locallyReadSessions)
    }
    private func summary(of rows: [SidebarRow], sessions: [String: Companion.Session], locallyRead: Set<String>) -> ScopeSummary {
        guard !rows.isEmpty else { return .init(count: 0, state: nil, glyph: nil) }
        let maxPriority = rows.map(\.glyph.rollupPriority).max() ?? 0
        guard maxPriority > 0, let dominant = rows.first(where: { $0.glyph.rollupPriority == maxPriority }) else {
            let live = rows.filter { !$0.stopped }, sessionIDs = rows.flatMap(\.sessions)
            if sessionIDs.contains(where: { sessions[$0]?.unread == true && !locallyRead.contains($0) }) {
                return .init(count: rows.count, state: .finished, glyph: nil)
            }
            return .init(count: rows.count, state: live.isEmpty ? .stopped : .idle, glyph: nil)
        }
        switch maxPriority {
        case 5:
            return .init(count: rows.count, state: .error, glyph: .error)
        case 4:
            let needsCount = rows.filter { $0.glyph.rollupPriority == 4 }.count
            return .init(count: rows.count, state: .needsYou(needsCount), glyph: dominant.glyph)
        case 3:
            let state: ScopeSummary.State = dominant.glyph == .interrupted ? .interrupted : .working
            return .init(count: rows.count, state: state, glyph: dominant.glyph)
        default:
            return .init(count: rows.count, state: .finished, glyph: .unread)
        }
    }
    var activeItems: [SidebarItem] {
        guard let index = makeSidebarOverviewIndex() else { return [] }
        let rows = buildSidebarRows(using: index)
        let active = Set(filterActiveRows(rows, using: index).map(\.id))
        return buildSidebarItems(rows: rows, using: index).filter { active.contains($0.head.id) }
    }
    private func rawPinnedPositions(nodes: [Companion.SidebarNode]) -> [String: Int64] {
        Dictionary(
            nodes.compactMap { node in
                node.pinnedPosition.map { ("\(node.kind.rawValue)/\(node.id)", $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
    }
    var activeSidebar: ActiveSidebarProjection {
        guard let index = makeSidebarOverviewIndex() else {
            return ActiveSidebarProjection(pinned: [], agents: [], terminals: [])
        }
        let rows = buildSidebarRows(using: index)
        let items = buildSidebarItems(rows: rows, using: index)
        let positions = rawPinnedPositions(nodes: index.nodes)
        let pinned = items.enumerated().compactMap { offset, item -> (offset: Int, position: Int64, item: SidebarItem)? in
            guard let position = item.rows.compactMap({ positions["\($0.node.kind.rawValue)/\($0.node.id)"] }).min() else {
                return nil
            }
            return (offset, position, item)
        }.sorted {
            $0.position == $1.position ? $0.offset < $1.offset : $0.position < $1.position
        }.map(\.item)
        let pinnedIDs = Set(pinned.map(\.id))
        let activeIDs = Set(filterActiveRows(rows, using: index).map(\.id))
        let unpinnedActive = items.filter { !pinnedIDs.contains($0.id) && activeIDs.contains($0.head.id) }
        return ActiveSidebarProjection(
            pinned: pinned,
            agents: unpinnedActive.filter { !$0.isTerminal },
            terminals: unpinnedActive.filter(\.isTerminal),
            projectsByID: index.projectsByID,
            missionsByID: index.missionsByID,
            sessions: index.overview.sessions,
            homeFolder: homeFolder,
            online: state == .connected
        )
    }
    // Follows the desktop's Active sidebar: a row stays while anything in it runs, or until what it left behind is
    // read. A chat and its linked missions show together while either is active.
    var activeRows: [SidebarRow] {
        guard let index = makeSidebarOverviewIndex() else { return [] }
        return filterActiveRows(buildSidebarRows(using: index), using: index)
    }
    private func filterActiveRows(_ rows: [SidebarRow], using index: SidebarOverviewIndex) -> [SidebarRow] {
        var shown = Set(rows.filter(\.active).map(\.node.id))
        shown.formUnion(rows.filter { shown.contains($0.node.id) }.compactMap { linkedTab($0, using: index) })
        return rows.filter { row in
            shown.contains(row.node.id) || linkedTab(row, using: index).map { shown.contains($0) } == true
        }
    }
    private func linkedTab(_ row: SidebarRow, using index: SidebarOverviewIndex) -> String? {
        guard row.kind == .mission,
              let chat = index.missionsByID[row.localID]?.linkedChat,
              !chat.archived,
              let session = index.overview.sessions[chat.sessionId],
              session.kind.effective != .shell else { return nil }
        return index.tabIDByPaneSession[chat.sessionId]
    }
    private func hasOpenError(_ session: Companion.Session) -> Bool {
        session.status.effective == .error && session.errorAcknowledged != true
    }
    func searchSidebar(_ text: String) -> SidebarSearchProjection {
        guard !text.isEmpty, let index = makeSidebarOverviewIndex() else { return .empty }
        let rows = buildSidebarItems(rows: buildSidebarRows(using: index), using: index)
            .flatMap(\.rows)
            .filter { $0.title.localizedCaseInsensitiveContains(text) || $0.projectName.localizedCaseInsensitiveContains(text) }
        let projects = orderedProjects(using: index.nodes, projectsByID: index.projectsByID)
            .filter { $0.name.localizedCaseInsensitiveContains(text) }
        return SidebarSearchProjection(
            rows: rows,
            projects: projects,
            projectsByID: index.projectsByID,
            missionsByID: index.missionsByID,
            sessions: index.overview.sessions,
            homeFolder: homeFolder,
            online: state == .connected
        )
    }
    func searchRows(_ text: String) -> [SidebarRow] {
        guard !text.isEmpty else { return [] }
        return sidebarItems.flatMap(\.rows).filter { $0.title.localizedCaseInsensitiveContains(text) || $0.projectName.localizedCaseInsensitiveContains(text) }
    }
    func searchProjects(_ text: String) -> [Companion.Project] {
        guard !text.isEmpty else { return [] }
        return orderedProjects.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    func actions(for row: SidebarRow) -> [SidebarAction] {
        let actions: [SidebarAction]
        if row.isSplit { actions = [.rename, .pin, .move] }
        else {
            actions = switch row.kind {
            case .chat: [.rename, .pin, .move, .fork, row.stopped ? .resume : .stop, .archive]
            case .mission: [.rename, .pin, .move, .linkToChat, .unlink, row.stopped ? .resume : .stopAll, .archive]
            case .terminal: [.rename, .pin, .move, .close]
            }
        }
        return actions.filter { action in
            if action == .unlink && mission(row.localID)?.linkedChat == nil { return false }
            let request = switch action {
            case .resume where row.kind == .mission: "resumeMission"
            case .stopAll: "stopMission"
            case .close: "close"
            case .move: "move"
            case .linkToChat: "linkMission"
            case .unlink: "unlinkMission"
            default: action.rawValue.lowercased()
            }
            return features.contains(request) && (action != .fork || features.contains("layout"))
        }
    }
    /// The `⋯` menu of an open chat or terminal, narrowed to what the host lists for this session.
    func sessionMenu(_ session: String, in tab: Companion.Tab? = nil) -> [SidebarAction] {
        guard let value = overview?.sessions[session] else { return [] }
        let moveOut = (tab ?? paneTab(session)).map { canMoveToOwnTab(session, in: $0) } ?? false
        if value.kind.effective == .shell {
            return ([.rename, .pin, .move, .moveToOwnTab, .close] as [SidebarAction]).filter { action in
                switch action {
                case .rename: supportsShell(.rename, session: session)
                case .pin: supportsShell(.pin, session: session)
                case .move: features.contains("move") && shellTab(session) != nil
                case .moveToOwnTab: moveOut
                default: supportsShell(.close, session: session)
                }
            }
        }
        let run: SidebarAction = sessionStopped(session) ? .resume : .stop
        return ([.rename, .pin, .move, .fork, .moveToOwnTab, run, .archive] as [SidebarAction]).filter { action in
            if action == .move { return features.contains("move") && chatTab(session) != nil }
            if action == .moveToOwnTab { return moveOut }
            return HostStore.ChatAction(rawValue: action.rawValue.lowercased()).map { supports($0, session: session) } ?? false
        }
    }
    private func needsYouGlyph(for reason: Companion.NeedsYouReason?) -> StatusGlyphKind {
        switch reason {
        case .approval: .approval
        case .answer: .answer
        case .unknown, nil: .needsYou
        }
    }
    private func dominantGlyph(_ glyphs: [StatusGlyphKind], stopped: Bool) -> StatusGlyphKind {
        let maxPriority = glyphs.map(\.rollupPriority).max() ?? 0
        guard maxPriority > 0 else { return stopped ? .stopped : .idle }
        return glyphs.first { $0.rollupPriority == maxPriority } ?? (stopped ? .stopped : .idle)
    }
    func statusGlyph(forSession id: String, includeUnread: Bool = true, shellCanStop: Bool = true) -> StatusGlyphKind? {
        guard let value = overview?.sessions[id] else { return nil }
        if hasOpenError(value) { return .error }
        let shellStoppedAsIdle = value.kind.effective == .shell && !shellCanStop
        if !shellStoppedAsIdle, sessionStopped(id) {
            return .stopped
        }
        switch value.status.effective {
        case .needsYou:
            return needsYouGlyph(for: value.reason?.effective)
        case .working, .starting:
            return .working
        case .stopped, .error:
            return .idle
        case .idle:
            if isStartingSession(id) { return .working }
            return includeUnread && isUnread(id) ? .unread : .idle
        }
    }
    func statusGlyph(forMission mission: Companion.Mission, includeUnread: Bool = true) -> StatusGlyphKind {
        let stopped = missionStopped(mission.id)
        let memberIDs = mission.members.map(\.session)
        let roster = memberIDs.compactMap { id in overview?.sessions[id].map { (id: id, session: $0) } }
        let phase = mission.phase?.effective
        if phase == .failed || roster.contains(where: { hasOpenError($0.session) }) { return .error }
        if !stopped {
            if !pendingQuestions(for: mission.id).isEmpty { return .answer }
            if let waiting = roster.first(where: { !sessionStopped($0.id) && $0.session.status.effective == .needsYou }) {
                return needsYouGlyph(for: waiting.session.reason?.effective)
            }
            if phase == .needsYou { return .needsYou }
            if roster.contains(where: { !sessionStopped($0.id) && ([.working, .starting].contains($0.session.status.effective) || isStartingSession($0.id)) }) || phase == .working {
                return .working
            }
        }
        if phase == .interrupted { return .interrupted }
        if stopped { return .stopped }
        if includeUnread, memberIDs.contains(where: { isUnread($0) }) { return .unread }
        return .idle
    }
    /// A stopped chat shows `.stopped`; its title and mark dim instead. A shell has no stopped header glyph.
    func headerGlyph(_ session: String) -> StatusGlyphKind? {
        statusGlyph(forSession: session, includeUnread: false, shellCanStop: false)
    }
    func isStartingSession(_ session: String) -> Bool {
        startingOverlay(session) != nil
    }
    func isArchiving(_ row: SidebarRow) -> Bool {
        switch row.kind {
        case .chat:
            guard !archivingChats.isEmpty else { return false }
            let ids: [String]
            if row.node.kind == .tab, let tab = overview?.tabs.first(where: { $0.id == row.node.id }) {
                ids = tabPaneIDs(tab)
            } else {
                ids = row.sessions
            }
            return !ids.isEmpty && ids.allSatisfy { archivingChats.contains($0) }
        case .mission:
            return archivingMissions.contains(row.localID)
        case .terminal:
            return false
        }
    }
    func stoppedChatOverlay(_ session: String) -> StoppedChatOverlay? {
        guard !archivingChats.contains(session), sessionStopped(session), overview?.sessions[session]?.kind.effective == .chat else { return nil }
        if resumingChats.contains(session) { return .resuming }
        guard state == .connected ? supports(.resume, session: session) : lastFeatures.contains("resume") else { return .card(.hidden) }
        return .card(state == .connected && overviewCurrent && !actingOnChat.contains(session) ? .enabled : .disabled)
    }
    func isArchivingSession(_ session: String) -> Bool {
        if archivingChats.contains(session) { return true }
        guard !archivingMissions.isEmpty else { return false }
        if let mission = overview?.missions.first(where: { $0.members.contains { $0.session == session } || $0.shells.contains(session) }),
           archivingMissions.contains(mission.id) {
            return true
        }
        return false
    }
    func startingOverlay(_ session: String) -> StartingSessionOverlay? {
        guard state == .connected,
              let value = overview?.sessions[session] else { return nil }
        let status = value.status.effective
        guard status != .stopped && status != .error else { return nil }
        let overlay: StartingSessionOverlay
        if status == .starting {
            overlay = value.kind.effective == .shell ? .terminal : .chat
        } else if let transition = startingTransitions[session] {
            overlay = transition.overlay
        } else {
            return nil
        }
        guard !isArchivingSession(session),
              !resumingChats.contains(session),
              !isTerminalClosed(session) else { return nil }
        return overlay
    }
    func menuLabel(_ action: SidebarAction, row: SidebarRow) -> String {
        if action == .fork && pendingChatPlacements[row.localID] != nil { return AppLocale.string("Retry placing fork") }
        if action == .unlink { return unlinkMissionLabel(row.localID) }
        return action == .pin && row.pinned ? AppLocale.string("Unpin") : action.title
    }
    func swipeActions(for row: SidebarRow, leading: Bool) -> [SidebarAction] {
        actions(for: row).filter { leading ? $0 == .pin : [.stop, .stopAll, .resume, .archive, .close].contains($0) }
    }
    func moveOrder(for target: Companion.ActionTarget, project: String?) -> [Companion.ActionTarget] {
        var result = orderedNodes(parent: project).filter { $0.id != target.id || $0.kind.rawValue != target.kind.rawValue }.compactMap { node -> Companion.ActionTarget? in
            guard let kind = Companion.ActionTarget.Kind(rawValue: node.kind.rawValue) else { return nil }
            return .init(kind: kind, id: node.id)
        }
        if sidebarNodes.contains(where: { $0.id == target.id && $0.kind.rawValue == target.kind.rawValue && $0.pinnedPosition == nil }) { result.append(target) }
        return result
    }

    enum MissionDropResult: Equatable {
        case link(session: String)
        case choose(tab: String, sessions: [String])
    }

    enum MissionDragTarget: Equatable {
        case unlinkBanner
        case row(id: String, result: MissionDropResult)
    }

    func linkedChatTitle(forMission id: String) -> String? {
        guard let chat = mission(id)?.linkedChat else { return nil }
        return overview?.sessions[chat.sessionId]?.title ?? chat.title
    }

    func unlinkMissionLabel(_ id: String) -> String {
        guard let title = linkedChatTitle(forMission: id), !title.isEmpty else { return AppLocale.string("Unlink") }
        return AppLocale.string("Unlink from \(title)")
    }

    func directChats(inTab tab: Companion.Tab) -> [String] {
        guard let overview else { return [] }
        let missionMembers = Set(overview.missions.flatMap { $0.members.map(\.session) })
        let shells = Set(tab.shells)
        var seen: Set<String> = []
        return tab.panes.sessionIDs.filter { id in
            guard seen.insert(id).inserted,
                  !shells.contains(id),
                  !missionMembers.contains(id),
                  !archivingChats.contains(id),
                  let session = overview.sessions[id],
                  session.kind.effective == .chat
            else { return false }
            return true
        }
    }

    func linkableChatCandidates(forMission id: String, inTab tabID: String? = nil) -> [String] {
        guard let overview, let mission = mission(id) else { return [] }
        let missionProject = sidebarNodes.first { $0.kind.rawValue == "mission" && $0.id == id }?.parent ?? mission.project
        let tabProjects = Dictionary(sidebarNodes.filter { $0.kind.rawValue == "tab" }.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })
        if let tabID {
            guard let tab = overview.tabs.first(where: { $0.id == tabID }),
                  (tabProjects[tab.id] ?? tab.project) == missionProject
            else { return [] }
            return directChats(inTab: tab)
        }
        var seen: Set<String> = []
        var matched: [(offset: Int, session: String)] = []
        for (offset, tab) in overview.tabs.enumerated() {
            let tabProject = tabProjects[tab.id] ?? tab.project
            guard tabProject == missionProject else { continue }
            for session in directChats(inTab: tab) where seen.insert(session).inserted {
                matched.append((offset, session))
            }
        }
        let current = mission.linkedChat?.sessionId
        return matched.sorted { lhs, rhs in
            let lhsCurrent = lhs.session == current, rhsCurrent = rhs.session == current
            if lhsCurrent != rhsCurrent { return lhsCurrent }
            switch (SessionPlacement.isULID(lhs.session), SessionPlacement.isULID(rhs.session)) {
            case (true, true):
                return lhs.session == rhs.session ? lhs.offset < rhs.offset : lhs.session > rhs.session
            case (true, false):
                return true
            case (false, true):
                return false
            case (false, false):
                return lhs.offset < rhs.offset
            }
        }.map(\.session)
    }

    func canDragMission(_ id: String) -> Bool {
        guard state == .connected, !archivingMissions.contains(id), let mission = mission(id) else { return false }
        return features.contains("linkMission") || (mission.linkedChat != nil && features.contains("unlinkMission"))
    }

    func canDropOnUnlinkBanner(mission id: String) -> Bool {
        state == .connected && features.contains("unlinkMission") && mission(id)?.linkedChat != nil
    }

    func acceptsMissionDrop(ontoRow row: SidebarRow) -> Bool {
        guard row.node.kind == .tab,
              let tab = overview?.tabs.first(where: { $0.id == row.node.id })
        else { return false }
        return !directChats(inTab: tab).isEmpty
    }

    func dropResult(mission id: String, ontoRow row: SidebarRow) -> MissionDropResult? {
        guard state == .connected,
              features.contains("linkMission"),
              let mission = mission(id),
              row.node.kind == .tab,
              row.project == (sidebarNodes.first { $0.kind.rawValue == "mission" && $0.id == id }?.parent ?? mission.project),
              let tab = overview?.tabs.first(where: { $0.id == row.node.id })
        else { return nil }
        let chats = directChats(inTab: tab)
        if chats.count == 1, chats[0] != mission.linkedChat?.sessionId {
            return .link(session: chats[0])
        }
        if chats.count > 1 {
            return .choose(tab: tab.id, sessions: chats)
        }
        return nil
    }

    struct TouchedMission: Equatable {
        let rowID: String
        let missionID: String
        let title: String
        let linked: Bool
        let canOpenMenu: Bool
        var canDrag: Bool
    }

    func resolveTouchedMission(at point: CGPoint, listFrame: CGRect, rowFrames: [String: CGRect]) -> TouchedMission? {
        guard state == .connected else { return nil }
        return visibleHitRow(at: point, listFrame: listFrame, rowFrames: rowFrames) { row -> TouchedMission? in
            guard row.kind == .mission, !archivingMissions.contains(row.localID) else { return nil }
            let canMenu = !actions(for: row).isEmpty
            let canDrag = canDragMission(row.localID)
            guard canMenu || canDrag else { return nil }
            return TouchedMission(
                rowID: row.id,
                missionID: row.localID,
                title: row.title,
                linked: mission(row.localID)?.linkedChat != nil,
                canOpenMenu: canMenu,
                canDrag: canDrag
            )
        }?.value
    }

    func resolveMissionDragTarget(
        mission id: String,
        at point: CGPoint,
        unlinkFrame: CGRect,
        listFrame: CGRect,
        rowFrames: [String: CGRect]
    ) -> MissionDragTarget? {
        guard state == .connected, canDragMission(id) else { return nil }
        if !unlinkFrame.isEmpty, canDropOnUnlinkBanner(mission: id), unlinkFrame.contains(point) {
            return .unlinkBanner
        }
        return visibleHitRow(at: point, listFrame: listFrame, rowFrames: rowFrames) { row in
            dropResult(mission: id, ontoRow: row)
        }.map { .row(id: $0.row.id, result: $0.value) }
    }

    private func visibleHitRow<Value>(
        at point: CGPoint,
        listFrame: CGRect,
        rowFrames: [String: CGRect],
        match: (SidebarRow) -> Value?
    ) -> (row: SidebarRow, value: Value)? {
        var best: (row: SidebarRow, value: Value, distance: CGFloat)?
        for (rowID, rawFrame) in rowFrames where !rawFrame.isEmpty {
            let visible = listFrame.isEmpty ? rawFrame : rawFrame.intersection(listFrame)
            guard !visible.isNull, visible.contains(point),
                  let row = row(id: rowID),
                  let value = match(row)
            else { continue }
            let distance = abs(rawFrame.midY - point.y)
            if best == nil || distance < best!.distance {
                best = (row, value, distance)
            }
        }
        return best.map { ($0.row, $0.value) }
    }
}
