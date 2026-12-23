import SwiftUI
import UIKit

/// The one-row glass header and shared menus of a chat or terminal screen.
struct SessionScreen<Content: View>: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let session: DemoSession
    let host: HostStore
    var paneContext: TabPaneContext? = nil
    var stopped = false
    let actions: GlassMenuPage
    let menuDisabled: Bool
    let actionsIdentifier: String
    let actionsLabel: String
    @ViewBuilder let content: Content
    @State private var menu: Menu?
    private enum Menu { case actions, panes }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let paneContext,
               paneContext.splitError != nil || paneContext.pendingPlacement != nil || host.pendingTabCleanups[paneContext.tab.id] != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if let error = paneContext.splitError {
                        Text(error)
                            .uiFont(.badge)
                            .foregroundStyle(Palette.warning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("tab.splitError")
                    }
                    if paneContext.pendingPlacement != nil, let retry = paneContext.retryPlacement {
                        Button("Retry placing the started terminal", action: retry)
                            .uiFont(.badge, weight: .semibold)
                            .foregroundStyle(Palette.accent)
                            .disabled(host.state != .connected || paneContext.isAddingPane || host.actingOnSidebar.contains(paneContext.tab.id) || host.pendingTabCleanups[paneContext.tab.id] != nil)
                            .accessibilityIdentifier("tab.retryPlacement")
                    }
                    if host.pendingTabCleanups[paneContext.tab.id] != nil {
                        if host.tabError(for: paneContext.tab.id) == nil {
                            Text("The moved pane has its own tab, but the empty split slot still needs cleanup.")
                                .uiFont(.badge)
                                .foregroundStyle(Palette.warning)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("tab.cleanupNotice")
                        }
                        Button("Retry removing empty slot") {
                            Task { _ = await host.retryTabCleanup(tab: paneContext.tab.id) }
                        }
                        .uiFont(.badge, weight: .semibold)
                        .foregroundStyle(Palette.accent)
                        .disabled(host.state != .connected || !host.features.contains("layout") || host.actingOnSidebar.contains(paneContext.tab.id) || paneContext.isAddingPane)
                        .accessibilityIdentifier("tab.retryCleanup")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            content
        }
        .background(Palette.terminal)
        .toolbar(.hidden, for: .navigationBar)
        .keepTerminalSessionAwake()
        .overlay { if let menu { presenter(menu) } }
        .onChange(of: menuDisabled) { _, disabled in if disabled { menu = nil } }
    }

    private var header: some View {
        HStack(spacing: 4) {
            GlassCircleButton(symbol: "chevron.left", label: AppLocale.string("Back"), identifier: "session.back") { dismiss() }
            Group {
                if let paneContext {
                    Button { toggle(.panes) } label: { title(paneContext) }
                        .buttonStyle(.plain).accessibilityIdentifier("tab.panes")
                        .accessibilityLabel(paneLabel(paneContext))
                        .accessibilityValue(paneValue(paneContext))
                } else {
                    titleRow(host.paneTab(session.id.local).map { host.tabTitle($0) } ?? session.title, pane: nil)
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(host.archivingChats.contains(session.id.local) ? AppLocale.string("Archiving") : "")
                        .accessibilityIdentifier("session.title")
                }
            }.frame(maxWidth: .infinity)
            GlassCircleButton(symbol: "ellipsis", label: actionsLabel, identifier: actionsIdentifier) { toggle(.actions) }
                .disabled(menuDisabled).opacity(actions.isEmpty ? 0 : menuDisabled ? 0.45 : 1).allowsHitTesting(!actions.isEmpty)
                .accessibilityHidden(actions.isEmpty)
        }
        .padding(.horizontal, 12).frame(minHeight: 50)
        .uiTextCappedAtLarge()
        .background { SwipeBackEnabler().frame(width: 0, height: 0) }
    }
    private func title(_ context: TabPaneContext) -> some View {
        let split = panes(context).count > 1
        return titleRow(host.tabTitle(context.tab), pane: split ? paneName(session) : nil, showMenuChevron: true)
    }
    private func titleRow(_ title: String, pane: String?, showMenuChevron: Bool = false) -> some View {
        let archiving = host.archivingChats.contains(session.id.local)
        let headerGlyph = archiving ? nil : host.headerGlyph(session.id.local)
        let dimmed = archiving || (stopped && headerGlyph != .error)
        return HStack(spacing: 6) {
            SessionMark(runtime: session.runtime, avatarSeed: session.avatarSeed,
                        tint: .of(kind: session.kind == .shell ? .terminal : .chat, runtime: session.runtime, stopped: dimmed), placement: .header)
            Text(title).uiFont(.callout, weight: .semibold).foregroundStyle(dimmed ? Palette.secondary : Palette.text).lineLimit(1).truncationMode(.tail)
            if let pane {
                Text(pane).uiFont(.subbody).foregroundStyle(Palette.secondary).lineLimit(1).layoutPriority(1)
            }
            if showMenuChevron {
                Image(systemName: "chevron.down").uiScaledFont(11, weight: .semibold, relativeTo: .caption).foregroundStyle(Palette.secondary).accessibilityHidden(true)
            }
            if let paneContext, pane != nil, host.anotherPaneNeedsYou(paneContext.tab, selected: paneContext.selected) {
                Circle().fill(Palette.warning).frame(width: 7, height: 7).accessibilityHidden(true)
            }
            if let headerGlyph { StatusGlyph(kind: headerGlyph, size: .large) }
        }
    }
    private func toggle(_ value: Menu) {
        withAnimation(.snappy(duration: 0.2)) { menu = menu == value ? nil : value }
    }
    private func close() { withAnimation(.easeOut(duration: 0.15)) { menu = nil } }
    private func presenter(_ menu: Menu) -> some View {
        Group {
            switch menu {
            case .actions: GlassMenuPresenter(page: actions, placement: .top(.topTrailing, inset: 50), identifier: "session.menu", close: close)
            case .panes:
                if let paneContext {
                    GlassMenuPresenter(page: panePage(paneContext), placement: .top(.top, inset: 50), identifier: "tab.paneList", close: close)
                }
            }
        }
    }
    private func paneName(_ pane: DemoSession) -> String {
        pane.kind == .shell ? host.overview?.sessions[pane.id.local]?.runtime ?? AppLocale.string("Terminal") : pane.runtime.displayName
    }
    private func panes(_ context: TabPaneContext) -> [DemoSession] {
        host.tabPaneIDs(context.tab).compactMap { store.session(.init(host: context.hostID, local: $0)) }
    }
    private func paneDetailPrefix(_ pane: DemoSession, local: String) -> String {
        if pane.kind == .shell, let cwd = host.overview?.sessions[local]?.cwd, !cwd.isEmpty {
            return SessionPlace.compact(cwd)
        }
        return paneName(pane)
    }
    private func paneRow(_ pane: DemoSession, trailing: GlassMenuItem.Trailing, idPrefix: String, action: @escaping () -> Void) -> GlassMenuItem {
        let local = pane.id.local, paneStopped = pane.kind != .shell && host.sessionStopped(local)
        return GlassMenuItem(
            id: "\(idPrefix).\(local)",
            leading: .mark(pane.runtime, tint: .of(kind: pane.kind == .shell ? .terminal : .chat, runtime: pane.runtime, stopped: paneStopped), avatarSeed: pane.avatarSeed),
            title: pane.title,
            detail: Text(verbatim: "\(paneDetailPrefix(pane, local: local)) · \(host.paneState(local))"),
            trailing: trailing,
            height: 52,
            titleWeight: .semibold,
            action: action
        )
    }
    private func panePage(_ context: TabPaneContext) -> GlassMenuPage {
        let currentPanes = panes(context)
        let paneItems = currentPanes.map { pane in
            let local = pane.id.local
            let trailing: GlassMenuItem.Trailing = switch host.paneIndicator(local, selected: context.selected) {
            case .selected: .check
            case .status(let kind): .status(kind)
            }
            return paneRow(pane, trailing: trailing, idPrefix: "tab.pane") { context.select(local) }
        }
        guard host.features.contains("layout"), context.tab.shells.isEmpty, host.pendingTabCleanups[context.tab.id] == nil else {
            return GlassMenuPage(groups: [paneItems], width: 300, scrollableGroups: paneItems.count > 4 ? [0: 240] : [:])
        }

        let candidates = host.existingPaneCandidates(for: context.tab).compactMap { local in
            store.session(.init(host: context.hostID, local: local))
        }
        let existingItems = candidates.map { candidate in
            let local = candidate.id.local, fallback: StatusGlyphKind = (candidate.kind != .shell && host.sessionStopped(local)) ? .stopped : .idle
            let trailing: GlassMenuItem.Trailing = .status(host.statusGlyph(forSession: local) ?? fallback)
            return paneRow(candidate, trailing: trailing, idPrefix: "tab.existing") { context.addExisting?(local) }
        }
        let existingPage = GlassMenuPage(
            groups: [existingItems],
            width: 300,
            groupTitles: existingItems.isEmpty ? [:] : [0: AppLocale.string("Add to this tab")],
            scrollableGroups: [0: 260]
        )

        let canAddNow = host.state == .connected && !context.isAddingPane && context.pendingPlacement == nil && !host.archivingChats.contains(context.selected) && host.canAddPane(to: context.tab)
        let addItems = [
            GlassMenuItem(
                id: "tab.addPane.chat",
                leading: .symbol("plus.bubble"),
                title: AppLocale.string("New chat…"),
                enabled: canAddNow && host.features.contains("startChat") && context.startChat != nil
            ) { context.startChat?() },
            GlassMenuItem(
                id: "tab.addPane.terminal",
                leading: .symbol("terminal"),
                title: AppLocale.string("New terminal"),
                enabled: canAddNow && host.features.contains("startShell") && context.startTerminal != nil
            ) { context.startTerminal?() },
            GlassMenuItem(
                id: "tab.addPane.existing",
                leading: .symbol("list.bullet"),
                title: AppLocale.string("Existing session…"),
                trailing: .chevron,
                enabled: canAddNow && !existingItems.isEmpty && context.addExisting != nil,
                next: existingItems.isEmpty ? nil : existingPage
            ) {}
        ]

        if currentPanes.count <= 1 {
            return GlassMenuPage(groups: [paneItems, addItems], width: 300, groupTitles: [1: AppLocale.string("Add a pane")])
        }

        let addSubpage = GlassMenuPage(title: AppLocale.string("Add a pane"), groups: [addItems], width: 300)
        let addPaneTrigger = GlassMenuItem(
            id: "tab.addPane",
            leading: .symbol("plus"),
            title: AppLocale.string("Add pane…"),
            trailing: .chevron,
            next: addSubpage
        ) {}
        return GlassMenuPage(
            groups: [paneItems, [addPaneTrigger]],
            width: 300,
            scrollableGroups: [0: 240]
        )
    }
    private func paneLabel(_ context: TabPaneContext) -> String {
        if panes(context).count > 1 { return AppLocale.string("Panes, \(host.tabTitle(context.tab)), \(paneName(session))") }
        return AppLocale.string("Panes, \(host.tabTitle(context.tab))")
    }
    private func paneValue(_ context: TabPaneContext) -> String {
        let panes = panes(context)
        let selectedIndex = panes.firstIndex { $0.id.local == context.selected } ?? 0
        return host.paneAccessibilityValue(context.tab, selected: context.selected, paneIndex: selectedIndex, paneCount: panes.count)
    }
}

