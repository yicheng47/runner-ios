import Darwin
import Foundation
import os
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Runner

private func sidebarThreadCPUMs(for thread: mach_port_t) -> Double {
    var info = thread_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    let userMs = Double(info.user_time.seconds) * 1_000.0 + Double(info.user_time.microseconds) / 1_000.0
    let sysMs = Double(info.system_time.seconds) * 1_000.0 + Double(info.system_time.microseconds) / 1_000.0
    return userMs + sysMs
}

private func sidebarCurrentMainThreadCPUMs() -> Double {
    sidebarThreadCPUMs(for: pthread_mach_thread_np(pthread_self()))
}

private func sidebarPumpMainRunLoopOnce(seconds: CFTimeInterval = 0.002) {
    _ = CFRunLoopRunInMode(.defaultMode, seconds, true)
}

private func sidebarDurationMs(_ duration: Duration) -> Double {
    let c = duration.components
    return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) / 1_000_000_000_000_000.0
}

private struct SidebarSampleStats: Sendable {
    let count: Int
    let median: Double
    let p95: Double
    let min: Double
    let max: Double
    let mean: Double
    let iqr: Double

    init(_ samples: [Double]) {
        let sorted = samples.sorted()
        count = sorted.count
        guard !sorted.isEmpty else {
            median = 0; p95 = 0; min = 0; max = 0; mean = 0; iqr = 0
            return
        }
        min = sorted.first!
        max = sorted.last!
        mean = sorted.reduce(0, +) / Double(sorted.count)
        median = Self.percentile(sorted, 0.50)
        p95 = Self.percentile(sorted, 0.95)
        iqr = Self.percentile(sorted, 0.75) - Self.percentile(sorted, 0.25)
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard sorted.count > 1 else { return sorted[0] }
        let idx = p * Double(sorted.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return sorted[lo] }
        let frac = idx - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }

    var formatted: String {
        String(format: "med=%.3f p95=%.3f iqr=%.3f min=%.3f max=%.3f (n=%d)", median, p95, iqr, min, max, count)
    }
}

private struct SidebarWorkloadSpec: Sendable {
    let name: String
    let populatedProjects: Int
    let pinnedOnlyProjects: Int
    let emptyProjects: Int
    let extraChatsPerPopulated: Int
    let linkedMissionsPerHead: Int
    let recentsUnlinkedChats: Int
    let recentsLinkedGroups: Int
    let recentsTerminals: Int
    let recentsMissions: Int
    let extraPinnedChats: Int
    let extraPinnedMissions: Int
    let extraPinnedTerminals: Int

    var totalProjects: Int { populatedProjects + pinnedOnlyProjects + emptyProjects }

    static let small = SidebarWorkloadSpec(
        name: "small",
        populatedProjects: 2,
        pinnedOnlyProjects: 1,
        emptyProjects: 1,
        extraChatsPerPopulated: 1,
        linkedMissionsPerHead: 1,
        recentsUnlinkedChats: 1,
        recentsLinkedGroups: 1,
        recentsTerminals: 1,
        recentsMissions: 0,
        extraPinnedChats: 1,
        extraPinnedMissions: 1,
        extraPinnedTerminals: 0
    )

    static let medium = SidebarWorkloadSpec(
        name: "medium",
        populatedProjects: 15,
        pinnedOnlyProjects: 2,
        emptyProjects: 3,
        extraChatsPerPopulated: 1,
        linkedMissionsPerHead: 1,
        recentsUnlinkedChats: 2,
        recentsLinkedGroups: 1,
        recentsTerminals: 2,
        recentsMissions: 2,
        extraPinnedChats: 2,
        extraPinnedMissions: 2,
        extraPinnedTerminals: 1
    )

    static let large = SidebarWorkloadSpec(
        name: "large",
        populatedProjects: 48,
        pinnedOnlyProjects: 4,
        emptyProjects: 8,
        extraChatsPerPopulated: 2,
        linkedMissionsPerHead: 2,
        recentsUnlinkedChats: 4,
        recentsLinkedGroups: 2,
        recentsTerminals: 3,
        recentsMissions: 4,
        extraPinnedChats: 2,
        extraPinnedMissions: 2,
        extraPinnedTerminals: 2
    )

    static func named(_ raw: String) -> SidebarWorkloadSpec? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "small", "s": .small
        case "medium", "m": .medium
        case "large", "l": .large
        default: nil
        }
    }
}

private struct SyntheticSidebarDataset: Sendable {
    let spec: SidebarWorkloadSpec
    let overview: Companion.Overview
    let toggleProjectID: String
    let toggleSessionID: String
    let toggleProjectExpectedRowCount: Int
    let collapsedLinkGroupTabIDs: [String]
    let narrowSearchQuery: String
    let broadSearchQuery: String
}

