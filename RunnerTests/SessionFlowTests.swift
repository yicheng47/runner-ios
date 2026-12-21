import Foundation
import Testing
@testable import Runner

/// The flows the XCUITests walked, at the level where the real stores decide them.
@MainActor struct SessionFlowTests {
    private let mac = MockData.mac
    private func started(_ overview: Companion.Overview? = nil, feeds: [String: Companion.FeedPage] = [:], missionStopFailures: Int = 0) async throws -> HostStore {
        let connection = MockConnection(overview: overview ?? MockData.overview(for: mac), feeds: feeds, missionStopFailures: missionStopFailures)
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.overview != nil)
        return host
    }

    @Test func missionStopsResumesAnswersPostsRenamesPinsAndArchives() async throws {
        let host = try await started(feeds: MockData.feeds(for: mac))
        defer { Task { await host.stop() } }
        #expect(host.runningSlots("562") == 3 && host.mission("562")?.asks.count == 1)

        #expect(await host.actOnMission(.stop, mission: "562", session: "562-coder"))
        #expect(host.sessionStopped("562-coder") && host.runningSlots("562") == 2)
        #expect(await host.actOnMission(.resume, mission: "562", session: "562-coder"))
        #expect(!host.sessionStopped("562-coder") && host.runningSlots("562") == 3)

        #expect(await host.actOnMission(.stopAll, mission: "562"))
        #expect(host.missionStopped("562"))
        #expect(await host.actOnMission(.resumeAll, mission: "562", columns: 47, rows: 30))
        #expect(!host.missionStopped("562") && host.runningSlots("562") == 3)

        await host.loadFeed("562")
        #expect(host.feeds["562"]?.count == 5)
        #expect(await host.answer(mission: "562", question: "release-question", text: "Ship alone"))
        #expect(host.mission("562")?.asks.isEmpty == true)
        #expect(host.feeds["562"]?.last?.content == .answer(question: "release-question", text: "Ship alone"))
        #expect(await host.post(mission: "562", text: "Continue with the migration", to: []))
        #expect(host.feeds["562"]?.last?.content == .message("Continue with the migration"))

        #expect(await host.actOnMission(.rename, mission: "562", name: "Reviewed mission"))
        #expect(host.mission("562")?.title == "Reviewed mission")
        #expect(host.sidebarRows.first { $0.localID == "562" }?.title == "Reviewed mission")
        #expect(await host.actOnMission(.pin, mission: "562"))
        #expect(host.mission("562")?.pinned == false && !host.pinnedItems.contains { $0.head.localID == "562" })
        #expect(await host.actOnMission(.pin, mission: "562"))
        #expect(host.mission("562")?.pinned == true && host.pinnedItems.contains { $0.head.localID == "562" })
        #expect(await host.actOnMission(.archive, mission: "562"))
        #expect(host.mission("562") == nil && !host.sidebarRows.contains { $0.localID == "562" })
        #expect(host.overview?.sessions["shortcuts"] != nil && host.mission("701") != nil)
    }
    @Test func aStoppedMissionRefusesAnswersAndPostsUntilItResumes() async throws {
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        let host = try #require(store.computer(mac)), mission = MissionID(host: mac, local: "562")
        let question = try #require(store.openQuestion(for: mission))
        #expect(await host.actOnMission(.stopAll, mission: "562"))
        #expect(!(await store.post(to: mission, text: "Hold on", recipient: nil)))
        #expect(!(await store.answer(question.id, choice: "Ship alone")))
        #expect(await host.actOnMission(.resumeAll, mission: "562", columns: 47, rows: 30))
        #expect(await store.post(to: mission, text: "Carry on", recipient: nil))
        #expect(await store.answer(question.id, choice: "Ship alone"))
        #expect(store.openQuestion(for: mission) == nil)
    }
    @Test func aMissionStopFailureStaysOnTheMissionAndClearsOnRetry() async throws {
        let host = try await started(missionStopFailures: 1)
        defer { Task { await host.stop() } }
        #expect(!(await host.actOnMission(.stopAll, mission: "562")))
        #expect(host.missionErrors["562"] == "Couldn’t stop the mission. Try again.")
        #expect(!host.missionStopped("562") && host.error == nil)
        #expect(await host.actOnMission(.stopAll, mission: "562"))
        #expect(host.missionStopped("562") && host.missionErrors["562"] == nil)
        #expect(await host.actOnMission(.resumeAll, mission: "562", columns: 47, rows: 30))
        await host.stop()
        host.start()
        for _ in 0..<200 where host.state != .connected || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.missionErrors["562"] == nil && host.error == nil, "coming back to the foreground leaves no stale error")
    }
    @Test func aHostThatAdvertisesNothingOffersNoActions() async throws {
        let account = try await MockAccount([.init(id: mac, name: "MacBook Pro", overview: MockData.overview(for: mac), features: [])]).start()
        defer { account.finish() }
        let store = account.hosts, host = try #require(store.computer(mac)), mission = MissionID(host: mac, local: "562")
        #expect(host.overview != nil)
        for action in HostStore.ChatAction.allCases { #expect(!host.supports(action, session: "shortcuts")) }
        for action in HostStore.MissionAction.allCases { #expect(!host.supports(action, mission: "562", session: "562-coder")) }
        for action in HostStore.ShellAction.allCases { #expect(!host.supportsShell(action, session: "shell")) }
        let question = try #require(store.openQuestion(for: mission))
        #expect(!(await store.post(to: mission, text: "Hello", recipient: nil)))
        #expect(!(await store.answer(question.id, choice: "Ship alone")))
        #expect(await account.connection(mac).messages.allSatisfy { $0.requestName == "overview" })
    }
    @Test func chatStopsResumesRenamesPinsForksAndArchives() async throws {
        let host = try await started()
        defer { Task { await host.stop() } }
        _ = await host.actOnChat(.stop, session: "release")
        #expect(host.sessionStopped("release"))
        #expect(await host.actOnChat(.resume, session: "release") == "release")
        #expect(!host.sessionStopped("release"))

        _ = await host.actOnChat(.rename, session: "release", name: "Reviewed chat")
        #expect(host.sidebarRows.first { $0.localID == "release" }?.title == "Reviewed chat")
        _ = await host.actOnChat(.pin, session: "release")
        #expect(host.chatTab("release")?.pinned == true && host.pinnedItems.contains { $0.head.localID == "release" })
        _ = await host.actOnChat(.pin, session: "release")
        #expect(host.chatTab("release")?.pinned == false && !host.pinnedItems.contains { $0.head.localID == "release" })

        let fork = try #require(await host.actOnChat(.fork, session: "release"))
        #expect(fork != "release" && host.overview?.sessions[fork]?.title == "Reviewed chat (fork)")
        #expect(host.chatTab(fork)?.panes.sessionIDs == [fork] && host.sidebarRows.contains { $0.localID == fork })
        #expect(try host.actions(for: #require(host.sidebarRows.first { $0.localID == fork })).contains(.archive))
        _ = await host.actOnChat(.archive, session: fork)
        #expect(host.overview?.sessions[fork] == nil && host.overview?.sessions["release"] != nil)
        _ = await host.actOnChat(.archive, session: "release")
        #expect(host.overview?.sessions["release"] == nil && !host.sidebarRows.contains { $0.localID == "release" })
    }
    @Test func shellRenamesPinsAndClosesAndAStoppedOneOffersNoControl() async throws {
        let host = try await started()
        defer { Task { await host.stop() } }
        await host.actOnShell(.rename, session: "shell", name: "Build shell")
        #expect(host.sidebarRows.first { $0.localID == "shell" }?.title == "Build shell")
        await host.actOnShell(.pin, session: "shell")
        #expect(host.shellTab("shell")?.pinned == true)
        await host.actOnShell(.pin, session: "shell")
        #expect(host.shellTab("shell")?.pinned == false)
        await host.actOnShell(.close, session: "shell")
        #expect(host.overview?.sessions["shell"] == nil && !host.sidebarRows.contains { $0.localID == "shell" })

        let stopped = host.terminal("old-shell")
        stopped.attach(columns: 52, rows: 36); await stopped.drainCommands()
        for _ in 0..<200 where !stopped.closed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(stopped.closed && stopped.error == nil && !stopped.canInput && !stopped.canTakeControl && !stopped.keepsInputPresented)
    }
    @Test func splitTabKeepsItsOverflowPanesInOrder() throws {
        var overview = MockData.overview(for: mac)
        let index = try #require(overview.tabs.firstIndex { $0.id == "quill-index" })
        for number in 1...20 {
            overview.sessions["extra-\(number)"] = MockData.session("Extra terminal \(number)", kind: .shell)
            overview.tabs[index].shells.append("extra-\(number)")
        }
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: MockConnection(overview: overview))
        host.applyOverview(overview)
        let panes = host.tabPaneIDs(overview.tabs[index])
        #expect(panes.count == 23 && panes.prefix(3) == ["quill-index", "quill-notes", "quill-shell"] && panes.last == "extra-20")
        #expect(host.hasPaneMenu(overview.tabs[index]) && host.paneState("extra-20") == "Idle")
    }
    @Test func archivingBothChatsLeavesADrawerOnlyTabThatStaysReachable() async throws {
        let host = try await started()
        defer { Task { await host.stop() } }
        _ = await host.actOnChat(.archive, session: "quill-index")
        _ = await host.actOnChat(.archive, session: "quill-notes")
        let tab = try #require(host.overview?.tabs.first { $0.id == "quill-index" }, "the tab outlasts its panes while a drawer shell runs")
        #expect(host.tabPaneIDs(tab) == ["quill-shell"] && host.hasPaneMenu(tab))
        let row = try #require(host.sidebarRows.first { $0.node.id == "quill-index" })
        #expect(row.localID == "quill-shell" && row.kind == .terminal && !row.isSplit)
    }
    @Test func aComputerThatStopsBeingReachableReadsSoEverywhere() async throws {
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        let host = try #require(store.computer(mac)), connection = account.connection(mac)
        let terminal = host.terminal("shortcuts")
        // The host sends the size only after a snapshot is applied, and here no renderer applies it.
        func waitForInput() async throws {
            for _ in 0..<200 where !terminal.canInput {
                terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        terminal.attach(columns: 46, rows: 31)
        try await waitForInput()
        #expect(terminal.canInput && !terminal.canTakeControl && store.host(mac)?.isOnline == true)
        #expect(store.host(MockData.mini)?.isOnline == false && store.host(mac)?.platform == "macOS" && store.host(MockData.pc)?.platform == "Windows")

        await connection.state(.reconnecting)
        #expect(!store.canAct(on: mac) && !store.isOffline(mac), "reconnecting isn't offline")
        #expect(store.computerStatus(mac) == "Reconnecting" && host.isReconnecting && !terminal.canInput)
        await connection.state(.offline)
        #expect(store.isOffline(mac) && !store.canAct(on: mac) && terminal.state == .offline)
        await connection.state(.unknownDevice)
        #expect(terminal.state == .unknownDevice && !terminal.keepsInputPresented)

        await connection.state(.connected)
        try await waitForInput()
        #expect(terminal.canInput && store.canAct(on: mac) && !store.isOffline(mac))
    }
    @Test func aTerminalTheDesktopTookBackOffersTakeControlAtThePhonesSize() async throws {
        let connection = MockConnection(scripted: true), terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected); terminal.attach(columns: 52, rows: 36); await terminal.drainCommands()
        terminal.receive(try CompanionFixtures.host("snapshot_final"), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: 10, cols: 100, rows: 30, controller: .desktop)), applied: AppliedMessage())
        #expect(terminal.canTakeControl && !terminal.canInput && !terminal.keepsInputPresented)
        terminal.takeControl(); await terminal.drainCommands()
        guard case .takeControl(let request) = await connection.messages.last else { Issue.record("Expected takeControl"); return }
        #expect(request.session == "s" && request.cols == 52 && request.rows == 36)
    }
    @Test func pairingAComputerClearsTheGuide() async throws {
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        for id in [mac, MockData.pc, MockData.mini] { await store.forgetHost(id) }
        #expect(store.needsPairing && store.computersSummary == "None paired · 4 not paired")
        store.pairComputer()
        #expect(store.pairingPresentation?.start == .scanner)
        await store.pair(link: account.pairingLink(for: MockData.studio))
        for _ in 0..<200 where !store.isPaired(MockData.studio) || store.computer(MockData.studio)?.state != .connected || store.computer(MockData.studio)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.isPaired(MockData.studio) && !store.needsPairing && !store.isLoadingSessions)
        #expect(store.openSessionsHost == MockData.studio && store.computersSummary == "1 paired · 3 not paired")
        #expect(store.host(MockData.studio)?.name == "Mac Studio")
    }
}
