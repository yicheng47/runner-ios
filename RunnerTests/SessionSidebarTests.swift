import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct SessionSidebarTests {
    private let id = MockData.mac
    private func host(_ overview: Companion.Overview? = nil, features: [String] = MockConnection.features) async throws -> HostStore {
        let value = overview ?? MockData.overview(for: id)
        let connection = MockConnection(overview: value, features: features)
        let host = HostStore(computer: .init(id: id.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty && !features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        return host
    }
    @Test(arguments: [NewSessionKind.chat, .mission], [true, false])
    func startedDestinationOpensOnceAfterDismissalAndOverview(_ kind: NewSessionKind, overviewArrivesEarly: Bool) async throws {
        let local = "just-started"
        let overview = MockData.overview(
            missions: [MockData.mission(local, project: nil, title: "New mission", crew: "Crew")],
            tabs: [MockData.tab(local, project: nil, name: "New chat")],
            sessions: [local: MockData.session("New chat")]
        )
        let account = try await MockAccount([
            .init(id: id, name: "Mac", online: false),
            .init(id: MockData.pc, name: "PC", online: false, overview: overview)
        ]).start()
        defer { account.finish() }
        account.hosts.computer(MockData.pc)?.applyOverview(overview)
        let host = try #require(account.hosts.computer(id))
        let destination: AppDestination = kind == .mission ? .mission(.init(host: id, local: local)) : .terminal(.init(host: id, local: local))
        let navigation = SessionStartNavigation()
        navigation.sheetPresented = true

        if overviewArrivesEarly { host.applyOverview(overview) }
        navigation.pending = destination
        #expect(navigation.ready(in: account.hosts) == nil)
        #expect(navigation.takeReady(in: account.hosts) == nil)

        navigation.sheetPresented = false
        if !overviewArrivesEarly {
            #expect(navigation.ready(in: account.hosts) == nil)
            #expect(navigation.takeReady(in: account.hosts) == nil)
            host.applyOverview(overview)
        }

        #expect(navigation.ready(in: account.hosts) == destination)
        #expect(navigation.takeReady(in: account.hosts) == destination)
        #expect(navigation.ready(in: account.hosts) == nil)
        #expect(navigation.takeReady(in: account.hosts) == nil)
    }
    @Test func dismissingCreationWithoutAStartResultDoesNotNavigate() async throws {
        let account = try await MockAccount.sample()
        defer { account.finish() }
        let navigation = SessionStartNavigation()
        navigation.sheetPresented = true
        navigation.sheetPresented = false
        #expect(navigation.takeReady(in: account.hosts) == nil)
    }
    @Test func sidebarForkCanHandOffItsResultBeforeTheOverviewArrives() async throws {
        let account = try await MockAccount([
            .init(id: id, name: "Mac", overview: MockData.overview(for: id))
        ]) { computer in
            MockConnection(overview: computer.overview, features: computer.features, scripted: true)
        }.start()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(id))
        let fork = try #require(await host.actOnChat(.fork, session: "release"))
        let destination = AppDestination.terminal(.init(host: id, local: fork))
        let navigation = SessionStartNavigation()
        await confirmation("The fork result invalidates navigation") { invalidated in
            withObservationTracking {
                #expect(navigation.ready(in: account.hosts) == nil)
            } onChange: {
                invalidated()
            }
            navigation.pending = destination
        }
        #expect(navigation.takeReady(in: account.hosts) == nil)

        await confirmation("The matching host overview invalidates navigation") { invalidated in
            withObservationTracking {
                #expect(navigation.ready(in: account.hosts) == nil)
            } onChange: {
                invalidated()
            }
            await account.connection(id).update { overview in
                overview.sessions[fork] = MockData.session("New fork")
                overview.tabs.append(MockData.tab(fork, project: "runner", name: ""))
            }
        }
        #expect(navigation.takeReady(in: account.hosts) == destination)
        #expect(navigation.takeReady(in: account.hosts) == nil)
    }
    @Test func sidebarUsesHostPositionsAndPinnedPositionsWithoutDuplicatingRows() async throws {
        var overview = MockData.overview(for: id)
        overview.sidebar?.reverse()
        let host = try await host(overview)
        defer { Task { await host.stop() } }
        #expect(host.pinnedItems.map(\.head.localID) == ["562", "shortcuts"])
        #expect(host.orderedProjects.map(\.id) == ["runner", "runner-web", "quill", "social"])
        #expect(host.unpinnedItems("runner").flatMap(\.rows).map(\.localID) == ["697", "release", "spec", "701", "shell", "old-shell"])
        #expect(host.unpinnedItems(nil).map(\.head.localID) == ["launchd", "home-shell", "retry"])
        let all = host.sidebarItems.flatMap(\.rows)
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(!all.contains { $0.localID == "562-coder" })
    }
    @Test func overviewWithoutSidebarFallsBackToOverviewOrderAndFlags() async throws {
        var overview = MockData.overview(for: id)
        overview.sidebar = nil
        overview.tabs.swapAt(1, 3)
        let host = try await host(overview)
        defer { Task { await host.stop() } }
        #expect(host.pinnedItems.map(\.head.localID) == ["562", "shortcuts"])
        #expect(host.unpinnedItems("runner").map(\.head.localID).prefix(3) == ["697", "shell", "spec"])
        #expect(host.unpinnedItems(nil).map(\.head.localID) == ["launchd", "home-shell", "retry"])
    }
    @Test func splitTabIsOneNamedRowWithUrgentStateAndAttentionOrFirstPaneDestination() async throws {
        var overview = MockData.overview(for: id)
        let index = try #require(overview.tabs.firstIndex { $0.id == "shortcuts" })
        overview.tabs[index].name = "Parallel work"
        overview.tabs[index].panes = .split(WireValue(.column), [0.5, 0.5], .leaf("shortcuts"), .split(WireValue(.row), [0.5, 0.5], .leaf("second"), .leaf("third")))
        overview.sessions["shortcuts"]?.status = WireValue(.idle)
        overview.sessions["second"] = .init(kind: WireValue(.chat), title: "Second pane", runtime: "codex", cwd: nil, status: WireValue(.needsYou), reason: WireValue(.approval), unread: false)
        overview.sessions["third"] = .init(kind: WireValue(.chat), title: "Third pane", runtime: "claude", cwd: nil, status: WireValue(.working), reason: nil, unread: false)
        let host = try await host(overview)
        defer { Task { await host.stop() } }
        func row() throws -> SidebarRow { try #require(host.sidebarRows.first { $0.node.id == "shortcuts" }) }
        #expect(host.sidebarRows.filter { $0.node.id == "shortcuts" }.count == 1)
        #expect(try row().title == "Parallel work" && row().isSplit)
        #expect(try row().localID == "second" && row().section == .needsYou && !row().stopped)
        let rowID = try row().id
        #expect(host.pinnedItems.filter { $0.head.node.id == "shortcuts" }.count == 1)
        #expect(host.searchRows("PARALLEL").count == 1)
        #expect(try host.actions(for: row()) == [.rename, .pin, .move])
        #expect(try host.swipeActions(for: row(), leading: true) == [.pin])
        #expect(try host.swipeActions(for: row(), leading: false).isEmpty)
        overview.sessions["second"]?.status = WireValue(.idle)
        overview.sessions["second"]?.unread = true
        host.applyOverview(overview)
        #expect(try row().localID == "shortcuts" && row().section == .finished)
        #expect(try row().id == rowID)
        overview.sessions["second"]?.unread = false
        host.applyOverview(overview)
        #expect(try row().localID == "shortcuts" && row().section == .working)
        for id in ["shortcuts", "second", "third"] { overview.sessions[id]?.status = WireValue(.stopped) }
        host.applyOverview(overview)
        #expect(try row().stopped)
        #expect(try host.actions(for: row()) == [.rename, .pin, .move])
        #expect(try host.swipeActions(for: row(), leading: false).isEmpty)
        let limited = try await self.host(overview, features: ["fork", "stop", "resume", "close"])
        #expect(try limited.actions(for: row()).isEmpty)
        await limited.stop()
    }
    @Test func splitTabRenameAndPinUpdateTheWholeTab() async throws {
        var overview = MockData.overview(for: id)
        let index = try #require(overview.tabs.firstIndex { $0.id == "shortcuts" })
        overview.tabs[index].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("shortcuts"), .leaf("second"))
        overview.sessions["second"] = overview.sessions["shortcuts"]
        let host = try await host(overview)
        defer { Task { await host.stop() } }
        await host.actOnTab(.rename, tab: "shortcuts", name: "Renamed tab")
        #expect(host.sidebarRows.first { $0.node.id == "shortcuts" }?.title == "Renamed tab")
        #expect(host.overview?.sessions["shortcuts"]?.title == "Fix tab menu shortcuts")
        await host.actOnTab(.pin, tab: "shortcuts")
        #expect(!host.pinnedItems.contains { $0.head.node.id == "shortcuts" })
    }
    @Test func drawerShellsDoNotBecomeSidebarRowsOrMakeASinglePaneSplit() async throws {
        var overview = MockData.overview(for: id)
        let index = try #require(overview.tabs.firstIndex { $0.id == "shortcuts" })
        overview.tabs[index].shells = ["drawer"]
        overview.sessions["drawer"] = overview.sessions["shell"]
        let host = try await host(overview)
        defer { Task { await host.stop() } }
        let rows = host.sidebarRows.filter { $0.node.id == "shortcuts" }
        #expect(rows.count == 1 && rows[0].localID == "shortcuts" && !rows[0].isSplit)
        #expect(rows[0].title == "Fix tab menu shortcuts")
        #expect(host.actions(for: rows[0]) == [.rename, .pin, .move, .fork, .stop, .archive])
        #expect(!host.sidebarRows.contains { $0.localID == "drawer" })
        overview.tabs[index].panes = .leaf(nil)
        host.applyOverview(overview)
        let fallback = try #require(host.sidebarRows.first { $0.node.id == "shortcuts" })
        #expect(fallback.localID == "drawer" && fallback.kind == .terminal && !fallback.isSplit)
        #expect(host.actions(for: fallback) == [.rename, .pin, .move, .close])
        #expect(host.hasPaneMenu(overview.tabs[index]))
    }
    @Test func mockRejectsNonemptyTabArchiveAndKeepsSessionArchiveSupported() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        for stopped in [false, true] {
            if stopped {
                for id in ["quill-index", "quill-notes"] { _ = try await host.connection.request { .stop(.init(id: $0, session: id)) } }
            }
            let before = host.overview
            do {
                _ = try await host.connection.request { .archive(.init(id: $0, target: .init(kind: .tab, id: "quill-index"))) }
                Issue.record("Runner 0.18 refuses tabs that still have sessions")
            } catch let failure as ServiceFailure {
                #expect(failure.code == "failed" && failure.message == "tab quill-index still has sessions")
            }
            #expect(host.overview == before)
        }
        _ = await host.actOnChat(.archive, session: "release")
        #expect(host.overview?.sessions["release"] == nil)
        #expect(host.overview?.sessions["quill-index"] != nil && host.overview?.sessions["quill-notes"] != nil)
        let empty = Companion.Overview(projects: [], tabs: [.init(id: "empty", project: nil, name: "Empty", pinned: false, panes: .leaf(nil), shells: [])], missions: [], sessions: [:], sidebar: nil)
        let emptyHost = try await self.host(empty)
        _ = try await emptyHost.connection.request { .archive(.init(id: $0, target: .init(kind: .tab, id: "empty"))) }
        #expect(emptyHost.overview?.tabs.isEmpty == true)
        await emptyHost.stop()
    }
    @Test func activeAndSearchAreScopedToThisComputer() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        #expect(host.activeRows.filter { $0.kind == .chat }.map(\.localID) == ["shortcuts", "release", "spec", "launchd", "draft-email", "web-preview", "quill-notes"])
        #expect(host.activeRows.filter { $0.kind == .mission }.map(\.localID) == ["562", "701"])
        #expect(host.activeRows.filter { $0.kind == .terminal }.map(\.localID) == ["shell", "home-shell"])
        #expect(host.searchRows("RELEASE").map(\.localID) == ["release", "draft-email"])
        #expect(host.searchRows("QuIlL").map(\.localID) == ["quill-notes"])
        #expect(host.searchProjects("quill").map(\.id) == ["quill"])
        #expect(host.searchRows("DEMO-PC").isEmpty)
        var overview = try #require(host.overview)
        overview.sessions["shell"]?.status = WireValue(.idle)
        host.applyOverview(overview)
        #expect(host.activeRows.contains { $0.localID == "shell" })
    }
    @Test func activeKeepsIdleRowsThatRunAndStoppedRowsUntilRead() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        func active(_ id: String) -> Bool { host.activeRows.contains { $0.localID == id } }
        #expect(active("launchd") && active("spec"))
        #expect(!active("retry") && !active("old-shell"))
        var overview = try #require(host.overview)
        overview.sessions["retry"]?.unread = true
        host.applyOverview(overview)
        #expect(active("retry"))
        host.markRead("retry")
        #expect(!active("retry"))
        overview.sessions["retry"]?.unread = false
        overview.sessions["retry"]?.status = WireValue(.error)
        host.applyOverview(overview)
        #expect(active("retry"))
        overview.sessions["retry"]?.errorAcknowledged = true
        host.applyOverview(overview)
        #expect(!active("retry"))
    }
    @Test func activeSplitTabsCountEveryPaneButOnlyChatsForUnread() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        var overview = try #require(host.overview)
        func active() -> Bool { host.activeRows.contains { $0.node.id == "quill-index" } }
        overview.sessions["quill-index"]?.status = WireValue(.stopped)
        overview.sessions["quill-notes"]?.kind = WireValue(.shell)
        overview.sessions["quill-notes"]?.status = WireValue(.idle)
        host.applyOverview(overview)
        #expect(active())
        overview.sessions["quill-notes"]?.status = WireValue(.stopped)
        overview.sessions["quill-notes"]?.unread = true
        host.applyOverview(overview)
        #expect(!active())
        overview.sessions["quill-index"]?.unread = true
        host.applyOverview(overview)
        #expect(active())
    }
    @Test func activeMissionsFollowStatePhaseAndUnread() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        var overview = try #require(host.overview)
        func active() -> Bool { host.activeRows.contains { $0.localID == "701" } }
        let index = try #require(overview.missions.firstIndex { $0.id == "701" })
        overview.missions[index].linkedChat = nil
        let members = overview.missions[index].members.map(\.session)
        for id in members { overview.sessions[id]?.status = WireValue(.idle) }
        host.applyOverview(overview)
        #expect(active())
        for id in members { overview.sessions[id]?.status = WireValue(.stopped); overview.sessions[id]?.unread = true }
        host.applyOverview(overview)
        #expect(!active(), "a running mission with no live member drops its unread")
        overview.missions[index].state = WireValue(.stopped)
        host.applyOverview(overview)
        #expect(active())
        for id in members { host.markRead(id) }
        #expect(!active())
        overview.missions[index].asks = [.init(question: "q", from: "lead", prompt: "Ready?", choices: nil)]
        host.applyOverview(overview)
        #expect(active())
        overview.missions[index].asks = []
        for id in members { overview.sessions[id]?.unread = false }
        for (phase, expected) in [("failed", true), ("interrupted", true), ("needsYou", true), ("working", true), ("settled", false), ("ended", false), ("fromTheFuture", false)] {
            overview.missions[index].phase = try JSONDecoder().decode(WireValue<Companion.MissionPhase>.self, from: Data("\"\(phase)\"".utf8))
            host.applyOverview(overview)
            #expect(active() == expected, "\(phase)")
        }
    }
    @Test func activeShowsAChatAndItsLinkedMissionsTogether() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        var overview = try #require(host.overview)
        func active(_ id: String) -> Bool { host.activeRows.contains { $0.localID == id } }
        let index = try #require(overview.missions.firstIndex { $0.id == "701" })
        overview.missions[index].linkedChat = nil
        let members = overview.missions[index].members.map(\.session)
        overview.missions[index].state = WireValue(.stopped)
        overview.missions[index].phase = WireValue(.ended)
        for id in members { overview.sessions[id]?.status = WireValue(.stopped) }
        host.applyOverview(overview)
        #expect(!active("701"))
        overview.missions[index].linkedChat = .init(sessionId: "launchd", title: "Explain", archived: false, reports: true)
        host.applyOverview(overview)
        #expect(active("701"), "an ended mission stays beside its live chat")
        overview.missions[index].linkedChat?.archived = true
        host.applyOverview(overview)
        #expect(!active("701"))
        overview.missions[index].linkedChat = .init(sessionId: "retry", title: "Retry", archived: false, reports: true)
        host.applyOverview(overview)
        #expect(!active("701") && !active("retry"))
        overview.missions[index].phase = WireValue(.working)
        host.applyOverview(overview)
        #expect(active("701") && active("retry"), "a stopped chat stays beside its active mission")
    }
    @Test func newerHostFieldsDecodeAndOlderHostsOmitThem() throws {
        let json = #"{"id":"m","project":null,"title":"T","crew":"c","state":"running","pinned":false,"members":[],"asks":[],"shells":[],"linkedChat":{"sessionId":"s","title":"Chat","archived":false,"reports":true},"phase":"needsYou"}"#
        let mission = try JSONDecoder().decode(Companion.Mission.self, from: Data(json.utf8))
        #expect(mission.linkedChat == .init(sessionId: "s", title: "Chat", archived: false, reports: true))
        #expect(mission.phase?.effective == .needsYou)
        let push = try JSONDecoder().decode(Companion.StatusPush.self, from: Data(#"{"session":"s","status":"error","reason":null,"unread":false,"errorAcknowledged":true}"#.utf8))
        #expect(push.errorAcknowledged == true)
        var older = mission; older.linkedChat = nil; older.phase = nil; older.cwd = nil; older.checkout = nil
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(older)) as? [String: Any]
        #expect(encoded?["linkedChat"] == nil && encoded?["phase"] == nil && encoded?["cwd"] == nil && encoded?["checkout"] == nil)
    }
    @Test func menusAndSwipesFollowRowKindStateAndFeatures() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        let chat = try #require(host.sidebarRows.first { $0.localID == "shortcuts" })
        let mission = try #require(host.sidebarRows.first { $0.localID == "562" })
        let shell = try #require(host.sidebarRows.first { $0.localID == "old-shell" })
        #expect(host.actions(for: chat) == [.rename, .pin, .move, .fork, .stop, .archive])
        #expect(host.actions(for: mission) == [.rename, .pin, .move, .linkToChat, .stopAll, .archive])
        let linkedMission = try #require(host.sidebarRows.first { $0.localID == "701" })
        #expect(host.actions(for: linkedMission) == [.rename, .pin, .move, .linkToChat, .unlink, .stopAll, .archive])
        #expect(host.actions(for: shell) == [.rename, .pin, .move, .close])
        #expect(host.swipeActions(for: chat, leading: true) == [.pin])
        #expect(host.swipeActions(for: mission, leading: false) == [.stopAll, .archive])
        #expect(host.swipeActions(for: shell, leading: false) == [.close])
        let stopped = try #require(host.sidebarRows.first { $0.localID == "retry" })
        #expect(host.actions(for: stopped) == [.rename, .pin, .move, .fork, .resume, .archive])
        var stoppedOverview = try #require(host.overview)
        for member in host.mission("562")?.members ?? [] { stoppedOverview.sessions[member.session]?.status = WireValue(.stopped) }
        host.applyOverview(stoppedOverview)
        let stoppedMission = try #require(host.sidebarRows.first { $0.localID == "562" })
        #expect(host.actions(for: stoppedMission) == [.rename, .pin, .move, .linkToChat, .resume, .archive])
        #expect(host.swipeActions(for: stoppedMission, leading: false) == [.resume, .archive])
        let limited = try await self.host(features: ["rename", "move"])
        #expect(limited.actions(for: chat) == [.rename, .move])
        #expect(limited.swipeActions(for: chat, leading: false).isEmpty)
        await limited.stop()
        #expect(limited.actions(for: chat).isEmpty)
        let forkWithoutLayout = try await self.host(features: ["fork"])
        #expect(!forkWithoutLayout.actions(for: chat).contains(.fork))
        await forkWithoutLayout.stop()
    }
    @Test func moveSendsCompleteDestinationOrderWithRootProjectsAndPinnedExclusion() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        let row = try #require(host.sidebarRows.first { $0.localID == "release" })
        let order = host.moveOrder(for: row.node, project: nil)
        #expect(order.map(\.id) == ["runner", "runner-web", "quill", "social", "launchd", "home-shell", "retry", "release"])
        #expect(order.prefix(3).allSatisfy { $0.kind == .project })
        let pinned = try #require(host.sidebarRows.first { $0.localID == "shortcuts" })
        #expect(!host.moveOrder(for: pinned.node, project: nil).contains(pinned.node))
        await host.move(row.node, project: "quill")
        #expect(host.unpinnedItems("quill").map(\.head.localID) == ["quill-notes", "release"])
        await host.move(pinned.node, project: nil)
        #expect(host.pinnedItems.last?.head.project == nil)
        #expect(!host.unpinnedItems(nil).contains { $0.head.localID == "shortcuts" })
    }
    @Test func catalogAndEachStartReturnAnOpenableDestination() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        let catalog = try await host.loadCatalog()
        #expect(catalog.projects.count == 4 && catalog.runtimes.allSatisfy(\.available))
        for kind in NewSessionKind.allCases {
            let destination = try await host.start(.init(kind: kind, runtime: "claude", crew: "trio", goal: "Review the change\nThen report", project: "runner", folder: catalog.projects[0].path), grid: .init(columns: 43, rows: 27))
            switch destination {
            case .mission(let id):
                #expect(host.mission(id.local)?.title == "Review the change")
                #expect(host.mission(id.local)?.members.count == 3)
                #expect(host.sidebarRows.contains { $0.node == .init(kind: .mission, id: id.local) })
            case .terminal(let id):
                #expect(host.overview?.sessions[id.local]?.cwd == catalog.projects[0].path)
                if kind == .terminal {
                    let tab = try #require(host.shellTab(id.local))
                    #expect(tab.panes.sessionIDs == [id.local] && tab.shells.isEmpty)
                    #expect(host.supportsShell(.pin, session: id.local))
                    await host.actOnShell(.pin, session: id.local)
                    #expect(host.pinnedItems.contains { $0.head.localID == id.local })
                }
            default: Issue.record("Unexpected destination")
            }
        }
    }
    @Test func mockStartsStayUnplacedUntilAnExplicitLayout() async throws {
        let host = try await host()
        defer { Task { await host.stop() } }
        for kind in [NewSessionKind.chat, .terminal] {
            let result = try await host.connection.request { NewSessionDraft(kind: kind, runtime: "codex", project: "runner").request(id: $0, columns: 43, rows: 27) }
            let session = try result.decode(Companion.SessionResult.self).session
            let before = try await host.connection.request { .overview(.init(id: $0)) }.decode(Companion.Overview.self)
            #expect(before.sessions[session] == nil && !before.tabs.contains { $0.panes.sessionIDs.contains(session) })
            let placement = SessionPlacement(session: session, project: "runner")
            _ = try await host.connection.request { placement.request($0) }
            let tab = try #require(host.overview?.tabs.first { $0.id == placement.tab })
            #expect(host.overview?.sessions[session] != nil)
            #expect(tab.project == "runner" && tab.name.isEmpty && tab.panes.sessionIDs == [session] && tab.shells.isEmpty)
            _ = try await host.connection.request { placement.request($0) }
            #expect(host.overview?.tabs.filter { $0.id == placement.tab }.count == 1)
        }
    }
    @Test func newChatAndTerminalRequireLayoutWhileMissionDoesNot() async throws {
        let features = Set(["catalog", "startChat", "startShell", "startMission"])
        #expect(!NewSessionKind.chat.isSupported(by: features) && !NewSessionKind.terminal.isSupported(by: features))
        #expect(NewSessionKind.mission.isSupported(by: features))
        let host = try await host(features: Array(features))
        defer { Task { await host.stop() } }
        for kind in [NewSessionKind.chat, .terminal] {
            await #expect(throws: ServiceFailure.self) { try await host.start(.init(kind: kind), grid: .init(columns: 43, rows: 27)) }
        }
        let destination = try await host.start(.init(kind: .mission, crew: "trio", goal: "Mission without layout"), grid: .init(columns: 43, rows: 27))
        guard case .mission(let id) = destination else { Issue.record("Expected mission"); return }
        #expect(host.sidebarRows.contains { $0.node == .init(kind: .mission, id: id.local) })
    }
    @Test func placementUsesFreshClientULIDs() {
        let placements = (0..<20).map { _ in SessionPlacement(session: "s", project: nil) }
        let ids = placements.flatMap { [$0.tab, $0.pane] }
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression) != nil })
    }
    @Test func draftPreservesHostDefaultsAndDerivesTitleFromGoal() {
        var draft = NewSessionDraft(kind: .mission, crew: "crew", goal: "\n  First line\nsecond line  ")
        #expect(draft.missionTitle == "First line" && draft.canStart)
        draft.title = " Explicit title "
        #expect(draft.missionTitle == "Explicit title")
        draft.title = ""; draft.goal = "  \n "
        #expect(!draft.canStart)
        let chat = NewSessionDraft(kind: .chat, runtime: "codex", role: "coder", project: "runner", folder: "/work")
        guard case .startChat(let request) = chat.request(id: 42, columns: 45, rows: 29) else { Issue.record("Expected start chat"); return }
        #expect(request.role == "coder" && request.runtime == nil && request.model == nil && request.effort == nil && request.speed == nil)
        #expect(request.cols == 45 && request.rows == 29 && request.project == "runner" && request.cwd == "/work")
    }
    @Test func openComputerDefaultsPersistsAndShowInSessionsRevealsIt() async throws {
        let suite = "SidebarTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        #expect(store.openSessionsHost == id)
        let pc = MockData.pc
        store.path = [.settings, .settingsPage(.computers), .host(pc)]
        store.showSessions(for: pc)
        #expect(store.openSessionsHost == pc && store.path.isEmpty, "Show in Sessions pops to Sessions")
        #expect(defaults.string(forKey: "sessionsComputer.v1") == pc.rawValue)
        let restored = try await MockAccount.sample(defaults: defaults)
        defer { restored.finish() }
        #expect(restored.hosts.openSessionsHost == pc)
        store.selectSessionsHost(id)
        for _ in 0..<200 where store.computer(id)?.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        await store.computer(id)?.stop()
        #expect(store.openSessionsHost == id)
        #expect(store.computer(id)?.sidebarRows.isEmpty == false)
    }
    @Test func needsYouLeavesOutStoppedRowsEvenWhenUnread() async throws {
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        #expect(store.needsYouCount(id) == 3)
        for host in store.computers {
            if let value = host.overview {
                var overview = value
                for id in overview.sessions.keys { overview.sessions[id]?.status = WireValue(.stopped); overview.sessions[id]?.unread = true; overview.sessions[id]?.reason = nil }
                for index in overview.missions.indices { overview.missions[index].asks = [] }
                host.applyOverview(overview)
            }
        }
        #expect(store.hosts.allSatisfy { store.needsYouCount($0.id) == 0 })
        #expect(store.computerStatus(id) == "Online")
    }

    @Test func rowLocationResolvesAllWorktreeSplitMissingPlainUnfiledWindowsAndFallbackCases() {
        let home = "/home/j"
        let mainCheckout = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.main),
            managed: false,
            branch: "feat/switched-main",
            commit: "a41e0c2"
        ))
        let linkedCheckout = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner/.worktrees/feat-887",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/887",
            commit: "b2c3d4e"
        ))
        let outsideCheckout = Companion.Checkout.git(.init(
            top: "/home/j/.codex/worktrees/ab12/runner",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: false,
            branch: "fix/outside",
            commit: "1122334"
        ))
        let detachedCheckout = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner/.worktrees/exp",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: nil,
            commit: "c0ffee9"
        ))
        let detachedNoCommit = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner/.worktrees/exp2",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: "",
            commit: ""
        ))

        func single(_ checkout: Companion.Checkout?, cwd: String?, project: String? = "Runner", home: String? = home, online: Bool = true) -> RowLocation {
            RowLocation.resolve(projectName: project, panes: [.init(cwd: cwd, checkout: checkout)], home: home, online: online)
        }

        // Main checkout, even on a non-default branch and deep in a subfolder: single-line in Projects, no subfolder in Active.
        let mainLoc = single(mainCheckout, cwd: "/home/j/repos/runner/crates/app")
        #expect(mainLoc == RowLocation(projectsLine: nil, activeLine: "Runner", activeMissing: nil, kind: .folder))
        #expect(mainLoc.kind.iconName == "FolderClosed" && !mainLoc.kind.isWarning)

        // Unfiled main checkout in a subfolder shows compact top, never subfolder cwd.
        let unfiledMain = single(mainCheckout, cwd: "/home/j/repos/runner/crates/app", project: nil)
        #expect(unfiledMain == RowLocation(projectsLine: nil, activeLine: "~/repos/runner", activeMissing: nil, kind: .folder))

        // Runner-managed and external linked worktrees (including subfolders).
        let linkedLoc = single(linkedCheckout, cwd: "/home/j/repos/runner/.worktrees/feat-887/crates/runner-app")
        #expect(linkedLoc == RowLocation(projectsLine: "feat/887", activeLine: "Runner › feat/887", activeMissing: nil, kind: .branch))
        #expect(linkedLoc.kind.iconName == "GitBranch" && !linkedLoc.kind.isWarning)

        let outsideLoc = single(outsideCheckout, cwd: "/home/j/.codex/worktrees/ab12/runner/src")
        #expect(outsideLoc == RowLocation(projectsLine: "fix/outside", activeLine: "Runner › fix/outside", activeMissing: nil, kind: .branch))

        // Unfiled linked worktree compacts mainCheckout.
        let unfiledLinked = single(linkedCheckout, cwd: "/home/j/repos/runner/.worktrees/feat-887", project: nil)
        #expect(unfiledLinked == RowLocation(projectsLine: "feat/887", activeLine: "~/repos/runner › feat/887", activeMissing: nil, kind: .branch))

        // Detached HEAD with commit and fallback to "HEAD".
        let detachedLoc = single(detachedCheckout, cwd: "/home/j/repos/runner/.worktrees/exp")
        #expect(detachedLoc == RowLocation(projectsLine: "c0ffee9", activeLine: "Runner › c0ffee9", activeMissing: nil, kind: .detachedCommit))
        #expect(detachedLoc.kind.iconName == "GitCommitHorizontal")

        let detachedHeadLoc = single(detachedNoCommit, cwd: "/home/j/repos/runner/.worktrees/exp2")
        #expect(detachedHeadLoc == RowLocation(projectsLine: "HEAD", activeLine: "Runner › HEAD", activeMissing: nil, kind: .detachedCommit))

        // Shared split tab collapses to single checkout even with subfolder and trailing slash differences.
        let linkedTrailing = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner/.worktrees/feat-887/",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/887"
        ))
        let sharedSplit = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: "/home/j/repos/runner/.worktrees/feat-887", checkout: linkedCheckout),
                .init(cwd: "/home/j/repos/runner/.worktrees/feat-887/crates/app", checkout: linkedTrailing)
            ],
            home: home,
            online: true
        )
        #expect(sharedSplit == RowLocation(projectsLine: "feat/887", activeLine: "Runner › feat/887", activeMissing: nil, kind: .branch))

        // Multi-checkout split tabs: git+git (project), git+git (unfiled shared main), git+git (unfiled different repos), git+plain, and plain+plain.
        let mixedGit = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: "/home/j/repos/runner", checkout: mainCheckout),
                .init(cwd: "/home/j/repos/runner/.worktrees/feat-887", checkout: linkedCheckout)
            ],
            home: home,
            online: true
        )
        #expect(mixedGit == RowLocation(projectsLine: "2 checkouts", activeLine: "Runner › 2 checkouts", activeMissing: nil, kind: .multipleCheckouts))
        #expect(mixedGit.kind.iconName == "Layers" && !mixedGit.kind.isWarning)

        let unfiledSharedMainSplit = RowLocation.resolve(
            projectName: nil,
            panes: [
                .init(cwd: "/home/j/repos/runner", checkout: mainCheckout),
                .init(cwd: "/home/j/repos/runner/.worktrees/feat-887", checkout: linkedCheckout)
            ],
            home: home,
            online: true
        )
        #expect(unfiledSharedMainSplit == RowLocation(projectsLine: "2 checkouts", activeLine: "~/repos/runner › 2 checkouts", activeMissing: nil, kind: .multipleCheckouts))

        let otherRepoCheckout = Companion.Checkout.git(.init(
            top: "/home/j/repos/quill",
            mainCheckout: "/home/j/repos/quill",
            kind: WireValue(.main),
            managed: false,
            branch: "main"
        ))
        let unfiledDifferentReposSplit = RowLocation.resolve(
            projectName: nil,
            panes: [
                .init(cwd: "/home/j/repos/runner/.worktrees/feat-887", checkout: linkedCheckout),
                .init(cwd: "/home/j/repos/quill", checkout: otherRepoCheckout)
            ],
            home: home,
            online: true
        )
        #expect(unfiledDifferentReposSplit == RowLocation(projectsLine: "2 checkouts", activeLine: "2 checkouts", activeMissing: nil, kind: .multipleCheckouts))

        let gitPlusPlain = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: "/home/j/repos/runner", checkout: mainCheckout),
                .init(cwd: "/tmp/scratch", checkout: .plain(missing: false))
            ],
            home: home,
            online: true
        )
        #expect(gitPlusPlain == RowLocation(projectsLine: "2 checkouts", activeLine: "Runner › 2 checkouts", activeMissing: nil, kind: .multipleCheckouts))

        let plainPlusPlain = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: "/tmp/a", checkout: .plain(missing: false)),
                .init(cwd: "/tmp/b", checkout: .plain(missing: false))
            ],
            home: home,
            online: true
        )
        #expect(plainPlusPlain == RowLocation(projectsLine: nil, activeLine: "Runner", activeMissing: nil, kind: .folder))

        // Missing worktrees: surviving branch, gone top-leaf fallback, cwd-leaf fallback, empty fallback, unfiled, and missing main.
        let missingSurviving = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner/.worktrees/feat-missing",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/missing",
            missing: true,
            missingBranch: WireValue(.surviving)
        ))
        let missingSurvivingLoc = single(missingSurviving, cwd: "/home/j/repos/runner/.worktrees/feat-missing")
        #expect(missingSurvivingLoc == RowLocation(
            projectsLine: "missing · feat/missing",
            activeLine: "Runner › missing · feat/missing",
            activeMissing: .init(prefix: "Runner", label: "feat/missing"),
            kind: .missingWorktree
        ))
        #expect(missingSurvivingLoc.kind.iconName == "StatusTriangleAlert" && missingSurvivingLoc.kind.isWarning)

        let missingGone = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner/.worktrees/feat-gone",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: nil,
            missing: true,
            missingBranch: WireValue(.gone)
        ))
        #expect(single(missingGone, cwd: "/home/j/repos/runner/.worktrees/feat-gone") == RowLocation(
            projectsLine: "missing · feat-gone",
            activeLine: "Runner › missing · feat-gone",
            activeMissing: .init(prefix: "Runner", label: "feat-gone"),
            kind: .missingWorktree
        ))

        let missingRootTop = Companion.Checkout.git(.init(
            top: "/",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.linked),
            managed: true,
            branch: nil,
            missing: true
        ))
        #expect(single(missingRootTop, cwd: "/tmp/orphaned-wt", project: nil) == RowLocation(
            projectsLine: "missing · orphaned-wt",
            activeLine: "~/repos/runner › missing · orphaned-wt",
            activeMissing: .init(prefix: "~/repos/runner", label: "orphaned-wt"),
            kind: .missingWorktree
        ))
        #expect(single(missingRootTop, cwd: nil, project: "Runner") == RowLocation(
            projectsLine: "missing · ",
            activeLine: "Runner › missing · ",
            activeMissing: .init(prefix: "Runner", label: ""),
            kind: .missingWorktree
        ))

        let missingMain = Companion.Checkout.git(.init(
            top: "/home/j/repos/runner",
            mainCheckout: "/home/j/repos/runner",
            kind: WireValue(.main),
            managed: false,
            branch: "main",
            missing: true
        ))
        #expect(single(missingMain, cwd: "/home/j/repos/runner").kind == .missingWorktree)

        // Plain non-git folder (project vs unfiled).
        #expect(single(.plain(missing: false), cwd: "/home/j/notes/sub", project: "Notes") == RowLocation(
            projectsLine: nil, activeLine: "Notes", activeMissing: nil, kind: .folder
        ))
        #expect(single(.plain(missing: false), cwd: "/home/j/notes/sub", project: nil) == RowLocation(
            projectsLine: nil, activeLine: "~/notes/sub", activeMissing: nil, kind: .folder
        ))

        // Offline, pre-0.20 (nil checkout), and unknown checkout status all fall back cleanly.
        #expect(single(linkedCheckout, cwd: "/home/j/repos/runner/.worktrees/feat-887", online: false) == RowLocation(
            projectsLine: nil, activeLine: "Runner", activeMissing: nil, kind: .folder
        ))
        #expect(single(linkedCheckout, cwd: "/home/j/repos/runner/.worktrees/feat-887", project: nil, online: false) == RowLocation(
            projectsLine: nil, activeLine: "~/repos/runner/.worktrees/feat-887", activeMissing: nil, kind: .folder
        ))
        #expect(single(nil, cwd: "/home/j/repos/runner/crates/app") == RowLocation(
            projectsLine: nil, activeLine: "Runner", activeMissing: nil, kind: .folder
        ))
        #expect(single(.unknown(.object(["status": .string("future")])), cwd: "/home/j/repos/runner/crates/app") == RowLocation(
            projectsLine: nil, activeLine: "Runner", activeMissing: nil, kind: .folder
        ))

        // Windows path normalization: shared checkouts across case/slash/verbatim variants, leaf fallback, and unfiled compaction.
        let winLinkedA = Companion.Checkout.git(.init(
            top: #"C:\Users\dev\repo\.worktrees\feat-win"#,
            mainCheckout: #"C:\Users\dev\repo"#,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/win"
        ))
        let winLinkedB = Companion.Checkout.git(.init(
            top: #"\\?\c:\users\DEV\repo\.worktrees\feat-win\"#,
            mainCheckout: "c:/users/dev/repo",
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/win"
        ))
        let winShared = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: #"C:\Users\dev\repo\.worktrees\feat-win\crates\app"#, checkout: winLinkedA),
                .init(cwd: #"C:\Users\dev\repo\.worktrees\feat-win"#, checkout: winLinkedB)
            ],
            home: #"C:\Users\dev"#,
            online: true
        )
        #expect(winShared == RowLocation(projectsLine: "feat/win", activeLine: "Runner › feat/win", activeMissing: nil, kind: .branch))

        let winUnfiled = single(winLinkedA, cwd: #"C:\Users\dev\repo\.worktrees\feat-win"#, project: nil, home: #"C:\Users\dev"#)
        #expect(winUnfiled == RowLocation(projectsLine: "feat/win", activeLine: #"~\repo › feat/win"#, activeMissing: nil, kind: .branch))

        let winMissing = Companion.Checkout.git(.init(
            top: #"C:\Users\dev\repo\.worktrees\feat-win"#,
            mainCheckout: #"C:\Users\dev\repo"#,
            kind: WireValue(.linked),
            managed: true,
            branch: nil,
            missing: true,
            missingBranch: WireValue(.gone)
        ))
        #expect(single(winMissing, cwd: #"C:\Users\dev\repo\.worktrees\feat-win"#, home: nil) == RowLocation(
            projectsLine: "missing · feat-win",
            activeLine: "Runner › missing · feat-win",
            activeMissing: .init(prefix: "Runner", label: "feat-win"),
            kind: .missingWorktree
        ))

        // Windows UNC backslash and forward-slash spellings collapse in the same split and preserve shared-main prefix,
        // while POSIX paths remain case-sensitive.
        let uncBackslashLinked = Companion.Checkout.git(.init(
            top: #"\\Server\Share\Repo\.worktrees\feat-unc"#,
            mainCheckout: #"\\Server\Share\Repo"#,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/unc"
        ))
        let uncSlashLinked = Companion.Checkout.git(.init(
            top: "//server/share/repo/.worktrees/feat-unc/",
            mainCheckout: "//Server/Share/Repo",
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/unc"
        ))
        let uncShared = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: #"\\Server\Share\Repo\.worktrees\feat-unc"#, checkout: uncBackslashLinked),
                .init(cwd: "//server/share/repo/.worktrees/feat-unc/sub", checkout: uncSlashLinked)
            ],
            home: nil,
            online: true
        )
        #expect(uncShared == RowLocation(projectsLine: "feat/unc", activeLine: "Runner › feat/unc", activeMissing: nil, kind: .branch))

        let uncMain = Companion.Checkout.git(.init(
            top: #"\\Server\Share\Repo"#,
            mainCheckout: #"\\Server\Share\Repo"#,
            kind: WireValue(.main),
            managed: false,
            branch: "main"
        ))
        let uncUnfiledMixed = RowLocation.resolve(
            projectName: nil,
            panes: [
                .init(cwd: #"\\Server\Share\Repo"#, checkout: uncMain),
                .init(cwd: "//server/share/repo/.worktrees/feat-unc", checkout: uncSlashLinked)
            ],
            home: nil,
            online: true
        )
        #expect(uncUnfiledMixed == RowLocation(
            projectsLine: "2 checkouts",
            activeLine: #"\\Server\Share\Repo › 2 checkouts"#,
            activeMissing: nil,
            kind: .multipleCheckouts
        ))

        let posixUpper = Companion.Checkout.git(.init(
            top: "/Users/Dev/Repo",
            mainCheckout: "/Users/Dev/Repo",
            kind: WireValue(.main),
            managed: false,
            branch: "main"
        ))
        let posixLower = Companion.Checkout.git(.init(
            top: "/Users/dev/repo",
            mainCheckout: "/Users/dev/repo",
            kind: WireValue(.main),
            managed: false,
            branch: "main"
        ))
        let posixCaseSplit = RowLocation.resolve(
            projectName: "Runner",
            panes: [
                .init(cwd: "/Users/Dev/Repo", checkout: posixUpper),
                .init(cwd: "/Users/dev/repo", checkout: posixLower)
            ],
            home: nil,
            online: true
        )
        #expect(posixCaseSplit == RowLocation(projectsLine: "2 checkouts", activeLine: "Runner › 2 checkouts", activeMissing: nil, kind: .multipleCheckouts))
    }

    @Test func hostStoreLocationsCoverMissionsSplitsPinnedLinkedGroupsSearchAndOfflineTransitions() async throws {
        let runner = "/Users/demo/repos/runner"
        let mainGit = Companion.Checkout.git(.init(
            top: runner,
            mainCheckout: runner,
            kind: WireValue(.main),
            managed: false,
            branch: "main",
            commit: "1111111"
        ))
        let linkedChatGit = Companion.Checkout.git(.init(
            top: "\(runner)/.worktrees/feat-85",
            mainCheckout: runner,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/85",
            commit: "2222222"
        ))
        let linkedMissionGit = Companion.Checkout.git(.init(
            top: "\(runner)/.worktrees/feat-701",
            mainCheckout: runner,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/701",
            commit: "3333333"
        ))
        let linkedLeadFallbackGit = Companion.Checkout.git(.init(
            top: "\(runner)/.worktrees/feat-562",
            mainCheckout: runner,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/562",
            commit: "4444444"
        ))
        let drawerOtherGit = Companion.Checkout.git(.init(
            top: "\(runner)/.worktrees/drawer-branch",
            mainCheckout: runner,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/drawer"
        ))

        var overview = MockData.overview(for: id)
        overview.sessions["shortcuts"]?.checkout = linkedChatGit
        overview.sessions["spec"]?.checkout = mainGit
        overview.sessions["release"]?.checkout = mainGit
        overview.sessions["quill-index"]?.checkout = mainGit
        overview.sessions["quill-notes"]?.checkout = linkedChatGit
        // Drawer shell on a single-pane tab must not turn it into "2 checkouts".
        let shortcutsTabIdx = try #require(overview.tabs.firstIndex { $0.id == "shortcuts" })
        overview.tabs[shortcutsTabIdx].shells = ["drawer-shell"]
        overview.sessions["drawer-shell"] = MockData.session("zsh", kind: .shell, cwd: "\(runner)/.worktrees/drawer-branch", checkout: drawerOtherGit)

        // Mission 701 (linked to chat "spec") carries mission.cwd + mission.checkout directly.
        let m701Idx = try #require(overview.missions.firstIndex { $0.id == "701" })
        overview.missions[m701Idx].cwd = "\(runner)/.worktrees/feat-701"
        overview.missions[m701Idx].checkout = linkedMissionGit

        // Mission 562 (pinned) has no mission.checkout yet -> falls back to lead member session checkout.
        let m562Idx = try #require(overview.missions.firstIndex { $0.id == "562" })
        overview.missions[m562Idx].cwd = nil
        overview.missions[m562Idx].checkout = nil
        overview.sessions["562-lead"]?.checkout = linkedLeadFallbackGit

        // Mission 697 has no mission.checkout and lead session missing -> falls back to first available member session.
        let m697Idx = try #require(overview.missions.firstIndex { $0.id == "697" })
        overview.missions[m697Idx].cwd = nil
        overview.missions[m697Idx].checkout = nil
        overview.sessions.removeValue(forKey: "697-lead")
        overview.sessions["697-coder"]?.checkout = linkedChatGit

        let connection = MockConnection(overview: overview)
        let host = HostStore(computer: .init(id: id.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.state != .connected || host.overview == nil { try await Task.sleep(for: .milliseconds(5)) }

        func loc(_ localID: String) throws -> RowLocation {
            let row = try #require(host.sidebarItems.flatMap(\.rows).first { $0.localID == localID })
            return host.location(of: row)
        }

        // Pinned chat in linked worktree (ignoring drawer shell).
        let pinnedChat = try #require(host.pinnedItems.first { $0.head.localID == "shortcuts" }?.head)
        #expect(host.location(of: pinnedChat) == RowLocation(projectsLine: "feat/85", activeLine: "runner › feat/85", activeMissing: nil, kind: .branch))

        // Pinned mission using lead member checkout fallback.
        let pinnedMission = try #require(host.pinnedItems.first { $0.head.localID == "562" }?.head)
        #expect(host.location(of: pinnedMission) == RowLocation(projectsLine: "feat/562", activeLine: "runner › feat/562", activeMissing: nil, kind: .branch))

        // Mission with missing lead falls back to first available member session.
        #expect(try loc("697") == RowLocation(projectsLine: "feat/85", activeLine: "runner › feat/85", activeMissing: nil, kind: .branch))

        // Linked group: head chat in main subfolder stays single-line in Projects & drops subfolder in Active; linked mission shows its own linked worktree.
        let specGroup = try #require(host.sidebarItems.first { $0.head.localID == "spec" })
        #expect(host.location(of: specGroup.head) == RowLocation(projectsLine: nil, activeLine: "runner", activeMissing: nil, kind: .folder))
        let linkedMission = try #require(specGroup.linked.first { $0.localID == "701" })
        #expect(host.location(of: linkedMission) == RowLocation(projectsLine: "feat/701", activeLine: "runner › feat/701", activeMissing: nil, kind: .branch))

        // Multi-checkout split tab ("quill-index" main + "quill-notes" linked) -> "2 checkouts".
        let splitRow = try #require(host.sidebarRows.first { $0.node.id == "quill-index" })
        #expect(host.location(of: splitRow) == RowLocation(projectsLine: "2 checkouts", activeLine: "quill › 2 checkouts", activeMissing: nil, kind: .multipleCheckouts))

        // Search results resolve the exact same checkout location as Projects rows.
        let searchHit = try #require(host.searchRows("shortcuts").first)
        #expect(host.location(of: searchHit) == RowLocation(projectsLine: "feat/85", activeLine: "runner › feat/85", activeMissing: nil, kind: .branch))

        // Live overview update (quiet git switch) updates both the pushed overview and MockConnection.overview.
        await connection.update { live in
            live.sessions["shortcuts"]?.checkout = Companion.Checkout.git(.init(
                top: "\(runner)/.worktrees/feat-85",
                mainCheckout: runner,
                kind: WireValue(.linked),
                managed: true,
                branch: "feat/85-renamed"
            ))
        }
        #expect(try loc("shortcuts").projectsLine == "feat/85-renamed")

        // Reconnecting and offline transitions hide stale branches and fall back to folder/project.
        await connection.state(.reconnecting)
        for _ in 0..<200 where host.state == .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try loc("shortcuts") == RowLocation(projectsLine: nil, activeLine: "runner", activeMissing: nil, kind: .folder))
        #expect(try loc("701") == RowLocation(projectsLine: nil, activeLine: "runner", activeMissing: nil, kind: .folder))
        #expect(try loc("quill-notes") == RowLocation(projectsLine: nil, activeLine: "quill", activeMissing: nil, kind: .folder))

        await connection.state(.offline)
        for _ in 0..<200 where host.state != .offline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try loc("shortcuts") == RowLocation(projectsLine: nil, activeLine: "runner", activeMissing: nil, kind: .folder))

        // Returning to connected triggers refreshOverview(); wait for that refresh to apply before checking the restored branch.
        var reconnectOverviewApplied = false
        host.onOverviewApplied = { _ in reconnectOverviewApplied = true }
        let overviewRequestsBeforeReconnect = await connection.messages.filter { $0.requestName == "overview" }.count
        await connection.state(.connected)
        for _ in 0..<200 {
            let overviewRequests = await connection.messages.filter { $0.requestName == "overview" }.count
            if host.state == .connected && reconnectOverviewApplied && overviewRequests > overviewRequestsBeforeReconnect {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(reconnectOverviewApplied)
        #expect(await connection.messages.filter { $0.requestName == "overview" }.count > overviewRequestsBeforeReconnect)
        #expect(try loc("shortcuts").projectsLine == "feat/85-renamed")
    }

    @Test func sidebarSessionRowGeometryWarningTintAndSubtitleContractMatchSpec() async throws {
        let account = try await MockAccount([
            .init(id: id, name: "Mac", overview: MockData.overview(for: id))
        ]) { computer in
            MockConnection(overview: computer.overview, features: computer.features, scripted: true)
        }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(id))
        let chatRow = try #require(host.sidebarRows.first { $0.localID == "spec" })
        let missionRow = try #require(host.sidebarRows.first { $0.localID == "701" })

        let mainLoc = RowLocation(projectsLine: nil, activeLine: "runner", activeMissing: nil, kind: .folder)
        let linkedLoc = RowLocation(
            projectsLine: "feat/85-very-long-worktree-branch-name-for-truncation-check",
            activeLine: "runner › feat/85-very-long-worktree-branch-name-for-truncation-check",
            activeMissing: nil,
            kind: .branch
        )
        let longPrefix = "very-long-project-name-for-narrow-width-check"
        let longBranch = "feat/very-long-removed-worktree-branch-name-that-truncates"
        let missingLoc = RowLocation(
            projectsLine: "missing · \(longBranch)",
            activeLine: "\(longPrefix) › missing · \(longBranch)",
            activeMissing: .init(prefix: longPrefix, label: longBranch),
            kind: .missingWorktree
        )
        let emptyMissingLoc = RowLocation(
            projectsLine: "missing · ",
            activeLine: "missing · ",
            activeMissing: .init(prefix: "", label: ""),
            kind: .missingWorktree
        )

        // Full untruncated subtitle text contract (also used as VoiceOver accessibilityLabel on the subtitle).
        #expect(mainLoc.subtitleText(active: false) == nil)
        #expect(mainLoc.subtitleText(active: true) == "runner")
        #expect(RowLocation.empty.subtitleText(active: true) == nil)
        #expect(linkedLoc.subtitleText(active: false) == "feat/85-very-long-worktree-branch-name-for-truncation-check")
        #expect(linkedLoc.subtitleText(active: true) == "runner › feat/85-very-long-worktree-branch-name-for-truncation-check")
        #expect(missingLoc.subtitleText(active: false) == "missing · \(longBranch)")
        #expect(missingLoc.subtitleText(active: true) == "\(longPrefix) › missing · \(longBranch)")
        #expect(emptyMissingLoc.subtitleText(active: false) == "missing · ")
        #expect(emptyMissingLoc.subtitleText(active: true) == "missing · ")

        func measureHeight(_ view: some View, width: CGFloat = 393) -> CGFloat {
            let hc = UIHostingController(rootView: view.environment(store).environment(\.uiTextSize, .default))
            return hc.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height
        }

        // Projects main checkout stays single-line (52 pt); linked worktree grows to two-line (>= 60 pt); single-line linked mission is 48 pt.
        let singleHeight = measureHeight(SidebarSessionRow(row: chatRow, host: host, grid: nil, location: mainLoc, active: false, open: {}, started: { _ in }))
        let twoLineHeight = measureHeight(SidebarSessionRow(row: chatRow, host: host, grid: nil, location: linkedLoc, active: false, open: {}, started: { _ in }))
        let linkedMissionSingleHeight = measureHeight(SidebarSessionRow(row: missionRow, host: host, grid: nil, link: .last, location: mainLoc, active: false, open: {}, started: { _ in }))
        let linkedMissionTwoLineHeight = measureHeight(SidebarSessionRow(row: missionRow, host: host, grid: nil, link: .last, location: linkedLoc, active: false, open: {}, started: { _ in }))
        let activeMissingHeight = measureHeight(SidebarSessionRow(row: chatRow, host: host, grid: nil, location: missingLoc, active: true, open: {}, started: { _ in }), width: 320)

        #expect(abs(singleHeight - 52) <= 2)
        #expect(twoLineHeight >= 60 && twoLineHeight > singleHeight)
        #expect(abs(linkedMissionSingleHeight - 48) <= 2)
        #expect(linkedMissionTwoLineHeight >= 60 && linkedMissionTwoLineHeight > linkedMissionSingleHeight)
        // Single-line tail-truncated subtitle keeps active missing row compact on narrow 320 pt width (no multi-line wrap).
        #expect(activeMissingHeight >= 60 && activeMissingHeight < 85)

        // Render pixels to confirm missing worktree subtitle draws warning amber while linked branch subtitle stays muted,
        // and that Active-only linked-head styling is decoupled from subtitle presence.
        func renderedBytes(_ view: some View, width: CGFloat = 320, height: CGFloat = 64) throws -> [UInt8] {
            Palette.apply(.runner)
            let renderer = ImageRenderer(
                content: view
                    .frame(width: width, height: height)
                    .background(Palette.background)
                    .environment(store)
                    .environment(\.colorScheme, .dark)
                    .environment(\.uiTextSize, .default)
                    .environment(\.dynamicTypeSize, .large)
            )
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let ctx = try #require(CGContext(
                    data: buffer.baseAddress,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ))
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return bytes
        }

        func countAmberPixels(in bytes: [UInt8], width: Int, xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var count = 0
            for y in yRange {
                for x in xRange {
                    let i = (y * width + x) * 4
                    let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
                    // Dark Runner Palette.warning is #FFB020: strong red/amber channel separation over blue.
                    if r > 150 && g > 100 && b < 80 && (r - b) > 100 {
                        count += 1
                    }
                }
            }
            return count
        }

        let linkedBytes = try renderedBytes(SidebarSessionRow(row: chatRow, host: host, grid: nil, location: linkedLoc, active: false, open: {}, started: { _ in }))
        let missingBytes = try renderedBytes(SidebarSessionRow(row: chatRow, host: host, grid: nil, location: missingLoc, active: true, open: {}, started: { _ in }))
        #expect(countAmberPixels(in: linkedBytes, width: 320, xRange: 40..<280, yRange: 34..<64) == 0)
        #expect(countAmberPixels(in: missingBytes, width: 320, xRange: 40..<280, yRange: 34..<64) > 20)

        func regionPixels(in bytes: [UInt8], width: Int, xRange: Range<Int>, yRange: Range<Int>) -> [UInt8] {
            var slice: [UInt8] = []
            slice.reserveCapacity(xRange.count * yRange.count * 4)
            for y in yRange {
                let rowStart = (y * width + xRange.lowerBound) * 4
                let rowEnd = (y * width + xRange.upperBound) * 4
                slice.append(contentsOf: bytes[rowStart..<rowEnd])
            }
            return slice
        }

        // Use identical subtitle text for Projects (active: false) and Active (active: true) so title and status-glyph
        // region differences isolate Active-only linked-head semibold title and .large status glyph from subtitle presence.
        let sameSubtitleLoc = RowLocation(
            projectsLine: "feat/same-subtitle",
            activeLine: "feat/same-subtitle",
            activeMissing: nil,
            kind: .branch
        )
        let projectsHeadBytes = try renderedBytes(SidebarSessionRow(row: chatRow, host: host, grid: nil, link: .head, location: sameSubtitleLoc, active: false, open: {}, started: { _ in }))
        let activeHeadBytes = try renderedBytes(SidebarSessionRow(row: chatRow, host: host, grid: nil, link: .head, location: sameSubtitleLoc, active: true, open: {}, started: { _ in }))
        #expect(regionPixels(in: projectsHeadBytes, width: 320, xRange: 40..<260, yRange: 34..<64) == regionPixels(in: activeHeadBytes, width: 320, xRange: 40..<260, yRange: 34..<64), "identical subtitle region")
        #expect(regionPixels(in: projectsHeadBytes, width: 320, xRange: 40..<260, yRange: 0..<32) != regionPixels(in: activeHeadBytes, width: 320, xRange: 40..<260, yRange: 0..<32), "linked head semibold title is Active-only")
        #expect(regionPixels(in: projectsHeadBytes, width: 320, xRange: 280..<320, yRange: 0..<64) != regionPixels(in: activeHeadBytes, width: 320, xRange: 280..<320, yRange: 0..<64), "large status glyph is Active-only")

        // On a non-head row with the same subtitle, title stays regular weight in both views while only the trailing status glyph scales up in Active.
        let projectsPlainBytes = try renderedBytes(SidebarSessionRow(row: chatRow, host: host, grid: nil, link: nil, location: sameSubtitleLoc, active: false, open: {}, started: { _ in }))
        let activePlainBytes = try renderedBytes(SidebarSessionRow(row: chatRow, host: host, grid: nil, link: nil, location: sameSubtitleLoc, active: true, open: {}, started: { _ in }))
        #expect(regionPixels(in: projectsPlainBytes, width: 320, xRange: 40..<260, yRange: 0..<32) == regionPixels(in: activePlainBytes, width: 320, xRange: 40..<260, yRange: 0..<32), "non-head title weight stays unchanged")
        #expect(regionPixels(in: projectsPlainBytes, width: 320, xRange: 280..<320, yRange: 0..<64) != regionPixels(in: activePlainBytes, width: 320, xRange: 280..<320, yRange: 0..<64), "non-head status glyph still scales in Active")
    }
}