/// Over the terminal area of a stopped chat: the desktop's card, or the pill while it comes back.
struct StoppedChatOverlayView: View {
    let state: StoppedChatOverlay
    var title: String = AppLocale.string("Chat stopped")
    var detail: String = AppLocale.string("The PTY is closed, but the conversation is preserved. Resume to pick up where you left off.")
    var resumeLabel: String = AppLocale.string("Resume")
    var identifier = "chat"
    var scrimColor: Color? = nil
    let resume: () -> Void
    @UIScaledMetric(relativeTo: .body) private var stopBadgeSize: CGFloat = 36
    @UIScaledMetric(relativeTo: .body) private var stopGlyphSize: CGFloat = 15
    @UIScaledMetric(relativeTo: .body) private var resumeButtonHeight: CGFloat = 44
    var body: some View {
        ZStack {
            (scrimColor ?? Palette.terminal).opacity(0.7).allowsHitTesting(false).accessibilityHidden(true)
            switch state {
            case .resuming:
                SessionTransitionPill(title: AppLocale.string("Resuming…"), identifier: "chat.resuming")
            case .card(let button):
                StoppedOverlayCardHost {
                    card(button)
                }.padding(.horizontal, 16)
            }
        }
    }
    private func card(_ button: StoppedChatOverlay.ResumeButton) -> some View {
        VStack(spacing: 10) {
            TemplateIcon(name: "StatusSquare", size: stopGlyphSize, color: Palette.muted)
                .frame(width: stopBadgeSize, height: stopBadgeSize).background(Palette.raised, in: Circle()).accessibilityHidden(true)
            Text(title).uiFont(.headline).foregroundStyle(Palette.text)
            Text(detail)
                .uiFont(.subbody).foregroundStyle(Palette.secondary).multilineTextAlignment(.center).lineSpacing(3)
            if button != .hidden {
                Button(action: resume) {
                    Label(resumeLabel, systemImage: "play.fill").uiFont(.callout, weight: .semibold).foregroundStyle(Palette.accentInk)
                        .padding(.horizontal, 20).frame(minHeight: resumeButtonHeight).background(Palette.accent, in: Capsule()).contentShape(Capsule())
                }.buttonStyle(.plain).disabled(button == .disabled).opacity(button == .disabled ? 0.45 : 1)
                    .padding(.top, 4).accessibilityIdentifier(identifier + ".resume")
            }
        }
        .padding(.top, 24).padding(.horizontal, 20).padding(.bottom, 20).frame(maxWidth: 360)
        .background {
            RoundedRectangle(cornerRadius: 18).fill(Palette.panel).overlay(RoundedRectangle(cornerRadius: 18).stroke(Palette.line, lineWidth: 1))
                .shadow(color: Palette.floatingShadow, radius: 16, y: 12)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier(identifier + ".stoppedCard")
    }
}

private struct StoppedOverlayCardHost<Content: View>: UIViewControllerRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
        let controller = UIHostingController(rootView: wrappedContent(in: context))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        controller.view.clipsToBounds = false
        return controller
    }

    func updateUIViewController(_ controller: UIHostingController<AnyView>, context: Context) {
        controller.rootView = wrappedContent(in: context)
        controller.view.backgroundColor = .clear
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIHostingController<AnyView>, context: Context) -> CGSize? {
        let maxWidth = min(360, proposal.width ?? 360)
        return uiViewController.sizeThatFits(in: CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
    }

    private func wrappedContent(in context: Context) -> AnyView {
        AnyView(
            content
                .environment(\.uiTextSize, context.environment.uiTextSize)
                .environment(\.uiTextSizeCap, context.environment.uiTextSizeCap)
                .environment(\.dynamicTypeSize, context.environment.dynamicTypeSize)
                .environment(\.colorScheme, context.environment.colorScheme)
                .environment(\.locale, context.environment.locale)
        )
    }
}