private enum SyntheticSidebarBuilder {
    static func encodeJSONValue<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func makeDataset(spec: SidebarWorkloadSpec) -> SyntheticSidebarDataset {
        let home = "/Users/demo"
        let repos = "\(home)/repos"

        var projects: [Companion.Project] = []
        var tabs: [Companion.Tab] = []
        var missions: [Companion.Mission] = []
        var sessions: [String: Companion.Session] = [:]
        var nodes: [Companion.SidebarNode] = []
        var collapsedLinkTabs: [String] = []

        var nextPosition: Int64 = 0
        var nextPinnedPos: Int64 = 0

        func addProject(_ id: String, _ name: String) {
            projects.append(.init(id: id, name: name))
            nodes.append(.init(kind: WireValue(.project), id: id, parent: nil, position: nextPosition, pinnedPosition: nil))
            nextPosition += 1
        }

        func addTab(
            id: String,
            project: String?,
            name: String,
            pinned: Bool,
            panes: Companion.Pane,
            shells: [String] = []
        ) {
            tabs.append(.init(id: id, project: project, name: name, pinned: pinned, panes: panes, shells: shells))
            let pinPos: Int64? = pinned ? { defer { nextPinnedPos += 1 }; return nextPinnedPos }() : nil
            nodes.append(.init(kind: WireValue(.tab), id: id, parent: project, position: nextPosition, pinnedPosition: pinPos))
            nextPosition += 1
        }

        func addMission(
            id: String,
            project: String?,
            title: String,
            crew: String,
            pinned: Bool,
            root: String,
            memberStates: [Companion.Status],
            unreadLead: Bool = false,
            asks: [Companion.Ask] = [],
            linkedChat: Companion.LinkedChat? = nil,
            phase: Companion.MissionPhase? = nil,
            checkout: Companion.Checkout? = nil
        ) {
            let handles = ["lead", "coder", "reviewer"]
            var members: [Companion.Member] = []
            for (idx, handle) in handles.enumerated() {
                let sid = "\(id)-\(handle)"
                let st = memberStates[min(idx, memberStates.count - 1)]
                let reason: WireValue<Companion.NeedsYouReason>? = st == .needsYou ? WireValue(.answer) : nil
                sessions[sid] = .init(
                    kind: WireValue(.agent),
                    title: "@\(handle)",
                    runtime: handle == "lead" ? "claude" : "codex",
                    cwd: "\(root)/.worktrees/m-\(id)",
                    status: WireValue(st),
                    reason: reason,
                    unread: idx == 0 && unreadLead,
                    checkout: checkout
                )
                members.append(.init(handle: handle, session: sid, lead: handle == "lead"))
            }
            let running = memberStates.contains { $0 != .stopped && $0 != .error }
            missions.append(.init(
                id: id,
                project: project,
                title: title,
                crew: crew,
                state: WireValue(running ? .running : .stopped),
                pinned: pinned,
                members: members,
                asks: asks,
                shells: [],
                linkedChat: linkedChat,
                phase: phase.map(WireValue.init),
                cwd: "\(root)/.worktrees/m-\(id)",
                checkout: checkout
            ))
            let pinPos: Int64? = pinned ? { defer { nextPinnedPos += 1 }; return nextPinnedPos }() : nil
            nodes.append(.init(kind: WireValue(.mission), id: id, parent: project, position: nextPosition, pinnedPosition: pinPos))
            nextPosition += 1
        }

        func mainCheckout(_ root: String) -> Companion.Checkout {
            .git(.init(top: root, mainCheckout: root, kind: WireValue(.main), managed: false, branch: "main", commit: "a1b2c3d"))
        }

        func linkedCheckout(_ root: String, branch: String, missing: Bool = false) -> Companion.Checkout {
            .git(.init(
                top: "\(root)/.worktrees/\(branch.replacingOccurrences(of: "/", with: "-"))",
                mainCheckout: root,
                kind: WireValue(.linked),
                managed: true,
                branch: branch,
                commit: "d4e5f60",
                missing: missing
            ))
        }

        // 1. Register all projects in deterministic order: populated, then pinned-only, then empty.
        var populatedIDs: [String] = []
        var pinnedOnlyIDs: [String] = []
        for i in 0 ..< spec.populatedProjects {
            let pid = String(format: "proj-%03d", i)
            let pname = i == 0 ? "Alpha Core" : (i % 2 == 1 ? String(format: "Project %03d searchhit", i) : String(format: "Project %03d", i))
            addProject(pid, pname)
            populatedIDs.append(pid)
        }
        for i in 0 ..< spec.pinnedOnlyProjects {
            let pid = String(format: "pinproj-%02d", i)
            addProject(pid, String(format: "PinnedOnly %02d", i))
            pinnedOnlyIDs.append(pid)
        }
        for i in 0 ..< spec.emptyProjects {
            let pid = String(format: "empty-%02d", i)
            addProject(pid, String(format: "Empty %02d", i))
        }

        // 2. Pinned-only projects: every item inside these projects is pinned so unpinnedItems(pid) is empty.
        for (idx, pid) in pinnedOnlyIDs.enumerated() {
            let root = "\(repos)/\(pid)"
            let headID = "pin-head-\(idx)"
            sessions[headID] = MockData.session(
                "Pinned coordinator \(idx)",
                cwd: root,
                status: idx == 0 ? .idle : .working,
                checkout: linkedCheckout(root, branch: "feat/pin-\(idx)")
            )
            addTab(id: headID, project: pid, name: "", pinned: true, panes: .leaf(headID))
            if idx == 0 {
                // Pinned linked group inside a pinned-only project.
                addMission(
                    id: "pin-lm-\(idx)",
                    project: pid,
                    title: "Pinned linked mission \(idx)",
                    crew: "neon trio",
                    pinned: false,
                    root: root,
                    memberStates: [.working, .idle, .idle],
                    linkedChat: .init(sessionId: headID, title: "Pinned coordinator \(idx)", archived: false, reports: true),
                    phase: .working,
                    checkout: linkedCheckout(root, branch: "feat/pin-m-\(idx)")
                )
            }
        }

        // 3. Extra pinned items belonging to populated projects (so populated projects hold both pinned & unpinned items).
        for i in 0 ..< spec.extraPinnedChats {
            let pid = populatedIDs[i % populatedIDs.count]
            let root = "\(repos)/\(pid)"
            let sid = "pin-chat-\(i)"
            sessions[sid] = MockData.session("Pinned chat \(i) beta", runtime: i % 2 == 0 ? "claude" : "codex", cwd: root, status: i == 0 ? .idle : .stopped, checkout: mainCheckout(root))
            addTab(id: sid, project: pid, name: "", pinned: true, panes: .leaf(sid))
        }
        for i in 0 ..< spec.extraPinnedMissions {
            let pid = populatedIDs[(i + 1) % populatedIDs.count]
            let root = "\(repos)/\(pid)"
            addMission(
                id: "pin-mission-\(i)",
                project: pid,
                title: "Pinned mission \(i)",
                crew: "codex trio",
                pinned: true,
                root: root,
                memberStates: [.idle, .idle, .stopped],
                phase: .settled,
                checkout: linkedCheckout(root, branch: "feat/pin-mis-\(i)")
            )
        }
        for i in 0 ..< spec.extraPinnedTerminals {
            let pid = populatedIDs[i % populatedIDs.count]
            let root = "\(repos)/\(pid)"
            let sid = "pin-shell-\(i)"
            sessions[sid] = MockData.session("Pinned shell \(i)", kind: .shell, cwd: root, status: .idle, checkout: mainCheckout(root))
            addTab(id: sid, project: pid, name: "", pinned: true, panes: .leaf(sid))
        }

        // 4. Populate each non-empty project with unpinned chats, split tabs (+ drawer shell), terminals, linked groups and unlinked missions.
        let toggleProjectID = populatedIDs[0]
        let toggleSessionID = "chat-p000-0"
        var toggleProjectRows = 0

        for (pIdx, pid) in populatedIDs.enumerated() {
            let root = "\(repos)/\(pid)"
            // Every 4th non-zero project is all-stopped so projectStartsOpen returns false for a mix of projects.
            let allStoppedProject = pIdx > 0 && (pIdx % 4 == 3)
            // Keep proj-000 strictly quiet (.idle / .stopped) so toggling chat-p000-0 deterministically switches its rollup badge.
            let isToggleProject = (pIdx == 0)

            var rowsInProject = 0

            // 4a. Standalone chat(s)
            for c in 0 ..< spec.extraChatsPerPopulated {
                let sid = String(format: "chat-p%03d-%d", pIdx, c)
                let status: Companion.Status
                let unread: Bool
                if isToggleProject {
                    status = .idle
                    unread = false
                } else if allStoppedProject {
                    status = .stopped
                    unread = false
                } else {
                    switch (pIdx + c) % 6 {
                    case 0: status = .working; unread = false
                    case 1: status = .needsYou; unread = false
                    case 2: status = .idle; unread = true
                    case 3: status = .stopped; unread = false
                    case 4: status = .error; unread = false
                    default: status = .idle; unread = false
                    }
                }
                let tag = (pIdx % 2 == 0) ? "searchhit" : "notes"
                let checkout: Companion.Checkout = (c % 2 == 0)
                    ? linkedCheckout(root, branch: "feat/p\(pIdx)-c\(c)", missing: !isToggleProject && pIdx % 11 == 5)
                    : mainCheckout(root)
                sessions[sid] = MockData.session(
                    "Chat \(pIdx)-\(c) \(tag)",
                    runtime: (pIdx + c) % 2 == 0 ? "claude" : "codex",
                    cwd: root,
                    status: status,
                    unread: unread,
                    checkout: checkout
                )
                addTab(id: sid, project: pid, name: "", pinned: false, panes: .leaf(sid))
                rowsInProject += 1
            }

            // 4b. Split tab with 2 panes + 1 drawer shell
            let splitTabID = String(format: "split-p%03d", pIdx)
            let paneA = "\(splitTabID)-a"
            let paneB = "\(splitTabID)-b"
            let drawerShell = "\(splitTabID)-drawer"
            let splitStatusA: Companion.Status = (isToggleProject ? .idle : (allStoppedProject ? .stopped : (pIdx % 5 == 0 ? .working : .idle)))
            let splitStatusB: Companion.Status = (isToggleProject ? .idle : (allStoppedProject ? .stopped : (pIdx % 7 == 2 ? .needsYou : .idle)))
            sessions[paneA] = MockData.session("Split A \(pIdx)", runtime: "claude", cwd: root, status: splitStatusA, checkout: mainCheckout(root))
            sessions[paneB] = MockData.session("Split B \(pIdx)", runtime: "codex", cwd: "\(root)/.worktrees/split-\(pIdx)", status: splitStatusB, checkout: linkedCheckout(root, branch: "feat/split-\(pIdx)"))
            sessions[drawerShell] = MockData.session("zsh", kind: .shell, cwd: root, status: .idle, checkout: mainCheckout(root))
            addTab(
                id: splitTabID,
                project: pid,
                name: "Split workspace \(pIdx)",
                pinned: false,
                panes: .split(WireValue(.row), [0.5, 0.5], .leaf(paneA), .leaf(paneB)),
                shells: [drawerShell]
            )
            rowsInProject += 1

            // 4c. Terminal tab
            let shellID = String(format: "shell-p%03d", pIdx)
            let shellStatus: Companion.Status = (allStoppedProject || pIdx % 3 == 2) ? .stopped : .idle
            sessions[shellID] = MockData.session("zsh \(pid)", kind: .shell, cwd: root, status: shellStatus, checkout: .plain(missing: false))
            addTab(id: shellID, project: pid, name: "", pinned: false, panes: .leaf(shellID))
            rowsInProject += 1

            // 4d. Coordinator chat + linked mission(s)
            let headChatID = String(format: "head-p%03d", pIdx)
            let headStatus: Companion.Status = isToggleProject ? .idle : (allStoppedProject ? .stopped : .idle)
            sessions[headChatID] = MockData.session(
                "Coordinator \(pIdx)",
                runtime: "claude",
                cwd: root,
                status: headStatus,
                checkout: mainCheckout(root)
            )
            addTab(id: headChatID, project: pid, name: "", pinned: false, panes: .leaf(headChatID))
            rowsInProject += 1
            if pIdx > 0 && pIdx % 3 == 1 {
                collapsedLinkTabs.append(headChatID)
            }

            for m in 0 ..< spec.linkedMissionsPerHead {
                let mid = String(format: "lm-p%03d-%d", pIdx, m)
                let states: [Companion.Status]
                let phase: Companion.MissionPhase?
                if isToggleProject {
                    states = [.idle, .idle, .stopped]
                    phase = .settled
                } else if allStoppedProject {
                    states = [.stopped, .stopped, .stopped]
                    phase = .ended
                } else if m == 0 && pIdx % 4 == 1 {
                    states = [.working, .working, .idle]
                    phase = .working
                } else if m == 1 && pIdx % 5 == 0 {
                    states = [.needsYou, .idle, .idle]
                    phase = .needsYou
                } else {
                    states = [.idle, .stopped, .stopped]
                    phase = .settled
                }
                addMission(
                    id: mid,
                    project: pid,
                    title: "Linked mission \(pIdx)-\(m) \(pIdx % 2 == 0 ? "searchhit" : "work")",
                    crew: "neon trio",
                    pinned: false,
                    root: root,
                    memberStates: states,
                    unreadLead: !isToggleProject && !allStoppedProject && pIdx % 6 == 2 && m == 0,
                    linkedChat: .init(sessionId: headChatID, title: "Coordinator \(pIdx)", archived: false, reports: true),
                    phase: phase,
                    checkout: linkedCheckout(root, branch: "feat/lm-\(pIdx)-\(m)")
                )
                rowsInProject += 1
            }

            // 4e. Unlinked mission (every 2nd project uses an archived linkedChat to exercise flat fallback)
            let umid = String(format: "um-p%03d", pIdx)
            let umStates: [Companion.Status] = isToggleProject ? [.stopped, .stopped, .stopped] : (allStoppedProject ? [.stopped, .stopped, .stopped] : [.idle, .stopped, .stopped])
            let archivedLink: Companion.LinkedChat? = (pIdx % 2 == 1)
                ? .init(sessionId: "archived-\(pIdx)", title: "Archived plan \(pIdx)", archived: true, reports: true)
                : nil
            addMission(
                id: umid,
                project: pid,
                title: "Standalone mission \(pIdx)",
                crew: "codex duo",
                pinned: false,
                root: root,
                memberStates: umStates,
                linkedChat: archivedLink,
                phase: isToggleProject || allStoppedProject ? .ended : .settled,
                checkout: linkedCheckout(root, branch: "feat/um-\(pIdx)")
            )
            rowsInProject += 1

            if isToggleProject {
                toggleProjectRows = rowsInProject
            }
        }

        // 5. Recents (project == nil)
        for i in 0 ..< spec.recentsUnlinkedChats {
            let sid = "recent-chat-\(i)"
            sessions[sid] = MockData.session("Recent chat \(i) \(i == 0 ? "searchhit" : "misc")", runtime: "codex", cwd: home, status: i % 2 == 0 ? .idle : .stopped)
            addTab(id: sid, project: nil, name: "", pinned: false, panes: .leaf(sid))
        }
        for i in 0 ..< spec.recentsLinkedGroups {
            let headID = "recent-head-\(i)"
            sessions[headID] = MockData.session("Recent coordinator \(i)", runtime: "claude", cwd: home, status: .idle)
            addTab(id: headID, project: nil, name: "", pinned: false, panes: .leaf(headID))
            addMission(
                id: "recent-lm-\(i)",
                project: nil,
                title: "Recent linked mission \(i)",
                crew: "neon trio",
                pinned: false,
                root: home,
                memberStates: [.idle, .stopped, .stopped],
                linkedChat: .init(sessionId: headID, title: "Recent coordinator \(i)", archived: false, reports: true),
                phase: .settled
            )
        }
        for i in 0 ..< spec.recentsTerminals {
            let sid = "recent-shell-\(i)"
            sessions[sid] = MockData.session("Recent shell \(i)", kind: .shell, cwd: home, status: i == 0 ? .working : .stopped)
            addTab(id: sid, project: nil, name: "", pinned: false, panes: .leaf(sid))
        }
        for i in 0 ..< spec.recentsMissions {
            addMission(
                id: "recent-um-\(i)",
                project: nil,
                title: "Recent mission \(i)",
                crew: "codex duo",
                pinned: false,
                root: home,
                memberStates: [.stopped, .stopped, .stopped],
                phase: .ended
            )
        }

        // Reverse sidebar node array so position & pinnedPosition sorting does real work on every build.
        nodes.reverse()

        let overview = Companion.Overview(
            projects: projects,
            tabs: tabs,
            missions: missions,
            sessions: sessions,
            sidebar: nodes
        )

        return SyntheticSidebarDataset(
            spec: spec,
            overview: overview,
            toggleProjectID: toggleProjectID,
            toggleSessionID: toggleSessionID,
            toggleProjectExpectedRowCount: toggleProjectRows,
            collapsedLinkGroupTabIDs: collapsedLinkTabs,
            narrowSearchQuery: "Alpha Core",
            broadSearchQuery: "searchhit"
        )
    }
}

