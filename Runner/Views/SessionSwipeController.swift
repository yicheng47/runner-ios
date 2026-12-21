import SwiftUI
import UIKit

enum SwipeEdge: Equatable, Sendable {
    case leading
    case trailing
}

struct SwipeActionIdentity: Equatable, Hashable, Sendable {
    let action: SidebarAction
    let label: String
}

struct SwipeRowTarget: Equatable, Sendable {
    let rowID: String
    let frame: CGRect
    let leadingWidth: CGFloat
    let trailingWidth: CGFloat
    let leadingActions: [SwipeActionIdentity]
    let trailingActions: [SwipeActionIdentity]

    init(
        rowID: String,
        frame: CGRect,
        leadingWidth: CGFloat,
        trailingWidth: CGFloat,
        leadingActions: [SwipeActionIdentity] = [],
        trailingActions: [SwipeActionIdentity] = []
    ) {
        self.rowID = rowID
        self.frame = frame
        self.leadingWidth = leadingWidth
        self.trailingWidth = trailingWidth
        self.leadingActions = leadingActions
        self.trailingActions = trailingActions
    }

    func width(for edge: SwipeEdge) -> CGFloat {
        switch edge {
        case .leading: leadingWidth
        case .trailing: trailingWidth
        }
    }

    func actions(for edge: SwipeEdge) -> [SwipeActionIdentity] {
        switch edge {
        case .leading: leadingActions
        case .trailing: trailingActions
        }
    }
}

@MainActor
@Observable
final class SessionSwipeController {
    struct Callbacks {
        var isInteractionBlocked: () -> Bool = { false }
        var isReduceMotion: () -> Bool = { false }
        var isRightToLeft: (() -> Bool)? = nil
        var onResolveRow: (CGPoint) -> SwipeRowTarget? = { _ in nil }
        var onRowFrames: () -> [String: CGRect] = { [:] }
        var onAbortTouch: () -> Void = {}
    }

    static let actionGap: CGFloat = 4
    static let singleActionWidth: CGFloat = 78
    static let closeActionWidth: CGFloat = 86
    static let multiActionWidth: CGFloat = 74

    private(set) var activeRowID: String?
    private(set) var openEdge: SwipeEdge?
    /// Semantic horizontal offset: positive reveals `.leading`, negative reveals `.trailing` (mirrored visually in RTL).
    private(set) var offset: CGFloat = 0
    private(set) var isDragging = false
    private(set) var confirmingRowID: String?

    @ObservationIgnored private var openWidth: CGFloat = 0
    @ObservationIgnored private var openActions: [SwipeActionIdentity] = []
    @ObservationIgnored private var dragTarget: SwipeRowTarget?
    @ObservationIgnored private var dragBaseOffset: CGFloat = 0
    @ObservationIgnored private var tapSuppressed = false
    @ObservationIgnored private var unlockTapTask: Task<Void, Never>?
    @ObservationIgnored private let tapUnlockDelay: Duration
    @ObservationIgnored var callbacks = Callbacks()

    init(tapUnlockDelay: Duration = .milliseconds(80)) {
        self.tapUnlockDelay = tapUnlockDelay
    }

    var openRowID: String? { openEdge != nil ? activeRowID : nil }
    var hasOpenSwipe: Bool { openRowID != nil }
    var isConfirmationPresented: Bool { confirmingRowID != nil }

    static func semanticDelta(_ physicalDelta: CGFloat, isRTL: Bool) -> CGFloat {
        isRTL ? -physicalDelta : physicalDelta
    }

    static func visualOffset(for semanticOffset: CGFloat, isRTL: Bool) -> CGFloat {
        isRTL ? -semanticOffset : semanticOffset
    }

    /// Returns the signed semantic horizontal axis magnitude when a pan is predominantly horizontal, or `nil` for vertical scroll.
    static func horizontalDirection(translation: CGPoint, velocity: CGPoint, isRTL: Bool = false) -> CGFloat? {
        let useVelocity = hypot(velocity.x, velocity.y) >= 20
        let dx = useVelocity ? velocity.x : translation.x
        let dy = useVelocity ? velocity.y : translation.y
        guard abs(dx) > 0, abs(dx) > abs(dy) * 1.1 else { return nil }
        return semanticDelta(dx, isRTL: isRTL)
    }