struct GlassCircleButton: View {
    let symbol: String
    let label: String
    let identifier: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).uiScaledFont(16, weight: .medium).foregroundStyle(Palette.text)
                .frame(width: 36, height: 36).glass(in: Circle()).frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).uiTextCappedAtLarge().accessibilityLabel(label).accessibilityIdentifier(identifier)
    }
}

// Hiding the navigation bar turns off iOS's edge swipe back, which this header still needs.
struct SwipeBackEnabler: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.attach() }
    final class Probe: UIView {
        private let edgeBackCoordinator = EdgeBackPanCoordinator()
        private weak var attachedHostView: UIView?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview == nil {
                detachEdgeBack()
            } else {
                attach()
            }
        }
        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                detachEdgeBack()
            }
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }
        func attach() {
            guard window != nil else {
                detachEdgeBack()
                return
            }
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let hostController = next as? UIViewController,
                   let navigation = hostController.navigationController,
                   navigation.viewControllers.contains(hostController) {
                    SwipeBackDelegate.shared.attach(to: navigation)
                    attachEdgeBack(to: hostController, navigation: navigation)
                    return
                }
                responder = next
            }
        }
        private func attachEdgeBack(to hostController: UIViewController, navigation: UINavigationController) {
            guard let hostView = hostController.view else { return }
            edgeBackCoordinator.navigation = navigation
            edgeBackCoordinator.hostController = hostController
            if attachedHostView !== hostView {
                attachedHostView?.removeGestureRecognizer(edgeBackCoordinator.recognizer)
                hostView.addGestureRecognizer(edgeBackCoordinator.recognizer)
                attachedHostView = hostView
            }
        }
        private func detachEdgeBack() {
            attachedHostView?.removeGestureRecognizer(edgeBackCoordinator.recognizer)
            attachedHostView = nil
            edgeBackCoordinator.navigation = nil
            edgeBackCoordinator.hostController = nil
        }
    }
}

