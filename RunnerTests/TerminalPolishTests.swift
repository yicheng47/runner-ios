import Foundation
import Testing
@testable import Runner

private func session(_ kind: Companion.SessionKind, status: Companion.Status = .working, reason: Companion.NeedsYouReason? = nil, unread: Bool = false) -> Companion.Session {
    .init(kind: WireValue(kind), title: "Session", runtime: kind == .shell ? "zsh" : "codex", cwd: nil, status: WireValue(status), reason: reason.map { WireValue($0) }, unread: unread)
}
private func overview(_ value: Companion.Session, shell: Bool = false) -> Companion.Overview {
    .init(projects: [.init(id: "runner", name: "runner")], tabs: [.init(id: "tab", project: "runner", name: "", pinned: false, panes: shell ? .leaf(nil) : .leaf("s"), shells: shell ? ["s"] : [])], missions: [], sessions: ["s": value], sidebar: nil)
}

@MainActor struct TerminalPolishTests {
    private func started(_ value: Companion.Overview, features: [String] = MockConnection.actionFeatures) async throws -> (HostStore, MockConnection) {
        let connection = MockConnection(overview: value, features: features, scripted: true)
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty && !features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.overview != nil)
        return (host, connection)
    }

    // MARK: Keyboard

    @Test func aSessionOpensWithTheKeyboardDownOnceItCanTakeInput() {
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil)
        #expect(!input.keyboardVisible && !input.drafting && input.opened)
        input.toggleKeyboard()
        #expect(input.keyboardVisible)
        input.toggleKeyboard()
        #expect(!input.keyboardVisible)
    }
    @Test func aSessionThatNeedsYouOpensWithTheKeyboardDownAndThePillRaisesIt() {
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil)
        #expect(!input.keyboardVisible && input.opened)
        input.toggleKeyboard()
        #expect(input.keyboardVisible)
    }
    @Test func onlyAPaneSwitchCanCarryAnOpenKeyboard() {
        #expect(!TerminalInputState.opensKeyboard(carried: nil))
        #expect(TerminalInputState.opensKeyboard(carried: true))
        #expect(!TerminalInputState.opensKeyboard(carried: false))
    }
    @Test func aResumedChatIgnoresStaleCarriedUpThenLaterPaneSwitchesCarryAgain() {
        var input = TerminalInputState()
        input.sessionStopped()
        input.chatResumed()
        #expect(!input.opensKeyboard(carried: true))
        input.sessionCanInput(carried: true)
        #expect(!input.keyboardVisible && input.opened && !input.resumed)
        input.inputLost()
        input.sessionCanInput(carried: true)
        #expect(!input.keyboardVisible, "A reconnect does not apply stale pane state")
        input.reset()
        input.sessionCanInput(carried: true)
        #expect(input.keyboardVisible, "A later pane switch carries again")
    }
    @Test func aPaneSwitchKeepsTheCurrentKeyboardState() {
        var first = TerminalInputState()
        first.sessionCanInput(carried: nil)
        for visible in [true, false] {
            first.toggleKeyboard()
            var next = TerminalInputState()
            next.sessionCanInput(carried: first.typing)
            #expect(next.keyboardVisible == visible)
        }
    }
    @Test func aReconnectNeitherRaisesNorRestoresAKeyboard() {
        for carried in [nil, false, true] as [Bool?] {
            var input = TerminalInputState()
            input.sessionCanInput(carried: carried)
            input.inputLost()
            input.sessionCanInput(carried: true)
            #expect(!input.keyboardVisible && input.opened, "Readiness cannot reapply a carried state")
        }
    }
    @Test func aReconnectDoesNotBringBackAKeyboardThePersonHid() {
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil)
        input.toggleKeyboard()
        input.toggleKeyboard()
        input.inputLost()
        input.sessionCanInput(carried: nil)
        #expect(!input.keyboardVisible)
    }
    @Test func theNextSessionAlsoOpensDownAfterAHide() {
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil)
        input.toggleKeyboard()
        input.reset()
        #expect(input == TerminalInputState())
        input.sessionCanInput(carried: nil)
        #expect(!input.keyboardVisible && input.opened)
    }
    @Test func aStoppedChatThatComesBackKeepsItsKeyboardDown() {
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil)
        input.toggleKeyboard()
        input.sessionStopped()
        #expect(!input.keyboardVisible && !input.opened)
        input.chatResumed()
        input.sessionCanInput(carried: nil)
        #expect(!input.keyboardVisible && input.opened)
    }
    @Test(arguments: [false, true]) func resumeAndReadinessInOneUpdateKeepTheKeyboardDown(carried: Bool) {
        var input = TerminalInputState()
        let stopped = TerminalInputState.Gate(stopped: true, ready: false), live = TerminalInputState.Gate(stopped: false, ready: true)
        input.gateChanged(from: stopped, to: stopped, carried: carried)
        input.gateChanged(from: stopped, to: live, carried: carried)
        #expect(!input.keyboardVisible && input.opened)
        let dropped = TerminalInputState.Gate(stopped: false, ready: false)
        input.gateChanged(from: live, to: dropped, carried: true)
        input.gateChanged(from: dropped, to: live, carried: true)
        #expect(!input.keyboardVisible, "No pending resume opens a later reconnect")
    }
    @Test(arguments: [false, true]) func resumeSettlesWhenReadinessArrivesAfterIt(carried: Bool) {
        var input = TerminalInputState()
        let stopped = TerminalInputState.Gate(stopped: true, ready: false), resumed = TerminalInputState.Gate(stopped: false, ready: false), live = TerminalInputState.Gate(stopped: false, ready: true)
        input.gateChanged(from: stopped, to: resumed, carried: carried)
        #expect(!input.keyboardVisible)
        input.gateChanged(from: resumed, to: live, carried: carried)
        #expect(!input.keyboardVisible && input.opened)
    }
    @Test func aResumedChatThatNeedsYouStillOpensDown() {
        var input = TerminalInputState()
        input.chatResumed()
        input.sessionCanInput(carried: true)
        #expect(!input.keyboardVisible)
    }
    @Test func aDraftOpenedFromRestCountsAsTypingForTheNextPane() {
        var first = TerminalInputState()
        first.sessionCanInput(carried: nil)
        first.openDraft()
        #expect(first.typing && !first.keyboardVisible, "The draft editor holds the keyboard")
        var next = TerminalInputState()
        next.sessionCanInput(carried: first.typing)
        #expect(next.keyboardVisible)
    }
    @Test func closingADraftReturnsToLiveTyping() {
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil)
        input.openDraft()
        input.focusChanged(false)
        input.typeLive()
        #expect(!input.drafting && input.keyboardVisible && input.typing)
    }
    @Test func aDraftIsNotDisturbedByTheSessionBecomingReady() {
        var input = TerminalInputState()
        input.openDraft()
        input.sessionCanInput(carried: nil)
        #expect(input.drafting && !input.keyboardVisible)
    }
    @Test func realChatsAndTerminalsOpenDownAndAResumedChatStaysDown() async throws {
        let account = try await MockAccount.sample()
        defer { account.finish() }
        let store = account.hosts, host = try #require(store.computer(MockData.mac))
        func ready(_ terminal: TerminalSession) async throws {
            for _ in 0..<200 where !terminal.canInput {
                terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(terminal.canInput)
            await terminal.drainCommands()
        }
        for local in ["release", "shell", "shortcuts"] {
            let session = try #require(store.session(.init(host: MockData.mac, local: local)))
            let terminal = try #require(store.terminal(for: session.id))
            terminal.attach(columns: 40, rows: 20)
            try await ready(terminal)
            var input = TerminalInputState()
            input.sessionCanInput(carried: nil)
            #expect(!input.typing)
            if local == "release" {
                input.toggleKeyboard()
                _ = await host.actOnChat(.stop, session: local)
                #expect(host.sessionStopped(local) && !terminal.canInput)
                input.sessionStopped()
                #expect(await host.actOnChat(.resume, session: local) == local)
                #expect(!host.sessionStopped(local))
                input.chatResumed()
                terminal.attach(columns: 40, rows: 20)
                try await ready(terminal)
                input.sessionCanInput(carried: nil)
                #expect(!input.typing)
            }
            terminal.detach()
            await terminal.drainCommands()
        }
    }
    @Test func aReadOnlyOrStoppedSessionCannotTakeInputSoNeverAsks() async throws {
        let (host, connection) = try await started(overview(session(.chat)))
        await connection.status("s", .stopped)
        let terminal = host.terminal("s")
        terminal.attach(columns: 40, rows: 20); await terminal.drainCommands()
        #expect(!terminal.canInput)
        await host.stop()
    }
    @Test(arguments: [false, true]) func moreTogglesOneLayer(shell: Bool) {
        var layer = TerminalKeyLayer.main
        layer.advance()
        #expect(layer == .first)
        #expect(layer.keys(shell: shell) == (shell ? [.text("\u{12}"), .text("~")] : [.text("/"), .text("@")]) + [.backtab, .left, .up, .down, .right])
        layer.advance()
        #expect(layer == .main && layer.keys(shell: shell).isEmpty)
    }
    @Test func layerKeysRetainTheirTerminalBytes() {
        var modes = TerminalInputModes()
        #expect(TerminalKeyLayer.first.keys(shell: false).map { modes.encode($0) } == [[47], [64], [27, 91, 90], [27, 91, 68], [27, 91, 65], [27, 91, 66], [27, 91, 67]])
        #expect(TerminalKeyLayer.first.keys(shell: true).prefix(2).map { modes.encode($0) } == [[18], [126]])
        modes.set(1, enabled: true)
        #expect(TerminalKeyLayer.first.keys(shell: false).suffix(4).map { modes.encode($0) } == [[27, 79, 68], [27, 79, 65], [27, 79, 66], [27, 79, 67]])
    }

    // MARK: Menus

    @Test func chatMenusListRunningAndStoppedActionsInOrder() async throws {
        let (host, connection) = try await started(overview(session(.chat)))
        #expect(host.sessionMenu("s") == [.rename, .pin, .move, .fork, .stop, .archive])
        await connection.status("s", .stopped)
        #expect(host.sessionMenu("s") == [.rename, .pin, .move, .fork, .resume, .archive])
        await host.stop()
    }
    @Test func terminalMenuListsItsOwnActions() async throws {
        let (host, _) = try await started(overview(session(.shell), shell: true))
        #expect(host.sessionMenu("s") == [.rename, .pin, .move, .close])
        await host.stop()
    }
    @Test func eachItemShowsOnlyWhenTheHostListsIt() async throws {
        for (features, chat, shell) in [
            (["rename"], [SidebarAction.rename], [SidebarAction.rename]),
            (["move", "stop"], [.move, .stop], [.move]),
            (["fork"], [], []),
            (["fork", "layout"], [.fork], []),
            (["archive", "close"], [.archive], [.close])
        ] as [([String], [SidebarAction], [SidebarAction])] {
            let (chatHost, _) = try await started(overview(session(.chat)), features: features)
            #expect(chatHost.sessionMenu("s") == chat, "\(features)")
            await chatHost.stop()
            let (shellHost, _) = try await started(overview(session(.shell), shell: true), features: features)
            #expect(shellHost.sessionMenu("s") == shell, "\(features)")
            await shellHost.stop()
        }
    }
    @Test func theMenuHidesOnceNothingIsLeft() async throws {
        let (host, _) = try await started(overview(session(.chat)), features: ["restart"])
        #expect(host.sessionMenu("s").isEmpty)
        #expect(GlassMenuPage.actions(host.sessionMenu("s")) { _ in }.isEmpty)
        await host.stop()
    }
    @Test func menuPagesGroupActionsAndMarkTheDangerousOnes() {
        let page = GlassMenuPage.actions([.rename, .pin, .move, .fork, .resume, .archive]) { _ in }
        #expect(page.groups.map { $0.map(\.title) } == [["Rename", "Pin", "Move to project", "Fork"], ["Resume"], ["Archive"]])
        #expect(page.groups.last?.first?.danger == true && page.groups[1].first?.danger == false)
        let terminal = GlassMenuPage.actions([.rename, .close]) { _ in }
        #expect(terminal.groups.map(\.count) == [1, 1] && terminal.groups.last?.first?.danger == true)
    }
    @Test func moveToProjectChecksTheCurrentProjectThenNoProject() async throws {
        let (host, connection) = try await started(overview(session(.chat)))
        let page = GlassMenuPage.move(host, target: .init(kind: .tab, id: "tab"), current: "runner")
        #expect(page.title == "Move to project")
        #expect(page.groups.map { $0.map(\.title) } == [["runner"], ["No project"]])
        #expect(page.groups[0][0].trailing == .check && page.groups[1][0].trailing == .none)
        let none = GlassMenuPage.move(host, target: .init(kind: .tab, id: "tab"), current: nil)
        #expect(none.groups[0][0].trailing == .none && none.groups[1][0].trailing == .check)
        await host.move(.init(kind: .tab, id: "tab"), project: nil)
        guard case .move(let move) = await connection.messages.last else { Issue.record("Missing move"); return }
        #expect(move.target == .init(kind: .tab, id: "tab") && move.project == nil)
        await host.stop()
    }

    @Test func aFailedMoveIsReportedForItsOwnTab() async throws {
        let (host, connection) = try await started(overview(session(.chat)))
        let target = Companion.ActionTarget(kind: .tab, id: "tab")
        await connection.setFailure(ServiceFailure(code: "failed", message: "Cannot move"))
        await host.move(target, project: nil)
        #expect(host.moveError(for: "tab") == "Cannot move" && host.moveError(for: "other") == nil)
        await connection.setFailure(nil)
        await host.move(target, project: "runner")
        #expect(host.moveError(for: "tab") == nil, "The next move clears it")
        await host.stop()
    }
    @Test func anOpenRowMenuFollowsItsRow() async throws {
        let (host, connection) = try await started(overview(session(.chat)))
        let id = try #require(host.unpinnedItems("runner").first?.head.id)
        func titles() -> [String] { host.row(id: id).map { GlassMenuPage.actions(host.actions(for: $0)) { _ in }.groups.flatMap { $0.map(\.title) } } ?? [] }
        #expect(titles().contains("Stop") && !titles().contains("Resume"))
        await connection.status("s", .stopped)
        #expect(titles().contains("Resume") && !titles().contains("Stop"))
        await connection.state(.reconnecting)
        #expect(titles().isEmpty, "Capabilities expire with the connection")
        await connection.state(.connected)
        await connection.update { $0.tabs = []; $0.sessions = [:] }
        #expect(host.row(id: id) == nil, "A removed row leaves nothing to show")
        await host.stop()
    }
    @Test func theRowMenuLabelsPinFromTheCurrentRow() async throws {
        let (host, _) = try await started(overview(session(.chat)))
        var row = try #require(host.unpinnedItems("runner").first?.head)
        row.pinned = true
        #expect(host.menuLabel(.pin, row: row) == "Unpin")
        row.pinned = false
        #expect(host.menuLabel(.pin, row: row) == "Pin")
        #expect(host.menuLabel(.archive, row: row) == "Archive")
        await host.stop()
    }
    @Test func aSteppedSubmenuIsReadFromTheCurrentPage() {
        func page(check: Bool, move: Bool) -> GlassMenuPage {
            let next = GlassMenuPage(groups: [[GlassMenuItem(id: "p", leading: .symbol("folder"), title: "runner", trailing: check ? .check : .none)]])
            return GlassMenuPage(groups: [[GlassMenuItem(id: "m", leading: .symbol("folder"), title: "Move", next: move ? next : nil)]])
        }
        #expect(page(check: false, move: true).showing("m").groups[0][0].trailing == .none)
        #expect(page(check: true, move: true).showing("m").groups[0][0].trailing == .check, "A later render shows the new state")
        #expect(page(check: false, move: false).showing("m").groups[0][0].id == "m", "It falls back when the submenu is gone")
        #expect(page(check: false, move: true).showing(nil).groups[0][0].id == "m")
    }

    // MARK: Header

    @Test func headerGlyphFollowsStatus() async throws {
        for (status, reason, unread, expected) in [
            (.working, nil, false, .working), (.starting, nil, false, .working),
            (.needsYou, .approval, false, .approval), (.needsYou, .answer, false, .answer), (.needsYou, nil, false, .needsYou),
            (.idle, nil, false, .idle), (.idle, nil, true, .idle), (.stopped, nil, false, .stopped), (.error, nil, false, .error)
        ] as [(Companion.Status, Companion.NeedsYouReason?, Bool, StatusGlyphKind?)] {
            let (host, _) = try await started(overview(session(.chat, status: status, reason: reason, unread: unread)))
            #expect(host.headerGlyph("s") == expected, "\(status)")
            await host.stop()
        }
    }
    @Test func aShellHasNoStoppedGlyph() async throws {
        let (host, _) = try await started(overview(session(.shell, status: .stopped), shell: true))
        #expect(host.headerGlyph("s") == .idle)
        await host.stop()
    }

    // MARK: Stopped chats

    @Test func onlyStoppedChatsGetTheOverlay() async throws {
        let (running, _) = try await started(overview(session(.chat)))
        #expect(running.stoppedChatOverlay("s") == nil)
        await running.stop()
        let (shell, _) = try await started(overview(session(.shell, status: .stopped), shell: true))
        #expect(shell.stoppedChatOverlay("s") == nil, "A terminal has no stopped state")
        await shell.stop()
    }
    @Test func resumeHidesWhenTheHostDoesNotListIt() async throws {
        let (host, _) = try await started(overview(session(.chat, status: .stopped)), features: ["stop"])
        #expect(host.stoppedChatOverlay("s") == .card(.hidden))
        await host.stop()
    }
    @Test func resumeIsDisabledWhileReconnectingOrActedOn() async throws {
        let (host, connection) = try await started(overview(session(.chat, status: .stopped)))
        #expect(host.stoppedChatOverlay("s") == .card(.enabled))
        await connection.hold("rename")
        let acting = Task { await host.actOnChat(.rename, session: "s", name: "Renamed") }
        for _ in 0..<200 where !host.actingOnChat.contains("s") { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.stoppedChatOverlay("s") == .card(.disabled), "Already being acted on")
        await connection.release(); _ = await acting.value
        #expect(host.stoppedChatOverlay("s") == .card(.enabled))
        await connection.state(.reconnecting)
        #expect(host.stoppedChatOverlay("s") == .card(.disabled), "Still listed from the last connection, but not actionable")
        await host.stop()
    }
    @Test func thePillLastsUntilTheChatIsLive() async throws {
        let (host, connection) = try await started(overview(session(.chat, status: .stopped)))
        #expect(await host.actOnChat(.resume, session: "s") == "s")
        #expect(host.stoppedChatOverlay("s") == .resuming, "The request returned, but the host hasn't pushed a running status")
        await connection.status("s", .working)
        #expect(host.stoppedChatOverlay("s") == nil && host.resumingChats.isEmpty)
        await host.stop()
    }
    @Test func theCardReturnsAfterAFailedResumeWithTheError() async throws {
        let (host, connection) = try await started(overview(session(.chat, status: .stopped)))
        await connection.hold("resume")
        let resuming = Task { await host.actOnChat(.resume, session: "s") }
        for _ in 0..<200 where !host.resumingChats.contains("s") { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.stoppedChatOverlay("s") == .resuming)
        await connection.release(failure: ServiceFailure(code: "failed", message: "No resume token"))
        #expect(await resuming.value == nil)
        #expect(host.stoppedChatOverlay("s") == .card(.enabled) && host.chatErrors["s"] == "No resume token")
        await host.stop()
    }
    @Test func aDroppedConnectionEndsThePill() async throws {
        let (host, connection) = try await started(overview(session(.chat, status: .stopped)))
        _ = await host.actOnChat(.resume, session: "s")
        #expect(host.stoppedChatOverlay("s") == .resuming)
        await connection.state(.reconnecting)
        #expect(host.resumingChats.isEmpty && host.stoppedChatOverlay("s") == .card(.disabled))
        await host.stop()
    }
    @Test func resumeFromAnyEntryPointSharesThePill() async throws {
        let (host, connection) = try await started(overview(session(.chat, status: .stopped)))
        let row = try #require(host.unpinnedItems("runner").flatMap(\.rows).first)
        #expect(host.actions(for: row).contains(.resume))
        _ = await host.actOnChat(.resume, session: row.localID)
        #expect(host.stoppedChatOverlay("s") == .resuming)
        await connection.status("s", .working)
        #expect(host.stoppedChatOverlay("s") == nil)
        await host.stop()
    }
}