    static func actionWidth(for action: SidebarAction, count: Int) -> CGFloat {
        if count <= 1 {
            return action == .close ? closeActionWidth : singleActionWidth
        }
        return multiActionWidth
    }

    static func trayWidth(for actions: [SidebarAction], maxRowWidth: CGFloat? = nil) -> CGFloat {
        guard !actions.isEmpty else { return 0 }
        let buttonsWidth = actions.reduce(CGFloat.zero) { $0 + actionWidth(for: $1, count: actions.count) }
        let gaps = actionGap * CGFloat(actions.count)
        let raw = buttonsWidth + gaps
        if let maxRowWidth, maxRowWidth > 0 {
            return min(raw, max(120, maxRowWidth * 0.68))
        }
        return raw
    }

    static func rubberBand(_ excess: CGFloat, limit: CGFloat = 48) -> CGFloat {
        guard excess > 0, limit > 0 else { return 0 }
        return (excess * limit) / (excess + limit * 2)
    }

    static func draggedOffset(
        raw: CGFloat,
        baseOffset: CGFloat,
        leadingWidth: CGFloat,
        trailingWidth: CGFloat
    ) -> CGFloat {
        // Keep closing drags from overshooting across zero into the opposite edge's actions.
        if baseOffset < 0, raw > 0 { return 0 }
        if baseOffset > 0, raw < 0 { return 0 }

        if raw > 0 {
            guard leadingWidth > 0 else { return 0 }
            if raw <= leadingWidth { return raw }
            return leadingWidth + rubberBand(raw - leadingWidth)
        } else if raw < 0 {
            guard trailingWidth > 0 else { return 0 }
            let magnitude = -raw
            if magnitude <= trailingWidth { return raw }
            return -(trailingWidth + rubberBand(magnitude - trailingWidth))
        }
        return 0
    }

    static func settledEdge(
        offset: CGFloat,
        baseOffset: CGFloat,
        velocityX: CGFloat,
        leadingWidth: CGFloat,
        trailingWidth: CGFloat
    ) -> SwipeEdge? {
        if baseOffset < 0 {
            if velocityX > 250 { return nil }
            if velocityX < -250, trailingWidth > 0 { return .trailing }
            return (trailingWidth > 0 && offset <= -trailingWidth * 0.65) ? .trailing : nil
        }
        if baseOffset > 0 {
            if velocityX < -250 { return nil }
            if velocityX > 250, leadingWidth > 0 { return .leading }
            return (leadingWidth > 0 && offset >= leadingWidth * 0.65) ? .leading : nil
        }
        if offset < 0 {
            if velocityX > 250 { return nil }
            if velocityX < -320, trailingWidth > 0, offset < -12 { return .trailing }
            return (trailingWidth > 0 && offset <= -min(trailingWidth * 0.4, 44)) ? .trailing : nil
        }
        if offset > 0 {
            if velocityX < -250 { return nil }
            if velocityX > 320, leadingWidth > 0, offset > 12 { return .leading }
            return (leadingWidth > 0 && offset >= min(leadingWidth * 0.4, 40)) ? .leading : nil
        }
        return nil
    }

    /// Filters registered row frames by geometry first, then invokes `resolve` only on intersecting candidates.
    static func resolveHitTarget<Target>(
        at point: CGPoint,
        listFrame: CGRect,
        rowFrames: [String: CGRect],
        resolve: (String, CGRect) -> Target?
    ) -> Target? {
        if !listFrame.isEmpty, !listFrame.contains(point) { return nil }
        var candidates: [(rowID: String, frame: CGRect, distance: CGFloat)] = []
        for (rowID, rawFrame) in rowFrames where !rawFrame.isEmpty {
            let visible = listFrame.isEmpty ? rawFrame : rawFrame.intersection(listFrame)
            guard !visible.isNull else { continue }
            let hitX = listFrame.isEmpty ? (point.x >= visible.minX && point.x <= visible.maxX) : true
            let hitY = point.y >= visible.minY && point.y <= visible.maxY
            guard hitX && hitY else { continue }
            candidates.append((rowID, rawFrame, abs(rawFrame.midY - point.y)))
        }
        candidates.sort { $0.distance < $1.distance }
        for candidate in candidates {
            if let resolved = resolve(candidate.rowID, candidate.frame) {
                return resolved
            }
        }
        return nil
    }