final class EdgeBackPanGestureRecognizer: UIPanGestureRecognizer {}

@MainActor final class EdgeBackPanCoordinator: NSObject, UIGestureRecognizerDelegate {
    // Covers left-edge swipes that start just past UIScreenEdgePanGestureRecognizer's narrow bezel zone
    // while keeping mid-screen horizontal drags (wide-URL checks, terminal selection handles) untouched.
    static let leadingEdgeBand: CGFloat = 44

    let recognizer: EdgeBackPanGestureRecognizer
    weak var navigation: UINavigationController?
    weak var hostController: UIViewController?
    private var touchDownLeadingDistance: CGFloat?
    private var systemPopActiveDuringGesture = false

    override init() {
        self.recognizer = EdgeBackPanGestureRecognizer()
        super.init()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = self
        recognizer.addTarget(self, action: #selector(handlePan(_:)))
    }

    static func leadingDistance(ofX x: CGFloat, inWidth width: CGFloat, isRTL: Bool) -> CGFloat {
        isRTL ? (width - x) : x
    }

    static func shouldAllowStart(leadingDistance: CGFloat) -> Bool {
        leadingDistance <= leadingEdgeBand
    }

    static func shouldBegin(
        translation: CGPoint,
        velocity: CGPoint,
        leadingDistance: CGFloat,
        isRTL: Bool
    ) -> Bool {
        guard shouldAllowStart(leadingDistance: leadingDistance) else { return false }
        let useVelocity = abs(velocity.x) > 0.1 || abs(velocity.y) > 0.1
        let dx = useVelocity ? velocity.x : translation.x
        let dy = useVelocity ? velocity.y : translation.y
        let forward = isRTL ? -dx : dx
        return forward > 0 && forward > abs(dy)
    }

    static func shouldCommit(
        translation: CGPoint,
        velocity: CGPoint,
        viewWidth: CGFloat,
        isRTL: Bool
    ) -> Bool {
        let forwardTranslation = isRTL ? -translation.x : translation.x
        let forwardVelocity = isRTL ? -velocity.x : velocity.x
        let distanceThreshold = min(80, max(48, viewWidth * 0.2))
        if forwardTranslation >= distanceThreshold {
            return forwardVelocity >= -120
        }
        return forwardTranslation >= 24 && forwardVelocity >= 350
    }

    private func canPopHost() -> Bool {
        guard let navigation,
              let hostController,
              navigation.topViewController === hostController,
              navigation.viewControllers.count > 1,
              navigation.transitionCoordinator == nil else {
            return false
        }
        return !isSystemPopActive(on: navigation)
    }

    private func isSystemPopRecognizer(_ gestureRecognizer: UIGestureRecognizer, on navigation: UINavigationController) -> Bool {
        if gestureRecognizer === navigation.interactivePopGestureRecognizer {
            return true
        }
        if #available(iOS 26.0, *), gestureRecognizer === navigation.interactiveContentPopGestureRecognizer {
            return true
        }
        return false
    }

