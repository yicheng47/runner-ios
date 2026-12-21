import Foundation
@testable import Runner

/// Small builders for wire values, and the sample account the suites share: a MacBook holding every kind of row,
/// a Windows PC and an offline Mac mini.
enum MockData {
    static let macKey = Data(repeating: 0x11, count: 32)
    static let pcKey = Data(repeating: 0x22, count: 32)
    static let miniKey = Data(repeating: 0x33, count: 32)
    static let studioKey = Data(repeating: 0x44, count: 32)
    static let mac = HostID(rawValue: ComputerFingerprint.format(macKey))
    static let pc = HostID(rawValue: ComputerFingerprint.format(pcKey))
    static let mini = HostID(rawValue: ComputerFingerprint.format(miniKey))
    static let studio = HostID(rawValue: ComputerFingerprint.format(studioKey))
    static let empty = Companion.Overview(projects: [], tabs: [], missions: [], sessions: [:], sidebar: nil)

    static func publicKey(for host: HostID) -> Data? {
        switch host {
        case mac: macKey
        case pc: pcKey
        case mini: miniKey
        case studio: studioKey
        default: nil
        }
    }

    static func session(_ title: String, kind: Companion.SessionKind = .chat, runtime: String? = nil, cwd: String? = nil, status: Companion.Status = .idle, unread: Bool = false, checkout: Companion.Checkout? = nil) -> Companion.Session {
        let reason: WireValue<Companion.NeedsYouReason>? = status == .needsYou ? WireValue(kind == .chat ? .approval : .answer) : nil
        return .init(kind: WireValue(kind), title: title, runtime: runtime ?? (kind == .shell ? "zsh" : "claude"), cwd: cwd, status: WireValue(status), reason: reason, unread: unread, checkout: checkout)
    }
    static func mission(_ id: String, project: String?, title: String, crew: String, pinned: Bool = false, asks: [Companion.Ask] = [], linkedChat: Companion.LinkedChat? = nil, cwd: String? = nil, checkout: Companion.Checkout? = nil) -> Companion.Mission {
        .init(id: id, project: project, title: title, crew: crew, state: WireValue(.running), pinned: pinned,
              members: handles.map { .init(handle: $0, session: "\(id)-\($0)", lead: $0 == "lead") }, asks: asks, shells: [], linkedChat: linkedChat, cwd: cwd, checkout: checkout)
    }
    /// A crew's sessions, keyed as `mission(_:…)` names them: the lead on Claude, the rest on Codex, in the mission's worktree.
    static func agents(of mission: String, root: String, _ states: [Companion.Status]) -> [String: Companion.Session] {
        Dictionary(uniqueKeysWithValues: zip(handles, states).map { handle, state in
            ("\(mission)-\(handle)", session("@\(handle)", kind: .agent, runtime: handle == "lead" ? "claude" : "codex", cwd: "\(root)/.worktrees/feat-\(mission)", status: state))
        })
    }
    static func tab(_ id: String, project: String?, name: String, pinned: Bool = false, panes: Companion.Pane? = nil, shells: [String] = []) -> Companion.Tab {
        .init(id: id, project: project, name: name, pinned: pinned, panes: panes ?? .leaf(id), shells: shells)
    }
    /// Projects first, then missions and tabs as siblings in that order, which is how a host hands over its sidebar.
    static func overview(projects: [String] = [], missions: [Companion.Mission] = [], tabs: [Companion.Tab] = [], sessions: [String: Companion.Session] = [:]) -> Companion.Overview {
        let values = projects.map { Companion.Project(id: $0, name: $0) }
        let nodes: [Companion.SidebarNode] = values.enumerated().map { .init(kind: WireValue(.project), id: $0.element.id, parent: nil, position: Int64($0.offset), pinnedPosition: nil) }
            + missions.enumerated().map { .init(kind: WireValue(.mission), id: $0.element.id, parent: $0.element.project, position: Int64($0.offset), pinnedPosition: $0.element.pinned ? 0 : nil) }
            + tabs.enumerated().map { .init(kind: WireValue(.tab), id: $0.element.id, parent: $0.element.project, position: Int64($0.offset + missions.count), pinnedPosition: $0.element.pinned ? 1 : nil) }
        return .init(projects: values, tabs: tabs, missions: missions, sessions: sessions, sidebar: nodes)
    }

    private static let handles = ["lead", "coder", "reviewer"]
    private static let home = "/Users/demo", repos = "\(home)/repos"

    static func overview(for host: HostID) -> Companion.Overview {
        switch host {
        case mac: macOverview
        case pc: pcOverview
        case mini: miniOverview
        default: empty
        }
    }
    static var sessionCount: Int { [mac, pc, mini].map { overview(for: $0).sessions.count }.reduce(0, +) }