@MainActor struct SidebarDispatchTests {
    @Test func moveDispatchesTheDestinationOrderAndStartsReturnIdentifiersBeforeOverview() async throws {
        let connection = MockConnection(overview: MockData.overview(for: MockData.mac), scripted: true)
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let row = try #require(host.sidebarRows.first { $0.localID == "release" })
        await host.move(row.node, project: nil)
        guard case .move(let request) = await connection.messages.last else { Issue.record("Expected move"); return }
        #expect(request.target == .init(kind: .tab, id: "release") && request.project == nil)
        #expect(request.order.map(\.id) == ["runner", "runner-web", "quill", "social", "launchd", "home-shell", "retry", "release"])
        let result = try await host.start(.init(kind: .chat, runtime: "codex", project: "runner", folder: "/work"), grid: .init(columns: 44, rows: 28))
        #expect(result == .terminal(.init(host: .init(rawValue: "host"), local: "not-in-overview-yet")))
        #expect(host.overview?.sessions["not-in-overview-yet"] == nil)
        let messages = await connection.messages
        guard case .startChat(let start) = messages[messages.count - 2], case .layout(let layout) = messages.last else { Issue.record("Expected startChat then layout"); return }
        #expect(start.cols == 44 && start.rows == 28 && start.effort == nil && start.speed == nil)
        #expect(layout.target.kind == .tab && layout.project == "runner" && layout.name.isEmpty && layout.shells.isEmpty)
        #expect(layout.panes.overviewPane.sessionIDs == ["not-in-overview-yet"])
        #expect(layout.target.id.count == 26)
        await host.actOnTab(.rename, tab: "shortcuts", name: "Split title")
        guard case .rename(let rename) = await connection.messages.last else { Issue.record("Expected tab rename"); return }
        #expect(rename.target == .init(kind: .tab, id: "shortcuts") && rename.name == "Split title")
        await host.actOnTab(.pin, tab: "shortcuts")
        guard case .pin(let pin) = await connection.messages.last else { Issue.record("Expected tab pin"); return }
        #expect(pin.target == rename.target && !pin.pinned)
        _ = await host.actOnChat(.archive, session: "release")
        guard case .archive(let archive) = await connection.messages.last else { Issue.record("Expected session archive"); return }
        #expect(archive.target == .init(kind: .session, id: "release"))
        await connection.setFailure(.init(code: "failed", message: "Choose another folder."))
        await #expect(throws: ServiceFailure.self) { try await host.start(.init(kind: .terminal), grid: .init(columns: 44, rows: 28)) }
        #expect(!host.starting)
        await host.move(row.node, project: nil)
        #expect(host.sidebarError == "Choose another folder.")
        await host.stop()
        let count = await connection.messages.count
        await host.move(row.node, project: nil)
        await #expect(throws: ServiceFailure.self) { try await host.start(.init(kind: .terminal), grid: .init(columns: 44, rows: 28)) }
        await #expect(throws: ServiceFailure.self) { try await host.loadCatalog() }
        #expect(await connection.messages.count == count)
    }
    @Test func failedPlacementRetriesTheSameTabAndSessionWithoutStartingAgain() async throws {
        for kind in [NewSessionKind.chat, .terminal] {
            let connection = MockConnection(overview: MockData.overview(for: MockData.mac), scripted: true)
            let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
            host.start()
            for _ in 0..<200 where host.overview == nil || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            await connection.failNextLayout()
            var placement: SessionPlacement?
            do {
                _ = try await host.start(.init(kind: kind, runtime: "codex", project: "runner"), grid: .init(columns: 44, rows: 28))
                Issue.record("Expected placement error")
            } catch let failure as SessionPlacementFailure {
                placement = failure.placement
                #expect(failure.localizedDescription.contains("Retry places the same session"))
            }
            #expect(!host.starting)
            let pending = try #require(placement)
            let result = try await host.retryPlacement(pending)
            #expect(result == .terminal(.init(host: .init(rawValue: "host"), local: pending.session)))
            let requests = await connection.messages
            #expect(requests.filter { $0.requestName == kind.request }.count == 1)
            let layouts = requests.compactMap { if case .layout(let layout) = $0 { return layout }; return nil }
            #expect(layouts.count == 2 && layouts[0].target == layouts[1].target && layouts[0].panes == layouts[1].panes)
            #expect(layouts.allSatisfy { $0.project == "runner" && $0.name.isEmpty && $0.shells.isEmpty })
            await host.stop()
        }
    }
}