    func offset(for rowID: String) -> CGFloat {
        guard activeRowID == rowID else { return 0 }
        return offset
    }

    func isOpen(_ rowID: String) -> Bool {
        openEdge != nil && activeRowID == rowID
    }

    /// Returns `false` when this row is currently active/dragging and live actions no longer match what it opened with.
    func displaysActions(_ actions: [SwipeActionIdentity], for rowID: String, on edge: SwipeEdge) -> Bool {
        guard activeRowID == rowID else { return true }
        if isDragging {
            guard let target = dragTarget, target.rowID == rowID else { return false }
            return target.actions(for: edge) == actions
        }
        guard openEdge == edge else { return false }
        return openActions == actions
    }

    func allowsAction(_ identity: SwipeActionIdentity, for rowID: String, on edge: SwipeEdge) -> Bool {
        activeRowID == rowID && openEdge == edge && !isDragging && openActions.contains(identity)
    }

    func openActionRect(rowFrames: [String: CGRect], isRTL: Bool = false) -> CGRect? {
        guard let rowID = openRowID,
              let edge = openEdge,
              let rowFrame = rowFrames[rowID],
              !rowFrame.isEmpty,
              openWidth > 0
        else { return nil }
        let width = min(openWidth, rowFrame.width)
        let onRightEdge = (edge == .trailing) != isRTL
        if onRightEdge {
            return CGRect(x: rowFrame.maxX - width, y: rowFrame.minY, width: width, height: rowFrame.height)
        }
        return CGRect(x: rowFrame.minX, y: rowFrame.minY, width: width, height: rowFrame.height)
    }

    func isPointInOpenActionTray(_ point: CGPoint, rowFrames: [String: CGRect], isRTL: Bool = false) -> Bool {
        openActionRect(rowFrames: rowFrames, isRTL: isRTL)?.contains(point) == true
    }

    func beginDrag(target: SwipeRowTarget, animated: Bool = true) {
        guard !isConfirmationPresented else { return }
        if activeRowID == target.rowID {
            if let edge = openEdge, target.actions(for: edge) != openActions {
                close(animated: false, force: true)
                callbacks.onAbortTouch()
                return
            }
            dragTarget = target
            dragBaseOffset = offset
            isDragging = true
            return
        }
        let hadOtherOpen = activeRowID != nil && offset != 0
        let switchActive = {
            self.activeRowID = target.rowID
            self.openEdge = nil
            self.openWidth = 0
            self.openActions = []
            self.offset = 0
        }
        if hadOtherOpen && animated {
            withAnimation(.snappy(duration: 0.24, extraBounce: 0), switchActive)
        } else {
            switchActive()
        }
        dragTarget = target
        dragBaseOffset = 0
        isDragging = true
    }

    func updateDrag(translationX: CGFloat, isRTL: Bool = false) {
        guard isDragging, let target = dragTarget, activeRowID == target.rowID else { return }
        let raw = dragBaseOffset + Self.semanticDelta(translationX, isRTL: isRTL)
        offset = Self.draggedOffset(
            raw: raw,
            baseOffset: dragBaseOffset,
            leadingWidth: target.leadingWidth,
            trailingWidth: target.trailingWidth
        )
    }