    private func isSystemPopActive(on navigation: UINavigationController) -> Bool {
        if let pop = navigation.interactivePopGestureRecognizer,
           pop.state == .began || pop.state == .changed {
            return true
        }
        if #available(iOS 26.0, *),
           let contentPop = navigation.interactiveContentPopGestureRecognizer,
           contentPop.state == .began || contentPop.state == .changed {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === recognizer,
              canPopHost(),
              let view = hostController?.view else {
            touchDownLeadingDistance = nil
            return false
        }
        let point = touch.location(in: view)
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let leading = Self.leadingDistance(ofX: point.x, inWidth: view.bounds.width, isRTL: isRTL)
        if recognizer.numberOfTouches == 0 {
            touchDownLeadingDistance = leading
        }
        return Self.shouldAllowStart(leadingDistance: leading)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === recognizer,
              canPopHost(),
              let view = hostController?.view else {
            return false
        }
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let translation = recognizer.translation(in: view)
        let velocity = recognizer.velocity(in: view)
        let leading = touchDownLeadingDistance ?? Self.leadingDistance(
            ofX: recognizer.location(in: view).x - translation.x,
            inWidth: view.bounds.width,
            isRTL: isRTL
        )
        return Self.shouldBegin(
            translation: translation,
            velocity: velocity,
            leadingDistance: leading,
            isRTL: isRTL
        )
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === recognizer, let navigation else { return false }
        return isSystemPopRecognizer(otherGestureRecognizer, on: navigation)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === recognizer,
              canPopHost(),
              let hostView = hostController?.view,
              let otherView = otherGestureRecognizer.view,
              otherView.isDescendant(of: hostView),
              otherView !== hostView,
              otherGestureRecognizer is UIPanGestureRecognizer,
              !(otherGestureRecognizer is EdgeBackPanGestureRecognizer),
              let leading = touchDownLeadingDistance else {
            return false
        }
        return Self.shouldAllowStart(leadingDistance: leading)
    }

    @objc private func handlePan(_ pan: EdgeBackPanGestureRecognizer) {
        guard let navigation, let view = hostController?.view else {
            systemPopActiveDuringGesture = false
            return
        }
        if isSystemPopActive(on: navigation) || navigation.transitionCoordinator != nil {
            systemPopActiveDuringGesture = true
            return
        }
        switch pan.state {
        case .began:
            systemPopActiveDuringGesture = false
        case .changed:
            break
        case .ended:
            defer {
                systemPopActiveDuringGesture = false
                touchDownLeadingDistance = nil
            }
            guard !systemPopActiveDuringGesture, canPopHost() else { return }
            let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let translation = pan.translation(in: view)
            let velocity = pan.velocity(in: view)
            if Self.shouldCommit(
                translation: translation,
                velocity: velocity,
                viewWidth: view.bounds.width,
                isRTL: isRTL
            ) {
                navigation.popViewController(animated: true)
            }
        case .cancelled, .failed:
            systemPopActiveDuringGesture = false
            touchDownLeadingDistance = nil
        default:
            break
        }
    }
}

@MainActor final class SwipeBackDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = SwipeBackDelegate()
    weak var navigation: UINavigationController?

    func attach(to navigation: UINavigationController) {
        self.navigation = navigation
        if let pop = navigation.interactivePopGestureRecognizer {
            if pop.delegate !== self { pop.delegate = self }
            if !pop.isEnabled { pop.isEnabled = true }
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        (navigation?.viewControllers.count ?? 0) > 1 && navigation?.transitionCoordinator == nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === navigation?.interactivePopGestureRecognizer,
              let navigation,
              let otherView = otherGestureRecognizer.view,
              otherView.isDescendant(of: navigation.view),
              otherView !== navigation.view,
              !(otherGestureRecognizer is EdgeBackPanGestureRecognizer) else { return false }
        return otherGestureRecognizer is UIPanGestureRecognizer
    }
}
