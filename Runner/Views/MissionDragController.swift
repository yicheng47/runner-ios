import SwiftUI
import UIKit

@MainActor
final class DragFrameRegistry {
    struct MenuBuilder {
        let token: UUID
        let build: @MainActor () -> GlassMenuPage?
    }

    var unlinkBanner: CGRect = .zero
    var list: CGRect = .zero
    var bottomControlsMinY: CGFloat?
    var rows: [String: CGRect] = [:]
    private var rowTokens: [String: UUID] = [:]
    var menuBuilders: [String: MenuBuilder] = [:]
    var grid: TerminalGrid?

    func setRowFrame(_ frame: CGRect, for id: String, token: UUID) {
        rowTokens[id] = token
        rows[id] = frame
    }

    func removeRowFrame(for id: String, token: UUID) {
        guard rowTokens[id] == token else { return }
        rowTokens.removeValue(forKey: id)
        rows.removeValue(forKey: id)
    }

    var effectiveListFrame: CGRect {
        guard let minY = bottomControlsMinY, !list.isEmpty, minY < list.maxY else { return list }
        return CGRect(x: list.minX, y: list.minY, width: list.width, height: max(0, minY - list.minY))
    }
}

struct MissionDragState: Equatable {
    let mission: String
    let title: String
    let linked: Bool
    var point: CGPoint
    var target: HostStore.MissionDragTarget?

    var hoveredRowID: String? {
        if case .row(let id, _) = target { id } else { nil }
    }
}

@MainActor
@Observable
final class MissionDragController {
    enum Phase: Equatable {
        case idle
        case pressing(rowID: String, missionID: String, title: String, linked: Bool, canOpenMenu: Bool, canDrag: Bool)
        case menuOpen(rowID: String, missionID: String, title: String, linked: Bool, canDrag: Bool)
        case dragging(missionID: String, title: String, linked: Bool)
    }

    struct Callbacks {
        var isMenuBlocking: () -> Bool = { false }
        var onResolveTouchedMission: (CGPoint) -> HostStore.TouchedMission? = { _ in nil }
        var onResolveDropTarget: (String, CGPoint) -> HostStore.MissionDragTarget? = { _, _ in nil }
        var onOpenMenu: (String, CGPoint) -> Void = { _, _ in }
        var onWillStartDrag: () -> Void = {}
        var onDropCompleted: (String, HostStore.MissionDragTarget, CGPoint) -> Void = { _, _, _ in }
        var onScrollStep: (CGPoint) -> Bool = { _ in false }
        var onAbortTouch: () -> Void = {}
    }

    private(set) var dragState: MissionDragState?

    @ObservationIgnored private(set) var phase: Phase = .idle
    @ObservationIgnored private(set) var tapSuppressed = false
    @ObservationIgnored private(set) var startPoint: CGPoint = .zero
    @ObservationIgnored private(set) var lastPoint: CGPoint = .zero
    @ObservationIgnored private(set) var isHostConnected = true
    @ObservationIgnored private let menuDelay: Duration
    @ObservationIgnored private let scrollInterval: Duration
    @ObservationIgnored var callbacks = Callbacks()

    @ObservationIgnored private var menuTask: Task<Void, Never>?
    @ObservationIgnored private var scrollTask: Task<Void, Never>?
    @ObservationIgnored private var unlockTask: Task<Void, Never>?

    var draggingMission: String? { dragState?.mission }
    var hoveredRowID: String? { dragState?.hoveredRowID }
    var hasPendingTimers: Bool { menuTask != nil || scrollTask != nil }

    var activeMissionID: String? {
        switch phase {
        case .idle: nil
        case .pressing(_, let id, _, _, _, _), .menuOpen(_, let id, _, _, _), .dragging(let id, _, _): id
        }
    }

    init(menuDelay: Duration = .milliseconds(180), scrollInterval: Duration = .milliseconds(16)) {
        self.menuDelay = menuDelay
        self.scrollInterval = scrollInterval
    }

