import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
import UIKit
@testable import Runner

@Suite(.serialized) @MainActor struct GhosttyTerminalTests {
    @Test func configurationAndDisplayOnlyPolicy() throws {
        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        let renderedConfig = GhosttyRuntime.controller.renderedConfig
        #expect(renderedConfig.contains("clipboard-read = deny"))
        #expect(renderedConfig.contains("clipboard-write = deny"))
        let view = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        #expect(!view.canBecomeFirstResponder)
        #expect(view.usesInlineTextSelection)
        let enabledRecognizers = view.gestureRecognizers?.filter(\.isEnabled) ?? []
        #expect(enabledRecognizers.count == 1)
        #expect(enabledRecognizers.first === view.selectionLongPressRecognizer)
        view.setSurfaceVisible(true)
        let enabledAfterVisible = view.gestureRecognizers?.filter(\.isEnabled) ?? []
        #expect(enabledAfterVisible.count == 1)
        #expect(enabledAfterVisible.first === view.selectionLongPressRecognizer)
        #expect(view.interactions.allSatisfy { $0 is UIEditMenuInteraction })
        let pan = view.scrollDriver.panGestureRecognizer
        #expect(pan.allowedScrollTypesMask.contains([.continuous, .discrete]))
        let touchTypes = Set(pan.allowedTouchTypes.map(\.intValue))
        #expect(touchTypes.isSuperset(of: [UITouch.TouchType.direct, .indirect, .indirectPointer].map(\.rawValue)))
        view.toggleSoftwareKeyboard()
        #expect(!view.isFirstResponder)
        #expect(TerminalLicenses.text.contains("SIL OPEN FONT LICENSE"))
    }

