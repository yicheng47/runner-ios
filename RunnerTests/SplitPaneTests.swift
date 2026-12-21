import Foundation
import Testing
@testable import Runner

struct SplitPaneTests {
    @MainActor private static func makeHost(_ connection: MockConnection, start: Bool = false) async -> HostStore {
        let host = HostStore(
            computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        if start {
            host.start()
            for _ in 0..<200 where host.overview == nil || host.features.isEmpty {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return host
    }

    @Test func paneTreeConversionsAndRightSplitInsertion() {
        let nested = Companion.Pane.split(
            WireValue(.column),
            [0.3, 0.7],
            .leaf("a"),
            .split(WireValue(.row), [0.4, 0.6], .leaf("b"), .leaf("c"))
        )

        var counter = 0
        let converted = nested.actionPane {
            counter += 1
            return "node-\(counter)"
        }
        #expect(counter == 5)
        #expect(converted.overviewPane == nested)

        var splitCounter = 0
        let inserted = nested.insertingRight("d", beside: "b", newLeafID: "leaf-d") {
            splitCounter += 1
            return "split-\(splitCounter)"
        }
        guard case .split(let rootID, let rootDir, let rootSizes, let left, let right) = inserted,
              case .leaf(let leftID, let leftSession) = left,
              case .split(let rightID, let rightDir, let rightSizes, let innerSplit, let cLeaf) = right,
              case .split(let insertedID, let insertedDir, let insertedSizes, let bLeaf, let dLeaf) = innerSplit,
              case .leaf(let bID, let bSession) = bLeaf,
              case .leaf(let dID, let dSession) = dLeaf,
              case .leaf(let cID, let cSession) = cLeaf
        else {
            Issue.record("Expected nested right split around b")
            return
        }

        let ids = [rootID, leftID, rightID, insertedID, bID, dID, cID]
        #expect(Set(ids).count == 7)
        #expect(rootDir.effective == .column && rootSizes == [0.3, 0.7])
        #expect(leftSession == "a")
        #expect(rightDir.effective == .row && rightSizes == [0.4, 0.6])
        #expect(insertedDir.effective == .row && insertedSizes == [50, 50])
        #expect(bSession == "b" && dSession == "d" && dID == "leaf-d" && cSession == "c")

        let invalid = Companion.Pane.split(WireValue(.row), [0, -1], .leaf("x"), .leaf("y"))
        guard case .split(_, _, let repairedSizes, _, _) = invalid.actionPane() else {
            Issue.record("Expected repaired split sizes")
            return
        }
        #expect(repairedSizes == [50, 50])
    }

    @Test func panePruningCollapsesParentSplitToSibling() {
        let twoPane = Companion.Pane.split(WireValue(.row), [0.5, 0.5], .leaf("a"), .leaf("b"))
        #expect(twoPane.pruning("a") == .leaf("b"))
        #expect(twoPane.pruning("b") == .leaf("a"))

        let nested = Companion.Pane.split(
            WireValue(.column),
            [0.4, 0.6],
            .split(WireValue(.row), [0.5, 0.5], .leaf("a"), .leaf("b")),
            .leaf("c")
        )
        #expect(nested.pruning("b") == .split(WireValue(.column), [0.4, 0.6], .leaf("a"), .leaf("c")))
        #expect(nested.pruning("c") == .split(WireValue(.row), [0.5, 0.5], .leaf("a"), .leaf("b")))
        #expect(Companion.Pane.leaf("solo").pruning("solo") == nil)
    }

    @Test @MainActor func existingPaneCandidatesFilterAndPreserveNewestFirstOrder() async {
        let targetTab = MockData.tab("tab-current", project: "runner", name: "Current", panes: .leaf("c1"))
        let newerSame = MockData.tab("tab-newer", project: "runner", name: "", panes: .leaf("s-new"))
        let shellSame = MockData.tab("tab-shell", project: "runner", name: "", panes: .leaf("t-same"))
        let splitSame = MockData.tab("tab-split", project: "runner", name: "", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("s-split-a"), .leaf("s-split-b")))
        let nulledSplitSame = MockData.tab("tab-nulled", project: "runner", name: "", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("s-nulled"), .leaf(nil)))
        let drawerSame = MockData.tab("tab-drawer", project: "runner", name: "", panes: .leaf("s-drawer"), shells: ["sh-drawer"])
        let otherProject = MockData.tab("tab-other-proj", project: "web", name: "", panes: .leaf("s-other"))
        let noProject = MockData.tab("tab-nil-proj", project: nil, name: "", panes: .leaf("s-nil"))
        let archivedTab = MockData.tab("tab-archived", project: "runner", name: "", panes: .leaf("s-missing"))
        let missionTab = MockData.tab("tab-mission", project: "runner", name: "", panes: .leaf("m-agent"))

        let sessions: [String: Companion.Session] = [
            "c1": MockData.session("Current"),
            "s-new": MockData.session("Newer chat", runtime: "codex"),
            "t-same": MockData.session("zsh", kind: .shell, cwd: "/repos/runner"),
            "s-split-a": MockData.session("Split A"),
            "s-split-b": MockData.session("Split B"),
            "s-nulled": MockData.session("Nulled split"),
            "s-drawer": MockData.session("With drawer"),
            "sh-drawer": MockData.session("zsh", kind: .shell),
            "s-other": MockData.session("Other project"),
            "s-nil": MockData.session("No project chat"),
            "m-agent": MockData.session("Mission member", kind: .agent, runtime: "codex"),
        ]

        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner"), .init(id: "web", name: "web")],
            tabs: [targetTab, newerSame, shellSame, splitSame, nulledSplitSame, drawerSame, otherProject, noProject, archivedTab, missionTab],
            missions: [],
            sessions: sessions,
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        #expect(host.existingPaneCandidates(for: targetTab) == ["s-new", "t-same"])
        #expect(host.existingPaneCandidates(for: noProject) == [])

        let secondNoProject = MockData.tab("tab-nil-2", project: nil, name: "", panes: .leaf("s-nil-2"))
        await connection.update { value in
            value.tabs.insert(secondNoProject, at: 0)
            value.sessions["s-nil-2"] = MockData.session("No project 2")
        }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(host.existingPaneCandidates(for: noProject) == ["s-nil-2"])
    }

    @Test @MainActor func menuVisibilityAndFeatureGates() async {
        let singleTab = MockData.tab("tab-1", project: "runner", name: "", panes: .leaf("c1"))
        let splitTab = MockData.tab("tab-2", project: "runner", name: "Work", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c2"), .leaf("sh2")))
        let mixedDrawer = MockData.tab("tab-3", project: "runner", name: "", panes: .leaf("c3"), shells: ["sh3"])
        let archivedSplit = MockData.tab("tab-4", project: "runner", name: "", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c4"), .leaf("gone")))

        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [singleTab, splitTab, mixedDrawer, archivedSplit],
            missions: [],
            sessions: [
                "c1": MockData.session("Solo"),
                "c2": MockData.session("Split Chat"),
                "sh2": MockData.session("zsh", kind: .shell),
                "c3": MockData.session("With Drawer"),
                "sh3": MockData.session("zsh", kind: .shell),
                "c4": MockData.session("Half Archived"),
            ],
            sidebar: nil
        )
        let withoutLayout = MockConnection(overview: overview, features: ["stop", "resume", "fork", "rename", "archive", "pin", "close", "move"])
        let hostNoLayout = await Self.makeHost(withoutLayout, start: true)
        defer { Task { await hostNoLayout.stop() } }

        #expect(!hostNoLayout.hasPaneMenu(singleTab))
        #expect(hostNoLayout.hasPaneMenu(splitTab))
        #expect(!hostNoLayout.canAddPane(to: singleTab))
        #expect(!hostNoLayout.canMoveToOwnTab("c2", in: splitTab))
        #expect(!hostNoLayout.sessionMenu("c2", in: splitTab).contains(SidebarAction.moveToOwnTab))

        let withLayout = MockConnection(overview: overview)
        let host = await Self.makeHost(withLayout, start: true)
        defer { Task { await host.stop() } }

        #expect(host.hasPaneMenu(singleTab))
        #expect(host.canAddPane(to: singleTab))
        #expect(!host.canAddPane(to: mixedDrawer))
        #expect(!host.canMoveToOwnTab("c1", in: singleTab))
        #expect(host.canMoveToOwnTab("c2", in: splitTab))
        #expect(host.canMoveToOwnTab("sh2", in: splitTab))
        #expect(!host.canMoveToOwnTab("sh3", in: mixedDrawer))
        #expect(!host.canMoveToOwnTab("c4", in: archivedSplit))

        let expectedChat: [SidebarAction] = [.rename, .pin, .move, .fork, .moveToOwnTab, .stop, .archive]
        let expectedShell: [SidebarAction] = [.rename, .pin, .move, .moveToOwnTab, .close]
        #expect(host.sessionMenu("c2", in: splitTab) == expectedChat)
        #expect(host.sessionMenu("sh2", in: splitTab) == expectedShell)

        let chatMenuPage = GlassMenuPage.actions(host.sessionMenu("c2", in: splitTab)) { _ in }
        #expect(chatMenuPage.groups.first?.map(\.title) == ["Rename", "Pin", "Move to project", "Fork", "Move to its own tab"])
    }

    @Test @MainActor func startShellInSplitUsesActivePaneCwdGridAndPreservesTabName() async throws {
        let tab = MockData.tab("tab-1", project: "runner", name: "Fix tab menu", panes: .leaf("c1"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [tab],
            missions: [],
            sessions: ["c1": MockData.session("Solo", cwd: "/repos/runner/ios")],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let term = host.terminal("c1")
        term.attach(columns: 92, rows: 34)

        let destination = try await host.startShellInSplit(tab: tab, beside: "c1")
        guard case .terminal(let addedID) = destination else {
            Issue.record("Expected terminal destination")
            return
        }

        let requests = await connection.messages.filter { $0.requestName == "startShell" || $0.requestName == "layout" }
        guard requests.count == 2,
              case .startShell(let shellReq) = requests[0],
              case .layout(let layoutReq) = requests[1]
        else {
            Issue.record("Expected startShell followed by layout")
            return
        }

        #expect(shellReq.project == "runner" && shellReq.cwd == "/repos/runner/ios")
        #expect(shellReq.cols == 92 && shellReq.rows == 34)
        #expect(layoutReq.target == .init(kind: .tab, id: "tab-1"))
        #expect(layoutReq.project == "runner" && layoutReq.name == "Fix tab menu" && layoutReq.shells.isEmpty)
        let expectedPane = Companion.Pane.split(WireValue(Companion.SplitDirection.row), [50, 50], .leaf("c1"), .leaf(addedID.local))
        #expect(layoutReq.panes.overviewPane == expectedPane)
        let updatedTab = try #require(host.overview?.tabs.first { $0.id == "tab-1" })
        #expect(host.tabPaneIDs(updatedTab) == ["c1", addedID.local])
    }

    @Test @MainActor func startInSplitRetriesWithoutRestartingOnLayoutFailure() async throws {
        let tab = MockData.tab("tab-1", project: "runner", name: "Named tab", panes: .leaf("c1"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [tab],
            missions: [],
            sessions: ["c1": MockData.session("Claude", cwd: "/repos/runner")],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview, layoutFailures: 1)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let draft = NewSessionDraft(kind: .chat, runtime: "codex", project: "runner", folder: "/repos/runner")
        var failure: SessionPlacementFailure?
        do {
            _ = try await host.startInSplit(draft, grid: TerminalGrid(columns: 80, rows: 24), tab: tab, beside: "c1")
            Issue.record("Expected placement failure")
        } catch let error as SessionPlacementFailure {
            failure = error
        }

        let placement = try #require(failure?.placement)
        #expect(placement.kind == .split(beside: "c1"))
        let initialMessages = await connection.messages
        #expect(initialMessages.filter { $0.requestName == "startChat" }.count == 1)

        let retried = try await host.retryPlacement(placement)
        guard case .terminal(let placedID) = retried else {
            Issue.record("Expected terminal destination on retry")
            return
        }
        #expect(placedID.local == placement.session)
        let allMessages = await connection.messages
        #expect(allMessages.filter { $0.requestName == "startChat" }.count == 1)
        let layouts = allMessages.compactMap { if case .layout(let value) = $0 { value } else { nil } }
        #expect(layouts.count == 2)
        #expect(layouts.last?.target.id == "tab-1" && layouts.last?.name == "Named tab")
        let expectedPane = Companion.Pane.split(WireValue(Companion.SplitDirection.row), [50, 50], .leaf("c1"), .leaf(placement.session))
        #expect(layouts.last?.panes.overviewPane == expectedPane)
    }

    @Test @MainActor func startShellInSplitDoesNotStartShellWithoutLayoutFeature() async {
        let tab = MockData.tab("tab-1", project: "runner", name: "", panes: .leaf("c1"))
        let overview = Companion.Overview(projects: [.init(id: "runner", name: "runner")], tabs: [tab], missions: [], sessions: ["c1": MockData.session("Solo")], sidebar: nil)
        let connection = MockConnection(overview: overview, features: ["startShell", "startChat"])
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        await #expect(throws: (any Error).self) {
            _ = try await host.startShellInSplit(tab: tab, beside: "c1")
        }
        let messages = await connection.messages
        #expect(messages.filter { $0.requestName == "startShell" || $0.requestName == "layout" }.isEmpty)
    }

    @Test @MainActor func addExistingSessionSplitsIntoTabAndRemovesSourceTab() async {
        let mainTab = MockData.tab("tab-main", project: "runner", name: "Main Split", panes: .leaf("c1"))
        let sourceTab = MockData.tab("tab-old", project: "runner", name: "", panes: .leaf("codex-1"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [mainTab, sourceTab],
            missions: [],
            sessions: [
                "c1": MockData.session("Claude"),
                "codex-1": MockData.session("Codex", runtime: "codex"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let ok = await host.addExistingSession("codex-1", to: mainTab, beside: "c1")
        #expect(ok)
        #expect(host.overview?.tabs.map { $0.id } == ["tab-main"])
        let updated = host.overview?.tabs.first { $0.id == "tab-main" }
        #expect(updated?.name == "Main Split" && updated?.project == "runner")
        let expectedPane = Companion.Pane.split(WireValue(Companion.SplitDirection.row), [50, 50], .leaf("c1"), .leaf("codex-1"))
        #expect(updated?.panes == expectedPane)
    }

    @Test @MainActor func moveToOwnTabSendsOrderedLayoutsAndReconcilesSelection() async throws {
        let splitTab = MockData.tab(
            "tab-split",
            project: "runner",
            name: "Fix tab menu",
            panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("sh1"))
        )
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [splitTab],
            missions: [],
            sessions: [
                "c1": MockData.session("Claude"),
                "sh1": MockData.session("zsh", kind: .shell, cwd: "/repos/runner"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        var selection = TabPaneSelection(selected: "sh1")
        selection.reconcile(host.tabPaneIDs(splitTab))
        #expect(selection.selected == "sh1")

        let moved = await host.moveToOwnTab("sh1", from: splitTab)
        #expect(moved)

        let messages = await connection.messages
        let layouts = messages.compactMap { if case .layout(let value) = $0 { value } else { nil } }
        #expect(layouts.count == 2)

        let first = try #require(layouts.first)
        let second = try #require(layouts.last)
        #expect(first.target.id != "tab-split")
        #expect(first.project == "runner" && first.name.isEmpty && first.shells.isEmpty)
        #expect(first.panes.overviewPane == Companion.Pane.leaf("sh1"))

        #expect(second.target.id == "tab-split")
        #expect(second.project == "runner" && second.name == "Fix tab menu" && second.shells.isEmpty)
        #expect(second.panes.overviewPane == Companion.Pane.leaf("c1"))

        let remainingTab = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(remainingTab.name == "Fix tab menu" && remainingTab.panes == Companion.Pane.leaf("c1"))
        let newTab = try #require(host.overview?.tabs.first { $0.id == first.target.id })
        #expect(newTab.panes == Companion.Pane.leaf("sh1"))

        selection.reconcile(host.tabPaneIDs(remainingTab))
        #expect(selection.selected == "c1")
    }

    @Test @MainActor func moveToOwnTabReportsErrorWhenFirstLayoutFails() async {
        let splitTab = MockData.tab("tab-split", project: "runner", name: "Work", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [splitTab],
            missions: [],
            sessions: ["c1": MockData.session("One"), "c2": MockData.session("Two")],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview, layoutFailures: 1)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let moved = await host.moveToOwnTab("c2", from: splitTab)
        #expect(!moved)
        #expect(host.tabError(for: "tab-split") == "Placement failed")
        let messages = await connection.messages
        #expect(messages.filter { $0.requestName == "layout" }.count == 1)
    }

    @Test func glassMenuSupportsNestedTwoStepNavigation() {
        let existingPage = GlassMenuPage(
            groups: [[GlassMenuItem(id: "tab.existing.s1", leading: .symbol("message"), title: "Session 1") {}]],
            width: 300,
            groupTitles: [0: "Add to this tab"]
        )
        let addPage = GlassMenuPage(title: "Add a pane", groups: [[
            GlassMenuItem(id: "tab.addPane.chat", leading: .symbol("plus.bubble"), title: "New chat…") {},
            GlassMenuItem(id: "tab.addPane.terminal", leading: .symbol("terminal"), title: "New terminal") {},
            GlassMenuItem(id: "tab.addPane.existing", leading: .symbol("list.bullet"), title: "Existing session…", trailing: .chevron, next: existingPage) {},
        ]], width: 300)
        let root = GlassMenuPage(groups: [
            [
                GlassMenuItem(id: "tab.pane.c1", leading: .symbol("circle"), title: "Pane 1") {},
                GlassMenuItem(id: "tab.pane.c2", leading: .symbol("circle"), title: "Pane 2") {},
            ],
            [GlassMenuItem(id: "tab.addPane", leading: .symbol("plus"), title: "Add pane…", trailing: .chevron, next: addPage) {}]
        ], width: 300, scrollableGroups: [0: 240])

        #expect(root.showing([]).title == nil)
        #expect(root.showing(["tab.addPane"]).title == "Add a pane")
        #expect(root.showing(["tab.addPane", "tab.addPane.existing"]).groupTitles[0] == "Add to this tab")
        #expect(root.showing("tab.addPane").title == "Add a pane")
    }

    @Test @MainActor func existingPaneCandidatesOrderNewestFirstIgnoringPinAndSidebarOrder() async {
        let oldestPinned = "01J00000000000000000000001"
        let middleUnpinned = "01J00000000000000000000002"
        let newestUnpinned = "01J00000000000000000000003"
        let targetSession = "01J00000000000000000000004"

        let targetTab = MockData.tab("tab-target", project: "runner", name: "", panes: .leaf(targetSession))
        let pinnedTab = MockData.tab("tab-oldest", project: "runner", name: "", pinned: true, panes: .leaf(oldestPinned))
        let middleTab = MockData.tab("tab-middle", project: "runner", name: "", panes: .leaf(middleUnpinned))
        let newestTab = MockData.tab("tab-newest", project: "runner", name: "", panes: .leaf(newestUnpinned))

        let sessions: [String: Companion.Session] = [
            oldestPinned: MockData.session("Oldest pinned"),
            middleUnpinned: MockData.session("Middle reordered"),
            newestUnpinned: MockData.session("Newest unpinned", kind: .shell),
            targetSession: MockData.session("Target"),
        ]

        // Simulate daemon sidebar_order: pinned first, then reordered unpinned tabs.
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [pinnedTab, middleTab, targetTab, newestTab],
            missions: [],
            sessions: sessions,
            sidebar: [
                .init(kind: WireValue(.project), id: "runner", parent: nil, position: 0, pinnedPosition: nil),
                .init(kind: WireValue(.tab), id: "tab-oldest", parent: "runner", position: 10, pinnedPosition: 0),
                .init(kind: WireValue(.tab), id: "tab-middle", parent: "runner", position: 0, pinnedPosition: nil),
                .init(kind: WireValue(.tab), id: "tab-target", parent: "runner", position: 1, pinnedPosition: nil),
                .init(kind: WireValue(.tab), id: "tab-newest", parent: "runner", position: 2, pinnedPosition: nil),
            ]
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        #expect(host.existingPaneCandidates(for: targetTab) == [newestUnpinned, middleUnpinned, oldestPinned])

        await connection.update { value in
            value.tabs.reverse()
        }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(host.existingPaneCandidates(for: targetTab) == [newestUnpinned, middleUnpinned, oldestPinned])
    }

    @Test @MainActor func splitPlacementFailsWithoutReplayingOldTreeWhenTargetTabDisappearsInFlightAndOnRetry() async throws {
        let oldTab = MockData.tab("tab-old", project: "runner", name: "Old Tab", panes: .leaf("c1"))
        let destTab = MockData.tab("tab-dest", project: "runner", name: "Dest Tab", panes: .leaf("c0"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [oldTab, destTab],
            missions: [],
            sessions: [
                "c0": MockData.session("Dest chat"),
                "c1": MockData.session("Moved chat"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        await connection.hold("startChat")
        let draft = NewSessionDraft(kind: .chat, runtime: "codex", project: "runner", folder: "/repos/runner")
        let startTask = Task {
            try await host.startInSplit(draft, grid: TerminalGrid(columns: 80, rows: 24), tab: oldTab, beside: "c1")
        }
        for _ in 0..<200 {
            if await connection.messages.contains(where: { $0.requestName == "startChat" }) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        // Desktop moves c1 into tab-dest while startChat is in flight, deleting tab-old.
        await connection.update { value in
            value.tabs.removeAll { $0.id == "tab-old" }
            if let idx = value.tabs.firstIndex(where: { $0.id == "tab-dest" }) {
                value.tabs[idx].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("c0"), .leaf("c1"))
            }
        }
        for _ in 0..<200 where host.overview?.tabs.contains(where: { $0.id == "tab-old" }) == true {
            try? await Task.sleep(for: .milliseconds(5))
        }
        await connection.release()

        var failure: SessionPlacementFailure?
        do {
            _ = try await startTask.value
            Issue.record("Expected split placement failure after target tab vanished")
        } catch let error as SessionPlacementFailure {
            failure = error
        }

        let placement = try #require(failure?.placement)
        #expect(placement.kind == .split(beside: "c1") && !placement.session.isEmpty)
        let messagesAfterStart = await connection.messages
        #expect(messagesAfterStart.filter { $0.requestName == "layout" }.isEmpty)
        #expect(host.overview?.tabs.map(\.id) == ["tab-dest"])

        await #expect(throws: SessionPlacementFailure.self) {
            _ = try await host.retryPlacement(placement)
        }
        let messagesAfterRetry = await connection.messages
        #expect(messagesAfterRetry.filter { $0.requestName == "startChat" }.count == 1)
        #expect(messagesAfterRetry.filter { $0.requestName == "layout" }.isEmpty)
        #expect(host.overview?.tabs.map(\.id) == ["tab-dest"])
        #expect(host.overview?.tabs.first?.panes == .split(WireValue(.row), [0.5, 0.5], .leaf("c0"), .leaf("c1")))
    }

    @Test @MainActor func moveToOwnTabPreservesPendingCleanupOnSecondLayoutFailureAndRetriesOnlySourceCleanup() async throws {
        let splitTab = MockData.tab("tab-split", project: "runner", name: "Work", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [splitTab],
            missions: [],
            sessions: ["c1": MockData.session("One"), "c2": MockData.session("Two")],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        await connection.failLayoutAttempt(2)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let moved = await host.moveToOwnTab("c2", from: splitTab)
        #expect(!moved)
        #expect(host.tabError(for: "tab-split") == "Placement failed")
        let cleanup = try #require(host.pendingTabCleanups["tab-split"])
        #expect(cleanup.removedSession == "c2")

        let partialSource = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(partialSource.panes == .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf(nil)))
        #expect(host.overview?.tabs.contains(where: { $0.id != "tab-split" && $0.panes == .leaf("c2") }) == true)
        #expect(!host.canMoveToOwnTab("c2", in: partialSource))

        let retried = await host.retryTabCleanup(tab: "tab-split")
        #expect(retried)
        #expect(host.pendingTabCleanups["tab-split"] == nil)
        #expect(host.tabError(for: "tab-split") == nil)

        let cleanedSource = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(cleanedSource.panes == .leaf("c1") && cleanedSource.name == "Work" && cleanedSource.project == "runner")
        let layouts = await connection.messages.compactMap { if case .layout(let req) = $0 { req } else { nil } }
        #expect(layouts.count == 3)
        #expect(Set(layouts.map(\.target.id)).count == 2)
        #expect(layouts.last?.target.id == "tab-split" && layouts.last?.name == "Work")
    }

    @Test @MainActor func moveToOwnTabRecoversPendingCleanupAcrossDisconnectAndReconnect() async throws {
        let splitTab = MockData.tab("tab-split", project: "runner", name: "Split Work", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [splitTab],
            missions: [],
            sessions: ["c1": MockData.session("One"), "c2": MockData.session("Two")],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        await connection.hold("layout", onAttempt: 2)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let moveTask = Task { await host.moveToOwnTab("c2", from: splitTab) }
        for _ in 0..<200 {
            let layoutCount = await connection.messages.filter { $0.requestName == "layout" }.count
            if layoutCount == 2, await connection.held != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        await connection.state(.reconnecting)
        await connection.release(failure: ServiceFailure(code: "failed", message: "Disconnected"))
        let moved = await moveTask.value
        #expect(!moved)
        #expect(host.pendingTabCleanups["tab-split"] != nil)

        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        for _ in 0..<200 where host.state != .connected || !host.features.contains("layout") {
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(host.pendingTabCleanups["tab-split"] != nil)

        let recovered = await host.retryTabCleanup(tab: "tab-split")
        #expect(recovered)
        #expect(host.pendingTabCleanups["tab-split"] == nil)
        let cleaned = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(cleaned.panes == .leaf("c1") && cleaned.name == "Split Work")
        let layouts = await connection.messages.compactMap { if case .layout(let req) = $0 { req } else { nil } }
        #expect(layouts.count == 3)
        #expect(layouts.last?.target.id == "tab-split")
    }

    @Test @MainActor func pendingCleanupBlocksFurtherSplitMutationsUntilRecoveredInThreePaneSplit() async throws {
        let trioTab = MockData.tab(
            "tab-trio",
            project: "runner",
            name: "Trio",
            panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .split(WireValue(.column), [0.5, 0.5], .leaf("c2"), .leaf("c3")))
        )
        let candidateTab = MockData.tab("tab-candidate", project: "runner", name: "", panes: .leaf("c4"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [trioTab, candidateTab],
            missions: [],
            sessions: [
                "c1": MockData.session("One"),
                "c2": MockData.session("Two"),
                "c3": MockData.session("Three"),
                "c4": MockData.session("Four"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        await connection.failLayoutAttempt(2)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let firstMoved = await host.moveToOwnTab("c3", from: trioTab)
        #expect(!firstMoved)
        let cleanup = try #require(host.pendingTabCleanups["tab-trio"])
        #expect(cleanup.removedSession == "c3")

        let partialTab = try #require(host.overview?.tabs.first { $0.id == "tab-trio" })
        #expect(partialTab.panes == .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .split(WireValue(.column), [0.5, 0.5], .leaf("c2"), .leaf(nil))))
        #expect(!host.canMoveToOwnTab("c2", in: partialTab))
        #expect(!host.canMoveToOwnTab("c1", in: partialTab))
        #expect(!host.sessionMenu("c2", in: partialTab).contains(.moveToOwnTab))
        #expect(!host.canAddPane(to: partialTab))

        #expect(!(await host.moveToOwnTab("c2", from: partialTab)))
        #expect(!(await host.addExistingSession("c4", to: partialTab, beside: "c1")))
        do {
            _ = try await host.startInSplit(
                NewSessionDraft(kind: .chat, runtime: "codex", project: "runner", folder: ""),
                grid: TerminalGrid(columns: 80, rows: 24),
                tab: partialTab,
                beside: "c1"
            )
            Issue.record("Expected split start to be blocked while empty-slot cleanup is pending")
        } catch {}
        do {
            _ = try await host.retryPlacement(SessionPlacement(session: "c4", tab: partialTab, beside: "c1"))
            Issue.record("Expected split placement retry to be blocked while empty-slot cleanup is pending")
        } catch let failure as SessionPlacementFailure {
            #expect(failure.placement.tab == "tab-trio")
        }

        let blockedLayouts = await connection.messages.compactMap { if case .layout(let req) = $0 { req } else { nil } }
        #expect(blockedLayouts.count == 2)
        #expect(host.pendingTabCleanups["tab-trio"] == cleanup)

        #expect(await host.retryTabCleanup(tab: "tab-trio"))
        #expect(host.pendingTabCleanups["tab-trio"] == nil)

        let cleaned = try #require(host.overview?.tabs.first { $0.id == "tab-trio" })
        #expect(!cleaned.panes.hasEmptySlot)
        #expect(cleaned.panes == .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        #expect(cleaned.name == "Trio")
        #expect(host.overview?.tabs.filter { $0.panes == .leaf("c3") }.count == 1)
        #expect(host.overview?.tabs.filter { $0.panes == .leaf("c2") }.isEmpty == true)
        #expect(host.canMoveToOwnTab("c2", in: cleaned))
        #expect(host.canAddPane(to: cleaned))
        #expect(host.sessionMenu("c2", in: cleaned).contains(.moveToOwnTab))

        let finalLayouts = await connection.messages.compactMap { if case .layout(let req) = $0 { req } else { nil } }
        #expect(finalLayouts.count == 3)
        #expect(finalLayouts.last?.target.id == "tab-trio" && finalLayouts.last?.name == "Trio")
    }

    @Test @MainActor func singlePaneAndReducedSplitRenameKeepHeaderAndSidebarSynchronized() async throws {
        let chatTab = MockData.tab("tab-chat", project: "runner", name: "", panes: .leaf("c-solo"))
        let shellTab = MockData.tab("tab-shell", project: "runner", name: "", panes: .leaf("s-solo"))
        let splitTab = MockData.tab("tab-split", project: "runner", name: "Sprint", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [chatTab, shellTab, splitTab],
            missions: [],
            sessions: [
                "c-solo": MockData.session("Original Chat"),
                "s-solo": MockData.session("zsh", kind: .shell, cwd: "/repos/runner"),
                "c1": MockData.session("Pane One"),
                "c2": MockData.session("Pane Two"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        #expect(!host.renamesTab(for: chatTab))
        #expect(host.renameAlertTitle(for: "c-solo", in: chatTab) == "Rename chat")
        await host.performRename(session: "c-solo", in: chatTab, name: "Renamed Solo Chat")
        let updatedChatTab = try #require(host.overview?.tabs.first { $0.id == "tab-chat" })
        #expect(host.tabTitle(updatedChatTab) == "Renamed Solo Chat")
        #expect(host.sidebarRows.first { $0.localID == "c-solo" }?.title == "Renamed Solo Chat")

        #expect(!host.renamesTab(for: shellTab))
        #expect(host.renameAlertTitle(for: "s-solo", in: shellTab) == "Rename terminal")
        await host.performRename(session: "s-solo", in: shellTab, name: "Build Terminal")
        let updatedShellTab = try #require(host.overview?.tabs.first { $0.id == "tab-shell" })
        #expect(host.tabTitle(updatedShellTab) == "Build Terminal")
        #expect(host.sidebarRows.first { $0.localID == "s-solo" }?.title == "Build Terminal")

        #expect(await host.moveToOwnTab("c2", from: splitTab))
        let reducedTab = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(host.tabPaneIDs(reducedTab) == ["c1"])
        #expect(host.tabTitle(reducedTab) == "Sprint")
        #expect(host.sidebarRows.first { $0.node.id == "tab-split" }?.title == "Sprint")
        #expect(host.renamesTab(for: reducedTab))
        #expect(host.renameAlertTitle(for: "c1", in: reducedTab) == "Rename tab")

        await host.performRename(session: "c1", in: reducedTab, name: "Sprint Final")
        let renamedReducedTab = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(host.tabTitle(renamedReducedTab) == "Sprint Final")
        #expect(host.sidebarRows.first { $0.node.id == "tab-split" }?.title == "Sprint Final")

        let movedTab = try #require(host.overview?.tabs.first { $0.panes == .leaf("c2") })
        #expect(host.tabTitle(movedTab) == "Pane Two")
        #expect(host.sidebarRows.first { $0.localID == "c2" }?.title == "Pane Two")

        let renames = await connection.messages.compactMap { if case .rename(let req) = $0 { req } else { nil } }
        #expect(renames.count == 3)
        #expect(renames[0].target == .init(kind: .session, id: "c-solo") && renames[0].name == "Renamed Solo Chat")
        #expect(renames[1].target == .init(kind: .session, id: "s-solo") && renames[1].name == "Build Terminal")
        #expect(renames[2].target == .init(kind: .tab, id: "tab-split") && renames[2].name == "Sprint Final")
    }

    @Test @MainActor func heldMoveToOwnTabRejectsSplitStartAndRetryWithoutSpawning() async throws {
        let splitTab = MockData.tab("c1", project: "runner", name: "Split", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let candidateTab = MockData.tab("c3", project: "runner", name: "", panes: .leaf("c3"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [splitTab, candidateTab],
            missions: [],
            sessions: [
                "c1": MockData.session("One", cwd: "/repos/runner"),
                "c2": MockData.session("Two", cwd: "/repos/runner"),
                "c3": MockData.session("Three", cwd: "/repos/runner"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        await connection.hold("layout", onAttempt: 1)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }
        for _ in 0..<100 where host.projectPaths["runner"] == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }

        let messagesBeforeMove = await connection.messages.count
        let moveTask = Task { await host.moveToOwnTab("c2", from: splitTab) }
        for _ in 0..<200 {
            let layouts = await connection.messages.filter { $0.requestName == "layout" }.count
            if layouts == 1, await connection.held != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connection.held != nil)
        #expect(host.actingOnSidebar.contains("c1"))
        #expect(!host.canAddPane(to: splitTab))
        #expect(!host.canMoveToOwnTab("c1", in: splitTab))
        #expect(!host.sessionMenu("c1", in: splitTab).contains(.moveToOwnTab))

        do {
            _ = try await host.startInSplit(
                NewSessionDraft(kind: .chat, runtime: "codex", project: "runner", folder: "/repos/runner"),
                grid: TerminalGrid(columns: 80, rows: 24),
                tab: splitTab,
                beside: "c1"
            )
            Issue.record("Expected startInSplit to be rejected while moveToOwnTab layout #1 is in flight")
        } catch {}
        do {
            _ = try await host.startShellInSplit(tab: splitTab, beside: "c1")
            Issue.record("Expected startShellInSplit to be rejected while moveToOwnTab layout #1 is in flight")
        } catch {}
        #expect(!(await host.addExistingSession("c3", to: splitTab, beside: "c1")))
        do {
            _ = try await host.retryPlacement(SessionPlacement(session: "c-orphan", tab: splitTab, beside: "c1"))
            Issue.record("Expected retryPlacement to be rejected while moveToOwnTab layout #1 is in flight")
        } catch let failure as SessionPlacementFailure {
            #expect(failure.placement.session == "c-orphan")
        }

        let messagesDuringHold = await connection.messages.dropFirst(messagesBeforeMove)
        #expect(messagesDuringHold.filter { $0.requestName == "startChat" || $0.requestName == "startShell" || $0.requestName == "catalog" }.isEmpty)
        #expect(messagesDuringHold.filter { $0.requestName == "layout" }.count == 1)

        await connection.release()
        #expect(await moveTask.value)
        #expect(host.actingOnSidebar.isEmpty)
        let remaining = try #require(host.overview?.tabs.first { $0.id == "c1" })
        #expect(remaining.panes == .leaf("c1"))
        #expect(host.overview?.tabs.contains(where: { $0.id != "c1" && $0.panes == .leaf("c2") }) == true)
    }

    @Test @MainActor func heldSplitStartAndLayoutRejectMoveAddExistingAndCleanup() async throws {
        let splitTab = MockData.tab("tab-split", project: "runner", name: "Work", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let candidateTab = MockData.tab("tab-cand", project: "runner", name: "", panes: .leaf("c3"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [splitTab, candidateTab],
            missions: [],
            sessions: [
                "c1": MockData.session("One", cwd: "/repos/runner"),
                "c2": MockData.session("Two", cwd: "/repos/runner"),
                "c3": MockData.session("Three", cwd: "/repos/runner"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview)
        await connection.hold("startShell", onAttempt: 1)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        let shellTask = Task { try await host.startShellInSplit(tab: splitTab, beside: "c1") }
        for _ in 0..<200 {
            let starts = await connection.messages.filter { $0.requestName == "startShell" }.count
            if starts == 1, await connection.held != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connection.held != nil)
        #expect(host.actingOnSidebar.contains("tab-split"))
        #expect(!host.canMoveToOwnTab("c2", in: splitTab))
        #expect(!host.sessionMenu("c2", in: splitTab).contains(.moveToOwnTab))
        #expect(!host.canAddPane(to: splitTab))
        #expect(!(await host.moveToOwnTab("c2", from: splitTab)))
        #expect(!(await host.addExistingSession("c3", to: splitTab, beside: "c1")))
        #expect(!(await host.retryTabCleanup(tab: "tab-split")))
        #expect(await connection.messages.filter { $0.requestName == "layout" }.isEmpty)

        await connection.release()
        let destination = try await shellTask.value
        guard case .terminal(let shellID) = destination else {
            Issue.record("Expected terminal destination after held startShell resolves")
            return
        }
        #expect(host.actingOnSidebar.isEmpty)
        let afterShellTab = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(host.tabPaneIDs(afterShellTab) == ["c1", shellID.local, "c2"])

        let layoutsBeforeSecondStart = await connection.messages.filter { $0.requestName == "layout" }.count
        await connection.hold("layout", onAttempt: 1)
        let chatTask = Task {
            try await host.startInSplit(
                NewSessionDraft(kind: .chat, runtime: "codex", project: "runner", folder: "/repos/runner"),
                grid: TerminalGrid(columns: 80, rows: 24),
                tab: afterShellTab,
                beside: "c1"
            )
        }
        for _ in 0..<200 {
            let layouts = await connection.messages.filter { $0.requestName == "layout" }.count
            if layouts == layoutsBeforeSecondStart + 1, await connection.held != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connection.held != nil)
        #expect(host.actingOnSidebar.contains("tab-split"))
        #expect(!host.canMoveToOwnTab("c2", in: afterShellTab))
        #expect(!host.sessionMenu("c2", in: afterShellTab).contains(.moveToOwnTab))
        #expect(!host.canAddPane(to: afterShellTab))
        #expect(!(await host.moveToOwnTab("c2", from: afterShellTab)))
        #expect(!(await host.addExistingSession("c3", to: afterShellTab, beside: "c1")))
        #expect(!(await host.retryTabCleanup(tab: "tab-split")))
        #expect(await connection.messages.filter { $0.requestName == "layout" }.count == layoutsBeforeSecondStart + 1)

        await connection.release()
        let chatDestination = try await chatTask.value
        guard case .terminal(let chatID) = chatDestination else {
            Issue.record("Expected terminal destination after held split layout resolves")
            return
        }
        #expect(host.actingOnSidebar.isEmpty)
        let updatedTab = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(host.tabPaneIDs(updatedTab) == ["c1", chatID.local, shellID.local, "c2"])
        #expect(await host.moveToOwnTab("c2", from: updatedTab))
        let afterMove = try #require(host.overview?.tabs.first { $0.id == "tab-split" })
        #expect(host.tabPaneIDs(afterMove) == ["c1", chatID.local, shellID.local])
    }

    @Test @MainActor func heldRetrySplitPlacementRejectsMoveAndSharedTabSessionIDMovesOut() async throws {
        let sharedTab = MockData.tab("c1", project: "runner", name: "Work", panes: .split(WireValue(.row), [0.5, 0.5], .leaf("c1"), .leaf("c2")))
        let candidateTab = MockData.tab("c3", project: "runner", name: "", panes: .leaf("c3"))
        let overview = Companion.Overview(
            projects: [.init(id: "runner", name: "runner")],
            tabs: [sharedTab, candidateTab],
            missions: [],
            sessions: [
                "c1": MockData.session("One", cwd: "/repos/runner"),
                "c2": MockData.session("Two", cwd: "/repos/runner"),
                "c3": MockData.session("Three", cwd: "/repos/runner"),
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview, layoutFailures: 1)
        let host = await Self.makeHost(connection, start: true)
        defer { Task { await host.stop() } }

        var placement: SessionPlacement?
        do {
            _ = try await host.startInSplit(
                NewSessionDraft(kind: .chat, runtime: "codex", project: "runner", folder: "/repos/runner"),
                grid: TerminalGrid(columns: 80, rows: 24),
                tab: sharedTab,
                beside: "c1"
            )
            Issue.record("Expected initial placement failure")
        } catch let failure as SessionPlacementFailure {
            placement = failure.placement
        }
        let retry = try #require(placement)

        await connection.hold("layout", onAttempt: 1)
        let retryTask = Task { try await host.retryPlacement(retry) }
        for _ in 0..<200 {
            let layouts = await connection.messages.filter { $0.requestName == "layout" }.count
            if layouts == 2, await connection.held != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connection.held != nil)
        #expect(host.actingOnSidebar.contains("c1"))
        #expect(!host.canMoveToOwnTab("c2", in: sharedTab))
        #expect(!(await host.moveToOwnTab("c2", from: sharedTab)))
        #expect(!(await host.addExistingSession("c3", to: sharedTab, beside: "c1")))
        #expect(!(await host.retryTabCleanup(tab: "c1")))
        #expect(await connection.messages.filter { $0.requestName == "layout" }.count == 2)

        await connection.release()
        _ = try await retryTask.value
        #expect(host.actingOnSidebar.isEmpty)

        let updatedShared = try #require(host.overview?.tabs.first { $0.id == "c1" })
        #expect(await host.moveToOwnTab("c1", from: updatedShared))
        let survivingShared = try #require(host.overview?.tabs.first { $0.id == "c1" })
        #expect(host.tabPaneIDs(survivingShared) == [retry.session, "c2"])
        #expect(host.overview?.tabs.contains(where: { $0.id != "c1" && $0.panes == .leaf("c1") }) == true)
    }
}
