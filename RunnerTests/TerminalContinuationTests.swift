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
        #expect(!service.inputPaused && !service.keepsInputPresented, "Background suspend releases control instead of keeping input paused")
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

    @Test func backgroundSuspendReconnectNeverStealsOrFlashesYouBeforeReplayedResized() async throws {
        actor ScriptedResumeConnection: CompanionConnection {
            private(set) var messages: [Companion.ClientMessage] = []
            private var holdNextAttach = false
            private var attachWaiter: CheckedContinuation<JSONValue, Error>?
            var isHoldingAttach: Bool { attachWaiter != nil }

            func holdAttach() { holdNextAttach = true }
            func releaseAttach(_ value: JSONValue) {
                let waiter = attachWaiter
                attachWaiter = nil
                holdNextAttach = false
                waiter?.resume(returning: value)
            }
            func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {}
            func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
                let msg = make(UInt64(messages.count + 1))
                messages.append(msg)
                if case .attach = msg, holdNextAttach {
                    return try await withCheckedThrowingContinuation { attachWaiter = $0 }
                }
                return .null
            }
            func stop(detaching: [String]) async {}
        }

        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot"); return
        }
        snapshot.session = "s"
        snapshot.seq = 10
        snapshot.cols = 52
        snapshot.rows = 36

        // 1) Background suspend with terminalResume available: sends .ifFree with resume: seq,
        //    never transiently flashes .you (or canTakeControl) on Result { resumed: true } before replayed Resized,
        //    and cleanly shows desktop when another client reclaimed control (or .you when still free).
        for replayedController in [Companion.Controller.desktop, .you] {
            let connection = ScriptedResumeConnection()
            let service = TerminalSession(id: "s", connection: connection)
            service.setCanResume(true)
            service.connectionChanged(.connected)
            service.attach(columns: 52, rows: 36)
            await service.drainCommands()
            service.receive(.snapshot(snapshot), applied: AppliedMessage())
            service.receive(.resized(.init(session: "s", seq: 10, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())
            let revisionBefore = service.revision
            #expect(service.canInput && service.controller == .you)

            service.suspend()
            #expect(!service.canInput && !service.inputPaused && service.controller == .none)

            // Even if view layout changes while backgrounded, no premature viewport may be sent before Resized.
            service.attach(columns: 54, rows: 36)
            await connection.holdAttach()
            service.connectionChanged(.connected)
            for _ in 0..<200 where !(await connection.isHoldingAttach) {
                try await Task.sleep(for: .milliseconds(5))
            }
            let attaches = await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }
            let resumeAttach = try #require(attaches.last)
            #expect(resumeAttach.control.effective == .ifFree)
            #expect(resumeAttach.resume == 10)

            // Deliver Result { resumed: true } BEFORE replayed Resized: must NOT flash .you or canTakeControl or send viewport.
            await connection.releaseAttach(.object(["resumed": .bool(true)]))
            await service.drainCommands()
            #expect(service.controller == .none)
            #expect(!service.canInput)
            #expect(!service.canTakeControl)
            #expect(await connection.messages.filter { $0.requestName == "viewport" }.isEmpty)

            // Now deliver the host's replayed Resized update.
            let nextCols: UInt16 = replayedController == .desktop ? 120 : 54
            let nextRows: UInt16 = replayedController == .desktop ? 40 : 36
            service.receive(.resized(.init(session: "s", seq: 11, cols: nextCols, rows: nextRows, controller: replayedController)), applied: AppliedMessage())
            await service.drainCommands()
            #expect(service.revision == revisionBefore)
            #expect(service.controller == replayedController)
            #expect(service.canInput == (replayedController == .you))
            #expect(service.canTakeControl == (replayedController != .you))
        }

        // 2) Background suspend fallback when canResume == false: sends cold Attach with .ifFree (never .take).
        do {
            let connection = MockConnection(scripted: true)
            let service = TerminalSession(id: "s", connection: connection)
            service.setCanResume(false)
            service.connectionChanged(.connected)
            service.attach(columns: 52, rows: 36)
            await service.drainCommands()
            service.receive(.snapshot(snapshot), applied: AppliedMessage())
            service.receive(.resized(.init(session: "s", seq: 10, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())
            #expect(service.canInput)

            service.suspend()
            service.connectionChanged(.connected)
            await service.drainCommands()
            let attaches = await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }
            #expect(attaches.count == 2)
            #expect(attaches.last?.control.effective == .ifFree)
            #expect(attaches.last?.resume == nil)
        }

        // 3) Background suspend fallback when seq == nil (suspended before first snapshot): sends cold Attach with .ifFree.
        do {
            let connection = MockConnection(scripted: true)
            let service = TerminalSession(id: "s", connection: connection)
            service.setCanResume(true)
            service.connectionChanged(.connected)
            service.attach(columns: 52, rows: 36)
            await service.drainCommands()

            service.suspend()
            service.connectionChanged(.connected)
            await service.drainCommands()
            let attaches = await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }
            #expect(attaches.count == 2)
            #expect(attaches.last?.control.effective == .ifFree)
            #expect(attaches.last?.resume == nil)
        }

        // 4) Mid-foreground route drop & route switch (no suspend) preserve .take and immediate resumed .you control.
        do {
            let connection = ScriptedResumeConnection()
            let service = TerminalSession(id: "s", connection: connection)
            service.setCanResume(true)
            service.connectionChanged(.connected)
            service.attach(columns: 52, rows: 36)
            await service.drainCommands()
            service.receive(.snapshot(snapshot), applied: AppliedMessage())
            service.receive(.resized(.init(session: "s", seq: 10, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())

            await connection.holdAttach()
            service.connectionChanged(.reconnecting)
            #expect(service.inputPaused)
            service.connectionChanged(.connected)
            for _ in 0..<200 where !(await connection.isHoldingAttach) {
                try await Task.sleep(for: .milliseconds(5))
            }
            let dropAttach = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(dropAttach.control.effective == .take && dropAttach.resume == 10)
            await connection.releaseAttach(.object(["resumed": .bool(true)]))
            await service.drainCommands()
            #expect(service.canInput && service.controller == .you)

            await connection.holdAttach()
            service.pauseForRouteSwitch()
            _ = service.reattachForRouteSwitch()
            for _ in 0..<200 where !(await connection.isHoldingAttach) {
                try await Task.sleep(for: .milliseconds(5))
            }
            let switchAttach = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(switchAttach.control.effective == .take && switchAttach.resume == 10)
            await connection.releaseAttach(.object(["resumed": .bool(true)]))
            await service.drainCommands()
            #expect(service.canInput && service.controller == .you)
        }

        // 5) Failed background resume followed by sessionStatus(stopped: false) or layout attach() retries
        //    must keep .ifFree until ownership is confirmed or the user explicitly reopens/takes control;
        //    manual reopen and ordinary foreground reconnect still preserve .take.
        do {
            let connection = MockConnection(scripted: true)
            let service = TerminalSession(id: "s", connection: connection)
            service.setCanResume(true)
            service.connectionChanged(.connected)
            service.attach(columns: 52, rows: 36)
            await service.drainCommands()
            service.receive(.snapshot(snapshot), applied: AppliedMessage())
            service.receive(.resized(.init(session: "s", seq: 10, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())
            #expect(service.canInput)

            // Background suspend, then fail the first foreground .ifFree resume attach.
            service.suspend()
            await connection.setFailure(ServiceFailure(code: "timeout", message: "Timed out"))
            service.connectionChanged(.connected)
            await service.drainCommands()
            #expect(service.wantsAttachment && !service.isAttached && service.error != nil)
            let firstResume = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(firstResume.control.effective == .ifFree && firstResume.resume == 10)

            // Automatic retry via overview -> sessionStatus(stopped: false) must keep .ifFree (fail it too to test layout retry next).
            service.sessionStatus(stopped: false)
            await service.drainCommands()
            #expect(service.wantsAttachment && !service.isAttached)
            let statusRetry = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(statusRetry.control.effective == .ifFree && statusRetry.resume == nil)

            // Automatic retry via grid callback attach(columns:rows:) must also keep .ifFree.
            await connection.setFailure(nil)
            service.attach(columns: 54, rows: 36)
            await service.drainCommands()
            let layoutRetry = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(layoutRetry.control.effective == .ifFree && layoutRetry.resume == nil && layoutRetry.cols == 54)

            // Explicit manual reopen (detach -> attach) still uses .take.
            service.detach()
            await service.drainCommands()
            service.attach(columns: 52, rows: 36)
            await service.drainCommands()
            let manualReopen = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(manualReopen.control.effective == .take)

            // Ordinary foreground reconnect holding control (no suspend): even if reconnect fails, status/layout retry retains .take.
            service.receive(.snapshot(snapshot), applied: AppliedMessage())
            service.receive(.resized(.init(session: "s", seq: 10, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())
            #expect(service.canInput)
            await connection.setFailure(ServiceFailure(code: "timeout", message: "Timed out"))
            service.connectionChanged(.reconnecting)
            service.connectionChanged(.connected)
            await service.drainCommands()
            #expect(service.wantsAttachment && !service.isAttached)

            await connection.setFailure(nil)
            service.sessionStatus(stopped: false)
            await service.drainCommands()
            let foregroundRetry = try #require(await connection.messages.compactMap { if case .attach(let req) = $0 { req } else { nil } }.last)
            #expect(foregroundRetry.control.effective == .take)
        }
    }

}
