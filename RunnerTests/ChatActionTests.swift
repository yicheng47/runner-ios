import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

private func chatOverview(project: String? = nil) -> Companion.Overview {
    .init(projects: [], tabs: [.init(id: "tab", project: project, name: "Chat", pinned: false, panes: .leaf("chat"), shells: [])], missions: [],
          sessions: ["chat": .init(kind: WireValue(.chat), title: "Chat", runtime: "codex", cwd: nil, status: WireValue(.working), reason: nil, unread: false)], sidebar: nil)
}
private func chatConnection(features: [String] = MockConnection.actionFeatures, project: String? = nil) -> MockConnection {
    MockConnection(overview: chatOverview(project: project), features: features, scripted: true)
}

@MainActor struct ChatActionTests {
    private func started(_ connection: any CompanionConnection) async throws -> HostStore {
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.overview != nil)
        return host
    }
    @Test func capabilitiesGateControlsAndDispatchAndExpireOnReconnect() async throws {
        let connection = chatConnection(features: ["stop", "rename"]), host = try await started(connection)
        #expect(host.supports(.stop, session: "chat"))
        #expect(host.supports(.rename, session: "chat"))
        for action in [HostStore.ChatAction.resume, .fork, .archive, .pin] {
            #expect(!host.supports(action, session: "chat"))
            _ = await host.actOnChat(action, session: "chat")
        }
        #expect(await connection.messages.allSatisfy { $0.requestName == "overview" })
        await connection.state(.reconnecting)
        await connection.state(.connected)
        #expect(!host.supports(.stop, session: "chat"))
        _ = await host.actOnChat(.stop, session: "chat")
        #expect(await connection.messages.allSatisfy { $0.requestName == "overview" })
        await host.stop()
    }
    @Test func stopRetainsTranscriptAndResumeWaitsForPushedRunningStatus() async throws {
        let connection = chatConnection(), host = try await started(connection)
        let terminal = host.terminal("chat")
        terminal.attach(columns: 47, rows: 29); await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        snapshot.session = "chat"
        snapshot.data = .init(Data("A retained transcript\r\n".utf8))
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "chat", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        let transcript = terminal.replay
        #expect(terminal.canInput && !transcript.isEmpty)
        _ = await host.actOnChat(.stop, session: "chat")
        #expect(!host.sessionStopped("chat") && terminal.canInput)
        await connection.status("chat", .stopped)
        #expect(terminal.closed && !terminal.canInput && !terminal.canTakeControl)
        #expect(terminal.replay == transcript)
        terminal.attach(columns: 49, rows: 30); await terminal.drainCommands()
        let resumed = await host.actOnChat(.resume, session: "chat")
        #expect(resumed == "chat" && host.sessionStopped("chat") && !terminal.isAttached)
        #expect(await connection.messages.filter { $0.requestName == "attach" }.count == 1)
        await connection.status("chat", .working); await terminal.drainCommands()
        let requests = await connection.messages
        guard case .resume(let resume) = requests.first(where: { $0.requestName == "resume" }),
              case .attach(let attach) = requests.last else { Issue.record("Missing resume/attach"); return }
        #expect(resume.cols == 49 && resume.rows == 30)
        #expect(attach.cols == 49 && attach.rows == 30 && attach.control.effective == .take)
        #expect(!terminal.closed && terminal.replay == transcript)
        await host.stop()
    }
    @Test func stoppedOpeningSkipsAttachAndUsesResume() async throws {
        let connection = chatConnection(features: ["resume"]), host = try await started(connection)
        await connection.status("chat", .stopped)
        let terminal = host.terminal("chat")
        terminal.attach(columns: 44, rows: 28); await terminal.drainCommands()
        #expect(terminal.closed && !terminal.isAttached)
        #expect(host.supports(.resume, session: "chat"))
        _ = await host.actOnChat(.resume, session: "chat")
        #expect(await connection.messages.map(\.requestName) == ["overview", "resume"])
        await host.stop()
    }
    @Test func reconnectWaitsForTheHostsOverviewBeforeStopOrResume() async throws {
        let connection = chatConnection(), host = try await started(connection)
        #expect(await host.actOnChat(.resume, session: "chat") == nil)
        await connection.state(.reconnecting)
        await connection.failNextOverview(.init(code: "failed", message: "Timed out"))
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.actionFeatures)))
        for _ in 0..<200 where host.error == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.state == .connected && host.supports(.stop, session: "chat") && !host.overviewCurrent)
        #expect(host.sessionMenu("chat").contains(.stop) && !host.sessionStopped("chat"))
        #expect(await host.actOnChat(.stop, session: "chat") == nil)

        await connection.update { $0.sessions["chat"]?.status = WireValue(.stopped) }
        #expect(host.overviewCurrent && host.stoppedChatOverlay("chat") == .card(.enabled))
        #expect(await host.actOnChat(.stop, session: "chat") == nil)
        #expect(await host.actOnChat(.resume, session: "chat") == "chat")
        #expect(await connection.messages.map(\.requestName).filter { ["stop", "resume"].contains($0) } == ["resume"])

        await connection.state(.reconnecting)
        await connection.failNextOverview(.init(code: "failed", message: "Timed out"))
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.actionFeatures)))
        #expect(!host.overviewCurrent && host.stoppedChatOverlay("chat") == .card(.disabled))
        #expect(await host.actOnChat(.resume, session: "chat") == nil)
        await host.stop()
    }
    @Test func restartCapabilityDoesNotEnableDirectChatActions() async throws {
        let connection = chatConnection(features: ["restart"]), host = try await started(connection)
        for action in HostStore.ChatAction.allCases {
            #expect(!host.supports(action, session: "chat"))
            _ = await host.actOnChat(action, session: "chat")
        }
        #expect(await connection.messages.map(\.requestName) == ["overview"])
        await host.stop()
    }
    @Test func mockRejectsDirectChatRestartAndRestartsOnlyMissionSlots() async throws {
        var overview = chatOverview()
        overview.sessions["agent"] = .init(kind: WireValue(.agent), title: "@coder", runtime: "codex", cwd: nil, status: WireValue(.stopped), reason: nil, unread: false)
        overview.missions = [.init(id: "mission", project: nil, title: "Mission", crew: "crew", state: WireValue(.running), pinned: false,
            members: [.init(handle: "coder", session: "agent", lead: true)], asks: [], shells: [])]
        let connection = MockConnection(overview: overview), host = try await started(connection)
        for status in [Companion.Status.working, .stopped] {
            if status == .stopped { _ = try await connection.request { .stop(.init(id: $0, session: "chat")) } }
            do {
                _ = try await connection.request { .restart(.init(id: $0, session: "chat", cols: 47, rows: 29)) }
                Issue.record("The v0.18.0 host rejects restart for direct chats")
            } catch let failure as ServiceFailure { #expect(failure.code == "failed") }
            #expect(host.overview?.sessions["chat"]?.status.effective == status)
        }
        let result = try await connection.request { .restart(.init(id: $0, session: "agent", cols: 47, rows: 29)) }
        #expect(try result.decode(Companion.SessionResult.self).session == "agent")
        #expect(host.overview?.sessions["agent"]?.status.effective == .working)
        await host.stop()
    }
    @Test func actionTargetsAndResultsDoNotOptimisticallyChangeOverview() async throws {
        let connection = chatConnection(project: "runner"), host = try await started(connection)
        let before = host.overview
        host.terminal("chat").attach(columns: 51, rows: 33)
        await host.terminal("chat").drainCommands()
        _ = await host.actOnChat(.rename, session: "chat", name: "Review")
        _ = await host.actOnChat(.pin, session: "chat")
        #expect(await host.actOnChat(.fork, session: "chat") == "forked")
        _ = await host.actOnChat(.archive, session: "chat")
        #expect(host.overview == before)
        let requests = await connection.messages
        guard case .rename(let rename) = requests.first(where: { $0.requestName == "rename" }),
              case .pin(let pin) = requests.first(where: { $0.requestName == "pin" }),
              case .fork(let fork) = requests.first(where: { $0.requestName == "fork" }),
              case .layout(let layout) = requests.first(where: { $0.requestName == "layout" }),
              case .archive(let archive) = requests.last else { Issue.record("Missing actions"); return }
        #expect(rename.target == .init(kind: .session, id: "chat") && rename.name == "Review")
        #expect(pin.target == .init(kind: .tab, id: "tab") && pin.pinned)
        #expect(fork.cols == 51 && fork.rows == 33 && fork.title == nil)
        #expect(requests.suffix(3).map(\.requestName) == ["fork", "layout", "archive"])
        #expect(layout.target.kind == .tab && layout.target.id.count == 26 && layout.project == "runner" && layout.name.isEmpty && layout.shells.isEmpty)
        #expect(layout.panes.overviewPane.sessionIDs == ["forked"])
        #expect(archive.target == .init(kind: .session, id: "chat"))
        await connection.update { $0.sessions.removeValue(forKey: "chat") }
        #expect(host.overview?.sessions["chat"] == nil)
        await host.stop()
    }
    @Test func forkRequiresLayoutAndRetryNeverForksAgain() async throws {
        let limited = chatConnection(features: ["fork"]), limitedHost = try await started(limited)
        #expect(!limitedHost.supports(.fork, session: "chat"))
        #expect(await limitedHost.actOnChat(.fork, session: "chat") == nil)
        #expect(await limited.messages.map(\.requestName) == ["overview"])
        await limitedHost.stop()
        for project in [nil, "runner"] as [String?] {
            let connection = chatConnection(project: project), host = try await started(connection)
            await connection.failNextLayout()
            #expect(await host.actOnChat(.fork, session: "chat") == nil)
            let placement = try #require(host.pendingChatPlacements["chat"])
            #expect(placement.session == "forked" && placement.project == project)
            #expect(host.chatErrors["chat"]?.contains("Retry places the same fork") == true)
            #expect(host.actingOnChat.isEmpty)
            #expect(await host.actOnChat(.fork, session: "chat") == "forked")
            let messages = await connection.messages
            #expect(messages.map(\.requestName).filter { $0 != "catalog" } == ["overview", "fork", "layout", "layout"])
            let layouts: [Companion.LayoutRequest] = messages.compactMap { if case .layout(let value) = $0 { value } else { nil } }
            #expect(layouts[0].target == layouts[1].target && layouts[0].panes == layouts[1].panes)
            #expect(host.pendingChatPlacements["chat"] == nil && host.chatErrors["chat"] == nil)
            await host.stop()
        }
    }
    @Test func mockForkIsUnplacedUntilLayout() async throws {
        let connection = MockConnection(overview: chatOverview()), host = try await started(connection)
        let result = try await connection.request { .fork(.init(id: $0, session: "chat", title: nil, cols: 44, rows: 28)) }
        let session = try result.decode(Companion.SessionResult.self).session
        let before = try await connection.request { .overview(.init(id: $0)) }.decode(Companion.Overview.self)
        #expect(before.sessions[session] == nil && before.tabs.count == 1)
        let placement = SessionPlacement(session: session, project: nil)
        _ = try await connection.request { placement.request($0) }
        #expect(host.overview?.sessions[session]?.title == "Chat (fork)")
        #expect(host.overview?.tabs.last?.id == placement.tab && host.overview?.tabs.last?.panes.sessionIDs == [session])
        await host.stop()
    }
    @Test func failureIsLocalAndPendingActionRejectsDuplicate() async throws {
        let connection = chatConnection(), host = try await started(connection)
        await connection.hold("stop")
        let action = Task { await host.actOnChat(.stop, session: "chat") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        _ = await host.actOnChat(.stop, session: "chat")
        #expect(await connection.messages.filter { $0.requestName == "stop" }.count == 1)
        await connection.release(failure: .init(code: "failed", message: "This chat cannot stop right now."))
        _ = await action.value
        #expect(host.chatErrors["chat"] == "This chat cannot stop right now.")
        #expect(host.error == nil && !host.sessionStopped("chat") && host.actingOnChat.isEmpty)
        await host.stop()
    }
    @Test func obsoleteAttachFailureCannotCloseResumedTerminal() async throws {
        let connection = chatConnection(), host = try await started(connection)
        await connection.hold("attach")
        let terminal = host.terminal("chat")
        terminal.attach(columns: 48, rows: 32)
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        await connection.status("chat", .stopped)
        await connection.release(failure: .init(code: "notRunning", message: "Old terminal stopped"))
        await connection.status("chat", .working); await terminal.drainCommands()
        #expect(!terminal.closed && terminal.error == nil && terminal.isAttached)
        #expect(await connection.messages.filter { $0.requestName == "attach" }.count == 2)
        await host.stop()
    }
    @Test func reconnectingRestoresChatAttachmentAtPhoneSize() async throws {
        let connection = chatConnection(), host = try await started(connection)
        let terminal = host.terminal("chat")
        terminal.attach(columns: 46, rows: 31); await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        snapshot.session = "chat"
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "chat", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        await connection.state(.reconnecting)
        #expect(!terminal.isAttached)
        await connection.state(.connected)
        for _ in 0..<200 where await connection.messages.filter({ $0.requestName == "attach" }).count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await terminal.drainCommands()
        let requests = await connection.messages.filter { $0.requestName == "attach" }
        #expect(requests.count == 2)
        guard case .attach(let request) = requests.last else { Issue.record("Missing reattachment"); return }
        #expect(request.cols == 46 && request.rows == 31 && request.control.effective == .take)
        await host.stop()
    }
    @Test func archiveTracksArchivingStateUntilOverviewRemovalAndClearsOnErrorOrDisconnect() async throws {
        var overview = chatOverview(project: "proj")
        overview.projects = [.init(id: "proj", name: "Runner")]
        let connection = MockConnection(overview: overview, features: MockConnection.actionFeatures, scripted: true)
        let host = try await started(connection)
        let row = try #require(host.sidebarRows.first { $0.localID == "chat" })
        let summaryBefore = host.projectSummary("proj")

        await connection.hold("archive")
        let failed = Task { await host.actOnChat(.archive, session: "chat") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(host.archivingChats.contains("chat"))
        #expect(host.isArchiving(row))
        #expect(host.projectSummary("proj") == summaryBefore)
        _ = await host.actOnChat(.archive, session: "chat")
        #expect(await connection.messages.filter { $0.requestName == "archive" }.count == 1)

        await connection.release(failure: .init(code: "failed", message: "Archive refused"))
        _ = await failed.value
        #expect(host.archivingChats.isEmpty)
        #expect(!host.isArchiving(row))
        #expect(host.chatErrors["chat"] == "Archive refused")

        await connection.status("chat", .stopped)
        #expect(host.stoppedChatOverlay("chat") == .card(.enabled))
        _ = await host.actOnChat(.archive, session: "chat")
        #expect(host.archivingChats.contains("chat"))
        #expect(host.isArchiving(row))
        #expect(host.stoppedChatOverlay("chat") == nil)

        // Follow-up chat actions stay suppressed until overview removes the archived chat.
        let countAfterArchive = await connection.messages.count
        for action in HostStore.ChatAction.allCases {
            _ = await host.actOnChat(action, session: "chat", name: "Ignored")
        }
        #expect(await connection.messages.count == countAfterArchive)

        await connection.update {
            $0.sessions.removeValue(forKey: "chat")
            $0.tabs.removeAll { $0.id == "tab" }
        }
        #expect(host.archivingChats.isEmpty)

        await connection.update {
            $0.tabs = [.init(id: "tab2", project: "proj", name: "Chat 2", pinned: false, panes: .leaf("chat2"), shells: [])]
            $0.sessions["chat2"] = .init(kind: WireValue(.chat), title: "Chat 2", runtime: "codex", cwd: nil, status: WireValue(.idle), reason: nil, unread: false)
        }
        _ = await host.actOnChat(.archive, session: "chat2")
        #expect(host.archivingChats.contains("chat2"))
        await connection.state(.reconnecting)
        #expect(host.archivingChats.isEmpty)
        await host.stop()
    }
    @Test func archiveClearsResumingOverlayAndHostStopClearsArchiving() async throws {
        let connection = chatConnection(), host = try await started(connection)
        await connection.status("chat", .stopped)
        _ = await host.actOnChat(.resume, session: "chat")
        #expect(host.resumingChats.contains("chat"))
        #expect(host.stoppedChatOverlay("chat") == .resuming)

        _ = await host.actOnChat(.archive, session: "chat")
        #expect(!host.resumingChats.contains("chat"))
        #expect(host.archivingChats.contains("chat"))
        #expect(host.stoppedChatOverlay("chat") == nil)

        await host.stop()
        #expect(host.archivingChats.isEmpty)
        #expect(host.resumingChats.isEmpty)
    }
    @Test func splitTabArchivingRespectsAllPanesAndMixedChatShellTabs() async throws {
        func session(_ kind: Companion.SessionKind, title: String, runtime: String = "codex") -> Companion.Session {
            .init(kind: WireValue(kind), title: title, runtime: runtime, cwd: nil, status: WireValue(.working), reason: nil, unread: false)
        }
        let overview = Companion.Overview(
            projects: [.init(id: "proj", name: "Runner")],
            tabs: [
                .init(id: "split-chats", project: "proj", name: "Two Chats", pinned: false,
                      panes: .split(WireValue(.row), [0.5, 0.5], .leaf("chat-a"), .leaf("chat-b")), shells: []),
                .init(id: "mixed-chat-first", project: "proj", name: "Chat + Shell", pinned: false,
                      panes: .split(WireValue(.row), [0.5, 0.5], .leaf("chat-m1"), .leaf("shell-m1")), shells: []),
                .init(id: "mixed-shell-first", project: "proj", name: "Shell + Chat", pinned: false,
                      panes: .split(WireValue(.row), [0.5, 0.5], .leaf("shell-m2"), .leaf("chat-m2")), shells: []),
                .init(id: "drawer-live", project: "proj", name: "Drawer Live", pinned: false,
                      panes: .leaf("chat-drawer-live"), shells: ["shell-drawer-live"]),
                .init(id: "drawer-stale", project: "proj", name: "Drawer Stale", pinned: false,
                      panes: .leaf("chat-drawer-stale"), shells: ["shell-drawer-missing"]),
                .init(id: "solo-chat", project: "proj", name: "Solo Chat", pinned: false, panes: .leaf("chat-solo"), shells: []),
                .init(id: "solo-shell", project: "proj", name: "Solo Shell", pinned: false, panes: .leaf("shell-solo"), shells: [])
            ],
            missions: [],
            sessions: [
                "chat-a": session(.chat, title: "Chat A"),
                "chat-b": session(.chat, title: "Chat B"),
                "chat-m1": session(.chat, title: "Chat M1"),
                "shell-m1": session(.shell, title: "Shell M1", runtime: "zsh"),
                "shell-m2": session(.shell, title: "Shell M2", runtime: "zsh"),
                "chat-m2": session(.chat, title: "Chat M2"),
                "chat-drawer-live": session(.chat, title: "Drawer Live Chat"),
                "shell-drawer-live": session(.shell, title: "Drawer Live Shell", runtime: "zsh"),
                "chat-drawer-stale": session(.chat, title: "Drawer Stale Chat"),
                "chat-solo": session(.chat, title: "Solo Chat"),
                "shell-solo": session(.shell, title: "Solo Shell", runtime: "zsh")
            ],
            sidebar: nil
        )
        let connection = MockConnection(overview: overview, features: MockConnection.actionFeatures, scripted: true)
        let host = try await started(connection)

        let splitChatsTab = try #require(host.overview?.tabs.first { $0.id == "split-chats" })
        let splitChatsRow = try #require(host.sidebarRows.first { $0.node.id == "split-chats" })
        let mixedChatFirstRow = try #require(host.sidebarRows.first { $0.node.id == "mixed-chat-first" })
        let mixedShellFirstRow = try #require(host.sidebarRows.first { $0.node.id == "mixed-shell-first" })
        let drawerLiveRow = try #require(host.sidebarRows.first { $0.node.id == "drawer-live" })
        let drawerStaleRow = try #require(host.sidebarRows.first { $0.node.id == "drawer-stale" })
        let soloChatRow = try #require(host.sidebarRows.first { $0.node.id == "solo-chat" })
        let soloShellRow = try #require(host.sidebarRows.first { $0.node.id == "solo-shell" })

        #expect(host.existingPaneCandidates(for: splitChatsTab).contains("chat-solo"))
        #expect(!host.isArchiving(soloShellRow))
        #expect(!drawerLiveRow.isSplit && drawerLiveRow.sessions == ["chat-drawer-live"] && host.actions(for: drawerLiveRow).contains(.archive))
        #expect(!drawerStaleRow.isSplit && drawerStaleRow.sessions == ["chat-drawer-stale"] && host.actions(for: drawerStaleRow).contains(.archive))

        // Archiving one chat in a 2-chat split tab leaves the tab row non-archiving so the surviving pane remains reachable.
        _ = await host.actOnChat(.archive, session: "chat-a")
        #expect(!host.isArchiving(splitChatsRow))
        #expect(host.paneState("chat-a") == "Archiving")
        #expect(host.paneState("chat-b") == "Working")
        #expect(host.paneAccessibilityValue(splitChatsTab, selected: "chat-a", paneIndex: 0, paneCount: 2) == "Archiving, 1 of 2 panes")
        #expect(host.directChats(inTab: splitChatsTab) == ["chat-b"])

        // Archiving both chats in the split tab marks the whole tab row as archiving.
        _ = await host.actOnChat(.archive, session: "chat-b")
        #expect(host.isArchiving(splitChatsRow))
        #expect(host.directChats(inTab: splitChatsTab).isEmpty)

        // Mixed chat + shell tabs never report row-level archiving because the shell pane survives.
        _ = await host.actOnChat(.archive, session: "chat-m1")
        _ = await host.actOnChat(.archive, session: "chat-m2")
        #expect(!host.isArchiving(mixedChatFirstRow))
        #expect(!host.isArchiving(mixedShellFirstRow))

        // A surviving live drawer shell keeps its tab row non-archiving, while a stale/missing drawer ID does not block row archiving.
        _ = await host.actOnChat(.archive, session: "chat-drawer-live")
        #expect(host.archivingChats.contains("chat-drawer-live"))
        #expect(host.paneState("chat-drawer-live") == "Archiving")
        #expect(!host.isArchiving(drawerLiveRow))

        _ = await host.actOnChat(.archive, session: "chat-drawer-stale")
        #expect(host.archivingChats.contains("chat-drawer-stale"))
        #expect(host.isArchiving(drawerStaleRow))

        // Archiving a standalone chat marks its row and removes it from existing split-pane candidates.
        _ = await host.actOnChat(.archive, session: "chat-solo")
        #expect(host.isArchiving(soloChatRow))
        #expect(!host.existingPaneCandidates(for: splitChatsTab).contains("chat-solo"))
        await host.stop()
    }
    @Test func archiveSuppressesTakeControlForChatAndMissionSlotAndRestoresOnFailure() async throws {
        let mac = MockData.mac
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview, features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: overview, feeds: [:], features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let host = try #require(account.hosts.computer(mac))
        let chatID = SessionID(host: mac, local: "shortcuts")
        let slotID = SessionID(host: mac, local: "562-coder")
        let chatSession = try #require(account.hosts.session(chatID))
        let slotSession = try #require(account.hosts.session(slotID))

        func handToDesktop(_ localID: String) async throws {
            let terminal = host.terminal(localID)
            terminal.attach(columns: 48, rows: 30)
            await terminal.drainCommands()
            guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
                Issue.record("Missing snapshot fixture"); return
            }
            snapshot.session = localID
            terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: localID, seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())
            #expect(terminal.canTakeControl && !terminal.canInput)
        }
        try await handToDesktop("shortcuts")
        try await handToDesktop("562-coder")

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 760))
        defer { window.isHidden = true; window.rootViewController = nil }

        func collectLabels(in root: UIView) -> [String] {
            var labels: [String] = []
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                if let element = node as? NSObject {
                    if let label = element.accessibilityLabel, !label.isEmpty { labels.append(label) }
                    if let children = element.accessibilityElements {
                        for child in children { walk(child) }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews { walk(sub) }
                }
            }
            walk(root)
            return labels
        }
        func pump(_ controller: UIViewController) async throws {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            controller.view.layoutIfNeeded()
        }

        // Chat terminal: Take control hides while archiving and returns on archive failure.
        let chatController = UIHostingController(rootView: TerminalPane(session: chatSession).environment(account.hosts))
        window.rootViewController = chatController
        window.makeKeyAndVisible()
        chatController.view.frame = window.bounds
        try await pump(chatController)
        #expect(collectLabels(in: chatController.view).contains("Take control"))

        await connection.hold("archive")
        let chatArchive = Task { await host.actOnChat(.archive, session: "shortcuts") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        try await pump(chatController)
        let chatArchivingLabels = collectLabels(in: chatController.view)
        #expect(!chatArchivingLabels.contains("Take control"))
        #expect(chatArchivingLabels.contains("Archiving"))

        await connection.release(failure: .init(code: "failed", message: "Archive refused"))
        _ = await chatArchive.value
        try await pump(chatController)
        let chatRestoredLabels = collectLabels(in: chatController.view)
        #expect(chatRestoredLabels.contains("Take control"))
        #expect(!chatRestoredLabels.contains("Archiving"))

        // Mission slot terminal: Take control hides while mission archives and returns on failure.
        let slotController = UIHostingController(rootView: TerminalPane(session: slotSession).environment(account.hosts))
        window.rootViewController = slotController
        slotController.view.frame = window.bounds
        try await pump(slotController)
        #expect(collectLabels(in: slotController.view).contains("Take control"))

        await connection.hold("archive")
        let missionArchive = Task { await host.actOnMission(.archive, mission: "562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        try await pump(slotController)
        let slotArchivingLabels = collectLabels(in: slotController.view)
        #expect(!slotArchivingLabels.contains("Take control"))
        #expect(slotArchivingLabels.contains("Archiving"))

        await connection.release(failure: .init(code: "failed", message: "Archive refused"))
        _ = await missionArchive.value
        try await pump(slotController)
        let slotRestoredLabels = collectLabels(in: slotController.view)
        #expect(slotRestoredLabels.contains("Take control"))
        #expect(!slotRestoredLabels.contains("Archiving"))
        #expect(await connection.messages.allSatisfy { $0.requestName != "takeControl" })
    }
}
