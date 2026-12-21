import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct LinkGroupCollapseTests {
    private let mac = MockData.mac
    private let pc = MockData.pc

    private func started(
        _ overview: Companion.Overview? = nil,
        features: [String] = MockConnection.features
    ) async throws -> (host: HostStore, connection: MockConnection) {
        let value = overview ?? MockData.overview(for: mac)
        let connection = MockConnection(overview: value, features: features)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        for _ in 0..<200 where host.overview == nil || (host.features.isEmpty && !features.isEmpty) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview != nil)
        return (host, connection)
    }

    private func row(
        id: String,
        kind: SidebarRow.Kind = .mission,
        glyph: StatusGlyphKind = .idle,
        stopped: Bool = false
    ) -> SidebarRow {
        let destination: AppDestination = kind == .mission
            ? .mission(.init(host: mac, local: id))
            : .terminal(.init(host: mac, local: id))
        let node = Companion.ActionTarget(kind: kind == .mission ? .mission : .tab, id: id)
        return SidebarRow(
            destination: destination,
            node: node,
            title: id,
            project: "runner",
            projectName: "runner",
            kind: kind,
            runtime: kind == .mission ? nil : .claude,
            pinned: false,
            stopped: stopped,
            section: .idle,
            active: !stopped,
            glyph: glyph
        )
    }

    @Test func linkGroupOpenStateDefaultsPersistsIsolatesAcrossComputersAndSharesAcrossSurfaces() async throws {
        let suite = "LinkGroupCollapseTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts
        let macHost = try #require(store.computer(mac))

        // Defaults to expanded for every tab on every computer.
        #expect(store.isLinkGroupOpen("spec", on: mac))
        #expect(store.isLinkGroupOpen("spec", on: pc))

        // Toggle collapses and persists under sessionsOpen.v1["linkGroup:<tabID>"].
        store.toggleLinkGroup("spec", on: mac)
        #expect(!store.isLinkGroupOpen("spec", on: mac))
        #expect(store.isLinkGroupOpen("spec", on: pc), "collapse state isolates per computer")

        let persisted = defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]]
        #expect(persisted?[mac.rawValue]?["linkGroup:spec"] == false)

        // Fresh Hosts instance on the same UserDefaults restores collapsed state.
        let reloaded = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        #expect(!reloaded.isLinkGroupOpen("spec", on: mac))
        #expect(reloaded.isLinkGroupOpen("spec", on: pc))

        // Explicit setter and toggle round-trip across computers independently.
        store.setLinkGroupOpen(false, tabID: "spec", on: pc)
        store.toggleLinkGroup("spec", on: mac)
        #expect(store.isLinkGroupOpen("spec", on: mac))
        #expect(!store.isLinkGroupOpen("spec", on: pc))

        // Shared across Pinned, Projects and Active via the same head.node.id.
        store.setLinkGroupOpen(false, tabID: "spec", on: mac)
        let projectItem = try #require(macHost.unpinnedItems("runner").first { $0.head.node.id == "spec" })
        let activeItem = try #require(macHost.activeItems.first { $0.head.node.id == "spec" })
        #expect(projectItem.head.node.id == activeItem.head.node.id)
        #expect(!store.isLinkGroupOpen(projectItem.head.node.id, on: mac))
        #expect(!store.isLinkGroupOpen(activeItem.head.node.id, on: mac))

        // Active AGENTS count remains inclusive of collapsed linked missions (excluding pinned rows shown in PINNED).
        let activeAgentItems = macHost.activeSidebar.agents
        #expect(activeAgentItems.flatMap(\.rows).map(\.localID).contains("701"))
        #expect(activeAgentItems.filter { $0.head.project == "runner" }.flatMap(\.rows).count == 3)

        // Pinning moves the group to Pinned while preserving the exact same collapse key.
        #expect(await macHost.actOnMission(.pin, mission: "701"))
        let pinnedItem = try #require(macHost.pinnedItems.first { $0.head.node.id == "spec" })
        #expect(pinnedItem.linked.map(\.localID) == ["701"])
        #expect(!store.isLinkGroupOpen(pinnedItem.head.node.id, on: mac))
    }

    @Test func sidebarItemLinkedRollupPriorityOrderTiesAndHeadExclusion() async throws {
        // Head's own status is excluded even when head is errored or needs approval.
        let quietWithErrorHead = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .error),
            linked: [
                row(id: "m1", glyph: .idle),
                row(id: "m2", glyph: .stopped, stopped: true)
            ]
        )
        #expect(quietWithErrorHead.linkedRollupGlyph == nil)
        #expect(SidebarItem(head: row(id: "solo", kind: .chat, glyph: .approval), linked: []).linkedRollupGlyph == nil)

        // Unread (P2) outranks quiet (P0).
        let unread = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .stopped, stopped: true), row(id: "m2", glyph: .unread)]
        )
        #expect(unread.linkedRollupGlyph == .unread)

        // Working & Interrupted (P3) outrank unread (P2); ties pick first linked mission.
        let workingOverUnread = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .unread), row(id: "m2", glyph: .working)]
        )
        #expect(workingOverUnread.linkedRollupGlyph == .working)

        let interruptedFirst = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .interrupted), row(id: "m2", glyph: .working)]
        )
        #expect(interruptedFirst.linkedRollupGlyph == .interrupted)

        let workingFirst = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .working), row(id: "m2", glyph: .interrupted)]
        )
        #expect(workingFirst.linkedRollupGlyph == .working)

        // Needs you (P4: approval/answer/needsYou) outranks P3; ties pick first mission.
        let approvalOverWorking = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .working), row(id: "m2", glyph: .approval), row(id: "m3", glyph: .answer)]
        )
        #expect(approvalOverWorking.linkedRollupGlyph == .approval)

        let answerFirst = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .answer), row(id: "m2", glyph: .approval), row(id: "m3", glyph: .needsYou)]
        )
        #expect(answerFirst.linkedRollupGlyph == .answer)

        let genericNeedsYou = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .interrupted), row(id: "m2", glyph: .needsYou)]
        )
        #expect(genericNeedsYou.linkedRollupGlyph == .needsYou)

        // Error (P5) outranks everything.
        let errorOverAll = SidebarItem(
            head: row(id: "chat", kind: .chat, glyph: .idle),
            linked: [row(id: "m1", glyph: .approval), row(id: "m2", glyph: .working), row(id: "m3", glyph: .error)]
        )
        #expect(errorOverAll.linkedRollupGlyph == .error)

        // Verify live HostStore projection mirrors rollup across overview updates.
        var overview = MockData.overview(for: mac)
        let (host, _) = try await started(overview)
        defer { Task { await host.stop() } }
        #expect(host.sidebarItem(for: "\(mac.rawValue)/tab/spec/spec")?.linkedRollupGlyph == .working)

        overview.sessions["spec"]?.status = WireValue(.error)
        overview.sessions["spec"]?.errorAcknowledged = false
        for id in ["701-lead", "701-coder", "701-reviewer"] {
            overview.sessions[id]?.status = WireValue(.stopped)
        }
        host.applyOverview(overview)
        let quietSpec = try #require(host.sidebarItem(for: "\(mac.rawValue)/tab/spec/spec"))
        #expect(quietSpec.head.glyph == .error)
        #expect(quietSpec.linkedRollupGlyph == nil)
    }

    @Test func groupTintAndLinkPositionCollapsedHeadGeometry() {
        #expect(LinkPosition.head.isHead)
        #expect(LinkPosition.collapsedHead.isHead)
        #expect(!LinkPosition.middle.isHead)
        #expect(!LinkPosition.last.isHead)

        let headTint = GroupTint(position: .head)
        let middleTint = GroupTint(position: .middle)
        let lastTint = GroupTint(position: .last)
        let collapsedTint = GroupTint(position: .collapsedHead)

        #expect(headTint.topRadius == 12 && headTint.bottomRadius == 0)
        #expect(middleTint.topRadius == 0 && middleTint.bottomRadius == 0)
        #expect(lastTint.topRadius == 0 && lastTint.bottomRadius == 12)
        #expect(collapsedTint.topRadius == 12 && collapsedTint.bottomRadius == 12)

        let rect = CGRect(x: 0, y: 0, width: 370, height: 60)
        let collapsedPath = collapsedTint.path(in: rect)
        let headPath = headTint.path(in: rect)
        #expect(!collapsedPath.isEmpty)
        #expect(collapsedPath.boundingRect.integral == rect.integral)
        // Bottom corners of collapsedHead are rounded (point at exact bottom-left corner lies outside),
        // whereas expanded head has square bottom corners (bottom-left inset stays inside).
        let bottomLeftCorner = CGPoint(x: 0.5, y: rect.maxY - 0.5)
        let topLeftCorner = CGPoint(x: 0.5, y: 0.5)
        #expect(!collapsedPath.contains(topLeftCorner))
        #expect(!collapsedPath.contains(bottomLeftCorner))
        #expect(!headPath.contains(topLeftCorner))
        #expect(headPath.contains(bottomLeftCorner))
    }

    @Test func chatGlassMenuCollapseExpandPresencePlacementSplitTabsAndFeatureGating() async throws {
        let suite = "LinkGroupGlassMenu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)

        // 1. Normal grouped chat ("spec" has linked mission "701"): shipped rowMenuPage places Collapse missions
        //    at end of group 1 after Fork, neutral styling, and toggles persisted Hosts state.
        let specItem = try #require(host.sidebarItem(for: "\(mac.rawValue)/tab/spec/spec"))
        #expect(SidebarSessionRow.hasRowMenu(for: specItem.head, host: host, linkedCount: specItem.linked.count))
        let expandedPage = SidebarSessionRow.rowMenuPage(
            for: specItem.head,
            host: host,
            store: store,
            linkedCount: specItem.linked.count,
            grid: nil
        )
        #expect(expandedPage.groups.map { $0.map(\.id) } == [
            ["menu.rename", "menu.pin", "menu.move", "menu.fork", "menu.toggleLinkGroup"],
            ["menu.stop"],
            ["menu.archive"]
        ])
        let collapseItem = try #require(expandedPage.groups[0].last)
        #expect(collapseItem.title == "Collapse missions")
        #expect(!collapseItem.danger)
        #expect(collapseItem.titleColor == nil)
        #expect(collapseItem.trailing == .none)
        #expect(collapseItem.enabled)
        collapseItem.action()
        #expect(!store.isLinkGroupOpen("spec", on: mac))
        #expect(!Hosts(defaults: defaults, keychain: KeychainStore(service: suite)).isLinkGroupOpen("spec", on: mac))

        let collapsedPage = SidebarSessionRow.rowMenuPage(
            for: specItem.head,
            host: host,
            store: store,
            linkedCount: specItem.linked.count,
            grid: nil
        )
        let expandItem = try #require(collapsedPage.groups[0].last)
        #expect(expandItem.title == "Expand missions")
        expandItem.action()
        #expect(store.isLinkGroupOpen("spec", on: mac))
        #expect(Hosts(defaults: defaults, keychain: KeychainStore(service: suite)).isLinkGroupOpen("spec", on: mac))

        // 2. Non-grouped chat ("release") and flat Search row ("spec" with linkedCount: 0) omit Collapse/Expand.
        let ungroupedItem = try #require(host.sidebarItem(for: "\(mac.rawValue)/tab/release/release"))
        #expect(ungroupedItem.linked.isEmpty)
        let ungroupedPage = SidebarSessionRow.rowMenuPage(
            for: ungroupedItem.head,
            host: host,
            store: store,
            linkedCount: 0,
            grid: nil
        )
        #expect(!ungroupedPage.groups.flatMap { $0 }.contains { $0.id == "menu.toggleLinkGroup" })
        let flatSearchSpecPage = SidebarSessionRow.rowMenuPage(
            for: specItem.head,
            host: host,
            store: store,
            linkedCount: 0,
            grid: nil
        )
        #expect(!flatSearchSpecPage.groups.flatMap { $0 }.contains { $0.id == "menu.toggleLinkGroup" })

        // 3. Split-tab head carrying a linked mission includes Collapse/Expand at end of group 1 and persists.
        await connection.update { overview in
            if let idx = overview.missions.firstIndex(where: { $0.id == "701" }) {
                overview.missions[idx].project = "quill"
                overview.missions[idx].linkedChat = .init(sessionId: "quill-index", title: "Update book index", archived: false, reports: true)
            }
            if let nodeIdx = overview.sidebar?.firstIndex(where: { $0.id == "701" }) {
                overview.sidebar?[nodeIdx].parent = "quill"
            }
        }
        for _ in 0..<40 where host.sidebarItem(for: "\(mac.rawValue)/tab/quill-index/")?.linked.isEmpty != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        let splitItem = try #require(host.sidebarItem(for: "\(mac.rawValue)/tab/quill-index/"))
        #expect(splitItem.head.isSplit && splitItem.linked.map(\.localID) == ["701"])
        #expect(SidebarSessionRow.hasRowMenu(for: splitItem.head, host: host, linkedCount: splitItem.linked.count))
        let splitPage = SidebarSessionRow.rowMenuPage(
            for: splitItem.head,
            host: host,
            store: store,
            linkedCount: splitItem.linked.count,
            grid: nil
        )
        #expect(splitPage.groups.map { $0.map(\.id) } == [
            ["menu.rename", "menu.pin", "menu.move", "menu.toggleLinkGroup"]
        ])
        try #require(splitPage.groups[0].last).action()
        #expect(!store.isLinkGroupOpen("quill-index", on: mac))

        // 4. Host with zero features still exposes Collapse/Expand on both single and split grouped heads,
        //    while hiding the menu on ungrouped chats.
        var splitOverview = MockData.overview(for: mac)
        if let idx = splitOverview.missions.firstIndex(where: { $0.id == "562" }) {
            splitOverview.missions[idx].project = "quill"
            splitOverview.missions[idx].pinned = false
            splitOverview.missions[idx].linkedChat = .init(sessionId: "quill-index", title: "Update book index", archived: false, reports: true)
        }
        if let nodeIdx = splitOverview.sidebar?.firstIndex(where: { $0.id == "562" }) {
            splitOverview.sidebar?[nodeIdx].parent = "quill"
            splitOverview.sidebar?[nodeIdx].pinnedPosition = nil
        }
        let zeroSuite = "LinkGroupZeroFeatures.\(UUID().uuidString)"
        let zeroDefaults = UserDefaults(suiteName: zeroSuite)!
        defer { zeroDefaults.removePersistentDomain(forName: zeroSuite) }
        let zeroAccount = try await MockAccount(
            [.init(id: mac, name: "MacBook Pro", overview: splitOverview, features: [])],
            defaults: zeroDefaults
        ).start()
        defer { zeroAccount.finish() }
        let zeroStore = zeroAccount.hosts
        let zeroHost = try #require(zeroStore.computer(mac))

        let zeroSpec = try #require(zeroHost.sidebarItem(for: "\(mac.rawValue)/tab/spec/spec"))
        let zeroSplit = try #require(zeroHost.sidebarItem(for: "\(mac.rawValue)/tab/quill-index/"))
        let zeroUngrouped = try #require(zeroHost.sidebarItem(for: "\(mac.rawValue)/tab/release/release"))
        #expect(zeroHost.actions(for: zeroSpec.head).isEmpty)
        #expect(zeroHost.actions(for: zeroSplit.head).isEmpty)
        #expect(SidebarSessionRow.hasRowMenu(for: zeroSpec.head, host: zeroHost, linkedCount: zeroSpec.linked.count))
        #expect(SidebarSessionRow.hasRowMenu(for: zeroSplit.head, host: zeroHost, linkedCount: zeroSplit.linked.count))
        #expect(!SidebarSessionRow.hasRowMenu(for: zeroUngrouped.head, host: zeroHost, linkedCount: zeroUngrouped.linked.count))

        let zeroSpecPage = SidebarSessionRow.rowMenuPage(
            for: zeroSpec.head,
            host: zeroHost,
            store: zeroStore,
            linkedCount: zeroSpec.linked.count,
            grid: nil
        )
        #expect(!zeroSpecPage.isEmpty)
        #expect(zeroSpecPage.groups.map { $0.map(\.id) } == [["menu.toggleLinkGroup"]])
        zeroSpecPage.groups[0][0].action()
        #expect(!zeroStore.isLinkGroupOpen("spec", on: mac))

        let zeroSplitPage = SidebarSessionRow.rowMenuPage(
            for: zeroSplit.head,
            host: zeroHost,
            store: zeroStore,
            linkedCount: zeroSplit.linked.count,
            grid: nil
        )
        #expect(zeroSplitPage.groups.map { $0.map(\.id) } == [["menu.toggleLinkGroup"]])
        zeroSplitPage.groups[0][0].action()
        #expect(!zeroStore.isLinkGroupOpen("quill-index", on: mac))

        let zeroUngroupedPage = SidebarSessionRow.rowMenuPage(
            for: zeroUngrouped.head,
            host: zeroHost,
            store: zeroStore,
            linkedCount: zeroUngrouped.linked.count,
            grid: nil
        )
        #expect(zeroUngroupedPage.isEmpty)

        // 5. Host with only stop/archive (no group-1 remote features) keeps toggle in group 1 ahead of Stop/Archive.
        let stopOnlyAccount = try await MockAccount(
            [.init(id: mac, name: "MacBook Pro", overview: MockData.overview(for: mac), features: ["stop", "archive"])],
            defaults: zeroDefaults
        ).start()
        defer { stopOnlyAccount.finish() }
        let stopOnlyHost = try #require(stopOnlyAccount.hosts.computer(mac))
        let stopOnlySpec = try #require(stopOnlyHost.sidebarItem(for: "\(mac.rawValue)/tab/spec/spec"))
        let stopOnlyPage = SidebarSessionRow.rowMenuPage(
            for: stopOnlySpec.head,
            host: stopOnlyHost,
            store: stopOnlyAccount.hosts,
            linkedCount: stopOnlySpec.linked.count,
            grid: nil
        )
        #expect(stopOnlyPage.groups.map { $0.map(\.id) } == [
            ["menu.toggleLinkGroup"],
            ["menu.stop"],
            ["menu.archive"]
        ])
        #expect(stopOnlyPage.groups[0][0].title == "Expand missions")
    }

    @Test func autoExpandOnDragLinkSplitTabChooserAndMenuLinkOnlyOnSuccess() async throws {
        let suite = "LinkGroupAutoExpand.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)

        // 1. Single-chat drag-drop onto collapsed "spec": failure keeps it collapsed, success auto-expands & persists.
        store.setLinkGroupOpen(false, tabID: "spec", on: mac)
        await connection.setFailure(ServiceFailure(code: "failed", message: "Rejected"))
        let failedDrag = await store.linkMission("562", to: "spec", on: host)
        #expect(!failedDrag)
        #expect(!store.isLinkGroupOpen("spec", on: mac), "failed link must not auto-expand")

        await connection.setFailure(nil)
        let succeededDrag = await store.linkMission("562", to: "spec", on: host)
        #expect(succeededDrag)
        #expect(store.isLinkGroupOpen("spec", on: mac), "successful drag-link auto-expands target chat")
        #expect(Hosts(defaults: defaults, keychain: KeychainStore(service: suite)).isLinkGroupOpen("spec", on: mac))

        // 2. Sessions row menu ("Link to chat…" subpage from SidebarSessionRow.rowMenuPage) onto collapsed "shortcuts".
        store.setLinkGroupOpen(false, tabID: "shortcuts", on: mac)
        let missionRow = try #require(host.row(id: "\(mac.rawValue)/mission/562"))
        await connection.setFailure(ServiceFailure(code: "failed", message: "Rejected"))
        let failingSessionsPicker = SidebarSessionRow.rowMenuPage(
            for: missionRow,
            host: host,
            store: store,
            linkedCount: 0,
            grid: nil
        ).showing("menu.linkToChat")
        try #require(failingSessionsPicker.groups.flatMap { $0 }.first { $0.id == "mission.link.shortcuts" }).action()
        for _ in 0..<40 where host.missionErrors["562"] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!store.isLinkGroupOpen("shortcuts", on: mac))

        await connection.setFailure(nil)
        let sessionsPicker = SidebarSessionRow.rowMenuPage(
            for: missionRow,
            host: host,
            store: store,
            linkedCount: 0,
            grid: nil
        ).showing("menu.linkToChat")
        try #require(sessionsPicker.groups.flatMap { $0 }.first { $0.id == "mission.link.shortcuts" }).action()
        for _ in 0..<60 where !store.isLinkGroupOpen("shortcuts", on: mac) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.isLinkGroupOpen("shortcuts", on: mac))
        #expect(Hosts(defaults: defaults, keychain: KeychainStore(service: suite)).isLinkGroupOpen("shortcuts", on: mac))
        #expect(host.mission("562")?.linkedChat?.sessionId == "shortcuts")

        // 3. MissionView ⋯ menu ("Link to chat…" subpage from MissionView.actionsPage) onto collapsed "release".
        store.setLinkGroupOpen(false, tabID: "release", on: mac)
        let demoMission = try #require(store.mission(.init(host: mac, local: "562")))
        await connection.setFailure(ServiceFailure(code: "failed", message: "Rejected"))
        let failingMissionViewPicker = MissionView.actionsPage(
            mission: demoMission,
            host: host,
            store: store,
            selectedSlot: nil,
            gridReady: true
        ).showing("mission.linkMission")
        try #require(failingMissionViewPicker.groups.flatMap { $0 }.first { $0.id == "mission.link.release" }).action()
        for _ in 0..<40 where host.missionErrors["562"] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!store.isLinkGroupOpen("release", on: mac))

        await connection.setFailure(nil)
        let missionViewPicker = MissionView.actionsPage(
            mission: demoMission,
            host: host,
            store: store,
            selectedSlot: nil,
            gridReady: true
        ).showing("mission.linkMission")
        try #require(missionViewPicker.groups.flatMap { $0 }.first { $0.id == "mission.link.release" }).action()
        for _ in 0..<60 where !store.isLinkGroupOpen("release", on: mac) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.isLinkGroupOpen("release", on: mac))
        #expect(Hosts(defaults: defaults, keychain: KeychainStore(service: suite)).isLinkGroupOpen("release", on: mac))
        #expect(host.mission("562")?.linkedChat?.sessionId == "release")

        // 4. Multi-chat split-tab drop chooser (inTab: "quill-index") auto-expands collapsed split tab.
        await connection.update { overview in
            if let idx = overview.missions.firstIndex(where: { $0.id == "562" }) {
                overview.missions[idx].project = "quill"
                overview.missions[idx].linkedChat = nil
            }
            if let nodeIdx = overview.sidebar?.firstIndex(where: { $0.id == "562" }) {
                overview.sidebar?[nodeIdx].parent = "quill"
            }
        }
        for _ in 0..<40 where host.mission("562")?.project != "quill" {
            try await Task.sleep(for: .milliseconds(10))
        }
        store.setLinkGroupOpen(false, tabID: "quill-index", on: mac)

        let splitChooser = GlassMenuPage.linkMission(host, mission: "562", inTab: "quill-index", store: store)
        try #require(splitChooser.groups.flatMap { $0 }.first { $0.id == "mission.link.quill-notes" }).action()
        for _ in 0..<60 where !store.isLinkGroupOpen("quill-index", on: mac) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.isLinkGroupOpen("quill-index", on: mac))
        #expect(Hosts(defaults: defaults, keychain: KeychainStore(service: suite)).isLinkGroupOpen("quill-index", on: mac))
        #expect(host.mission("562")?.linkedChat?.sessionId == "quill-notes")
    }

    @Test func searchRowsRemainsFlatAndFindsMissionsInsideCollapsedGroups() async throws {
        let suite = "LinkGroupSearch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))

        store.setLinkGroupOpen(false, tabID: "spec", on: mac)
        #expect(!store.isLinkGroupOpen("spec", on: mac))
        #expect(host.searchRows("Desktop").map(\.localID) == ["701"])
    }

    @Test func linkGroupToggleAccessibilityLabelsValuesHitTargetAndAllStatesRender() async throws {
        defer { Palette.apply(.runner) }

        #expect(LinkGroupToggle.accessibilityLabel(count: 1) == "1 linked mission")
        #expect(LinkGroupToggle.accessibilityLabel(count: 3) == "3 linked missions")
        #expect(SidebarSessionRow.linkGroupActionTitle(open: true) == "Collapse missions")
        #expect(SidebarSessionRow.linkGroupActionTitle(open: false) == "Expand missions")
        #expect(LinkGroupToggle.accessibilityValue(expanded: true, rollup: .error) == "Expanded")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: nil) == "Collapsed")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .idle) == "Collapsed")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .stopped) == "Collapsed")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .error) == "Collapsed, Error")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .approval) == "Collapsed, Needs you")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .answer) == "Collapsed, Needs you")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .needsYou) == "Collapsed, Needs you")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .working) == "Collapsed, Working")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .interrupted) == "Collapsed, Interrupted")
        #expect(LinkGroupToggle.accessibilityValue(expanded: false, rollup: .unread) == "Collapsed, Unread")

        // Reduce Motion keeps WorkingSpinnerView static at 0° while normal motion rotates over 900 ms.
        #expect(WorkingSpinnerView.rotationDegrees(elapsed: 0.45, reduceMotion: true) == 0)
        #expect(WorkingSpinnerView.rotationDegrees(elapsed: 0.45, reduceMotion: false) == 180)

        let states: [(expanded: Bool, rollup: StatusGlyphKind?)] = [
            (true, nil),
            (false, .error),
            (false, .approval),
            (false, .answer),
            (false, .needsYou),
            (false, .working),
            (false, .interrupted),
            (false, .unread),
            (false, nil)
        ]

        for theme in [TerminalThemeID.runner, .catppuccinMocha] {
            Palette.apply(theme)
            for state in states {
                let toggle = LinkGroupToggle(
                    count: 3,
                    expanded: state.expanded,
                    rollup: state.rollup,
                    identifier: "sessions.linkGroup.toggle.demo-macbook.spec",
                    action: {}
                )
                let controller = UIHostingController(rootView: toggle.environment(\.uiTextSize, .default))
                let size = controller.sizeThatFits(in: CGSize(width: 200, height: 100))
                #expect(size.width >= 44, "Toggle hit width must be >= 44 pt for \(theme) \(state)")
                #expect(size.height >= 44, "Toggle hit height must be >= 44 pt for \(theme) \(state)")
            }
        }
    }

    @Test func groupedSidebarRowLayoutWrapsCleanlyAtXLAndSwapsToggleForArchivingAndDropTarget() async throws {
        let account = try await MockAccount.sample()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(mac))
        let specRow = try #require(host.row(id: "\(mac.rawValue)/tab/spec/spec"))
        let longLocation = RowLocation(
            projectsLine: "feat/ws-backoff",
            activeLine: "runner › feat/ws-backoff",
            activeMissing: nil,
            kind: .branch
        )

        func measure(_ view: some View, width: CGFloat, textSize: UITextSizePreset = .default) -> CGSize {
            let controller = UIHostingController(
                rootView: view
                    .environment(account.hosts)
                    .environment(\.uiTextSize, textSize)
                    .frame(width: width)
            )
            return controller.sizeThatFits(in: CGSize(width: width, height: 400))
        }

        // Single-line grouped row keeps standard 52 pt height even with 44 pt toggle hit target.
        let singleSize = measure(
            SidebarSessionRow(
                row: specRow,
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 2,
                linkedRollup: .approval,
                linkGroupOpen: false,
                location: .empty,
                active: false,
                open: {},
                started: { _ in }
            ),
            width: 348
        )
        #expect(singleSize.width <= 348.5)
        #expect(singleSize.height >= 52 && singleSize.height <= 54)

        // Long wrapping title + worktree subtitle wraps cleanly at XL on narrow 320 pt width without horizontal overflow.
        let longTitleRow = SidebarRow(
            destination: specRow.destination,
            node: specRow.node,
            title: "Refactor WebSocket reconnect backoff & jitter across relay endpoints",
            project: specRow.project,
            projectName: specRow.projectName,
            kind: .chat,
            runtime: .claude,
            pinned: false,
            stopped: false,
            section: .working,
            active: true,
            sessions: specRow.sessions,
            cwd: specRow.cwd,
            glyph: .working
        )
        let xlSize = measure(
            SidebarSessionRow(
                row: longTitleRow,
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 3,
                linkedRollup: .approval,
                linkGroupOpen: false,
                location: longLocation,
                active: true,
                open: {},
                started: { _ in }
            ),
            width: 320,
            textSize: .extraLarge
        )
        #expect(xlSize.width <= 320.5)
        #expect(xlSize.height > 70)

        // Drop-highlighted collapsed chat renders differently (DropTargetBadge replaces pill + status).
        func renderBytes(_ view: some View) throws -> [UInt8] {
            let renderer = ImageRenderer(
                content: view
                    .environment(account.hosts)
                    .frame(width: 348, height: 64)
                    .background(Palette.background)
            )
            renderer.scale = 1
            let cgImage = try #require(renderer.cgImage)
            var bytes = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            try bytes.withUnsafeMutableBytes { buffer in
                let ctx = try #require(CGContext(
                    data: buffer.baseAddress,
                    width: cgImage.width,
                    height: cgImage.height,
                    bitsPerComponent: 8,
                    bytesPerRow: cgImage.width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            }
            return bytes
        }

        let normalCollapsed = try renderBytes(
            SidebarSessionRow(
                row: specRow,
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 2,
                linkedRollup: .approval,
                linkGroupOpen: false,
                location: longLocation,
                open: {},
                started: { _ in }
            )
        )
        let dropHighlighted = try renderBytes(
            SidebarSessionRow(
                row: specRow,
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 2,
                linkedRollup: .approval,
                linkGroupOpen: false,
                location: longLocation,
                draggingMission: "562",
                isDropTarget: true,
                open: {},
                started: { _ in }
            )
        )
        #expect(normalCollapsed != dropHighlighted)

        // Row titles across chats, missions, and terminals cap at 2 lines (never 3-4+ lines) and 1 line while archiving.
        let oneLineTitle = "Short title"
        let twoLineTitle = "Refactor WebSocket reconnect backoff and jitter"
        let sixLineTitle = "Refactor WebSocket reconnect backoff and jitter across every relay endpoint and companion reconnect loop with detailed fallback diagnostics and telemetry coverage"

        func makeRow(_ base: SidebarRow, title: String) -> SidebarRow {
            SidebarRow(
                destination: base.destination,
                node: base.node,
                title: title,
                project: base.project,
                projectName: base.projectName,
                kind: base.kind,
                runtime: base.runtime,
                pinned: base.pinned,
                stopped: base.stopped,
                section: base.section,
                active: base.active,
                isSplit: base.isSplit,
                sessions: base.sessions,
                cwd: base.cwd,
                glyph: base.glyph
            )
        }

        let missionRow = try #require(host.row(id: "\(mac.rawValue)/mission/562"))
        let terminalRow = try #require(host.row(id: "\(mac.rawValue)/tab/shell/shell"))

        for (base, isGrouped) in [(specRow, true), (specRow, false), (missionRow, false), (terminalRow, false)] {
            let oneLineHeight = measure(
                SidebarSessionRow(
                    row: makeRow(base, title: oneLineTitle),
                    host: host,
                    grid: nil,
                    link: isGrouped ? .collapsedHead : nil,
                    linkedCount: isGrouped ? 2 : 0,
                    linkedRollup: isGrouped ? .approval : nil,
                    linkGroupOpen: false,
                    open: {},
                    started: { _ in }
                ),
                width: 320
            ).height
            let twoLineHeight = measure(
                SidebarSessionRow(
                    row: makeRow(base, title: twoLineTitle),
                    host: host,
                    grid: nil,
                    link: isGrouped ? .collapsedHead : nil,
                    linkedCount: isGrouped ? 2 : 0,
                    linkedRollup: isGrouped ? .approval : nil,
                    linkGroupOpen: false,
                    open: {},
                    started: { _ in }
                ),
                width: 320
            ).height
            let sixLineHeight = measure(
                SidebarSessionRow(
                    row: makeRow(base, title: sixLineTitle),
                    host: host,
                    grid: nil,
                    link: isGrouped ? .collapsedHead : nil,
                    linkedCount: isGrouped ? 2 : 0,
                    linkedRollup: isGrouped ? .approval : nil,
                    linkGroupOpen: false,
                    open: {},
                    started: { _ in }
                ),
                width: 320
            ).height
            #expect(twoLineHeight > oneLineHeight, "2-line title should wrap past 1 line for \(base.kind) grouped=\(isGrouped)")
            #expect(abs(sixLineHeight - twoLineHeight) < 1, "6-line title must cap at 2 lines (\(sixLineHeight) vs \(twoLineHeight)) for \(base.kind) grouped=\(isGrouped)")
        }

        // Archiving keeps a single-line title cap (strictly shorter than non-archiving 2-line cap).
        let sixLineChat = makeRow(specRow, title: sixLineTitle)
        let normalSixLineHeight = measure(
            SidebarSessionRow(
                row: sixLineChat,
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 2,
                linkedRollup: .working,
                linkGroupOpen: false,
                open: {},
                started: { _ in }
            ),
            width: 320
        ).height
        let connection = account.connection(mac)
        await connection.hold("archive")
        let archiveTask = Task { _ = await host.actOnChat(.archive, session: "spec") }
        for _ in 0..<40 where !host.archivingChats.contains("spec") {
            try await Task.sleep(for: .milliseconds(5))
        }
        let archivingSixLineHeight = measure(
            SidebarSessionRow(
                row: sixLineChat,
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 2,
                linkedRollup: .working,
                linkGroupOpen: false,
                open: {},
                started: { _ in }
            ),
            width: 320
        ).height
        let archivingOneLineHeight = measure(
            SidebarSessionRow(
                row: makeRow(specRow, title: oneLineTitle),
                host: host,
                grid: nil,
                link: .collapsedHead,
                linkedCount: 2,
                linkedRollup: .working,
                linkGroupOpen: false,
                open: {},
                started: { _ in }
            ),
            width: 320
        ).height
        await connection.release()
        await archiveTask.value
        #expect(archivingSixLineHeight < normalSixLineHeight, "Archiving must cap title at 1 line")
        #expect(abs(archivingSixLineHeight - archivingOneLineHeight) < 1)

        // Real SwiftUI List sizing: 2-line titles neither clip at 1 line nor grow past 2 lines.
        let listTwoLineTitle = "Refactor WebSocket reconnect backoff & jitter"
        let listRows: [(key: String, row: SidebarRow, grouped: Bool, location: RowLocation)] = [
            ("one", makeRow(specRow, title: oneLineTitle), true, .empty),
            ("two", makeRow(specRow, title: listTwoLineTitle), true, .empty),
            ("six", makeRow(specRow, title: sixLineTitle), true, .empty),
            ("sub-one", makeRow(specRow, title: oneLineTitle), true, longLocation),
            ("sub-two", makeRow(specRow, title: listTwoLineTitle), true, longLocation),
            ("sub-six", makeRow(specRow, title: sixLineTitle), true, longLocation),
            ("mission-sub-one", makeRow(missionRow, title: oneLineTitle), false, longLocation),
            ("mission-sub-two", makeRow(missionRow, title: listTwoLineTitle), false, longLocation),
            ("mission-sub-six", makeRow(missionRow, title: sixLineTitle), false, longLocation)
        ]
        var listHeights: [String: CGFloat] = [:]
        let listWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let listController = UIHostingController(
            rootView: List {
                ForEach(listRows, id: \.key) { entry in
                    SidebarSessionRow(
                        row: entry.row,
                        host: host,
                        grid: nil,
                        link: entry.grouped ? .collapsedHead : nil,
                        linkedCount: entry.grouped ? 2 : 0,
                        linkedRollup: entry.grouped ? .approval : nil,
                        linkGroupOpen: false,
                        location: entry.location,
                        onRowFrameChange: { _, _, frame in
                            if frame.height > 0 { listHeights[entry.key] = frame.height }
                        },
                        open: {},
                        started: { _ in }
                    )
                    .listRowInsets(EdgeInsets(top: 1, leading: 2, bottom: 1, trailing: 2))
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .padding(.horizontal, 16)
            .environment(account.hosts)
        )
        listWindow.rootViewController = listController
        listWindow.makeKeyAndVisible()
        defer {
            listWindow.isHidden = true
            listWindow.rootViewController = nil
        }
        for _ in 0..<40 where listHeights.count < listRows.count {
            listWindow.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let listOne = try #require(listHeights["one"])
        let listTwo = try #require(listHeights["two"])
        let listSix = try #require(listHeights["six"])
        let listSubOne = try #require(listHeights["sub-one"])
        let listSubTwo = try #require(listHeights["sub-two"])
        let listSubSix = try #require(listHeights["sub-six"])
        let listMissionSubOne = try #require(listHeights["mission-sub-one"])
        let listMissionSubTwo = try #require(listHeights["mission-sub-two"])
        let listMissionSubSix = try #require(listHeights["mission-sub-six"])
        // Single-line rows clamp up to 52 pt minHeight, so a 2-line title without subtitle is slightly taller (~53 pt),
        // while a subtitled row grows cleanly from 60 pt to ~72 pt for 2 lines and caps there instead of growing to 90+ pt.
        #expect(listTwo > listOne, "SwiftUI List must not clip a 2-line grouped title to 1 line (\(listTwo) vs \(listOne))")
        #expect(abs(listSix - listTwo) < 1, "SwiftUI List must cap a 6-line grouped title at 2 lines (\(listSix) vs \(listTwo))")
        #expect(listSubTwo > listSubOne + 8, "SwiftUI List must not clip a 2-line subtitled grouped title (\(listSubTwo) vs \(listSubOne))")
        #expect(abs(listSubSix - listSubTwo) < 1, "SwiftUI List must cap a 6-line subtitled grouped title at 2 lines (\(listSubSix) vs \(listSubTwo))")
        #expect(listMissionSubTwo > listMissionSubOne + 8, "SwiftUI List must not clip a 2-line subtitled mission title (\(listMissionSubTwo) vs \(listMissionSubOne))")
        #expect(abs(listMissionSubSix - listMissionSubTwo) < 1, "SwiftUI List must cap a 6-line subtitled mission title at 2 lines (\(listMissionSubSix) vs \(listMissionSubTwo))")
    }
}