    func refreshHostState(connected: Bool, canDragMission: (String) -> Bool) {
        isHostConnected = connected
        guard connected else {
            cancel(immediateUnlock: false)
            return
        }
        switch phase {
        case .idle:
            break
        case .pressing(let rowID, let missionID, let title, let linked, let canOpenMenu, _):
            let canDrag = canDragMission(missionID)
            if !canOpenMenu && !canDrag {
                cancel(immediateUnlock: false)
            } else {
                phase = .pressing(
                    rowID: rowID,
                    missionID: missionID,
                    title: title,
                    linked: linked,
                    canOpenMenu: canOpenMenu,
                    canDrag: canDrag
                )
            }
        case .menuOpen(let rowID, let missionID, let title, let linked, _):
            phase = .menuOpen(
                rowID: rowID,
                missionID: missionID,
                title: title,
                linked: linked,
                canDrag: canDragMission(missionID)
            )
        case .dragging(let missionID, _, _):
            guard canDragMission(missionID) else {
                cancel(immediateUnlock: false)
                return
            }
            updateDragPosition(missionID: missionID, point: lastPoint, playHaptic: false)
        }
    }

    func beginPress(touched: HostStore.TouchedMission, at point: CGPoint) {
        guard isHostConnected else {
            cancel(immediateUnlock: true)
            return
        }
        stopInteractionTimers()
        lockTap()
        startPoint = point
        lastPoint = point
        phase = .pressing(
            rowID: touched.rowID,
            missionID: touched.missionID,
            title: touched.title,
            linked: touched.linked,
            canOpenMenu: touched.canOpenMenu,
            canDrag: touched.canDrag
        )
        guard touched.canOpenMenu else { return }
        let delay = menuDelay
        let expectedRowID = touched.rowID
        menuTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled,
                  let self,
                  self.isHostConnected,
                  case .pressing(let rowID, let missionID, let title, let linked, true, let canDrag) = self.phase,
                  rowID == expectedRowID
            else { return }
            self.menuTask = nil
            self.phase = .menuOpen(rowID: rowID, missionID: missionID, title: title, linked: linked, canDrag: canDrag)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            self.callbacks.onOpenMenu(rowID, self.startPoint)
        }
    }

    func move(to point: CGPoint) {
        guard isHostConnected else { return }
        lastPoint = point
        switch phase {
        case .idle:
            return
        case .dragging(let missionID, _, _):
            updateDragPosition(missionID: missionID, point: point, playHaptic: true)
        case .pressing(_, let missionID, let title, let linked, _, let canDrag):
            guard canDrag, hypot(point.x - startPoint.x, point.y - startPoint.y) >= 8 else { return }
            enterDragging(missionID: missionID, title: title, linked: linked, at: point)
        case .menuOpen(_, let missionID, let title, let linked, let canDrag):
            guard canDrag, hypot(point.x - startPoint.x, point.y - startPoint.y) >= 16 else { return }
            enterDragging(missionID: missionID, title: title, linked: linked, at: point)
        }
    }

    func end(at point: CGPoint) {
        guard phase != .idle else { return }
        let dropPoint = (point == .zero && lastPoint != .zero) ? lastPoint : point
        let finishedMission: String? = if case .dragging(let missionID, _, _) = phase { missionID } else { nil }
        let resolved = finishedMission.flatMap { callbacks.onResolveDropTarget($0, dropPoint) }
        resetState(immediateUnlock: false, animatedDragClear: finishedMission != nil)
        if let finishedMission, let resolved {
            callbacks.onDropCompleted(finishedMission, resolved, dropPoint)
        }
    }

    func cancel(immediateUnlock: Bool = false) {
        let hadDrag = dragState != nil
        let hadLifecycle = phase != .idle || hasPendingTimers || tapSuppressed || hadDrag
        guard hadLifecycle else { return }
        resetState(immediateUnlock: immediateUnlock, animatedDragClear: !immediateUnlock && hadDrag)
        callbacks.onAbortTouch()
    }

    func teardown() {
        cancel(immediateUnlock: true)
    }

    private func enterDragging(missionID: String, title: String, linked: Bool, at point: CGPoint) {
        menuTask?.cancel()
        menuTask = nil
        phase = .dragging(missionID: missionID, title: title, linked: linked)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let target = callbacks.onResolveDropTarget(missionID, point)
        withAnimation(.snappy(duration: 0.16)) {
            callbacks.onWillStartDrag()
            dragState = MissionDragState(mission: missionID, title: title, linked: linked, point: point, target: target)
        }
        startAutoScroll()
    }

    private func updateDragPosition(missionID: String, point: CGPoint, playHaptic: Bool) {
        guard var current = dragState, current.mission == missionID else { return }
        let target = callbacks.onResolveDropTarget(missionID, point)
        guard current.target != target || current.point != point else { return }
        if playHaptic, current.target != target {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
        current.point = point
        current.target = target
        dragState = current
    }

    private func startAutoScroll() {
        scrollTask?.cancel()
        let interval = scrollInterval
        scrollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled,
                      let self,
                      self.isHostConnected,
                      case .dragging(let missionID, _, _) = self.phase
                else { break }
                _ = self.callbacks.onScrollStep(self.lastPoint)
                self.updateDragPosition(missionID: missionID, point: self.lastPoint, playHaptic: true)
            }
            self?.scrollTask = nil
        }
    }

    private func resetState(immediateUnlock: Bool, animatedDragClear: Bool) {
        stopInteractionTimers()
        phase = .idle
        if dragState != nil {
            if animatedDragClear {
                withAnimation(.snappy(duration: 0.16)) { dragState = nil }
            } else {
                dragState = nil
            }
        }
        unlockTap(immediate: immediateUnlock)
    }

    private func stopInteractionTimers() {
        menuTask?.cancel()
        menuTask = nil
        scrollTask?.cancel()
        scrollTask = nil
    }

    private func lockTap() {
        unlockTask?.cancel()
        unlockTask = nil
        tapSuppressed = true
    }

    private func unlockTap(immediate: Bool) {
        unlockTask?.cancel()
        unlockTask = nil
        if immediate {
            tapSuppressed = false
            return
        }
        unlockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.tapSuppressed = false
        }
    }
}

