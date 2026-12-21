import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct SessionSwipeTests {
    private let mac = MockData.mac

    private func started(_ overview: Companion.Overview? = nil, features: [String] = MockConnection.features) async throws -> (host: HostStore, connection: MockConnection) {
        let value = overview ?? MockData.overview(for: mac)
        let connection = MockConnection(overview: value, features: features)
        let host = HostStore(computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty && !features.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview != nil)
        return (host, connection)
    }

    @Test func directionLockingTrayWidthsAndConfirmationClassification() {
        // Horizontal drags (fast flicks and slow zero-velocity drags) lock horizontally; vertical and steep diagonals yield to scroll.
        #expect(SessionSwipeController.horizontalDirection(translation: CGPoint(x: -14, y: 2), velocity: CGPoint(x: -240, y: 12)) == -240)
        #expect(SessionSwipeController.horizontalDirection(translation: CGPoint(x: 16, y: 3), velocity: .zero) == 16)
        #expect(SessionSwipeController.horizontalDirection(translation: CGPoint(x: -8, y: 18), velocity: CGPoint(x: -40, y: 180)) == nil)
        #expect(SessionSwipeController.horizontalDirection(translation: CGPoint(x: -10, y: 10), velocity: .zero) == nil)
        #expect(SessionSwipeController.horizontalDirection(translation: .zero, velocity: .zero) == nil)

        // Tray widths stay bounded and match leading, single-close, single-archive, and two-action trailing layouts.
        #expect(SessionSwipeController.trayWidth(for: []) == 0)
        #expect(SessionSwipeController.trayWidth(for: [.pin]) == 82)
        #expect(SessionSwipeController.trayWidth(for: [.archive]) == 82)
        #expect(SessionSwipeController.trayWidth(for: [.close]) == 90)
        #expect(SessionSwipeController.trayWidth(for: [.stop, .archive]) == 156)
        #expect(SessionSwipeController.trayWidth(for: [.stopAll, .archive]) == 156)
        #expect(SessionSwipeController.trayWidth(for: [.resume, .archive]) == 156)
        #expect(SessionSwipeController.trayWidth(for: [.stop, .archive], maxRowWidth: 200) == 136)

        // Exactly stopAll, archive, and close hold the row open for confirmation.
        #expect(SidebarSessionRow.requiresConfirmation(.archive))
        #expect(SidebarSessionRow.requiresConfirmation(.stopAll))
        #expect(SidebarSessionRow.requiresConfirmation(.close))
        #expect(!SidebarSessionRow.requiresConfirmation(.pin))
        #expect(!SidebarSessionRow.requiresConfirmation(.stop))
        #expect(!SidebarSessionRow.requiresConfirmation(.resume))
        #expect(!SidebarSessionRow.requiresConfirmation(.rename))
    }

    @Test func dragPhysicsRubberBandAndSettlementThresholds() {
        // 1:1 within bounds, bounded asymptotic rubber-band past tray width, and zero-clamp when an edge has no actions.
        #expect(SessionSwipeController.draggedOffset(raw: -80, baseOffset: 0, leadingWidth: 82, trailingWidth: 156) == -80)
        let overswiped = SessionSwipeController.draggedOffset(raw: -220, baseOffset: 0, leadingWidth: 82, trailingWidth: 156)
        #expect(overswiped < -156 && overswiped > -180)
        #expect(SessionSwipeController.draggedOffset(raw: 50, baseOffset: 0, leadingWidth: 0, trailingWidth: 90) == 0)
        #expect(SessionSwipeController.draggedOffset(raw: -50, baseOffset: 0, leadingWidth: 82, trailingWidth: 0) == 0)

        // Dragging an open trailing row past 0 clamps at 0 instead of accidentally revealing leading Pin.
        #expect(SessionSwipeController.draggedOffset(raw: 36, baseOffset: -156, leadingWidth: 82, trailingWidth: 156) == 0)
        #expect(SessionSwipeController.draggedOffset(raw: -36, baseOffset: 82, leadingWidth: 82, trailingWidth: 156) == 0)

        // Settling from closed: deliberate drag, fast flick, short drag cancel, and reverse flick cancel.
        #expect(SessionSwipeController.settledEdge(offset: -60, baseOffset: 0, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == .trailing)
        #expect(SessionSwipeController.settledEdge(offset: -20, baseOffset: 0, velocityX: -450, leadingWidth: 82, trailingWidth: 156) == .trailing)
        #expect(SessionSwipeController.settledEdge(offset: -20, baseOffset: 0, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == nil)
        #expect(SessionSwipeController.settledEdge(offset: -120, baseOffset: 0, velocityX: 350, leadingWidth: 82, trailingWidth: 156) == nil)
        #expect(SessionSwipeController.settledEdge(offset: 48, baseOffset: 0, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == .leading)
        #expect(SessionSwipeController.settledEdge(offset: 20, baseOffset: 0, velocityX: 420, leadingWidth: 82, trailingWidth: 156) == .leading)
        #expect(SessionSwipeController.settledEdge(offset: 60, baseOffset: 0, velocityX: -350, leadingWidth: 82, trailingWidth: 156) == nil)

        // Settling from open: slight nudge stays open, >= 35% drag or closing flick closes cleanly.
        #expect(SessionSwipeController.settledEdge(offset: -140, baseOffset: -156, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == .trailing)
        #expect(SessionSwipeController.settledEdge(offset: -90, baseOffset: -156, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == nil)
        #expect(SessionSwipeController.settledEdge(offset: -140, baseOffset: -156, velocityX: 320, leadingWidth: 82, trailingWidth: 156) == nil)
        #expect(SessionSwipeController.settledEdge(offset: 70, baseOffset: 82, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == .leading)
        #expect(SessionSwipeController.settledEdge(offset: 40, baseOffset: 82, velocityX: 0, leadingWidth: 82, trailingWidth: 156) == nil)
    }

    @Test func singleOpenRowExclusivityAndConfirmationHoldLifecycle() {
        let controller = SessionSwipeController(tapUnlockDelay: .milliseconds(25))
        let rowA = SwipeRowTarget(rowID: "row-a", frame: CGRect(x: 18, y: 120, width: 357, height: 52), leadingWidth: 82, trailingWidth: 156)
        let rowB = SwipeRowTarget(rowID: "row-b", frame: CGRect(x: 18, y: 176, width: 357, height: 52), leadingWidth: 82, trailingWidth: 90)

        // Swipe Row A trailing open.
        controller.beginDrag(target: rowA, animated: false)
        controller.updateDrag(translationX: -120)
        #expect(controller.isDragging)
        #expect(controller.offset(for: "row-a") == -120)
        #expect(controller.offset(for: "row-b") == 0)
        controller.endDrag(velocityX: 0, animated: false)
        #expect(!controller.isDragging)
        #expect(controller.openRowID == "row-a")
        #expect(controller.openEdge == .trailing)
        #expect(controller.offset(for: "row-a") == -156)

        // Swiping Row B closes Row A immediately so at most one row is open.
        controller.beginDrag(target: rowB, animated: false)
        #expect(controller.offset(for: "row-a") == 0)
        #expect(!controller.isOpen("row-a"))
        controller.updateDrag(translationX: -70)
        controller.endDrag(velocityX: 0, animated: false)
        #expect(controller.openRowID == "row-b")
        #expect(controller.offset(for: "row-b") == -90)

        // Tapping a confirmation-gated action holds Row B visibly open while the dialog is presented.
        controller.beginConfirmation(for: "row-b")
        #expect(controller.isConfirmationPresented)
        #expect(controller.openRowID == "row-b")
        #expect(controller.offset(for: "row-b") == -90)

        // Normal close, outside tap, tap consumption, and starting another drag cannot close Row B during confirmation.
        controller.close(animated: false)
        controller.dismissFromOutsideTap(animated: false)
        #expect(!controller.consumeTapToClose(animated: false))
        controller.beginDrag(target: rowA, animated: false)
        #expect(controller.openRowID == "row-b")
        #expect(controller.offset(for: "row-b") == -90)

        // Mismatched row dismissal leaves confirmation held; matching Cancel/backdrop dismissal releases hold while leaving Row B open.
        controller.dismissConfirmation(for: "row-a")
        #expect(controller.isConfirmationPresented && controller.openRowID == "row-b")

        controller.dismissConfirmation(for: "row-b")
        #expect(!controller.isConfirmationPresented)
        #expect(controller.openRowID == "row-b")
        #expect(controller.offset(for: "row-b") == -90)

        // Confirm ordering A: binding setter clears confirmation first, then Confirm button closes Row B.
        controller.beginConfirmation(for: "row-b")
        controller.dismissConfirmation(for: "row-b")
        controller.completeConfirmation(for: "row-b", animated: false)
        #expect(!controller.isConfirmationPresented && controller.openRowID == nil && controller.offset(for: "row-b") == 0)

        // Confirm ordering B: Confirm button runs first, then binding setter runs as an idempotent no-op.
        controller.beginDrag(target: rowB, animated: false)
        controller.updateDrag(translationX: -70)
        controller.endDrag(velocityX: 0, animated: false)
        controller.beginConfirmation(for: "row-b")
        controller.completeConfirmation(for: "row-b", animated: false)
        controller.dismissConfirmation(for: "row-b")
        #expect(!controller.isConfirmationPresented && controller.openRowID == nil && controller.offset(for: "row-b") == 0)
    }

    @Test func geometryFirstHitResolutionRunsResolverOnlyForIntersectingCandidates() {
        let listFrame = CGRect(x: 16, y: 100, width: 370, height: 600)
        var frames: [String: CGRect] = [:]
        for i in 0..<6 {
            frames["row-\(i)"] = CGRect(x: 40, y: 110 + CGFloat(i) * 60, width: 344, height: 52)
        }

        // Hitting row-3 invokes the resolver exactly once (for row-3 only, never for disjoint rows).
        var resolvedIDs: [String] = []
        let hit = SessionSwipeController.resolveHitTarget(
            at: CGPoint(x: 22, y: 110 + 3 * 60 + 20), // indented gutter inside listFrame
            listFrame: listFrame,
            rowFrames: frames
        ) { id, frame in
            resolvedIDs.append(id)
            return SwipeRowTarget(rowID: id, frame: frame, leadingWidth: 82, trailingWidth: 156)
        }
        #expect(hit?.rowID == "row-3")
        #expect(resolvedIDs == ["row-3"])

        // Touching empty gap between rows or below effectiveListFrame invokes the resolver zero times.
        resolvedIDs.removeAll()
        let gapMiss = SessionSwipeController.resolveHitTarget(
            at: CGPoint(x: 200, y: 166), // gap between row-0 (110..162) and row-1 (170..222)
            listFrame: listFrame,
            rowFrames: frames
        ) { id, frame in
            resolvedIDs.append(id)
            return SwipeRowTarget(rowID: id, frame: frame, leadingWidth: 82, trailingWidth: 156)
        }
        #expect(gapMiss == nil && resolvedIDs.isEmpty)

        let dockMiss = SessionSwipeController.resolveHitTarget(
            at: CGPoint(x: 200, y: 740),
            listFrame: listFrame,
            rowFrames: frames
        ) { id, frame in
            resolvedIDs.append(id)
            return SwipeRowTarget(rowID: id, frame: frame, leadingWidth: 82, trailingWidth: 156)
        }
        #expect(dockMiss == nil && resolvedIDs.isEmpty)
    }

    @Test func rtlLayoutMirrorsPanDirectionDisplacementVisualOffsetAndActionHitRects() throws {
        // In RTL, physical right drag reveals trailing (semantic < 0), physical left drag reveals leading (semantic > 0).
        #expect(SessionSwipeController.horizontalDirection(translation: CGPoint(x: 18, y: 2), velocity: .zero, isRTL: true) == -18)
        #expect(SessionSwipeController.horizontalDirection(translation: CGPoint(x: -18, y: 2), velocity: .zero, isRTL: true) == 18)
        #expect(SessionSwipeController.visualOffset(for: -156, isRTL: false) == -156)
        #expect(SessionSwipeController.visualOffset(for: -156, isRTL: true) == 156)
        #expect(SessionSwipeController.visualOffset(for: 82, isRTL: true) == -82)

        let controller = SessionSwipeController()
        let rowFrame = CGRect(x: 18, y: 160, width: 366, height: 52)
        let rowFrames = ["rtl-row": rowFrame]
        let target = SwipeRowTarget(rowID: "rtl-row", frame: rowFrame, leadingWidth: 82, trailingWidth: 156)

        // Physical rightward drag in RTL opens trailing actions on the LEFT edge.
        controller.beginDrag(target: target, animated: false)
        controller.updateDrag(translationX: 120, isRTL: true)
        #expect(controller.offset(for: "rtl-row") == -120)
        controller.endDrag(velocityX: 0, isRTL: true, animated: false)
        #expect(controller.openEdge == .trailing && controller.offset(for: "rtl-row") == -156)
        let trailingRect = try #require(controller.openActionRect(rowFrames: rowFrames, isRTL: true))
        #expect(trailingRect == CGRect(x: rowFrame.minX, y: rowFrame.minY, width: 156, height: 52))
        #expect(controller.isPointInOpenActionTray(CGPoint(x: rowFrame.minX + 30, y: 186), rowFrames: rowFrames, isRTL: true))
        #expect(!controller.isPointInOpenActionTray(CGPoint(x: rowFrame.maxX - 30, y: 186), rowFrames: rowFrames, isRTL: true))

        // Close and drag physically leftward in RTL to open leading actions on the RIGHT edge.
        controller.close(animated: false)
        controller.beginDrag(target: target, animated: false)
        controller.updateDrag(translationX: -70, isRTL: true)
        #expect(controller.offset(for: "rtl-row") == 70)
        controller.endDrag(velocityX: 0, isRTL: true, animated: false)
        #expect(controller.openEdge == .leading && controller.offset(for: "rtl-row") == 82)
        let leadingRect = try #require(controller.openActionRect(rowFrames: rowFrames, isRTL: true))
        #expect(leadingRect == CGRect(x: rowFrame.maxX - 82, y: rowFrame.minY, width: 82, height: 52))
        #expect(controller.isPointInOpenActionTray(CGPoint(x: rowFrame.maxX - 24, y: 186), rowFrames: rowFrames, isRTL: true))
        #expect(!controller.isPointInOpenActionTray(CGPoint(x: rowFrame.minX + 24, y: 186), rowFrames: rowFrames, isRTL: true))
    }

    @Test func outsideTapSuppressionAndActionTrayHitTestingWorkInLTR() async throws {
        let controller = SessionSwipeController(tapUnlockDelay: .milliseconds(30))
        let indentedFrame = CGRect(x: 40, y: 160, width: 344, height: 52)
        let otherFrame = CGRect(x: 18, y: 216, width: 366, height: 52)
        let rowFrames = ["indented": indentedFrame, "other": otherFrame]

        let target = SwipeRowTarget(rowID: "indented", frame: indentedFrame, leadingWidth: 82, trailingWidth: 156)
        controller.beginDrag(target: target, animated: false)
        controller.updateDrag(translationX: -120)
        controller.endDrag(velocityX: 0, animated: false)
        let trailingRect = try #require(controller.openActionRect(rowFrames: rowFrames))
        #expect(trailingRect == CGRect(x: indentedFrame.maxX - 156, y: indentedFrame.minY, width: 156, height: 52))
        #expect(controller.isPointInOpenActionTray(CGPoint(x: indentedFrame.maxX - 24, y: 186), rowFrames: rowFrames))
        #expect(!controller.isPointInOpenActionTray(CGPoint(x: indentedFrame.minX + 40, y: 186), rowFrames: rowFrames))
        #expect(!controller.isPointInOpenActionTray(CGPoint(x: 350, y: 240), rowFrames: rowFrames))

        // Outside tap closes the swipe and suppresses same-event row tap until the unlock window clears.
        controller.dismissFromOutsideTap(animated: false)
        #expect(!controller.hasOpenSwipe)
        #expect(controller.consumeTapToClose(animated: false))
        try await Task.sleep(for: .milliseconds(60))
        #expect(!controller.consumeTapToClose(animated: false))

        // Leading action rect sits strictly on the leading edge in LTR.
        controller.beginDrag(target: target, animated: false)
        controller.updateDrag(translationX: 70)
        controller.endDrag(velocityX: 0, animated: false)
        let leadingRect = try #require(controller.openActionRect(rowFrames: rowFrames))
        #expect(leadingRect == CGRect(x: indentedFrame.minX, y: indentedFrame.minY, width: 82, height: 52))
        #expect(controller.isPointInOpenActionTray(CGPoint(x: indentedFrame.minX + 20, y: 186), rowFrames: rowFrames))
        #expect(!controller.isPointInOpenActionTray(CGPoint(x: indentedFrame.maxX - 20, y: 186), rowFrames: rowFrames))

        // Direct row tap while open closes the swipe and returns true so the row does not navigate.
        #expect(controller.consumeTapToClose(animated: false))
        #expect(!controller.hasOpenSwipe)
    }

    @Test func confirmationValidationRejectsSplitTabAndStoppedMissionWhileKeepingBenignUpdatesValid() async throws {
        var overview = MockData.overview(for: mac)
        let (host, connection) = try await started(overview)
        defer { Task { await host.stop() } }

        // 1. Benign overview update (title/status change) keeps a swipe Archive confirmation valid.
        let chatRowID = try #require(host.sidebarRows.first { $0.localID == "shortcuts" }).id
        let archiveTarget = RowConfirmation.SessionTarget(rowID: chatRowID, action: .archive, fromSwipe: true)
        #expect(SidebarSessionRow.validatedConfirmationRow(for: archiveTarget, in: host)?.localID == "shortcuts")

        overview.sessions["shortcuts"]?.title = "Renamed while dialog open"
        overview.sessions["shortcuts"]?.status = WireValue(.idle)
        host.applyOverview(overview)
        let liveAfterBenign = SidebarSessionRow.validatedConfirmationRow(for: archiveTarget, in: host)
        #expect(liveAfterBenign?.title == "Renamed while dialog open")

        // 2. Desktop splits the chat's tab while Archive confirmation is open: old row ID disappears and split row has no Archive.
        let splitChatRow = try #require(host.sidebarRows.first { $0.localID == "release" })
        let splitTarget = RowConfirmation.SessionTarget(rowID: splitChatRow.id, action: .archive, fromSwipe: true)
        #expect(SidebarSessionRow.validatedConfirmationRow(for: splitTarget, in: host) != nil)

        // Capture a real RowConfirmation built through the row's menu/confirmation path before the split.
        var capturedConfirmation: RowConfirmation?
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 120)
        let account = try MockAccount([.init(id: mac, name: "MacBook Pro", overview: overview)])
        try await account.start()
        defer { account.finish() }
        let mountedHost = try #require(account.hosts.computer(mac))
        let mountedConn = account.connection(mac)
        let mountedRelease = try #require(mountedHost.row(id: splitChatRow.id))
        let rowView = SidebarSessionRow(
            row: mountedRelease,
            host: mountedHost,
            grid: nil,
            open: {},
            started: { _ in },
            confirm: { capturedConfirmation = $0 }
        )
        .environment(account.hosts)
        window.rootViewController = UIHostingController(rootView: rowView)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))

        // Trigger the Archive confirmation via the row's VoiceOver custom action (same askToConfirm path).
        func findRowAX(in root: Any, id targetID: String) -> NSObject? {
            guard let el = root as? NSObject else { return nil }
            let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            if el.responds(to: idSelector), (el.value(forKey: "accessibilityIdentifier") as? String) == targetID { return el }
            if let children = el.accessibilityElements {
                for child in children { if let found = findRowAX(in: child, id: targetID) { return found } }
            }
            let count = el.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for i in 0..<count { if let child = el.accessibilityElement(at: i), let found = findRowAX(in: child, id: targetID) { return found } }
            }
            if let view = el as? UIView {
                for subview in view.subviews { if let found = findRowAX(in: subview, id: targetID) { return found } }
            }
            return nil
        }
        let releaseAX = try #require(findRowAX(in: window, id: "sessions.session.\(mac.rawValue).release"))
        let archiveAction = try #require(releaseAX.accessibilityCustomActions?.first { $0.name == "Archive" })
        _ = archiveAction.actionHandler?(archiveAction)
        let confirmation = try #require(capturedConfirmation)
        #expect(confirmation.target == RowConfirmation.SessionTarget(rowID: splitChatRow.id, action: .archive, fromSwipe: false))

        // Now split the "release" tab remotely so it becomes a split tab without Archive.
        var splitOverview = overview
        splitOverview.sessions["split-peer"] = MockData.session("Peer", cwd: "/tmp")
        if let tidx = splitOverview.tabs.firstIndex(where: { $0.id == "release" }) {
            splitOverview.tabs[tidx].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("release"), .leaf("split-peer"))
        }
        host.applyOverview(splitOverview)
        mountedHost.applyOverview(splitOverview)
        #expect(SidebarSessionRow.validatedConfirmationRow(for: splitTarget, in: host) == nil)
        #expect(SidebarSessionRow.validatedConfirmationRow(for: try #require(confirmation.target), in: mountedHost) == nil)

        // Executing the captured confirmation after the split must NOT send actOnChat(.archive) for the split pane.
        confirmation.perform()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await mountedConn.messages.allSatisfy { $0.requestName != "archive" })

        // 3. Stopping a mission remotely invalidates a pending Stop all confirmation.
        let missionRowID = try #require(host.sidebarRows.first { $0.localID == "562" }).id
        let stopAllTarget = RowConfirmation.SessionTarget(rowID: missionRowID, action: .stopAll, fromSwipe: true)
        #expect(SidebarSessionRow.validatedConfirmationRow(for: stopAllTarget, in: host) != nil)
        if let midx = splitOverview.missions.firstIndex(where: { $0.id == "562" }) {
            splitOverview.missions[midx].state = WireValue(.stopped)
            for member in splitOverview.missions[midx].members {
                splitOverview.sessions[member.session]?.status = WireValue(.stopped)
            }
        }
        host.applyOverview(splitOverview)
        #expect(SidebarSessionRow.validatedConfirmationRow(for: stopAllTarget, in: host) == nil)
        #expect(await connection.messages.allSatisfy { $0.requestName != "stopMission" })
    }

    @Test func reconcileSurvivesLiveUpdatesAndClosesOnArchivingRemovalOrDisconnect() async throws {
        var overview = MockData.overview(for: mac)
        let (host, connection) = try await started(overview)
        defer { Task { await host.stop() } }

        let controller = SessionSwipeController()
        var abortedTouches = 0
        controller.callbacks.onAbortTouch = { abortedTouches += 1 }

        func resolve(_ rowID: String) -> SwipeRowTarget? {
            guard host.state == .connected, let row = host.row(id: rowID), !host.isArchiving(row) else { return nil }
            let leadingActions = host.swipeActions(for: row, leading: true)
            let trailingActions = host.swipeActions(for: row, leading: false)
            let leading = SessionSwipeController.trayWidth(for: leadingActions)
            let trailing = SessionSwipeController.trayWidth(for: trailingActions)
            guard leading > 0 || trailing > 0 else { return nil }
            return SwipeRowTarget(
                rowID: rowID,
                frame: CGRect(x: 18, y: 140, width: 357, height: 52),
                leadingWidth: leading,
                trailingWidth: trailing,
                leadingActions: leadingActions.map { .init(action: $0, label: host.menuLabel($0, row: row)) },
                trailingActions: trailingActions.map { .init(action: $0, label: host.menuLabel($0, row: row)) }
            )
        }

        let chatRowID = try #require(host.sidebarRows.first { $0.localID == "shortcuts" }).id
        let chatTarget = try #require(resolve(chatRowID))
        #expect(chatTarget.trailingWidth == 156)

        // 1. Live status update keeps the confirming row open without losing state.
        controller.beginDrag(target: chatTarget, animated: false)
        controller.updateDrag(translationX: -120)
        controller.endDrag(velocityX: 0, animated: false)
        controller.beginConfirmation(for: chatRowID)
        overview.sessions["shortcuts"]?.title = "Updated title"
        host.applyOverview(overview)
        controller.reconcile(connected: host.state == .connected, animated: false, resolve: resolve)
        #expect(controller.isConfirmationPresented && controller.openRowID == chatRowID && controller.offset(for: chatRowID) == -156)

        // 2. Archiving starts on that row -> reconcile forces swipe closed even if confirmation was held.
        await connection.hold("archive")
        let archiveTask = Task { _ = await host.actOnChat(.archive, session: "shortcuts") }
        for _ in 0..<40 where !host.archivingChats.contains("shortcuts") {
            try await Task.sleep(for: .milliseconds(5))
        }
        controller.reconcile(connected: host.state == .connected, animated: false, resolve: resolve)
        #expect(!controller.hasOpenSwipe && !controller.isConfirmationPresented && controller.offset(for: chatRowID) == 0)
        await connection.release()
        await archiveTask.value

        // 3. Re-open on mission row; narrowing width with unchanged actions keeps the tray open, and removing the row closes it.
        let missionRowID = try #require(host.sidebarRows.first { $0.localID == "562" }).id
        let missionTarget = try #require(resolve(missionRowID))
        controller.beginDrag(target: missionTarget, animated: false)
        controller.updateDrag(translationX: -120)
        controller.endDrag(velocityX: 0, animated: false)
        #expect(controller.offset(for: missionRowID) == -156)

        controller.reconcile(connected: true, animated: false) { id in
            guard id == missionRowID else { return nil }
            return SwipeRowTarget(
                rowID: id,
                frame: missionTarget.frame,
                leadingWidth: 82,
                trailingWidth: 136,
                leadingActions: missionTarget.leadingActions,
                trailingActions: missionTarget.trailingActions
            )
        }
        #expect(controller.openRowID == missionRowID && controller.offset(for: missionRowID) == -136)

        // Remote row removal clears swipe cleanly.
        overview.missions.removeAll { $0.id == "562" }
        overview.sidebar?.removeAll { $0.kind.effective == .mission && $0.id == "562" }
        host.applyOverview(overview)
        controller.reconcile(connected: host.state == .connected, animated: false, resolve: resolve)
        #expect(controller.activeRowID == nil && controller.openRowID == nil)

        // 4. Disconnect mid-drag aborts active touch and resets swipe state.
        let shellRowID = try #require(host.sidebarRows.first { $0.localID == "shell" }).id
        let shellTarget = try #require(resolve(shellRowID))
        controller.beginDrag(target: shellTarget, animated: false)
        controller.updateDrag(translationX: -40)
        #expect(controller.isDragging)
        await connection.state(.reconnecting)
        controller.reconcile(connected: host.state == .connected, animated: false, resolve: resolve)
        #expect(!controller.isDragging && controller.activeRowID == nil && abortedTouches == 1)

        // 5. handleRowDisappeared closes only the matching active row.
        controller.beginDrag(target: shellTarget, animated: false)
        controller.updateDrag(translationX: -20)
        controller.endDrag(velocityX: -400, animated: false)
        controller.handleRowDisappeared("unrelated-row")
        #expect(controller.openRowID == shellRowID)
        controller.handleRowDisappeared(shellRowID)
        #expect(controller.openRowID == nil)
    }

    @Test func bridgeDismantleReleasesCapturedCallbacksAndSupportsReattachment() {
        final class RetainedSentinel {}

        let controller = SessionSwipeController()
        let coordinator = SessionSwipeBridge.Coordinator(controller: controller)
        weak var weakSentinel: RetainedSentinel?
        do {
            let sentinel = RetainedSentinel()
            weakSentinel = sentinel
            controller.callbacks.isInteractionBlocked = { _ = sentinel; return false }
            controller.callbacks.onResolveRow = { _ in _ = sentinel; return nil }
        }
        #expect(weakSentinel != nil)

        let bridgeView = SessionSwipeBridge.BridgeView(frame: .zero)
        SessionSwipeBridge.dismantleUIView(bridgeView, coordinator: coordinator)
        #expect(weakSentinel == nil)

        // A subsequent attachment can re-configure callbacks cleanly.
        var reattached = false
        controller.callbacks.isReduceMotion = { reattached = true; return true }
        #expect(controller.callbacks.isReduceMotion() && reattached)
    }

    @Test func mountedSwipeBridgeCoexistsWithMissionBridgeCoversChromeTapsSurvivesNavPopAndExposesVoiceOverActions() async throws {
        var overview = MockData.overview(for: mac)
        for i in 0..<12 {
            let sid = "swipe-extra-\(i)"
            overview.sessions[sid] = MockData.session("Extra \(i)", cwd: "/tmp")
            overview.tabs.append(MockData.tab(sid, project: "runner", name: "Extra \(i)"))
            overview.sidebar?.append(.init(kind: WireValue(.tab), id: sid, parent: "runner", position: Int64(200 + i), pinnedPosition: nil))
        }

        let account = try MockAccount([.init(id: mac, name: "MacBook Pro", overview: overview)])
        try await account.start()
        defer { account.finish() }
        account.hosts.sidebarView = .projects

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

        func findSwipeCoordinator(in view: UIView) -> SessionSwipeBridge.Coordinator? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UIPanGestureRecognizer })
                .first(where: { $0.delegate is SessionSwipeBridge.Coordinator }),
               let coordinator = recognizer.delegate as? SessionSwipeBridge.Coordinator {
                return coordinator
            }
            return view.subviews.lazy.compactMap { findSwipeCoordinator(in: $0) }.first
        }

        func findMissionCoordinator(in view: UIView) -> MissionGestureBridge.Coordinator? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UILongPressGestureRecognizer })
                .first(where: { $0.delegate is MissionGestureBridge.Coordinator }),
               let coordinator = recognizer.delegate as? MissionGestureBridge.Coordinator {
                return coordinator
            }
            return view.subviews.lazy.compactMap { findMissionCoordinator(in: $0) }.first
        }

        @MainActor func waitForCoordinators() async throws -> (swipe: SessionSwipeBridge.Coordinator, mission: MissionGestureBridge.Coordinator) {
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if let swipe = findSwipeCoordinator(in: window),
                   swipe.scrollView != nil,
                   let mission = findMissionCoordinator(in: window),
                   mission.scrollView != nil {
                    return (swipe, mission)
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            return (
                try #require(findSwipeCoordinator(in: window)),
                try #require(findMissionCoordinator(in: window))
            )
        }

        let (swipeCoordinator, missionCoordinator) = try await waitForCoordinators()
        #expect(swipeCoordinator.attachedView === missionCoordinator.attachedView)
        #expect(!(swipeCoordinator.attachedView is UICollectionViewCell))
        let scrollView = try #require(swipeCoordinator.scrollView)
        #expect(swipeCoordinator.gestureRecognizer(swipeCoordinator.panRecognizer, shouldBeRequiredToFailBy: scrollView.panGestureRecognizer))
        #expect(!swipeCoordinator.outsideChromeTapRecognizer.cancelsTouchesInView)
        #expect(swipeCoordinator.gestureRecognizer(swipeCoordinator.outsideChromeTapRecognizer, shouldRecognizeSimultaneouslyWith: UITapGestureRecognizer()))

        // Wait for mounted mission row ("562") frame registration.
        let missionRowID = "\(mac.rawValue)/mission/562"
        var missionFrame: CGRect?
        for _ in 0..<40 {
            window.layoutIfNeeded()
            if let frame = swipeCoordinator.controller.callbacks.onRowFrames()[missionRowID], !frame.isEmpty {
                missionFrame = frame
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let resolvedFrame = try #require(missionFrame)
        let rowCenter = CGPoint(x: resolvedFrame.midX, y: resolvedFrame.midY)
        let target = try #require(swipeCoordinator.controller.callbacks.onResolveRow(rowCenter))
        #expect(target.rowID == missionRowID && target.trailingWidth == 156 && target.leadingWidth == 82)

        // Swiping the mission open blocks MissionGestureBridge touches inside the trailing action tray and on the open mission row.
        swipeCoordinator.controller.beginDrag(target: target, animated: false)
        swipeCoordinator.controller.updateDrag(translationX: -120)
        swipeCoordinator.controller.endDrag(velocityX: 0, animated: false)
        #expect(swipeCoordinator.controller.openRowID == missionRowID)
        let archiveButtonPoint = CGPoint(x: resolvedFrame.maxX - 30, y: resolvedFrame.midY)
        #expect(missionCoordinator.controller.callbacks.onResolveTouchedMission(archiveButtonPoint) == nil)
        #expect(missionCoordinator.controller.callbacks.onResolveTouchedMission(rowCenter) == nil)

        // Outside-chrome tap covers toolbar space outside the list while excluding list, action tray, and dialog states.
        let attachedView = try #require(swipeCoordinator.attachedView)
        let toolbarBlankPoint = CGPoint(x: 180, y: 72)
        #expect(swipeCoordinator.shouldReceiveOutsideChromeTouch(in: attachedView, at: toolbarBlankPoint))
        #expect(!swipeCoordinator.shouldReceiveOutsideChromeTouch(in: scrollView, at: rowCenter))
        #expect(!swipeCoordinator.shouldReceiveOutsideChromeTouch(in: attachedView, at: archiveButtonPoint))

        // Holding confirmation and mutating the mounted List (removing another row) keeps the mission open without crashing UICollectionView.
        swipeCoordinator.controller.beginConfirmation(for: missionRowID)
        #expect(!swipeCoordinator.shouldReceiveOutsideChromeTouch(in: attachedView, at: toolbarBlankPoint))
        var updated = overview
        updated.sessions.removeValue(forKey: "swipe-extra-0")
        updated.tabs.removeAll { $0.id == "swipe-extra-0" }
        updated.sidebar?.removeAll { $0.id == "swipe-extra-0" }
        account.hosts.computer(mac)?.applyOverview(updated)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        #expect(swipeCoordinator.controller.openRowID == missionRowID && swipeCoordinator.controller.isConfirmationPresented)

        // Cancelling confirmation leaves the mission open and re-enables dismissal; completing confirmation closes it cleanly.
        swipeCoordinator.controller.dismissConfirmation(for: missionRowID)
        #expect(swipeCoordinator.controller.openRowID == missionRowID && !swipeCoordinator.controller.isConfirmationPresented)
        #expect(swipeCoordinator.shouldReceiveOutsideChromeTouch(in: attachedView, at: toolbarBlankPoint))
        swipeCoordinator.controller.completeConfirmation(for: missionRowID, animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        #expect(swipeCoordinator.controller.openRowID == nil)
        #expect(missionCoordinator.controller.callbacks.onResolveTouchedMission(rowCenter)?.rowID == missionRowID)

        // Splitting a single chat tab while its live SessionsView swipe confirmation is open dismisses dialog and swipe together.
        func findElement(in root: Any, id targetID: String) -> NSObject? {
            guard let el = root as? NSObject else { return nil }
            let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            if el.responds(to: idSelector),
               let id = el.value(forKey: "accessibilityIdentifier") as? String,
               id == targetID {
                return el
            }
            if let children = el.accessibilityElements {
                for child in children {
                    if let found = findElement(in: child, id: targetID) { return found }
                }
            }
            let count = el.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for i in 0..<count {
                    if let child = el.accessibilityElement(at: i), let found = findElement(in: child, id: targetID) { return found }
                }
            }
            if let view = el as? UIView {
                for subview in view.subviews {
                    if let found = findElement(in: subview, id: targetID) { return found }
                }
            }
            return nil
        }

        let shortcutsRowID = "\(mac.rawValue)/tab/shortcuts/shortcuts"
        let shortcutsFrame = try #require(swipeCoordinator.controller.callbacks.onRowFrames()[shortcutsRowID])
        let shortcutsTarget = try #require(swipeCoordinator.controller.callbacks.onResolveRow(CGPoint(x: shortcutsFrame.midX, y: shortcutsFrame.midY)))
        swipeCoordinator.controller.beginDrag(target: shortcutsTarget, animated: false)
        swipeCoordinator.controller.updateDrag(translationX: -120)
        swipeCoordinator.controller.endDrag(velocityX: 0, animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        let swipeArchiveButton = try #require(findElement(in: window, id: "sessions.swipe.archive"))
        #expect(swipeArchiveButton.accessibilityActivate())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        #expect(swipeCoordinator.controller.isConfirmationPresented && swipeCoordinator.controller.openRowID == shortcutsRowID)
        #expect(swipeCoordinator.controller.callbacks.isInteractionBlocked())

        // Benign title update keeps both swipe and confirmation dialog active.
        var benignOverview = updated
        benignOverview.sessions["shortcuts"]?.title = "Shortcuts updated"
        account.hosts.computer(mac)?.applyOverview(benignOverview)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(swipeCoordinator.controller.isConfirmationPresented && swipeCoordinator.controller.openRowID == shortcutsRowID)
        #expect(swipeCoordinator.controller.callbacks.isInteractionBlocked())

        // Splitting "shortcuts" remotely invalidates Archive and dismisses both confirmation dialog and swipe state.
        var splitOverview = benignOverview
        splitOverview.sessions["shortcuts-peer"] = MockData.session("Peer", cwd: "/tmp")
        if let tidx = splitOverview.tabs.firstIndex(where: { $0.id == "shortcuts" }) {
            splitOverview.tabs[tidx].panes = .split(WireValue(.row), [0.5, 0.5], .leaf("shortcuts"), .leaf("shortcuts-peer"))
        }
        account.hosts.computer(mac)?.applyOverview(splitOverview)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        #expect(!swipeCoordinator.controller.isConfirmationPresented && swipeCoordinator.controller.openRowID == nil)
        #expect(!swipeCoordinator.controller.callbacks.isInteractionBlocked())

        // Opening Search mounts a UITextField inside attachedView outside scrollView so tapping it closes an open swipe.
        func findElementByLabel(in root: Any, label: String) -> NSObject? {
            guard let el = root as? NSObject else { return nil }
            if el.accessibilityLabel == label { return el }
            if let children = el.accessibilityElements {
                for child in children { if let found = findElementByLabel(in: child, label: label) { return found } }
            }
            let count = el.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for i in 0..<count { if let child = el.accessibilityElement(at: i), let found = findElementByLabel(in: child, label: label) { return found } }
            }
            if let view = el as? UIView {
                for subview in view.subviews { if let found = findElementByLabel(in: subview, label: label) { return found } }
            }
            return nil
        }
        func findTextField(in view: UIView) -> UITextField? {
            if let field = view as? UITextField { return field }
            return view.subviews.lazy.compactMap { findTextField(in: $0) }.first
        }
        let searchButton = try #require(findElementByLabel(in: window, label: "Search sessions"))
        #expect(searchButton.accessibilityActivate())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let searchField = try #require(findTextField(in: window))
        swipeCoordinator.controller.beginDrag(target: target, animated: false)
        swipeCoordinator.controller.updateDrag(translationX: -120)
        swipeCoordinator.controller.endDrag(velocityX: 0, animated: false)
        let searchFieldCenter = searchField.convert(CGPoint(x: searchField.bounds.midX, y: searchField.bounds.midY), to: window)
        #expect(swipeCoordinator.shouldReceiveOutsideChromeTouch(in: searchField, at: searchFieldCenter))
        swipeCoordinator.controller.close(animated: false)
        let cancelSearch = try #require(findElementByLabel(in: window, label: "Cancel"))
        _ = cancelSearch.accessibilityActivate()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        // Pushing and popping a detail screen re-attaches the swipe bridge cleanly.
        account.hosts.path.append(.mission(.init(host: mac, local: "562")))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        account.hosts.path.removeAll()
        let (swipeAfterPop, _) = try await waitForCoordinators()
        try await Task.sleep(for: .milliseconds(80))
        window.layoutIfNeeded()
        #expect(swipeAfterPop.scrollView != nil)
        #expect(swipeAfterPop.controller.callbacks.onResolveRow(rowCenter)?.rowID == missionRowID)

        // Mounted RTL environment wires isRightToLeft through to the swipe controller without changing simulator settings.
        let rtlWindow = UIWindow(windowScene: scene)
        rtlWindow.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        rtlWindow.rootViewController = UIHostingController(
            rootView: ContentView()
                .environment(account.hosts)
                .environment(\.layoutDirection, .rightToLeft)
        )
        rtlWindow.makeKeyAndVisible()
        defer {
            rtlWindow.isHidden = true
            rtlWindow.rootViewController = nil
        }
        var rtlCoordinator: SessionSwipeBridge.Coordinator?
        for _ in 0..<40 {
            rtlWindow.layoutIfNeeded()
            if let found = findSwipeCoordinator(in: rtlWindow), found.scrollView != nil {
                rtlCoordinator = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let resolvedRTL = try #require(rtlCoordinator)
        #expect(resolvedRTL.controller.callbacks.isRightToLeft?() == true)

        // VoiceOver custom actions expose swipe actions on both ungrouped and grouped interactive rows.
        let host = try #require(account.hosts.computer(mac))
        let specRow = try #require(host.row(id: "\(mac.rawValue)/tab/spec/spec"))
        let axWindow = UIWindow(windowScene: scene)
        axWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 200)
        axWindow.rootViewController = UIHostingController(
            rootView: SidebarSessionRow(row: specRow, host: host, grid: nil, open: {}, started: { _ in })
                .environment(account.hosts)
        )
        axWindow.makeKeyAndVisible()
        defer {
            axWindow.isHidden = true
            axWindow.rootViewController = nil
        }
        axWindow.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        let specElement = try #require(findElement(in: axWindow, id: "sessions.session.\(mac.rawValue).spec"))
        let actionNames = Set((specElement.accessibilityCustomActions ?? []).map(\.name))
        #expect(actionNames.contains("Actions"))
        #expect(actionNames.contains("Pin") || actionNames.contains("Unpin"))
        #expect(actionNames.contains("Stop") || actionNames.contains("Resume"))
        #expect(actionNames.contains("Archive"))

        axWindow.rootViewController = UIHostingController(
            rootView: SidebarSessionRow(
                row: specRow,
                host: host,
                grid: nil,
                link: .head,
                linkedCount: 1,
                linkGroupOpen: true,
                open: {},
                started: { _ in }
            )
            .environment(account.hosts)
        )
        axWindow.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let groupedElement = try #require(findElement(in: axWindow, id: "sessions.session.\(mac.rawValue).spec"))
        let groupedActionNames = Set((groupedElement.accessibilityCustomActions ?? []).map(\.name))
        #expect(groupedActionNames.contains("Actions"))
        #expect(groupedActionNames.contains("Collapse missions"))
        #expect(groupedActionNames.contains("Pin") || groupedActionNames.contains("Unpin"))
        #expect(groupedActionNames.contains("Archive"))
    }
}