private final class SidebarBenchmarkConnection: CompanionConnection, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var deliver: (@Sendable (HostEvent) async -> Void)?
        var lifetime: CheckedContinuation<Void, Never>?
        var stopped = false
        var overviewJSON: JSONValue = .null
        var catalogJSON: JSONValue = .null
        var homeFolderJSON: JSONValue = .null
    }

    init(overview: Companion.Overview) throws {
        let overviewJSON = try SyntheticSidebarBuilder.encodeJSONValue(overview)
        let catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [.init(id: "default", name: "Default")],
            activeAccount: "default",
            crews: [],
            projects: overview.projects.map { .init(id: $0.id, name: $0.name, path: "/Users/demo/repos/\($0.id)") },
            recentFolders: ["/Users/demo"]
        )
        let catalogJSON = try SyntheticSidebarBuilder.encodeJSONValue(catalog)
        let homeFolderJSON = try SyntheticSidebarBuilder.encodeJSONValue(Companion.FolderPage(path: "/Users/demo", parent: "/Users", folders: []))
        lock.withLock {
            $0.overviewJSON = overviewJSON
            $0.catalogJSON = catalogJSON
            $0.homeFolderJSON = homeFolderJSON
        }
    }

    func run(
        secret: PairingSecret?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String,
        deliver: @escaping @Sendable (HostEvent) async -> Void
    ) async {
        lock.withLock {
            $0.deliver = deliver
            $0.stopped = false
        }
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: MockConnection.features
        )
        await deliver(.route(.relay, nil))
        await deliver(.state(.connected))
        let applied = AppliedMessage()
        await deliver(.message(.welcome(welcome), applied))
        await applied.wait()

        let alreadyStopped = lock.withLock { $0.stopped }
        guard !alreadyStopped else { return }
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { state -> Bool in
                if state.stopped { return true }
                state.lifetime = continuation
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func stop(detaching: [String]) async {
        let continuation = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.stopped = true
            state.deliver = nil
            let c = state.lifetime
            state.lifetime = nil
            return c
        }
        continuation?.resume()
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        switch make(1) {
        case .overview:
            return lock.withLock { $0.overviewJSON }
        case .catalog:
            return lock.withLock { $0.catalogJSON }
        case .folders:
            return lock.withLock { $0.homeFolderJSON }
        default:
            return .object([:])
        }
    }

    struct AppliedCapture: Sendable {
        let instant: ContinuousClock.Instant
        let mainThreadCPUMs: Double
    }

    @MainActor
    @discardableResult
    func deliverStatus(
        session: String,
        status: Companion.Status,
        reason: Companion.NeedsYouReason? = nil,
        unread: Bool = false,
        errorAcknowledged: Bool? = nil
    ) async -> AppliedCapture {
        let mainThread = pthread_mach_thread_np(pthread_self())
        guard let deliver = lock.withLock({ $0.deliver }) else {
            return AppliedCapture(instant: ContinuousClock.now, mainThreadCPUMs: sidebarThreadCPUMs(for: mainThread))
        }
        let captured = OSAllocatedUnfairLock<AppliedCapture?>(initialState: nil)
        let applied = AppliedMessage {
            captured.withLock {
                $0 = AppliedCapture(instant: ContinuousClock.now, mainThreadCPUMs: sidebarThreadCPUMs(for: mainThread))
            }
        }
        let push = Companion.StatusPush(
            session: session,
            status: WireValue(status),
            reason: reason.map(WireValue.init),
            unread: unread,
            errorAcknowledged: errorAcknowledged
        )
        await deliver(.message(.status(push), applied))
        return captured.withLock { $0 } ?? AppliedCapture(instant: ContinuousClock.now, mainThreadCPUMs: sidebarThreadCPUMs(for: mainThread))
    }
}

@Suite(.serialized)
@MainActor
struct SidebarPerformanceTests {
    private let mac = MockData.mac

    private struct ProfileConfig {
        let fullMode: Bool
        let specs: [SidebarWorkloadSpec]
        let dataWarmups: Int
        let dataReps: Int
        let uiInitialWarmups: Int
        let uiInitialReps: Int
        let uiStatusWarmups: Int
        let uiStatusReps: Int
        let uiSearchWarmups: Int
        let uiSearchReps: Int

        static func fromEnvironment() -> ProfileConfig {
            let env = ProcessInfo.processInfo.environment
            let full = env["SIDEBAR_PROFILE"] == "1"
            if !full {
                return ProfileConfig(
                    fullMode: false,
                    specs: [.small],
                    dataWarmups: 1,
                    dataReps: 2,
                    uiInitialWarmups: 0,
                    uiInitialReps: 1,
                    uiStatusWarmups: 1,
                    uiStatusReps: 2,
                    uiSearchWarmups: 1,
                    uiSearchReps: 2
                )
            }
            let parsedSpecs: [SidebarWorkloadSpec]
            if let raw = env["SIDEBAR_PROFILE_SIZES"], !raw.isEmpty {
                let resolved = raw.split(separator: ",").compactMap { SidebarWorkloadSpec.named(String($0)) }
                parsedSpecs = resolved.isEmpty ? [.small, .medium, .large] : resolved
            } else {
                parsedSpecs = [.small, .medium, .large]
            }
            return ProfileConfig(
                fullMode: true,
                specs: parsedSpecs,
                dataWarmups: 3,
                dataReps: 15,
                uiInitialWarmups: 1,
                uiInitialReps: 5,
                uiStatusWarmups: 3,
                uiStatusReps: 12,
                uiSearchWarmups: 2,
                uiSearchReps: 8
            )
        }
    }