    func endDrag(velocityX: CGFloat, isRTL: Bool = false, animated: Bool = true) {
        guard isDragging, let target = dragTarget, activeRowID == target.rowID else {
            cancelDrag(animated: animated)
            return
        }
        let semanticVelocity = Self.semanticDelta(velocityX, isRTL: isRTL)
        let nextEdge = Self.settledEdge(
            offset: offset,
            baseOffset: dragBaseOffset,
            velocityX: semanticVelocity,
            leadingWidth: target.leadingWidth,
            trailingWidth: target.trailingWidth
        )
        isDragging = false
        dragTarget = nil
        dragBaseOffset = 0
        let settle = {
            if let nextEdge {
                let width = target.width(for: nextEdge)
                self.activeRowID = target.rowID
                self.openEdge = nextEdge
                self.openWidth = width
                self.openActions = target.actions(for: nextEdge)
                self.offset = nextEdge == .leading ? width : -width
            } else {
                self.activeRowID = nil
                self.openEdge = nil
                self.openWidth = 0
                self.openActions = []
                self.offset = 0
            }
        }
        if animated {
            withAnimation(.snappy(duration: 0.25, extraBounce: 0), settle)
        } else {
            settle()
        }
    }

    func cancelDrag(animated: Bool = true) {
        guard isDragging else { return }
        isDragging = false
        dragTarget = nil
        dragBaseOffset = 0
        guard confirmingRowID == nil else { return }
        clearOpenState(animated: animated)
    }

    func beginConfirmation(for rowID: String) {
        guard activeRowID == rowID, openEdge != nil else { return }
        isDragging = false
        dragTarget = nil
        dragBaseOffset = 0
        confirmingRowID = rowID
    }

    /// Releases the confirmation hold when the dialog is cancelled or dismissed via backdrop, leaving the row open.
    func dismissConfirmation(for rowID: String? = nil) {
        guard let current = confirmingRowID else { return }
        if let rowID, rowID != current { return }
        confirmingRowID = nil
    }

    /// Closes the swiped row after the user confirms the dialog action (safe regardless of SwiftUI binding/action ordering).
    func completeConfirmation(for rowID: String, animated: Bool = true) {
        if confirmingRowID == rowID {
            confirmingRowID = nil
        }
        if activeRowID == rowID {
            clearOpenState(animated: animated)
        }
    }

    func close(animated: Bool = true, force: Bool = false) {
        if !force, isConfirmationPresented { return }
        let wasDragging = isDragging
        isDragging = false
        dragTarget = nil
        dragBaseOffset = 0
        if force {
            confirmingRowID = nil
        }
        if wasDragging {
            callbacks.onAbortTouch()
        }
        guard activeRowID != nil || openEdge != nil || offset != 0 else { return }
        clearOpenState(animated: animated)
    }

    func dismissFromOutsideTap(animated: Bool = true) {
        guard hasOpenSwipe, !isConfirmationPresented, !isDragging else { return }
        suppressTapForCurrentEvent()
        clearOpenState(animated: animated)
    }

    /// Consumes a row/control tap while a swipe is open (or just dismissed in the same touch event).
    func consumeTapToClose(animated: Bool = true) -> Bool {
        if tapSuppressed {
            return true
        }
        guard hasOpenSwipe, !isConfirmationPresented, !isDragging else { return false }
        suppressTapForCurrentEvent()
        clearOpenState(animated: animated)
        return true
    }

    func handleRowDisappeared(_ rowID: String) {
        guard activeRowID == rowID else { return }
        close(animated: false, force: true)
    }

    func reconcile(
        connected: Bool,
        animated: Bool = true,
        resolve: (String) -> SwipeRowTarget?
    ) {
        guard connected else {
            close(animated: false, force: true)
            return
        }
        guard let rowID = activeRowID else { return }
        guard let target = resolve(rowID) else {
            close(animated: animated && !isDragging, force: true)
            return
        }
        if isDragging {
            if let previous = dragTarget {
                let changed = (offset > 0 && target.leadingActions != previous.leadingActions)
                    || (offset < 0 && target.trailingActions != previous.trailingActions)
                    || (offset == 0 && (target.leadingActions != previous.leadingActions || target.trailingActions != previous.trailingActions))
                if changed {
                    close(animated: false, force: true)
                    return
                }
            }
            dragTarget = target
            if (offset > 0 && target.leadingWidth <= 0) || (offset < 0 && target.trailingWidth <= 0) {
                close(animated: false, force: true)
            }
            return
        }
        guard let edge = openEdge else { return }
        let nextActions = target.actions(for: edge)
        let nextWidth = target.width(for: edge)
        guard nextWidth > 0, nextActions == openActions else {
            // Invalidate an action-mismatched tray without animation so a replacement action never renders or receives a tap while closing.
            close(animated: false, force: true)
            return
        }
        if abs(nextWidth - openWidth) > 0.5 {
            let update = {
                self.openWidth = nextWidth
                self.offset = edge == .leading ? nextWidth : -nextWidth
            }
            if animated {
                withAnimation(.snappy(duration: 0.2, extraBounce: 0), update)
            } else {
                update()
            }
        }
    }

