import Foundation
import Testing
@testable import Runner

@MainActor struct TabPaneTests {
    private func host(_ overview: Companion.Overview) -> HostStore {
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil,
                             connection: MockConnection(overview: overview))
        host.applyOverview(overview)
        return host
    }
    @Test func paneOrderIsDepthFirstThenDrawersAndSkipsMissingSessions() throws {
        var overview = MockData.overview(for: MockData.mac)
        let index = try #require(overview.tabs.firstIndex { $0.id == "quill-index" })
        overview.tabs[index].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("quill-index"), .split(WireValue(.column), [0.5, 0.5], .leaf("missing"), .leaf("quill-notes")))
        overview.tabs[index].shells = ["quill-shell", "old-shell", "missing-drawer"]
        let host = host(overview), tab = overview.tabs[index]
        #expect(host.tabPaneIDs(tab) == ["quill-index", "quill-notes", "quill-shell", "old-shell"])
        #expect(host.paneTab("quill-shell")?.id == "quill-index")
        #expect(host.hasPaneMenu(tab))
        #expect(host.paneState("quill-index") == "Working" && host.paneState("quill-notes") == "Needs you")
        #expect(host.paneState("quill-shell") == "Idle" && host.paneState("old-shell") == "Stopped")
        #expect(host.paneState("release") == "Finished")
        #expect(host.paneIndicator("quill-index", selected: "quill-index") == .selected)
        #expect(host.paneIndicator("quill-notes", selected: "quill-index") == .status(.approval))
        #expect(host.paneIndicator("old-shell", selected: "quill-index") == .status(.stopped))
        #expect(host.paneIndicator("old-shell", selected: "old-shell") == .selected)
        #expect(host.anotherPaneNeedsYou(tab, selected: "quill-index"))
        #expect(!host.anotherPaneNeedsYou(tab, selected: "quill-notes"))
        host.markRead("release")
        #expect(host.paneState("release") == "Idle")
    }
    @Test func singlePaneDrawerAndDrawerOnlyMenuConditions() throws {
        let overview = MockData.overview(for: MockData.mac), host = host(overview)
        var tab = try #require(overview.tabs.first { $0.id == "shortcuts" })
        tab.name = ""
        #expect(host.tabTitle(tab) == "Fix tab menu shortcuts")
        #expect(!host.hasPaneMenu(tab))
        tab.shells = ["shell"]
        #expect(host.hasPaneMenu(tab) && host.tabPaneIDs(tab) == ["shortcuts", "shell"])
        tab.panes = .leaf(nil)
        #expect(host.hasPaneMenu(tab) && host.tabPaneIDs(tab) == ["shell"])
        tab.shells = ["missing"]
        #expect(!host.hasPaneMenu(tab) && host.tabPaneIDs(tab).isEmpty)
    }
    @Test func terminalFollowsTheSameSessionWhenItsTabIsReplaced() {
        let session = "fork"
        let initial = MockData.tab("initial", project: "runner", name: "", panes: .leaf(session))
        let replacement = MockData.tab("replacement", project: "runner", name: "", panes: .leaf(session))
        var overview = MockData.overview(tabs: [initial], sessions: [session: MockData.session("Fork")])
        let host = host(overview)
        #expect(host.terminalTab(keeping: initial.id, selected: session)?.id == initial.id)

        overview.tabs = [replacement]
        host.applyOverview(overview)
        #expect(host.terminalTab(keeping: initial.id, selected: session)?.id == replacement.id)
        #expect(host.tabPaneIDs(replacement) == [session])

        overview.tabs = []
        overview.sessions = [:]
        host.applyOverview(overview)
        #expect(host.terminalTab(keeping: replacement.id, selected: session) == nil)
    }
    @Test func terminalKeepsTheOriginalSplitWhenAnotherPaneRemains() {
        let moved = "moved", remaining = "remaining"
        let original = MockData.tab("original", project: "runner", name: "", panes: .leaf(remaining))
        let newTab = MockData.tab("new-tab", project: "runner", name: "", panes: .leaf(moved))
        let host = host(MockData.overview(tabs: [original, newTab], sessions: [
            moved: MockData.session("Moved"),
            remaining: MockData.session("Remaining")
        ]))
        #expect(host.terminalTab(keeping: original.id, selected: moved)?.id == original.id)
        #expect(host.tabPaneIDs(original) == [remaining])
    }
    @Test func inboxSelectionStaysExplicitAndRemovalSelectsNextThenWraps() {
        var selection = TabPaneSelection(selected: "b")
        selection.reconcile(["a", "b", "c", "drawer"])
        #expect(selection.selected == "b")
        selection.reconcile(["a", "c", "drawer"])
        #expect(selection.selected == "c")
        selection.selected = "drawer"
        selection.reconcile(["a", "c"])
        #expect(selection.selected == "a")
        selection.reconcile(["c"])
        #expect(selection.selected == "c")
        #expect(selection.resolved(in: []) == nil)
    }
    @Test func fallbackSkipsSeveralRemovedPanesAndPreservesSurvivingSelection() {
        var selection = TabPaneSelection(selected: "b")
        selection.reconcile(["a", "b", "c", "d"])
        #expect(selection.resolved(in: ["a", "d"]) == "d")
        selection.reconcile(["a", "d"])
        selection.reconcile(["d", "a", "new"])
        #expect(selection.selected == "d")
        selection.reconcile(["new"])
        #expect(selection.selected == "new")
    }
    @Test func sessionsUsesAttentionButInboxCanOpenAnotherPane() throws {
        let overview = MockData.overview(for: MockData.mac), host = host(overview)
        let row = try #require(host.sidebarRows.first { $0.node.id == "quill-index" })
        #expect(row.localID == "quill-notes" && row.section == .needsYou)
        var inbox = TabPaneSelection(selected: "quill-index")
        inbox.reconcile(host.tabPaneIDs(try #require(host.paneTab("quill-index"))))
        #expect(inbox.selected == "quill-index")
    }
    @Test func closingAndArchivingPanesKeepTabIdentityUntilLastPane() async throws {
        let overview = MockData.overview(for: MockData.mac)
        let connection = MockConnection(overview: overview)
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        defer { Task { await host.stop() } }
        var selection = TabPaneSelection(selected: "quill-notes")
        let tabID = "quill-index"
        var tab = try #require(host.overview?.tabs.first { $0.id == tabID })
        selection.reconcile(host.tabPaneIDs(tab))
        await host.actOnTab(.rename, tab: tabID, name: "Review")
        await host.actOnTab(.pin, tab: tabID)
        #expect(host.overview?.sessions["quill-notes"]?.title == "Review reading notes")
        _ = await host.actOnChat(.archive, session: "quill-notes")
        tab = try #require(host.overview?.tabs.first { $0.id == tabID })
        selection.reconcile(host.tabPaneIDs(tab))
        #expect(selection.selected == "quill-shell" && tab.name == "Review" && tab.pinned)
        #expect(host.hasPaneMenu(tab))
        await host.actOnShell(.close, session: "quill-shell")
        tab = try #require(host.overview?.tabs.first { $0.id == tabID })
        selection.reconcile(host.tabPaneIDs(tab))
        #expect(selection.selected == "quill-index" && host.hasPaneMenu(tab))
        _ = await host.actOnChat(.archive, session: "quill-index")
        #expect(host.overview?.tabs.contains { $0.id == tabID } == false)
    }
}