    private func makeBenchmarkHosts(
        dataset: SyntheticSidebarDataset,
        connection: SidebarBenchmarkConnection,
        presetOpenState: [String: Bool]? = nil
    ) async throws -> (Hosts, HostStore, UserDefaults, String, () -> Void) {
        let name = "sperf-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: name)
        try keychain.saveDeviceCredential("mock")
        let publicKey = MockData.macKey
        let fingerprint = ComputerFingerprint.format(publicKey)
        let computer = AccountComputer(
            id: fingerprint,
            relayHostID: "1",
            name: "Mac",
            info: .init(platform: "macos", runnerVersion: "0.24.0"),
            fingerprint: fingerprint,
            online: true
        )
        try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "Mac", pairedAt: Date()))
        MockDirectory.serve([computer], at: name)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let session = URLSession(configuration: config)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        if let presetOpenState {
            defaults.set([fingerprint: presetOpenState], forKey: "sessionsOpen.v1")
        }
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(name).test")!, session: session),
            keychain: keychain,
            connectionFactory: { _, _ in connection }
        )
        hosts.sidebarView = .projects
        hosts.setActive(true)
        for _ in 0..<400 {
            if let host = hosts.computer(mac), host.overview != nil, host.state == .connected, !host.features.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let host = try #require(hosts.computer(mac))
        try #require(host.overview != nil && host.state == .connected)
        let cleanup = {
            host.forget()
            hosts.setActive(false)
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: name)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: fingerprint)
            MockDirectory.remove(name)
        }
        return (hosts, host, defaults, fingerprint, cleanup)
    }

    private func presetOpenMap(for dataset: SyntheticSidebarDataset, expanded: Bool) -> [String: Bool] {
        var map: [String: Bool] = [
            SessionsSection.projects.rawValue: true,
            SessionsSection.recents.rawValue: true
        ]
        for project in dataset.overview.projects {
            map["project:\(project.id)"] = expanded
        }
        for tabID in dataset.collapsedLinkGroupTabIDs {
            map["linkGroup:\(tabID)"] = false
        }
        return map
    }

    private func findCollectionView(in view: UIView) -> UICollectionView? {
        if let cv = view as? UICollectionView { return cv }
        for sub in view.subviews {
            if let found = findCollectionView(in: sub) { return found }
        }
        return nil
    }

    private func totalItems(in collectionView: UICollectionView) -> Int {
        (0 ..< collectionView.numberOfSections).reduce(0) { $0 + collectionView.numberOfItems(inSection: $1) }
    }

    private func findTextField(in view: UIView) -> UITextField? {
        if let tf = view as? UITextField { return tf }
        for sub in view.subviews {
            if let found = findTextField(in: sub) { return found }
        }
        return nil
    }

    private func findAccessibilityElement(withIdentifier id: String, in root: Any) -> NSObject? {
        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        var stack: [Any] = [root]
        var seen: Set<ObjectIdentifier> = []
        while let current = stack.popLast() {
            if let obj = current as? NSObject {
                let oid = ObjectIdentifier(obj)
                if !seen.insert(oid).inserted { continue }
                if obj.responds(to: idSelector),
                   let foundID = obj.value(forKey: "accessibilityIdentifier") as? String,
                   foundID == id {
                    return obj
                }
                if let elements = obj.accessibilityElements {
                    for el in elements { stack.append(el) }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 && count < 4096 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) {
                            stack.append(child)
                        }
                    }
                }
                if let view = obj as? UIView {
                    for sub in view.subviews { stack.append(sub) }
                }
            }
        }
        return nil
    }

    private func accessibilityStrings(in root: Any) -> [String] {
        var out: [String] = []
        var stack: [Any] = [root]
        var seen: Set<ObjectIdentifier> = []
        while let current = stack.popLast() {
            if let obj = current as? NSObject {
                let oid = ObjectIdentifier(obj)
                if !seen.insert(oid).inserted { continue }
                if let label = obj.accessibilityLabel, !label.isEmpty { out.append(label) }
                if let val = obj.accessibilityValue, !val.isEmpty { out.append(val) }
                if let elements = obj.accessibilityElements {
                    for el in elements { stack.append(el) }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 && count < 4096 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) { stack.append(child) }
                    }
                }
                if let view = obj as? UIView {
                    for sub in view.subviews { stack.append(sub) }
                }
            }
        }
        return out
    }

    private struct UIFlushMetrics {
        let wallMs: Double
        let cpuMs: Double
        let passes: Int
        let usedRunLoop: Bool
    }

    private func flushHostedUI(
        window: UIWindow,
        timeout: Duration = .seconds(15),
        until condition: () -> Bool
    ) throws -> UIFlushMetrics {
        let t0 = ContinuousClock.now
        let cpu0 = sidebarCurrentMainThreadCPUMs()
        var passes = 0
        var usedRunLoop = false

        window.setNeedsLayout()
        window.layoutIfNeeded()
        CATransaction.flush()
        passes += 1

        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            usedRunLoop = true
            sidebarPumpMainRunLoopOnce(seconds: 0.002)
            CATransaction.flush()
            window.layoutIfNeeded()
            passes += 1
        }
        window.layoutIfNeeded()
        CATransaction.flush()

        let wallMs = sidebarDurationMs(ContinuousClock.now - t0)
        let cpuMs = max(0, sidebarCurrentMainThreadCPUMs() - cpu0)
        try #require(condition(), "Hosted UI completion signal did not fire within timeout")
        return UIFlushMetrics(wallMs: wallMs, cpuMs: cpuMs, passes: passes, usedRunLoop: usedRunLoop)
    }

    private func mountSessionsWindow(hosts: Hosts) throws -> (UIWindow, () -> Void) {
        let controller = UIHostingController(rootView: ContentView().environment(hosts))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let bounds = scene.coordinateSpace.bounds
        window.frame = bounds.width > 0 ? bounds : CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        let teardown = {
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
            previousKey?.makeKey()
        }
        return (window, teardown)
    }

    private func findAccessibilityElementInVisibleCells(withIdentifier id: String, in collectionView: UICollectionView) -> NSObject? {
        for cell in collectionView.visibleCells {
            if let found = findAccessibilityElement(withIdentifier: id, in: cell) {
                return found
            }
        }
        return nil
    }

    private func scrollElementIntoView(
        identifier: String,
        in window: UIWindow,
        collectionView: UICollectionView
    ) async throws -> NSObject {
        if let found = findAccessibilityElementInVisibleCells(withIdentifier: identifier, in: collectionView) {
            return found
        }
        let maxOffsetY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        var y: CGFloat = 0
        let step: CGFloat = max(180, collectionView.bounds.height * 0.45)
        while y <= maxOffsetY + step {
            collectionView.setContentOffset(CGPoint(x: 0, y: min(y, maxOffsetY)), animated: false)
            window.layoutIfNeeded()
            CATransaction.flush()
            sidebarPumpMainRunLoopOnce(seconds: 0.005)
            if let found = findAccessibilityElementInVisibleCells(withIdentifier: identifier, in: collectionView) {
                return found
            }
            if y >= maxOffsetY { break }
            y += step
        }
        return try #require(findAccessibilityElementInVisibleCells(withIdentifier: identifier, in: collectionView), "Could not locate \(identifier) in collection view visible cells")
    }

    /// Replicates the exact HostStore calls performed by one ProjectsView.allProjects(host) pass on unmodified baseline.
    private func baselineProjectsDataPass(host: HostStore, expandedProjects: Set<String>) -> (pinned: Int, projects: Int, summaryRows: Int, expandedRows: Int, recentsRows: Int) {
        let pinned = host.pinnedItems
        let projects = host.orderedProjects
        let recents = host.unpinnedItems(nil)
        var summaryRows = 0
        var expandedRows = 0
        for project in projects {
            let summary = host.projectSummary(project.id)
            summaryRows += summary.count
            if expandedProjects.contains(project.id) {
                let items = host.unpinnedItems(project.id)
                for item in items {
                    expandedRows += item.rows.count
                }
            }
        }
        return (pinned.reduce(0) { $0 + $1.rows.count }, projects.count, summaryRows, expandedRows, recents.reduce(0) { $0 + $1.rows.count })
    }

    @Test func sidebarProfileWorkload() async throws {
        let cfg = ProfileConfig.fromEnvironment()
        var isDebugOpt = false
        assert({ isDebugOpt = true; return true }())
        let optLabel = isDebugOpt ? "unoptimized (-Onone)" : "optimized (-O)"
        let envLabel = ProcessInfo.processInfo.environment["SIDEBAR_PROFILE_LABEL"]
        let buildConfig = envLabel.map { "\($0) [\(optLabel)]" } ?? optLabel
        let sceneBounds = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.coordinateSpace.bounds ?? .zero

        print("=== SIDEBAR PROFILE START ===")
        print("mode=\(cfg.fullMode ? "FULL" : "SMOKE") build=\(buildConfig) window=\(Int(sceneBounds.width))x\(Int(sceneBounds.height)) workloads=\(cfg.specs.map(\.name))")

        for spec in cfg.specs {
            try await runWorkload(spec: spec, cfg: cfg)
        }
        print("=== SIDEBAR PROFILE END ===")
    }

    private func runWorkload(spec: SidebarWorkloadSpec, cfg: ProfileConfig) async throws {
        let dataset = SyntheticSidebarBuilder.makeDataset(spec: spec)
        let overview = dataset.overview
        let conn = try SidebarBenchmarkConnection(overview: overview)
        let (hosts, host, _, _, cleanup) = try await makeBenchmarkHosts(
            dataset: dataset,
            connection: conn,
            presetOpenState: presetOpenMap(for: dataset, expanded: false)
        )
        defer { cleanup() }

        // 0. Measure exact dataset & sidebar topology counts.
        let orderedProjects = host.orderedProjects
        let allRows = host.sidebarRows
        let allItems = host.sidebarItems
        let pinnedItems = host.pinnedItems
        let recentsItems = host.unpinnedItems(nil)
        let activeProjection = host.activeSidebar
        let narrowRows = host.searchRows(dataset.narrowSearchQuery)
        let narrowProjects = host.searchProjects(dataset.narrowSearchQuery)
        let broadRows = host.searchRows(dataset.broadSearchQuery)
        let broadProjects = host.searchProjects(dataset.broadSearchQuery)

        let emptyUnpinnedCount = orderedProjects.filter { host.unpinnedItems($0.id).isEmpty }.count
        let startsOpenCount = orderedProjects.filter { host.projectStartsOpen($0.id) }.count
        let unpinnedProjectRows = orderedProjects.reduce(0) { $0 + host.unpinnedItems($1.id).flatMap(\.rows).count }
        let linkedMissionCount = allItems.reduce(0) { $0 + $1.linked.count }
        let splitTabCount = allRows.filter(\.isSplit).count
        let allProjectIDSet = Set(orderedProjects.map(\.id))

        try #require(orderedProjects.count == spec.totalProjects)
        try #require(emptyUnpinnedCount == spec.pinnedOnlyProjects + spec.emptyProjects)
        try #require(host.projectSummary(dataset.toggleProjectID).count == dataset.toggleProjectExpectedRowCount)
        try #require(host.projectSummary(dataset.toggleProjectID).glyph == nil)

        let tag = "[\(spec.name)]"
        print("\(tag) counts projects=\(orderedProjects.count) (populated=\(spec.populatedProjects), pinnedOnly=\(spec.pinnedOnlyProjects), empty=\(spec.emptyProjects), zeroUnpinned=\(emptyUnpinnedCount), startsOpen=\(startsOpenCount)) tabs=\(overview.tabs.count) (split=\(splitTabCount)) missions=\(overview.missions.count) (linked=\(linkedMissionCount)) sessions=\(overview.sessions.count) nodes=\(host.sidebarNodes.count)")
        print("\(tag) rows totalRows=\(allRows.count) totalItems=\(allItems.count) pinnedItems=\(pinnedItems.count)/rows=\(pinnedItems.flatMap(\.rows).count) recentsItems=\(recentsItems.count)/rows=\(recentsItems.flatMap(\.rows).count) unpinnedProjectRows=\(unpinnedProjectRows) activeRows=\((activeProjection.pinned + activeProjection.agents + activeProjection.terminals).flatMap(\.rows).count)")
        print("\(tag) search narrow('\(dataset.narrowSearchQuery)'): rows=\(narrowRows.count) projects=\(narrowProjects.count) | broad('\(dataset.broadSearchQuery)'): rows=\(broadRows.count) projects=\(broadProjects.count)")

        // 1. Data-layer isolated timings (wall + main-thread CPU).
        func measureData(_ label: String, work: () -> Int) {
            var wall: [Double] = []
            var cpu: [Double] = []
            var sink = 0
            for rep in 0 ..< (cfg.dataWarmups + cfg.dataReps) {
                let t0 = ContinuousClock.now
                let cpu0 = sidebarCurrentMainThreadCPUMs()
                let value = work()
                let dt = sidebarDurationMs(ContinuousClock.now - t0)
                let dcpu = max(0, sidebarCurrentMainThreadCPUMs() - cpu0)
                sink &+= value
                if rep >= cfg.dataWarmups {
                    wall.append(dt)
                    cpu.append(dcpu)
                }
            }
            print("\(tag) \(label)_wall: \(SidebarSampleStats(wall).formatted) | cpu: \(SidebarSampleStats(cpu).formatted) sink=\(sink)")
        }

        measureData("data_sidebarRows_single") { host.sidebarRows.count }
        measureData("data_sidebarItems_single") { host.sidebarItems.count }
        measureData("data_orderedProjects_single") { host.orderedProjects.count }
        measureData("data_projects_pass_collapsed") {
            let r = baselineProjectsDataPass(host: host, expandedProjects: [])
            return r.pinned + r.summaryRows + r.recentsRows
        }
        measureData("data_projects_pass_expanded") {
            let r = baselineProjectsDataPass(host: host, expandedProjects: allProjectIDSet)
            return r.pinned + r.summaryRows + r.expandedRows + r.recentsRows
        }
        measureData("data_activeSidebar") {
            let p = host.activeSidebar
            return p.pinned.count + p.agents.count + p.terminals.count
        }
        measureData("data_search_narrow") {
            host.searchRows(dataset.narrowSearchQuery).count + host.searchProjects(dataset.narrowSearchQuery).count
        }
        measureData("data_search_broad") {
            host.searchRows(dataset.broadSearchQuery).count + host.searchProjects(dataset.broadSearchQuery).count
        }
        measureData("data_locations_all_rows") {
            var c = 0
            for row in allRows {
                if host.location(of: row).activeLine.isEmpty { c += 1 } else { c += 2 }
            }
            return c
        }

        // 1b. Cold rememberProjects (fresh UserDefaults each rep).
        do {
            var wall: [Double] = []
            var cpu: [Double] = []
            for rep in 0 ..< (cfg.dataWarmups + cfg.dataReps) {
                let cRem = try SidebarBenchmarkConnection(overview: overview)
                let (hRem, _, defaults, fp, cleanRem) = try await makeBenchmarkHosts(dataset: dataset, connection: cRem, presetOpenState: nil)
                let t0 = ContinuousClock.now
                let cpu0 = sidebarCurrentMainThreadCPUMs()
                hRem.rememberProjects(on: mac)
                let dt = sidebarDurationMs(ContinuousClock.now - t0)
                let dcpu = max(0, sidebarCurrentMainThreadCPUMs() - cpu0)
                let saved = (defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]])?[fp]
                try #require(saved?.count == spec.totalProjects)
                cleanRem()
                if rep >= cfg.dataWarmups {
                    wall.append(dt)
                    cpu.append(dcpu)
                }
            }
            print("\(tag) data_rememberProjects_cold_wall: \(SidebarSampleStats(wall).formatted) | cpu: \(SidebarSampleStats(cpu).formatted)")
        }

        // 1c. Pure status push apply time (no hosted UI observing).
        do {
            var wall: [Double] = []
            var cpu: [Double] = []
            for rep in 0 ..< (cfg.dataWarmups + cfg.dataReps) {
                let urgent = rep % 2 == 0
                let t0 = ContinuousClock.now
                let cpu0 = sidebarCurrentMainThreadCPUMs()
                let applied = await conn.deliverStatus(
                    session: dataset.toggleSessionID,
                    status: urgent ? .needsYou : .idle,
                    reason: urgent ? .approval : nil,
                    unread: false
                )
                if rep >= cfg.dataWarmups {
                    wall.append(sidebarDurationMs(applied.instant - t0))
                    cpu.append(max(0, applied.mainThreadCPUMs - cpu0))
                }
            }
            // Reset toggle session to quiet idle.
            await conn.deliverStatus(session: dataset.toggleSessionID, status: .idle, reason: nil, unread: false)
            print("\(tag) data_status_push_apply_wall: \(SidebarSampleStats(wall).formatted) | cpu: \(SidebarSampleStats(cpu).formatted)")
        }

        // Keep `hosts` alive across data section above, then tear down before hosted UI runs.
        _ = hosts

        // 2. Hosted SwiftUI initial renders: cold (fresh UserDefaults -> rememberProjects), collapsed, and expanded.
        func measureHostedInitialRender(label: String, presetOpenState: [String: Bool]?, requireRemembered: Bool) async throws {
            var wall: [Double] = []
            var cpu: [Double] = []
            var itemCounts: [Int] = []
            for rep in 0 ..< (cfg.uiInitialWarmups + cfg.uiInitialReps) {
                let cInit = try SidebarBenchmarkConnection(overview: overview)
                let (hInit, _, defaults, fp, cleanInit) = try await makeBenchmarkHosts(dataset: dataset, connection: cInit, presetOpenState: presetOpenState)
                let t0 = ContinuousClock.now
                let cpu0 = sidebarCurrentMainThreadCPUMs()
                let (window, teardown) = try mountSessionsWindow(hosts: hInit)
                _ = try flushHostedUI(window: window) {
                    guard let cv = findCollectionView(in: window),
                          totalItems(in: cv) > 0,
                          !cv.visibleCells.isEmpty
                    else { return false }
                    if requireRemembered {
                        guard let saved = (defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]])?[fp],
                              saved.count >= spec.totalProjects
                        else { return false }
                    }
                    return true
                }
                let dt = sidebarDurationMs(ContinuousClock.now - t0)
                let dcpu = max(0, sidebarCurrentMainThreadCPUMs() - cpu0)
                let cv = try #require(findCollectionView(in: window))
                let count = totalItems(in: cv)
                teardown()
                cleanInit()
                if rep >= cfg.uiInitialWarmups {
                    wall.append(dt)
                    cpu.append(dcpu)
                    itemCounts.append(count)
                }
            }
            print("\(tag) \(label)_wall: \(SidebarSampleStats(wall).formatted) | cpu: \(SidebarSampleStats(cpu).formatted) listItems=\(itemCounts.last ?? 0)")
        }

        try await measureHostedInitialRender(label: "hosted_initial_render_cold", presetOpenState: nil, requireRemembered: true)
        try await measureHostedInitialRender(label: "hosted_initial_render_collapsed", presetOpenState: presetOpenMap(for: dataset, expanded: false), requireRemembered: false)
        try await measureHostedInitialRender(label: "hosted_initial_render_expanded", presetOpenState: presetOpenMap(for: dataset, expanded: true), requireRemembered: false)

        // 3. Hosted SwiftUI status/unread change — COLLAPSED projects.
        do {
            let cCol = try SidebarBenchmarkConnection(overview: overview)
            let (hCol, hostCol, _, _, cleanCol) = try await makeBenchmarkHosts(
                dataset: dataset,
                connection: cCol,
                presetOpenState: presetOpenMap(for: dataset, expanded: false)
            )
            defer { cleanCol() }
            let (window, teardown) = try mountSessionsWindow(hosts: hCol)
            defer { teardown() }

            _ = try flushHostedUI(window: window) {
                guard let cv = findCollectionView(in: window), totalItems(in: cv) > 0, !cv.visibleCells.isEmpty else { return false }
                return true
            }
            try await Task.sleep(for: .milliseconds(80))
            window.layoutIfNeeded()
            CATransaction.flush()

            let cv = try #require(findCollectionView(in: window))
            let projectElemID = "sessions.project.\(dataset.toggleProjectID)"
            _ = try await scrollElementIntoView(identifier: projectElemID, in: window, collectionView: cv)
            let collapsedListItems = totalItems(in: cv)

            var dataWall: [Double] = [], uiWall: [Double] = [], totalWall: [Double] = []
            var dataCPU: [Double] = [], uiCPU: [Double] = [], totalCPU: [Double] = []
            var runLoopHits = 0

            for rep in 0 ..< (cfg.uiStatusWarmups + cfg.uiStatusReps) {
                let phase = rep % 3
                let status: Companion.Status = (phase == 0) ? .needsYou : .idle
                let reason: Companion.NeedsYouReason? = (phase == 0) ? .approval : nil
                let unread = (phase == 1)
                let expectedValue = (phase == 0) ? "Collapsed, Needs you" : (phase == 1) ? "Collapsed, Unread" : "Collapsed, \(dataset.toggleProjectExpectedRowCount)"

                let t0 = ContinuousClock.now
                let cpu0 = sidebarCurrentMainThreadCPUMs()
                let applied = await cCol.deliverStatus(session: dataset.toggleSessionID, status: status, reason: reason, unread: unread)
                let flush = try flushHostedUI(window: window) {
                    guard let el = findAccessibilityElementInVisibleCells(withIdentifier: projectElemID, in: cv) else { return false }
                    return el.accessibilityValue == expectedValue
                }
                let tEnd = ContinuousClock.now
                let cpuEnd = sidebarCurrentMainThreadCPUMs()

                if rep >= cfg.uiStatusWarmups {
                    let dw = sidebarDurationMs(applied.instant - t0)
                    let tw = sidebarDurationMs(tEnd - t0)
                    let uw = max(0, sidebarDurationMs(tEnd - applied.instant))
                    let tc = max(0, cpuEnd - cpu0)
                    let dc = max(0, applied.mainThreadCPUMs - cpu0)
                    let uc = max(0, tc - dc)
                    dataWall.append(dw); uiWall.append(uw); totalWall.append(tw)
                    dataCPU.append(dc); uiCPU.append(uc); totalCPU.append(tc)
                    if flush.usedRunLoop { runLoopHits += 1 }
                }
            }
            _ = hostCol
            print("\(tag) hosted_status_collapsed_data_wall: \(SidebarSampleStats(dataWall).formatted) | cpu: \(SidebarSampleStats(dataCPU).formatted)")
            print("\(tag) hosted_status_collapsed_ui_wall: \(SidebarSampleStats(uiWall).formatted) | cpu: \(SidebarSampleStats(uiCPU).formatted) runLoop=\(runLoopHits)/\(cfg.uiStatusReps) listItems=\(collapsedListItems)")
            print("\(tag) hosted_status_collapsed_total_wall: \(SidebarSampleStats(totalWall).formatted) | cpu: \(SidebarSampleStats(totalCPU).formatted)")
        }

        // 4. Hosted SwiftUI status/unread change — EXPANDED projects, plus hosted Search & clear.
        do {
            let cExp = try SidebarBenchmarkConnection(overview: overview)
            let (hExp, hostExp, _, _, cleanExp) = try await makeBenchmarkHosts(
                dataset: dataset,
                connection: cExp,
                presetOpenState: presetOpenMap(for: dataset, expanded: true)
            )
            defer { cleanExp() }
            let (window, teardown) = try mountSessionsWindow(hosts: hExp)
            defer { teardown() }

            _ = try flushHostedUI(window: window) {
                guard let cv = findCollectionView(in: window), totalItems(in: cv) > 0, !cv.visibleCells.isEmpty else { return false }
                return true
            }
            try await Task.sleep(for: .milliseconds(80))
            window.layoutIfNeeded()
            CATransaction.flush()

            let cv = try #require(findCollectionView(in: window))
            let rowElemID = "sessions.session.\(hostExp.computer.id).\(dataset.toggleSessionID)"
            _ = try await scrollElementIntoView(identifier: rowElemID, in: window, collectionView: cv)
            let expandedListItems = totalItems(in: cv)

            var dataWall: [Double] = [], uiWall: [Double] = [], totalWall: [Double] = []
            var dataCPU: [Double] = [], uiCPU: [Double] = [], totalCPU: [Double] = []
            var runLoopHits = 0

            for rep in 0 ..< (cfg.uiStatusWarmups + cfg.uiStatusReps) {
                let phase = rep % 3
                let status: Companion.Status = (phase == 0) ? .needsYou : .idle
                let reason: Companion.NeedsYouReason? = (phase == 0) ? .approval : nil
                let unread = (phase == 1)
                let expectedStatusWord = (phase == 0) ? "Approval needed" : (phase == 1) ? "Unread" : "Idle"

                let t0 = ContinuousClock.now
                let cpu0 = sidebarCurrentMainThreadCPUMs()
                let applied = await cExp.deliverStatus(session: dataset.toggleSessionID, status: status, reason: reason, unread: unread)
                let flush = try flushHostedUI(window: window) {
                    guard let el = findAccessibilityElementInVisibleCells(withIdentifier: rowElemID, in: cv) else { return false }
                    return (el.accessibilityLabel ?? "").contains(expectedStatusWord)
                }
                let tEnd = ContinuousClock.now
                let cpuEnd = sidebarCurrentMainThreadCPUMs()

                if rep >= cfg.uiStatusWarmups {
                    let dw = sidebarDurationMs(applied.instant - t0)
                    let tw = sidebarDurationMs(tEnd - t0)
                    let uw = max(0, sidebarDurationMs(tEnd - applied.instant))
                    let tc = max(0, cpuEnd - cpu0)
                    let dc = max(0, applied.mainThreadCPUMs - cpu0)
                    let uc = max(0, tc - dc)
                    dataWall.append(dw); uiWall.append(uw); totalWall.append(tw)
                    dataCPU.append(dc); uiCPU.append(uc); totalCPU.append(tc)
                    if flush.usedRunLoop { runLoopHits += 1 }
                }
            }
            print("\(tag) hosted_status_expanded_data_wall: \(SidebarSampleStats(dataWall).formatted) | cpu: \(SidebarSampleStats(dataCPU).formatted)")
            print("\(tag) hosted_status_expanded_ui_wall: \(SidebarSampleStats(uiWall).formatted) | cpu: \(SidebarSampleStats(uiCPU).formatted) runLoop=\(runLoopHits)/\(cfg.uiStatusReps) listItems=\(expandedListItems)")
            print("\(tag) hosted_status_expanded_total_wall: \(SidebarSampleStats(totalWall).formatted) | cpu: \(SidebarSampleStats(totalCPU).formatted)")

            // 4b. Hosted Search (narrow, broad, clear) from the same mounted SessionsView.
            let searchButton = try #require(findAccessibilityElement(withIdentifier: "sessions.searchButton", in: window), "Search button not found")
            let activated = searchButton.accessibilityActivate()
            try #require(activated, "Failed to activate sessions.searchButton")
            _ = try flushHostedUI(window: window) {
                findTextField(in: window) != nil
            }
            let searchField = try #require(findTextField(in: window))
            let expectedNarrowItems = 1 + narrowRows.count + narrowProjects.count
            let expectedBroadItems = 1 + broadRows.count + broadProjects.count
            let expectedEmptySearchItems = 1

            func setSearchText(_ text: String) {
                searchField.text = text
                searchField.sendActions(for: .editingChanged)
                NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: searchField)
            }

            // Ensure clean empty search start.
            setSearchText("")
            _ = try flushHostedUI(window: window) {
                guard let searchCV = findCollectionView(in: window) else { return false }
                return totalItems(in: searchCV) == expectedEmptySearchItems
            }

            var narrowWall: [Double] = [], narrowCPU: [Double] = []
            var broadWall: [Double] = [], broadCPU: [Double] = []
            var clearWall: [Double] = [], clearCPU: [Double] = []

            for rep in 0 ..< (cfg.uiSearchWarmups + cfg.uiSearchReps) {
                let tN0 = ContinuousClock.now
                let cN0 = sidebarCurrentMainThreadCPUMs()
                setSearchText(dataset.narrowSearchQuery)
                _ = try flushHostedUI(window: window) {
                    guard let searchCV = findCollectionView(in: window) else { return false }
                    return totalItems(in: searchCV) == expectedNarrowItems
                }
                let dtN = sidebarDurationMs(ContinuousClock.now - tN0)
                let dcN = max(0, sidebarCurrentMainThreadCPUMs() - cN0)

                let tB0 = ContinuousClock.now
                let cB0 = sidebarCurrentMainThreadCPUMs()
                setSearchText(dataset.broadSearchQuery)
                _ = try flushHostedUI(window: window) {
                    guard let searchCV = findCollectionView(in: window) else { return false }
                    return totalItems(in: searchCV) == expectedBroadItems
                }
                let dtB = sidebarDurationMs(ContinuousClock.now - tB0)
                let dcB = max(0, sidebarCurrentMainThreadCPUMs() - cB0)

                let tC0 = ContinuousClock.now
                let cC0 = sidebarCurrentMainThreadCPUMs()
                setSearchText("")
                _ = try flushHostedUI(window: window) {
                    guard let searchCV = findCollectionView(in: window) else { return false }
                    return totalItems(in: searchCV) == expectedEmptySearchItems
                }
                let dtC = sidebarDurationMs(ContinuousClock.now - tC0)
                let dcC = max(0, sidebarCurrentMainThreadCPUMs() - cC0)

                if rep >= cfg.uiSearchWarmups {
                    narrowWall.append(dtN); narrowCPU.append(dcN)
                    broadWall.append(dtB); broadCPU.append(dcB)
                    clearWall.append(dtC); clearCPU.append(dcC)
                }
            }
            print("\(tag) hosted_search_narrow_wall: \(SidebarSampleStats(narrowWall).formatted) | cpu: \(SidebarSampleStats(narrowCPU).formatted) listItems=\(expectedNarrowItems)")
            print("\(tag) hosted_search_broad_wall: \(SidebarSampleStats(broadWall).formatted) | cpu: \(SidebarSampleStats(broadCPU).formatted) listItems=\(expectedBroadItems)")
            print("\(tag) hosted_search_clear_wall: \(SidebarSampleStats(clearWall).formatted) | cpu: \(SidebarSampleStats(clearCPU).formatted) listItems=\(expectedEmptySearchItems)")
        }
    }
}