// Attaches a single UILongPressGestureRecognizer to SessionsView's ancestor container above List so scrolling
// a dragged mission cell offscreen in UIKit's UICollectionView never tears down the active drag or auto-scroll.
struct MissionGestureBridge: UIViewRepresentable {
    let controller: MissionDragController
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
        let controller: MissionDragController
        let recognizer = UILongPressGestureRecognizer()
        private(set) weak var attachedView: UIView?
        private(set) weak var scrollView: UIScrollView?
        private var pendingTouched: HostStore.TouchedMission?
        private var suppressNextCancel = false

        init(controller: MissionDragController) {
            self.controller = controller
            super.init()
            recognizer.minimumPressDuration = 0.22
            recognizer.allowableMovement = 12
            recognizer.delegate = self
            recognizer.addTarget(self, action: #selector(handleGesture(_:)))
        }

        func attachIfNeeded(from bridgeView: UIView) {
            if let attachedView, attachedView.window != nil, let scrollView, scrollView.window != nil {
                return
            }
            guard let found = findContainerAndScrollView(from: bridgeView) else {
                detachRecognizer()
                return
            }
            if attachedView !== found.host {
                attachedView?.removeGestureRecognizer(recognizer)
                found.host.addGestureRecognizer(recognizer)
                attachedView = found.host
            }
            scrollView = found.scrollView
        }

        func detachRecognizer() {
            pendingTouched = nil
            attachedView?.removeGestureRecognizer(recognizer)
            attachedView = nil
            scrollView = nil
        }

        func teardown() {
            detachRecognizer()
            controller.teardown()
        }

        func abortTouch() {
            pendingTouched = nil
            guard recognizer.state == .began || recognizer.state == .changed else { return }
            suppressNextCancel = true
            let enabled = recognizer.isEnabled
            recognizer.isEnabled = false
            recognizer.isEnabled = enabled
        }

        func autoScrollStep(at point: CGPoint) -> Bool {
            guard case .dragging = controller.phase,
                  controller.isHostConnected,
                  let scrollView = resolvedScrollView(),
                  scrollView.window != nil
            else {
                if case .dragging = controller.phase {
                    controller.cancel(immediateUnlock: false)
                }
                return false
            }
            return Self.scrollStep(scrollView, at: point)
        }

        // Compute top/bottom hot zones against unobscured bounds so safeAreaInset bottomControls doesn't push auto-scroll below the dock.
        static func scrollStep(_ scrollView: UIScrollView, at point: CGPoint) -> Bool {
            let listFrame = scrollView.convert(scrollView.bounds, to: scrollView.window)
            guard listFrame.height > 80 else { return false }
            let visibleMinY = listFrame.minY + max(0, scrollView.adjustedContentInset.top)
            let visibleMaxY = max(visibleMinY + 40, listFrame.maxY - max(0, scrollView.adjustedContentInset.bottom))
            let edge: CGFloat = 64
            let delta: CGFloat
            if point.y >= listFrame.minY, point.y < visibleMinY + edge {
                let progress = min(1, max(0, (visibleMinY + edge - point.y) / edge))
                delta = -(3 + progress * 11)
            } else if point.y > visibleMaxY - edge, point.y <= listFrame.maxY + 24 {
                let progress = min(1, max(0, (point.y - (visibleMaxY - edge)) / edge))
                delta = 3 + progress * 11
            } else {
                return false
            }
            let minY = -scrollView.adjustedContentInset.top
            let maxY = max(minY, scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height)
            let nextY = min(max(scrollView.contentOffset.y + delta, minY), maxY)
            guard abs(nextY - scrollView.contentOffset.y) > 0.5 else { return false }
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: nextY), animated: false)
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard !controller.callbacks.isMenuBlocking(),
                  controller.isHostConnected,
                  let scrollView = resolvedScrollView(),
                  let touchView = touch.view,
                  touchView.isDescendant(of: scrollView),
                  !hasControl(touchView, stoppingAt: scrollView)
            else { return false }
            let window = touch.window ?? scrollView.window ?? gestureRecognizer.view?.window
            let point = touch.location(in: window)
            return controller.callbacks.onResolveTouchedMission(point) != nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard !controller.callbacks.isMenuBlocking(),
                  controller.isHostConnected,
                  let window = gestureRecognizer.view?.window ?? scrollView?.window
            else { return false }
            let point = gestureRecognizer.location(in: window)
            guard let touched = controller.callbacks.onResolveTouchedMission(point) else { return false }
            pendingTouched = touched
            return true
        }

        @objc private func handleGesture(_ recognizer: UILongPressGestureRecognizer) {
            let window = recognizer.view?.window ?? scrollView?.window
            let point = recognizer.location(in: window)
            switch recognizer.state {
            case .began:
                let touched = pendingTouched ?? controller.callbacks.onResolveTouchedMission(point)
                pendingTouched = nil
                guard let touched else {
                    abortTouch()
                    return
                }
                controller.beginPress(touched: touched, at: point)
            case .changed:
                controller.move(to: point)
            case .ended:
                pendingTouched = nil
                controller.end(at: point)
            case .cancelled, .failed:
                pendingTouched = nil
                if suppressNextCancel {
                    suppressNextCancel = false
                    return
                }
                controller.cancel(immediateUnlock: false)
            default:
                break
            }
        }

        private func resolvedScrollView() -> UIScrollView? {
            if let scrollView, scrollView.window != nil { return scrollView }
            guard let attachedView else { return nil }
            let found = findListScrollView(in: attachedView)
            scrollView = found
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
        controller.callbacks.onScrollStep = { [weak coordinator] point in
            coordinator?.autoScrollStep(at: point) ?? false
        }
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
        controller.callbacks.onScrollStep = { [weak coordinator] point in
            coordinator?.autoScrollStep(at: point) ?? false
        }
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