    @Test func revisionResetReplaysAndDoesNotDuplicateOutput() async throws {
        let service = await service()
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "Old snapshot")
        await rig.flush()
        #expect(rig.line(0) == "Old snapshot")
        output(service, seq: 2, text: " plus output")
        await rig.flush()
        let line = rig.line(0)
        #expect(line == "Old snapshot plus output")
        rig.coordinator.applyOutput()
        await rig.flush()
        #expect(rig.line(0) == line)
        rig.close()
        let recreated = GhosttyTestRig(service: service)
        defer { recreated.close() }
        await recreated.flush()
        #expect(recreated.line(0) == line)
        try snapshot(service, text: "New snapshot")
        await recreated.flush()
        #expect(recreated.line(0) == "New snapshot")
        #expect(!recreated.text.contains("Old snapshot"))
    }

    @Test func oldRendererTeardownKeepsTheReplacementKeyEncoder() async {
        let service = await service()
        let first = GhosttyTerminalView.Coordinator(service: service)
        let firstView = first.makeViewport(fontSize: 18)
        let replacement = GhosttyTerminalView.Coordinator(service: service)
        let replacementView = replacement.makeViewport(fontSize: 18)
        defer { first.close(); replacement.close() }
        first.close()
        #expect(service.encodeKey?(.up) == [27, 91, 65])
        #expect(replacementView.renderer.configuration.fontSize == 18)
        replacement.close()
        #expect(service.encodeKey?(.up) == nil)
        withExtendedLifetime((firstView, replacementView)) {}
    }

    @Test func sparseNativeScrollOffsetsPreserveDirectionAndFractionalRows() {
        let view = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        view.setScrollRoute(.wheel)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        view.layoutIfNeeded()
        view.rowHeight = 16
        var time = 0.0
        view.scrollTime = { time += 0.025; return time }
        let driver = view.scrollDriver
        #expect(driver.hitTest(.zero, with: nil) == nil)
        #expect(driver.panGestureRecognizer.view === view)
        var lines = [Int]()
        view.onScroll = { value, _ in lines.append(value) }
        let center = driver.contentOffset.y
        for direction in [CGFloat(1), -1] {
            view.scrollViewWillBeginDragging(driver)
            driver.contentOffset.y = center - direction * 48
            view.scrollViewDidEndDragging(driver, willDecelerate: false)
            #expect(driver.contentOffset.y == center)
        }
        #expect(lines == [3, -3])

        lines = []
        view.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y = center - 8
        #expect(lines.isEmpty)
        driver.contentOffset.y = center - 24
        driver.contentOffset.y = center - 32
        view.scrollViewDidEndDragging(driver, willDecelerate: false)
        #expect(lines == [1, 1])
        #expect(driver.contentOffset.y == center)
    }

    @Test func wheelCountsTravelBeforePanRecognitionOnce() {
        final class Pan: UIPanGestureRecognizer {
            override var numberOfTouches: Int { 1 }
            override func location(in view: UIView?) -> CGPoint { CGPoint(x: 80, y: 180) }
            override func translation(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: 16) }
        }
        final class Driver: UIScrollView {
            let pan = Pan()
            override var panGestureRecognizer: UIPanGestureRecognizer { pan }
        }
        let renderer = DisplayTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        renderer.rowHeight = 16
        renderer.setScrollRoute(.wheel)
        #expect(renderer.scrollDriver.decelerationRate == .normal)
        let driver = Driver()
        let origin = CGPoint(x: 80, y: 100)
        renderer.touchOrigin = origin
        var reports = [Int]()
        renderer.onScroll = { lines, point in
            #expect(point == origin)
            reports.append(lines)
        }
        renderer.scrollViewWillBeginDragging(driver)
        #expect(reports == [4])
        driver.contentOffset.y -= 16
        renderer.scrollViewDidScroll(driver)
        #expect(reports == [4, 1])
        renderer.scrollViewDidEndDragging(driver, willDecelerate: false)

        renderer.setScrollRoute(.arrows)
        renderer.touchOrigin = origin
        renderer.scrollViewWillBeginDragging(driver)
        #expect(reports == [4, 1])
        renderer.scrollViewDidEndDragging(driver, willDecelerate: false)
    }

    @Test func nativeScrollOffsetTailContinuesAfterLiftAndStopsOnTeardown() {
        let view = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        view.setScrollRoute(.wheel)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        view.layoutIfNeeded()
        view.rowHeight = 16
        var time = 0.0
        view.scrollTime = { time += 0.025; return time }
        let driver = view.scrollDriver
        let center = driver.contentOffset.y
        var lines = [Int]()
        view.onScroll = { value, _ in lines.append(value) }
        view.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y = center - 16
        view.scrollViewDidEndDragging(driver, willDecelerate: true)
        driver.contentOffset.y = center - 32
        driver.contentOffset.y = center - 48
        #expect(lines == [1, 1, 1])
        view.scrollViewDidEndDecelerating(driver)
        #expect(driver.contentOffset.y == center)
        #expect(lines == [1, 1, 1])

        view.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y = center - 16
        view.stopScrolling()
        driver.contentOffset.y = center - 32
        #expect(lines == [1, 1, 1, 1])
    }

    @Test func liftingAfterAStationaryHoldDoesNotRestartWheelMotion() {
        let renderer = DisplayTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        renderer.layoutIfNeeded()
        renderer.setScrollRoute(.wheel)
        renderer.rowHeight = 16
        let driver = renderer.scrollDriver
        var time = 0.0
        renderer.scrollTime = { time }
        for sign: CGFloat in [-1, 1] {
            var reports = 0
            renderer.onScroll = { lines, _ in reports += abs(lines) }
            renderer.scrollViewWillBeginDragging(driver)
            for _ in 0..<12 {
                driver.contentOffset.y -= sign * 32
                time += 0.016
            }
            #expect(reports == 24)
            time += 0.18
            var target = CGPoint(x: 0, y: driver.contentOffset.y - sign * 160)
            renderer.scrollViewWillEndDragging(driver, withVelocity: CGPoint(x: 0, y: -sign * 2), targetContentOffset: &target)
            #expect(target == driver.contentOffset)
            driver.contentOffset.y -= sign * 16
            renderer.scrollViewDidEndDragging(driver, willDecelerate: true)
            #expect(!renderer.isCoasting)
            time += 0.024
            driver.contentOffset.y -= sign * 144
            #expect(reports == 24)
            renderer.scrollViewDidEndDecelerating(driver)
        }
    }

    @Test func immediateFlickSharesOneCoastBudgetAcrossReleaseCallbacks() {
        let renderer = DisplayTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        renderer.layoutIfNeeded()
        renderer.setScrollRoute(.wheel)
        renderer.rowHeight = 16
        let driver = renderer.scrollDriver
        var time = 0.0
        renderer.scrollTime = { time }
        var reports = 0
        renderer.onScroll = { lines, _ in reports += lines }
        renderer.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y -= 32
        #expect(reports == 2)
        time = 0.016
        var target = CGPoint(x: 0, y: driver.contentOffset.y - 960)
        renderer.scrollViewWillEndDragging(driver, withVelocity: CGPoint(x: 0, y: -2), targetContentOffset: &target)
        driver.contentOffset.y -= 32
        renderer.scrollViewDidEndDragging(driver, willDecelerate: true)
        time = 0.05
        driver.contentOffset.y -= 224
        #expect(reports == 2 + 16)
        #expect(renderer.isCoasting)
        time = 0.18
        driver.contentOffset.y -= 640
        #expect(reports == 2 + 50)
        #expect(!renderer.isCoasting)
    }

    @Test func dragTracksDisplayedRowsAtDifferentCadencesAndSlowSteps() {
        for height: CGFloat in [16, 43.0 / 3] {
            for sign in [-1, 1] {
                for callbacks in [6, 12, 24] {
                    for rows in [1, 12, 24, 36, 48] {
                        var motion = TerminalScrollMotion()
                        var reports = 0
                        for index in 0..<callbacks {
                            let delta = CGFloat(sign * rows) * height / CGFloat(callbacks)
                            let time = (rows == 1 ? 1.0 : 0.192) * Double(index) / Double(callbacks)
                            reports += motion.move(delta: delta, rowHeight: height, route: .wheel, at: time).lines
                        }
                        #expect(reports == sign * rows)
                    }
                }
            }
        }
    }

    @Test func reversalDropsFractionAndCoastIsLimitedByBothDistanceAndTime() {
        var motion = TerminalScrollMotion()
        #expect(motion.move(delta: 12, rowHeight: 16, route: .wheel, at: 0).lines == 0)
        let reversal = motion.move(delta: -4, rowHeight: 16, route: .wheel, at: 0.1)
        #expect(reversal.reversed && reversal.lines == 0)
        #expect(motion.move(delta: -12, rowHeight: 16, route: .wheel, at: 0.2).lines == -1)
        let coasting = motion.coast(at: 0.2, viewportRows: 20)
        #expect(coasting)
        #expect(motion.move(delta: -80, rowHeight: 16, route: .wheel, at: 0.22).lines == -5)
        let final = motion.move(delta: -800, rowHeight: 16, route: .wheel, at: 0.24)
        #expect(final.finished && final.lines == -35)

        motion = TerminalScrollMotion()
        _ = motion.move(delta: 16, rowHeight: 16, route: .wheel, at: 1)
        _ = motion.coast(at: 1, viewportRows: 20)
        #expect(motion.move(delta: 64, rowHeight: 16, route: .wheel, at: 1.2).lines == 4)
        #expect(motion.move(delta: 64, rowHeight: 16, route: .wheel, at: 1.52).lines == 2)
        let expired = motion.move(delta: 32, rowHeight: 16, route: .wheel, at: 1.61)
        #expect(expired.finished && expired.lines == 0)
    }

    @Test func alternateScrollLimitsArrowsAndNeverCoasts() {
        let view = DisplayTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        view.layoutIfNeeded()
        view.setScrollRoute(.arrows)
        view.rowHeight = 16
        var time = 0.0
        view.scrollTime = { time }
        var lines = [Int]()
        view.onScroll = { value, _ in lines.append(value) }
        let driver = view.scrollDriver
        view.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y -= 160
        driver.contentOffset.y -= 160
        time = 0.05
        driver.contentOffset.y -= 160
        view.scrollViewDidEndDragging(driver, willDecelerate: true)
        time = 0.15
        driver.contentOffset.y -= 160
        #expect(lines == [3, 1])
        #expect(!view.isCoasting)
    }

    @Test func localScrollFrameWakeCoalescesAndCancels() throws {
        let view = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        view.requestScrollFrame()
        let frame = try #require(view.scrollFrame)
        for _ in 0..<10 { view.requestScrollFrame() }
        #expect(view.scrollFrame === frame)
        view.stopScrolling()
        #expect(view.scrollFrame == nil)
    }

    @Test func documentGeometryClampsEdgesAndClippedHostGrid() {
        let bar = TerminalScrollbar(total: 100, offset: 20, len: 40)
        let geometry = TerminalScrollDocument(scrollbar: bar, rowHeight: 16, viewportHeight: 240)
        #expect(geometry.contentHeight == 1200)
        #expect(geometry.offset(for: 1000) == 960)
        #expect(geometry.row(at: -100) == 0)
        #expect(geometry.row(at: 31.9) == 1)
        #expect(geometry.row(at: 960) == 60)
        #expect(geometry.row(at: 10000) == 60)
        let empty = TerminalScrollDocument(scrollbar: .init(total: 0, offset: 0, len: 0), rowHeight: 16, viewportHeight: 240)
        #expect(empty.contentHeight == 240)
        #expect(empty.row(at: 10) == 0)
    }

    @Test func documentTracksRowsWithoutGainAndSyncsIdleScrollbarGrowth() {
        let renderer = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        let view = GhosttyViewport(renderer: renderer)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        view.cellSize = CGSize(width: 8, height: 16)
        view.setGrid(columns: 40, rows: 10)
        view.layoutIfNeeded()
        defer { view.stopScrolling() }
        let document = view.documentView
        view.updateScrollbar(.init(total: 100, offset: 90, len: 10))
        #expect(document.contentOffset.y == 1440)
        var positions = [UInt64]()
        view.onDocumentRow = { positions.append($0) }
        view.scrollViewWillBeginDragging(document)
        document.contentOffset.y -= 32
        document.contentOffset.y += 16
        #expect(positions == [88, 89])
        view.updateScrollbar(.init(total: 105, offset: 90, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(89 * 16)) < 0.001)
        view.scrollViewDidEndDragging(document, willDecelerate: false)
        #expect(abs(document.contentOffset.y - CGFloat(90 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 105, offset: 89, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(89 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 110, offset: 89, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(89 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 110, offset: 100, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(100 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 120, offset: 110, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(110 * 16)) < 0.001)
        #expect(positions == [88, 89])
        view.scrollViewWillBeginDragging(document)
        document.contentOffset.y = 109 * 16
        view.scrollViewDidEndDragging(document, willDecelerate: false)
        view.updateScrollbar(.init(total: 120, offset: 100, len: 20))
        #expect(abs(document.contentOffset.y - CGFloat(100 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 130, offset: 110, len: 20))
        #expect(abs(document.contentOffset.y - CGFloat(110 * 16)) < 0.001)
        #expect(positions == [88, 89, 109])
        #expect(!renderer.scrollDriver.panGestureRecognizer.isEnabled)
    }

    @Test func coalescedScrollbarFollowsGrownBottomAndPrunedHistoryWithoutRowAcknowledgements() {
        let renderer = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        let view = GhosttyViewport(renderer: renderer)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        view.cellSize = CGSize(width: 8, height: 16)
        view.layoutIfNeeded()
        defer { view.stopScrolling() }
        let document = view.documentView
        var positions = [UInt64]()
        view.onDocumentRow = { positions.append($0) }
        view.updateScrollbar(.init(total: 100, offset: 50, len: 10))
        view.scrollViewWillBeginDragging(document)
        document.contentOffset.y = 90 * 16
        view.scrollViewDidEndDragging(document, willDecelerate: false)
        #expect(abs(document.contentOffset.y - CGFloat(90 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 100, offset: 50, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(90 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 105, offset: 95, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(95 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 110, offset: 100, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(100 * 16)) < 0.001)
        view.scrollViewWillBeginDragging(document)
        document.contentOffset.y -= 16
        view.scrollViewDidEndDragging(document, willDecelerate: false)
        #expect(positions == [90, 99])
        view.updateScrollbar(.init(total: 110, offset: 98, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(98 * 16)) < 0.001)
        view.updateScrollbar(.init(total: 110, offset: 97, len: 10))
        #expect(abs(document.contentOffset.y - CGFloat(97 * 16)) < 0.001)
    }

    @Test func touchDownCatchesBothCoastsAndConsumesTheCatchOnlyOnce() {
        for program in [false, true] {
            let renderer = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
            let view = GhosttyViewport(renderer: renderer)
            view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
            view.cellSize = CGSize(width: 8, height: 16)
            view.layoutIfNeeded()
            view.updateScrollbar(.init(total: 100, offset: 50, len: 10))
            view.setScrollRoute(program ? .wheel : .history)
            var sent = 0
            view.onDocumentRow = { _ in sent += 1 }
            renderer.onScroll = { _, _ in sent += 1 }
            if program {
                renderer.scrollViewWillBeginDragging(renderer.scrollDriver)
                renderer.scrollDriver.contentOffset.y -= renderer.rowHeight
                sent = 0
                renderer.scrollViewDidEndDragging(renderer.scrollDriver, willDecelerate: true)
            } else {
                view.scrollViewWillBeginDragging(view.documentView)
                view.scrollViewDidEndDragging(view.documentView, willDecelerate: true)
            }
            view.touchDown(at: .zero, multiple: false)
            let time = CACurrentMediaTime()
            #expect(renderer.momentumCatchAt != nil)
            #expect(!renderer.isCoasting)
            #expect(view.documentView.isScrollEnabled == !program)
            #expect(renderer.scrollDriver.panGestureRecognizer.isEnabled == program)
            view.documentView.contentOffset.y -= 32
            renderer.scrollDriver.contentOffset.y -= 32
            #expect(sent == 0)
            #expect(view.consumeMomentumCatch(at: time + 0.2))
            #expect(!view.consumeMomentumCatch(at: time + 0.3))
            renderer.touchesEnded([], with: nil)
            #expect(view.documentView.isScrollEnabled == !program)
            #expect(renderer.scrollDriver.panGestureRecognizer.isEnabled == program)
            view.stopScrolling()
        }
    }

    @Test func dragDelegateCanCatchMomentumBeforeTheTouchObserver() throws {
        for route in [TerminalScrollRoute.history, .wheel] {
            let renderer = DisplayTerminalView(frame: .zero)
            let view = GhosttyViewport(renderer: renderer)
            view.setScrollRoute(route)
            let driver = route == .wheel ? renderer.scrollDriver : view.documentView
            let delegate = try #require(driver.delegate)
            let press = try #require(renderer.selectionLongPressRecognizer)
            var taps = 0
            view.onTap = { _ in taps += 1 }
            delegate.scrollViewWillBeginDragging?(driver)
            if route == .wheel { driver.contentOffset.y -= renderer.rowHeight }
            delegate.scrollViewDidEndDragging?(driver, willDecelerate: true)
            delegate.scrollViewWillBeginDragging?(driver)
            view.touchDown(at: .zero, multiple: false)
            #expect(renderer.momentumCatchAt != nil)
            #expect(!renderer.gestureRecognizerShouldBegin(press))
            delegate.scrollViewDidEndDragging?(driver, willDecelerate: false)
            view.handleTap(at: CACurrentMediaTime())
            #expect(taps == 0)
            view.touchDown(at: .zero, multiple: false)
            view.handleTap(at: CACurrentMediaTime())
            #expect(taps == 1)
        }
    }

    @Test func observingTouchesDoesNotDelayHandlesOrForgetARemainingFinger() throws {
        let renderer = DisplayTerminalView(frame: .zero)
        let view = GhosttyViewport(renderer: renderer)
        let observer = try #require(view.gestureRecognizers?.compactMap { $0 as? TerminalTouchObserver }.first)
        #expect(!observer.cancelsTouchesInView && !observer.delaysTouchesBegan && !observer.delaysTouchesEnded)
        let first = UITouch(), second = UITouch(), third = UITouch(), event = UIEvent()
        observer.touchesBegan([first], with: event)
        #expect(renderer.touchOrigin != nil)
        observer.touchesBegan([second], with: event)
        #expect(renderer.touchOrigin == nil)
        observer.touchesEnded([first], with: event)
        observer.touchesBegan([third], with: event)
        #expect(renderer.touchOrigin == nil)
        observer.touchesCancelled([third], with: event)
        observer.touchesEnded([second], with: event)
    }

    @Test func terminalTapForwardsOnlyDeliberateTapsBeyondMomentumCatch() {
        let renderer = DisplayTerminalView(frame: .zero)
        let view = GhosttyViewport(renderer: renderer)
        var activations = 0
        view.onTap = { _ in activations += 1 }
        view.handleTap(at: 1)
        #expect(activations == 1)
        view.scrollViewDidEndDragging(view.documentView, willDecelerate: true)
        #expect(view.catchMomentum(at: 2))
        view.handleTap(at: 2.1)
        #expect(activations == 1)
        view.handleTap(at: 2.2)
        #expect(activations == 2)
        view.stopScrolling()
    }

    @Test func creditWaitsForParseBarrier() async throws {
        let service = await service()
        let gate = ParseGate()
        let rig = GhosttyTestRig(service: service, wait: { session in
            gate.enter()
            return session.waitForPendingOutput()
        })
        defer { gate.release(); rig.close() }
        let receipt = AppliedMessage()
        try snapshot(service, text: "Pending parse", receipt: receipt)
        let deadline = ContinuousClock.now + .seconds(3)
        while !gate.started && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.started)
        #expect(!(await receipt.isApplied))
        #expect(!service.output.isEmpty)
        gate.release()
        await rig.flush()
        #expect(await receipt.isApplied)
        #expect(service.outputStart > 0)
        #expect(service.output.isEmpty)
    }

    @Test func rendererRepliesAreDroppedEvenAfterUserInput() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "Prompt\u{1B}[c\u{1B}[6n\u{1B}]10;?\u{7}")
        await rig.flush()
        service.sendKey(.up)
        await connection.expectInputs(["\u{1B}[A"], from: service)
        output(service, seq: 2, text: "\u{1B}[c\u{1B}[6n")
        await rig.flush()
        let deadline = ContinuousClock.now + .seconds(2)
        while service.rendererReplyCount == 0 && ContinuousClock.now < deadline { await Task.yield() }
        #expect(service.rendererReplyCount > 0)
        await connection.expectInputs(["\u{1B}[A"], from: service)
    }

    @Test(arguments: [false, true])
    func staleParseCompletionCannotAcknowledgeAReplacement(_ rebuild: Bool) async throws {
        let service = await service()
        let gate = ParseGate()
        let rig = GhosttyTestRig(service: service, wait: { session in
            gate.enter()
            return session.waitForPendingOutput()
        })
        defer { gate.release(); rig.close() }
        var receipt = AppliedMessage()
        try snapshot(service, text: "old", receipt: receipt)
        let first = ContinuousClock.now + .seconds(3)
        while gate.count < 1 && ContinuousClock.now < first { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.count == 1)
        if rebuild {
            rig.coordinator.update(fontSize: 16, visible: true, onGrid: { _ in })
        } else {
            receipt = AppliedMessage()
            try snapshot(service, text: "new", receipt: receipt)
            rig.coordinator.applyOutput()
        }
        gate.releaseNext()
        let second = ContinuousClock.now + .seconds(3)
        repeat { try await Task.sleep(for: .milliseconds(10)) }
        while gate.count < 2 && ContinuousClock.now < second
        #expect(gate.count == 2)
        #expect(!(await receipt.isApplied))
        #expect(!service.output.isEmpty)
        gate.release()
        await rig.flush()
        #expect(await receipt.isApplied)
        #expect(rig.line(0) == (rebuild ? "old" : "new"))
    }

    @Test func multipleOutputMessagesBeforeRenderAreFedInOneBatchAndReleaseReceiptsTogether() async throws {
        let service = await service()
        let gate = ParseGate()
        let rig = GhosttyTestRig(service: service, wait: { session in
            gate.enter()
            return session.waitForPendingOutput()
        })
        defer { gate.release(); rig.close() }
        let snapReceipt = AppliedMessage()
        try snapshot(service, text: "Init", receipt: snapReceipt)
        let first = ContinuousClock.now + .seconds(3)
        while gate.count < 1 && ContinuousClock.now < first { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.count == 1)

        var receipts = [AppliedMessage]()
        for index in 1...3 {
            let receipt = AppliedMessage()
            receipts.append(receipt)
            service.receive(.output(.init(session: service.id, seq: UInt64(index + 1), data: .init(Data("-\(index)".utf8)))), applied: receipt)
        }
        gate.releaseNext()
        rig.coordinator.applyOutput()
        let second = ContinuousClock.now + .seconds(3)
        while gate.count < 2 && ContinuousClock.now < second { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.count == 2)
        for receipt in receipts { #expect(!(await receipt.isApplied)) }
        gate.release()
        await rig.flush()
        for receipt in receipts { #expect(await receipt.isApplied) }
        #expect(rig.line(0) == "Init-1-2-3")
    }

    @Test func closingOrDetachingRendererReleasesReceiptsSoConnectionDoesNotStall() async throws {
        let service = await service()
        let gate = ParseGate()
        let rig = GhosttyTestRig(service: service, wait: { session in
            gate.enter()
            return session.waitForPendingOutput()
        })
        let receipt = AppliedMessage()
        try snapshot(service, text: "Held", receipt: receipt)
        let deadline = ContinuousClock.now + .seconds(3)
        while gate.count < 1 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!(await receipt.isApplied))
        rig.close()
        await receipt.wait()
        #expect(await receipt.isApplied)
        gate.release()

        // Never-mounted terminal and unwindowed viewport release receipts immediately without holding credit.
        let unmounted = await self.service(id: "never-mounted")
        let unmountedSnap = AppliedMessage()
        try snapshot(unmounted, text: "Unmounted", receipt: unmountedSnap)
        await unmountedSnap.wait()
        #expect(await unmountedSnap.isApplied)
        let unmountedOutput = AppliedMessage()
        unmounted.receive(.output(.init(session: unmounted.id, seq: 2, data: .init(Data("more".utf8)))), applied: unmountedOutput)
        await unmountedOutput.wait()
        #expect(await unmountedOutput.isApplied)

        let coordinatorOnly = GhosttyTerminalView.Coordinator(service: unmounted)
        _ = coordinatorOnly.makeViewport(fontSize: 14)
        let unwindowedReceipt = AppliedMessage()
        unmounted.receive(.output(.init(session: unmounted.id, seq: 3, data: .init(Data("still-offscreen".utf8)))), applied: unwindowedReceipt)
        await unwindowedReceipt.wait()
        #expect(await unwindowedReceipt.isApplied)
        coordinatorOnly.close()

        // Window removal without a style change releases pending and subsequent receipts, then reattaching replays all output.
        let secondService = await self.service(id: "s2")
        let secondGate = ParseGate()
        let secondRig = GhosttyTestRig(service: secondService, wait: { session in
            secondGate.enter()
            return session.waitForPendingOutput()
        })
        defer { secondGate.release(); secondRig.close() }
        let pendingReceipt = AppliedMessage()
        try snapshot(secondService, text: "Before", receipt: pendingReceipt)
        let attachDeadline = ContinuousClock.now + .seconds(3)
        while secondGate.count < 1 && ContinuousClock.now < attachDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!(await pendingReceipt.isApplied))

        secondRig.detachFromWindow()
        await pendingReceipt.wait()
        #expect(await pendingReceipt.isApplied)

        let detachedReceipt = AppliedMessage()
        secondService.receive(.output(.init(session: secondService.id, seq: 2, data: .init(Data("-WhileDetached".utf8)))), applied: detachedReceipt)
        await detachedReceipt.wait()
        #expect(await detachedReceipt.isApplied)

        // Old coordinator closing after a replacement takes ownership must not kill the replacement's live state.
        let replacement = GhosttyTerminalView.Coordinator(service: secondService)
        let replacementView = replacement.makeViewport(fontSize: 12)
        secondRig.coordinator.close()
        replacementView.removeFromSuperview()
        replacement.close()

        // Restore original coordinator on the window without a style change and verify replay + live gating return.
        let active = GhosttyTestRig(service: secondService)
        defer { active.close() }
        active.detachFromWindow()
        let offscreenChunk = AppliedMessage()
        secondService.receive(.output(.init(session: secondService.id, seq: 3, data: .init(Data("-Again".utf8)))), applied: offscreenChunk)
        await offscreenChunk.wait()
        #expect(await offscreenChunk.isApplied)
        active.attachToWindow()
        await active.flush()
        #expect(active.line(0) == "Before-WhileDetached-Again")
    }

    @Test func rendererLivenessAndReceiptUpdatesDoNotInvalidateTerminalSessionObservation() async throws {
        let service = await self.service(id: "obs")
        let coordinator = GhosttyTerminalView.Coordinator(service: service)
        let viewport = coordinator.makeViewport(fontSize: 14)

        let invalidated = ObservationFlag()
        withExtendedLifetime(viewport) {
            withObservationTracking {
                _ = service.columns
                _ = service.rows
                _ = service.revision
                _ = service.output
                _ = service.canInput
                coordinator.update(style: TerminalMetricsStyle(fontSize: 14), visible: true) { _ in }
            } onChange: {
                invalidated.set()
            }
            // Tracking is installed after apply returns; repeating update exercises SwiftUI's feedback pass.
            coordinator.update(style: TerminalMetricsStyle(fontSize: 14), visible: true) { _ in }
        }
        #expect(!invalidated.value, "Coordinator.update must not trigger @Observable invalidation feedback on TerminalSession")
        coordinator.close()

        // Pending receipt release during update/detach must not notify SwiftUI observers either.
        let gate = ParseGate()
        let rig = GhosttyTestRig(service: service, wait: { session in
            gate.enter()
            return session.waitForPendingOutput()
        })
        defer { gate.release(); rig.close() }
        let receipt = AppliedMessage()
        try snapshot(service, text: "Obs", receipt: receipt)
        let deadline = ContinuousClock.now + .seconds(3)
        while gate.count < 1 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!(await receipt.isApplied))

        let releaseInvalidated = ObservationFlag()
        withObservationTracking {
            _ = service.columns
            _ = service.rows
            _ = service.revision
            _ = service.output
            _ = service.canInput
            rig.coordinator.update(style: TerminalMetricsStyle(fontSize: 14), visible: true) { _ in }
        } onChange: {
            releaseInvalidated.set()
        }
        rig.detachFromWindow()
        rig.coordinator.update(style: TerminalMetricsStyle(fontSize: 14), visible: true) { _ in }
        await receipt.wait()
        #expect(await receipt.isApplied)
        #expect(!releaseInvalidated.value)
    }

    @Test func keysFollowNormalAndApplicationCursorModesAcrossSplitOutput() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "Prompt")
        await rig.flush()
        for key in [TerminalInputKey.escape, .tab, .backtab, .left, .up, .down, .right] { service.sendKey(key) }
        let normal = ["\u{1B}", "\t", "\u{1B}[Z", "\u{1B}[D", "\u{1B}[A", "\u{1B}[B", "\u{1B}[C"]
        await connection.expectInputs(normal, from: service)
        output(service, seq: 2, text: "\u{1B}[?1")
        await rig.flush()
        output(service, seq: 3, text: "h")
        await rig.flush()
        for key in [TerminalInputKey.left, .up, .down, .right] { service.sendKey(key) }
        let expected = normal + ["\u{1B}OD", "\u{1B}OA", "\u{1B}OB", "\u{1B}OC"]
        await connection.expectInputs(expected, from: service)
        service.connectionChanged(.disconnected)
        service.sendKey(.up)
        await connection.expectInputs(expected, from: service)
    }

    @Test func pasteEncodingFollowsRendererModesAndReset() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?2004h")
        await rig.flush()
        service.paste("pasted", allowed: true)
        service.compose("draft", allowed: true)
        let bracketed = ["\u{1B}[200~pasted\u{1B}[201~", "\u{1B}[200~draft\u{1B}[201~\r"]
        await connection.expectInputs(bracketed, from: service)
        output(service, seq: 2, text: "\u{1B}c")
        await rig.flush()
        service.compose("plain", allowed: true)
        await connection.expectInputs(bracketed + ["plain\r"], from: service)
    }

    @Test func scrollReplayMeasuresReportsAndRequestsBeforeCoastWithDelayedReplies() async throws {
        for delay in [5, 50, 100] {
            for sign in [-1, 1] {
                for rows in [12, 24, 48] {
                    let host = ScrollReplyConnection(delay: delay)
                    let service = await service(connection: host)
                    try snapshot(service, text: "")
                    var motion = TerminalScrollMotion()
                    var modes = TerminalInputModes()
                    modes.set(1000, enabled: true)
                    modes.set(1006, enabled: true)
                    let report = modes.wheel(lines: sign, column: 2, row: 3, pixelX: 0, pixelY: 0)
                    for frame in 0..<12 {
                        let time = frame * 16
                        await host.advance(to: time)
                        let step = motion.move(delta: CGFloat(sign * rows / 12 * 16), rowHeight: 16, route: .wheel, at: Double(time) / 1000)
                        let bytes = modes.wheel(lines: step.lines, column: 2, row: 3, pixelX: 0, pixelY: 0)
                        service.sendScroll(bytes) { true }
                        await service.drainCommands()
                    }
                    await host.advance(to: 192)
                    let sent = await host.inputs
                    #expect(sent.map(\.time) == (0..<12).map { $0 * 16 })
                    #expect(sent.flatMap(\.bytes) == Array(repeating: report, count: rows).flatMap { $0 })
                    if delay > 16 { #expect(await host.peakOutstanding > 1) }
                    await host.advance(to: 192 + delay + 16)
                    #expect(await host.inputs.count == sent.count)
                }
            }
        }
    }

    @Test func highRefreshSwipeCanDispatchThroughAQuarterSecondRoundTrip() async throws {
        let host = ScrollReplyConnection(delay: 250)
        let service = await service(connection: host)
        try snapshot(service, text: "")
        for frame in 0..<30 {
            await host.advance(to: frame * 1000 / 120)
            service.sendScroll([1]) { true }
            await service.drainCommands()
        }
        #expect(await host.inputs.count == 30)
        await host.advance(to: 500)
    }

    @Test func geometryAndRendererReplacementCancelPendingInputEvenWithoutAView() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        try snapshot(service, text: "")
        service.sendScroll([1]) { true }
        service.attach(columns: 50, rows: 10)
        await connection.expectInputs([], from: service)
        service.sendScroll([2]) { true }
        service.receive(.resized(.init(session: "s", seq: 2, cols: 50, rows: 10, controller: .you)), applied: AppliedMessage())
        await connection.expectInputs([], from: service)
        service.sendScroll([3]) { true }
        service.registerRenderer(UUID())
        await connection.expectInputs([], from: service)
    }

    @Test func stalledRepliesBoundScrollAcrossGesturesWithoutBlockingNormalInputOrReplayingOverflow() async throws {
        let host = ScrollReplyConnection(delay: 1000)
        let service = await service(connection: host)
        try snapshot(service, text: "")
        for _ in 0..<100 {
            service.sendScroll([1]) { true }
            await service.drainCommands()
            service.cancelScroll()
        }
        #expect(await host.inputs.count == TerminalSession.scrollRequestLimit)
        service.send([13], allowed: true)
        await service.drainCommands()
        await host.advance(to: 1000)
        await service.drainCommands()
        let sent = await host.inputs
        #expect(sent.count == TerminalSession.scrollRequestLimit + 1)
        #expect(sent.last?.bytes == [13])
    }

    @Test func wheelBatchesStayOrderedWithKeysClicksPasteAndReturn() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1000;1006;2004hTranscript")
        await rig.flush()
        let wheel = "\u{1B}[<64;1;1M"
        rig.coordinator.scroll(lines: 1, at: .zero)
        rig.coordinator.scroll(lines: 2, at: .zero)
        service.sendKey(.text("a"))
        rig.coordinator.scroll(lines: 1, at: .zero)
        #expect(rig.coordinator.click(at: .zero))
        service.paste("a\nb", allowed: true)
        service.sendKey(.enter)
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs([
            wheel + wheel + wheel, "a", wheel, "\u{1B}[<0;1;1M\u{1B}[<0;1;1m",
            "\u{1B}[200~a\nb\u{1B}[201~", "\r", wheel
        ], from: service)
    }

    @Test func wheelUsesInitialTouchThroughCoastAndCancelsUnsentMotionOnReversalAndCatch() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1000;1006hTranscript")
        await rig.flush()
        let view = rig.viewport, renderer = view.renderer, cell = try #require(view.cellSize)
        let driver = renderer.scrollDriver
        let origin = CGPoint(x: 2.5 * cell.width, y: 3.5 * cell.height)
        view.touchDown(at: origin, multiple: false)
        renderer.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y -= cell.height * 1.75
        driver.contentOffset.y += cell.height * 0.25
        driver.contentOffset.y += cell.height * 0.75
        let wheel = "\u{1B}[<65;3;4M"
        await connection.expectInputs([wheel], from: service)
        driver.contentOffset.y += cell.height * 8
        renderer.scrollViewDidEndDragging(driver, willDecelerate: true)
        driver.contentOffset.y += cell.height
        let expected = [wheel, String(repeating: wheel, count: 9)]
        await connection.expectInputs(expected, from: service)
        driver.contentOffset.y += cell.height
        view.touchDown(at: .zero, multiple: false)
        #expect(!renderer.isCoasting)
        let press = try #require(renderer.selectionLongPressRecognizer)
        #expect(!renderer.gestureRecognizerShouldBegin(press))
        var taps = 0
        view.onTap = { _ in taps += 1 }
        view.handleTap(at: CACurrentMediaTime() + 0.6)
        #expect(taps == 0 && !renderer.hasActiveSelectionOrMenu)
        driver.contentOffset.y += cell.height
        await connection.expectInputs(expected, from: service)
        view.touchDown(at: .zero, multiple: false)
        view.handleTap(at: CACurrentMediaTime())
        #expect(taps == 1)
    }

    @Test func cancellingBeforeSubmissionNeverRedirectsOrRevivesProgramScroll() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1049;1000;1006hTranscript")
        await rig.flush()
        let view = rig.viewport, renderer = view.renderer, driver = renderer.scrollDriver
        func drag() {
            view.touchDown(at: .zero, multiple: false)
            renderer.scrollViewWillBeginDragging(driver)
            driver.contentOffset.y -= renderer.rowHeight * 2
            renderer.scrollViewDidEndDragging(driver, willDecelerate: true)
            #expect(renderer.isCoasting)
        }
        func stopped() async {
            driver.contentOffset.y -= renderer.rowHeight * 2
            await connection.expectInputs([], from: service)
            #expect(!renderer.isCoasting)
        }
        drag()
        output(service, seq: 2, text: "\u{1B}[?1006l\u{1B}[?1006h")
        await stopped()
        drag()
        output(service, seq: 3, text: "\u{1B}[?1000l")
        await rig.flush()
        await stopped()
        output(service, seq: 4, text: "\u{1B}[?1000h")
        await rig.flush()
        drag()
        view.touchDown(at: .zero, multiple: true)
        await stopped()
        drag()
        renderer.onLongPressBegan?()
        await stopped()
        drag()
        view.frame.size.width += 1
        view.layoutIfNeeded()
        await stopped()
        drag()
        rig.coordinator.update(fontSize: 12, visible: false, onGrid: { _ in })
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        await stopped()
        drag()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await stopped()
        drag()
        service.receive(.resized(.init(session: "s", seq: 5, cols: 40, rows: 10, controller: .desktop)), applied: AppliedMessage())
        service.receive(.resized(.init(session: "s", seq: 6, cols: 40, rows: 10, controller: .you)), applied: AppliedMessage())
        await stopped()
        drag()
        service.connectionChanged(.reconnecting)
        service.connectionChanged(.connected)
        try snapshot(service, text: "\u{1B}[?1049;1000;1006hTranscript")
        await rig.flush()
        await stopped()
        drag()
        service.detach()
        await stopped()
    }

    @Test func wheelRoutesOnlyWhileControllingAMouseReportingProgram() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 20, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1049h\u{1B}[?1000h\u{1B}[?1006hTranscript", columns: 20, rows: 8)
        await rig.flush()
        rig.coordinator.scroll(lines: 2, at: CGPoint(x: -100, y: 10000))
        var expected = [String(repeating: "\u{1B}[<64;1;8M", count: 2)]
        await connection.expectInputs(expected, from: service)
        rig.coordinator.scroll(lines: -1, at: .zero)
        expected.append("\u{1B}[<65;1;1M")
        await connection.expectInputs(expected, from: service)
        let renderer = rig.viewport.renderer
        let driver = renderer.scrollDriver
        renderer.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y -= renderer.rowHeight * 2 + 0.1
        expected.append(String(repeating: "\u{1B}[<64;1;1M", count: 2))
        await connection.expectInputs(expected, from: service)
        renderer.scrollViewDidEndDragging(driver, willDecelerate: true)
        service.receive(.resized(.init(session: "s", seq: 2, cols: 20, rows: 8, controller: .desktop)), applied: AppliedMessage())
        driver.contentOffset.y -= renderer.rowHeight * 2
        await connection.expectInputs(expected, from: service)
        renderer.scrollViewDidEndDecelerating(driver)
        service.receive(.resized(.init(session: "s", seq: 3, cols: 20, rows: 8, controller: .you)), applied: AppliedMessage())
        output(service, seq: 4, text: "\u{1B}[?1000l\u{1B}[?1049l")
        await rig.flush()
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs(expected, from: service)
        output(service, seq: 5, text: "\u{1B}[?1000h")
        await rig.flush()
        service.connectionChanged(.reconnecting)
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs(expected, from: service)
    }

    @Test func alternateScreenWithoutMouseRoutesSwipeToArrowsWhilePrimaryKeepsScrollback() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 20, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        let primary = (1...24).map { "line \($0)\r\n" }.joined()
        try snapshot(service, text: primary + "\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?uagy screen", columns: 20, rows: 8)
        await rig.flush()
        let driver = rig.viewport.renderer.scrollDriver
        #expect(driver.panGestureRecognizer.isEnabled)
        #expect(!rig.viewport.documentView.isScrollEnabled)
        #expect(!rig.coordinator.click(at: .zero), "Non-mouse alt-screen never sends clicks")

        rig.coordinator.scroll(lines: 2, at: .zero)
        await service.drainCommands()
        rig.coordinator.scroll(lines: -1, at: .zero)
        var expected = ["\u{1B}[A\u{1B}[A", "\u{1B}[B"]
        await connection.expectInputs(expected, from: service)

        output(service, seq: 2, text: "\u{1B}[?1h")
        await rig.flush()
        rig.coordinator.scroll(lines: 1, at: .zero)
        expected.append("\u{1B}OA")
        await connection.expectInputs(expected, from: service)

        output(service, seq: 3, text: "\u{1B}[?1007l")
        await rig.flush()
        #expect(!driver.panGestureRecognizer.isEnabled)
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs(expected, from: service)

        output(service, seq: 4, text: "\u{1B}[?1007h")
        await rig.flush()
        #expect(driver.panGestureRecognizer.isEnabled)
        service.receive(.resized(.init(session: "s", seq: 5, cols: 20, rows: 8, controller: .desktop)), applied: AppliedMessage())
        rig.coordinator.applyOutput()
        #expect(!driver.panGestureRecognizer.isEnabled)
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs(expected, from: service)

        service.receive(.resized(.init(session: "s", seq: 6, cols: 20, rows: 8, controller: .you)), applied: AppliedMessage())
        output(service, seq: 7, text: "\u{1B}[?1049l")
        await rig.flush()
        #expect(!driver.panGestureRecognizer.isEnabled)
        #expect(rig.viewport.documentView.isScrollEnabled)
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs(expected, from: service)
    }

    @Test func mouseReportingModes1002And1003OverrideAlternateScrollAndCaptureClicks() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 20, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1049h\u{1B}[?1002h\u{1B}[?1006hMouse TUI", columns: 20, rows: 8)
        await rig.flush()
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.click(at: .zero))
        rig.coordinator.scroll(lines: 1, at: .zero)
        var expected = ["\u{1B}[<0;1;1M\u{1B}[<0;1;1m", "\u{1B}[<64;1;1M"]
        await connection.expectInputs(expected, from: service)

        output(service, seq: 2, text: "\u{1B}[?1002l\u{1B}[?1003h")
        await rig.flush()
        #expect(rig.coordinator.state.isMouseCaptured)
        rig.coordinator.scroll(lines: -1, at: .zero)
        expected.append("\u{1B}[<65;1;1M")
        await connection.expectInputs(expected, from: service)
        output(service, seq: 3, text: "\u{1B}[?1003l")
        await rig.flush()
        #expect(!rig.coordinator.state.isMouseCaptured)
        rig.coordinator.scroll(lines: 1, at: .zero)
        expected.append("\u{1B}[A")
        await connection.expectInputs(expected, from: service)
    }

    @Test func desktopSnapshotPreservesMouseCaptureForAgyAndFiltersInactiveResets() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 20, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        let agySnapshot = "\u{1B}[?1049h\u{1B}[?1l\u{1B}[?2004h\u{1B}[?1000l\u{1B}[?1002h\u{1B}[?1003l\u{1B}[?1006h\u{1B}[?1005l\u{1B}[?1007hAntigravity CLI 1.5.8"
        try snapshot(service, text: agySnapshot, columns: 20, rows: 8)
        await rig.flush()

        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.stream.inputModes.mouseReporting)
        #expect(rig.coordinator.stream.inputModes.mouseTrackingMode == 1002)
        #expect(rig.viewport.renderer.scrollDriver.panGestureRecognizer.isEnabled)
        #expect(!rig.viewport.documentView.isScrollEnabled)
        #expect(rig.coordinator.click(at: .zero))
        rig.coordinator.scroll(lines: 1, at: .zero)
        var expected = ["\u{1B}[<0;1;1M\u{1B}[<0;1;1m", "\u{1B}[<64;1;1M"]
        await connection.expectInputs(expected, from: service)

        // Byte-split mixed DECRST drops inactive 1003l while preserving 1049l and active 1002 capture.
        var seq: UInt64 = 2
        for byte in "\u{1B}[?1049;1003l".utf8 {
            output(service, seq: seq, text: String(decoding: [byte], as: UTF8.self))
            seq += 1
        }
        await rig.flush()
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.stream.inputModes.mouseReporting)
        #expect(rig.coordinator.stream.inputModes.mouseTrackingMode == 1002)
        #expect(!rig.coordinator.stream.inputModes.altScreen)
        rig.coordinator.scroll(lines: -1, at: .zero)
        expected.append("\u{1B}[<65;1;1M")
        await connection.expectInputs(expected, from: service)

        // Re-enter alt screen, explicitly reset active mode 1002 -> clears capture and falls back to alternate scroll arrows.
        output(service, seq: seq, text: "\u{1B}[?1049h\u{1B}[?1002l")
        seq += 1
        await rig.flush()
        #expect(!rig.coordinator.state.isMouseCaptured)
        #expect(!rig.coordinator.stream.inputModes.mouseReporting)
        #expect(rig.coordinator.stream.inputModes.mouseTrackingMode == nil)
        #expect(!rig.coordinator.click(at: .zero))
        rig.coordinator.scroll(lines: 1, at: .zero)
        expected.append("\u{1B}[A")
        await connection.expectInputs(expected, from: service)

        // Snapshot/mode patterns for 1003 and 1000 followed by trailing inactive resets stay captured; RIS resets all.
        output(service, seq: seq, text: "\u{1B}[?1003h\u{1B}[?1000l\u{1B}[?1002l")
        seq += 1
        await rig.flush()
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.stream.inputModes.mouseTrackingMode == 1003)

        output(service, seq: seq, text: "\u{1B}c")
        seq += 1
        await rig.flush()
        #expect(!rig.coordinator.state.isMouseCaptured)
        #expect(!rig.coordinator.stream.inputModes.mouseReporting && !rig.coordinator.stream.inputModes.altScreen)

        output(service, seq: seq, text: "\u{1B}[?1000h\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006h")
        await rig.flush()
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.stream.inputModes.mouseTrackingMode == 1000)
        rig.coordinator.scroll(lines: 1, at: .zero)
        await connection.expectInputs(expected + ["\u{1B}[<64;1;1M"], from: service)
    }

    @Test func ghosttyRendersTextCleanlyAfterInterruptedAndLongFilteredResets() async throws {
        let service = await service(columns: 20, rows: 8)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1049h\u{1B}[?1002;2004h", columns: 20, rows: 8)
        await rig.flush()

        let streamSequence = "\u{1B}[\u{1B}[?1003l\u{1B}\u{1B}[?1003l\u{1B}\u{07}[?1003l\u{1B}#\u{1B}[?1003l\u{1B}[?1003;1004;1005;1006;1007;1015;1016;1047;1048;1049;2001;2002;2003;2004lHello"
        var seq: UInt64 = 2
        for chunk in streamSequence.utf8 {
            output(service, seq: seq, text: String(decoding: [chunk], as: UTF8.self))
            seq += 1
        }
        await rig.flush()

        #expect(rig.line(0) == "Hello")
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.stream.inputModes.mouseTrackingMode == 1002)
        #expect(!rig.coordinator.stream.inputModes.bracketedPaste)
    }

    @Test func programScrollStopsWhenControlMovesToDesktop() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 20, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1000h\u{1B}[?1006hTranscript", columns: 20, rows: 8)
        await rig.flush()
        let view = rig.viewport.renderer, driver = view.scrollDriver
        let route = view.onScroll
        var delivered = [Int]()
        view.onScroll = { lines, point in delivered.append(lines); route?(lines, point) }
        let center = driver.contentOffset.y
        view.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y = center - view.rowHeight * 2 - 0.1
        view.scrollViewDidEndDragging(driver, willDecelerate: false)
        #expect(delivered == [2])
        let expected = [String(repeating: "\u{1B}[<64;1;1M", count: 2)]
        await connection.expectInputs(expected, from: service)
        service.receive(.resized(.init(session: "s", seq: 2, cols: 20, rows: 8, controller: .desktop)), applied: AppliedMessage())
        rig.coordinator.applyOutput()
        #expect(!driver.panGestureRecognizer.isEnabled)
        #expect(rig.viewport.documentView.isScrollEnabled)
        view.scrollViewWillBeginDragging(driver)
        driver.contentOffset.y = center - view.rowHeight * 2 - 0.1
        view.scrollViewDidEndDragging(driver, willDecelerate: false)
        #expect(delivered == [2])
        await connection.expectInputs(expected, from: service)
    }

    @Test func localHistoryPositionSurvivesOutputAndCanReturnToBottom() async throws {
        let host = ScrollReplyConnection(delay: 100)
        let service = await service(columns: 40, rows: 10, connection: host)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: (1...100).map { "history line \($0)\r\n" }.joined(), columns: 40, rows: 10)
        await rig.flush()
        await rig.waitForScrollback()
        let bottom = rig.text
        let document = rig.viewport.documentView
        let firstLine = try #require(Int(rig.line(0).split(separator: " ").last ?? ""))
        rig.viewport.scrollViewWillBeginDragging(document)
        document.contentOffset.y -= rig.viewport.renderer.rowHeight * 12
        rig.viewport.scrollViewDidEndDragging(document, willDecelerate: false)
        await rig.waitForTextChange(from: bottom)
        let before = rig.text
        let afterDrag = try #require(Int(rig.line(0).split(separator: " ").last ?? ""))
        #expect(abs(firstLine - afterDrag - 12) <= 1)
        await service.drainCommands()
        #expect(await host.inputs.isEmpty)
        output(service, seq: 2, text: "new output\r\n")
        await rig.flush()
        #expect(rig.text == before, "History before: \(String(reflecting: before)); after: \(String(reflecting: rig.text))")
        rig.viewport.scrollViewWillBeginDragging(document)
        document.contentOffset.y = document.contentSize.height - document.bounds.height
        rig.viewport.scrollViewDidEndDragging(document, willDecelerate: false)
        await rig.waitForTextChange(from: before)
        output(service, seq: 3, text: "latest output\r\n")
        await rig.flush()
        #expect(rig.text.contains("latest output"))
    }

    @Test func aDraftReachesTheRendererAndReturnsAScrolledTerminalToTheBottom() async throws {
        let service = await service(columns: 40, rows: 10)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: (1...100).map { "history line \($0)\r\n" }.joined(), columns: 40, rows: 10)
        await rig.flush()
        await rig.waitForScrollback()
        let bottom = rig.text
        let document = rig.viewport.documentView
        rig.viewport.scrollViewWillBeginDragging(document)
        document.contentOffset.y -= rig.viewport.renderer.rowHeight * 20
        rig.viewport.scrollViewDidEndDragging(document, willDecelerate: false)
        await rig.waitForTextChange(from: bottom)
        let history = rig.text
        #expect(history != bottom)
        service.drawDraft?("nihao")
        #expect(rig.viewport.renderer.markedTextRange != nil)
        await rig.waitForTextChange(from: history)
        #expect(rig.text == bottom)
        service.drawDraft?(nil)
        #expect(rig.viewport.renderer.markedTextRange == nil)
        #expect(service.rendererReplyCount == 0, "Drawing a draft writes nothing toward the host")
    }

    @Test func hostGridSurvivesPaneLayoutAndHiddenSurface() async throws {
        let service = await service(columns: 20, rows: 8)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[8;1Hprompt", columns: 20, rows: 8)
        await rig.flush()
        for size in [CGSize(width: 320, height: 240), CGSize(width: 320, height: 140), CGSize(width: 390, height: 280)] {
            rig.viewport.frame.size = size
            rig.viewport.setNeedsLayout(); rig.viewport.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            #expect(rig.line(7) == "prompt")
            #expect(rig.coordinator.state.surface != nil)
            let metrics = try #require(rig.viewport.cellSize)
            #expect(abs(rig.viewport.renderer.bounds.width - metrics.width * 20) < 1)
            #expect(abs(rig.viewport.renderer.bounds.height - metrics.height * 8) < 1)
        }
        rig.coordinator.update(fontSize: 12, visible: false, onGrid: { _ in })
        #expect(!rig.coordinator.state.isSurfaceVisible)
        #expect(rig.viewport.hitTest(CGPoint(x: 10, y: 10), with: nil) == nil)
        #expect(rig.viewport.accessibilityElementsHidden)
        output(service, seq: 2, text: "\u{1B}[Hhidden output")
        await rig.flush()
        #expect(rig.line(0) == "hidden output")
        rig.coordinator.update(fontSize: 16, visible: true, onGrid: { _ in })
        await rig.flush()
        #expect(rig.viewport.hitTest(CGPoint(x: 10, y: 10), with: nil) != nil)
        #expect(!rig.viewport.accessibilityElementsHidden)
        #expect(rig.line(7) == "prompt")
        #expect(rig.line(0) == "hidden output")
    }

    @Test(arguments: ["snapshot_rep", "snapshot_rep_unfinished"])
    func restoresREPThroughChunkedSnapshotsAndRecreation(_ name: String) async throws {
        guard case .snapshot(let original) = try CompanionFixtures.host(name) else { Issue.record("Missing snapshot"); return }
        for chunked in [false, true] {
            let service = await service(columns: 20, rows: 8, id: original.session)
            let rig = GhosttyTestRig(service: service)
            defer { rig.close() }
            let bytes = original.data.data
            if chunked {
                var first = original; first.data = .init(bytes.prefix(bytes.count - 2)); first.more = true
                service.receive(.snapshot(first), applied: AppliedMessage())
                await rig.flush()
                var final = original; final.data = .init(bytes.suffix(2))
                service.receive(.snapshot(final), applied: AppliedMessage())
            } else { service.receive(.snapshot(original), applied: AppliedMessage()) }
            service.receive(.resized(.init(session: service.id, seq: original.seq, cols: 20, rows: 8, controller: .you)), applied: AppliedMessage())
            await rig.flush()
            output(service, seq: original.seq + 1, text: name == "snapshot_rep_unfinished" ? "b" : "\u{1B}[2;1H\u{1B}[3b")
            await rig.flush()
            let row = name == "snapshot_rep_unfinished" ? 0 : 1
            let line = rig.line(row)
            #expect(line.hasPrefix(name == "snapshot_rep_unfinished" ? "abcccc" : "ccc"), "Rendered: \(line)")
            rig.close()
            let second = GhosttyTestRig(service: service)
            defer { second.close() }
            await second.flush()
            #expect(second.line(row) == line)
        }
    }

    @Test func rawScalarREPAndKittyCommandsArePreserved() {
        var stream = TerminalByteStream()
        let prefix = "q\u{1B}(0\u{1B}[3"
        _ = stream.feed(Array(prefix.utf8)[...], maxRepeat: 100)
        stream.restorePreceding("q")
        #expect(stream.feed([98][...], maxRepeat: 100) == Array("\u{1B}\\qqq".utf8))
        let kitty = Array("\u{1B}[>5u\u{1B}[<u\u{1B}[?u".utf8)
        #expect(stream.feed(kitty[...], maxRepeat: 100) == kitty)
    }

    @Test func acknowledgedResizeUpdatesAMountedSwiftUISurface() async throws {
        let service = await service(columns: 20, rows: 8)
        let controller = UIHostingController(rootView: GeometryReader { _ in
            GhosttyTerminalView(service: service, output: service.output, fontSize: 12)
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        window.rootViewController = controller; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        func renderer(in view: UIView) -> DisplayTerminalView? {
            if let renderer = view as? DisplayTerminalView { return renderer }
            return view.subviews.lazy.compactMap { renderer(in: $0) }.first
        }
        try snapshot(service, text: "\u{1B}[8;1Hprompt", columns: 20, rows: 8)
        let deadline = ContinuousClock.now + .seconds(3)
        while !service.output.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let view = try #require(renderer(in: controller.view))
        #expect(view.accessibilityValue?.components(separatedBy: "\n").count == 8)
        service.receive(.resized(.init(session: "s", seq: 2, cols: 21, rows: 9, controller: .you)), applied: AppliedMessage())
        let resized = ContinuousClock.now + .seconds(3)
        while view.accessibilityValue?.components(separatedBy: "\n").count != 9 && ContinuousClock.now < resized {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(view.accessibilityValue?.components(separatedBy: "\n").count == 9)
        #expect(view.accessibilityValue?.contains("prompt") == true)
    }

    @Test func rendererIsReleased() async throws {
        let service = await service()
        weak var renderer: DisplayTerminalView?
        autoreleasepool {
            let rig = GhosttyTestRig(service: service)
            renderer = rig.viewport.renderer
            rig.close()
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(renderer == nil)
    }

    @Test(arguments: ["decToASCII", "asciiToDEC", "ukToASCII", "asciiToUK"])
    func repeatsOriginalScalarAcrossCharsetChangesAndReplay(_ name: String) async throws {
        let prefix: String, expected: String
        switch name {
        case "decToASCII": prefix = "\u{1B}(0q\u{1B}(B"; expected = "─qqq"
        case "asciiToDEC": prefix = "q\u{1B}(0"; expected = "q───"
        case "ukToASCII": prefix = "\u{1B}(A#\u{1B}(B"; expected = "£###"
        default: prefix = "#\u{1B}(A"; expected = "#£££"
        }
        let service = await service()
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: prefix + "\u{1B}[3b")
        await rig.flush()
        #expect(rig.line(0) == expected)
        rig.close()
        let recreated = GhosttyTestRig(service: service)
        defer { recreated.close() }
        await recreated.flush()
        #expect(recreated.line(0) == expected)
    }

    @Test func clicksPressAndReleaseInEveryMouseFormat() {
        var stream = TerminalByteStream()
        _ = stream.feed(Array("\u{1B}[?1000h\u{1B}[?1006h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 2, row: 3, pixelX: 10, pixelY: 20) == Array("\u{1B}[<0;3;4M\u{1B}[<0;3;4m".utf8))
        _ = stream.feed(Array("\u{1B}[?1016h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 2, row: 3, pixelX: 10, pixelY: 20) == Array("\u{1B}[<0;11;21M\u{1B}[<0;11;21m".utf8))
        _ = stream.feed(Array("\u{1B}[?1015h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 2, row: 3, pixelX: 10, pixelY: 20) == Array("\u{1B}[32;3;4M\u{1B}[35;3;4M".utf8))
        _ = stream.feed(Array("\u{1B}[?1005h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 300, row: 3, pixelX: 10, pixelY: 20) == [27, 91, 77, 32, 197, 141, 36, 27, 91, 77, 35, 197, 141, 36])
        _ = stream.feed(Array("\u{1B}[?1005l".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 2, row: 3, pixelX: 10, pixelY: 20) == [27, 91, 77, 32, 35, 36, 27, 91, 77, 35, 35, 36])
        _ = stream.feed(Array("\u{1B}[?1000l\u{1B}[?9h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 2, row: 3, pixelX: 10, pixelY: 20) == [27, 91, 77, 32, 35, 36], "X10 reports the press alone")
        _ = stream.feed(Array("\u{1B}c".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.click(column: 2, row: 3, pixelX: 10, pixelY: 20).isEmpty)
    }
    @Test func aTapIsAClickOnlyForAMouseProgramAndOnlyWithControl() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 20, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "Plain shell", columns: 20, rows: 8)
        await rig.flush()
        #expect(!rig.coordinator.click(at: .zero), "Without mouse input a canvas tap sends nothing and opens nothing")
        await connection.expectInputs([], from: service)
        rig.viewport.handleTap(at: 1)
        await connection.expectInputs([], from: service)
        output(service, seq: 2, text: "\u{1B}[?1000h\u{1B}[?1006h")
        await rig.flush()
        #expect(rig.coordinator.click(at: .zero))
        let expected = ["\u{1B}[<0;1;1M\u{1B}[<0;1;1m"]
        await connection.expectInputs(expected, from: service)
        rig.viewport.scrollViewDidEndDragging(rig.viewport.documentView, willDecelerate: true)
        #expect(rig.viewport.catchMomentum(at: 2))
        rig.viewport.handleTap(at: 2.1)
        await connection.expectInputs(expected, from: service)
        service.receive(.resized(.init(session: "s", seq: 3, cols: 20, rows: 8, controller: .desktop)), applied: AppliedMessage())
        #expect(rig.coordinator.click(at: .zero), "A read-only mouse program still takes the tap, so nothing opens")
        await connection.expectInputs(expected, from: service)
    }

    @Test func hostedTerminalPaneIgnoresNonMouseCanvasTapsAndKeepsMouseClicksAndMomentumCatch() async throws {
        let mac = MockData.mac
        let connection = MockConnection(overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features, scripted: true)
        let account = try await MockAccount([.init(id: mac, name: "Mac", overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features)]) { _ in
            connection
        }.start()
        defer { account.finish() }
        let hosts = account.hosts
        let session = try #require(hosts.session(SessionID(host: mac, local: "shell")))
        let terminal = try #require(hosts.terminal(for: session.id))

        let controller = UIHostingController(rootView: TerminalPane(session: session).environment(hosts))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()

        func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
        }

        let attachDeadline = ContinuousClock.now + .seconds(3)
        var viewport: GhosttyViewport?
        var responder: TerminalKeyboardResponder?
        while ContinuousClock.now < attachDeadline {
            viewport = viewport ?? descendant(GhosttyViewport.self, in: controller.view)
            responder = responder ?? descendant(TerminalKeyboardResponder.self, in: controller.view)
            if viewport?.onTap != nil, responder != nil, terminal.isAttached, viewport?.cellSize != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let mountedViewport = try #require(viewport)
        let mountedResponder = try #require(responder)
        #expect(mountedViewport.onTap != nil)

        try snapshot(terminal, text: "Plain shell\u{1B}[?1049h", columns: terminal.columns, rows: terminal.rows)
        terminal.receive(.resized(.init(session: session.id.local, seq: 2, cols: UInt16(terminal.columns), rows: UInt16(terminal.rows), controller: .you)), applied: AppliedMessage())
        let outputDeadline = ContinuousClock.now + .seconds(3)
        while !terminal.output.isEmpty && ContinuousClock.now < outputDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await terminal.drainCommands()
        #expect(terminal.canInput)
        mountedViewport.handleTap(at: 1, point: CGPoint(x: 10, y: 10))
        try await Task.sleep(for: .milliseconds(30))
        await connection.expectInputs([], from: terminal)
        #expect(!mountedResponder.wantsFocus && !mountedResponder.isFirstResponder)

        output(terminal, seq: 3, text: "\u{1B}[?1000h\u{1B}[?1006h")
        let mouseDeadline = ContinuousClock.now + .seconds(3)
        while !terminal.output.isEmpty && ContinuousClock.now < mouseDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        mountedViewport.handleTap(at: 2, point: .zero)
        let expected = ["\u{1B}[<0;1;1M\u{1B}[<0;1;1m"]
        await connection.expectInputs(expected, from: terminal)
        #expect(!mountedResponder.wantsFocus && !mountedResponder.isFirstResponder)

        mountedViewport.scrollViewDidEndDragging(mountedViewport.documentView, willDecelerate: true)
        #expect(mountedViewport.catchMomentum(at: 3))
        mountedViewport.handleTap(at: 3.1, point: .zero)
        await connection.expectInputs(expected, from: terminal)
        #expect(!mountedResponder.wantsFocus && !mountedResponder.isFirstResponder)
    }

    @Test func manualWheelFormatsAndModesSurviveByteSplitsAndReset() {
        var stream = TerminalByteStream()
        for byte in "\u{1B}[?1;1000;1006h".utf8 { _ = stream.feed([byte][...], maxRepeat: 100) }
        #expect(stream.inputModes.encode(.up) == Array("\u{1B}OA".utf8))
        #expect(stream.inputModes.wheel(lines: -1, column: 2, row: 3, pixelX: 10, pixelY: 20) == Array("\u{1B}[<65;3;4M".utf8))
        _ = stream.feed(Array("\u{1B}[?1016h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.wheel(lines: 1, column: 2, row: 3, pixelX: 10, pixelY: 20) == Array("\u{1B}[<64;11;21M".utf8))
        _ = stream.feed(Array("\u{1B}[?1015h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.wheel(lines: 1, column: 2, row: 3, pixelX: 10, pixelY: 20) == Array("\u{1B}[96;3;4M".utf8))
        _ = stream.feed(Array("\u{1B}[?1005h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.wheel(lines: 1, column: 300, row: 3, pixelX: 10, pixelY: 20) == [27, 91, 77, 96, 197, 141, 36])
        _ = stream.feed(Array("\u{1B}[?1005l".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.wheel(lines: 1, column: 300, row: 3, pixelX: 10, pixelY: 20) == [27, 91, 77, 96, 255, 36])
        _ = stream.feed(Array("\u{1B}c".utf8)[...], maxRepeat: 100)
        #expect(!stream.inputModes.mouseReporting)
        #expect(stream.inputModes.encode(.up) == Array("\u{1B}[A".utf8))
        #expect(stream.inputModes.wheel(lines: 1, column: 0, row: 0, pixelX: 0, pixelY: 0).isEmpty)
    }

    @Test func settingsThemeAndCursorApplyWithoutRebuildOrResize() async throws {
        defer { GhosttyRuntime.apply(TerminalPreferences()) }
        GhosttyRuntime.apply(TerminalPreferences())
        let service = await service()
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "Theme stays intact")
        await rig.flush()
        #expect(rig.line(0) == "Theme stays intact")

        let initialRevision = rig.coordinator.revision
        var gridEmissions: [TerminalGrid] = []
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: TerminalPreferences()), visible: true) {
            gridEmissions.append($0)
        }
        try await Task.sleep(for: .milliseconds(50))
        gridEmissions.removeAll()

        var updated = TerminalPreferences()
        updated.theme = .catppuccinMocha
        updated.cursorStyle = .bar
        updated.blinkingCursor = true
        GhosttyRuntime.apply(updated)
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: updated), visible: true) {
            gridEmissions.append($0)
        }
        try await Task.sleep(for: .milliseconds(100))

        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        #expect(rig.coordinator.revision == initialRevision)
        #expect(gridEmissions.isEmpty, "Theme and cursor changes must not trigger a grid resize or surface rebuild")
        #expect(rig.line(0) == "Theme stays intact")
    }

    @Test func autoAndForcedThemeChangesKeepTheLiveSessionAndScrollback() async throws {
        let suite = "LiveTerminalThemes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let original = GhosttyRuntime.appliedPreferences
        defer {
            GhosttyRuntime.apply(original)
            Palette.apply(original.theme)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = Hosts(defaults: defaults, systemScheme: .dark, keychain: KeychainStore(service: suite))
        GhosttyRuntime.apply(store.preferences)
        let service = await service()
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: (0..<60).map { "Line \($0)" }.joined(separator: "\r\n"))
        await rig.flush()
        await rig.waitForScrollback()
        let bottom = rig.text
        #expect(bottom.contains("Line 59"))
        let document = rig.viewport.documentView
        rig.viewport.scrollViewWillBeginDragging(document)
        document.contentOffset.y -= rig.viewport.renderer.rowHeight * 20
        rig.viewport.scrollViewDidEndDragging(document, willDecelerate: false)
        await rig.waitForTextChange(from: bottom)
        let session = rig.coordinator.session
        let originalText = rig.text
        let revision = rig.coordinator.revision
        let controller = GhosttyRuntime.controller
        let config = controller.renderedConfig
        store.appearance.lightTheme = .solarizedLight
        GhosttyRuntime.apply(store.preferences)
        #expect(controller.renderedConfig == config)
        for (mode, scheme, lightPick, expected) in [
            (ThemeIntent.auto, ColorScheme.light, TerminalThemeID.runnerLight, TerminalThemeID.runnerLight),
            (.auto, .light, .solarizedLight, .solarizedLight),
            (.auto, .dark, .solarizedLight, .runner),
            (.light, .dark, .runnerLight, .runnerLight),
            (.dark, .light, .solarizedLight, .runner),
        ] {
            store.appearance.lightTheme = lightPick
            store.systemScheme = scheme
            store.appearance.mode = mode
            GhosttyRuntime.apply(store.preferences)
            rig.viewport.overrideUserInterfaceStyle = expected.isLight ? .light : .dark
            rig.coordinator.update(style: TerminalMetricsStyle(preferences: store.preferences), visible: true) { _ in }
            await rig.flush()
            #expect(controller.lastConfigurationIssue == nil)
            #expect(controller.theme == expected.ghosttyTheme)
            #expect(rig.viewport.backgroundColor == UIColor(hex: expected.terminal.background))
            #expect(rig.viewport.renderer.tintColor == UIColor(hex: expected.ui.accent))
            #expect(controller.renderedConfig.contains(String(format: "background = %06X", expected.terminal.background)))
            #expect(controller.renderedConfig.contains(String(format: "foreground = %06X", expected.terminal.foreground)))
            #expect(controller.renderedConfig.contains(String(format: "cursor-color = %06X", expected.terminal.cursor)))
            #expect(controller.renderedConfig.contains(String(format: "cursor-text = %06X", expected.terminal.cursorText)))
            #expect(rig.coordinator.session === session)
            #expect(rig.coordinator.revision == revision)
            #expect(rig.text == originalText && rig.text.contains("Line "))
        }
    }

    @Test func settingsLineHeightAndFontFamilyResizeOnceAndPreserveReplay() async throws {
        defer { GhosttyRuntime.apply(TerminalPreferences()) }
        GhosttyRuntime.apply(TerminalPreferences())
        let service = await service()
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "Hello metric replay")
        await rig.flush()

        var grids: [TerminalGrid] = []
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: TerminalPreferences()), visible: true) {
            grids.append($0)
        }
        try await Task.sleep(for: .milliseconds(80))
        let baseCellHeight = try #require(rig.viewport.cellSize?.height)
        grids.removeAll()

        var taller = TerminalPreferences()
        taller.lineHeight = 1.4
        GhosttyRuntime.apply(taller)
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: taller), visible: true) {
            grids.append($0)
        }
        await rig.flush()
        try await Task.sleep(for: .milliseconds(80))

        let tallerCellHeight = try #require(rig.viewport.cellSize?.height)
        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        #expect(tallerCellHeight > baseCellHeight)
        #expect(grids.count == 1, "Line height change should emit one grid resize after rebuilding")
        #expect(rig.line(0) == "Hello metric replay")

        grids.removeAll()
        var thirteen = taller
        thirteen.setFontSize(13)
        thirteen.setLineHeight(1.1)
        GhosttyRuntime.apply(thirteen)
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: thirteen), visible: true) {
            grids.append($0)
        }
        await rig.flush()
        try await Task.sleep(for: .milliseconds(80))
        let jetBrainsCell = try #require(rig.viewport.cellSize)

        grids.removeAll()
        var menlo = thirteen
        menlo.fontFamily = "Menlo"
        GhosttyRuntime.apply(menlo)
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: menlo), visible: true) {
            grids.append($0)
        }
        await rig.flush()
        try await Task.sleep(for: .milliseconds(80))

        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        let cjkFallback = TerminalFonts.cjkFallbackFamily()
        let menloFamilies = GhosttyRuntime.controller.renderedConfig
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("font-family = ") }
        #expect(menloFamilies == ["font-family = Menlo", "font-family = \(cjkFallback)"])
        let menloCell = try #require(rig.viewport.cellSize)
        #expect(menloCell != jetBrainsCell, "Ghostty surface must adopt Menlo cell metrics instead of sticking on JetBrains Mono")
        #expect(grids.count <= 1, "Font family change must emit at most one grid change")
        #expect(rig.line(0) == "Hello metric replay")

        grids.removeAll()
        var courier = menlo
        courier.fontFamily = "Courier New"
        GhosttyRuntime.apply(courier)
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: courier), visible: true) {
            grids.append($0)
        }
        await rig.flush()
        try await Task.sleep(for: .milliseconds(80))

        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        let courierFamilies = GhosttyRuntime.controller.renderedConfig
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("font-family = ") }
        #expect(courierFamilies == ["font-family = Courier New", "font-family = \(cjkFallback)"])
        let courierCell = try #require(rig.viewport.cellSize)
        #expect(courierCell != menloCell, "Ghostty surface must adopt Courier New cell metrics instead of sticking on Menlo")
        #expect(courierCell != jetBrainsCell, "Ghostty surface must adopt Courier New cell metrics instead of sticking on JetBrains Mono")
        #expect(grids.count <= 1, "Courier New font change must emit at most one grid change")
        #expect(rig.line(0) == "Hello metric replay")

        // Also switch back to JetBrains Mono at the same size/spacing and confirm metrics and replay survive.
        var jetBrainsAgain = courier
        jetBrainsAgain.fontFamily = TerminalPreferences.defaultFontFamily
        GhosttyRuntime.apply(jetBrainsAgain)
        rig.coordinator.update(style: TerminalMetricsStyle(preferences: jetBrainsAgain), visible: true) {
            grids.append($0)
        }
        await rig.flush()
        try await Task.sleep(for: .milliseconds(80))

        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        let resetFamilies = GhosttyRuntime.controller.renderedConfig
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("font-family = ") }
        #expect(resetFamilies == ["font-family = JetBrains Mono", "font-family = \(cjkFallback)"])
        #expect(rig.viewport.cellSize == jetBrainsCell)
        #expect(rig.line(0) == "Hello metric replay")
    }

    @Test func pinchAppliesOnceWhenFingersLiftWithoutScrolling() async {
        let service = await service()
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        var pinchedSizes: [Int] = []
        rig.viewport.onPinchFontSize = { pinchedSizes.append($0) }
        rig.viewport.currentFontSize = 12

        #expect(rig.viewport.documentView.panGestureRecognizer.maximumNumberOfTouches == 1)

        rig.viewport.handlePinch(state: .began, scale: 1.0)
        rig.viewport.handlePinch(state: .changed, scale: 1.4)
        #expect(pinchedSizes.isEmpty, "Pinch must wait until fingers lift")
        rig.viewport.handlePinch(state: .ended, scale: 1.5)
        #expect(pinchedSizes == [18])

        // Cancelled pinch must not change font size.
        rig.viewport.currentFontSize = 18
        rig.viewport.handlePinch(state: .began, scale: 1.0)
        rig.viewport.handlePinch(state: .changed, scale: 0.7)
        rig.viewport.handlePinch(state: .cancelled, scale: 0.7)
        #expect(pinchedSizes == [18])
    }

    @Test func touchSelectionMenuItemsFollowCanInputAndReloadPresentedMenuOnTakeover() async throws {
        UIPasteboard.general.string = ""

        let service = await service(columns: 44, rows: 8)
        let rig = GhosttyTestRig(service: service, attachToScene: true)
        defer { rig.close() }
        try snapshot(service, text: "Read(crates/runner-app/src/ui/tab_menu.rs)\r\n\r\n", columns: 44, rows: 8)
        await rig.flush()

        let responder = TerminalKeyboardResponder(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        responder.inputAllowed = true
        responder.wantsFocus = true
        rig.viewport.superview?.addSubview(responder)
        #expect(responder.becomeFirstResponder())
        #expect(responder.isFirstResponder)

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        let wordPoint = CGPoint(x: cell.width * 10.5, y: cell.height * 0.5)
        let blankPoint = CGPoint(x: cell.width * 10.5, y: cell.height * 2.5)
        let autoFill = UIMenu(title: "AutoFill", identifier: .autoFill, children: [
            UIAction(title: "Passwords") { _ in },
        ])

        func waitForMenuBuild(after count: Int) async {
            let deadline = ContinuousClock.now + .seconds(2)
            while renderer.menuBuildCount <= count && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Word selected while canInput: UIEditMenuInteraction presents Copy, Select All, Paste (no AutoFill, no focus steal).
        let beforePresentCount = renderer.menuBuildCount
        #expect(renderer.beginLongPressSelection(at: wordPoint))
        #expect(renderer.hasTouchSelection)
        #expect(!renderer.isFirstResponder)
        #expect(responder.isFirstResponder)
        await waitForMenuBuild(after: beforePresentCount)
        #expect(renderer.menuBuildCount > beforePresentCount)
        #expect(renderer.lastBuiltMenuTitles == ["Copy", "Select All", "Paste"])
        let probedWithAutoFill = try #require(renderer.currentTouchMenu(at: wordPoint, suggestedActions: [autoFill]))
        #expect(probedWithAutoFill.children.map(\.title) == ["Copy", "Select All", "Paste"])
        #expect(renderer.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        #expect(renderer.canPerformAction(#selector(UIResponderStandardEditActions.selectAll(_:)), withSender: nil))
        #expect(renderer.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        #expect(!renderer.canPerformAction(#selector(UIResponderStandardEditActions.select(_:)), withSender: nil))

        // Same-grid desktop takeover while menu is already presented: reloadVisibleMenu removes Paste without clearing selection or stealing keyboard focus.
        let beforeTakeoverCount = renderer.menuBuildCount
        service.receive(.resized(.init(session: service.id, seq: 2, cols: 44, rows: 8, controller: .desktop)), applied: AppliedMessage())
        #expect(!service.canInput)
        await waitForMenuBuild(after: beforeTakeoverCount)
        #expect(renderer.menuBuildCount > beforeTakeoverCount)
        #expect(renderer.lastBuiltMenuTitles == ["Copy", "Select All"])
        #expect(renderer.hasTouchSelection)
        #expect(responder.isFirstResponder)
        #expect(!renderer.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))

        // Same-grid control return while menu is still open: reloadVisibleMenu restores Paste.
        let beforeReturnCount = renderer.menuBuildCount
        service.receive(.resized(.init(session: service.id, seq: 3, cols: 44, rows: 8, controller: .you)), applied: AppliedMessage())
        #expect(service.canInput)
        await waitForMenuBuild(after: beforeReturnCount)
        #expect(renderer.menuBuildCount > beforeReturnCount)
        #expect(renderer.lastBuiltMenuTitles == ["Copy", "Select All", "Paste"])
        #expect(renderer.hasTouchSelection)
        #expect(responder.isFirstResponder)

        // Blank cells while read-only: gestureRecognizerShouldBegin / beginLongPressSelection selects nothing and offers no menu items.
        service.receive(.resized(.init(session: service.id, seq: 4, cols: 44, rows: 8, controller: .desktop)), applied: AppliedMessage())
        #expect(!renderer.beginLongPressSelection(at: blankPoint))
        #expect(!renderer.hasTouchSelection)
        #expect(!renderer.isBlankMenuPresented)
        #expect(try #require(renderer.currentTouchMenu(at: blankPoint, suggestedActions: [autoFill])).children.isEmpty)

        // Blank cells while canInput: offers Paste alone, and same-grid takeover dismisses it.
        service.receive(.resized(.init(session: service.id, seq: 5, cols: 44, rows: 8, controller: .you)), applied: AppliedMessage())
        #expect(!renderer.beginLongPressSelection(at: blankPoint))
        #expect(!renderer.hasTouchSelection)
        #expect(renderer.isBlankMenuPresented)
        #expect(try #require(renderer.currentTouchMenu(at: blankPoint, suggestedActions: [autoFill])).children.map(\.title) == ["Paste"])
        service.receive(.resized(.init(session: service.id, seq: 6, cols: 44, rows: 8, controller: .desktop)), applied: AppliedMessage())
        #expect(!renderer.isBlankMenuPresented)

        // Session stop while a selection menu is open turns canInput false without a resize, drops Paste in place, and Copy still works.
        service.receive(.resized(.init(session: service.id, seq: 7, cols: 44, rows: 8, controller: .you)), applied: AppliedMessage())
        let beforeStopSelectCount = renderer.menuBuildCount
        #expect(renderer.beginLongPressSelection(at: wordPoint))
        await waitForMenuBuild(after: beforeStopSelectCount)
        #expect(renderer.lastBuiltMenuTitles == ["Copy", "Select All", "Paste"])
        let beforeStopReloadCount = renderer.menuBuildCount
        service.sessionStatus(stopped: true)
        #expect(!service.canInput)
        await waitForMenuBuild(after: beforeStopReloadCount)
        #expect(renderer.menuBuildCount > beforeStopReloadCount)
        #expect(renderer.lastBuiltMenuTitles == ["Copy", "Select All"])
        #expect(renderer.hasTouchSelection)
        let stoppedMenu = try #require(renderer.currentTouchMenu(at: wordPoint, suggestedActions: [autoFill]))
        #expect(stoppedMenu.children.map(\.title) == ["Copy", "Select All"])
        let stoppedCopy = try #require(stoppedMenu.children.compactMap { $0 as? UIAction }.first { $0.title == "Copy" })
        stoppedCopy.performWithSender(nil, target: nil)
        #expect(!renderer.hasTouchSelection)
        #expect(UIPasteboard.general.string == "crates/runner-app/src/ui/tab_menu.rs")
    }

    @Test func copyWordAndSelectAllBufferTrimJoinWrapsAndPreserveSelectedRangeAcrossOutput() async throws {
        UIPasteboard.general.string = ""
        defer { Palette.apply(.runner) }

        let service = await service(columns: 48, rows: 6)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }

        let historyLines = (1 ... 30).map { String(format: "history-line-%02d", $0) }
        let wrapped = String(repeating: "a", count: 44) + "wrap_tail   "
        let screen = [
            "Read(crates/runner-app/src/ui/tab_menu.rs)   ",
            wrapped,
            "  indented line   ",
        ].joined(separator: "\r\n")
        try snapshot(service, text: historyLines.joined(separator: "\r\n") + "\r\n" + screen, columns: 48, rows: 6)
        await rig.flush()
        await rig.waitForScrollback()

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        let pathPoint = CGPoint(x: cell.width * 10.5, y: cell.height * 2.5)

        // Cleaning preserves gutter stripping up to startColumn and keeps deeper indentation.
        #expect(
            DisplayTerminalView.cleanedSelectionText("gutter line 1   \n  gutter line 2\t\n    nested line   ", startColumn: 2)
                == "gutter line 1\ngutter line 2\n  nested line"
        )

        // Word selection: menu Copy and responder copy(_:) write the menu's selectedText snapshot
        // even if output overwrites those cells on the live surface after the menu was shown.
        #expect(renderer.beginLongPressSelection(at: pathPoint))
        let initialWordMenu = try #require(renderer.currentTouchMenu(at: pathPoint))
        let initialWordCopy = try #require(initialWordMenu.children.compactMap { $0 as? UIAction }.first { $0.title == "Copy" })
        var seq: UInt64 = 2
        output(service, seq: seq, text: "\u{1B}[3;1HOverwritten(different/live/path.rs)          ")
        seq += 1
        await rig.flush()
        initialWordCopy.performWithSender(nil, target: nil)
        #expect(!renderer.hasTouchSelection)
        #expect(UIPasteboard.general.string == "crates/runner-app/src/ui/tab_menu.rs")

        // Restore the row, verify responder copy(_:) also uses the menu snapshot when cells change.
        output(service, seq: seq, text: "\u{1B}[3;1HRead(crates/runner-app/src/ui/tab_menu.rs)   ")
        seq += 1
        await rig.flush()
        #expect(renderer.beginLongPressSelection(at: pathPoint))
        _ = try #require(renderer.currentTouchMenu(at: pathPoint))
        output(service, seq: seq, text: "\u{1B}[3;1HOverwritten(again/live/path.rs)              ")
        seq += 1
        await rig.flush()
        renderer.copy(nil)
        #expect(!renderer.hasTouchSelection)
        #expect(UIPasteboard.general.string == "crates/runner-app/src/ui/tab_menu.rs")

        // Restore original snapshot state at bottom before Select All.
        try snapshot(service, text: historyLines.joined(separator: "\r\n") + "\r\n" + screen, columns: 48, rows: 6)
        seq = 2
        await rig.flush()
        await rig.waitForScrollback()

        // Invoke the menu's Select All action, verify it captures the retained buffer immediately
        // (without waiting on an async dismissal completion) and excludes all subsequent output.
        #expect(renderer.beginLongPressSelection(at: pathPoint))
        let menu = try #require(renderer.currentTouchMenu(at: pathPoint))
        let selectAllAction = try #require(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "Select All" })
        #expect(selectAllAction.attributes.contains(.keepsMenuPresented))
        selectAllAction.performWithSender(nil, target: nil)
        #expect(renderer.hasTouchSelection)

        func findSubview(identifier: String, in root: UIView) -> UIView? {
            if root.accessibilityIdentifier == identifier { return root }
            for child in root.subviews {
                if let match = findSubview(identifier: identifier, in: child) { return match }
            }
            return nil
        }
        let startHandle = try #require(findSubview(identifier: "terminal.selection.start", in: renderer))
        let endHandle = try #require(findSubview(identifier: "terminal.selection.end", in: renderer))
        #expect(startHandle.isHidden)
        #expect(!endHandle.isHidden)
        let endHandlePoint = renderer.convert(CGPoint(x: endHandle.bounds.midX, y: endHandle.bounds.midY), from: endHandle)
        #expect(renderer.isPointOnSelectionHandle(endHandlePoint))

        Palette.apply(.runnerLight)
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        renderer.layoutIfNeeded()
        #expect(renderer.hasTouchSelection)
        let handle = try #require(endHandle.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        #expect(handle.fillColor == UIColor(Palette.accent).cgColor)

        let selectAllMenu = try #require(renderer.currentTouchMenu(at: pathPoint))
        output(service, seq: seq, text: "\r\narrived_after_select_all")
        seq += 1
        await rig.flush()
        #expect(renderer.hasTouchSelection)

        let copyAction = try #require(selectAllMenu.children.compactMap { $0 as? UIAction }.first { $0.title == "Copy" })
        copyAction.performWithSender(nil, target: nil)
        #expect(!renderer.hasTouchSelection)
        let expectedFullBuffer = (historyLines + [
            "Read(crates/runner-app/src/ui/tab_menu.rs)",
            String(repeating: "a", count: 44) + "wrap_tail",
            "  indented line",
        ]).joined(separator: "\n")
        #expect(UIPasteboard.general.string == expectedFullBuffer)
        #expect(UIPasteboard.general.string?.contains("arrived_after_select_all") == false)

        // Verify responder copy(_:) after Select All also copies the pre-output snapshot.
        UIPasteboard.general.string = ""
        #expect(renderer.selectAllBuffer(at: pathPoint))
        output(service, seq: seq, text: "\r\narrived_after_responder_select_all")
        seq += 1
        await rig.flush()
        renderer.copy(nil)
        #expect(!renderer.hasTouchSelection)
        #expect(UIPasteboard.general.string?.contains("arrived_after_responder_select_all") == false)
        #expect(service.rendererReplyCount == 0)

        // Renderer tintColor follows the active theme's accent so package handles and 30% overlay tint match.
        Palette.apply(.runner)
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        let runnerTint = renderer.tintColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        let expectedRunnerTint = UIColor(Palette.accent).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        #expect(runnerTint == expectedRunnerTint)

        Palette.apply(.runnerLight)
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        let mochaTint = renderer.tintColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        let expectedMochaTint = UIColor(Palette.accent).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        #expect(mochaTint == expectedMochaTint)
        #expect(mochaTint != runnerTint)
    }

    @Test func editMenuPasteRoutesThroughTerminalSessionWithBracketedPasteAndCanInputGate() async throws {
        UIPasteboard.general.string = ""

        let connection = MockConnection(scripted: true)
        let service = await service(columns: 30, rows: 6, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "shell$ ", columns: 30, rows: 6)
        await rig.flush()

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        let blankPoint = CGPoint(x: cell.width * 10.5, y: cell.height * 2.5)
        UIPasteboard.general.string = "echo hello"

        // Plain shell paste from blank-cell edit menu: once, no Return, no Ghostty write.
        _ = renderer.beginLongPressSelection(at: blankPoint)
        let plainMenu = try #require(renderer.currentTouchMenu(at: blankPoint))
        let plainPaste = try #require(plainMenu.children.first as? UIAction)
        #expect(plainPaste.title == "Paste")
        plainPaste.performWithSender(nil, target: nil)
        await connection.expectInputs(["echo hello"], from: service)
        #expect(!renderer.isBlankMenuPresented)
        #expect(service.rendererReplyCount == 0)

        // Bracketed paste mode wraps once without Return and clears selection.
        output(service, seq: 2, text: "\u{1B}[?2004h")
        await rig.flush()
        let wordPoint = CGPoint(x: cell.width * 1.5, y: cell.height * 0.5)
        #expect(renderer.beginLongPressSelection(at: wordPoint))
        let selectionMenu = try #require(renderer.currentTouchMenu(at: wordPoint))
        let bracketedPaste = try #require(selectionMenu.children.compactMap { $0 as? UIAction }.first { $0.title == "Paste" })
        UIPasteboard.general.string = "multi\nline"
        bracketedPaste.performWithSender(nil, target: nil)
        let expected = ["echo hello", "\u{1B}[200~multi\nline\u{1B}[201~"]
        await connection.expectInputs(expected, from: service)
        #expect(!renderer.hasTouchSelection)
        #expect(service.rendererReplyCount == 0)

        // Read-only blocks paste even if paste(_:) is invoked directly.
        service.receive(.resized(.init(session: service.id, seq: 3, cols: 30, rows: 6, controller: .desktop)), applied: AppliedMessage())
        renderer.paste(nil)
        await connection.expectInputs(expected, from: service)
    }

    @Test func selectionStaysLocalUnderMouseCaptureAndTapOnlyClearsActiveSelection() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 30, rows: 6, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1049h\u{1B}[?1002h\u{1B}[?1006hMouse TUI target", columns: 30, rows: 6)
        await rig.flush()
        rig.viewport.onTap = { [weak coordinator = rig.coordinator] point in _ = coordinator?.click(at: point) }

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        let wordPoint = CGPoint(x: cell.width * 1.5, y: cell.height * 0.5)

        // Long-press selection sends nothing to mouse-capturing program.
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(renderer.beginLongPressSelection(at: wordPoint))
        #expect(renderer.hasTouchSelection)
        let pan = renderer.scrollDriver.panGestureRecognizer
        #expect(!renderer.gestureRecognizerShouldBegin(pan))
        #expect(renderer.scrollDriver.shouldBeginPan?(pan) == false)
        await connection.expectInputs([], from: service)
        #expect(service.rendererReplyCount == 0)

        // Handle hit-testing intercepts handles so scroll pans do not steal handle drags.
        func findSubview(identifier: String, in root: UIView) -> UIView? {
            if root.accessibilityIdentifier == identifier { return root }
            for child in root.subviews {
                if let match = findSubview(identifier: identifier, in: child) { return match }
            }
            return nil
        }
        let startHandle = try #require(findSubview(identifier: "terminal.selection.start", in: renderer))
        let handlePoint = renderer.convert(CGPoint(x: startHandle.bounds.midX, y: startHandle.bounds.midY), from: startHandle)
        #expect(renderer.isPointOnSelectionHandle(handlePoint))

        // First tap clears selection without sending a mouse click.
        rig.viewport.handleTap(at: 1.0, point: wordPoint)
        #expect(!renderer.hasTouchSelection)
        await connection.expectInputs([], from: service)

        // Subsequent tap with no selection sends the normal mouse click.
        rig.viewport.handleTap(at: 2.0, point: .zero)
        await connection.expectInputs(["\u{1B}[<0;1;1M\u{1B}[<0;1;1m"], from: service)
        #expect(!renderer.hasTouchSelection)
    }

    @Test func selectionFollowsIncomingOutputAndClearsOnEveryInputLifecycleAndResetEvent() async throws {
        UIPasteboard.general.string = ""

        let service = await service(columns: 30, rows: 6)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "line0\r\nanchor_token\r\nline2", columns: 30, rows: 6)
        await rig.flush()

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        let anchorPoint = CGPoint(x: cell.width * 2.5, y: cell.height * 1.5)

        // Output arriving moves the screen while preserving the selection on its text.
        #expect(renderer.beginLongPressSelection(at: anchorPoint))
        var seq: UInt64 = 2
        output(service, seq: seq, text: "\r\nline3\r\nline4\r\nline5\r\nline6")
        seq += 1
        await rig.flush()
        #expect(renderer.hasTouchSelection)
        #expect(renderer.copySelectedTextToPasteboard())
        #expect(UIPasteboard.general.string == "anchor_token")

        func reselectBottomWord() async throws {
            output(service, seq: seq, text: "\r\nfresh_word")
            seq += 1
            await rig.flush()
            let bottomWord = CGPoint(x: cell.width * 2.5, y: cell.height * 5.5)
            #expect(renderer.beginLongPressSelection(at: bottomWord))
            #expect(renderer.hasTouchSelection)
        }

        // 1. Typing clears selection.
        try await reselectBottomWord()
        service.send(Array("x".utf8), allowed: service.canInput)
        #expect(!renderer.hasTouchSelection)

        // 2. Key-row / answer key clears selection.
        try await reselectBottomWord()
        service.sendKey(.up)
        #expect(!renderer.hasTouchSelection)

        // 3. Paste clears selection.
        try await reselectBottomWord()
        service.paste("pasted", allowed: service.canInput)
        #expect(!renderer.hasTouchSelection)

        // 4. Compose Send clears selection.
        try await reselectBottomWord()
        service.compose("draft reply", allowed: service.canInput)
        #expect(!renderer.hasTouchSelection)

        // 5. IME draft preedit clears selection.
        try await reselectBottomWord()
        service.drawDraft?("ni")
        #expect(!renderer.hasTouchSelection)
        service.drawDraft?(nil)

        // 6. Hiding the pane clears selection.
        try await reselectBottomWord()
        rig.coordinator.update(fontSize: 12, visible: false, onGrid: { _ in })
        #expect(!renderer.hasTouchSelection)
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        await rig.flush()

        // 7. Pinch / font size change clears selection.
        try await reselectBottomWord()
        rig.viewport.handlePinch(state: .began, scale: 1.0)
        rig.viewport.handlePinch(state: .cancelled, scale: 1.0)
        #expect(!renderer.hasTouchSelection)

        try await reselectBottomWord()
        rig.coordinator.update(fontSize: 15, visible: true, onGrid: { _ in })
        #expect(!renderer.hasTouchSelection)
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        await rig.flush()

        // 8. Stream RIS (\u{1B}c) clears selection.
        output(service, seq: seq, text: "\r\nbefore_ris")
        seq += 1
        await rig.flush()
        #expect(renderer.beginLongPressSelection(at: CGPoint(x: cell.width * 2.5, y: cell.height * 5.5)))
        output(service, seq: seq, text: "\u{1B}cafter_ris")
        seq += 1
        await rig.flush()
        #expect(!renderer.hasTouchSelection)

        // 9. Snapshot reset/replay clears selection.
        #expect(renderer.beginLongPressSelection(at: CGPoint(x: cell.width * 2.5, y: cell.height * 0.5)))
        try snapshot(service, text: "replayed_screen", columns: 30, rows: 6)
        await rig.flush()
        #expect(!renderer.hasTouchSelection)

        // 10. Leaving / detach clears selection.
        #expect(renderer.beginLongPressSelection(at: CGPoint(x: cell.width * 2.5, y: cell.height * 0.5)))
        service.detach()
        #expect(!renderer.hasTouchSelection)
    }

    @Test func selectingAndMenuActionsKeepKeyboardResponderFocusedUntilTypingClearsSelection() async throws {
        UIPasteboard.general.string = ""

        let connection = MockConnection(scripted: true)
        let service = await service(columns: 36, rows: 6, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "keep_focus_token\r\nsecond_line", columns: 36, rows: 6)
        await rig.flush()

        let responder = TerminalKeyboardResponder(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        responder.inputAllowed = true
        responder.wantsFocus = true
        responder.onInput = { [weak service] bytes in
            guard let service else { return }
            service.send(bytes, allowed: service.canInput)
        }
        rig.viewport.superview?.addSubview(responder)
        #expect(responder.becomeFirstResponder())
        #expect(responder.isFirstResponder)

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        let wordPoint = CGPoint(x: cell.width * 2.5, y: cell.height * 0.5)

        #expect(renderer.beginLongPressSelection(at: wordPoint))
        #expect(renderer.hasTouchSelection)
        #expect(responder.isFirstResponder)
        #expect(!renderer.isFirstResponder)

        #expect(renderer.selectAllBuffer(at: wordPoint))
        #expect(responder.isFirstResponder)
        #expect(renderer.copySelectedTextToPasteboard())
        #expect(UIPasteboard.general.string == "keep_focus_token\nsecond_line")
        #expect(responder.isFirstResponder)

        #expect(renderer.beginLongPressSelection(at: wordPoint))
        #expect(renderer.hasTouchSelection)
        responder.insertText("ls")
        #expect(!renderer.hasTouchSelection)
        await connection.expectInputs(["ls"], from: service)
        #expect(responder.isFirstResponder)
    }

    @Test func tappingPlainWrappedOSC8AndScrolledBackLinksOpensExactURLAndCleansHover() async throws {
        var opened: [URL] = []
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 28, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        var hoverObservedDuringOpen: [String?] = []
        rig.coordinator.openURL = { [weak coordinator = rig.coordinator] url in
            hoverObservedDuringOpen.append(coordinator?.hoveredLinkURL)
            opened.append(url)
        }
        let delegate: any TerminalSurfaceViewDelegate = rig.coordinator
        #expect(delegate is any TerminalSurfaceOpenURLDelegate)
        #expect(delegate is any TerminalSurfaceHoverLinkDelegate)

        let earlyPlain = "https://history.example.com/early"
        let earlyOSC8 = "\u{1B}]8;;https://history.example.com/osc8\u{1B}\\old osc8\u{1B}]8;;\u{1B}\\"
        let wrappedURL = "https://example.com/very/long/wrapped/path/segment?alpha=1&beta=2#frag"
        let plainLine = "See (https://github.com/pr/71)."
        let osc8ST = "Open \u{1B}]8;;https://example.com/osc8-st\u{1B}\\example link\u{1B}]8;;\u{1B}\\ end"
        let osc8BEL = "Auth \u{1B}]8;id=9;http://127.0.0.1:8080/cb?ok=1\u{07}login now\u{1B}]8;;\u{07}!"

        let filler = (1 ... 30).map { String(format: "filler-line-%02d", $0) }.joined(separator: "\r\n")
        let screen = [
            earlyPlain,
            earlyOSC8,
            filler,
            plainLine,
            wrappedURL,
            osc8ST,
            osc8BEL,
        ].joined(separator: "\r\n")
        try snapshot(service, text: screen, columns: 28, rows: 8)
        await rig.flush()

        let cell = try #require(rig.viewport.cellSize)
        func point(col: Int, row: Int) -> CGPoint {
            CGPoint(x: (CGFloat(col) + 0.5) * cell.width, y: (CGFloat(row) + 0.5) * cell.height)
        }

        // Tap OSC 8 ST-terminated link ("example link") and trailing plain text ("end").
        let osc8STRow = try #require((0 ..< 8).first { rig.line($0).contains("example link") })
        rig.viewport.handleTap(at: 1.0, point: point(col: 7, row: osc8STRow))
        #expect(opened == [URL(string: "https://example.com/osc8-st")!])
        #expect(rig.coordinator.hoveredLinkURL == nil)
        #expect(hoverObservedDuringOpen == [nil])

        // Tap trailing non-link text after closing OSC 8 on the same row.
        rig.viewport.handleTap(at: 2.0, point: point(col: 19, row: osc8STRow))
        #expect(opened.count == 1)

        // Tap OSC 8 BEL-terminated http localhost link ("login now"), twice in a row on the exact same cell.
        let osc8BELRow = try #require((0 ..< 8).first { rig.line($0).contains("login now") })
        rig.viewport.handleTap(at: 3.0, point: point(col: 7, row: osc8BELRow))
        rig.viewport.handleTap(at: 4.0, point: point(col: 7, row: osc8BELRow))
        #expect(opened.suffix(2) == [
            URL(string: "http://127.0.0.1:8080/cb?ok=1")!,
            URL(string: "http://127.0.0.1:8080/cb?ok=1")!,
        ])
        #expect(rig.coordinator.hoveredLinkURL == nil)

        // Tap every row of the 3-row soft-wrapped URL and confirm each opens the full URL.
        let wrapStartRow = try #require((0 ..< 8).first { rig.line($0).hasPrefix("https://example.com/very/") })
        let beforeWrapCount = opened.count
        for offset in 0 ... 2 {
            rig.viewport.handleTap(at: Double(10 + offset), point: point(col: 4, row: wrapStartRow + offset))
        }
        #expect(Array(opened.dropFirst(beforeWrapCount)) == Array(repeating: URL(string: wrappedURL)!, count: 3))
        #expect(rig.coordinator.hoveredLinkURL == nil)

        // Tap plain parenthesized URL and confirm balanced-paren stripping + repeat tap.
        output(service, seq: 2, text: "\r\nSee (https://github.com/example/demo_client/issues/71).")
        await rig.flush()
        let plainRow = try #require((0 ..< 8).first { rig.line($0).contains("https://github.com/") })
        let beforePlainCount = opened.count
        rig.viewport.handleTap(at: 20.0, point: point(col: 10, row: plainRow))
        #expect(Array(opened.dropFirst(beforePlainCount)) == [URL(string: "https://github.com/example/demo_client/issues/71")!])

        // Scroll back to the very top of local history and tap both plain and OSC 8 links there.
        await rig.waitForScrollback()
        let bottomText = rig.text
        let document = rig.viewport.documentView
        rig.viewport.scrollViewWillBeginDragging(document)
        document.contentOffset.y = 0
        rig.viewport.scrollViewDidEndDragging(document, willDecelerate: false)
        await rig.waitForTextChange(from: bottomText)
        let scrolledSnapshot = rig.text
        #expect(scrolledSnapshot.contains("https://history.example.com/"))
        #expect(scrolledSnapshot.contains("old osc8"))

        let historyPlainRow = try #require((0 ..< 8).first { rig.line($0).hasPrefix("https://history.example.com") })
        let historyOSC8Row = try #require((0 ..< 8).first { rig.line($0).contains("old osc8") })
        let beforeHistoryCount = opened.count
        rig.viewport.handleTap(at: 30.0, point: point(col: 6, row: historyPlainRow))
        rig.viewport.handleTap(at: 31.0, point: point(col: 3, row: historyOSC8Row))
        #expect(Array(opened.dropFirst(beforeHistoryCount)) == [
            URL(string: earlyPlain)!,
            URL(string: "https://history.example.com/osc8")!,
        ])
        #expect(rig.text == scrolledSnapshot, "Tapping a history link must not jump scrollback to bottom")
        await connection.expectInputs([], from: service)
        #expect(service.rendererReplyCount == 0)
    }

    @Test func linkFilterRejectsNonWebSchemesAndEmptyHostsAcrossSurfaceAndDelegate() async throws {
        // Direct filter coverage: case-insensitive http(s) with non-empty host only, preserving percent-encoded query strings verbatim.
        let oauthRaw = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A8080%2Fcb&scope=openid+profile"
        #expect(GhosttyTerminalView.Coordinator.eligibleWebURL(from: oauthRaw)?.absoluteString == oauthRaw)
        #expect(GhosttyTerminalView.Coordinator.eligibleWebURL(from: "HTTPS://EXAMPLE.COM/Path?x=1")?.absoluteString == "HTTPS://EXAMPLE.COM/Path?x=1")
        #expect(GhosttyTerminalView.Coordinator.eligibleWebURL(from: "HtTp://[::1]:3000/cb")?.scheme?.lowercased() == "http")
        for rejected in [
            "",
            "https://",
            "http://",
            "https://@",
            "http:///etc/passwd",
            "https://:8080/path",
            "https:// bad.example.com",
            "https://example.com/with space",
            "https://example.com\nhttps://evil.com",
            "//example.com/protocol-relative",
            "example.com/no-scheme",
            "javascript:alert(1)",
            "JAVASCRIPT://example.com/%0Aalert(1)",
            "file:///etc/passwd",
            "file://localhost/Users/demo/secret",
            "mailto:user@example.com",
            "tel:+15551234567",
            "runner-sign-in://callback?token=abc",
            "ssh://git@github.com/example/demo_client.git",
            "crates/runner-app/src/ui/tab_menu.rs",
        ] {
            #expect(GhosttyTerminalView.Coordinator.eligibleWebURL(from: rejected) == nil, "Expected nil for \(rejected)")
        }

        var opened: [URL] = []
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 44, rows: 10, connection: connection)
        let rig = GhosttyTestRig(service: service, openURL: { opened.append($0) })
        defer { rig.close() }

        let lines = [
            "\u{1B}]8;;javascript:alert(1)\u{1B}\\js-link\u{1B}]8;;\u{1B}\\",
            "\u{1B}]8;;file:///etc/passwd\u{1B}\\file-osc8\u{1B}]8;;\u{1B}\\",
            "\u{1B}]8;;runner-sign-in://callback?code=1\u{1B}\\signin-link\u{1B}]8;;\u{1B}\\",
            "\u{1B}]8;;mailto:ops@example.com\u{1B}\\mail-osc8\u{1B}]8;;\u{1B}\\",
            "\u{1B}]8;;tel:+15551234567\u{1B}\\tel-osc8\u{1B}]8;;\u{1B}\\",
            "file:///tmp/local.txt",
            "mailto:plain@example.com",
            "crates/runner-app/src/ui/tab_menu.rs",
            "\u{1B}]8;;HTTPS://EXAMPLE.COM/ok\u{1B}\\upper-ok\u{1B}]8;;\u{1B}\\",
        ].joined(separator: "\r\n")
        try snapshot(service, text: lines, columns: 44, rows: 10)
        await rig.flush()

        let cell = try #require(rig.viewport.cellSize)
        func point(col: Int, row: Int) -> CGPoint {
            CGPoint(x: (CGFloat(col) + 0.5) * cell.width, y: (CGFloat(row) + 0.5) * cell.height)
        }

        for row in 0 ... 7 {
            #expect(!rig.coordinator.click(at: point(col: 2, row: row)), "Row \(row) must be ignored")
        }
        #expect(opened.isEmpty)

        // Direct delegate entrypoint filters non-web schemes and forwards valid http(s) URLs.
        rig.coordinator.terminalDidRequestOpenURL("javascript:alert(1)", kind: .text)
        rig.coordinator.terminalDidRequestOpenURL("runner-sign-in://auth", kind: .unknown)
        #expect(opened.isEmpty)
        rig.coordinator.terminalDidRequestOpenURL("https://example.com/delegate", kind: .text)
        #expect(opened == [URL(string: "https://example.com/delegate")!])

        // Row 8 uppercase HTTPS OSC 8 opens cleanly, while out-of-bounds points do nothing.
        #expect(!rig.coordinator.click(at: CGPoint(x: 10, y: -20)))
        #expect(rig.coordinator.click(at: point(col: 2, row: 8)))
        #expect(opened == [
            URL(string: "https://example.com/delegate")!,
            URL(string: "HTTPS://EXAMPLE.COM/ok")!,
        ])
        #expect(rig.coordinator.hoveredLinkURL == nil)
        await connection.expectInputs([], from: service)
        #expect(service.rendererReplyCount == 0)
    }

    @Test func selectionMenuMomentumMouseCaptureReadOnlyAndKeyboardInvariantsHoldForLinks() async throws {
        var opened: [URL] = []
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 40, rows: 8, connection: connection)
        let rig = GhosttyTestRig(service: service, openURL: { opened.append($0) })
        defer { rig.close() }

        let plainURL = "https://example.com/tui-link"
        let osc8Line = "\u{1B}]8;;https://example.com/tui-osc8\u{1B}\\tui osc8\u{1B}]8;;\u{1B}\\"
        let rejectedLine = "file:///tmp/not-opened"
        let screen = [
            "\u{1B}[?1049h\u{1B}[?1002h\u{1B}[?1006hMouse header",
            plainURL,
            osc8Line,
            rejectedLine,
            "",
        ].joined(separator: "\r\n")
        try snapshot(service, text: screen, columns: 40, rows: 8)
        await rig.flush()
        #expect(rig.coordinator.state.isMouseCaptured)
        #expect(rig.coordinator.stream.inputModes.mouseReporting)

        let renderer = rig.viewport.renderer
        let cell = try #require(rig.viewport.cellSize)
        func point(col: Int, row: Int) -> CGPoint {
            CGPoint(x: (CGFloat(col) + 0.5) * cell.width, y: (CGFloat(row) + 0.5) * cell.height)
        }
        let plainLinkPoint = point(col: 8, row: 1)
        let osc8LinkPoint = point(col: 2, row: 2)
        let rejectedPoint = point(col: 4, row: 3)
        let nonLinkPoint = point(col: 2, row: 0)
        let blankPoint = point(col: 10, row: 5)

        // 1. Momentum catch swallows catch tap over a link without opening or clicking.
        rig.viewport.scrollViewDidEndDragging(rig.viewport.documentView, willDecelerate: true)
        #expect(rig.viewport.catchMomentum(at: 10.0))
        rig.viewport.handleTap(at: 10.2, point: plainLinkPoint)
        #expect(opened.isEmpty)
        await connection.expectInputs([], from: service)

        // 2. Long-press selection on a link keeps the #68 menu (Copy, Select All, Paste — no Open Link),
        //    and the first tap over the link clears selection without opening or clicking.
        #expect(renderer.beginLongPressSelection(at: plainLinkPoint))
        #expect(renderer.hasTouchSelection)
        let selectionMenu = try #require(renderer.currentTouchMenu(at: plainLinkPoint))
        #expect(selectionMenu.children.map(\.title) == ["Copy", "Select All", "Paste"])
        rig.viewport.handleTap(at: 11.0, point: plainLinkPoint)
        #expect(!renderer.hasTouchSelection)
        #expect(opened.isEmpty)
        await connection.expectInputs([], from: service)

        // Direct click(at:) while selection is active also only dismisses selection.
        #expect(renderer.beginLongPressSelection(at: plainLinkPoint))
        #expect(!rig.coordinator.click(at: plainLinkPoint))
        #expect(!renderer.hasTouchSelection)
        #expect(opened.isEmpty)
        await connection.expectInputs([], from: service)

        // 3. Blank-cell Paste menu clears on tap over a link without opening or clicking.
        #expect(!renderer.beginLongPressSelection(at: blankPoint))
        #expect(renderer.isBlankMenuPresented)
        rig.viewport.handleTap(at: 12.0, point: plainLinkPoint)
        #expect(!renderer.isBlankMenuPresented)
        #expect(opened.isEmpty)
        await connection.expectInputs([], from: service)

        // 4. Under mouse capture, tapping valid plain or OSC 8 http(s) links opens them and sends NO mouse click.
        rig.viewport.handleTap(at: 13.0, point: plainLinkPoint)
        rig.viewport.handleTap(at: 14.0, point: osc8LinkPoint)
        #expect(opened == [
            URL(string: plainURL)!,
            URL(string: "https://example.com/tui-osc8")!,
        ])
        await connection.expectInputs([], from: service)
        #expect(service.rendererReplyCount == 0)
        #expect(rig.coordinator.hoveredLinkURL == nil)

        // 5. Under mouse capture, tapping non-link text or a rejected file:// link does NOT open a URL and DOES send the mouse click.
        rig.viewport.handleTap(at: 15.0, point: nonLinkPoint)
        #expect(opened.count == 2)
        var expected = ["\u{1B}[<0;3;1M\u{1B}[<0;3;1m"]
        await connection.expectInputs(expected, from: service)

        rig.viewport.handleTap(at: 16.0, point: rejectedPoint)
        #expect(opened.count == 2)
        expected.append("\u{1B}[<0;5;4M\u{1B}[<0;5;4m")
        await connection.expectInputs(expected, from: service)

        // 6. Read-only states (desktop in control, stopped session, disconnected) still open links without sending clicks.
        service.receive(.resized(.init(session: service.id, seq: 2, cols: 40, rows: 8, controller: .desktop)), applied: AppliedMessage())
        #expect(!service.canInput)
        rig.viewport.handleTap(at: 17.0, point: plainLinkPoint)
        rig.viewport.handleTap(at: 18.0, point: nonLinkPoint)
        #expect(opened.count == 3 && opened.last == URL(string: plainURL)!)
        await connection.expectInputs(expected, from: service)

        service.receive(.resized(.init(session: service.id, seq: 3, cols: 40, rows: 8, controller: .you)), applied: AppliedMessage())
        service.sessionStatus(stopped: true)
        #expect(!service.canInput)
        rig.viewport.handleTap(at: 19.0, point: osc8LinkPoint)
        #expect(opened.count == 4 && opened.last == URL(string: "https://example.com/tui-osc8")!)
        await connection.expectInputs(expected, from: service)

        service.connectionChanged(.disconnected)
        #expect(!service.canInput)
        rig.viewport.handleTap(at: 20.0, point: plainLinkPoint)
        #expect(opened.count == 5 && opened.last == URL(string: plainURL)!)
        await connection.expectInputs(expected, from: service)
    }

    @Test func hostedTerminalPaneLinkTapsPreserveKeyboardDownAndUpStates() async throws {
        var opened: [URL] = []
        let mac = MockData.mac
        let connection = MockConnection(overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features, scripted: true)
        let account = try await MockAccount([.init(id: mac, name: "Mac", overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features)]) { _ in
            connection
        }.start()
        defer { account.finish() }
        let hosts = account.hosts
        let session = try #require(hosts.session(SessionID(host: mac, local: "shell")))
        let terminal = try #require(hosts.terminal(for: session.id))

        let controller = UIHostingController(rootView: TerminalPane(session: session, openURL: { opened.append($0) }).environment(hosts))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()

        func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
        }

        let attachDeadline = ContinuousClock.now + .seconds(3)
        var viewport: GhosttyViewport?
        var responder: TerminalKeyboardResponder?
        while ContinuousClock.now < attachDeadline {
            viewport = viewport ?? descendant(GhosttyViewport.self, in: controller.view)
            responder = responder ?? descendant(TerminalKeyboardResponder.self, in: controller.view)
            if viewport?.onTap != nil, responder != nil, terminal.isAttached, viewport?.cellSize != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let mountedViewport = try #require(viewport)
        let mountedResponder = try #require(responder)

        try snapshot(terminal, text: "https://example.com/pane-link\r\nplain line", columns: terminal.columns, rows: terminal.rows)
        terminal.receive(.resized(.init(session: session.id.local, seq: 2, cols: UInt16(terminal.columns), rows: UInt16(terminal.rows), controller: .you)), applied: AppliedMessage())
        let outputDeadline = ContinuousClock.now + .seconds(3)
        while !terminal.output.isEmpty && ContinuousClock.now < outputDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        let cell = try #require(mountedViewport.cellSize)
        let linkPoint = CGPoint(x: cell.width * 5.5, y: cell.height * 0.5)

        // Keyboard down: tapping link opens URL without raising keyboard.
        #expect(!mountedResponder.isFirstResponder)
        mountedViewport.handleTap(at: 1.0, point: linkPoint)
        #expect(opened == [URL(string: "https://example.com/pane-link")!])
        #expect(!mountedResponder.wantsFocus && !mountedResponder.isFirstResponder)
        #expect(!mountedViewport.renderer.isFirstResponder)

        // Keyboard up: tapping link opens URL without dismissing or stealing focus from keyboard responder.
        mountedResponder.takeFocus()
        #expect(mountedResponder.isFirstResponder)
        mountedViewport.handleTap(at: 2.0, point: linkPoint)
        #expect(opened.count == 2)
        #expect(mountedResponder.isFirstResponder)
        #expect(!mountedViewport.renderer.isFirstResponder)
    }

    @Test func hostedStoppedChatAndMissionAgentPanesPassUncoveredLinkTapsAndKeepResumeUsable() async throws {
        var opened: [URL] = []
        var resumed: [String] = []
        let mac = MockData.mac
        let connection = MockConnection(overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features, scripted: true)
        let account = try await MockAccount([.init(id: mac, name: "Mac", overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features)]) { _ in
            connection
        }.start()
        defer { account.finish() }
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))

        func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow

        for (localID, topURL, bottomURL) in [
            ("shortcuts", "https://example.com/stopped-chat-top", "https://example.com/stopped-chat-bottom"),
            ("562-lead", "https://example.com/stopped-agent-top", "https://example.com/stopped-agent-bottom"),
        ] {
            let demoSession = try #require(hosts.session(SessionID(host: mac, local: localID)))
            let terminal = try #require(hosts.terminal(for: demoSession.id))
            let controller = UIHostingController(
                rootView: ChatOrAgentPaneHarness(
                    hostID: mac,
                    localID: localID,
                    openURL: { opened.append($0) },
                    onResume: { resumed.append(localID) }
                ).environment(hosts)
            )
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()

            let attachDeadline = ContinuousClock.now + .seconds(3)
            var viewport: GhosttyViewport?
            while ContinuousClock.now < attachDeadline {
                viewport = viewport ?? descendant(GhosttyViewport.self, in: controller.view)
                if viewport?.onTap != nil, terminal.isAttached, viewport?.cellSize != nil, (viewport?.bounds.height ?? 0) > 200 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let mountedViewport = try #require(viewport)
            let cell = try #require(mountedViewport.cellSize)
            let cols = terminal.columns
            let rows = terminal.rows
            let sampleTopInRenderer = mountedViewport.convert(CGPoint(x: cell.width * 6.5, y: cell.height * 1.5), to: mountedViewport.renderer)
            let visibleTopRow = max(0, min(rows - 1, Int(sampleTopInRenderer.y / cell.height)))
            let sampleCenterInRenderer = mountedViewport.convert(CGPoint(x: mountedViewport.bounds.midX, y: mountedViewport.bounds.midY), to: mountedViewport.renderer)
            let centerRow = max(0, min(rows - 1, Int(sampleCenterInRenderer.y / cell.height)))
            let visibleBottomRow = rows - 1
            var lines = Array(repeating: "", count: rows)
            lines[visibleTopRow] = topURL
            lines[centerRow] = "https://example.com/obscured-behind-card"
            lines[visibleBottomRow] = bottomURL
            try snapshot(terminal, text: lines.joined(separator: "\r\n"), columns: cols, rows: rows)
            let renderDeadline = ContinuousClock.now + .seconds(3)
            while mountedViewport.renderer.accessibilityValue?.contains(topURL) != true && ContinuousClock.now < renderDeadline {
                controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(mountedViewport.renderer.accessibilityValue?.contains(topURL) == true)

            // Transition session to stopped so TerminalPane mounts StoppedChatOverlayView over the preserved terminal.
            await connection.status(localID, .stopped)
            let stopDeadline = ContinuousClock.now + .seconds(2)
            while !host.sessionStopped(localID) && ContinuousClock.now < stopDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            #expect(!terminal.canInput)
            if localID == "shortcuts" {
                #expect(host.stoppedChatOverlay(localID) == .card(.enabled))
            } else {
                #expect(host.missionResumeButton("562", session: localID) == .enabled)
            }

            let beforeOpenCount = opened.count
            for (row, expectedURL) in [(visibleTopRow, topURL), (visibleBottomRow, bottomURL)] {
                let pointInRenderer = CGPoint(x: cell.width * 6.5, y: (CGFloat(row) + 0.5) * cell.height)
                let pointInWindow = mountedViewport.renderer.convert(pointInRenderer, to: window)
                #expect(mountedViewport.bounds.contains(window.convert(pointInWindow, to: mountedViewport)))
                let hit: UIView? = window.hitTest(pointInWindow, with: nil)
                #expect(hit === mountedViewport.renderer)
                if let hit, hit.isDescendant(of: mountedViewport) {
                    mountedViewport.handleTap(at: Double(row + 1), point: window.convert(pointInWindow, to: mountedViewport.renderer))
                }
                #expect(opened.last == URL(string: expectedURL)!)
            }
            #expect(Array(opened.dropFirst(beforeOpenCount)) == [URL(string: topURL)!, URL(string: bottomURL)!])

            // Center stopped card hosts its own bounded UIView above GhosttyViewport: intercepts touches over the card/Resume button
            // (never leaking to the obscured link behind the card) while keeping SwiftUI button gesture recognition active on the card.
            let cardCenterWindowPoint = mountedViewport.convert(CGPoint(x: mountedViewport.bounds.midX, y: mountedViewport.bounds.midY), to: window)
            let cardHit: UIView? = window.hitTest(cardCenterWindowPoint, with: nil)
            #expect(cardHit != nil && cardHit !== controller.view && cardHit?.isDescendant(of: mountedViewport) == false)
            if let cardHit {
                #expect(cardHit.bounds.width <= 360.5 && cardHit.bounds.height > 120 && cardHit.bounds.height < mountedViewport.bounds.height * 0.6)
                #expect(cardHit.gestureRecognizers?.contains(where: \.isEnabled) == true)
                if cardHit.isDescendant(of: mountedViewport) {
                    mountedViewport.handleTap(at: 99.0, point: window.convert(cardCenterWindowPoint, to: mountedViewport.renderer))
                }
            }
            #expect(Array(opened.dropFirst(beforeOpenCount)) == [URL(string: topURL)!, URL(string: bottomURL)!])
            #expect(resumed.isEmpty)
        }
    }

    @Test func ghosttyParseBarrierDistinguishesErasedStartupLineFromScrollbackErase() async throws {
        let service = await service()
        service.setTracksStartupActivity(true)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }

        // Blank snapshot leaves lastPaintSeq at 0.
        try snapshot(service, text: "")
        await rig.flush()
        #expect(service.outputActivity.lastPaintSeq == 0)

        // Writing a startup progress line and erasing it with CR + EL 2 leaves Ghostty blank -> lastPaintSeq stays 0.
        output(service, seq: 2, text: "Loading...\r\u{1B}[2K")
        await rig.flush()
        #expect(service.outputActivity.lastOutputSeq == 2)
        #expect(service.outputActivity.lastPaintSeq == 0)

        // Writing visible text followed by ED 3 (erase scrollback only) keeps visible text in Ghostty -> advances lastPaintSeq.
        output(service, seq: 3, text: "Ready prompt\r\n\u{1B}[3J")
        await rig.flush()
        #expect(service.outputActivity.lastPaintSeq == 3)

        // Tearing down startup tracking stops activity tracking for subsequent live output.
        service.setTracksStartupActivity(false)
        output(service, seq: 4, text: "More text\r\n")
        await rig.flush()
        #expect(service.outputActivity == TerminalOutputActivity())
    }

    @Test func ghosttyRendererHandoffConfirmsPrebufferedBlankAndVisiblePaint() async throws {
        let overview = MockData.overview(for: MockData.mac)
        let connection = MockConnection(overview: overview, features: MockConnection.features)
        let account = try await MockAccount([
            .init(id: MockData.mac, name: "MacBook Pro", overview: overview, features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let host = try #require(account.hosts.computer(MockData.mac))
        let grid = TerminalGrid(columns: 40, rows: 10)

        // 1. Pre-surface startup batch containing a line scrolled entirely offscreen leaves Starting up until real visible content arrives.
        let scrolledDest = try await host.start(NewSessionDraft(kind: .terminal, project: "runner"), grid: grid)
        guard case .terminal(let scrolledID) = scrolledDest else {
            Issue.record("Expected terminal destination")
            return
        }
        let scrolledOffBatch = "Startup line\r\n" + String(repeating: "\r\n", count: 14)
        await connection.setTranscript(scrolledID.local, Data(scrolledOffBatch.utf8))
        let scrolledService = host.terminal(scrolledID.local)
        scrolledService.attach(columns: 40, rows: 10)
        await scrolledService.drainCommands()
        // Without a live renderer, flow credit completed normally and Starting has NOT falsely cleared.
        #expect(host.startingOverlay(scrolledID.local) == .terminal)
        #expect(scrolledService.outputActivity.lastOutputSeq > 0)
        #expect(scrolledService.outputActivity.lastPaintSeq == 0)

        // Attach the Ghostty renderer with no intervening output: Ghostty's viewport is blank, so Starting must NOT settle.
        let scrolledRig = GhosttyTestRig(service: scrolledService)
        defer { scrolledRig.close(); scrolledService.detach() }
        await scrolledRig.flush()
        #expect(!TerminalActivityTracker.hasVisibleText(scrolledRig.text))
        #expect(host.startingOverlay(scrolledID.local) == .terminal)
        #expect(scrolledService.tracksStartupActivity)

        // Now real visible output arrives and paints into Ghostty -> Starting settles immediately and tears down tracking.
        let livePush = Task {
            await connection.push(.output(.init(session: scrolledID.local, seq: 2, data: .init(Data("Prompt > ".utf8)))))
        }
        for _ in 0..<200 where scrolledService.output.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await scrolledRig.flush()
        await livePush.value
        #expect(host.startingOverlay(scrolledID.local) == nil)
        #expect(!scrolledService.tracksStartupActivity)

        // 2. Pre-surface visible text stays pending until the renderer attaches, then settles immediately on first replay.
        let visibleDest = try await host.start(NewSessionDraft(kind: .chat, runtime: "claude", project: "runner"), grid: grid)
        guard case .terminal(let visibleID) = visibleDest else {
            Issue.record("Expected terminal destination")
            return
        }
        await connection.setTranscript(visibleID.local, Data("Welcome prompt".utf8))
        let visibleService = host.terminal(visibleID.local)
        visibleService.attach(columns: 40, rows: 10)
        await visibleService.drainCommands()
        #expect(host.startingOverlay(visibleID.local) == .chat)
        #expect(visibleService.outputActivity.lastPaintSeq == 0)

        let visibleRig = GhosttyTestRig(service: visibleService)
        defer { visibleRig.close(); visibleService.detach() }
        await visibleRig.flush()
        #expect(TerminalActivityTracker.hasVisibleText(visibleRig.text))
        #expect(host.startingOverlay(visibleID.local) == nil)
        #expect(!visibleService.tracksStartupActivity)
    }

    @Test func hostedTerminalPaneShowsStartingOverlayVoiceOverAndPrecedenceAcrossScreens() async throws {
        let mac = MockData.mac
        var overview = MockData.overview(for: mac)
        overview.sessions["shortcuts"]?.status = WireValue(.starting)
        overview.sessions["shell"]?.status = WireValue(.starting)
        overview.sessions["562-coder"]?.status = WireValue(.starting)
        overview.sessions["quill-index"]?.status = WireValue(.working)
        overview.sessions["quill-shell"]?.status = WireValue(.starting)

        let connection = MockConnection(overview: overview, features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 760)
        window.windowLevel = .normal - 1
        defer { window.isHidden = true; window.rootViewController = nil }

        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func inspect(in root: UIView) -> (labels: [String], identifiers: [String]) {
            var labels: [String] = []
            var identifiers: [String] = []
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                if let element = node as? NSObject {
                    if let label = element.accessibilityLabel, !label.isEmpty { labels.append(label) }
                    if element.responds(to: idSelector),
                       let id = element.value(forKey: "accessibilityIdentifier") as? String, !id.isEmpty {
                        identifiers.append(id)
                    }
                    if let children = element.accessibilityElements {
                        for child in children { walk(child) }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews { walk(sub) }
                }
            }
            walk(root)
            return (labels, identifiers)
        }
        func mount(_ session: DemoSession, onResume: (() -> Void)? = nil) async throws -> UIHostingController<AnyView> {
            let controller = UIHostingController(rootView: AnyView(
                TerminalPane(session: session, onResume: onResume).environment(store)
            ))
            window.rootViewController = controller
            window.isHidden = false
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            controller.view.layoutIfNeeded()
            return controller
        }

        // Chat session shows Starting chat with session.starting identifier, then clears on working.
        let chatSession = try #require(store.session(.init(host: mac, local: "shortcuts")))
        let chatVC = try await mount(chatSession, onResume: {})
        var snapshot = inspect(in: chatVC.view)
        #expect(snapshot.identifiers.contains("session.starting"))
        #expect(snapshot.labels.contains("Starting chat"))
        #expect(!snapshot.identifiers.contains("chat.resuming"))

        // Archiving supersedes Starting immediately in TerminalPane.
        await connection.hold("archive")
        let archiveTask = Task { await host.actOnChat(.archive, session: "shortcuts") }
        for _ in 0..<200 where !host.archivingChats.contains("shortcuts") { await Task.yield() }
        chatVC.view.setNeedsLayout()
        chatVC.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        snapshot = inspect(in: chatVC.view)
        #expect(snapshot.identifiers.contains("chat.archiving"))
        #expect(!snapshot.identifiers.contains("session.starting"))
        await connection.release(failure: ServiceFailure(code: "failed", message: "Archive refused"))
        _ = await archiveTask.value

        // Transitioning to working clears Starting immediately.
        await connection.status("shortcuts", .working)
        try await Task.sleep(for: .milliseconds(60))
        chatVC.view.layoutIfNeeded()
        snapshot = inspect(in: chatVC.view)
        #expect(!snapshot.identifiers.contains("session.starting"))

        // Stopped + resuming keeps chat.resuming identifier.
        await connection.status("shortcuts", .stopped)
        _ = await host.actOnChat(.resume, session: "shortcuts")
        try await Task.sleep(for: .milliseconds(60))
        chatVC.view.layoutIfNeeded()
        snapshot = inspect(in: chatVC.view)
        #expect(snapshot.identifiers.contains("chat.resuming"))
        #expect(!snapshot.identifiers.contains("session.starting"))

        // Shell session (onResume == nil) shows Starting terminal with session.starting.
        let shellSession = try #require(store.session(.init(host: mac, local: "shell")))
        let shellVC = try await mount(shellSession, onResume: nil)
        snapshot = inspect(in: shellVC.view)
        #expect(snapshot.identifiers.contains("session.starting"))
        #expect(snapshot.labels.contains("Starting terminal"))

        // Mission slot shows Starting chat with session.starting.
        let slotSession = try #require(store.session(.init(host: mac, local: "562-coder")))
        let slotVC = try await mount(slotSession, onResume: {})
        snapshot = inspect(in: slotVC.view)
        #expect(snapshot.identifiers.contains("session.starting"))
        #expect(snapshot.labels.contains("Starting chat"))

        // Split tab: running sibling pane shows no Starting pill; starting shell pane shows Starting terminal.
        let runningSibling = try #require(store.session(.init(host: mac, local: "quill-index")))
        let runningSiblingVC = try await mount(runningSibling, onResume: {})
        #expect(!inspect(in: runningSiblingVC.view).identifiers.contains("session.starting"))

        let startingSplitPane = try #require(store.session(.init(host: mac, local: "quill-shell")))
        let startingSplitVC = try await mount(startingSplitPane, onResume: nil)
        snapshot = inspect(in: startingSplitVC.view)
        #expect(snapshot.identifiers.contains("session.starting"))
        #expect(snapshot.labels.contains("Starting terminal"))
    }

    @Test func makeViewportClearsInputAccessoryAndHoldsCommittedDraftAcrossQueuedSubmissionAndTimeout() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 40, rows: 10, connection: connection)
        #expect(GhosttyTerminalView.Coordinator.defaultCommittedDraftTimeout == .seconds(2))
        #expect(GhosttyTerminalView.Coordinator(service: service).committedDraftTimeout == .seconds(2))
        let rig = GhosttyTestRig(service: service, committedDraftTimeout: .milliseconds(250))
        defer { rig.close() }

        #expect(rig.viewport.renderer.inputAccessoryItems.isEmpty)

        try snapshot(service, text: "prompt> ", columns: 40, rows: 10)
        await rig.flush()

        // Hold a preceding viewport command so the real send stays queued behind it.
        await connection.hold("viewport")
        service.attach(columns: 40, rows: 10)
        let holdDeadline = ContinuousClock.now + .seconds(2)
        while await connection.held == nil && ContinuousClock.now < holdDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connection.held != nil)

        // Commit a candidate through the real send + hold path while viewport is awaiting its reply.
        service.drawDraft?("nihao")
        #expect(rig.viewport.renderer.markedTextRange != nil)
        service.send(Array("你好".utf8), allowed: service.canInput)
        service.holdCommittedDraft?("你好")
        #expect(rig.viewport.renderer.markedTextRange != nil)

        // Output arriving before the input reaches connection.submit must NOT clear the held candidate.
        output(service, seq: 2, text: "[pre]")
        await rig.flush()
        #expect(rig.line(0).contains("[pre]"))
        #expect(rig.viewport.renderer.markedTextRange != nil)

        // Release viewport so the queued input reaches connection.submit; candidate stays visible until post-submit output arrives.
        await connection.release()
        await connection.expectInputs(["你好"], from: service)
        #expect(rig.viewport.renderer.markedTextRange != nil)

        // Output arriving after submission clears the held candidate once Ghostty parses it.
        output(service, seq: 3, text: "你好")
        await rig.flush()
        #expect(rig.viewport.renderer.markedTextRange == nil)
        #expect(rig.line(0).contains("你好"))

        // Without post-submit echo (even if a preceding command stays held), the timeout clears the held draft so it never sticks.
        await connection.hold("viewport")
        service.attach(columns: 40, rows: 10)
        let secondHoldDeadline = ContinuousClock.now + .seconds(2)
        while await connection.held == nil && ContinuousClock.now < secondHoldDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        service.send(Array("静音".utf8), allowed: service.canInput)
        service.holdCommittedDraft?("静音")
        #expect(rig.viewport.renderer.markedTextRange != nil)
        let timeoutDeadline = ContinuousClock.now + .seconds(1)
        while rig.viewport.renderer.markedTextRange != nil && ContinuousClock.now < timeoutDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(rig.viewport.renderer.markedTextRange == nil)
        await connection.release()
        await service.drainCommands()

        // Starting a new active composition cancels the old hold so the earlier echo does not wipe it.
        service.send(Array("第一".utf8), allowed: service.canInput)
        service.holdCommittedDraft?("第一")
        await service.drainCommands()
        #expect(rig.viewport.renderer.markedTextRange != nil)
        service.drawDraft?("ma")
        output(service, seq: 4, text: "第一")
        await rig.flush()
        #expect(rig.viewport.renderer.markedTextRange != nil)
        service.drawDraft?(nil)
        #expect(rig.viewport.renderer.markedTextRange == nil)

        // Hiding the pane or losing control clears any held committed draft immediately.
        service.send(Array("隐藏".utf8), allowed: service.canInput)
        service.holdCommittedDraft?("隐藏")
        #expect(rig.viewport.renderer.markedTextRange != nil)
        rig.coordinator.update(fontSize: 12, visible: false, onGrid: { _ in })
        #expect(rig.viewport.renderer.markedTextRange == nil)
        rig.coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })

        service.send(Array("失控".utf8), allowed: service.canInput)
        service.holdCommittedDraft?("失控")
        #expect(rig.viewport.renderer.markedTextRange != nil)
        service.receive(.resized(.init(session: service.id, seq: 5, cols: 40, rows: 10, controller: .desktop)), applied: AppliedMessage())
        #expect(rig.viewport.renderer.markedTextRange == nil)
    }

    @Test func cjkFallbackConfigurationAndBundledJetBrainsFacesRenderMixedStyles() async throws {
        #expect(GhosttyRuntime.controller.lastConfigurationIssue == nil)
        let renderedFamilies = GhosttyRuntime.controller.renderedConfig
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("font-family = ") }
        #expect(renderedFamilies == [
            "font-family = \(TerminalPreferences.defaultFontFamily)",
            "font-family = \(TerminalFonts.cjkFallbackFamily())",
        ])

        let service = await service(columns: 60, rows: 10)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        let sample = "。「【※〇 骨 次 直 かな 한글 \u{1B}[1m粗体 Bold\u{1B}[0m \u{1B}[3mitalic\u{1B}[0m"
        try snapshot(service, text: sample, columns: 60, rows: 10)
        await rig.flush()
        let line = rig.line(0)
        #expect(line.contains("。「【※〇"))
        #expect(line.contains("骨 次 直"))
        #expect(line.contains("粗体 Bold"))
        #expect(line.contains("italic"))
    }

    @Test func probingNonASCIIAndCJKHyperlinksNeverCrashesOpensOnlyWebURLsAndClearsHover() async throws {
        var opened: [URL] = []
        var hoverDuringOpen: [String?] = []
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 60, rows: 10, connection: connection)
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        rig.coordinator.openURL = { [weak coordinator = rig.coordinator] url in
            hoverDuringOpen.append(coordinator?.hoveredLinkURL)
            opened.append(url)
        }

        let utf8HTTPS = "https://example.com/文档/报告?q=中文"
        let encodedHTTPS = "https://example.com/docs/%E6%8C%87%E5%8D%97?lang=zh"
        let screen = [
            "\u{1B}]8;;file:///tmp/中文目录/日志.txt\u{1B}\\查看日志\u{1B}]8;;\u{1B}\\ 文本",
            "\u{1B}]8;;\(utf8HTTPS)\u{1B}\\中文文档\u{1B}]8;;\u{1B}\\ 结束",
            "\u{1B}]8;;\(encodedHTTPS)\u{1B}\\打开指南\u{1B}]8;;\u{1B}\\ 结束",
            "\u{1B}]8;;cci://workspace/中文/节点\u{1B}\\节点链接\u{1B}]8;;\u{1B}\\ 结束",
            "\u{1B}]8;;cci:7://file:///tmp/工作区/报告.md:12:4\u{1B}\\报告.md\u{1B}]8;;\u{1B}\\",
            "请查看 https://example.com/cjk-space/path 谢谢",
            "查看(https://example.com/cjk-paren)继续",
            "参考：https://example.com/cjk-adjacent这里",
        ].joined(separator: "\r\n")
        try snapshot(service, text: screen, columns: 60, rows: 10)
        await rig.flush()

        let cell = try #require(rig.viewport.cellSize)
        func point(col: Int, row: Int) -> CGPoint {
            CGPoint(x: (CGFloat(col) + 0.5) * cell.width, y: (CGFloat(row) + 0.5) * cell.height)
        }

        // Row 0: non-ASCII file:// OSC 8 must not crash, must not open, and must clear hover.
        #expect(!rig.coordinator.click(at: point(col: 2, row: 0)))
        #expect(opened.isEmpty)
        #expect(rig.coordinator.hoveredLinkURL == nil)

        // Row 1: raw UTF-8 CJK https:// OSC 8 must not crash, opens validated URL, and clears hover.
        let expectedUTF8URL = try #require(GhosttyTerminalView.Coordinator.eligibleWebURL(from: utf8HTTPS))
        #expect(rig.coordinator.click(at: point(col: 2, row: 1)))
        #expect(rig.coordinator.hoveredLinkURL == nil)
        #expect(opened == [expectedUTF8URL])
        #expect(hoverDuringOpen == [nil])

        // Row 2: percent-encoded https:// OSC 8 with CJK label opens cleanly and clears hover.
        let beforeRow2 = opened.count
        #expect(rig.coordinator.click(at: point(col: 2, row: 2)))
        #expect(Array(opened.dropFirst(beforeRow2)) == [URL(string: encodedHTTPS)!])
        #expect(rig.coordinator.hoveredLinkURL == nil)
        #expect(hoverDuringOpen.last == .some(nil))

        // Rows 3 & 4: non-ASCII cci:// and cci:7:// OSC 8 links must not crash, must not open, and clear hover.
        let beforeCCI = opened.count
        #expect(!rig.coordinator.click(at: point(col: 2, row: 3)))
        #expect(rig.coordinator.hoveredLinkURL == nil)
        #expect(!rig.coordinator.click(at: point(col: 2, row: 4)))
        #expect(rig.coordinator.hoveredLinkURL == nil)
        #expect(opened.count == beforeCCI)

        // Rows 5, 6, 7: plain https:// URLs adjacent to CJK text must not crash, open validated web URLs, and clear hover.
        let beforePlainSpace = opened.count
        #expect(rig.coordinator.click(at: point(col: 12, row: 5)))
        #expect(Array(opened.dropFirst(beforePlainSpace)) == [URL(string: "https://example.com/cjk-space/path")!])
        #expect(rig.coordinator.hoveredLinkURL == nil)

        let beforePlainParen = opened.count
        #expect(rig.coordinator.click(at: point(col: 10, row: 6)))
        #expect(Array(opened.dropFirst(beforePlainParen)) == [URL(string: "https://example.com/cjk-paren")!])
        #expect(rig.coordinator.hoveredLinkURL == nil)

        let beforePlainAdjacent = opened.count
        #expect(rig.coordinator.click(at: point(col: 10, row: 7)))
        #expect(rig.coordinator.hoveredLinkURL == nil)
        let adjacentOpened = try #require(opened.dropFirst(beforePlainAdjacent).first)
        #expect(adjacentOpened.scheme == "https")
        #expect(adjacentOpened.host == "example.com")

        // Direct open-URL delegate rejects non-ASCII file:// and cci:// while accepting validated https://.
        let beforeDelegate = opened.count
        rig.coordinator.terminalDidRequestOpenURL("file:///tmp/中文/日志.txt", kind: .osc8)
        rig.coordinator.terminalDidRequestOpenURL("cci://workspace/中文/节点", kind: .osc8)
        #expect(opened.count == beforeDelegate)
        rig.coordinator.terminalDidRequestOpenURL("https://example.com/delegate-ok", kind: .osc8)
        #expect(Array(opened.dropFirst(beforeDelegate)) == [URL(string: "https://example.com/delegate-ok")!])

        await connection.expectInputs([], from: service)
        #expect(service.rendererReplyCount == 0)
    }

    @Test func altScreenDenseHyperlinksGraphemesAndRGBSurviveDesktopPhoneResizesAndScrolling() async throws {
        var opened: [URL] = []
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 120, rows: 32, connection: connection)
        let rig = GhosttyTestRig(service: service, openURL: { opened.append($0) })
        defer { rig.close() }
        #expect(rig.viewport.renderer.configuration.scrollBehavior == .rowAtATime)

        func makeTUIFrame(step: Int, rows: Int) -> String {
            var chunks = ["\u{1B}[?2026h\u{1B}[H\u{1B}[2J"]
            for row in 0 ..< rows {
                let r = (row * 17 + step * 31) % 256
                let g = (row * 37 + step * 13) % 256
                let b = (row * 53 + step * 7) % 256
                let bgR = (255 - r) / 4
                let bgG = (255 - g) / 4
                let bgB = (255 - b) / 4
                let webLink = "\u{1B}]8;id=w\(step)-\(row);https://example.com/step/\(step)/row/\(row)\u{1B}\\web\(row)\u{1B}]8;;\u{1B}\\"
                let fileLink = "\u{1B}]8;id=f\(step)-\(row);file:///tmp/工作区/文件\(row).swift\u{1B}\\文件\(row)\u{1B}]8;;\u{1B}\\"
                let cciLink = "\u{1B}]8;id=c\(step)-\(row);cci://node/步骤\(step)/行\(row)\u{1B}\\节\(row)\u{1B}]8;;\u{1B}\\"
                let graphemes = "👩‍💻👨‍👩‍👧‍👦👍🏽🇯🇵 e\u{0301} a\u{0308}\u{0323} 中文状态"
                chunks.append("\u{1B}[\(row + 1);1H\u{1B}[38;2;\(r);\(g);\(b);48;2;\(bgR);\(bgG);\(bgB)mR\(step)-\(row) \(webLink) \(fileLink) \(cciLink) \(graphemes)\u{1B}[0m")
            }
            chunks.append("\u{1B}[?2026l")
            return chunks.joined()
        }

        let primaryHistory = (1 ... 40).map { "primary-history-\($0)" }.joined(separator: "\r\n")
        try snapshot(
            service,
            text: primaryHistory + "\r\n\u{1B}[?1049h\u{1B}[?1002h\u{1B}[?1006h" + makeTUIFrame(step: 0, rows: 32),
            columns: 120,
            rows: 32
        )
        await rig.flush()
        #expect(rig.coordinator.stream.inputModes.altScreen)
        #expect(rig.coordinator.state.isMouseCaptured)

        var seq: UInt64 = 2
        let transitions: [(cols: Int, rows: Int, width: CGFloat, height: CGFloat)] = [
            (48, 24, 390, 520),
            (132, 38, 1080, 760),
            (40, 18, 320, 380),
            (96, 28, 820, 620),
            (44, 22, 375, 480),
        ]
        for (index, target) in transitions.enumerated() {
            rig.viewport.frame.size = CGSize(width: target.width, height: target.height)
            rig.viewport.setNeedsLayout()
            rig.viewport.layoutIfNeeded()
            service.receive(
                .resized(.init(session: service.id, seq: seq, cols: UInt16(target.cols), rows: UInt16(target.rows), controller: .you)),
                applied: AppliedMessage()
            )
            seq += 1
            output(service, seq: seq, text: makeTUIFrame(step: index + 1, rows: target.rows))
            seq += 1
            await rig.flush()

            rig.coordinator.scroll(lines: 3, at: CGPoint(x: 24, y: 24))
            rig.coordinator.scroll(lines: -2, at: CGPoint(x: 24, y: 24))

            let cell = try #require(rig.viewport.cellSize)
            _ = rig.coordinator.click(at: CGPoint(x: cell.width * 7.5, y: cell.height * 0.5))
            #expect(rig.coordinator.hoveredLinkURL == nil)
        }

        let finalText = rig.text
        let lastStep = transitions.count
        let lastRows = transitions.last!.rows
        #expect(finalText.contains("R\(lastStep)-"))
        #expect(finalText.contains("R\(lastStep)-\(lastRows - 1)"))
        #expect(finalText.contains("中文状态"))
        #expect(finalText.contains("👩‍💻"))

        // Exit alt screen, verify primary history scrollback survives and can scroll without hang.
        output(service, seq: seq, text: "\u{1B}[?1002l\u{1B}[?1049l\r\nback-to-primary")
        await rig.flush()
        await rig.waitForScrollback()
        #expect(!rig.coordinator.stream.inputModes.altScreen)
        #expect(rig.text.contains("back-to-primary"))

        let bottomText = rig.text
        let document = rig.viewport.documentView
        rig.viewport.scrollViewWillBeginDragging(document)
        document.contentOffset.y = 0
        rig.viewport.scrollViewDidEndDragging(document, willDecelerate: false)
        await rig.waitForTextChange(from: bottomText)
        #expect(rig.text.contains("primary-history-1"))
        #expect(service.rendererReplyCount == 0)
    }

    @Test func zeroCellResizeMetricsLeaveCellSizeSafeAndDoNotTrapOnTapOrScroll() async throws {
        let connection = MockConnection(scripted: true)
        let service = await service(columns: 40, rows: 10, connection: connection)

        // 1. Before any valid resize, zero cell metrics leave cellSize nil and tap/scroll/layout do not trap.
        let unattachedCoordinator = GhosttyTerminalView.Coordinator(service: service)
        let unattachedViewport = unattachedCoordinator.makeViewport(fontSize: 12)
        defer { unattachedCoordinator.close() }
        for invalid in [
            TerminalGridMetrics(columns: 40, rows: 10, widthPixels: 0, heightPixels: 0, cellWidthPixels: 0, cellHeightPixels: 0),
            TerminalGridMetrics(columns: 40, rows: 10, widthPixels: 320, heightPixels: 240, cellWidthPixels: 0, cellHeightPixels: 24),
            TerminalGridMetrics(columns: 40, rows: 10, widthPixels: 320, heightPixels: 240, cellWidthPixels: 16, cellHeightPixels: 0),
        ] {
            unattachedCoordinator.terminalDidResize(invalid)
            #expect(unattachedViewport.cellSize == nil)
        }
        unattachedViewport.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        unattachedViewport.layoutIfNeeded()
        #expect(!unattachedCoordinator.click(at: CGPoint(x: 20, y: 20)))
        unattachedCoordinator.scroll(lines: 2, at: CGPoint(x: 20, y: 20))

        // 2. After a valid surface attaches under mouse capture, zero cell metrics preserve valid cellSize.
        let rig = GhosttyTestRig(service: service)
        defer { rig.close() }
        try snapshot(service, text: "\u{1B}[?1000h\u{1B}[?1006hMouse ready", columns: 40, rows: 10)
        await rig.flush()
        let validCell = try #require(rig.viewport.cellSize)
        #expect(validCell.width > 0 && validCell.height > 0)

        for invalid in [
            TerminalGridMetrics(columns: 40, rows: 10, widthPixels: 0, heightPixels: 0, cellWidthPixels: 0, cellHeightPixels: 0),
            TerminalGridMetrics(columns: 40, rows: 10, widthPixels: 320, heightPixels: 240, cellWidthPixels: 0, cellHeightPixels: 24),
            TerminalGridMetrics(columns: 40, rows: 10, widthPixels: 320, heightPixels: 240, cellWidthPixels: 16, cellHeightPixels: 0),
        ] {
            rig.coordinator.terminalDidResize(invalid)
            #expect(rig.viewport.cellSize == validCell)
        }
        #expect(rig.coordinator.click(at: CGPoint(x: validCell.width * 1.5, y: validCell.height * 0.5)))
        let expectedClick = ["\u{1B}[<0;2;1M\u{1B}[<0;2;1m"]
        await connection.expectInputs(expectedClick, from: service)

        // 3. Even if cellSize is externally zeroed, cell(at:) / scroll / layout guard positive dimensions without trapping.
        for badCell in [CGSize.zero, CGSize(width: 0, height: 16), CGSize(width: 8, height: 0)] {
            rig.viewport.cellSize = badCell
            _ = rig.coordinator.click(at: CGPoint(x: 16, y: 16))
            rig.coordinator.scroll(lines: 2, at: CGPoint(x: 16, y: 16))
            await connection.expectInputs(expectedClick, from: service)
            rig.viewport.setNeedsLayout()
            rig.viewport.layoutIfNeeded()
        }

        // 4. Grid probe and scroll document also reject zero cell metrics / zero scale without trapping.
        let probeCoordinator = GhosttyGridProbe.Coordinator()
        probeCoordinator.size = CGSize(width: 320, height: 400)
        var probeGrids: [TerminalGrid] = []
        probeCoordinator.onGrid = { probeGrids.append($0) }
        probeCoordinator.terminalDidResize(.init(columns: 40, rows: 10, widthPixels: 0, heightPixels: 0, cellWidthPixels: 0, cellHeightPixels: 0))
        probeCoordinator.terminalDidResize(.init(columns: 40, rows: 10, widthPixels: 320, heightPixels: 240, cellWidthPixels: 0, cellHeightPixels: 24))
        probeCoordinator.terminalDidResize(.init(columns: 40, rows: 10, widthPixels: 320, heightPixels: 240, cellWidthPixels: 16, cellHeightPixels: 0))
        #expect(probeCoordinator.cellSize == nil)
        probeCoordinator.cellSize = CGSize(width: 16, height: 32)
        probeCoordinator.publish(scale: 0)
        try await Task.sleep(for: .milliseconds(30))
        #expect(probeGrids.isEmpty)

        let zeroDoc = TerminalScrollDocument(scrollbar: .init(total: 50, offset: 10, len: 10), rowHeight: 0, viewportHeight: 200)
        #expect(zeroDoc.row(at: 100) == 0)
        #expect(TerminalGrid(size: CGSize(width: 320, height: 400), cellSize: .zero) == TerminalGrid(columns: 20, rows: 8))
    }

    @Test func viewportInsetsRendererMarginsAndMatchesGridProbe() async throws {
        let renderer = GhosttyRuntime.state().makePlatformView!() as! DisplayTerminalView
        renderer.contentScaleFactor = 2
        let view = GhosttyViewport(renderer: renderer)
        let viewportSize = CGSize(width: 324, height: 408)
        let cell = CGSize(width: 8, height: 16)
        let expectedInset = GhosttyViewport.insetSize(for: viewportSize)
        #expect(expectedInset == CGSize(width: 308, height: 400))
        let expectedGrid = TerminalGrid(size: expectedInset, cellSize: cell)
        #expect(expectedGrid == TerminalGrid(columns: 38, rows: 25))

        var reportedGrids: [TerminalGrid] = []
        view.onGrid = { reportedGrids.append($0) }
        view.frame = CGRect(origin: .zero, size: viewportSize)
        view.cellSize = cell
        view.setGrid(columns: expectedGrid.columns, rows: expectedGrid.rows)
        view.layoutIfNeeded()
        defer { view.stopScrolling() }

        try await Task.sleep(for: .milliseconds(30))
        #expect(reportedGrids.last == expectedGrid)

        // Fitted grid keeps >= contentInsets on all four sides and centers leftover horizontal slack.
        let fittedFrame = renderer.frame
        #expect(fittedFrame.minX >= GhosttyViewport.contentInsets.left)
        #expect(viewportSize.width - fittedFrame.maxX >= GhosttyViewport.contentInsets.right - 0.5)
        #expect(abs(fittedFrame.minX - (viewportSize.width - fittedFrame.maxX)) <= 1.0)
        #expect(fittedFrame.minY >= GhosttyViewport.contentInsets.top - 0.5)
        #expect(abs((viewportSize.height - fittedFrame.maxY) - GhosttyViewport.contentInsets.bottom) < 0.01)

        // Wider passive desktop grid stays anchored at the leading inset rather than shifting negative.
        view.setGrid(columns: 120, rows: 40)
        view.layoutIfNeeded()
        #expect(renderer.frame.minX == GhosttyViewport.contentInsets.left)
        #expect(abs((viewportSize.height - renderer.frame.maxY) - GhosttyViewport.contentInsets.bottom) < 0.01)

        // GhosttyGridProbe computes the exact same inset grid as GhosttyViewport.
        let probe = GhosttyGridProbe.Coordinator()
        probe.size = viewportSize
        probe.cellSize = CGSize(width: cell.width * 2, height: cell.height * 2)
        var probeGrids: [TerminalGrid] = []
        probe.onGrid = { probeGrids.append($0) }
        probe.publish(scale: 2)
        try await Task.sleep(for: .milliseconds(30))
        #expect(probeGrids.last == expectedGrid)
    }

    private func service(columns: Int = 40, rows: Int = 10, id: String = "s", connection: (any CompanionConnection)? = nil) async -> TerminalSession {
        let service = TerminalSession(id: id, connection: connection ?? MockConnection(scripted: true))
        service.connectionChanged(.connected); service.attach(columns: columns, rows: rows)
        await service.drainCommands()
        return service
    }
    private func snapshot(_ service: TerminalSession, text: String, columns: Int = 40, rows: Int = 10, receipt: AppliedMessage = AppliedMessage()) throws {
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Missing snapshot"); return }
        snapshot.session = service.id; snapshot.seq = 1; snapshot.cols = UInt16(columns); snapshot.rows = UInt16(rows)
        snapshot.more = false; snapshot.precedingChar = nil; snapshot.unfinishedLen = 0
        snapshot.data = .init(Data(text.utf8))
        service.receive(.snapshot(snapshot), applied: receipt)
        service.receive(.resized(.init(session: service.id, seq: 1, cols: UInt16(columns), rows: UInt16(rows), controller: .you)), applied: AppliedMessage())
    }
    private func output(_ service: TerminalSession, seq: UInt64, text: String) {
        service.receive(.output(.init(session: service.id, seq: seq, data: .init(Data(text.utf8)))), applied: AppliedMessage())
    }
}