// MARK: - Candidate correctness tests

@Suite(.serialized)
@MainActor
struct SidebarProjectionBenchmarkTests {
    private let mac = MockData.mac

    @Test func singlePassProjectionDataWorkload() async throws {
        let env = ProcessInfo.processInfo.environment
        let full = env["SIDEBAR_PROFILE"] == "1"
        let specs: [SidebarWorkloadSpec]
        if !full {
            specs = [.small]
        } else if let raw = env["SIDEBAR_PROFILE_SIZES"], !raw.isEmpty {
            let resolved = raw.split(separator: ",").compactMap { SidebarWorkloadSpec.named(String($0)) }
            specs = resolved.isEmpty ? [.small, .medium, .large] : resolved
        } else {
            specs = [.small, .medium, .large]
        }
        let warmups = full ? 3 : 1
        let reps = full ? 15 : 2

        print("=== SIDEBAR CANDIDATE PROJECTION DATA START ===")
        for spec in specs {
            let dataset = SyntheticSidebarBuilder.makeDataset(spec: spec)
            let conn = try SidebarBenchmarkConnection(overview: dataset.overview)
            let host = HostStore(
                computer: .init(id: mac.rawValue, name: "Mac", info: .init(), fingerprint: "mock", online: true),
                pairing: nil,
                connection: conn
            )
            host.start()
            defer { Task { await host.stop() } }
            for _ in 0..<200 where host.overview == nil || host.state != .connected {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(host.overview != nil && host.state == .connected)

            let allProjectIDs = Set(host.orderedProjects.map(\.id))
            let allRows = host.sidebarRows
            let tag = "[\(spec.name)]"

            func measure(_ label: String, work: () -> Int) {
                var wall: [Double] = [], cpu: [Double] = []
                var sink = 0
                for rep in 0 ..< (warmups + reps) {
                    let t0 = ContinuousClock.now
                    let c0 = sidebarCurrentMainThreadCPUMs()
                    let val = work()
                    let dt = sidebarDurationMs(ContinuousClock.now - t0)
                    let dc = max(0, sidebarCurrentMainThreadCPUMs() - c0)
                    sink &+= val
                    if rep >= warmups { wall.append(dt); cpu.append(dc) }
                }
                print("\(tag) \(label)_wall: \(SidebarSampleStats(wall).formatted) | cpu: \(SidebarSampleStats(cpu).formatted) sink=\(sink)")
            }

            measure("cand_projects_view_pass_collapsed") {
                let p = host.projectsSidebar
                var total = p.pinned.reduce(0) { $0 + $1.rows.count } + p.recentsRowCount
                for proj in p.projects {
                    total += p.summary(for: proj.id).count
                }
                return total
            }
            measure("cand_projects_view_pass_expanded") {
                let p = host.projectsSidebar
                var total = p.pinned.reduce(0) { $0 + $1.rows.count } + p.recentsRowCount
                for proj in p.projects {
                    total += p.summary(for: proj.id).count
                    if allProjectIDs.contains(proj.id) {
                        for item in p.items(for: proj.id) {
                            total += item.rows.count
                        }
                    }
                }
                return total
            }
            measure("cand_search_sidebar_narrow") {
                let r = host.searchSidebar(dataset.narrowSearchQuery)
                return r.rows.count + r.projects.count
            }
            measure("cand_search_sidebar_broad") {
                let r = host.searchSidebar(dataset.broadSearchQuery)
                return r.rows.count + r.projects.count
            }
            measure("cand_search_sidebar_clear") {
                let r = host.searchSidebar("")
                return r.rows.count + r.projects.count
            }
            let cachedProjection = host.projectsSidebar
            measure("cand_locations_via_projection_all_rows") {
                var c = 0
                for row in allRows {
                    c += cachedProjection.location(of: row, on: host).activeLine.isEmpty ? 1 : 2
                }
                return c
            }
        }
        print("=== SIDEBAR CANDIDATE PROJECTION DATA END ===")
    }
}

@Suite(.serialized)
@MainActor
struct SidebarProjectionParityTests {
    private let mac = MockData.mac