    func clearCallbacks() {
        callbacks = Callbacks()
    }

    func teardown() {
        unlockTapTask?.cancel()
        unlockTapTask = nil
        tapSuppressed = false
        close(animated: false, force: true)
    }

    private func clearOpenState(animated: Bool) {
        let reset = {
            self.activeRowID = nil
            self.openEdge = nil
            self.openWidth = 0
            self.openActions = []
            self.offset = 0
        }
        if animated {
            withAnimation(.snappy(duration: 0.24, extraBounce: 0), reset)
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, reset)
        }
    }

    private func suppressTapForCurrentEvent() {
        unlockTapTask?.cancel()
        tapSuppressed = true
        let delay = tapUnlockDelay
        unlockTapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.tapSuppressed = false
            self?.unlockTapTask = nil
        }
    }
}

// Attaches horizontal swipe and outside-tap dismissal recognizers to SessionsView's container above List
// so UICollectionView never enters swipe-editing mode and confirmation dialogs cannot trigger the #22 crash.
struct SessionSwipeBridge: UIViewRepresentable {
    let controller: SessionSwipeController
    var configure: () -> Void

    @MainActor
    final class BridgeView: UIView {
        var onHierarchyUpdate: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onHierarchyUpdate?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onHierarchyUpdate?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let controller: SessionSwipeController
        let panRecognizer = UIPanGestureRecognizer()
        let dismissTapRecognizer = UITapGestureRecognizer()
        let outsideChromeTapRecognizer = UITapGestureRecognizer()
        private(set) weak var attachedView: UIView?
        private(set) weak var scrollView: UIScrollView?
        private weak var observedScrollPan: UIPanGestureRecognizer?
        private var pendingTarget: SwipeRowTarget?
        private var suppressNextCancel = false