@MainActor private struct ChatOrAgentPaneHarness: View {
    @Environment(Hosts.self) private var store
    let hostID: HostID
    let localID: String
    let openURL: @MainActor (URL) -> Void
    let onResume: () -> Void

    var body: some View {
        if let session = store.session(SessionID(host: hostID, local: localID)) {
            TerminalPane(session: session, openURL: openURL, onResume: onResume)
        }
    }
}

@MainActor private final class GhosttyTestRig {
    let coordinator: GhosttyTerminalView.Coordinator
    let viewport: GhosttyViewport
    private let service: TerminalSession
    private let window: UIWindow
    init(
        service: TerminalSession,
        attachToScene: Bool = false,
        openURL: @escaping @MainActor (URL) -> Void = { _ in },
        wait: @escaping @Sendable (InMemoryTerminalSession) -> Bool = { $0.waitForPendingOutput() },
        committedDraftTimeout: Duration = GhosttyTerminalView.Coordinator.defaultCommittedDraftTimeout
    ) {
        self.service = service
        if attachToScene, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let sceneWindow = UIWindow(windowScene: scene)
            sceneWindow.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
            window = sceneWindow
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        }
        coordinator = GhosttyTerminalView.Coordinator(
            service: service,
            openURL: openURL,
            waitForOutput: wait,
            committedDraftTimeout: committedDraftTimeout
        )
        viewport = coordinator.makeViewport(fontSize: 12)
        viewport.frame = window.bounds
        let controller = UIViewController()
        window.rootViewController = controller
        controller.view.addSubview(viewport)
        coordinator.update(fontSize: 12, visible: true, onGrid: { _ in })
        if attachToScene {
            window.makeKeyAndVisible()
        } else {
            window.isHidden = false
        }
        viewport.setNeedsLayout(); viewport.layoutIfNeeded()
    }
    var text: String { coordinator.session.readViewportText() ?? "" }
    func line(_ row: Int) -> String { text.components(separatedBy: "\n")[row].trimmingCharacters(in: .whitespaces) }
    func flush() async {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            coordinator.applyOutput()
            try? await Task.sleep(for: .milliseconds(10))
            if service.output.isEmpty, coordinator.revision == service.revision, coordinator.session.readViewportText() != nil { break }
        } while ContinuousClock.now < deadline
        #expect(service.output.isEmpty, "Renderer did not acknowledge pending output")
    }
    func waitForScrollback() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while viewport.documentView.contentOffset.y <= 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewport.documentView.contentOffset.y > 0, "Scrollbar did not report scrollback")
    }
    func waitForTextChange(from previous: String) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while text == previous && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(text != previous, "Viewport did not scroll")
    }
    func detachFromWindow() {
        viewport.removeFromSuperview()
    }
    func attachToWindow() {
        guard let root = window.rootViewController else { return }
        viewport.frame = window.bounds
        root.view.addSubview(viewport)
        viewport.setNeedsLayout(); viewport.layoutIfNeeded()
    }
    func close() {
        coordinator.close()
        viewport.removeFromSuperview()
        window.isHidden = true
        window.rootViewController = nil
    }
}

