import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct SessionScopeTests {
    private let mac = MockData.mac, pc = MockData.pc, mini = MockData.mini
    private func seeded(_ change: (inout Companion.Overview) -> Void = { _ in }) -> HostStore {
        var overview = MockData.overview(for: mac)
        change(&overview)
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: MockConnection(overview: overview))
        host.applyOverview(overview)
        return host
    }
    private func link(_ overview: inout Companion.Overview, _ mission: String, to session: String, archived: Bool = false) {
        let index = overview.missions.firstIndex { $0.id == mission }!
        overview.missions[index].linkedChat = .init(sessionId: session, title: "Chat", archived: archived, reports: true)
    }

    @Test func activeSidebarSeparatesPinnedWithoutDuplicationAndSearchCoversWholeHost() {
        let host = seeded()
        #expect(host.pinnedItems.map(\.head.localID) == ["562", "shortcuts"])
        #expect(host.unpinnedItems("quill").map(\.head.localID) == ["quill-notes"])
        #expect(host.unpinnedItems(nil).map(\.head.localID) == ["launchd", "home-shell", "retry"])

        #expect(host.activeItems.map(\.head.localID) == ["562", "shortcuts", "release", "spec", "shell", "launchd", "home-shell", "draft-email", "web-preview", "quill-notes"])
        let active = host.activeSidebar
        #expect(active.pinned.map(\.head.localID) == ["562", "shortcuts"])
        #expect(active.agents.map(\.head.localID) == ["release", "spec", "launchd", "draft-email", "web-preview", "quill-notes"])
        #expect(active.agents.first { $0.head.localID == "spec" }?.linked.map(\.localID) == ["701"])
        #expect(active.terminals.map(\.head.localID) == ["shell", "home-shell"])
        #expect(!active.isEmpty)

        #expect(host.searchRows("release").map(\.localID) == ["release", "draft-email"])
        #expect(host.searchRows("launchd").map(\.localID) == ["launchd"])
        #expect(host.searchRows("desktop").map(\.localID) == ["701"], "a linked mission is found in whole-host search")
        #expect(host.searchProjects("quill").map(\.id) == ["quill"])
    }
    @Test func summaryNamesTheMostUrgentStateWithPluralsAndEmptyAndStoppedCases() {
        #expect(ScopeSummary(count: 0, state: nil).text == "No sessions")
        #expect(ScopeSummary(count: 1, state: .needsYou(1)).text == "1 session · 1 needs you")
        #expect(ScopeSummary(count: 3, state: .needsYou(2)).text == "3 sessions · 2 need you")
        #expect(ScopeSummary(count: 2, state: .stopped).text == "2 sessions · stopped")

        var host = seeded { $0.projects.append(.init(id: "empty", name: "empty")); $0.sidebar?.append(.init(kind: WireValue(.project), id: "empty", parent: nil, position: 3, pinnedPosition: nil)) }
        #expect(host.projectSummary("runner") == .init(count: 6, state: .working, glyph: .working))
        #expect(host.projectSummary("quill").text == "1 session · 1 needs you")
        #expect(host.projectSummary("runner-web").text == "2 sessions · idle")
        #expect(host.projectSummary("empty").text == "No sessions")
        #expect(host.orderedProjects.map(\.id) == ["runner", "runner-web", "quill", "social", "empty"])

        host = seeded { overview in
            overview.sessions["draft-email"]?.unread = true
            overview.sessions["home-shell"]?.status = WireValue(.idle)
            for id in ["quill-index", "quill-notes"] { overview.sessions[id]?.status = WireValue(.stopped) }
        }
        #expect(host.projectSummary("runner-web").text == "2 sessions · finished")
        #expect(host.projectSummary("quill").text == "1 session · stopped")
        host = seeded { overview in
            overview.sessions["quill-notes"]?.status = WireValue(.idle)
            overview.sessions["quill-notes"]?.reason = nil
            overview.sessions["draft-email"]?.unread = true
            overview.tabs[overview.tabs.firstIndex { $0.id == "draft-email" }!].project = "quill"
            let node = overview.sidebar!.firstIndex { $0.id == "draft-email" }!
            overview.sidebar?[node].parent = "quill"
        }
        #expect(host.projectSummary("quill").text == "2 sessions · working", "working outranks finished")
    }
    @Test func summarySaysWorkingWhenOneRowIsBothWorkingAndUnread() {
        var host = seeded { $0.sessions["draft-email"]?.status = WireValue(.working); $0.sessions["draft-email"]?.unread = true }
        #expect(host.sidebarRows.first { $0.localID == "draft-email" }?.section == .finished, "the row's own glyph keeps unread first")
        #expect(host.projectSummary("runner-web").text == "2 sessions · working")
        host = seeded { overview in
            overview.sessions["quill-notes"]?.status = WireValue(.idle)
            overview.sessions["quill-notes"]?.reason = nil
            overview.sessions["quill-notes"]?.unread = true
        }
        #expect(host.sidebarRows.first { $0.node.id == "quill-index" }?.section == .finished)
        #expect(host.projectSummary("quill").text == "1 session · working", "a split with a working pane and an unread one")
        host = seeded { overview in
            let index = overview.missions.firstIndex { $0.id == "701" }!
            overview.missions[index].project = "runner-web"
            overview.missions[index].linkedChat = nil
            let node = overview.sidebar!.firstIndex { $0.id == "701" }!
            overview.sidebar?[node].parent = "runner-web"
            overview.sessions["701-reviewer"]?.unread = true
        }
        #expect(host.sidebarRows.first { $0.localID == "701" }?.section == .finished)
        #expect(host.projectSummary("runner-web").text == "3 sessions · working", "a mission with a working agent and an unread one")
        host = seeded { overview in
            for id in ["quill-index", "quill-notes"] { overview.sessions[id]?.status = WireValue(.stopped) }
            overview.sessions["quill-notes"]?.unread = true
        }
        #expect(host.projectSummary("quill").text == "1 session · finished", "unread output outranks stopped")
    }
    @Test func pinningALinkedMissionPinsAndUnpinsItsWholeGroup() async throws {
        let overview = MockData.overview(for: mac)
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: MockConnection(overview: overview))
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        func linked() -> SidebarRow? { host.sidebarItems.flatMap(\.linked).first { $0.localID == "701" } }
        func spec() -> SidebarItem? { host.sidebarItems.first { $0.head.node.id == "spec" } }
        #expect(linked()?.pinned == false && !host.missionPinned("701"))
        #expect(try host.actions(for: #require(linked())).contains(.pin))
        #expect(await host.actOnMission(.pin, mission: "701"))
        #expect(host.overview?.tabs.first { $0.id == "spec" }?.pinned == true)
        #expect(host.overview?.missions.first { $0.id == "701" }?.pinned == false, "the request pins the group's tab, not the mission")
        #expect(host.pinnedItems.map(\.head.localID) == ["562", "shortcuts", "spec"])
        #expect(spec()?.linked.map(\.localID) == ["701"] && linked()?.pinned == true && host.missionPinned("701"))
        #expect(!host.unpinnedItems("runner").flatMap(\.rows).contains { $0.localID == "701" })
        #expect(await host.actOnMission(.pin, mission: "701"))
        #expect(host.overview?.tabs.first { $0.id == "spec" }?.pinned == false)
        #expect(!host.pinnedItems.contains { $0.head.node.id == "spec" })
        #expect(host.unpinnedItems("runner").contains { $0.head.node.id == "spec" && $0.linked.map(\.localID) == ["701"] })
        #expect(linked()?.pinned == false && !host.missionPinned("701"))
        #expect(await host.actOnMission(.pin, mission: "562"))
        #expect(host.overview?.missions.first { $0.id == "562" }?.pinned == false, "an unlinked mission still pins itself")
    }
    @Test func aProjectRowSpeaksForTheRowsItExpandsTo() {
        var host = seeded()
        #expect(host.projectSummary("runner").count == 6 && host.projectSummary("runner").state == .working, "its pinned rows, which need you, are in Pinned")
        #expect(host.projectSummary("quill").count == 1 && host.projectSummary("quill").state == .needsYou(1))
        #expect(host.projectSummary("runner-web").count == 2 && host.projectSummary("runner-web").state == .idle)
        #expect(host.projectSummary("social").count == 0 && host.projectSummary("social").state == nil)
        #expect(host.unpinnedItems(nil).flatMap(\.rows).map(\.localID) == ["launchd", "home-shell", "retry"], "Recents holds what's outside any project")

        #expect(host.projectStartsOpen("runner") && host.projectStartsOpen("quill"))
        #expect(host.projectStartsOpen("runner-web"), "an idle live session counts as running")
        #expect(!host.projectStartsOpen("social"), "an empty project stays closed")
        host = seeded { overview in
            for id in overview.sessions.keys { overview.sessions[id]?.status = WireValue(.stopped) }
            overview.sessions["shortcuts"]?.status = WireValue(.working)
            overview.sessions["web-preview"]?.status = WireValue(.idle)
        }
        #expect(!host.projectStartsOpen("runner"), "only a pinned row runs, so expanding it would show nothing running")
        #expect(host.projectStartsOpen("runner-web"))
        #expect(!host.projectStartsOpen("quill"), "every row it holds is stopped")
    }
    @Test func openStateIsRememberedPerComputerAndPerSection() async throws {
        let suite = "SessionScopeTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(SessionsSection.allCases.allSatisfy { store.isOpen($0, on: mac) })
        #expect(store.isProjectOpen("runner", on: mac) && store.isProjectOpen("runner-web", on: mac) && !store.isProjectOpen("social", on: mac))

        var overview = try #require(store.computer(mac)?.overview)
        for id in ["draft-email", "web-preview"] { overview.sessions[id]?.status = WireValue(.stopped) }
        store.computer(mac)?.applyOverview(overview)
        #expect(!store.isProjectOpen("runner-web", on: mac))
        store.rememberProjects(on: mac)
        for id in overview.sessions.keys { overview.sessions[id]?.status = WireValue(.stopped) }
        overview.sessions["web-preview"]?.status = WireValue(.working)
        store.computer(mac)?.applyOverview(overview)
        #expect(store.isProjectOpen("runner", on: mac) && !store.isProjectOpen("runner-web", on: mac), "first-time state doesn't follow later activity")

        store.toggle(.recents, on: mac); store.toggleProject("runner", on: mac); store.toggleProject("runner-web", on: mac)
        #expect(!store.isOpen(.recents, on: mac) && store.isOpen(.projects, on: mac), "per section")
        #expect(store.isOpen(.recents, on: pc), "per computer")
        #expect(!store.isProjectOpen("runner", on: mac) && store.isProjectOpen("runner-web", on: mac))

        let restoredAccount = try await MockAccount.sample(defaults: defaults), restored = restoredAccount.hosts
        defer { restoredAccount.finish() }
        #expect(!restored.isOpen(.recents, on: mac) && restored.isOpen(.projects, on: mac))
        #expect(!restored.isProjectOpen("runner", on: mac) && restored.isProjectOpen("runner-web", on: mac))
        #expect(restored.isProjectOpen("quill", on: mac), "remembered when first shown")
    }
    @Test func compactPathsAbbreviateHomeAndNormalizeCheckoutKeys() {
        #expect(SessionPlace.compact("/Users/j") == "~" && SessionPlace.compact("/Users/j/") == "~" && SessionPlace.compact("/home/j/repos/runner") == "~/repos/runner")
        #expect(SessionPlace.compact("C:\\Users\\j\\work") == "~\\work")
        #expect(SessionPlace.compact("/tmp/x") == "/tmp/x" && SessionPlace.compact("/tmp/x/") == "/tmp/x" && SessionPlace.compact("/Users") == "/Users" && SessionPlace.compact("") == "")
        #expect(SessionPlace.compact("/") == "/" && SessionPlace.compact("C:\\") == "C:\\", "a root keeps its separator")
        #expect(SessionPlace.hostPathLeaf("/Users/j/repos/runner/.worktrees/feat-gone/") == "feat-gone")
        #expect(SessionPlace.hostPathLeaf(#"C:\Users\dev\repo\.worktrees\feat-win\"#) == "feat-win")
        #expect(SessionPlace.hostPathLeaf("/") == nil && SessionPlace.hostPathLeaf("") == nil)
        #expect(SessionPlace.normalizeCheckoutPath("/Users/j/repos/a/../runner/") == "/Users/j/repos/runner")
        #expect(SessionPlace.normalizeCheckoutPath("/Users/Dev/Repo") == "/Users/Dev/Repo")
        #expect(SessionPlace.normalizeCheckoutPath("/Users/dev/repo") == "/Users/dev/repo")
        #expect(SessionPlace.normalizeCheckoutPath(#"\\?\C:\Users\Dev\Repo\"#) == "c:/users/dev/repo")
        #expect(SessionPlace.normalizeCheckoutPath("c:/users/dev/repo") == "c:/users/dev/repo")
        #expect(SessionPlace.normalizeCheckoutPath(#"\\Server\Share\Repo\"#) == "//server/share/repo")
        #expect(SessionPlace.normalizeCheckoutPath("//Server/Share/Repo") == "//server/share/repo")
        #expect(SessionPlace.normalizeCheckoutPath(#"\\?\UNC\Server\Share\Repo\"#) == "//server/share/repo")
        #expect(SessionPlace.normalizeCheckoutPath("///Users/Dev/Repo") == "/Users/Dev/Repo")
    }
    @Test func rowsDropSubfoldersWithoutCheckoutAndCatalogStillFetchesOncePerConnection() async throws {
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview)
        func catalogRequests() async -> Int { await connection.messages.filter { $0.requestName == "catalog" }.count }
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.applyOverview(overview)
        func location(_ id: String) -> RowLocation? { host.sidebarRows.first { $0.localID == id }.map { host.location(of: $0) } }
        #expect(location("562")?.activeLine == "runner" && location("spec")?.activeLine == "runner")
        #expect(location("562")?.projectsLine == nil && location("spec")?.projectsLine == nil)
        #expect(location("retry")?.activeLine == "~/notes")
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.projectPaths.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(location("562")?.activeLine == "runner" && location("701")?.activeLine == "runner")
        #expect(location("shortcuts")?.activeLine == "runner")
        #expect(location("spec")?.activeLine == "runner", "subfolders are never exposed in Sessions rows")
        #expect(location("draft-email")?.activeLine == "runner-web")
        #expect(location("launchd")?.activeLine == "~" && location("retry")?.activeLine == "~/notes")
        #expect(await catalogRequests() == 1)
        await host.refreshOverview()
        #expect(await catalogRequests() == 1, "an overview refresh doesn't fetch it again")
        await host.stop()
        host.start()
        for _ in 0..<200 where await catalogRequests() < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await catalogRequests() == 2, "a new connection does")
    }
    @Test func aComputerWithoutTheCatalogKeepsProjectNames() async throws {
        let overview = MockData.overview(for: mac)
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: MockConnection(overview: overview, features: []))
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.state != .connected || host.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(host.projectPaths.isEmpty)
        let loc = try #require(host.sidebarRows.first { $0.localID == "562" }.map { host.location(of: $0) })
        #expect(loc.activeLine == "runner" && loc.projectsLine == nil && loc.kind == .folder)
    }
    @Test func linkedGroupsTakeTheTabsPlaceAndOtherwiseStayFlat() {
        func rows(_ host: HostStore) -> [String] { host.sidebarItems.flatMap(\.rows).map(\.localID) }
        var host = seeded()
        #expect(host.sidebarItems.first { $0.head.localID == "spec" }?.linked.map(\.localID) == ["701"])
        #expect(host.sidebarItems.contains { $0.head.localID == "697" && $0.linked.isEmpty }, "a mission linked to an archived chat is a flat row")
        #expect(rows(host).filter { $0 == "701" }.count == 1)

        host = seeded { overview in
            overview.tabs[overview.tabs.firstIndex { $0.id == "spec" }!].pinned = true
            let spec = overview.sidebar!.firstIndex { $0.id == "spec" }!, mission = overview.sidebar!.firstIndex { $0.id == "701" }!
            overview.sidebar?[spec].pinnedPosition = 5
            overview.missions[overview.missions.firstIndex { $0.id == "701" }!].pinned = true
            overview.sidebar?[mission].pinnedPosition = 6
        }
        #expect(host.pinnedItems.map(\.head.localID) == ["562", "shortcuts", "spec"], "a group's pin is its tab's")
        #expect(host.pinnedItems.last?.linked.map(\.localID) == ["701"])
        #expect(!host.unpinnedItems("runner").flatMap(\.rows).contains { $0.localID == "701" || $0.localID == "spec" })

        host = seeded { overview in
            overview.tabs[overview.tabs.firstIndex { $0.id == "spec" }!].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("spec"), .leaf("spec-2"))
            overview.sessions["spec-2"] = overview.sessions["spec"]
            link(&overview, "697", to: "spec-2")
            let a = overview.sidebar!.firstIndex { $0.id == "701" }!, b = overview.sidebar!.firstIndex { $0.id == "697" }!
            (overview.sidebar![a].position, overview.sidebar![b].position) = (overview.sidebar![b].position, overview.sidebar![a].position)
        }
        #expect(host.sidebarItems.first { $0.head.node.id == "spec" }?.linked.map(\.localID) == ["697", "701"], "one group for a tab's chats, in the missions' own order")
        #expect(rows(host).filter { ["697", "701"].contains($0) }.count == 2)

        for change in [{ (o: inout Companion.Overview) in link(&o, "701", to: "spec", archived: true) },
                       { (o: inout Companion.Overview) in link(&o, "701", to: "missing-chat") },
                       { (o: inout Companion.Overview) in link(&o, "701", to: "shell") }] {
            host = seeded(change)
            #expect(host.sidebarItems.contains { $0.head.localID == "701" && $0.linked.isEmpty })
            #expect(host.sidebarItems.allSatisfy { $0.linked.isEmpty })
        }
        host = seeded { overview in for index in overview.missions.indices { overview.missions[index].linkedChat = nil } }
        #expect(host.sidebarItems.allSatisfy { $0.linked.isEmpty } && host.sidebarItems.count == host.sidebarRows.count, "a pre-0.19 host has no links")
    }
    @Test func marksTakeTheirTintOnlyWhileLive() {
        let host = seeded { overview in
            overview.sessions["launchd"]?.runtime = "gemini"
            for member in overview.missions.first(where: { $0.id == "701" })!.members { overview.sessions[member.session]?.status = WireValue(.idle) }
        }
        func tint(_ id: String) -> MarkTint? { host.sidebarRows.first { $0.localID == id }?.markTint }
        #expect(tint("562") == .accent && tint("701") == .accent, "a mission with an idle session is live")
        #expect(tint("697") == .off)
        #expect(tint("shortcuts") == .claude && tint("release") == .text && tint("launchd") == .secondary)
        #expect(tint("shell") == .accent && tint("old-shell") == .off && tint("retry") == .off)
        #expect(tint("quill-notes") == .text, "a split tab keeps the mark of the pane it opens")
    }
    @Test func sidebarViewPersistsAcrossLaunchesAndHostSwitchingAndDefaultsToProjects() async throws {
        let suite = "SessionScopeTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(store.sidebarView == .projects)

        for mode in SidebarViewMode.allCases {
            store.sidebarView = mode
            #expect(defaults.string(forKey: "sidebarView.v1") == mode.rawValue)
            let restoredAccount = try await MockAccount.sample(defaults: defaults)
            defer { restoredAccount.finish() }
            #expect(restoredAccount.hosts.sidebarView == mode)
        }

        store.sidebarView = .crews
        store.selectSessionsHost(pc)
        #expect(store.sidebarView == .crews, "switching computers keeps the selected view")

        defaults.set("unknown-future-view", forKey: "sidebarView.v1")
        let fallbackAccount = try await MockAccount.sample(defaults: defaults)
        defer { fallbackAccount.finish() }
        #expect(fallbackAccount.hosts.sidebarView == .projects)
        #expect(SidebarViewMode(stored: nil) == .projects && SidebarViewMode(stored: "roles") == .roles)
    }
    @Test func computerStatusUsesLiveStateForOpenComputerAndDirectoryForOthers() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let suite = "SessionHostTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults, now: now), store = account.hosts
        defer { account.finish() }
        #expect(store.computerStatus(mac, now: now) == "Online · 3 need you")
        #expect(store.computerStatus(pc, now: now) == "Online" && !store.isOffline(pc))
        #expect(store.computer(pc)?.isRunning == false && store.computer(pc)?.overview == nil)
        #expect(store.computerStatus(mini, now: now) == "Offline · seen 2 h ago" && store.isOffline(mini) && !store.isOffline(mac))
        func seen(_ seconds: Double) -> String { Hosts.offline(seen: ISO8601DateFormatter().string(from: now.addingTimeInterval(-seconds)), now: now) }
        #expect(seen(30) == "Offline · seen just now" && seen(300) == "Offline · seen 5 min ago" && seen(7_200) == "Offline · seen 2 h ago" && seen(3 * 86_400) == "Offline · seen 3 d ago")
        #expect(Hosts.offline(seen: nil, now: now) == "Offline" && Hosts.offline(seen: "garbage", now: now) == "Offline")
        #expect(Hosts.offline(seen: "2027-01-15T07:59:00.123Z", now: ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!) == "Offline · seen just now")
        #expect(store.computerStatus(mac, now: now, counting: false) == "Online", "the computer pill leaves out the count")
        #expect(store.computerStatus(mini, now: now, counting: false) == "Offline · seen 2 h ago")

        // Switching to pc puts mac in directory-only status with no count.
        store.selectSessionsHost(pc)
        for _ in 0..<200 where store.computer(pc)?.state != .connected || store.computer(pc)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!store.isOffline(mac) && store.computerStatus(mac, now: now) == "Online")
        #expect(store.computer(mac)?.isRunning == false && store.computer(mac)?.overview == nil)
    }
    @Test func computersSplitIntoPairedAndNotPairedWithASummary() async throws {
        let suite = "SessionComputersTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(store.pairedHosts.map(\.id) == [mac, pc, mini])
        #expect(store.unpairedHosts.map(\.id) == [MockData.studio])
        #expect(store.computersSummary == "3 paired · 1 not paired")
        await store.forgetHost(mac)
        #expect(store.pairedHosts.map(\.id) == [pc, mini])
        #expect(store.unpairedHosts.map(\.id) == [mac, MockData.studio])
        #expect(store.computersSummary == "2 paired · 2 not paired")
        await store.forgetHost(pc); await store.forgetHost(mini)
        #expect(store.computersSummary == "None paired · 4 not paired")
        await store.signOut()
        #expect(store.computersSummary == "None paired")
    }
    @Test func sessionsShowsTheGuideOnlyOnceNothingIsPaired() async throws {
        let suite = "SessionGuideTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(!store.needsPairing && store.openSessionsHost == mac)
        await store.forgetHost(mac); await store.forgetHost(pc)
        #expect(!store.needsPairing, "a paired computer, even offline, keeps the list")
        await store.forgetHost(mini)
        #expect(store.needsPairing && store.openSessionsHost == nil)
        let keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("mock")
        defer { try? keychain.deleteDeviceCredential() }
        let loading = Hosts(defaults: defaults, keychain: keychain)
        #expect(loading.isLoadingDirectory && loading.pairedHosts.isEmpty && !loading.needsPairing, "no guide while the account's computers load")
    }
    @Test func pairAComputerOpensPairingSheetAndShowInSessionsPops() async throws {
        let suite = "SessionRouteTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(store.path.isEmpty, "a signed-in account opens on Sessions")
        store.path = [.mission(MissionID(host: mac, local: "562"))]
        store.pairComputer()
        #expect(store.pairingPresentation?.start == .scanner)
        store.dismissPairing()
        #expect(store.pairingPresentation == nil)
        store.path = [.settings, .settingsPage(.computers), .host(pc)]
        store.showSessions(for: pc)
        #expect(store.path.isEmpty && store.openSessionsHost == pc)
    }

    @Test func hostLatencyClassifiesThresholdsAndFormatsMenuAndPillStatus() async throws {
        #expect(HostLatency(milliseconds: -5) == HostLatency(milliseconds: 0))
        #expect(HostLatency(milliseconds: 0).tier == .normal && HostLatency(milliseconds: 0).label == "0 ms")
        #expect(HostLatency(milliseconds: 42).tier == .normal && HostLatency(milliseconds: 42).label == "42 ms" && HostLatency(milliseconds: 42).spokenLabel == "42 ms")
        #expect(HostLatency(milliseconds: 119).tier == .normal && HostLatency(milliseconds: 119).label == "119 ms")
        #expect(HostLatency(milliseconds: 120).tier == .slow && HostLatency(milliseconds: 120).label == "120ms" && HostLatency(milliseconds: 120).spokenLabel == "120 ms")
        #expect(HostLatency(milliseconds: 185).tier == .slow && HostLatency(milliseconds: 185).label == "185ms")
        #expect(HostLatency(milliseconds: 349).tier == .slow && HostLatency(milliseconds: 349).label == "349ms")
        #expect(HostLatency(milliseconds: 350).tier == .verySlow && HostLatency(milliseconds: 350).label == "350ms" && HostLatency(milliseconds: 350).spokenLabel == "350 ms")
        #expect(HostLatency(milliseconds: 640).tier == .verySlow && HostLatency(milliseconds: 640).label == "640ms")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let suite = "SessionLatencyTierTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults, now: now), store = account.hosts
        defer { account.finish() }

        #expect(store.computerLatency(mac) == nil && store.computerLatency(pc) == nil && store.computerLatency(mini) == nil)
        #expect(store.computerPillStatus(mac, now: now) == ComputerPillStatus(text: "Online"))
        #expect(store.computerPillAccessibilityValue(mac) == "")
        #expect(store.computerPillAccessibilityValue(pc) == "")

        await account.connection(mac).event(.latency(42))
        #expect(store.computer(mac)?.latencyMs == 42)
        #expect(store.computerLatency(mac) == HostLatency(milliseconds: 42))
        #expect(store.computerStatus(mac, now: now) == "Online · 3 need you", "host menu and Settings keep the status/attention subtitle untouched")
        #expect(store.computerPillStatus(mac, now: now) == ComputerPillStatus(text: "Online · 42 ms"))
        #expect(store.computerPillAccessibilityValue(mac) == "42 ms")

        await account.connection(mac).event(.latency(640))
        #expect(store.computerStatus(mac, now: now) == "Online · 3 need you")
        #expect(store.computerPillStatus(mac, now: now) == ComputerPillStatus(text: "Online · ", highlight: HostLatency(milliseconds: 640)))
        #expect(store.computerPillAccessibilityValue(mac) == "640 ms")

        // Non-open computers report no latency; switching to pc shows pc's latency and clears mac's.
        #expect(store.computerLatency(pc) == nil)
        store.selectSessionsHost(pc)
        for _ in 0..<200 where store.computer(pc)?.state != .connected || store.computer(pc)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.computerLatency(mac) == nil && store.computerPillAccessibilityValue(mac) == "")
        await account.connection(pc).event(.latency(185))
        #expect(store.computerStatus(pc, now: now) == "Online")
        #expect(store.computerPillStatus(pc, now: now) == ComputerPillStatus(text: "Online · ", highlight: HostLatency(milliseconds: 185)))
        #expect(store.computerPillAccessibilityValue(pc) == "185 ms")

        #expect(store.computerLatency(mini) == nil)
        #expect(store.computerPillStatus(mini, now: now) == ComputerPillStatus(text: "Offline · seen 2 h ago"))
    }

    @Test func hostStoreLatencyResetsAcrossReconnectDisconnectOfflineStopAndForget() async throws {
        let suite = "SessionLatencyLifecycleTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        let host = try #require(store.computer(mac)), connection = account.connection(mac)

        await connection.event(.latency(48))
        #expect(host.latencyMs == 48 && store.computerLatency(mac)?.milliseconds == 48)

        await connection.state(.reconnecting)
        #expect(host.latencyMs == nil && store.computerLatency(mac) == nil)
        #expect(store.computerPillStatus(mac) == ComputerPillStatus(text: "Reconnecting"))
        #expect(store.computerPillAccessibilityValue(mac) == "")
        await connection.event(.latency(55))
        #expect(host.latencyMs == nil, "non-connected states ignore stray latency events")

        await connection.state(.connected)
        #expect(host.latencyMs == nil)
        await connection.event(.latency(31))
        #expect(host.latencyMs == 31)

        await connection.state(.offline)
        #expect(host.latencyMs == nil && store.computerLatency(mac) == nil)

        await connection.state(.connected)
        await connection.event(.latency(29))
        #expect(host.latencyMs == 29)
        await connection.state(.disconnected)
        #expect(host.latencyMs == nil)

        await connection.state(.connected)
        await connection.event(.latency(27))
        #expect(host.latencyMs == 27)
        await store.forgetHost(mac)
        #expect(host.latencyMs == nil && store.computerLatency(mac) == nil)
    }

    @Test func scrollableMenuGroupCapsOverflowingProjectsAndPreservesCompactRows() async throws {
        @MainActor func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
        }

        @MainActor func hasVisibleIndicator(in scrollView: UIScrollView) -> Bool {
            func check(_ view: UIView) -> Bool {
                let typeName = String(describing: type(of: view))
                let presentationAlpha = view.layer.presentation()?.opacity ?? view.layer.opacity
                if typeName.contains("_UIScrollViewScrollIndicator"),
                   !view.isHidden, max(view.alpha, CGFloat(presentationAlpha)) > 0.01, view.bounds.height > 10 {
                    return true
                }
                return view.subviews.contains(where: check)
            }
            return check(scrollView)
        }

        @MainActor func measure(count: Int) async throws -> (height: CGFloat, contentHeight: CGFloat, scrollable: Bool, showsIndicator: Bool, flashed: Bool) {
            let estimatedHeight = CGFloat(count) * 52 + CGFloat(max(count - 1, 0)) * 2
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = UIHostingController(
                rootView: GlassMenuOverlay(alignment: .topLeading, top: 50, width: 280, radius: 24, identifier: "sessions.scopeMenu", close: {}) {
                    VStack(spacing: 2) {
                        Text("All projects").frame(height: 44)
                        GlassMenuDivider()
                        ScrollableMenuGroup(estimatedHeight: estimatedHeight, maxHeight: 270) {
                            ForEach(0..<count, id: \.self) { index in
                                Text("Project \(index)").frame(maxWidth: .infinity, minHeight: 52, maxHeight: 52)
                            }
                        }
                        .id(Array(0..<count))
                        GlassMenuDivider()
                        Text("No project").frame(height: 52)
                    }
                }
            )
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                window.layoutIfNeeded()
            }

            var sv: UIScrollView?
            var sawFlashedIndicator = false
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if let found = findScrollView(in: window), found.bounds.height > 1 {
                    sv = found
                    if hasVisibleIndicator(in: found) {
                        sawFlashedIndicator = true
                    }
                }
                if sv != nil, sawFlashedIndicator || count <= 5 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(40))
            window.layoutIfNeeded()
            let measured = try #require(sv)
            if hasVisibleIndicator(in: measured) {
                sawFlashedIndicator = true
            }
            return (measured.bounds.height, measured.contentSize.height, measured.isScrollEnabled, measured.showsVerticalScrollIndicator, sawFlashedIndicator)
        }

        let overflowing = try await measure(count: 10)
        #expect(abs(overflowing.height - 270) <= 1)
        #expect(overflowing.contentHeight > 500)
        #expect(overflowing.scrollable && overflowing.showsIndicator && overflowing.flashed)

        let compact = try await measure(count: 3)
        #expect(abs(compact.height - 160) <= 1)
        #expect(abs(compact.contentHeight - compact.height) <= 1)
        #expect(!compact.scrollable && !compact.showsIndicator && !compact.flashed)
    }

    private func findElement(in window: UIWindow, identifier: String? = nil, label: String? = nil) -> NSObject? {
        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: Any) -> NSObject? {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
            if let el = node as? NSObject {
                if let identifier, el.responds(to: idSelector),
                   let id = el.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                    return el
                }
                if let label, el.accessibilityLabel == label { return el }
                if let children = el.accessibilityElements {
                    for child in children { if let found = walk(child) { return found } }
                } else {
                    let count = el.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for i in 0..<count {
                            if let child = el.accessibilityElement(at: i), let found = walk(child) { return found }
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for subview in view.subviews { if let found = walk(subview) { return found } }
            }
            return nil
        }
        return walk(window)
    }

    private func waitUntil(in window: UIWindow, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<60 {
            window.layoutIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        window.layoutIfNeeded()
        return condition()
    }

    @Test func accountShowsLocalSignOutFailureAndRetriesFromTheSameButton() async throws {
        let suite = "AccountRetry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }
        try keychain.saveDeviceCredential("test-device")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let store = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://account.test")!, session: URLSession(configuration: config)),
            keychain: .failingOnce(service: suite, account: "device")
        )
        store.path = [.settings, .settingsPage(.account)]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { SettingsDetailView(page: .account) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        let note = "Sign out removes this iPhone from your account. Paired computers stay paired, so signing in again needs no re-pairing."
        let failure = "Couldn’t remove the device credential. Try signing out again."
        #expect(await waitUntil(in: window) { findElement(in: window, label: note) != nil })
        let button = try #require(findElement(in: window, identifier: "settings.signOut"))
        #expect(button.accessibilityActivate())
        #expect(await waitUntil(in: window) { findElement(in: window, label: failure) != nil })
        #expect(findElement(in: window, label: note) == nil)
        #expect(store.path == [.settings, .settingsPage(.account)])
        #expect(store.account.message == nil && !store.account.showingSignIn)
        let retry = try #require(findElement(in: window, identifier: "settings.signOut"))
        #expect(retry.accessibilityActivate())
        #expect(await waitUntil(in: window) { store.account.credential == nil && (try? keychain.pendingSignOuts()) == [] })
        #expect(store.account.signOutMessage == nil && store.path.isEmpty)
    }

    @Test func computerRouteRowsNavigateSeparatelyFromSwitchesAndResetRestoresDefaults() async throws {
        let account = try await MockAccount([.init(id: mac, name: "Mac")]).start()
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { HostDetailView(id: mac) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        func routeElement(_ suffix: String) -> NSObject? {
            findElement(in: window, identifier: "host.routes." + suffix)
        }

        #expect(await waitUntil(in: window) { routeElement("scan") != nil })
        for route in RouteKind.defaultPriority {
            #expect(routeElement("priority." + route.rawValue) != nil)
            #expect(routeElement("handle." + route.rawValue) != nil)
            #expect(routeElement("chip." + route.rawValue) == nil)
        }
        #expect(store.routeOrder(for: mac) == [.lan, .tailscale, .relay])
        // Before a concrete route event arrives, unknown activeRoute stays pending/neutral (zero offline entries,
        // no live highlight, solid edge, RTT or Relay text in host.connection).
        #expect(host.activeRoute == nil)
        #expect(routeElement("priority.relay")?.accessibilityValue != "Active")
        #expect(routeElement("priority.lan")?.accessibilityValue != "Active")
        #expect(routeElement("priority.tailscale")?.accessibilityValue != "Active")
        let pendingConn = try #require(findElement(in: window, identifier: "host.connection"))
        #expect(pendingConn.accessibilityLabel?.localizedCaseInsensitiveContains("relay") != true)
        let unknownLayout = TopologyLayout.compute(input: store.topologyInput(), width: 370)
        #expect(unknownLayout.offlinePeers.isEmpty)
        #expect(unknownLayout.activePhoneRoute == nil)
        #expect(unknownLayout.edges.allSatisfy { $0.style != .solidActive && !$0.hasArrowhead && $0.pillText == nil && $0.pillRoute == nil })
        #expect(store.hostLinkPathState(for: mac) == .connecting(reconnecting: false, route: nil))
        #expect(ComputersView.pairedRowPresentation(for: mac, store: store).badge == nil)

        // Explicit live Relay event highlights Relay in 3rd slot while LAN/TS stay neutral.
        await account.connection(mac).event(.route(.relay))
        #expect(await waitUntil(in: window) {
            routeElement("priority.relay")?.accessibilityValue == "Active"
                && findElement(in: window, identifier: "host.connection")?.accessibilityLabel?.localizedCaseInsensitiveContains("relay") == true
        })
        #expect(routeElement("priority.lan")?.accessibilityValue != "Active")
        #expect(routeElement("priority.tailscale")?.accessibilityValue != "Active")
        #expect(findElement(in: window, label: "Use default order") == nil)
        #expect(routeElement("reset") == nil)
        #expect(routeElement("lan.switch") == nil)
        #expect(routeElement("tailscale.switch") == nil)
        #expect(routeElement("relay.switch") != nil)
        let add = try #require(routeElement("row.tailscale"))
        #expect(add.accessibilityActivate())
        #expect(store.path.last == .route(mac, .tailscale))
        store.path = []

        try store.applyTestRouteUpdate(for: mac, lan: DirectEndpoint(address: "192.168.1.2"))
        #expect(await waitUntil(in: window) { routeElement("row.lan") != nil })
        #expect(host.routeOverride == nil)
        #expect(store.routeOrder(for: mac) == [.lan, .tailscale, .relay])
        #expect(routeElement("reset") == nil)

        // Accessible reorder action on the Relay row moves it up without altering switches or saved addresses.
        let relaySwitch = try #require(routeElement("relay.switch"))
        #expect(relaySwitch.accessibilityActivate())
        #expect(store.path.isEmpty)
        #expect(await waitUntil(in: window) { routeElement("reset") != nil })
        #expect(store.effectiveRoutes(for: mac) == [.lan])

        let relayRow = try #require(routeElement("row.relay"))
        let moveUp = try #require(relayRow.accessibilityCustomActions?.first { $0.name == "Move up" })
        #expect(moveUp.actionHandler?(moveUp) == true)
        #expect(await waitUntil(in: window) { store.routeOrder(for: mac) == [.lan, .relay, .tailscale] })
        #expect(store.isRouteDisabled(.relay, for: mac))
        #expect(host.lanEndpoint == DirectEndpoint(address: "192.168.1.2"))

        let reset = try #require(routeElement("reset"))
        #expect(reset.accessibilityActivate())
        #expect(await waitUntil(in: window) { host.routeOverride == nil && routeElement("reset") == nil })
        #expect(store.routeOrder(for: mac) == [.lan, .tailscale, .relay])
        #expect(store.effectiveRoutes(for: mac) == [.lan, .relay])
        #expect(host.lanEndpoint == DirectEndpoint(address: "192.168.1.2"))
    }

    @Test func routeReorderAccessibilityActionsRefreshAcrossTouchAndActionMoves() async throws {
        let account = try await MockAccount([.init(id: mac, name: "Mac")]).start()
        defer { account.finish() }
        let store = account.hosts
        try store.applyTestRouteUpdate(
            for: mac,
            lan: DirectEndpoint(address: "192.168.1.2"),
            tailscale: DirectEndpoint(address: "100.64.0.2")
        )
        let host = try #require(store.computer(mac))

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1000)
        window.rootViewController = UIHostingController(rootView: NavigationStack { HostDetailView(id: mac) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func allElements(identifier: String) -> [NSObject] {
            let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            var visited: Set<ObjectIdentifier> = []
            var matches: [NSObject] = []
            func walk(_ node: Any) {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                if let el = node as? NSObject {
                    if el.responds(to: idSelector),
                       let id = el.value(forKey: "accessibilityIdentifier") as? String,
                       id == identifier {
                        matches.append(el)
                    }
                    if let children = el.accessibilityElements {
                        for child in children { walk(child) }
                    } else {
                        let count = el.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for i in 0..<count {
                                if let child = el.accessibilityElement(at: i) { walk(child) }
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for subview in view.subviews { walk(subview) }
                }
            }
            walk(window)
            return matches
        }
        func findHandlePanIDs(in view: UIView) -> Set<ObjectIdentifier> {
            var found: Set<ObjectIdentifier> = []
            for gr in view.gestureRecognizers ?? [] {
                if let pan = gr as? UIPanGestureRecognizer, pan.name == "route.reorder.pan" {
                    found.insert(ObjectIdentifier(pan))
                }
            }
            for sub in view.subviews { found.formUnion(findHandlePanIDs(in: sub)) }
            return found
        }
        func element(_ suffix: String) -> NSObject? {
            findElement(in: window, identifier: "host.routes." + suffix)
        }
        func actionNames(_ suffix: String) -> [String] {
            (element(suffix)?.accessibilityCustomActions ?? []).map(\.name)
        }
        func expectedActions(at index: Int, count: Int) -> Set<String> {
            var names: Set<String> = []
            if index > 0 { names.insert("Move up") }
            if index + 1 < count { names.insert("Move down") }
            return names
        }
        func snapshotControlIDs(_ order: [RouteKind]) -> [String: ObjectIdentifier] {
            var ids: [String: ObjectIdentifier] = [:]
            for route in order {
                if let h = element("handle.\(route.rawValue)") { ids["handle.\(route.rawValue)"] = ObjectIdentifier(h) }
                if let r = element("row.\(route.rawValue)") { ids["row.\(route.rawValue)"] = ObjectIdentifier(r) }
            }
            return ids
        }
        func expectAllActionsMatch(
            _ order: [RouteKind],
            previousIDs: [String: ObjectIdentifier]? = nil
        ) async throws -> [String: ObjectIdentifier] {
            let synced = await waitUntil(in: window) {
                store.routeOrder(for: mac) == order
                    && order.enumerated().allSatisfy { idx, route in
                        let expected = expectedActions(at: idx, count: order.count)
                        let handles = allElements(identifier: "host.routes.handle.\(route.rawValue)")
                        let rows = allElements(identifier: "host.routes.row.\(route.rawValue)")
                        guard handles.count == 1, rows.count == 1 else { return false }
                        let hNames = (handles[0].accessibilityCustomActions ?? []).map(\.name)
                        let rNames = (rows[0].accessibilityCustomActions ?? []).map(\.name)
                        let refreshed = previousIDs.map {
                            ObjectIdentifier(handles[0]) != $0["handle.\(route.rawValue)"]
                                && ObjectIdentifier(rows[0]) != $0["row.\(route.rawValue)"]
                        } ?? true
                        return refreshed
                            && hNames.count == expected.count && Set(hNames) == expected
                            && rNames.count == expected.count && Set(rNames) == expected
                            && handles[0].accessibilityValue == "Priority \(idx + 1) of \(order.count)"
                            && handles[0].accessibilityFrame.width >= 43.5
                            && handles[0].accessibilityFrame.height >= 43.5
                    }
            }
            for (idx, route) in order.enumerated() {
                let expected = expectedActions(at: idx, count: order.count)
                let hNames = actionNames("handle.\(route.rawValue)")
                let rNames = actionNames("row.\(route.rawValue)")
                #expect(allElements(identifier: "host.routes.handle.\(route.rawValue)").count == 1)
                #expect(allElements(identifier: "host.routes.row.\(route.rawValue)").count == 1)
                #expect(hNames.count == expected.count && Set(hNames) == expected, "handle.\(route.rawValue) at index \(idx) in \(order): \(hNames)")
                #expect(rNames.count == expected.count && Set(rNames) == expected, "row.\(route.rawValue) at index \(idx) in \(order): \(rNames)")
                #expect(element("handle.\(route.rawValue)")?.accessibilityValue == "Priority \(idx + 1) of \(order.count)")
            }
            #expect(synced)
            return snapshotControlIDs(order)
        }
        func invoke(_ actionName: String, on suffix: String) throws {
            let control = try #require(element(suffix))
            let action = try #require(control.accessibilityCustomActions?.first { $0.name == actionName })
            #expect(action.actionHandler?(action) == true)
        }

        var ids = try await expectAllActionsMatch([.lan, .tailscale, .relay])
        let initialPanIDs = findHandlePanIDs(in: window)
        #expect(initialPanIDs.count == 3)

        // Simulate a touch drop moving LAN from first to last without leaving/reopening the view.
        try store.setRoutePolicy((host.routeOverride ?? .init()).reordered([.tailscale, .relay, .lan]), for: mac)
        ids = try await expectAllActionsMatch([.tailscale, .relay, .lan], previousIDs: ids)
        // Handle pan gesture recognizers remain stable across reorders (never torn down mid-drag or post-drop).
        #expect(findHandlePanIDs(in: window) == initialPanIDs)

        // Repeated accessibility moves from last -> middle -> first via handle and row.
        try invoke("Move up", on: "handle.lan")
        ids = try await expectAllActionsMatch([.tailscale, .lan, .relay], previousIDs: ids)

        try invoke("Move up", on: "row.lan")
        ids = try await expectAllActionsMatch([.lan, .tailscale, .relay], previousIDs: ids)

        // Swap outer routes while middle route (.tailscale) stays at rank 2, then invoke Move up on middle:
        // must swap with its current neighbor (.relay), not stale captured order.
        try store.setRoutePolicy((host.routeOverride ?? .init()).reordered([.relay, .tailscale, .lan]), for: mac)
        ids = try await expectAllActionsMatch([.relay, .tailscale, .lan], previousIDs: ids)

        try invoke("Move up", on: "handle.tailscale")
        ids = try await expectAllActionsMatch([.tailscale, .relay, .lan], previousIDs: ids)

        // Move back down via row and handle across all slots.
        try invoke("Move down", on: "row.tailscale")
        ids = try await expectAllActionsMatch([.relay, .tailscale, .lan], previousIDs: ids)

        try invoke("Move down", on: "handle.tailscale")
        ids = try await expectAllActionsMatch([.relay, .lan, .tailscale], previousIDs: ids)

        // Reset restores defaults and refreshes all six action lists while keeping pan recognizers intact.
        let reset = try #require(element("reset"))
        #expect(reset.accessibilityActivate())
        _ = try await expectAllActionsMatch([.lan, .tailscale, .relay], previousIDs: ids)
        #expect(findHandlePanIDs(in: window) == initialPanIDs)
    }

    @Test func largeTextSeparatesRouteResetAndKeepsTheLastPriorityPillReachable() async throws {
        let account = try await MockAccount([.init(id: mac, name: "Mac")]).start()
        defer { account.finish() }
        let store = account.hosts
        try store.setRoutePolicy(.init(useDefault: false, order: [.tailscale, .relay, .lan]), for: mac)
        let controller = UIHostingController(rootView:
            HostDetailView(id: mac).environment(store).environment(\.dynamicTypeSize, .accessibility5)
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1400)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        func priorityScroll(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 1 { return scroll }
            return view.subviews.lazy.compactMap { priorityScroll(in: $0) }.first
        }
        try #require(await waitUntil(in: window) {
            priorityScroll(in: window) != nil && findElement(in: window, identifier: "host.routes.reset") != nil
        })
        let title = try #require(findElement(in: window, label: "ROUTES"))
        let reset = try #require(findElement(in: window, identifier: "host.routes.reset"))
        #expect(!title.accessibilityFrame.isEmpty)
        #expect(title.accessibilityFrame.maxY <= reset.accessibilityFrame.minY)

        let scroll = try #require(priorityScroll(in: window))
        #expect(scroll.isScrollEnabled)
        scroll.setContentOffset(CGPoint(x: scroll.contentSize.width - scroll.bounds.width, y: 0), animated: false)
        #expect(await waitUntil(in: window) {
            guard let last = findElement(in: window, identifier: "host.routes.priority.lan") else { return false }
            let viewport = scroll.convert(scroll.bounds, to: nil)
            return !last.accessibilityFrame.isEmpty && viewport.insetBy(dx: -1, dy: -1).contains(last.accessibilityFrame)
        })
        #expect(store.routeOrder(for: mac) == [.tailscale, .relay, .lan])

        controller.rootView = HostDetailView(id: mac).environment(store).environment(\.dynamicTypeSize, .large)
        #expect(await waitUntil(in: window) {
            let first = findElement(in: window, identifier: "host.routes.priority.tailscale")
            return priorityScroll(in: window) == nil && first != nil && first?.accessibilityCustomActions?.isEmpty != false
        })
    }

    @Test func searchHidesBottomControlsAndRestoresGeometryMenusAndDragClip() async throws {
        var macOverview = MockData.overview(for: mac)
        for i in 0..<24 {
            let sid = "extra-\(i)"
            macOverview.sessions[sid] = MockData.session("Extra \(i)", cwd: "/tmp")
            macOverview.tabs.append(MockData.tab(sid, project: "runner", name: "Extra \(i)"))
            macOverview.sidebar?.append(.init(kind: WireValue(.tab), id: sid, parent: "runner", position: Int64(200 + i), pinnedPosition: nil))
        }
        let pcOverview = MockData.overview(for: pc)
        let account = try MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: macOverview),
            .init(id: pc, name: "Workstation", overview: pcOverview),
        ])
        try await account.start()
        defer { account.finish() }
        account.hosts.sidebarView = .projects

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: ContentView().environment(account.hosts))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
            previousKey?.makeKey()
        }

        func findElement(identifier: String? = nil, label: String? = nil) -> NSObject? {
            self.findElement(in: window, identifier: identifier, label: label)
        }

        func findBridgeRecognizer(in view: UIView) -> UILongPressGestureRecognizer? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UILongPressGestureRecognizer })
                .first(where: { $0.delegate is MissionGestureBridge.Coordinator }) {
                return recognizer
            }
            return view.subviews.lazy.compactMap { findBridgeRecognizer(in: $0) }.first
        }

        func findTextField(in view: UIView) -> UITextField? {
            if let field = view as? UITextField { return field }
            return view.subviews.lazy.compactMap { findTextField(in: $0) }.first
        }

        @MainActor func waitUntil(_ condition: () -> Bool) async -> Bool {
            await self.waitUntil(in: window, condition)
        }

        @MainActor func frameInWindow(_ element: NSObject) -> CGRect {
            let screenRect = element.accessibilityFrame
            return window.convert(screenRect, from: nil)
        }

        #expect(await waitUntil {
            findElement(identifier: "sessions.computer") != nil &&
            findElement(identifier: "sessions.settings") != nil &&
            (findBridgeRecognizer(in: window)?.delegate as? MissionGestureBridge.Coordinator)?.scrollView != nil
        })

        let coordinator = try #require(findBridgeRecognizer(in: window)?.delegate as? MissionGestureBridge.Coordinator)
        let scrollView = try #require(coordinator.scrollView)
        let initialComputer = try #require(findElement(identifier: "sessions.computer"))
        let initialControlsFrame = frameInWindow(initialComputer)
        let insetWithControls = scrollView.adjustedContentInset.bottom
        #expect(initialControlsFrame.height >= 50)
        #expect(insetWithControls >= window.safeAreaInsets.bottom + initialControlsFrame.height - 2)
        // Normal list clips drop targets beneath the bottom controls.
        #expect(coordinator.controller.callbacks.onResolveDropTarget("562", CGPoint(x: 200, y: initialControlsFrame.midY)) == nil)

        // 1. Opening search hides both controls, drops their bottom inset, and clears bottomControlsMinY drag clipping.
        let searchButton = try #require(findElement(label: "Search sessions"))
        #expect(searchButton.accessibilityActivate())
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") != nil &&
            findTextField(in: window) != nil &&
            findElement(identifier: "sessions.computer") == nil &&
            findElement(identifier: "sessions.settings") == nil
        })
        let searchField = try #require(findTextField(in: window))
        searchField.becomeFirstResponder()
        searchField.insertText("Extra")
        window.endEditing(true)
        #expect(await waitUntil {
            scrollView.adjustedContentInset.bottom <= insetWithControls - 50
        })
        #expect(findElement(identifier: "sessions.computer") == nil)
        #expect(findElement(identifier: "sessions.settings") == nil)
        #expect(scrollView.adjustedContentInset.bottom >= window.safeAreaInsets.bottom - 1)
        // A search row sitting in the former bottomControls band is no longer clipped out of drag resolution.
        var foundUnclippedRow = false
        for offset in stride(from: CGFloat(0), through: 400, by: 40) {
            scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            if coordinator.controller.callbacks.onResolveDropTarget("562", CGPoint(x: 200, y: initialControlsFrame.midY)) != nil {
                foundUnclippedRow = true
                break
            }
        }
        #expect(foundUnclippedRow)
        scrollView.setContentOffset(.zero, animated: false)
        window.layoutIfNeeded()

        // 2. Pushing a search result and popping back keeps controls hidden while search stays open.
        account.hosts.path.append(.mission(.init(host: mac, local: "562")))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        account.hosts.path.removeAll()
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") != nil
        })
        try await Task.sleep(for: .milliseconds(80))
        window.layoutIfNeeded()
        #expect(findElement(identifier: "sessions.computer") == nil)
        #expect(findElement(identifier: "sessions.settings") == nil)

        // 3. Cancel brings both controls back and restores bottom inset, drag clipping, and host menu upward offset.
        let cancelButton = try #require(findElement(label: "Cancel"))
        #expect(cancelButton.accessibilityActivate())
        #expect(await waitUntil {
            guard findElement(identifier: "sessions.search") == nil,
                  findElement(identifier: "sessions.computer") != nil,
                  findElement(identifier: "sessions.settings") != nil,
                  let currentScrollView = (findBridgeRecognizer(in: window)?.delegate as? MissionGestureBridge.Coordinator)?.scrollView
            else { return false }
            return abs(currentScrollView.adjustedContentInset.bottom - insetWithControls) <= 2
        })
        let restoredComputer = try #require(findElement(identifier: "sessions.computer"))
        let restoredControlsFrame = frameInWindow(restoredComputer)
        #expect(abs(restoredControlsFrame.minY - initialControlsFrame.minY) <= 2)
        let restoredCoordinator = try #require(findBridgeRecognizer(in: window)?.delegate as? MissionGestureBridge.Coordinator)
        #expect(restoredCoordinator.controller.callbacks.onResolveDropTarget("562", CGPoint(x: 200, y: restoredControlsFrame.midY)) == nil)

        #expect(restoredComputer.accessibilityActivate())
        let macID = "sessions.computer.\(mac.rawValue)"
        let pcID = "sessions.computer.\(pc.rawValue)"
        #expect(await waitUntil { findElement(identifier: pcID) != nil })
        let pcMenuRow = try #require(findElement(identifier: pcID))
        #expect(frameInWindow(pcMenuRow).maxY <= restoredControlsFrame.minY)
        #expect(findElement(identifier: "sessions.pair") == nil)
        #expect(findElement(label: "Pair a computer…") == nil)
        let macMenuRow = try #require(findElement(identifier: macID))
        #expect(macMenuRow.accessibilityActivate())
        #expect(await waitUntil { findElement(identifier: macID) == nil })

        // 4. Tapping a project match from search switches to Projects, expands PROJECTS and that folder, ends search, and restores both controls.
        account.hosts.sidebarView = .active
        if account.hosts.isOpen(.projects, on: mac) { account.hosts.toggle(.projects, on: mac) }
        if account.hosts.isProjectOpen("quill", on: mac) { account.hosts.toggleProject("quill", on: mac) }
        let searchButton2 = try #require(findElement(label: "Search sessions"))
        #expect(searchButton2.accessibilityActivate())
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") != nil &&
            findTextField(in: window) != nil &&
            findElement(identifier: "sessions.computer") == nil
        })
        let searchField2 = try #require(findTextField(in: window))
        #expect((searchField2.text ?? "").isEmpty)
        searchField2.becomeFirstResponder()
        searchField2.insertText("quill")
        window.endEditing(true)
        #expect(await waitUntil { findElement(identifier: "sessions.project.quill") != nil })
        let quillResult = try #require(findElement(identifier: "sessions.project.quill"))
        #expect(quillResult.accessibilityActivate())
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") == nil &&
            findElement(identifier: "sessions.computer") != nil &&
            findElement(identifier: "sessions.settings") != nil &&
            account.hosts.sidebarView == .projects &&
            account.hosts.isOpen(.projects, on: mac) &&
            account.hosts.isProjectOpen("quill", on: mac)
        })

        // 5. Switching computers clears search and restores both controls.
        let searchButton3 = try #require(findElement(label: "Search sessions"))
        #expect(searchButton3.accessibilityActivate())
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") != nil &&
            findElement(identifier: "sessions.computer") == nil
        })
        account.hosts.selectSessionsHost(pc)
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") == nil &&
            findElement(identifier: "sessions.computer") != nil &&
            findElement(identifier: "sessions.settings") != nil
        })
    }

    @Test func searchKeepsBottomControlsHiddenThroughTransientLoadingAndClearsOnLastHostRemoval() async throws {
        let account = try MockAccount(
            [.init(id: mac, name: "MacBook Pro", overview: MockData.overview(for: mac))],
            connection: { _ in MockConnection(connects: false) }
        )
        account.hosts.setActive(true)
        defer { account.finish() }
        for _ in 0..<200 where account.hosts.isLoadingDirectory || account.hosts.computers.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let connection = account.connection(mac)
        for _ in 0..<200 where !(await connection.hasClient) { await Task.yield() }
        await connection.state(.offline)
        let host = try #require(account.hosts.computer(mac))
        #expect(host.overview == nil && !account.hosts.isLoadingSessions)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: ContentView().environment(account.hosts))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
            previousKey?.makeKey()
        }

        func findElement(identifier: String? = nil, label: String? = nil) -> NSObject? {
            self.findElement(in: window, identifier: identifier, label: label)
        }

        @MainActor func waitUntil(_ condition: () -> Bool) async -> Bool {
            await self.waitUntil(in: window, condition)
        }

        #expect(await waitUntil {
            findElement(label: "Search sessions") != nil &&
            findElement(identifier: "sessions.computer") != nil &&
            findElement(identifier: "sessions.settings") != nil
        })

        // Open search while the paired host is offline with no overview yet.
        let searchButton = try #require(findElement(label: "Search sessions"))
        #expect(searchButton.accessibilityActivate())
        #expect(await waitUntil {
            findElement(identifier: "sessions.search") != nil &&
            findElement(identifier: "sessions.computer") == nil &&
            findElement(identifier: "sessions.settings") == nil
        })

        // Transient loading on the same host keeps bottom controls hidden instead of flashing them back.
        await connection.state(.connecting)
        #expect(await waitUntil { account.hosts.isLoadingSessions })
        try await Task.sleep(for: .milliseconds(80))
        window.layoutIfNeeded()
        #expect(findElement(identifier: "sessions.computer") == nil)
        #expect(findElement(identifier: "sessions.settings") == nil)

        // When the same host delivers its overview, search resumes with the controls still hidden.
        await connection.state(.connected)
        host.applyOverview(MockData.overview(for: mac))
        #expect(await waitUntil {
            !account.hosts.isLoadingSessions && findElement(identifier: "sessions.search") != nil
        })
        #expect(findElement(identifier: "sessions.computer") == nil)
        #expect(findElement(identifier: "sessions.settings") == nil)

        // Removing the last paired host ends search and restores the dock so Settings stays reachable.
        await account.hosts.forgetHost(mac)
        #expect(await waitUntil {
            account.hosts.needsPairing &&
            findElement(identifier: "sessions.computer") != nil &&
            findElement(identifier: "sessions.settings") != nil
        })
    }
}
