import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct MissionLinkTests {
    private let mac = MockData.mac

    private func started(_ overview: Companion.Overview? = nil, features: [String] = MockConnection.features) async throws -> (host: HostStore, connection: MockConnection) {
        let value = overview ?? MockData.overview(for: mac)
        let connection = MockConnection(overview: value, features: features)
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty && !features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.overview != nil)
        return (host, connection)
    }

    private func setMissionProject(_ missionID: String, to project: String?, in overview: inout Companion.Overview) {
        if let index = overview.missions.firstIndex(where: { $0.id == missionID }) {
            overview.missions[index].project = project
        }
        if let sidebarIndex = overview.sidebar?.firstIndex(where: { $0.kind.effective == .mission && $0.id == missionID }) {
            overview.sidebar?[sidebarIndex].parent = project
        }
    }

    @Test func protocolEncodesDecodesAndRedactsLinkRequests() throws {
        let link = Companion.ClientMessage.linkMission(.init(id: 801, mission: "562", session: "spec"))
        let unlink = Companion.ClientMessage.unlinkMission(.init(id: 802, mission: "562"))
        #expect(link.requestName == "linkMission")
        #expect(unlink.requestName == "unlinkMission")
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let linkJSON = try encoder.encode(link)
        let unlinkJSON = try encoder.encode(unlink)
        let linkObject = try JSONSerialization.jsonObject(with: linkJSON) as? [String: Any]
        let unlinkObject = try JSONSerialization.jsonObject(with: unlinkJSON) as? [String: Any]
        #expect(linkObject?["type"] as? String == "linkMission" && linkObject?["mission"] as? String == "562" && linkObject?["session"] as? String == "spec")
        #expect(unlinkObject?["type"] as? String == "unlinkMission" && unlinkObject?["mission"] as? String == "562")
        #expect(try decoder.decode(Companion.ClientMessage.self, from: linkJSON) == link)
        #expect(try decoder.decode(Companion.ClientMessage.self, from: unlinkJSON) == unlink)
        if case .linkMission(let fixture) = try CompanionFixtures.client("link_mission") {
            #expect(fixture.mission == "mission-a" && fixture.session == "session-a")
        } else {
            Issue.record("Expected link_mission fixture")
        }
        if case .unlinkMission(let fixture) = try CompanionFixtures.client("unlink_mission") {
            #expect(fixture.mission == "mission-a")
        } else {
            Issue.record("Expected unlink_mission fixture")
        }
        #expect(link.description == "Companion.ClientMessage([redacted])" && !link.description.contains("562") && !link.description.contains("spec"))
        #expect(unlink.description == "Companion.ClientMessage([redacted])" && !unlink.description.contains("562"))
    }

    @Test func featureGatingDisconnectsAndArchivedLinkLabelsWork() async throws {
        let (host, connection) = try await started()
        defer { Task { await host.stop() } }
        let unlinked = try #require(host.sidebarRows.first { $0.localID == "562" })
        let linked = try #require(host.sidebarRows.first { $0.localID == "701" })
        let archivedLink = try #require(host.sidebarRows.first { $0.localID == "697" })
        #expect(host.actions(for: unlinked).contains(.linkToChat))
        #expect(!host.actions(for: unlinked).contains(.unlink))
        #expect(host.actions(for: linked).contains(.linkToChat) && host.actions(for: linked).contains(.unlink))
        #expect(host.actions(for: archivedLink).contains(.unlink))
        #expect(host.unlinkMissionLabel("701") == "Unlink from Spec the #849 dialog")
        #expect(host.unlinkMissionLabel("697") == "Unlink from Plan the 0.19 release")
        #expect(host.missionMenu("701").first == [.rename, .pin, .linkMission, .unlinkMission])
        #expect(host.canDragMission("562") && host.canDragMission("701"))
        #expect(!host.canDropOnUnlinkBanner(mission: "562") && host.canDropOnUnlinkBanner(mission: "701"))

        await connection.state(.reconnecting)
        #expect(!host.canDragMission("562"))
        #expect(!host.canDropOnUnlinkBanner(mission: "701"))
        #expect(!(await host.linkMission("562", to: "spec")))
        #expect(!(await host.unlinkMission("701")))
        #expect(await connection.messages.allSatisfy { $0.requestName != "linkMission" && $0.requestName != "unlinkMission" })

        let (noLinkHost, _) = try await started(features: MockConnection.features.filter { $0 != "linkMission" })
        #expect(!noLinkHost.canDragMission("562"))
        #expect(noLinkHost.canDropOnUnlinkBanner(mission: "701"))
        #expect(!noLinkHost.actions(for: linked).contains(.linkToChat) && noLinkHost.actions(for: linked).contains(.unlink))
        #expect(!(await noLinkHost.linkMission("562", to: "spec")))
        await noLinkHost.stop()

        let (noUnlinkHost, _) = try await started(features: MockConnection.features.filter { $0 != "unlinkMission" })
        #expect(!noUnlinkHost.canDropOnUnlinkBanner(mission: "701"))
        #expect(noUnlinkHost.actions(for: linked).contains(.linkToChat) && !noUnlinkHost.actions(for: linked).contains(.unlink))
        #expect(!(await noUnlinkHost.unlinkMission("701")))
        await noUnlinkHost.stop()
    }

    @Test func candidatesFilterByProjectNilProjectAndDirectSplitChats() async throws {
        var overview = MockData.overview(for: mac)
        let runnerHost = try await started(overview)
        defer { Task { await runnerHost.host.stop() } }
        let host = runnerHost.host

        // "562" is in "runner": direct unarchived chats preserve overview order for non-ULID IDs (shells, archived planning, and agents excluded).
        #expect(host.linkableChatCandidates(forMission: "562") == ["shortcuts", "release", "spec"])
        // "701" is currently linked to "spec"; linked chat sorts first cleanly.
        #expect(host.linkableChatCandidates(forMission: "701") == ["spec", "shortcuts", "release"])
        #expect(host.directChats(inTab: try #require(host.overview?.tabs.first { $0.id == "quill-index" })) == ["quill-index", "quill-notes"])

        // When a mission has project == nil, only direct chats in tabs with project == nil qualify; agent panes inside split tabs are excluded.
        setMissionProject("562", to: nil, in: &overview)
        overview.tabs.append(.init(id: "nil-agent-mixed", project: nil, name: "Mixed", pinned: false, panes: .split(WireValue(.row), [0.5, 0.5], .leaf("launchd"), .leaf("562-coder")), shells: ["home-shell"]))
        host.applyOverview(overview)
        let mixedTab = try #require(overview.tabs.first { $0.id == "nil-agent-mixed" })
        #expect(host.directChats(inTab: mixedTab) == ["launchd"])
        let nilCandidates = host.linkableChatCandidates(forMission: "562")
        #expect(Set(nilCandidates) == ["launchd", "retry"])
        #expect(!nilCandidates.contains("home-shell") && !nilCandidates.contains("spec") && !nilCandidates.contains("562-coder"))

        // ULID chat IDs sort newest-first (descending lexicographical) after any currently linked chat.
        let olderULID = "01K00000000000000000000001"
        let newerULID = "01K00000000000000000000002"
        overview.sessions[olderULID] = MockData.session("Older ULID chat", cwd: "/tmp")
        overview.sessions[newerULID] = MockData.session("Newer ULID chat", cwd: "/tmp")
        overview.tabs.append(MockData.tab(olderULID, project: "social", name: ""))
        overview.tabs.append(MockData.tab(newerULID, project: "social", name: ""))
        setMissionProject("562", to: "social", in: &overview)
        host.applyOverview(overview)
        #expect(host.linkableChatCandidates(forMission: "562") == [newerULID, olderULID])
    }

    @Test func linkRelinkUnlinkAndErrorsUpdateOrPreserveGrouping() async throws {
        let (host, connection) = try await started()
        defer { Task { await host.stop() } }

        // "562" starts pinned; linking to "spec" clears standalone pin and groups under "spec".
        #expect(host.pinnedItems.contains { $0.head.localID == "562" })
        #expect(await host.linkMission("562", to: "spec"))
        #expect(host.mission("562")?.linkedChat?.sessionId == "spec")
        #expect(host.mission("562")?.pinned == false)
        #expect(host.overview?.sidebar?.first { $0.kind.effective == .mission && $0.id == "562" }?.pinnedPosition == nil)
        #expect(!host.pinnedItems.contains { $0.head.localID == "562" })
        let specItem = try #require(host.sidebarItems.first { $0.head.localID == "spec" })
        #expect(specItem.linked.map(\.localID).contains("562"))

        // Server error preserves existing grouping and records inline error until retry succeeds.
        await connection.setFailure(ServiceFailure(code: "badRequest", message: "Chat belongs to another project."))
        #expect(!(await host.linkMission("562", to: "shortcuts")))
        #expect(host.missionErrors["562"] == "Chat belongs to another project.")
        #expect(host.mission("562")?.linkedChat?.sessionId == "spec")
        #expect(host.sidebarItems.first { $0.head.localID == "spec" }?.linked.map(\.localID).contains("562") == true)

        await connection.setFailure(nil)
        #expect(await host.linkMission("562", to: "shortcuts"))
        #expect(host.missionErrors["562"] == nil)
        #expect(host.mission("562")?.linkedChat?.sessionId == "shortcuts")
        #expect(host.pinnedItems.first { $0.head.localID == "shortcuts" }?.linked.map(\.localID).contains("562") == true)

        await connection.setFailure(ServiceFailure(code: "failed", message: "Unlink refused."))
        #expect(!(await host.unlinkMission("562")))
        #expect(host.missionErrors["562"] == "Unlink refused.")
        #expect(host.mission("562")?.linkedChat?.sessionId == "shortcuts")

        await connection.setFailure(nil)
        #expect(await host.unlinkMission("562"))
        #expect(host.missionErrors["562"] == nil)
        #expect(host.mission("562")?.linkedChat == nil)
        #expect(host.unpinnedItems("runner").contains { $0.head.localID == "562" })
    }

    @Test func dropEligibilityAndGlassMenuPagesCoverSingleSplitAndEmptyStates() async throws {
        var overview = MockData.overview(for: mac)
        let (host, _) = try await started(overview)
        defer { Task { await host.stop() } }

        let releaseRow = try #require(host.sidebarRows.first { $0.localID == "release" })
        let specRow = try #require(host.sidebarRows.first { $0.localID == "spec" })
        let shellRow = try #require(host.sidebarRows.first { $0.localID == "shell" })
        let quillRow = try #require(host.sidebarRows.first { $0.node == .init(kind: .tab, id: "quill-index") })
        let linkedMissionRow = try #require(host.sidebarRows.first { $0.localID == "701" })

        #expect(host.dropResult(mission: "562", ontoRow: releaseRow) == .link(session: "release"))
        #expect(host.acceptsMissionDrop(ontoRow: releaseRow))
        #expect(!host.acceptsMissionDrop(ontoRow: shellRow))
        #expect(!host.acceptsMissionDrop(ontoRow: linkedMissionRow))
        #expect(host.dropResult(mission: "701", ontoRow: specRow) == nil)
        #expect(host.dropResult(mission: "562", ontoRow: shellRow) == nil)
        #expect(host.dropResult(mission: "562", ontoRow: quillRow) == nil)
        #expect(host.dropResult(mission: "562", ontoRow: linkedMissionRow) == nil)

        // Move "562" to "quill" to test multi-chat split tab drop + "Choose a chat in this tab" picker.
        setMissionProject("562", to: "quill", in: &overview)
        host.applyOverview(overview)
        let refreshedQuillRow = try #require(host.sidebarRows.first { $0.node == .init(kind: .tab, id: "quill-index") })
        #expect(host.dropResult(mission: "562", ontoRow: refreshedQuillRow) == .choose(tab: "quill-index", sessions: ["quill-index", "quill-notes"]))

        // Shell-first mixed split tabs appear as .terminal in sidebarRows, yet still accept mission drops for their direct chat(s).
        overview.sessions["mix-sh-1"] = MockData.session("zsh", kind: .shell, cwd: "/tmp", status: .idle)
        overview.sessions["mix-ch-1"] = MockData.session("Direct One", kind: .chat, cwd: "/tmp", status: .idle)
        overview.sessions["mix-sh-2"] = MockData.session("zsh", kind: .shell, cwd: "/tmp", status: .idle)
        overview.sessions["mix-ch-2a"] = MockData.session("Direct A", kind: .chat, cwd: "/tmp", status: .idle)
        overview.sessions["mix-ch-2b"] = MockData.session("Direct B", kind: .chat, cwd: "/tmp", status: .idle)
        overview.tabs.append(MockData.tab(
            "mix-single-tab",
            project: "quill",
            name: "Shell + chat",
            panes: .split(WireValue(.row), [0.5, 0.5], .leaf("mix-sh-1"), .leaf("mix-ch-1"))
        ))
        overview.tabs.append(MockData.tab(
            "mix-multi-tab",
            project: "quill",
            name: "Shell + two chats",
            panes: .split(
                WireValue(.row),
                [0.4, 0.6],
                .leaf("mix-sh-2"),
                .split(WireValue(.column), [0.5, 0.5], .leaf("mix-ch-2a"), .leaf("mix-ch-2b"))
            )
        ))
        overview.sidebar?.append(.init(kind: WireValue(.tab), id: "mix-single-tab", parent: "quill", position: 10, pinnedPosition: nil))
        overview.sidebar?.append(.init(kind: WireValue(.tab), id: "mix-multi-tab", parent: "quill", position: 11, pinnedPosition: nil))
        host.applyOverview(overview)

        let shellSingleRow = try #require(host.sidebarRows.first { $0.node == .init(kind: .tab, id: "mix-single-tab") })
        let shellMultiRow = try #require(host.sidebarRows.first { $0.node == .init(kind: .tab, id: "mix-multi-tab") })
        #expect(shellSingleRow.kind == .terminal && host.acceptsMissionDrop(ontoRow: shellSingleRow))
        #expect(shellMultiRow.kind == .terminal && host.acceptsMissionDrop(ontoRow: shellMultiRow))
        #expect(host.dropResult(mission: "562", ontoRow: shellSingleRow) == .link(session: "mix-ch-1"))
        #expect(host.dropResult(mission: "562", ontoRow: shellMultiRow) == .choose(tab: "mix-multi-tab", sessions: ["mix-ch-2a", "mix-ch-2b"]))
        let shellMultiPage = GlassMenuPage.linkMission(host, mission: "562", inTab: "mix-multi-tab")
        #expect(shellMultiPage.groups.flatMap { $0 }.map(\.id) == ["mission.link.mix-ch-2a", "mission.link.mix-ch-2b"])

        let splitPage = GlassMenuPage.linkMission(host, mission: "562", inTab: "quill-index")
        #expect(splitPage.title == "Choose a chat in this tab")
        #expect(splitPage.subtitle == "Split tab · quill")
        #expect(splitPage.groups.flatMap { $0 }.map(\.id) == ["mission.link.quill-index", "mission.link.quill-notes"])

        let runnerPage = GlassMenuPage.linkMission(host, mission: "701")
        #expect(runnerPage.title == "Link to chat")
        #expect(runnerPage.subtitle == "In runner")
        let runnerFirst = runnerPage.groups.flatMap { $0 }.first
        #expect(runnerFirst?.id == "mission.link.spec" && runnerFirst?.trailing == .check)
        #expect(runnerFirst?.highlightSelected == true)

        // Stepped MissionView menu navigation lands on Link to chat.
        let rootMenu = GlassMenuPage(title: "Mission actions", groups: [[
            GlassMenuItem(id: "mission.linkMission", leading: .symbol("link"), title: "Link to chat…", trailing: .chevron, next: runnerPage)
        ]])
        #expect(rootMenu.showing(["mission.linkMission"]).title == "Link to chat")

        // Empty states for project ("social" has no chats) and outside-project scopes.
        setMissionProject("562", to: "social", in: &overview)
        host.applyOverview(overview)
        let emptyProjectPage = GlassMenuPage.linkMission(host, mission: "562")
        #expect(!emptyProjectPage.isEmpty && emptyProjectPage.groups.flatMap { $0 }.isEmpty)
        #expect(emptyProjectPage.emptyMessage == "No direct chats in social. Start a chat in this project to link a mission.")

        setMissionProject("562", to: nil, in: &overview)
        overview.tabs.removeAll { $0.project == nil }
        host.applyOverview(overview)
        let emptyNilPage = GlassMenuPage.linkMission(host, mission: "562")
        #expect(!emptyNilPage.isEmpty && emptyNilPage.groups.flatMap { $0 }.isEmpty)
        #expect(emptyNilPage.subtitle == "Outside projects")
        #expect(emptyNilPage.emptyMessage == "No direct chats outside projects. Start a chat outside projects to link a mission.")
    }

    @Test func missionGlassMenuActionsSupportLinkSubpageUnlinkAndFeatureGating() async throws {
        let overview = MockData.overview(for: mac)
        let (host, _) = try await started(overview)
        defer { Task { await host.stop() } }

        let linkedRow = try #require(host.row(id: "\(mac.rawValue)/mission/701"))
        let linkedPage = GlassMenuPage.actions(
            host.actions(for: linkedRow),
            label: { host.menuLabel($0, row: linkedRow) },
            move: .move(host, target: linkedRow.node, current: linkedRow.project),
            linkMission: .linkMission(host, mission: "701")
        ) { _ in }
        #expect(linkedPage.groups.map { $0.map(\.id) } == [
            ["menu.rename", "menu.pin", "menu.move", "menu.linkToChat", "menu.unlink"],
            ["menu.stopAll"],
            ["menu.archive"]
        ])
        #expect(linkedPage.groups[0][3].title == "Link to chat…")
        #expect(linkedPage.groups[0][3].trailing == .chevron)
        #expect(linkedPage.groups[0][4].title == "Unlink from Spec the #849 dialog")
        #expect(linkedPage.groups[1][0].danger == false)
        #expect(linkedPage.groups[2][0].danger == true)
        let stepped = linkedPage.showing("menu.linkToChat")
        #expect(stepped.title == "Link to chat")
        #expect(stepped.groups[0].first?.id == "mission.link.spec")
        #expect(stepped.groups[0].first?.trailing == .check)

        let unlinkedRow = try #require(host.row(id: "\(mac.rawValue)/mission/562"))
        let unlinkedPage = GlassMenuPage.actions(
            host.actions(for: unlinkedRow),
            label: { host.menuLabel($0, row: unlinkedRow) },
            linkMission: .linkMission(host, mission: "562")
        ) { _ in }
        #expect(unlinkedPage.groups[0].map(\.id) == ["menu.rename", "menu.pin", "menu.move", "menu.linkToChat"])

        let stoppedRow = try #require(host.row(id: "\(mac.rawValue)/mission/697"))
        let stoppedPage = GlassMenuPage.actions(host.actions(for: stoppedRow)) { _ in }
        #expect(stoppedPage.groups[1].map(\.id) == ["menu.resume"])
        #expect(stoppedPage.groups[1][0].danger == false)

        let (gatedHost, _) = try await started(overview, features: ["rename", "pin", "move", "stopMission", "archive"])
        defer { Task { await gatedHost.stop() } }
        let gatedRow = try #require(gatedHost.row(id: "\(mac.rawValue)/mission/701"))
        #expect(!gatedHost.actions(for: gatedRow).contains(.linkToChat))
        #expect(!gatedHost.actions(for: gatedRow).contains(.unlink))
        #expect(gatedHost.canDragMission("701") == false)
    }

    @Test func resolveMissionDragTargetPrioritizesUnlinkClipsToListAndRejectsInvalidRows() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["mix-sh-1"] = MockData.session("zsh", kind: .shell, cwd: "/tmp", status: .idle)
        overview.sessions["mix-ch-1"] = MockData.session("Direct One", kind: .chat, cwd: "/tmp", status: .idle)
        overview.sessions["mix-sh-2"] = MockData.session("zsh", kind: .shell, cwd: "/tmp", status: .idle)
        overview.sessions["mix-ch-2a"] = MockData.session("Direct A", kind: .chat, cwd: "/tmp", status: .idle)
        overview.sessions["mix-ch-2b"] = MockData.session("Direct B", kind: .chat, cwd: "/tmp", status: .idle)
        overview.tabs.append(MockData.tab(
            "mix-single-tab",
            project: "runner",
            name: "Shell + chat",
            panes: .split(WireValue(.row), [0.5, 0.5], .leaf("mix-sh-1"), .leaf("mix-ch-1"))
        ))
        overview.tabs.append(MockData.tab(
            "mix-multi-tab",
            project: "runner",
            name: "Shell + two chats",
            panes: .split(
                WireValue(.row),
                [0.4, 0.6],
                .leaf("mix-sh-2"),
                .split(WireValue(.column), [0.5, 0.5], .leaf("mix-ch-2a"), .leaf("mix-ch-2b"))
            )
        ))
        overview.sidebar?.append(.init(kind: WireValue(.tab), id: "mix-single-tab", parent: "runner", position: 10, pinnedPosition: nil))
        overview.sidebar?.append(.init(kind: WireValue(.tab), id: "mix-multi-tab", parent: "runner", position: 11, pinnedPosition: nil))
        let (host, conn) = try await started(overview)
        defer { Task { await host.stop() } }

        let specRowID = try #require(host.sidebarRows.first { $0.localID == "spec" }).id
        let sfSingleRowID = try #require(host.sidebarRows.first { $0.node == .init(kind: .tab, id: "mix-single-tab") }).id
        let sfMultiRowID = try #require(host.sidebarRows.first { $0.node == .init(kind: .tab, id: "mix-multi-tab") }).id
        let shellOnlyRowID = try #require(host.sidebarRows.first { $0.localID == "shell" }).id
        let missionRowID = try #require(host.sidebarRows.first { $0.localID == "701" }).id
        let unlinkFrame = CGRect(x: 16, y: 110, width: 361, height: 46)
        let listFrame = CGRect(x: 0, y: 164, width: 393, height: 600)
        let rowFrames: [String: CGRect] = [
            specRowID: CGRect(x: 16, y: 145, width: 361, height: 52),
            sfSingleRowID: CGRect(x: 16, y: 220, width: 361, height: 52),
            sfMultiRowID: CGRect(x: 16, y: 280, width: 361, height: 52),
            shellOnlyRowID: CGRect(x: 16, y: 340, width: 361, height: 52),
            missionRowID: CGRect(x: 16, y: 400, width: 361, height: 52)
        ]

        // Linked mission "701" hovering overlapping banner prioritizes unlinkBanner over any row behind it.
        #expect(host.resolveMissionDragTarget(mission: "701", at: CGPoint(x: 180, y: 150), unlinkFrame: unlinkFrame, listFrame: listFrame, rowFrames: rowFrames) == .unlinkBanner)
        // Part of specRow above listFrame (y=158) must not match when scrolled outside visible list viewport.
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 158), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        // Inside listFrame matches single-chat target and shell-first single direct chat target.
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 180), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == .row(id: specRowID, result: .link(session: "spec")))
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 245), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == .row(id: sfSingleRowID, result: .link(session: "mix-ch-1")))
        // Multi-chat split (shell-first) returns choose disambiguation.
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 305), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == .row(id: sfMultiRowID, result: .choose(tab: "mix-multi-tab", sessions: ["mix-ch-2a", "mix-ch-2b"])))
        // Already-linked single chat ("701" on "spec"), shell-only, mission, and empty background return nil.
        #expect(host.resolveMissionDragTarget(mission: "701", at: CGPoint(x: 180, y: 180), unlinkFrame: unlinkFrame, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 365), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 425), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 600), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)

        await conn.state(.reconnecting)
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 180, y: 180), unlinkFrame: .zero, listFrame: listFrame, rowFrames: rowFrames) == nil)
    }

    @Test func resolveTouchedMissionFiltersToVisibleConnectedMissionRows() async throws {
        let (host, conn) = try await started()
        defer { Task { await host.stop() } }

        let missionRowID = try #require(host.sidebarRows.first { $0.localID == "562" }).id
        let chatRowID = try #require(host.sidebarRows.first { $0.localID == "spec" }).id
        let shellRowID = try #require(host.sidebarRows.first { $0.localID == "shell" }).id
        let listFrame = CGRect(x: 0, y: 120, width: 393, height: 600)
        let rowFrames: [String: CGRect] = [
            missionRowID: CGRect(x: 16, y: 100, width: 361, height: 52),
            chatRowID: CGRect(x: 16, y: 200, width: 361, height: 52),
            shellRowID: CGRect(x: 16, y: 270, width: 361, height: 52)
        ]

        // Clipped portion above listFrame does not hit, visible portion resolves TouchedMission.
        #expect(host.resolveTouchedMission(at: CGPoint(x: 180, y: 112), listFrame: listFrame, rowFrames: rowFrames) == nil)
        let touched = try #require(host.resolveTouchedMission(at: CGPoint(x: 180, y: 136), listFrame: listFrame, rowFrames: rowFrames))
        #expect(touched.rowID == missionRowID && touched.missionID == "562" && touched.canOpenMenu && touched.canDrag)

        // Chat, terminal, and background empty areas never resolve as a touched mission.
        #expect(host.resolveTouchedMission(at: CGPoint(x: 180, y: 225), listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveTouchedMission(at: CGPoint(x: 180, y: 295), listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveTouchedMission(at: CGPoint(x: 180, y: 400), listFrame: listFrame, rowFrames: rowFrames) == nil)

        await conn.state(.reconnecting)
        #expect(host.resolveTouchedMission(at: CGPoint(x: 180, y: 136), listFrame: listFrame, rowFrames: rowFrames) == nil)
    }

    @Test func missionDragControllerSurvivesSourceRowDisappearanceAndCancelsCleanly() async throws {
        let (host, _) = try await started()
        defer { Task { await host.stop() } }

        let registry = DragFrameRegistry()
        registry.list = CGRect(x: 0, y: 120, width: 393, height: 600)
        let sourceRowID = try #require(host.sidebarRows.first { $0.localID == "562" }).id
        let offscreenTargetRowID = try #require(host.sidebarRows.first { $0.localID == "spec" }).id
        registry.rows[sourceRowID] = CGRect(x: 16, y: 160, width: 361, height: 52)

        var openedMenus: [(String, CGPoint)] = []
        var willStartCount = 0
        var dropped: [(String, HostStore.MissionDragTarget, CGPoint)] = []
        var scrollSteps = 0
        var abortCount = 0

        func makeController() -> MissionDragController {
            let controller = MissionDragController(menuDelay: .milliseconds(25), scrollInterval: .milliseconds(10))
            controller.callbacks = .init(
                isMenuBlocking: { false },
                onResolveTouchedMission: { point in
                    host.resolveTouchedMission(at: point, listFrame: registry.list, rowFrames: registry.rows)
                },
                onResolveDropTarget: { mission, point in
                    host.resolveMissionDragTarget(
                        mission: mission,
                        at: point,
                        unlinkFrame: registry.unlinkBanner,
                        listFrame: registry.list,
                        rowFrames: registry.rows
                    )
                },
                onOpenMenu: { openedMenus.append(($0, $1)) },
                onWillStartDrag: { willStartCount += 1 },
                onDropCompleted: { dropped.append(($0, $1, $2)) },
                onScrollStep: { _ in scrollSteps += 1; return true },
                onAbortTouch: { abortCount += 1 }
            )
            return controller
        }

        let touched = try #require(host.resolveTouchedMission(at: CGPoint(x: 180, y: 186), listFrame: registry.list, rowFrames: registry.rows))

        // 1. Disconnecting while menu timer is pending cancels timer and aborts without opening menu.
        let pending = makeController()
        pending.beginPress(touched: touched, at: CGPoint(x: 180, y: 186))
        #expect(pending.phase != .idle && pending.hasPendingTimers && pending.tapSuppressed)
        pending.refreshHostState(connected: false) { _ in false }
        #expect(pending.phase == .idle && !pending.hasPendingTimers && abortCount == 1)
        try await Task.sleep(for: .milliseconds(40))
        #expect(openedMenus.isEmpty)

        // 2. Source row scrolling offscreen mid-drag removes its cell geometry & menu builder without cancelling active drag or auto-scroll.
        let scrolling = makeController()
        scrolling.beginPress(touched: touched, at: CGPoint(x: 180, y: 186))
        scrolling.move(to: CGPoint(x: 180, y: 690))
        #expect(willStartCount == 1 && scrolling.draggingMission == "562" && scrolling.hasPendingTimers)
        registry.rows.removeValue(forKey: sourceRowID)
        registry.menuBuilders.removeValue(forKey: sourceRowID)
        try await Task.sleep(for: .milliseconds(35))
        #expect(scrolling.draggingMission == "562" && scrolling.hasPendingTimers && scrollSteps >= 1)

        // Newly scrolled-in offscreen chat target receives hover highlight and completes drop cleanly.
        registry.rows[offscreenTargetRowID] = CGRect(x: 16, y: 640, width: 361, height: 52)
        scrolling.move(to: CGPoint(x: 180, y: 666))
        #expect(scrolling.hoveredRowID == offscreenTargetRowID)
        scrolling.end(at: CGPoint(x: 180, y: 666))
        #expect(scrolling.phase == .idle && scrolling.dragState == nil && !scrolling.hasPendingTimers)
        #expect(dropped.count == 1 && dropped[0].0 == "562" && dropped[0].1 == .row(id: offscreenTargetRowID, result: .link(session: "spec")))

        // 3. Losing mission drag eligibility (removed mission or disconnect) mid-drag stops auto-scroll and clears state.
        let invalidated = makeController()
        invalidated.beginPress(touched: touched, at: CGPoint(x: 180, y: 186))
        invalidated.move(to: CGPoint(x: 180, y: 220))
        try await Task.sleep(for: .milliseconds(30))
        let stepsBeforeDrop = scrollSteps
        invalidated.refreshHostState(connected: true) { _ in false }
        #expect(invalidated.phase == .idle && invalidated.dragState == nil && !invalidated.hasPendingTimers && abortCount == 2)
        try await Task.sleep(for: .milliseconds(35))
        #expect(scrollSteps == stepsBeforeDrop)

        // 4. Screen teardown after menu opens -> drag stops all timers and unlocks immediately.
        let tornDown = makeController()
        tornDown.beginPress(touched: touched, at: CGPoint(x: 180, y: 186))
        try await Task.sleep(for: .milliseconds(40))
        #expect(openedMenus.count == 1)
        if case .menuOpen = tornDown.phase {} else { Issue.record("Expected menuOpen after delay") }
        tornDown.move(to: CGPoint(x: 180, y: 220))
        #expect(tornDown.draggingMission == "562" && tornDown.hasPendingTimers)
        tornDown.teardown()
        #expect(tornDown.phase == .idle && tornDown.dragState == nil && !tornDown.hasPendingTimers && !tornDown.tapSuppressed && abortCount == 3)
    }

    @Test func missionGestureBridgeAttachesToScreenContainerOutsideListCells() async throws {
        let overview = MockData.overview(for: mac)
        let account = try MockAccount([.init(id: mac, name: "MacBook Pro", overview: overview)])
        try await account.start()
        defer { account.finish() }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let controller = UIHostingController(rootView: ContentView().environment(account.hosts))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        func findBridgeRecognizer(in view: UIView) -> UILongPressGestureRecognizer? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UILongPressGestureRecognizer })
                .first(where: { $0.delegate is MissionGestureBridge.Coordinator }) {
                return recognizer
            }
            for subview in view.subviews {
                if let match = findBridgeRecognizer(in: subview) { return match }
            }
            return nil
        }

        func containsCollectionView(in view: UIView) -> Bool {
            if view is UICollectionView { return true }
            return view.subviews.contains(where: containsCollectionView)
        }

        var attached: UILongPressGestureRecognizer?
        for _ in 0..<40 {
            window.layoutIfNeeded()
            if let found = findBridgeRecognizer(in: window) {
                attached = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let recognizer = try #require(attached)
        let attachedView = try #require(recognizer.view)
        let coordinator = try #require(recognizer.delegate as? MissionGestureBridge.Coordinator)
        #expect(!(attachedView is UIWindow))
        #expect(!(attachedView is UICollectionViewCell))
        #expect(containsCollectionView(in: attachedView))
        #expect(coordinator.scrollView is UICollectionView)

        window.isHidden = true
        window.rootViewController = nil
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
    }

    @Test func missionDragAutoScrollUsesUnobscuredViewportBoundsAboveBottomDock() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 120, width: 402, height: 754))
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 100, right: 0)
        scrollView.contentSize = CGSize(width: 402, height: 1500)
        window.addSubview(scrollView)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            scrollView.removeFromSuperview()
        }

        // Mid-list and above list (unlink banner zone) must not trigger edge scrolling.
        #expect(!MissionGestureBridge.Coordinator.scrollStep(scrollView, at: CGPoint(x: 200, y: 450)))
        #expect(!MissionGestureBridge.Coordinator.scrollStep(scrollView, at: CGPoint(x: 200, y: 100)))
        #expect(scrollView.contentOffset.y == 0)

        // Holding on the bottom visible area right above the bottomControls dock (y = 743 ~= 0.85 * 874) scrolls down offscreen.
        for _ in 0..<25 {
            #expect(MissionGestureBridge.Coordinator.scrollStep(scrollView, at: CGPoint(x: 200, y: 743)))
        }
        #expect(scrollView.contentOffset.y > 200)

        // Continuing over the bottom dock (y = 830 ~= 0.95 * 874) keeps scrolling down cleanly.
        let beforeDockStep = scrollView.contentOffset.y
        #expect(MissionGestureBridge.Coordinator.scrollStep(scrollView, at: CGPoint(x: 200, y: 830)))
        #expect(scrollView.contentOffset.y > beforeDockStep)

        // Moving back near the top edge scrolls back upward.
        let beforeUp = scrollView.contentOffset.y
        #expect(MissionGestureBridge.Coordinator.scrollStep(scrollView, at: CGPoint(x: 200, y: 145)))
        #expect(scrollView.contentOffset.y < beforeUp)
    }

    @Test func dragFrameRegistryClipsDropTargetsAboveBottomDock() async throws {
        let (host, _) = try await started()
        defer { Task { await host.stop() } }

        let registry = DragFrameRegistry()
        registry.list = CGRect(x: 0, y: 120, width: 402, height: 754)
        registry.bottomControlsMinY = 774
        let chatRowID = try #require(host.sidebarRows.first { $0.localID == "spec" }).id
        registry.rows[chatRowID] = CGRect(x: 16, y: 740, width: 370, height: 60)

        // Visible top half above bottomControls (y = 755) accepts drop; obscured bottom half under dock (y = 785) rejects.
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 200, y: 755), unlinkFrame: .zero, listFrame: registry.effectiveListFrame, rowFrames: registry.rows) == .row(id: chatRowID, result: .link(session: "spec")))
        #expect(host.resolveMissionDragTarget(mission: "562", at: CGPoint(x: 200, y: 785), unlinkFrame: .zero, listFrame: registry.effectiveListFrame, rowFrames: registry.rows) == nil)
    }

    @Test func mountedMissionMenuBuilderTracksAsyncGridArrivalAndDimensionChanges() async throws {
        let overview = MockData.overview(for: mac)
        let account = try MockAccount([.init(id: mac, name: "MacBook Pro", overview: overview)])
        try await account.start()
        defer { account.finish() }

        let host = try #require(account.hosts.computer(mac))
        let connection = account.connection(mac)
        let stoppedRow = try #require(host.row(id: "\(mac.rawValue)/mission/697"))
        let gridState = MountedGridState()
        let registry = DragFrameRegistry()
        var registerCount = 0

        @MainActor func waitForResumeItem(enabled expectedEnabled: Bool? = nil) async throws -> GlassMenuItem {
            for _ in 0..<40 {
                if let page = registry.menuBuilders[stoppedRow.id]?.build(),
                   let item = page.groups.flatMap({ $0 }).first(where: { $0.id == "menu.resume" }),
                   expectedEnabled == nil || item.enabled == expectedEnabled {
                    return item
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let page = try #require(registry.menuBuilders[stoppedRow.id]?.build())
            return try #require(page.groups.flatMap({ $0 }).first(where: { $0.id == "menu.resume" }))
        }

        @MainActor func waitForRegisterCount(atLeast expected: Int) async throws {
            for _ in 0..<40 where registerCount < expected {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(registerCount >= expected)
        }

        @MainActor func waitForResumeRequests(count expectedCount: Int) async throws -> [Companion.ResumeMissionRequest] {
            for _ in 0..<40 {
                let sent = await connection.messages.compactMap { message -> Companion.ResumeMissionRequest? in
                    if case .resumeMission(let request) = message { return request }
                    return nil
                }
                if sent.count >= expectedCount { return sent }
                try await Task.sleep(for: .milliseconds(20))
            }
            return []
        }

        // Part 1: nil -> measured grid -> changed dimensions while row remains mounted with liveGrid == nil
        // proves SidebarSessionRow refreshes its registered menu builder when grid changes.
        let window1 = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window1.rootViewController = UIHostingController(
            rootView: MountedMissionRowHost(
                row: stoppedRow,
                host: host,
                gridState: gridState,
                registry: registry,
                liveGrid: nil,
                onRegistered: { registerCount += 1 }
            ).environment(account.hosts)
        )
        window1.makeKeyAndVisible()
        defer {
            window1.isHidden = true
            window1.rootViewController = nil
        }

        let initialResume = try await waitForResumeItem(enabled: false)
        #expect(!initialResume.enabled)
        let registrationsAtNil = registerCount

        gridState.grid = TerminalGrid(columns: 80, rows: 24)
        window1.layoutIfNeeded()
        try await waitForRegisterCount(atLeast: registrationsAtNil + 1)
        let registrationsAt80 = registerCount
        let firstMeasured = try await waitForResumeItem(enabled: true)
        #expect(firstMeasured.enabled)
        firstMeasured.action()
        let sentFirst = try await waitForResumeRequests(count: 1)
        #expect(sentFirst.count == 1 && sentFirst[0].cols == 80 && sentFirst[0].rows == 24)

        _ = await host.actOnMission(.stopAll, mission: "697")
        _ = try await waitForResumeItem(enabled: true)

        gridState.grid = TerminalGrid(columns: 118, rows: 36)
        window1.layoutIfNeeded()
        try await waitForRegisterCount(atLeast: registrationsAt80 + 1)
        let resizedResume = try await waitForResumeItem(enabled: true)
        resizedResume.action()
        let sentResized = try await waitForResumeRequests(count: 2)
        #expect(sentResized.count == 2 && sentResized[1].cols == 118 && sentResized[1].rows == 36)

        _ = await host.actOnMission(.stopAll, mission: "697")
        _ = try await waitForResumeItem(enabled: true)

        window1.isHidden = true
        window1.rootViewController = nil
        window1.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(25))

        // Part 2: SessionsView liveGrid accessor updates Resume immediately even without re-registering.
        registry.menuBuilders.removeAll()
        gridState.grid = nil
        let window2 = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window2.rootViewController = UIHostingController(
            rootView: MountedMissionRowHost(
                row: stoppedRow,
                host: host,
                gridState: gridState,
                registry: registry,
                liveGrid: { registry.grid },
                onRegistered: {}
            ).environment(account.hosts)
        )
        window2.makeKeyAndVisible()
        defer {
            window2.isHidden = true
            window2.rootViewController = nil
        }

        let liveInitial = try await waitForResumeItem(enabled: false)
        #expect(!liveInitial.enabled)

        registry.grid = TerminalGrid(columns: 94, rows: 30)
        let liveMeasured = try await waitForResumeItem(enabled: true)
        #expect(liveMeasured.enabled)
        liveMeasured.action()
        let sentLive1 = try await waitForResumeRequests(count: 3)
        #expect(sentLive1.count == 3 && sentLive1[2].cols == 94 && sentLive1[2].rows == 30)

        _ = await host.actOnMission(.stopAll, mission: "697")
        _ = try await waitForResumeItem(enabled: true)

        registry.grid = TerminalGrid(columns: 132, rows: 42)
        let liveResized = try await waitForResumeItem(enabled: true)
        liveResized.action()
        let sentLive2 = try await waitForResumeRequests(count: 4)
        #expect(sentLive2.count == 4 && sentLive2[3].cols == 132 && sentLive2[3].rows == 42)

        window2.isHidden = true
        window2.rootViewController = nil
        window2.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
    }

    @Test func dragFrameRegistryTokenizesRemovalAndAutoScrollStopsAtClampedEdges() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["mix-sh"] = MockData.session("zsh", kind: .shell, cwd: "/tmp", status: .idle)
        overview.sessions["mix-c1"] = MockData.session("Chat 1", kind: .chat, cwd: "/tmp", status: .idle)
        overview.sessions["mix-c2"] = MockData.session("Chat 2", kind: .chat, cwd: "/tmp", status: .idle)
        overview.tabs.append(MockData.tab(
            "mix-first",
            project: "runner",
            name: "zsh",
            pinned: true,
            panes: .split(WireValue(.row), [0.3, 0.7], .leaf("mix-sh"), .split(WireValue(.column), [0.5, 0.5], .leaf("mix-c1"), .leaf("mix-c2")))
        ))
        overview.sidebar?.append(.init(kind: WireValue(.tab), id: "mix-first", parent: "runner", position: 100, pinnedPosition: 0))
        let (host, _) = try await started(overview)
        defer { Task { await host.stop() } }

        // Stale row disappearance at an identical rect must not remove a newer token's live frame.
        let registry = DragFrameRegistry()
        let firstToken = UUID()
        let replacementToken = UUID()
        let sharedRect = CGRect(x: 18, y: 207, width: 366, height: 52)
        registry.setRowFrame(sharedRect, for: "\(mac.rawValue)/tab/mix-first/", token: firstToken)
        registry.setRowFrame(sharedRect, for: "\(mac.rawValue)/tab/mix-first/", token: replacementToken)
        registry.removeRowFrame(for: "\(mac.rawValue)/tab/mix-first/", token: firstToken)
        #expect(registry.rows["\(mac.rawValue)/tab/mix-first/"] == sharedRect)
        registry.removeRowFrame(for: "\(mac.rawValue)/tab/mix-first/", token: replacementToken)
        #expect(registry.rows["\(mac.rawValue)/tab/mix-first/"] == nil)

        // Direct chat and mixed split-tab first rows resolve inside the top 64pt edge zone.
        let listFrame = CGRect(x: 16, y: 155, width: 370, height: 610)
        let firstRowFrame = CGRect(x: 18, y: 199, width: 366, height: 52)
        let chatRowID = try #require(host.sidebarRows.first { $0.localID == "shortcuts" }).id
        let mixRowID = "\(mac.rawValue)/tab/mix-first/"
        let topProbe = CGPoint(x: 200, y: 210) // 55pt from listFrame.minY (< 64pt top hot zone)
        #expect(
            host.resolveMissionDragTarget(mission: "562", at: topProbe, unlinkFrame: CGRect.zero, listFrame: listFrame, rowFrames: [chatRowID: firstRowFrame])
            == HostStore.MissionDragTarget.row(id: chatRowID, result: .link(session: "shortcuts"))
        )
        #expect(
            host.resolveMissionDragTarget(mission: "562", at: topProbe, unlinkFrame: CGRect.zero, listFrame: listFrame, rowFrames: [mixRowID: firstRowFrame])
            == HostStore.MissionDragTarget.row(id: mixRowID, result: .choose(tab: "mix-first", sessions: ["mix-c1", "mix-c2"]))
        )

        // Clamped scroll edges return false rather than spinning auto-scroll while offset cannot change.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let scrollView = UIScrollView(frame: listFrame)
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentSize = CGSize(width: 370, height: 1400)
        window.addSubview(scrollView)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            scrollView.removeFromSuperview()
        }

        #expect(!MissionGestureBridge.Coordinator.scrollStep(scrollView, at: topProbe))
        #expect(scrollView.contentOffset.y == 0)

        scrollView.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
        #expect(MissionGestureBridge.Coordinator.scrollStep(scrollView, at: topProbe))
        #expect(scrollView.contentOffset.y < 100)

        let maxOffset = scrollView.contentSize.height - scrollView.bounds.height
        scrollView.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
        #expect(!MissionGestureBridge.Coordinator.scrollStep(scrollView, at: CGPoint(x: 200, y: listFrame.maxY - 12)))
        #expect(scrollView.contentOffset.y == maxOffset)
    }

    @Test func autoScrollRefreshesDelayedTargetRegistrationWhileClampedWithStationaryPointer() async throws {
        let (host, _) = try await started()
        defer { Task { await host.stop() } }

        let registry = DragFrameRegistry()
        registry.list = CGRect(x: 0, y: 120, width: 393, height: 600)
        let sourceRowID = try #require(host.sidebarRows.first { $0.localID == "562" }).id
        let targetRowID = try #require(host.sidebarRows.first { $0.localID == "spec" }).id
        registry.rows[sourceRowID] = CGRect(x: 16, y: 240, width: 361, height: 52)

        let controller = MissionDragController(menuDelay: .milliseconds(50), scrollInterval: .milliseconds(10))
        var scrollSteps = 0
        var dropped: [(String, HostStore.MissionDragTarget, CGPoint)] = []
        controller.callbacks = .init(
            isMenuBlocking: { false },
            onResolveTouchedMission: { point in
                host.resolveTouchedMission(at: point, listFrame: registry.list, rowFrames: registry.rows)
            },
            onResolveDropTarget: { mission, point in
                host.resolveMissionDragTarget(
                    mission: mission,
                    at: point,
                    unlinkFrame: registry.unlinkBanner,
                    listFrame: registry.list,
                    rowFrames: registry.rows
                )
            },
            onOpenMenu: { _, _ in },
            onWillStartDrag: {},
            onDropCompleted: { dropped.append(($0, $1, $2)) },
            onScrollStep: { _ in
                scrollSteps += 1
                // Simulate final movement reaching top clamp on tick 1, then clamped no-movement ticks afterwards.
                return scrollSteps == 1
            },
            onAbortTouch: {}
        )

        let startPoint = CGPoint(x: 180, y: 266)
        let stationaryTopPoint = CGPoint(x: 180, y: 145)
        let touched = try #require(host.resolveTouchedMission(at: startPoint, listFrame: registry.list, rowFrames: registry.rows))
        controller.beginPress(touched: touched, at: startPoint)
        controller.move(to: stationaryTopPoint)
        #expect(controller.hoveredRowID == nil)

        for _ in 0..<30 where scrollSteps < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scrollSteps >= 1 && controller.hoveredRowID == nil)

        // Register the newly scrolled-in row after the final scroll movement; clamped ticks must still refresh hover.
        registry.rows[targetRowID] = CGRect(x: 16, y: 122, width: 361, height: 52)
        let stepsBeforeClampTicks = scrollSteps
        for _ in 0..<40 where controller.hoveredRowID != targetRowID || scrollSteps <= stepsBeforeClampTicks {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scrollSteps > stepsBeforeClampTicks)
        #expect(controller.hoveredRowID == targetRowID)

        controller.end(at: stationaryTopPoint)
        #expect(dropped.count == 1 && dropped[0].1 == .row(id: targetRowID, result: .link(session: "spec")))
    }

    @Test func mountedPinnedFirstRowDropTargetSurvivesOffscreenScrollPinSwapAndNavigationPop() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["mix-sh"] = MockData.session("zsh", kind: .shell, cwd: "/tmp", status: .idle)
        overview.sessions["mix-c1"] = MockData.session("Chat 1", kind: .chat, cwd: "/tmp", status: .idle)
        overview.sessions["mix-c2"] = MockData.session("Chat 2", kind: .chat, cwd: "/tmp", status: .idle)
        overview.tabs.append(MockData.tab(
            "mix-first",
            project: "runner",
            name: "zsh",
            pinned: true,
            panes: .split(WireValue(.row), [0.3, 0.7], .leaf("mix-sh"), .split(WireValue(.column), [0.5, 0.5], .leaf("mix-c1"), .leaf("mix-c2")))
        ))
        if let tidx = overview.tabs.firstIndex(where: { $0.id == "shortcuts" }) {
            overview.tabs[tidx].pinned = false
        }
        if let idx = overview.sidebar?.firstIndex(where: { $0.id == "shortcuts" }) {
            overview.sidebar?[idx].pinnedPosition = nil
        }
        if let midx = overview.sidebar?.firstIndex(where: { $0.id == "562" }) {
            overview.sidebar?[midx].pinnedPosition = 1
        }
        overview.sidebar?.append(.init(kind: WireValue(.tab), id: "mix-first", parent: "runner", position: 100, pinnedPosition: 0))
        for i in 0..<20 {
            let sid = "extra-\(i)"
            overview.sessions[sid] = MockData.session("Extra \(i)", cwd: "/tmp")
            overview.tabs.append(MockData.tab(sid, project: "runner", name: "Extra \(i)"))
            overview.sidebar?.append(.init(kind: WireValue(.tab), id: sid, parent: "runner", position: Int64(200 + i), pinnedPosition: nil))
        }

        let account = try MockAccount([.init(id: mac, name: "MacBook Pro", overview: overview)])
        try await account.start()
        defer { account.finish() }
        account.hosts.sidebarView = .projects

        // A scene-less window gets an extra top inset on iOS 27 until the first navigation, which moves every row after the pop.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: ContentView().environment(account.hosts))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
            previousKey?.makeKey()
        }

        func findBridgeRecognizer(in view: UIView) -> UILongPressGestureRecognizer? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UILongPressGestureRecognizer })
                .first(where: { $0.delegate is MissionGestureBridge.Coordinator }) {
                return recognizer
            }
            return view.subviews.lazy.compactMap { findBridgeRecognizer(in: $0) }.first
        }

        @MainActor func waitForCoordinator() async throws -> MissionGestureBridge.Coordinator {
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if let coordinator = findBridgeRecognizer(in: window)?.delegate as? MissionGestureBridge.Coordinator,
                   coordinator.scrollView != nil {
                    return coordinator
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            return try #require(findBridgeRecognizer(in: window)?.delegate as? MissionGestureBridge.Coordinator)
        }

        let coordinator = try await waitForCoordinator()
        let scrollView = try #require(coordinator.scrollView)

        @MainActor func findPoint(matching predicate: (CGPoint) -> Bool) async throws -> CGPoint {
            let listRect = scrollView.convert(scrollView.bounds, to: window)
            for _ in 0..<40 {
                window.layoutIfNeeded()
                for y in stride(from: listRect.minY + 10, through: min(listRect.maxY - 10, listRect.minY + 260), by: 8.0) {
                    let point = CGPoint(x: 200, y: y)
                    if predicate(point) { return point }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Timed out waiting for registered row frame in mounted list")
            return CGPoint(x: 200, y: listRect.minY + 60)
        }

        let mixRowID = "\(mac.rawValue)/tab/mix-first/"
        let missionRowID = "\(mac.rawValue)/mission/562"
        let expectedMixTarget = HostStore.MissionDragTarget.row(id: mixRowID, result: .choose(tab: "mix-first", sessions: ["mix-c1", "mix-c2"]))

        let mixPoint = try await findPoint {
            coordinator.controller.callbacks.onResolveDropTarget("562", $0) == expectedMixTarget
        }
        let missionPoint = try await findPoint {
            coordinator.controller.callbacks.onResolveTouchedMission($0)?.rowID == missionRowID
        }

        // 1. Live drag upward onto the pinned mixed split-tab first row highlights it cleanly.
        let initialTouched = try #require(coordinator.controller.callbacks.onResolveTouchedMission(missionPoint))
        coordinator.controller.beginPress(touched: initialTouched, at: missionPoint)
        coordinator.controller.move(to: mixPoint)
        #expect(coordinator.controller.hoveredRowID == mixRowID)
        coordinator.controller.cancel(immediateUnlock: true)

        // 2. Pin-swap and restore at the same frame keeps the live row registered via its new token.
        var swapped = overview
        if let tidx = swapped.sidebar?.firstIndex(where: { $0.id == "mix-first" }) {
            swapped.sidebar?[tidx].pinnedPosition = 1
        }
        if let midx = swapped.sidebar?.firstIndex(where: { $0.id == "562" }) {
            swapped.sidebar?[midx].pinnedPosition = 0
        }
        account.hosts.computer(mac)?.applyOverview(swapped)
        let swappedMixPoint = try await findPoint {
            $0.y > mixPoint.y + 20 && coordinator.controller.callbacks.onResolveDropTarget("562", $0) == expectedMixTarget
        }
        #expect(swappedMixPoint.y > mixPoint.y + 20)
        account.hosts.computer(mac)?.applyOverview(overview)
        var restored = false
        for _ in 0..<40 {
            window.layoutIfNeeded()
            if coordinator.controller.callbacks.onResolveDropTarget("562", mixPoint) == expectedMixTarget {
                restored = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(restored)

        // 3. Scrolling the pinned first row offscreen and back restores both drop and menu registration.
        scrollView.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        scrollView.setContentOffset(CGPoint(x: 0, y: 0), animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        #expect(coordinator.controller.callbacks.onResolveDropTarget("562", mixPoint) == expectedMixTarget)
        #expect(coordinator.controller.callbacks.onResolveTouchedMission(missionPoint)?.rowID == missionRowID)

        // 4. Pushing and popping a NavigationStack detail route restores row frames and bottom-dock clipping.
        account.hosts.path.append(.mission(.init(host: mac, local: "562")))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        account.hosts.path.removeAll()
        let coordinatorAfterPop = try await waitForCoordinator()
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()
        #expect(coordinatorAfterPop.controller.callbacks.onResolveDropTarget("562", mixPoint) == expectedMixTarget)
        #expect(coordinatorAfterPop.controller.callbacks.onResolveTouchedMission(missionPoint)?.rowID == missionRowID)
        #expect(coordinatorAfterPop.controller.callbacks.onResolveDropTarget("562", CGPoint(x: 200, y: 840)) == nil)

        // 5. Replacing the first pinned row with a direct chat keeps top-edge direct-link targeting intact.
        var directFirstOverview = overview
        if let tidx = directFirstOverview.tabs.firstIndex(where: { $0.id == "mix-first" }) {
            directFirstOverview.tabs[tidx].pinned = false
        }
        if let sidx = directFirstOverview.sidebar?.firstIndex(where: { $0.id == "mix-first" }) {
            directFirstOverview.sidebar?[sidx].pinnedPosition = nil
        }
        if let tidx = directFirstOverview.tabs.firstIndex(where: { $0.id == "shortcuts" }) {
            directFirstOverview.tabs[tidx].pinned = true
        }
        if let sidx = directFirstOverview.sidebar?.firstIndex(where: { $0.id == "shortcuts" }) {
            directFirstOverview.sidebar?[sidx].pinnedPosition = 0
        }
        account.hosts.computer(mac)?.applyOverview(directFirstOverview)
        try await Task.sleep(for: .milliseconds(80))
        let directRowID = "\(mac.rawValue)/tab/shortcuts/shortcuts"
        let expectedDirectTarget = HostStore.MissionDragTarget.row(id: directRowID, result: .link(session: "shortcuts"))
        _ = try await findPoint {
            coordinatorAfterPop.controller.callbacks.onResolveDropTarget("562", $0) == expectedDirectTarget
        }
    }
}

@MainActor
@Observable
private final class MountedGridState {
    var grid: TerminalGrid?
}

private struct MountedMissionRowHost: View {
    let row: SidebarRow
    let host: HostStore
    let gridState: MountedGridState
    let registry: DragFrameRegistry
    let liveGrid: (@MainActor () -> TerminalGrid?)?
    let onRegistered: @MainActor () -> Void

    var body: some View {
        SidebarSessionRow(
            row: row,
            host: host,
            grid: gridState.grid,
            liveGrid: liveGrid,
            onMenuBuilderChange: { id, token, builder in
                if let builder {
                    registry.menuBuilders[id] = .init(token: token, build: builder)
                    onRegistered()
                } else if registry.menuBuilders[id]?.token == token {
                    registry.menuBuilders.removeValue(forKey: id)
                }
            },
            open: {},
            started: { _ in }
        )
    }
}