private final class ParseGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = 0
    private var permitted = 0
    private var released = false
    var started: Bool { count > 0 }
    var count: Int { condition.lock(); defer { condition.unlock() }; return entered }
    func enter() {
        condition.lock(); defer { condition.unlock() }
        let ticket = entered
        entered += 1
        while !released && permitted <= ticket { condition.wait() }
    }
    func releaseNext() { condition.lock(); permitted += 1; condition.broadcast(); condition.unlock() }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}

private final class ObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return triggered }
    func set() { lock.lock(); triggered = true; lock.unlock() }
}

// The test advances the host clock at each input frame, independently of the reply deadline.
private actor ScrollReplyConnection: CompanionConnection {
    private let delay: Int
    private var now = 0
    private var pending: [(due: Int, reply: AsyncStream<Void>.Continuation)] = []
    private(set) var inputs: [(time: Int, bytes: [UInt8])] = []
    private(set) var peakOutstanding = 0

    init(delay: Int) { self.delay = delay }
    func advance(to time: Int) {
        now = time
        while let first = pending.first, first.due <= time {
            pending.removeFirst().reply.finish()
        }
    }
    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {}
    func stop(detaching: [String]) { advance(to: .max) }
    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue { try await submit(make).value }
    func submit(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        guard case .input(let request) = make(UInt64(inputs.count + 1)) else { return Task { .null } }
        inputs.append((now, Array(request.data.data)))
        let (stream, reply) = AsyncStream<Void>.makeStream()
        pending.append((now + delay, reply))
        peakOutstanding = max(peakOutstanding, pending.count)
        return Task {
            for await _ in stream {}
            return .null
        }
    }
}