    private func started(
        _ overview: Companion.Overview,
        features: [String] = MockConnection.features
    ) async throws -> (host: HostStore, connection: MockConnection) {
        let connection = MockConnection(overview: overview, features: features)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        for _ in 0..<200 where host.overview == nil || (host.features.isEmpty && !features.isEmpty) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(host.overview != nil)
        return (host, connection)
    }

    private func assertRowEqual(_ lhs: SidebarRow, _ rhs: SidebarRow, context: String) {
        #expect(lhs.id == rhs.id, "\(context) id")
        #expect(lhs.destination == rhs.destination, "\(context) destination")
        #expect(lhs.node == rhs.node, "\(context) node")
        #expect(lhs.title == rhs.title, "\(context) title")
        #expect(lhs.project == rhs.project, "\(context) project")
        #expect(lhs.projectName == rhs.projectName, "\(context) projectName")
        #expect(lhs.kind == rhs.kind, "\(context) kind")
        #expect(lhs.runtime == rhs.runtime, "\(context) runtime")
        #expect(lhs.avatarSeed == rhs.avatarSeed, "\(context) avatarSeed")
        #expect(lhs.pinned == rhs.pinned, "\(context) pinned")
        #expect(lhs.stopped == rhs.stopped, "\(context) stopped")
        #expect(lhs.section == rhs.section, "\(context) section")
        #expect(lhs.active == rhs.active, "\(context) active")
        #expect(lhs.isSplit == rhs.isSplit, "\(context) isSplit")
        #expect(lhs.sessions == rhs.sessions, "\(context) sessions")
        #expect(lhs.cwd == rhs.cwd, "\(context) cwd")
        #expect(lhs.glyph == rhs.glyph, "\(context) glyph")
    }