    private typealias Row = (id: String, project: String?, session: Companion.Session)
    private static var macOverview: Companion.Overview {
        let runner = "\(repos)/runner", web = "\(repos)/runner-web", quill = "\(repos)/quill"
        let rows: [Row] = [
            ("shortcuts", "runner", session("Fix tab menu shortcuts", cwd: runner, status: .needsYou)),
            ("release", "runner", session("Release notes for 0.15.1", runtime: "codex", cwd: runner, unread: true)),
            ("spec", "runner", session("Spec the #849 dialog", cwd: "\(runner)/crates/app")),
            ("shell", "runner", session("~/repos/runner", kind: .shell, cwd: runner, status: .working)),
            ("old-shell", "runner", session("~/repos/runner · stopped", kind: .shell, cwd: runner, status: .stopped)),
            ("launchd", nil, session("Explain launchd plist keys", cwd: home)),
            ("home-shell", nil, session("~", kind: .shell, cwd: home, status: .working)),
            ("retry", nil, session("Retry flaky upload test", runtime: "codex", cwd: "\(home)/notes", status: .stopped)),
            ("draft-email", "runner-web", session("Draft release email", runtime: "codex", cwd: "/tmp/drafts")),
            ("web-preview", "runner-web", session("Review web preview", cwd: web)),
            ("quill-index", "quill", session("Update book index", cwd: quill, status: .working)),
        ]
        var tabs = rows.map { tab($0.id, project: $0.project, name: "", pinned: $0.id == "shortcuts") }
        let split = tabs.firstIndex { $0.id == "quill-index" }!
        tabs[split].name = "Quill reading notes"
        tabs[split].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("quill-index"), .leaf("quill-notes"))
        tabs[split].shells = ["quill-shell"]
        var sessions = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.session) })
        sessions["quill-notes"] = session("Review reading notes", runtime: "codex", cwd: quill, status: .needsYou)
        sessions["quill-shell"] = session("zsh", kind: .shell, cwd: quill)
        sessions.merge(agents(of: "562", root: runner, [.needsYou, .working, .idle])) { first, _ in first }
        sessions.merge(agents(of: "701", root: runner, [.working, .working, .idle])) { first, _ in first }
        sessions.merge(agents(of: "697", root: runner, [.stopped, .stopped, .stopped])) { first, _ in first }
        let question = Companion.Ask(question: "release-question", from: "lead", prompt: "Ship Phase 1 as 0.15.2 on its own, or wait for Phase 2?", choices: ["Ship alone", "Wait for Phase 2"])
        // #701 reports to a live chat, so it sits in that chat's group; #697's chat is archived, so it stays a flat row.
        let missions = [
            mission("562", project: "runner", title: "#562 Mission crews", crew: "codex trio", pinned: true, asks: [question]),
            mission("701", project: "runner", title: "#701 Desktop notifications", crew: "codex pair", linkedChat: .init(sessionId: "spec", title: "Spec the #849 dialog", archived: false, reports: true)),
            mission("697", project: "runner", title: "#697 Terminal find", crew: "codex pair", linkedChat: .init(sessionId: "planning", title: "Plan the 0.19 release", archived: true, reports: true)),
        ]
        return overview(projects: ["runner", "runner-web", "quill", "social"], missions: missions, tabs: tabs, sessions: sessions)
    }
    private static var pcOverview: Companion.Overview {
        let runner = "\(repos)/runner", web = "\(repos)/runner-web"
        let rows: [Row] = [
            ("hero", "runner-web", session("Landing page hero copy", cwd: web, unread: true)),
            ("ci", "runner", session("Windows CI flake", runtime: "codex", cwd: runner, status: .working)),
            ("deploy", "runner-web", session("Fix deploy preview", runtime: "codex", cwd: web)),
        ]
        return overview(projects: ["runner-web", "runner"], tabs: rows.map { tab($0.id, project: $0.project, name: $0.session.title) }, sessions: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.session) }))
    }
    private static var miniOverview: Companion.Overview {
        let runner = "\(repos)/runner", chat = session("Fix tab menu shortcuts", cwd: runner, status: .needsYou)
        return overview(projects: ["runner"], missions: [mission("562", project: "runner", title: "#562 Mission crews", crew: "Last-known crew")],
                        tabs: [tab("shortcuts", project: "runner", name: "")],
                        sessions: agents(of: "562", root: runner, [.idle, .idle, .stopped]).merging(["shortcuts": chat]) { first, _ in first })
    }

    static func feeds(for host: HostID) -> [String: Companion.FeedPage] {
        switch host {
        case mac: ["562": page(host: "562", [
            ("you", [], "Spec missions without a crew, then land Phase 1: one crew row per mission."),
            ("lead", [], "Reading the spec and the crew code first. I'll split Phase 1 into the migration and starting from a role."),
            ("lead", ["coder"], "Phase 1 is settled. Start with the migration: add kind to crews and copy the template's slots when a mission starts."),
            ("coder", [], "Working-tree review requested."),
            ("reviewer", ["lead"], "Two findings: mission crews keep template_id, and archived missions still list their crew on the crew page."),
        ])]
        case mini: ["562": page(host: "562", [("lead", [], "Offline fixture. Reconnection is not implemented.")])]
        default: [:]
        }
    }
    private static func page(host mission: String, _ entries: [(from: String, to: [String], text: String)]) -> Companion.FeedPage {
        .init(entries: entries.enumerated().map { index, entry in
            let json: JSONValue = .object(["id": .string("\(mission)-\(index)"), "ts": .string("2026-10-26T09:\(String(format: "%02d", index)):00Z"), "from": .string(entry.from), "to": .array(entry.to.map { .string($0) }), "kind": .string("message"), "text": .string(entry.text)])
            return try! json.decode(Companion.FeedEntry.self)
        }, before: nil)
    }
}
