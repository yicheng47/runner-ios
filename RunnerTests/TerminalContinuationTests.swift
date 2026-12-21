import Foundation
import Testing
import UIKit
import SwiftUI
@testable import Runner

@MainActor struct TerminalContinuationTests {
    @Test func inputPausesAcrossAReconnectButEndsWhenControlIsReallyLost() async throws {
        let connection = MockConnection(scripted: true)
        let service = TerminalSession(id: "s", connection: connection)
        service.connectionChanged(.connected)
        service.attach(columns: 40, rows: 20)
        #expect(!service.inputPaused, "Nothing to resume before the phone first has control")
        guard case .snapshot(let snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        func attached(_ controller: Companion.Controller) {
            service.receive(.snapshot(snapshot), applied: AppliedMessage())
            service.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: controller)), applied: AppliedMessage())
        }
        attached(.you)
        #expect(service.canInput && service.keepsInputPresented && !service.inputPaused)
        service.connectionChanged(.reconnecting)
        #expect(!service.canInput && service.inputPaused && service.keepsInputPresented)
        service.send([97], allowed: true)
        await connection.expectInputs([], from: service)
        #expect(service.latestQueuedInputWriteID == 0, "Input typed while paused is dropped")
        service.connectionChanged(.offline)
        #expect(service.inputPaused && !service.keepsInputPresented, "Can’t reach hides the keyboard but keeps the intent")
        service.connectionChanged(.connected)
        #expect(service.inputPaused && service.keepsInputPresented, "Still re-attaching")
        attached(.you)
        #expect(service.canInput && !service.inputPaused)
        service.suspend()
        #expect(service.inputPaused, "An expired background task keeps the intent for the return")
        service.connectionChanged(.connected); attached(.desktop)
        #expect(!service.canInput && !service.inputPaused && !service.keepsInputPresented && service.canTakeControl)
        service.connectionChanged(.reconnecting)
        #expect(!service.inputPaused, "Reconnecting does not bring back control the desktop took")
        service.connectionChanged(.connected); attached(.you)
        service.connectionChanged(.unknownDevice)
        #expect(!service.inputPaused)
        service.connectionChanged(.connected); attached(.you)
        service.detach()
        #expect(!service.inputPaused)
    }

    @Test func detachCancelsQueuedWritesAndReconnectNeverReplaysInput() async throws {
        let connection = MockConnection(scripted: true)
        guard case .snapshot(let snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        let terminal = TerminalSession(id: snapshot.session, connection: connection)
        func restoreControl() {
            terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
            terminal.receive(.resized(.init(session: terminal.id, seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        }
        var submitted: [UInt64] = []
        terminal.onInputWriteSubmitted = { submitted.append($0) }
        terminal.connectionChanged(.connected)
        terminal.attach(columns: 100, rows: 30)
        await terminal.drainCommands()
        restoreControl()
        terminal.draft = "unsent"

        await connection.hold("input")
        terminal.paste("submitted", allowed: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while await connection.held == nil && ContinuousClock.now < deadline { await Task.yield() }
        #expect(await connection.held != nil)
        terminal.compose("queued", allowed: true)
        terminal.send([97], allowed: true)
        #expect(terminal.latestQueuedInputWriteID == 3)
        #expect(terminal.latestSubmittedInputWriteID == 1)
        #expect(submitted == [1])

        // Start draining the old chain before detach replaces it, so even cancelled writes have finished when we inspect the requests.
        let detach = Task { @MainActor in
            terminal.detach()
            await terminal.drainCommands()
            await connection.release()
        }
        await terminal.drainCommands()
        await detach.value
        #expect(await connection.messages.map(\.requestName) == ["attach", "input", "detach"])
        await connection.expectInputs(["submitted"], from: terminal)

        terminal.attach(columns: 100, rows: 30)
        await terminal.drainCommands()
        restoreControl()
        await connection.expectInputs(["submitted"], from: terminal)
        terminal.connectionChanged(.reconnecting)
        #expect(terminal.inputPaused)
        terminal.paste("paused", allowed: true)
        terminal.connectionChanged(.connected)
        await terminal.drainCommands()
        #expect(!terminal.canInput)
        terminal.compose("no control", allowed: true)
        await connection.expectInputs(["submitted"], from: terminal)
        #expect(terminal.latestQueuedInputWriteID == 3)
        #expect(terminal.latestSubmittedInputWriteID == 1)
        #expect(submitted == [1])
        #expect(terminal.draft == "unsent")

        restoreControl()
        await connection.expectInputs(["submitted"], from: terminal)
        terminal.compose("fresh", allowed: true)
        await connection.expectInputs(["submitted", "fresh\r"], from: terminal)
        #expect(terminal.latestQueuedInputWriteID == 4)
        #expect(terminal.latestSubmittedInputWriteID == 4)
        #expect(submitted == [1, 4])
    }

    @Test func aResyncKeepsInputPresentedWhileTheSnapshotComesBack() async throws {
        let connection = MockConnection(scripted: true)
        let service = TerminalSession(id: "s", connection: connection)
        service.connectionChanged(.connected)
        service.attach(columns: 40, rows: 20)
        guard case .snapshot(let snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        service.receive(.snapshot(snapshot), applied: AppliedMessage())
        service.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        #expect(service.canInput)
        service.receive(.output(.init(session: "s", seq: snapshot.seq + 40, data: .init(Data("gap".utf8)))), applied: AppliedMessage())
        #expect(!service.canInput && service.inputPaused && service.keepsInputPresented)
    }
    @Test func typingReturnsToTheLatestOutputButWheelReportsDoNot() async throws {
        let connection = MockConnection(scripted: true)
        let service = TerminalSession(id: "s", connection: connection)
        service.connectionChanged(.connected)
        service.attach(columns: 40, rows: 20)
        guard case .snapshot(let snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        service.receive(.snapshot(snapshot), applied: AppliedMessage())
        service.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        var returned = 0
        service.returnToLatest = { returned += 1 }
        service.send([97], allowed: true); #expect(returned == 1)
        service.encodeKey = { _ in [9] }; service.sendKey(.tab); #expect(returned == 2)
        service.paste("x", allowed: true); #expect(returned == 3)
        service.compose("x", allowed: true); #expect(returned == 4)
        service.send([97], allowed: true, returnsToLatest: false); #expect(returned == 4)
        service.send([97], allowed: false); #expect(returned == 4)
        await connection.expectInputs(["a", "\t", "x", "x\r", "a"], from: service)
    }
    @Test func stoppedAttachCannotTakeControlOrRetryOnLayoutChanges() async throws {
        let connection = MockConnection(scripted: true, failure: ServiceFailure(code: "notRunning", message: "The session has no live terminal."))
        let service = TerminalSession(id: "s", connection: connection)
        service.connectionChanged(.connected)
        service.takeControl()
        #expect(!service.canTakeControl)
        service.attach(columns: 40, rows: 20); await service.drainCommands()
        #expect(service.closed && !service.isAttached && service.state == .connected)
        #expect(service.error == nil && !service.canInput && !service.canTakeControl)
        service.attach(columns: 40, rows: 30)
        service.takeControl(); service.send([97], allowed: true)
        await service.drainCommands()
        #expect(await connection.messages.map(\.requestName) == ["attach"])
        await connection.setFailure(nil)
        service.detach(); service.attach(columns: 40, rows: 30); await service.drainCommands()
        #expect(await connection.messages.count == 2)
        #expect(!service.closed && service.isAttached && !service.canTakeControl)
        guard case .snapshot(let snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        service.receive(.snapshot(snapshot), applied: AppliedMessage())
        #expect(!service.canTakeControl)
        service.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())
        #expect(service.canTakeControl)
        service.takeControl(); await service.drainCommands()
        #expect(await connection.messages.last?.requestName == "takeControl")
        service.detach(); await service.drainCommands()
    }

    @Test(arguments: [Companion.ClosedReason.exited, .stopped, .archived])
    func closedTerminalKeepsOutputAndCanReattachAfterRestart(_ reason: Companion.ClosedReason) async throws {
        let connection = MockConnection(scripted: true)
        let terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected); terminal.attach(columns: 40, rows: 20)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        snapshot.data = .init(Data("Finished process\r\n".utf8))
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        #expect(terminal.canInput)
        let output = terminal.output
        terminal.receive(.closed(.init(session: "s", reason: WireValue(reason))), applied: AppliedMessage())
        #expect(terminal.closed && !terminal.canInput && !terminal.canTakeControl)
        #expect(terminal.output == output && !output.isEmpty)
        terminal.takeControl(); terminal.compose("ignored", allowed: true)
        await terminal.drainCommands()
        #expect(await connection.messages.count == 1)
        terminal.connectionChanged(.disconnected); terminal.connectionChanged(.connected)
        await terminal.drainCommands()
        #expect(!terminal.closed && !terminal.canTakeControl)
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        #expect(terminal.canInput)
        terminal.detach(); await terminal.drainCommands()
    }

    @Test func attachFailureDoesNotPretendAnotherClientHasControl() async {
        let connection = MockConnection(scripted: true, failure: ServiceFailure(code: "failed", message: "Could not attach."))
        let terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected); terminal.attach(columns: 40, rows: 20)
        await terminal.drainCommands()
        #expect(!terminal.closed && terminal.error != nil && !terminal.canTakeControl)
        terminal.takeControl(); await terminal.drainCommands()
        #expect(await connection.messages.count == 1)
        terminal.detach(); await terminal.drainCommands()
    }

    @Test func layoutChangesBeforeAttachmentCompletesSendTheLatestViewport() async throws {
        let connection = MockConnection(scripted: true)
        let service = TerminalSession(id: "s", connection: connection)
        service.connectionChanged(.connected); service.attach(columns: 52, rows: 36)
        await service.drainCommands()
        service.attach(columns: 52, rows: 28)
        service.attach(columns: 52, rows: 20)
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        snapshot.session = "s"; snapshot.seq = 1; snapshot.cols = 52; snapshot.rows = 36
        service.receive(.snapshot(snapshot), applied: AppliedMessage())
        #expect(await connection.messages.count == 1)
        service.receive(.resized(.init(session: "s", seq: 1, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())
        await service.drainCommands()
        let messages = await connection.messages
        #expect(messages.map(\.requestName) == ["attach", "viewport"])
        guard case .viewport(let viewport) = messages.last else { Issue.record("Missing latest viewport"); return }
        #expect(viewport.cols == 52 && viewport.rows == 20)
        service.receive(.resized(.init(session: "s", seq: 2, cols: 52, rows: 20, controller: .you)), applied: AppliedMessage())
        await service.drainCommands()
        #expect(await connection.messages.count == 2)
        service.detach(); await service.drainCommands()
    }

}