    private func assertItemsEqual(_ lhs: [SidebarItem], _ rhs: [SidebarItem], context: String) {
        #expect(lhs.count == rhs.count, "\(context) count")
        for (idx, pair) in zip(lhs, rhs).enumerated() {
            assertRowEqual(pair.0.head, pair.1.head, context: "\(context)[\(idx)].head")
            #expect(pair.0.linked.count == pair.1.linked.count, "\(context)[\(idx)].linked.count")
            for (lIdx, lPair) in zip(pair.0.linked, pair.1.linked).enumerated() {
                assertRowEqual(lPair.0, lPair.1, context: "\(context)[\(idx)].linked[\(lIdx)]")
            }
            #expect(pair.0.linkedRollupGlyph == pair.1.linkedRollupGlyph, "\(context)[\(idx)].rollup")
        }
    }

    private func assertProjectsProjectionParity(_ host: HostStore, label: String) {
        let proj = host.projectsSidebar
        assertItemsEqual(proj.pinned, host.pinnedItems, context: "\(label).pinned")
        #expect(proj.projects == host.orderedProjects, "\(label).projects")
        let legacyRecents = host.unpinnedItems(nil)
        assertItemsEqual(proj.recents, legacyRecents, context: "\(label).recents")
        #expect(proj.recentsRowCount == legacyRecents.flatMap(\.rows).count, "\(label).recentsRowCount")
        #expect(proj.isEmpty == (host.pinnedItems.isEmpty && host.orderedProjects.isEmpty && legacyRecents.isEmpty), "\(label).isEmpty")

        for project in proj.projects {
            assertItemsEqual(proj.items(for: project.id), host.unpinnedItems(project.id), context: "\(label).items(\(project.id))")
            #expect(proj.summary(for: project.id) == host.projectSummary(project.id), "\(label).summary(\(project.id))")
            #expect(proj.startsOpen(project.id) == host.projectStartsOpen(project.id), "\(label).startsOpen(\(project.id))")
        }
        #expect(proj.items(for: "nonexistent-project").isEmpty)
        #expect(proj.summary(for: "nonexistent-project") == .init(count: 0, state: nil, glyph: nil))
        #expect(!proj.startsOpen("nonexistent-project"))

        for row in host.sidebarItems.flatMap(\.rows) {
            #expect(proj.location(of: row, on: host) == host.location(of: row), "\(label).location(\(row.id))")
        }
    }

    @Test func projectsSidebarMatchesLegacyAPIsAcrossMockLargeLegacyNilAndOrphanProjects() async throws {
        // 1. Nil overview (disconnected empty host)
        let nilHost = HostStore(
            computer: .init(id: mac.rawValue, name: "Mac", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: MockConnection(overview: MockData.empty, connects: false)
        )
        #expect(nilHost.projectsSidebar.isEmpty)
        #expect(nilHost.activeSidebar.isEmpty)
        #expect(nilHost.searchSidebar("anything").rows.isEmpty)
        #expect(nilHost.searchSidebar("anything").projects.isEmpty)

        // 2. Sample MockData overview
        let (mockHost, _) = try await started(MockData.overview(for: mac))
        defer { Task { await mockHost.stop() } }
        assertProjectsProjectionParity(mockHost, label: "mock")

        // 3. Synthetic large workspace (60 projects, 410 rows, pinned-only, empty, split tabs, linked groups, checkouts)
        let largeDataset = SyntheticSidebarBuilder.makeDataset(spec: .large)
        let (largeHost, _) = try await started(largeDataset.overview)
        defer { Task { await largeHost.stop() } }
        assertProjectsProjectionParity(largeHost, label: "large")

        // 4. Legacy overview with overview.sidebar == nil
        var legacyOverview = MockData.overview(for: mac)
        legacyOverview.sidebar = nil
        let (legacyHost, _) = try await started(legacyOverview)
        defer { Task { await legacyHost.stop() } }
        assertProjectsProjectionParity(legacyHost, label: "legacyNilSidebar")

        // 5. Orphan project ID (node.parent missing from overview.projects) preserves location projectName == nil vs row.projectName == "Recents".
        var orphanOverview = MockData.overview(for: mac)
        orphanOverview.sessions["orphan-chat"] = MockData.session("Orphan chat", cwd: "/Users/demo/repos/deleted")
        orphanOverview.tabs.append(MockData.tab("orphan-chat", project: "deleted-proj", name: ""))
        orphanOverview.sidebar?.append(.init(kind: WireValue(.tab), id: "orphan-chat", parent: "deleted-proj", position: 999, pinnedPosition: nil))
        let (orphanHost, _) = try await started(orphanOverview)
        defer { Task { await orphanHost.stop() } }
        assertProjectsProjectionParity(orphanHost, label: "orphan")
        let orphanRow = try #require(orphanHost.sidebarRows.first { $0.localID == "orphan-chat" })
        #expect(orphanRow.project == "deleted-proj" && orphanRow.projectName == "Recents")
        #expect(orphanHost.projectsSidebar.location(of: orphanRow, on: orphanHost) == orphanHost.location(of: orphanRow))
        #expect(orphanHost.projectsSidebar.location(of: orphanRow, on: orphanHost).activeLine == "~/repos/deleted")
    }

    @Test func activeAndSearchProjectionsMatchLegacyAPIsIncludingEmptyAndWhitespaceQueries() async throws {
        let largeDataset = SyntheticSidebarBuilder.makeDataset(spec: .large)
        let (host, _) = try await started(largeDataset.overview)
        defer { Task { await host.stop() } }

        // Active projection: zero duplication, locations match host.location(of:).
        let active = host.activeSidebar
        let pinnedIDs = Set(active.pinned.flatMap(\.rows).map(\.id))
        let agentIDs = Set(active.agents.flatMap(\.rows).map(\.id))
        let terminalIDs = Set(active.terminals.flatMap(\.rows).map(\.id))
        #expect(pinnedIDs.isDisjoint(with: agentIDs))
        #expect(pinnedIDs.isDisjoint(with: terminalIDs))
        #expect(agentIDs.isDisjoint(with: terminalIDs))
        for item in active.pinned + active.agents + active.terminals {
            for row in item.rows {
                #expect(active.location(of: row, on: host) == host.location(of: row))
            }
        }

        // Search projection parity across narrow, broad, case-insensitive, whitespace, no-match, and empty queries.
        for query in [largeDataset.narrowSearchQuery, largeDataset.broadSearchQuery, "ALPHA core", " ", "no-such-row-xyz", ""] {
            let result = host.searchSidebar(query)
            let legacyRows = host.searchRows(query)
            let legacyProjects = host.searchProjects(query)
            #expect(result.rows.count == legacyRows.count, "query='\(query)' rows count")
            for (lhs, rhs) in zip(result.rows, legacyRows) {
                assertRowEqual(lhs, rhs, context: "search('\(query)')")
                #expect(result.location(of: lhs, on: host) == host.location(of: lhs))
            }
            #expect(result.projects == legacyProjects, "query='\(query)' projects")
        }
        #expect(host.searchSidebar("").rows.isEmpty && host.searchSidebar("").projects.isEmpty)
        #expect(!host.searchSidebar(" ").rows.isEmpty)
    }

    @Test func statusUnreadPinLinkCollapseMovePreserveOrderStableIDsAndReflectImmediately() async throws {
        let suite = "SidebarProjectionTransitions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let conn = account.connection(mac)

        // Capture stable IDs before transitions.
        let initialSpecID = try #require(host.sidebarRows.first { $0.localID == "spec" }).id
        let initialQuillID = try #require(host.sidebarRows.first { $0.node.id == "quill-index" }).id
        let initial701ID = try #require(host.sidebarRows.first { $0.localID == "701" }).id

        // 1. Status & unread change immediately updates projectSummary, row glyph, searchSidebar and activeSidebar without changing IDs.
        await conn.status("draft-email", .needsYou, reason: .approval, unread: false)
        #expect(host.projectsSidebar.summary(for: "runner-web") == .init(count: 2, state: .needsYou(1), glyph: .approval))
        #expect(host.searchSidebar("Draft").rows.first?.glyph == .approval)

        await conn.status("draft-email", .idle, reason: nil, unread: true)
        #expect(host.projectsSidebar.summary(for: "runner-web") == .init(count: 2, state: .finished, glyph: .unread))
        host.markRead("draft-email")
        #expect(host.projectsSidebar.summary(for: "runner-web") == .init(count: 2, state: .idle, glyph: nil))

        // Split tab urgency shift keeps stable row ID.
        await conn.status("quill-notes", .idle, reason: nil, unread: false)
        let quillAfter = try #require(host.projectsSidebar.items(for: "quill").first { $0.head.node.id == "quill-index" }?.head)
        #expect(quillAfter.id == initialQuillID && quillAfter.localID == "quill-index")
        assertProjectsProjectionParity(host, label: "afterStatus")

        // 2. Linked group collapse state persists across Pinned/Projects/Active, while searchSidebar still finds collapsed linked mission.
        store.setLinkGroupOpen(false, tabID: "spec", on: mac)
        #expect(!store.isLinkGroupOpen("spec", on: mac))
        #expect(host.searchSidebar("Desktop").rows.map(\.localID) == ["701"])

        // 3. Pin linked group head -> moves out of project unpinnedItems into pinnedItems; unpin restores.
        #expect(await host.actOnMission(.pin, mission: "701"))
        #expect(host.projectsSidebar.pinned.contains { $0.head.id == initialSpecID && $0.linked.map(\.id) == [initial701ID] })
        #expect(!host.projectsSidebar.items(for: "runner").contains { $0.head.id == initialSpecID })
        #expect(!store.isLinkGroupOpen("spec", on: mac))
        assertProjectsProjectionParity(host, label: "afterPinGroup")

        // Unpin via tab action restores under runner.
        await host.actOnTab(.pin, tab: "spec")
        #expect(host.projectsSidebar.items(for: "runner").contains { $0.head.id == initialSpecID })
        assertProjectsProjectionParity(host, label: "afterUnpinGroup")

        // 4. Move between projects & Recents updates source and destination summaries immediately (empty project becomes non-empty and back).
        #expect(host.projectsSidebar.summary(for: "social") == .init(count: 0, state: nil, glyph: nil))
        #expect(!host.projectsSidebar.startsOpen("social"))
        let releaseNode = Companion.ActionTarget(kind: .tab, id: "release")
        await host.move(releaseNode, project: "social")
        #expect(host.projectsSidebar.items(for: "social").map(\.head.localID) == ["release"])
        #expect(host.projectsSidebar.summary(for: "social").count == 1)
        #expect(host.projectsSidebar.startsOpen("social"))
        #expect(!host.projectsSidebar.items(for: "runner").contains { $0.head.localID == "release" })
        assertProjectsProjectionParity(host, label: "afterMoveToSocial")

        await host.move(releaseNode, project: nil)
        #expect(host.projectsSidebar.items(for: "social").isEmpty)
        #expect(host.projectsSidebar.summary(for: "social") == .init(count: 0, state: nil, glyph: nil))
        #expect(host.projectsSidebar.recents.contains { $0.head.localID == "release" })
        #expect(host.projectsSidebar.recentsRowCount == host.unpinnedItems(nil).flatMap(\.rows).count)
        assertProjectsProjectionParity(host, label: "afterMoveToRecents")
    }

    @Test func rememberProjectsBatchesInitialExpansionAndPreservesExistingToggles() async throws {
        let suite = "SidebarRememberProjects.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let largeDataset = SyntheticSidebarBuilder.makeDataset(spec: .large)
        let account = try await MockAccount(
            [.init(id: mac, name: "Mac", overview: largeDataset.overview)],
            defaults: defaults
        ).start()
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))