        init(controller: SessionSwipeController) {
            self.controller = controller
            super.init()
            panRecognizer.maximumNumberOfTouches = 1
            panRecognizer.delegate = self
            panRecognizer.addTarget(self, action: #selector(handlePan(_:)))

            dismissTapRecognizer.cancelsTouchesInView = true
            dismissTapRecognizer.delaysTouchesBegan = false
            dismissTapRecognizer.delaysTouchesEnded = true
            dismissTapRecognizer.delegate = self
            dismissTapRecognizer.addTarget(self, action: #selector(handleDismissTap(_:)))

            // Passive recognizer for toolbar/search/chrome taps outside the List so controls keep their normal action.
            outsideChromeTapRecognizer.cancelsTouchesInView = false
            outsideChromeTapRecognizer.delaysTouchesBegan = false
            outsideChromeTapRecognizer.delaysTouchesEnded = false
            outsideChromeTapRecognizer.delegate = self
            outsideChromeTapRecognizer.addTarget(self, action: #selector(handleOutsideChromeTap(_:)))
        }

        func attachIfNeeded(from bridgeView: UIView) {
            if let attachedView, attachedView.window != nil, let scrollView, scrollView.window != nil {
                attachScrollObserverIfNeeded(scrollView)
                return
            }
            guard let found = findContainerAndScrollView(from: bridgeView) else {
                detachRecognizers()
                return
            }
            if attachedView !== found.host {
                attachedView?.removeGestureRecognizer(panRecognizer)
                attachedView?.removeGestureRecognizer(dismissTapRecognizer)
                attachedView?.removeGestureRecognizer(outsideChromeTapRecognizer)
                found.host.addGestureRecognizer(panRecognizer)
                found.host.addGestureRecognizer(dismissTapRecognizer)
                found.host.addGestureRecognizer(outsideChromeTapRecognizer)
                attachedView = found.host
            }
            scrollView = found.scrollView
            attachScrollObserverIfNeeded(found.scrollView)
        }

        func detachRecognizers() {
            pendingTarget = nil
            observedScrollPan?.removeTarget(self, action: #selector(handleScrollPan(_:)))
            observedScrollPan = nil
            attachedView?.removeGestureRecognizer(panRecognizer)
            attachedView?.removeGestureRecognizer(dismissTapRecognizer)
            attachedView?.removeGestureRecognizer(outsideChromeTapRecognizer)
            attachedView = nil
            scrollView = nil
        }

        func teardown() {
            detachRecognizers()
            controller.teardown()
            controller.clearCallbacks()
        }

        func abortTouch() {
            pendingTarget = nil
            guard panRecognizer.state == .began || panRecognizer.state == .changed else { return }
            suppressNextCancel = true
            let enabled = panRecognizer.isEnabled
            panRecognizer.isEnabled = false
            panRecognizer.isEnabled = enabled
        }

        private var effectiveIsRTL: Bool {
            controller.callbacks.isRightToLeft?() ?? (attachedView?.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        }

        private func attachScrollObserverIfNeeded(_ scrollView: UIScrollView) {
            let scrollPan = scrollView.panGestureRecognizer
            guard observedScrollPan !== scrollPan else { return }
            observedScrollPan?.removeTarget(self, action: #selector(handleScrollPan(_:)))
            scrollPan.addTarget(self, action: #selector(handleScrollPan(_:)))
            observedScrollPan = scrollPan
        }

        @objc private func handleScrollPan(_ recognizer: UIPanGestureRecognizer) {
            guard recognizer.state == .began,
                  controller.hasOpenSwipe,
                  !controller.isConfirmationPresented,
                  !controller.isDragging
            else { return }
            controller.close(animated: !controller.callbacks.isReduceMotion())
        }

        @objc private func handleDismissTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            controller.dismissFromOutsideTap(animated: !controller.callbacks.isReduceMotion())
        }

        @objc private func handleOutsideChromeTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  controller.hasOpenSwipe,
                  !controller.isConfirmationPresented,
                  !controller.isDragging
            else { return }
            controller.close(animated: !controller.callbacks.isReduceMotion())
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            let reduceMotion = controller.callbacks.isReduceMotion()
            let isRTL = effectiveIsRTL
            switch recognizer.state {
            case .began:
                guard let target = pendingTarget else {
                    abortTouch()
                    return
                }
                pendingTarget = nil
                recognizer.setTranslation(.zero, in: recognizer.view)
                controller.beginDrag(target: target, animated: !reduceMotion)
            case .changed:
                controller.updateDrag(translationX: recognizer.translation(in: recognizer.view).x, isRTL: isRTL)
            case .ended:
                pendingTarget = nil
                controller.endDrag(velocityX: recognizer.velocity(in: recognizer.view).x, isRTL: isRTL, animated: !reduceMotion)
            case .cancelled, .failed:
                pendingTarget = nil
                if suppressNextCancel {
                    suppressNextCancel = false
                    return
                }
                controller.cancelDrag(animated: !reduceMotion)
            default:
                break
            }
        }

        func shouldReceiveOutsideChromeTouch(in touchView: UIView, at point: CGPoint) -> Bool {
            guard !controller.callbacks.isInteractionBlocked(),
                  !controller.isConfirmationPresented,
                  controller.hasOpenSwipe,
                  !controller.isDragging,
                  let attachedView,
                  let scrollView = resolvedScrollView(),
                  touchView.isDescendant(of: attachedView),
                  !touchView.isDescendant(of: scrollView)
            else { return false }
            let rowFrames = controller.callbacks.onRowFrames()
            return !controller.isPointInOpenActionTray(point, rowFrames: rowFrames, isRTL: effectiveIsRTL)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard !controller.callbacks.isInteractionBlocked(),
                  !controller.isConfirmationPresented,
                  let scrollView = resolvedScrollView(),
                  let touchView = touch.view
            else { return false }

            let window = touch.window ?? scrollView.window ?? gestureRecognizer.view?.window
            let point = touch.location(in: window)
            let isRTL = effectiveIsRTL

            if gestureRecognizer === outsideChromeTapRecognizer {
                return shouldReceiveOutsideChromeTouch(in: touchView, at: point)
            }

            guard touchView.isDescendant(of: scrollView) else { return false }

            if gestureRecognizer === dismissTapRecognizer {
                guard controller.hasOpenSwipe, !controller.isDragging else { return false }
                let rowFrames = controller.callbacks.onRowFrames()
                return !controller.isPointInOpenActionTray(point, rowFrames: rowFrames, isRTL: isRTL)
            }

            guard gestureRecognizer === panRecognizer else { return false }
            pendingTarget = nil
            guard !scrollView.isDecelerating,
                  !hasControl(touchView, stoppingAt: scrollView),
                  let target = controller.callbacks.onResolveRow(point)
            else { return false }
            pendingTarget = target
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard !controller.callbacks.isInteractionBlocked(),
                  !controller.isConfirmationPresented
            else { return false }

            if gestureRecognizer === dismissTapRecognizer || gestureRecognizer === outsideChromeTapRecognizer {
                return controller.hasOpenSwipe && !controller.isDragging
            }

            guard gestureRecognizer === panRecognizer,
                  let target = pendingTarget
            else { return false }

            guard let semanticDX = SessionSwipeController.horizontalDirection(
                translation: panRecognizer.translation(in: panRecognizer.view),
                velocity: panRecognizer.velocity(in: panRecognizer.view),
                isRTL: effectiveIsRTL
            ) else {
                pendingTarget = nil
                return false
            }

            if controller.isOpen(target.rowID) {
                return true
            }
            if semanticDX > 0 {
                if target.leadingWidth > 0 { return true }
                pendingTarget = nil
                return false
            }
            if semanticDX < 0 {
                if target.trailingWidth > 0 { return true }
                pendingTarget = nil
                return false
            }
            pendingTarget = nil
            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === outsideChromeTapRecognizer || otherGestureRecognizer === outsideChromeTapRecognizer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === panRecognizer,
                  let scrollView = resolvedScrollView(),
                  otherGestureRecognizer === scrollView.panGestureRecognizer
            else { return false }
            return true
        }

        private func resolvedScrollView() -> UIScrollView? {
            if let scrollView, scrollView.window != nil {
                attachScrollObserverIfNeeded(scrollView)
                return scrollView
            }
            guard let attachedView else { return nil }
            let found = findListScrollView(in: attachedView)
            scrollView = found
            if let found { attachScrollObserverIfNeeded(found) }
            return found
        }

        private func findContainerAndScrollView(from bridgeView: UIView) -> (host: UIView, scrollView: UIScrollView)? {
            var current = bridgeView.superview
            while let candidate = current, !(candidate is UIWindow) {
                if !(candidate is UICollectionViewCell), let scrollView = findListScrollView(in: candidate) {
                    return (candidate, scrollView)
                }
                current = candidate.superview
            }
            return nil
        }

        private func findListScrollView(in root: UIView) -> UIScrollView? {
            for subview in root.subviews {
                if let collectionView = subview as? UICollectionView { return collectionView }
                if let nested = findListScrollView(in: subview) { return nested }
            }
            for subview in root.subviews {
                if let scrollView = subview as? UIScrollView, scrollView.frame.height > 120 { return scrollView }
            }
            return nil
        }

        private func hasControl(_ view: UIView, stoppingAt boundary: UIView) -> Bool {
            var current: UIView? = view
            while let node = current {
                if node is UIControl { return true }
                if node === boundary { break }
                current = node.superview
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> BridgeView {
        configure()
        let coordinator = context.coordinator
        controller.callbacks.onAbortTouch = { [weak coordinator] in
            coordinator?.abortTouch()
        }
        let view = BridgeView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.onHierarchyUpdate = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.attachIfNeeded(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: BridgeView, context: Context) {
        configure()
        let coordinator = context.coordinator
        controller.callbacks.onAbortTouch = { [weak coordinator] in
            coordinator?.abortTouch()
        }
        coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: BridgeView, coordinator: Coordinator) {
        uiView.onHierarchyUpdate = nil
        coordinator.teardown()
    }
}