        // Pre-set manual override on proj-000 (closed despite having running rows) and empty-00 (open despite being empty).
        store.toggleProject("proj-000", on: mac)
        #expect(!store.isProjectOpen("proj-000", on: mac))
        store.toggleProject("empty-00", on: mac)
        #expect(store.isProjectOpen("empty-00", on: mac))

        store.rememberProjects(on: mac)
        let persisted = try #require((defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]])?[mac.rawValue])
        #expect(persisted.count == largeDataset.spec.totalProjects)

        // Manual overrides preserved; all other projects match host.projectStartsOpen.
        #expect(persisted["project:proj-000"] == false)
        #expect(persisted["project:empty-00"] == true)
        for project in host.orderedProjects where project.id != "proj-000" && project.id != "empty-00" {
            #expect(persisted["project:\(project.id)"] == host.projectStartsOpen(project.id), "project \(project.id)")
        }
        // Empty and pinned-only projects default closed.
        #expect(persisted["project:empty-01"] == false)
        #expect(persisted["project:pinproj-00"] == false)

        // Calling rememberProjects again after all projects are stored is a no-op that preserves all entries.
        store.rememberProjects(on: mac)
        let persistedAfter = try #require((defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]])?[mac.rawValue])
        #expect(persistedAfter == persisted)
    }

    @Test func archivingAndStartingOverlayShortCircuitsStayExactAcrossTransitions() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["release"]?.status = WireValue(.starting)
        overview.sessions["562-coder"]?.status = WireValue(.starting)
        let (host, conn) = try await started(overview)
        defer { Task { await host.stop() } }

        let releaseRow = try #require(host.sidebarRows.first { $0.localID == "release" })
        #expect(!host.isArchiving(releaseRow))
        #expect(host.startingOverlay("release") == .chat)
        #expect(host.startingOverlay("562-coder") == .chat)

        // Hold archive request so archivingChats / archivingMissions stay non-empty while we verify suppression.
        await conn.hold("archive")
        let archiveChatTask = Task { _ = await host.actOnChat(.archive, session: "release") }
        for _ in 0..<100 where !host.archivingChats.contains("release") {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isArchiving(releaseRow))
        #expect(host.isArchivingSession("release"))
        #expect(host.startingOverlay("release") == nil)
        #expect(host.projectsSidebar.items(for: "runner").first { $0.head.localID == "release" }?.head.glyph == .working)

        await conn.release(failure: ServiceFailure(code: "failed", message: "Cancelled"))
        await archiveChatTask.value
        #expect(!host.isArchiving(releaseRow))
        #expect(host.startingOverlay("release") == .chat)

        // Now hold mission archive so archivingMissions becomes non-empty -> suppresses startingOverlay on mission member.
        await conn.hold("archive")
        let archiveMissionTask = Task { _ = await host.actOnMission(.archive, mission: "562") }
        for _ in 0..<100 where !host.archivingMissions.contains("562") {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isArchivingSession("562-coder"))
        #expect(host.startingOverlay("562-coder") == nil)
        #expect(!host.isArchivingSession("release"))
        #expect(host.startingOverlay("release") == .chat)

        await conn.release(failure: ServiceFailure(code: "failed", message: "Cancelled"))
        await archiveMissionTask.value
        #expect(!host.isArchivingSession("562-coder"))
        #expect(host.startingOverlay("562-coder") == .chat)
    }

    @Test func swipeActionsAndDragTargetsWorkAcrossValidAndInvalidTargetsOnLargeWorkspace() async throws {
        let largeDataset = SyntheticSidebarBuilder.makeDataset(spec: .large)
        let (host, conn) = try await started(largeDataset.overview)
        defer { Task { await host.stop() } }

        let proj = host.projectsSidebar
        let p0Items = proj.items(for: "proj-000")
        let p1Items = proj.items(for: "proj-001")

        let chatRow = try #require(p0Items.first { $0.head.localID == "chat-p000-0" }?.head)
        let splitRow = try #require(p0Items.first { $0.head.node.id == "split-p000" }?.head)
        let shellRow = try #require(p0Items.first { $0.head.localID == "shell-p000" }?.head)
        let headRow = try #require(p0Items.first { $0.head.localID == "head-p000" }?.head)
        let linkedMissionRow = try #require(p0Items.first { $0.head.localID == "head-p000" }?.linked.first)
        let unlinkedMissionRow = try #require(p0Items.first { $0.head.localID == "um-p000" }?.head)
        let otherProjectChatRow = try #require(p1Items.first { $0.head.localID == "chat-p001-0" }?.head)

        // Swipe actions preserve leading/trailing split and stopped/running actions.
        #expect(host.swipeActions(for: chatRow, leading: true) == [.pin])
        #expect(host.swipeActions(for: chatRow, leading: false) == [.stop, .archive])
        #expect(host.swipeActions(for: splitRow, leading: true) == [.pin])
        #expect(host.swipeActions(for: splitRow, leading: false).isEmpty)
        #expect(host.swipeActions(for: shellRow, leading: false) == [.close])
        #expect(host.swipeActions(for: unlinkedMissionRow, leading: false) == [.resume, .archive])
        #expect(host.swipeActions(for: linkedMissionRow, leading: false) == [.stopAll, .archive])

        // Valid and invalid drag targets on the large workspace.
        #expect(host.canDragMission(unlinkedMissionRow.localID))
        #expect(host.canDragMission(linkedMissionRow.localID))
        #expect(!host.canDropOnUnlinkBanner(mission: unlinkedMissionRow.localID))
        #expect(host.canDropOnUnlinkBanner(mission: linkedMissionRow.localID))

        #expect(host.acceptsMissionDrop(ontoRow: chatRow))
        #expect(host.acceptsMissionDrop(ontoRow: splitRow))
        #expect(!host.acceptsMissionDrop(ontoRow: shellRow))
        #expect(!host.acceptsMissionDrop(ontoRow: unlinkedMissionRow))

        let listFrame = CGRect(x: 0, y: 120, width: 402, height: 680)
        let unlinkFrame = CGRect(x: 16, y: 80, width: 370, height: 46)
        let rowFrames: [String: CGRect] = [
            chatRow.id: CGRect(x: 16, y: 140, width: 370, height: 52),
            splitRow.id: CGRect(x: 16, y: 200, width: 370, height: 52),
            shellRow.id: CGRect(x: 16, y: 260, width: 370, height: 52),
            headRow.id: CGRect(x: 16, y: 320, width: 370, height: 52),
            unlinkedMissionRow.id: CGRect(x: 16, y: 380, width: 370, height: 52),
            otherProjectChatRow.id: CGRect(x: 16, y: 440, width: 370, height: 52)
        ]

        // Touched mission resolves only on mission rows.
        #expect(host.resolveTouchedMission(at: CGPoint(x: 200, y: 406), listFrame: listFrame, rowFrames: rowFrames)?.missionID == unlinkedMissionRow.localID)
        #expect(host.resolveTouchedMission(at: CGPoint(x: 200, y: 166), listFrame: listFrame, rowFrames: rowFrames) == nil)

        // Valid single-chat drop, valid split-tab chooser drop, and unlink banner drop.
        #expect(
            host.resolveMissionDragTarget(mission: unlinkedMissionRow.localID, at: CGPoint(x: 200, y: 166), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames)
            == .row(id: chatRow.id, result: .link(session: "chat-p000-0"))
        )
        #expect(
            host.resolveMissionDragTarget(mission: unlinkedMissionRow.localID, at: CGPoint(x: 200, y: 226), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames)
            == .row(id: splitRow.id, result: .choose(tab: "split-p000", sessions: ["split-p000-a", "split-p000-b"]))
        )
        #expect(
            host.resolveMissionDragTarget(mission: linkedMissionRow.localID, at: CGPoint(x: 200, y: 100), unlinkFrame: unlinkFrame, listFrame: listFrame, rowFrames: rowFrames)
            == .unlinkBanner
        )

        // Invalid targets: shell, already-linked chat, other mission, different project, empty space, and disconnected host.
        #expect(host.resolveMissionDragTarget(mission: unlinkedMissionRow.localID, at: CGPoint(x: 200, y: 286), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: linkedMissionRow.localID, at: CGPoint(x: 200, y: 346), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: linkedMissionRow.localID, at: CGPoint(x: 200, y: 406), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: unlinkedMissionRow.localID, at: CGPoint(x: 200, y: 466), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: unlinkedMissionRow.localID, at: CGPoint(x: 200, y: 600), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)

        await conn.state(.reconnecting)
        #expect(host.resolveMissionDragTarget(mission: unlinkedMissionRow.localID, at: CGPoint(x: 200, y: 166), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
    }
}
