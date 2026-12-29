import GhosttyTerminal
import SwiftUI

struct TerminalMetricsStyle: Equatable, Sendable {
    let fontFamily: String
    let fontSize: Double
    let lineHeight: Double

    init(preferences: TerminalPreferences) {
        self.fontFamily = TerminalFonts.resolvedGhosttyFamily(for: preferences.fontFamily)
        self.fontSize = preferences.clampedFontSize
        self.lineHeight = preferences.clampedLineHeight
    }

    init(fontFamily: String = TerminalPreferences.defaultFontFamily, fontSize: Double, lineHeight: Double = 1.0) {
        self.fontFamily = TerminalFonts.resolvedGhosttyFamily(for: fontFamily)
        self.fontSize = TerminalPreferences.clampFontSize(fontSize)
        self.lineHeight = TerminalPreferences.clampLineHeight(lineHeight)
    }
}

@MainActor enum GhosttyRuntime {
    private static let baseConfiguration = TerminalConfiguration()
        .windowPaddingX(0)
        .windowPaddingY(0)
        .custom("window-padding-balance", "false")
        .custom("clipboard-read", "deny")
        .custom("clipboard-write", "deny")
        .custom("scroll-to-bottom", "keystroke")

    static let controller = TerminalController(
        configSource: .generated(baseConfiguration.rendered),
        theme: TerminalPreferences().theme.ghosttyTheme,
        terminalConfiguration: dynamicConfiguration(for: TerminalPreferences())
    )

    private(set) static var appliedPreferences = TerminalPreferences()

    static func apply(_ preferences: TerminalPreferences) {
        let previous = appliedPreferences
        appliedPreferences = preferences
        if previous.theme != preferences.theme {
            _ = controller.setTheme(preferences.theme.ghosttyTheme)
        }
        let previousFamily = TerminalFonts.resolvedGhosttyFamily(for: previous.fontFamily)
        let currentFamily = TerminalFonts.resolvedGhosttyFamily(for: preferences.fontFamily)
        if previousFamily != currentFamily
            || previous.adjustCellHeightValue != preferences.adjustCellHeightValue
            || previous.cursorStyle != preferences.cursorStyle
            || previous.blinkingCursor != preferences.blinkingCursor {
            _ = controller.setTerminalConfiguration(dynamicConfiguration(for: preferences))
        }
    }

    static func dynamicConfiguration(
        for preferences: TerminalPreferences,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> TerminalConfiguration {
        applyingDynamicOptions(TerminalConfiguration(), from: preferences, preferredLanguages: preferredLanguages)
    }

    static func makeConfiguration(
        for preferences: TerminalPreferences,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> TerminalConfiguration {
        applyingDynamicOptions(baseConfiguration, from: preferences, preferredLanguages: preferredLanguages)
    }

    private static func applyingDynamicOptions(
        _ configuration: TerminalConfiguration,
        from preferences: TerminalPreferences,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> TerminalConfiguration {
        var config = configuration
        for family in TerminalFonts.ghosttyFamilies(for: preferences.fontFamily, preferredLanguages: preferredLanguages) {
            config = config.fontFamily(family)
        }
        return config
            .custom("adjust-cell-height", preferences.adjustCellHeightValue)
            .cursorStyle(preferences.cursorStyle.ghosttyStyle)
            .cursorStyleBlink(preferences.blinkingCursor)
    }

    static func state() -> TerminalViewState {
        let state = TerminalViewState(controller: controller)
        state.makePlatformView = { DisplayTerminalView(frame: .zero) }
        state.inputAccessoryItems = []
        return state
    }
}

struct GhosttyTerminalView: UIViewRepresentable {
    let service: TerminalSession
    let output: [UInt8]
    private let theme = Palette.activeTheme
    let style: TerminalMetricsStyle
    let grid: TerminalGrid
    let revision: Int
    let canInput: Bool
    var isVisible = true
    var openURL: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }
    var onSystemPaste: (() -> Void)?
    var onBeforePaste: () -> Void = {}
    var onPinchFontSize: (Int) -> Void = { _ in }
    var onGrid: (TerminalGrid) -> Void = { _ in }

    init(
        service: TerminalSession,
        output: [UInt8],
        style: TerminalMetricsStyle,
        isVisible: Bool = true,
        openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) },
        onSystemPaste: (() -> Void)? = nil,
        onBeforePaste: @escaping () -> Void = {},
        onPinchFontSize: @escaping (Int) -> Void = { _ in },
        onGrid: @escaping (TerminalGrid) -> Void = { _ in }
    ) {
        self.service = service
        self.output = output
        self.style = style
        grid = TerminalGrid(columns: service.columns, rows: service.rows)
        revision = service.revision
        canInput = service.canInput
        self.isVisible = isVisible
        self.openURL = openURL
        self.onSystemPaste = onSystemPaste
        self.onBeforePaste = onBeforePaste
        self.onPinchFontSize = onPinchFontSize
        self.onGrid = onGrid
    }

    init(
        service: TerminalSession,
        output: [UInt8],
        fontSize: Double,
        isVisible: Bool = true,
        openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) },
        onBeforePaste: @escaping () -> Void = {},
        onPinchFontSize: @escaping (Int) -> Void = { _ in },
        onGrid: @escaping (TerminalGrid) -> Void = { _ in }
    ) {
        self.init(
            service: service,
            output: output,
            style: TerminalMetricsStyle(fontSize: fontSize),
            isVisible: isVisible,
            openURL: openURL,
            onBeforePaste: onBeforePaste,
            onPinchFontSize: onPinchFontSize,
            onGrid: onGrid
        )
    }

    func makeCoordinator() -> Coordinator { Coordinator(service: service, openURL: openURL) }
    func makeUIView(context: Context) -> GhosttyViewport {
        context.coordinator.openURL = openURL
        context.coordinator.onBeforePaste = onBeforePaste
        let view = context.coordinator.makeViewport(style: style)
        view.renderer.onSystemPaste = onSystemPaste
        view.onPinchFontSize = onPinchFontSize
        return view
    }
    func updateUIView(_ view: GhosttyViewport, context: Context) {
        let _ = context.environment.locale
        context.coordinator.openURL = openURL
        context.coordinator.onBeforePaste = onBeforePaste
        context.coordinator.update(style: style, theme: theme, visible: isVisible, onGrid: onGrid)
        let coordinator = context.coordinator
        view.onTap = { [weak coordinator] point in _ = coordinator?.click(at: point) }
        view.renderer.onSystemPaste = onSystemPaste
        view.onPinchFontSize = onPinchFontSize
    }
    static func dismantleUIView(_ view: GhosttyViewport, coordinator: Coordinator) {
        coordinator.close()
    }

    @MainActor final class Coordinator: NSObject,
        TerminalSurfaceGridResizeDelegate,
        TerminalSurfaceLifecycleDelegate,
        TerminalSurfaceScrollbarDelegate,
        TerminalSurfaceOpenURLDelegate,
        TerminalSurfaceHoverLinkDelegate
    {
        let service: TerminalSession
        let state = GhosttyRuntime.state()
        private(set) var consumed = 0
        private(set) var revision = -1
        private var generation = 0
        private let inputOwner = UUID()
        private(set) var stream = TerminalByteStream()
        private weak var viewport: GhosttyViewport?
        private var engineGrid: TerminalGrid?
        private var appliedMetricsStyle: TerminalMetricsStyle?
        private var rebuildingStyle = false
        private var lastCanPaste = false
        private(set) var hoveredLinkURL: String?
        var openURL: @MainActor (URL) -> Void
        var onBeforePaste: () -> Void = {}
        static let defaultCommittedDraftTimeout: Duration = .seconds(2)
        private let parseQueue = DispatchQueue(label: "com.wycstudios.runner.ghostty-parse-completion")
        private let waitForOutput: @Sendable (InMemoryTerminalSession) -> Bool
        let committedDraftTimeout: Duration
        private struct EchoWatermark {
            let revision: Int
            let afterOffset: Int
        }
        private struct CommittedDraftHold {
            let id: UInt64
            let pendingWriteID: UInt64?
            var echoWatermark: EchoWatermark?
            let timeout: Task<Void, Never>
        }
        private var committedDraftHold: CommittedDraftHold?
        private var nextCommittedDraftHoldID: UInt64 = 0
        private var hasRenderedDraft = false
        private(set) lazy var session: InMemoryTerminalSession = makeInMemorySession()
        private var activeSessionID = UUID()

        init(
            service: TerminalSession,
            openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) },
            waitForOutput: @escaping @Sendable (InMemoryTerminalSession) -> Bool = { $0.waitForPendingOutput() },
            committedDraftTimeout: Duration = GhosttyTerminalView.Coordinator.defaultCommittedDraftTimeout
        ) {
            self.service = service
            self.openURL = openURL
            self.waitForOutput = waitForOutput
            self.committedDraftTimeout = committedDraftTimeout
        }

        private func makeInMemorySession() -> InMemoryTerminalSession {
            let sessionID = UUID()
            activeSessionID = sessionID
            return InMemoryTerminalSession(
                write: { [weak self] data in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID else { return }
                        self.service.receiveRendererReply(Array(data)[...])
                    }
                },
                resize: { [weak self] size in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID else { return }
                        self.engineGrid = TerminalGrid(columns: Int(size.columns), rows: Int(size.rows))
                        self.applyOutput()
                    }
                }
            )
        }

        func makeViewport(fontSize: Double) -> GhosttyViewport {
            makeViewport(style: TerminalMetricsStyle(fontSize: fontSize))
        }

        func makeViewport(style: TerminalMetricsStyle) -> GhosttyViewport {
            let renderer = state.makePlatformView!() as! DisplayTerminalView
            renderer.inputAccessoryItems = []
            renderer.readText = { [weak self] in self?.session.readViewportText() }
            renderer.canPaste = { [weak self] in self?.service.canInput == true }
            renderer.onPaste = { [weak self] text in
                guard let self else { return }
                self.onBeforePaste()
                self.service.paste(text, allowed: self.service.canInput)
            }
            renderer.onScroll = { [weak self] lines, point in self?.scroll(lines: lines, at: point) }
            renderer.onScrollCancelled = { [weak self] in
                guard let self, service.encodeKeyOwner == inputOwner else { return }
                service.cancelScroll()
            }
            renderer.delegate = self
            renderer.configuration = .init(backend: .inMemory(session), fontSize: Float(style.fontSize), scrollBehavior: .rowAtATime)
            renderer.controller = state.controller
            appliedMetricsStyle = style
            lastCanPaste = service.canInput
            let view = GhosttyViewport(renderer: renderer)
            view.applyTheme(Palette.activeTheme)
            view.currentFontSize = style.fontSize
            view.onLayout = { [weak self] in self?.applyOutput() }
            view.onWindowChange = { [weak self] in self?.didChangeWindow() }
            view.onTap = { [weak self] point in _ = self?.click(at: point) }
            viewport = view
            synchronizeScrollRoute()
            service.registerRenderer(inputOwner)
            service.encodeKeyOwner = inputOwner
            service.stopScrolling = { [weak view] in view?.stopScrolling() }
            service.encodeKey = { [weak self] in self?.stream.inputModes.encode($0) ?? [] }
            service.encodePaste = { [weak self] in self?.stream.inputModes.paste($0) ?? [] }
            service.drawDraft = { [weak self] in self?.drawDraft($0) }
            service.holdCommittedDraft = { [weak self] in self?.holdCommittedDraft($0) }
            service.onInputWriteSubmitted = { [weak self] in self?.inputWriteDidSubmit($0) }
            service.clearSelection = { [weak self] in self?.viewport?.renderer.clearTouchSelection() }
            service.onCanInputChange = { [weak self] canInput in self?.inputAvailabilityDidChange(canInput) }
            service.returnToLatest = { [weak self] in self?.viewport?.returnToLatest() }
            return view
        }

        private func inputAvailabilityDidChange(_ canInput: Bool) {
            lastCanPaste = canInput
            if !canInput { clearCommittedDraftHold() }
            synchronizeScrollRoute()
            viewport?.renderer.inputAvailabilityDidChange(canInput)
        }

        private func drawDraft(_ draft: String?) {
            cancelCommittedDraftHold(clearRenderer: false)
            // Ghostty draws a draft at the cursor, which it shows only at the bottom.
            if let draft, !draft.isEmpty {
                viewport?.renderer.clearTouchSelection()
                viewport?.returnToLatest()
                hasRenderedDraft = true
                viewport?.renderer.setMarkedText(draft, selectedRange: NSRange(location: (draft as NSString).length, length: 0))
            } else {
                clearRendererDraftIfNeeded()
            }
        }

        private func holdCommittedDraft(_ text: String) {
            cancelCommittedDraftHold(clearRenderer: false)
            guard service.canInput, !text.isEmpty, !text.contains(where: \.isNewline),
                  state.isSurfaceVisible, state.surface != nil else {
                clearRendererDraftIfNeeded()
                return
            }
            let queuedWriteID = service.latestQueuedInputWriteID
            let awaitingSubmission = queuedWriteID > 0 && service.latestSubmittedInputWriteID < queuedWriteID
            let watermark: EchoWatermark? = awaitingSubmission
                ? nil
                : EchoWatermark(revision: service.revision, afterOffset: service.outputStart + service.output.count)
            nextCommittedDraftHoldID &+= 1
            let holdID = nextCommittedDraftHoldID
            let timeoutDuration = committedDraftTimeout
            viewport?.renderer.clearTouchSelection()
            viewport?.returnToLatest()
            hasRenderedDraft = true
            viewport?.renderer.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0))
            let timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeoutDuration)
                guard !Task.isCancelled, let self, self.committedDraftHold?.id == holdID else { return }
                self.clearCommittedDraftHold()
            }
            committedDraftHold = CommittedDraftHold(
                id: holdID,
                pendingWriteID: awaitingSubmission ? queuedWriteID : nil,
                echoWatermark: watermark,
                timeout: timeout
            )
        }

        private func inputWriteDidSubmit(_ writeID: UInt64) {
            guard var hold = committedDraftHold, hold.echoWatermark == nil,
                  let pendingWriteID = hold.pendingWriteID, writeID >= pendingWriteID else { return }
            hold.echoWatermark = EchoWatermark(
                revision: service.revision,
                afterOffset: service.outputStart + service.output.count
            )
            committedDraftHold = hold
        }

        private func clearCommittedDraftHold() {
            cancelCommittedDraftHold(clearRenderer: true)
        }

        private func cancelCommittedDraftHold(clearRenderer: Bool) {
            if let hold = committedDraftHold {
                hold.timeout.cancel()
                committedDraftHold = nil
                if clearRenderer { clearRendererDraftIfNeeded() }
            }
        }

        private func clearCommittedDraftHoldIfEchoed(revision: Int, through: Int) {
            guard let watermark = committedDraftHold?.echoWatermark else { return }
            if revision != watermark.revision || through > watermark.afterOffset {
                clearCommittedDraftHold()
            }
        }

        private func clearRendererDraftIfNeeded() {
            guard hasRenderedDraft || viewport?.renderer.markedTextRange != nil else { return }
            hasRenderedDraft = false
            viewport?.renderer.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0))
        }
        func update(fontSize: Double, visible: Bool, onGrid: @escaping (TerminalGrid) -> Void) {
            update(style: TerminalMetricsStyle(fontSize: fontSize), visible: visible, onGrid: onGrid)
        }

        func update(style: TerminalMetricsStyle, theme: TerminalThemeID = Palette.activeTheme, visible: Bool, onGrid: @escaping (TerminalGrid) -> Void) {
            guard let view = viewport else { return }
            view.applyTheme(theme)
            view.onGrid = onGrid
            view.currentFontSize = style.fontSize
            state.isSurfaceVisible = visible
            view.isUserInteractionEnabled = visible
            view.accessibilityElementsHidden = !visible
            view.renderer.setSurfaceVisible(visible)
            if !visible {
                clearCommittedDraftHold()
                view.renderer.clearTouchSelection()
                view.stopScrolling()
            } else if lastCanPaste != service.canInput {
                inputAvailabilityDidChange(service.canInput)
            }
            if appliedMetricsStyle != style {
                appliedMetricsStyle = style
                clearCommittedDraftHold()
                view.renderer.clearTouchSelection()
                view.stopScrolling()
                view.cellSize = nil
                let nextSession = makeInMemorySession()
                session = nextSession
                // Replace the in-memory backend on every style rebuild so identical pixel metrics still dispatch a fresh resize/replay.
                rebuildingStyle = true
                view.renderer.configuration = .init(backend: .inMemory(nextSession), fontSize: Float(style.fontSize), scrollBehavior: .rowAtATime)
                rebuildingStyle = false
            }
            updateRendererLiveness()
            view.setGrid(columns: service.columns, rows: service.rows)
            applyOutput()
        }

        private func didChangeWindow() {
            updateRendererLiveness()
            if viewport?.window != nil { applyOutput() }
        }

        private func updateRendererLiveness() {
            guard let view = viewport else {
                service.setRendererLive(inputOwner, live: false)
                return
            }
            let isLive = view.window != nil && state.surface != nil && !(view.cellSize == nil && view.bounds.isEmpty)
            service.setRendererLive(inputOwner, live: isLive)
        }

        func terminalDidAttachSurface(_ surface: TerminalSurface) {
            state.terminalDidAttachSurface(surface)
            updateRendererLiveness()
            generation += 1; revision = -1; engineGrid = nil
            hoveredLinkURL = nil
            viewport?.renderer.clearTouchSelection()
            viewport?.resetDocument()
        }
        func terminalDidDetachSurface() {
            viewport?.stopScrolling()
            clearCommittedDraftHold()
            state.terminalDidDetachSurface()
            if !rebuildingStyle { updateRendererLiveness() }
            generation += 1; engineGrid = nil
            hoveredLinkURL = nil
            viewport?.renderer.clearTouchSelection()
        }
        func terminalDidResize(_ size: TerminalGridMetrics) {
            guard let view = viewport else { return }
            let scale = view.renderer.contentScaleFactor
            guard size.cellWidthPixels > 0, size.cellHeightPixels > 0, scale > 0, scale.isFinite else { return }
            view.cellSize = CGSize(width: CGFloat(size.cellWidthPixels) / scale, height: CGFloat(size.cellHeightPixels) / scale)
            view.setGrid(columns: service.columns, rows: service.rows)
        }

        private var scrollRoute: TerminalScrollRoute {
            stream.inputModes.scrollRoute(canInput: service.canInput)
        }
        private func synchronizeScrollRoute() { viewport?.setScrollRoute(scrollRoute) }
        func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
            state.terminalDidUpdateScrollbar(scrollbar)
            viewport?.updateScrollbar(scrollbar)
            synchronizeScrollRoute()
        }
        func applyOutput() {
            guard let view = viewport else { return }
            synchronizeScrollRoute()
            view.setGrid(columns: service.columns, rows: service.rows)
            guard state.surface != nil, view.cellSize != nil,
                  engineGrid == TerminalGrid(columns: service.columns, rows: service.rows) else { return }
            let through = service.outputStart + service.output.count
            guard revision != service.revision || consumed < through else { return }
            if revision != service.revision {
                clearCommittedDraftHold()
                view.renderer.clearTouchSelection()
                view.resetDocument()
                session.receive("\u{1B}c")
                stream = TerminalByteStream()
                if let context = service.parserContext {
                    feed(service.replay[..<context.split])
                    stream.restorePreceding(context.preceding)
                    feed(service.replay[context.split...])
                } else { feed(service.replay[...]) }
                consumed = through
                revision = service.revision
            } else {
                let offset = max(0, consumed - service.outputStart)
                feed(service.output[offset...])
                consumed = through
            }
            synchronizeScrollRoute()
            let revision = revision, generation = generation, session = session, wait = waitForOutput
            // The backlog excludes the in-flight parse; only the completion barrier can release credit.
            parseQueue.async { [weak self] in
                guard wait(session) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation, service.revision == revision else { return }
                    let viewportHasVisiblePaint: Bool? = service.tracksStartupActivity
                        ? session.readViewportText().map(TerminalActivityTracker.hasVisibleText)
                        : nil
                    service.appliedOutput(through: through, viewportHasVisiblePaint: viewportHasVisiblePaint)
                    self.clearCommittedDraftHoldIfEchoed(revision: revision, through: through)
                    self.synchronizeScrollRoute()
                }
            }
        }
        private func feed(_ bytes: ArraySlice<UInt8>) {
            let before = stream.inputModes
            let translated = stream.feed(bytes, maxRepeat: service.columns * service.rows * 2)
            let reset = stream.takeReset()
            if reset || before != stream.inputModes { viewport?.stopScrolling() }
            if reset { viewport?.renderer.clearTouchSelection() }
            if !translated.isEmpty { session.receive(Data(translated)) }
        }
        private func cell(at point: CGPoint) -> (column: Int, row: Int, x: Int, y: Int)? {
            guard let view = viewport, point.x.isFinite, point.y.isFinite,
                  let cell = view.cellSize,
                  cell.width > 0, cell.height > 0,
                  cell.width.isFinite, cell.height.isFinite
            else { return nil }
            let scale = view.renderer.contentScaleFactor
            guard scale > 0, scale.isFinite else { return nil }
            return (min(service.columns - 1, max(0, Int(point.x / cell.width))), min(service.rows - 1, max(0, Int(point.y / cell.height))),
                    min(Int(view.renderer.bounds.width * scale) - 1, max(0, Int(point.x * scale))),
                    min(Int(view.renderer.bounds.height * scale) - 1, max(0, Int(point.y * scale))))
        }
        func terminalDidUpdateHoverLink(_ url: String?) {
            hoveredLinkURL = url
        }
        func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
            guard let target = Self.eligibleWebURL(from: url) else { return }
            openURL(target)
        }
        static func eligibleWebURL(from raw: String) -> URL? {
            guard !raw.isEmpty,
                  !raw.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
                  let url = URL(string: raw),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host,
                  !host.isEmpty
            else {
                return nil
            }
            return url
        }
        // Ghostty's iOS slice uses `.ctrl` (and Shift under mouse capture) for `link-url`; reset to (-1, -1) between probes so coordinates are never deduplicated.
        private static let linkProbeModifiers: [GhosttyTerminal.TerminalInputModifiers] = [
            .ctrl,
            [.ctrl, .shift],
            .super_,
            [.super_, .shift],
        ]
        private func probeLinkURL(at point: CGPoint) -> URL? {
            guard state.isSurfaceVisible,
                  let view = viewport,
                  view.renderer.bounds.contains(point),
                  let surface = state.surface
            else { return nil }
            hoveredLinkURL = nil
            defer {
                surface.sendMousePos(x: -1, y: -1, modifiers: [])
                state.controller.tick()
                hoveredLinkURL = nil
            }
            for modifiers in Self.linkProbeModifiers {
                hoveredLinkURL = nil
                surface.sendMousePos(x: -1, y: -1, modifiers: [])
                surface.sendMousePos(x: Double(point.x), y: Double(point.y), modifiers: modifiers)
                state.controller.tick()
                guard let hovered = hoveredLinkURL else { continue }
                return Self.eligibleWebURL(from: hovered)
            }
            return nil
        }
        /// Opens an eligible web link at `point`, or forwards a left click when the program captures mouse input while controlled here.
        func click(at point: CGPoint) -> Bool {
            if viewport?.renderer.dismissSelectionOrMenuIfNeeded() == true { return false }
            if let url = probeLinkURL(at: point) {
                openURL(url)
                return true
            }
            guard state.isMouseCaptured, stream.inputModes.mouseReporting else { return false }
            if service.canInput, let cell = cell(at: point) {
                service.send(stream.inputModes.click(column: cell.column, row: cell.row, pixelX: cell.x, pixelY: cell.y), allowed: true, returnsToLatest: false)
            }
            return true
        }
        func scroll(lines: Int, at point: CGPoint) {
            guard lines != 0, service.encodeKeyOwner == inputOwner else { return }
            let route = scrollRoute, modes = stream.inputModes
            let bytes: [UInt8]
            switch route {
            case .history: return
            case .wheel:
                guard let cell = cell(at: point) else { return }
                bytes = modes.wheel(lines: lines, column: cell.column, row: cell.row, pixelX: cell.x, pixelY: cell.y)
            case .arrows:
                bytes = modes.alternateScroll(lines: lines)
            }
            service.sendScroll(bytes) { [weak self] in
                guard let self, let view = viewport, view.window != nil, view.isUserInteractionEnabled,
                      service.encodeKeyOwner == inputOwner, state.surface != nil, !view.renderer.hasActiveSelectionOrMenu else { return false }
                // SwiftUI may not have applied the latest mode change yet.
                if consumed < service.outputStart + service.output.count { applyOutput() }
                return revision == service.revision && consumed == service.outputStart + service.output.count
                    && stream.inputModes == modes && scrollRoute == route
            }
        }
        func close() {
            generation += 1
            clearCommittedDraftHold()
            service.setRendererLive(inputOwner, live: false)
            if service.encodeKeyOwner == inputOwner {
                service.encodeKey = nil
                service.encodePaste = nil
                service.drawDraft = nil
                service.holdCommittedDraft = nil
                service.onInputWriteSubmitted = nil
                service.clearSelection = nil
                service.onCanInputChange = nil
                service.returnToLatest = nil
                service.cancelScroll()
                service.stopScrolling = nil
                service.encodeKeyOwner = nil
            }
            state.isSurfaceVisible = false
            hoveredLinkURL = nil
            openURL = { _ in }
            viewport?.onTap = nil
            viewport?.renderer.clearTouchSelection()
            viewport?.renderer.setSurfaceVisible(false)
            viewport?.stopScrolling()
            viewport?.renderer.onLongPressBegan = nil
            viewport?.renderer.onScroll = nil
            viewport?.renderer.onScrollCancelled = nil
            viewport?.renderer.onPaste = nil
            viewport?.renderer.canPaste = { false }
            viewport?.renderer.readText = nil
            viewport?.renderer.controller = nil
            viewport?.renderer.delegate = nil
        }
    }
}

final class GhosttyViewport: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    static let contentInsets = UIEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)

    static func insetSize(for size: CGSize) -> CGSize {
        CGSize(
            width: max(0, size.width - contentInsets.left - contentInsets.right),
            height: max(0, size.height - contentInsets.top - contentInsets.bottom)
        )
    }

    let renderer: DisplayTerminalView
    let documentView: UIScrollView = TerminalDocumentScrollView()
    private let content = UIView()
    var cellSize: CGSize? {
        didSet { if cellSize != oldValue { stopScrolling() } }
    }
    var onGrid: ((TerminalGrid) -> Void)?
    var onLayout: (() -> Void)?
    var onWindowChange: (() -> Void)?
    private var columns = 120
    private var rows = 40
    private var lastGrid: TerminalGrid?
    private var scrollbar = TerminalScrollbar(total: 0, offset: 0, len: 0)
    private var awaitingScrollbar = false
    private var lastSentRow: UInt64?
    private var synchronizing = false
    private var documentActive = false
    private var documentCoasting = false
    private var scrollRoute: TerminalScrollRoute = .history
    private var programRoute: Bool { scrollRoute != .history }
    private var tapBeganWithSelection = false
    var onTap: ((CGPoint) -> Void)?
    var onPinchFontSize: ((Int) -> Void)?
    var onDocumentRow: ((UInt64) -> Void)?
    var currentFontSize: Double = 12
    private var pinchStartFontSize: Double?
    private var tapRecognizer: UITapGestureRecognizer?
    private var pinchRecognizer: UIPinchGestureRecognizer?

    private var appliedTheme: TerminalThemeID?

    func applyTheme(_ theme: TerminalThemeID) {
        guard appliedTheme != theme else { return }
        appliedTheme = theme
        backgroundColor = UIColor(hex: theme.terminal.background)
        tintColor = UIColor(hex: theme.ui.accent)
        renderer.tintColor = tintColor
        if renderer.hasTouchSelection { renderer.setNeedsLayout() }
    }

    init(renderer: DisplayTerminalView) {
        self.renderer = renderer
        super.init(frame: .zero)
        clipsToBounds = true
        if let document = documentView as? TerminalDocumentScrollView {
            document.shouldBeginPan = { [weak renderer] pan in
                guard let renderer else { return true }
                return !renderer.shouldSuppressScrollPan(pan)
            }
            document.isSelectionHandleView = { [weak renderer] view in
                renderer?.isSelectionHandle(view) == true
            }
        }
        documentView.delegate = self
        documentView.contentInsetAdjustmentBehavior = .never
        documentView.showsVerticalScrollIndicator = false
        documentView.showsHorizontalScrollIndicator = false
        documentView.scrollsToTop = false
        documentView.alwaysBounceHorizontal = false
        documentView.isDirectionalLockEnabled = true
        documentView.delaysContentTouches = false
        documentView.accessibilityElementsHidden = false
        documentView.panGestureRecognizer.maximumNumberOfTouches = 1
        documentView.panGestureRecognizer.allowedTouchTypes = [UITouch.TouchType.direct, .indirect, .indirectPointer].map { NSNumber(value: $0.rawValue) }
        documentView.panGestureRecognizer.allowedScrollTypesMask = [.continuous, .discrete]
        addSubview(documentView)
        documentView.addSubview(content)
        content.addSubview(renderer)
        let observer = TerminalTouchObserver()
        observer.cancelsTouchesInView = false
        observer.delaysTouchesBegan = false
        observer.delaysTouchesEnded = false
        addGestureRecognizer(observer)
        NotificationCenter.default.addObserver(self, selector: #selector(stopScrolling), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stopScrolling), name: UIApplication.didEnterBackgroundNotification, object: nil)
        renderer.onLongPressBegan = { [weak self] in
            self?.renderer.momentumCatchAt = nil
            self?.stopScrolling()
        }
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.cancelsTouchesInView = true
        addGestureRecognizer(pinch)
        pinchRecognizer = pinch
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        tap.require(toFail: pinch)
        if let longPress = renderer.selectionLongPressRecognizer {
            tap.require(toFail: longPress)
        }
        addGestureRecognizer(tap)
        tapRecognizer = tap
    }
    required init?(coder: NSCoder) { nil }
    private var geometry: TerminalScrollDocument {
        let height = cellSize?.height ?? 16
        return TerminalScrollDocument(
            scrollbar: scrollbar,
            rowHeight: height > 0 && height.isFinite ? height : 16,
            viewportHeight: bounds.height
        )
    }
    func resetDocument() {
        stopScrolling()
        awaitingScrollbar = false; lastSentRow = nil
        scrollbar = TerminalScrollbar(total: 0, offset: 0, len: 0)
        synchronizeDocument()
    }
    func updateScrollbar(_ value: TerminalScrollbar) {
        let changed = value != scrollbar
        if changed { awaitingScrollbar = false }
        scrollbar = value
        synchronizeDocument()
        if changed, renderer.hasTouchSelection {
            renderer.setNeedsLayout()
            renderer.layoutIfNeeded()
        }
    }
    func setScrollRoute(_ route: TerminalScrollRoute) {
        guard scrollRoute != route else { return }
        stopScrolling()
        scrollRoute = route
        awaitingScrollbar = false
        lastSentRow = scrollbar.offset
        applyRoute()
        synchronizeDocument()
    }
    private func applyRoute() {
        documentView.isScrollEnabled = !programRoute
        renderer.setScrollRoute(scrollRoute)
    }
    func setGrid(columns: Int, rows: Int) {
        if self.columns != columns || self.rows != rows { stopScrolling() }
        self.columns = columns; self.rows = rows
        positionRenderer()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopScrolling() }
        onWindowChange?()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if documentView.frame != bounds {
            stopScrolling()
            documentView.frame = bounds
        }
        synchronizeDocument()
        positionRenderer()
        onLayout?()
    }
    private func synchronizeDocument() {
        synchronizing = true
        let size = CGSize(width: max(1, bounds.width), height: max(1, geometry.contentHeight))
        if documentView.contentSize != size { documentView.contentSize = size; content.frame.size = size }
        if !documentActive, !awaitingScrollbar {
            lastSentRow = scrollbar.offset
            documentView.setContentOffset(CGPoint(x: 0, y: geometry.offset(for: scrollbar.offset)), animated: false)
        }
        synchronizing = false
        positionRenderer()
    }
    private func positionRenderer() {
        let cell = cellSize.flatMap { $0.width > 0 && $0.height > 0 && $0.width.isFinite && $0.height.isFinite ? $0 : nil } ?? CGSize(width: 8, height: 16)
        let scale = max(1, renderer.contentScaleFactor)
        // A fraction of a pixel avoids flooring a repeating point fraction one pixel short.
        let size = CGSize(width: (CGFloat(columns) * cell.width * scale + 0.25) / scale,
                          height: (CGFloat(rows) * cell.height * scale + 0.25) / scale)
        let inset = Self.insetSize(for: bounds.size)
        // Center only leftover sub-cell slack; wider passive desktop grids stay anchored at the leading inset.
        let originX = Self.contentInsets.left + floor((max(0, inset.width - size.width) / 2) * scale) / scale
        let originY = documentView.contentOffset.y + bounds.height - Self.contentInsets.bottom - size.height
        renderer.frame = CGRect(origin: CGPoint(x: originX, y: originY), size: size)
        renderer.rowHeight = cell.height
        renderer.layoutIfNeeded()
        guard let cellSize, cellSize.width > 0, cellSize.height > 0, inset.width > 0, inset.height > 0 else { return }
        let grid = TerminalGrid(size: inset, cellSize: cellSize)
        if lastGrid != grid {
            lastGrid = grid
            DispatchQueue.main.async { [weak self] in self?.onGrid?(grid) }
        }
    }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if documentCoasting || scrollView.isDecelerating { renderer.recordDragCatch() }
        renderer.dismissBlankMenuIfNeeded()
        documentActive = true
        documentCoasting = false
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        positionRenderer()
        guard documentActive, !programRoute, !synchronizing else { return }
        let row = geometry.row(at: scrollView.contentOffset.y)
        guard row != lastSentRow else { return }
        lastSentRow = row
        awaitingScrollbar = row != scrollbar.offset
        onDocumentRow?(row)
        _ = renderer.scrollToRow(UInt(row))
        renderer.requestScrollFrame()
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        renderer.dragCatchPending = false
        documentCoasting = decelerate
        if !decelerate { documentActive = false; synchronizeDocument() }
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        documentCoasting = false
        documentActive = false
        synchronizeDocument()
    }
    /// Typing returns to the bottom. Ghostty's keystroke setting never fires here, because keys bypass the surface.
    func returnToLatest() {
        let geometry = geometry
        // The document leads the scrollbar callback by up to a frame while scrolling.
        guard !programRoute, min(scrollbar.offset, geometry.row(at: documentView.contentOffset.y)) < geometry.maxRow else { return }
        stopScrolling()
        _ = renderer.scrollToRow(UInt(geometry.maxRow))
        renderer.requestScrollFrame()
    }
    @objc func stopScrolling() {
        documentActive = false
        documentCoasting = false
        synchronizing = true
        documentView.stopScrollingAndZooming()
        documentView.panGestureRecognizer.isEnabled = false
        documentView.panGestureRecognizer.isEnabled = !programRoute
        synchronizing = false
        renderer.stopScrolling()
    }
    func touchDown(at point: CGPoint, multiple: Bool) {
        if multiple {
            stopScrolling()
            return
        }
        if renderer.dragCatchPending {
            renderer.dragCatchPending = false
        } else {
            renderer.momentumCatchAt = nil
            if !catchMomentum(at: CACurrentMediaTime()) { renderer.onScrollCancelled?() }
        }
        renderer.touchOrigin = point
    }
    @discardableResult func catchMomentum(at time: TimeInterval) -> Bool {
        guard documentCoasting || documentView.isDecelerating || renderer.isCoasting else { return false }
        renderer.momentumCatchAt = time
        documentActive = false
        documentCoasting = false
        synchronizing = true
        documentView.stopScrollingAndZooming()
        synchronizing = false
        renderer.catchMomentum()
        return true
    }
    func consumeMomentumCatch(at time: TimeInterval) -> Bool {
        guard let caught = renderer.momentumCatchAt else { return false }
        renderer.momentumCatchAt = nil
        return time >= caught
    }
    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        handlePinch(state: recognizer.state, scale: recognizer.scale)
    }
    static func pinchedFontSize(from startingSize: Double, scale: CGFloat) -> Int {
        guard scale.isFinite && scale > 0 else { return Int(TerminalPreferences.clampFontSize(startingSize)) }
        return Int(TerminalPreferences.clampFontSize(startingSize * Double(scale)))
    }
    func handlePinch(state: UIGestureRecognizer.State, scale: CGFloat) {
        switch state {
        case .began:
            renderer.clearTouchSelection()
            stopScrolling()
            pinchStartFontSize = currentFontSize
        case .ended:
            let base = pinchStartFontSize ?? currentFontSize
            pinchStartFontSize = nil
            let next = Self.pinchedFontSize(from: base, scale: scale)
            if next != Int(currentFontSize.rounded()) {
                onPinchFontSize?(next)
            }
        case .cancelled, .failed:
            pinchStartFontSize = nil
        default:
            break
        }
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tapRecognizer {
            if renderer.isSelectionHandle(touch.view) { return false }
            tapBeganWithSelection = renderer.hasActiveSelectionOrMenu
        }
        return true
    }
    @objc private func tapped() { handleTap(at: CACurrentMediaTime(), point: tapRecognizer?.location(in: renderer) ?? .zero) }
    func handleTap(at time: TimeInterval, point: CGPoint = .zero) {
        let hadSelection = tapBeganWithSelection || renderer.hasActiveSelectionOrMenu
        tapBeganWithSelection = false
        guard !consumeMomentumCatch(at: time) else { return }
        if hadSelection {
            renderer.clearTouchSelection()
            return
        }
        onTap?(point)
    }
}

// Observe the very first location and additional fingers even after a scroll view takes the pan.
final class TerminalTouchObserver: UIGestureRecognizer {
    private var activeTouches: Set<ObjectIdentifier> = []
    override func reset() { super.reset(); activeTouches.removeAll() }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let viewport = view as? GhosttyViewport, let touch = touches.first else { return }
        activeTouches.formUnion(touches.map(ObjectIdentifier.init))
        viewport.touchDown(at: touch.location(in: viewport.renderer), multiple: activeTouches.count > 1)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        (view as? GhosttyViewport)?.stopScrolling()
        finish(touches)
    }
    private func finish(_ touches: Set<UITouch>) {
        activeTouches.subtract(touches.map(ObjectIdentifier.init))
        guard activeTouches.isEmpty else { return }
        let renderer = (view as? GhosttyViewport)?.renderer
        renderer?.touchOrigin = nil
        renderer?.dragCatchPending = false
        state = .failed
    }
}

final class DisplayTerminalView: UITerminalView, UIScrollViewDelegate {
    var readText: (() -> String?)?
    var canPaste: () -> Bool = { false }
    var onSystemPaste: (() -> Void)?
    var onPaste: ((String) -> Void)?
    var onLongPressBegan: (() -> Void)?
    var onScroll: ((Int, CGPoint) -> Void)?
    var onScrollCancelled: (() -> Void)?
    var touchOrigin: CGPoint? {
        didSet { if scrolling, let touchOrigin { scrollPoint = touchOrigin } }
    }
    var momentumCatchAt: TimeInterval?
    var dragCatchPending = false

    // UIKit can start the next drag before the ancestor sees the same touch.
    func recordDragCatch() {
        momentumCatchAt = CACurrentMediaTime()
        dragCatchPending = true
    }
    private var scrollRoute: TerminalScrollRoute = .history
    private var programScrolling: Bool { scrollRoute != .history }
    private(set) var isBlankMenuPresented = false
    private(set) var lastBuiltMenuTitles: [String] = []
    private(set) var menuBuildCount = 0
    private var suppressMenuBuildTracking = false
    private var selectedTextSnapshot: String?
    var isCoasting: Bool { motion.isCoasting }
    var scrollTime: () -> TimeInterval = CACurrentMediaTime
    var rowHeight: CGFloat = 16
    let scrollDriver = TerminalScrollDriver()
    private var motion = TerminalScrollMotion()
    private var lastOffsetY: CGFloat = 0
    private var scrollPoint = CGPoint.zero
    private var scrolling = false
    private var recentering = false
    private(set) var scrollFrame: CADisplayLink?
    override var canBecomeFirstResponder: Bool { false }
    override func toggleSoftwareKeyboard() {}
    override func setSurfaceVisible(_ visible: Bool) {
        super.setSurfaceVisible(visible)
        configureSelectionRecognizers()
    }
    override var usesInlineTextSelection: Bool {
        didSet {
            if !usesInlineTextSelection {
                selectedTextSnapshot = nil
            }
            configureSelectionRecognizers()
        }
    }
    var selectionLongPressRecognizer: UILongPressGestureRecognizer? {
        gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.first
    }
    private var activeEditMenuInteraction: UIEditMenuInteraction? {
        interactions.compactMap { $0 as? UIEditMenuInteraction }.first
    }
    var hasTouchSelection: Bool {
        super.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil)
    }
    var hasActiveSelectionOrMenu: Bool {
        hasTouchSelection || isBlankMenuPresented
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.contains(where: { isSelectionHandle($0.view) }) {
            isBlankMenuPresented = false
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override var accessibilityValue: String? {
        get { readText?() }
        set { super.accessibilityValue = newValue }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        usesInlineTextSelection = true
        configureSelectionRecognizers()
        interactions.filter { !($0 is UIEditMenuInteraction) }.forEach { removeInteraction($0) }
        selectionLongPressRecognizer?.addTarget(self, action: #selector(handleSelectionLongPress(_:)))
        scrollDriver.delegate = self
        scrollDriver.shouldBeginPan = { [weak self] pan in
            guard let self else { return false }
            return self.programScrolling && !self.hasTouchSelection && !self.shouldSuppressScrollPan(pan)
        }
        scrollDriver.backgroundColor = .clear
        scrollDriver.contentInsetAdjustmentBehavior = .never
        scrollDriver.showsVerticalScrollIndicator = false
        scrollDriver.showsHorizontalScrollIndicator = false
        scrollDriver.scrollsToTop = false
        scrollDriver.isDirectionalLockEnabled = true
        scrollDriver.bounces = false
        scrollDriver.accessibilityElementsHidden = true
        addSubview(scrollDriver)
        let pan = scrollDriver.panGestureRecognizer
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [UITouch.TouchType.direct, .indirect, .indirectPointer].map { NSNumber(value: $0.rawValue) }
        pan.allowedScrollTypesMask = [.continuous, .discrete]
        pan.delaysTouchesBegan = false
        pan.isEnabled = false
        addGestureRecognizer(pan)
        isAccessibilityElement = true
        accessibilityIdentifier = "terminal.renderer"
    }
    override var accessibilityLabel: String? {
        get { super.accessibilityLabel ?? AppLocale.string("Terminal, scroll to explore output") }
        set { super.accessibilityLabel = newValue }
    }
    private func configureSelectionRecognizers() {
        for recognizer in gestureRecognizers ?? [] where recognizer !== scrollDriver.panGestureRecognizer {
            if recognizer is UILongPressGestureRecognizer {
                if !recognizer.isEnabled { recognizer.isEnabled = true }
            } else if recognizer.isEnabled {
                recognizer.isEnabled = false
            }
        }
    }
    func isSelectionHandle(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current, candidate !== self {
            if candidate.accessibilityIdentifier == "terminal.selection.start"
                || candidate.accessibilityIdentifier == "terminal.selection.end"
            {
                return true
            }
            current = candidate.superview
        }
        return false
    }
    func isPointOnSelectionHandle(_ point: CGPoint) -> Bool {
        guard hasTouchSelection, let hit = super.hitTest(point, with: nil), hit !== self else { return false }
        return isSelectionHandle(hit)
    }
    func shouldSuppressScrollPan(_ pan: UIPanGestureRecognizer) -> Bool {
        if let longPress = selectionLongPressRecognizer, longPress.state == .began || longPress.state == .changed {
            return true
        }
        if hasTouchSelection, isPointOnSelectionHandle(pan.location(in: self)) {
            isBlankMenuPresented = false
            return true
        }
        return false
    }
    func inputAvailabilityDidChange(_ canInput: Bool) {
        if !canInput, isBlankMenuPresented {
            clearTouchSelection()
            return
        }
        if hasTouchSelection {
            activeEditMenuInteraction?.reloadVisibleMenu()
        }
    }
    func dismissBlankMenuIfNeeded() {
        guard isBlankMenuPresented else { return }
        clearTouchSelection()
    }
    @discardableResult
    func dismissSelectionOrMenuIfNeeded() -> Bool {
        guard hasActiveSelectionOrMenu else { return false }
        clearTouchSelection()
        return true
    }
    func clearTouchSelection() {
        let hadState = hasTouchSelection || isBlankMenuPresented || selectedTextSnapshot != nil
        isBlankMenuPresented = false
        selectedTextSnapshot = nil
        guard hadState, usesInlineTextSelection else { return }
        usesInlineTextSelection = false
        usesInlineTextSelection = true
    }
    func hasVisibleText(at point: CGPoint) -> Bool {
        guard let cell = viewportCell(at: point), let viewport = readText?() else { return false }
        return Self.rowHasVisibleText(in: viewport, row: cell.row, column: cell.column)
    }
    @discardableResult
    func beginLongPressSelection(at point: CGPoint) -> Bool {
        onLongPressBegan?()
        guard hasVisibleText(at: point) else {
            clearTouchSelection()
            guard canPaste() else { return false }
            isBlankMenuPresented = true
            return false
        }
        isBlankMenuPresented = false
        selectedTextSnapshot = nil
        if let action = super.touchMenuItems(for: .init(sourcePoint: point))
            .compactMap({ $0 as? UIAction })
            .first(where: { $0.identifier.rawValue == "terminal.select" })
        {
            action.performWithSender(nil, target: nil)
            flushPendingTouchSelectionAction(at: point)
        } else {
            super.select(nil)
        }
        if hasTouchSelection, selectedTextSnapshot == nil {
            captureSelectionMenuSnapshot(at: point)
        }
        return hasTouchSelection
    }
    @discardableResult
    func selectAllBuffer(at point: CGPoint = .zero) -> Bool {
        onLongPressBegan?()
        isBlankMenuPresented = false
        selectedTextSnapshot = nil
        if let action = super.touchMenuItems(for: .init(sourcePoint: point))
            .compactMap({ $0 as? UIAction })
            .first(where: { $0.identifier.rawValue == "terminal.selectAll" })
        {
            action.performWithSender(nil, target: nil)
            flushPendingTouchSelectionAction(at: point)
        } else {
            super.selectAll(nil)
        }
        if hasTouchSelection, selectedTextSnapshot == nil {
            captureSelectionMenuSnapshot(at: point)
        }
        return hasTouchSelection
    }
    func currentTouchMenu(at point: CGPoint = .zero, suggestedActions: [UIMenuElement] = []) -> UIMenu? {
        let identifier = (hasTouchSelection ? "terminal.touchSelection" : "terminal.touchMenu") as NSString
        let interaction = UIEditMenuInteraction(delegate: self)
        return editMenuInteraction(
            interaction,
            menuFor: UIEditMenuConfiguration(identifier: identifier, sourcePoint: point),
            suggestedActions: suggestedActions
        )
    }
    private func captureSelectionMenuSnapshot(at point: CGPoint) {
        suppressMenuBuildTracking = true
        defer { suppressMenuBuildTracking = false }
        _ = currentTouchMenu(at: point)
    }
    private func currentSelectionStartColumn() -> Int {
        guard let handle = findSelectionSubview(identifier: "terminal.selection.start", in: self) else {
            return 0
        }
        let handleMidX = convert(CGPoint(x: handle.bounds.midX, y: handle.bounds.midY), from: handle).x
        return viewportCell(at: CGPoint(x: max(0, handleMidX + 0.5), y: 0.5))?.column ?? 0
    }
    private func findSelectionSubview(identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews {
            if let match = findSelectionSubview(identifier: identifier, in: child) { return match }
        }
        return nil
    }
    static func cleanedSelectionText(_ selectedText: String, startColumn: Int) -> String {
        TerminalCopyText.clean(selectedText, startColumn: max(0, startColumn))
    }
    private func performSelectAll(at point: CGPoint) {
        guard selectAllBuffer(at: point) else { return }
        activeEditMenuInteraction?.reloadVisibleMenu()
        activeEditMenuInteraction?.updateVisibleMenuPosition(animated: true)
    }
    private func flushPendingTouchSelectionAction(at point: CGPoint) {
        let interaction = UIEditMenuInteraction(delegate: self)
        editMenuInteraction(
            interaction,
            willDismissMenuFor: UIEditMenuConfiguration(identifier: "terminal.touchMenu" as NSString, sourcePoint: point),
            animator: ImmediateEditMenuAnimator()
        )
    }
    @objc private func handleSelectionLongPress(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            guard hasVisibleText(at: point) else { return }
            isBlankMenuPresented = false
            selectedTextSnapshot = nil
        case .ended, .cancelled, .failed:
            if hasTouchSelection, selectedTextSnapshot == nil {
                captureSelectionMenuSnapshot(at: point)
            }
        default:
            break
        }
    }
    private func recordBuiltMenu(_ items: [UIMenuElement]) {
        guard !suppressMenuBuildTracking else { return }
        lastBuiltMenuTitles = items.map(\.title)
        menuBuildCount += 1
    }
    override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
        let items: [UIMenuElement] = canPaste() ? [makePasteAction()] : []
        recordBuiltMenu(items)
        return items
    }
    override func touchSelectionMenuItems(for context: TerminalTouchSelectionMenuContext) -> [UIMenuElement] {
        let snapshot = Self.cleanedSelectionText(context.selectedText, startColumn: currentSelectionStartColumn())
        selectedTextSnapshot = snapshot
        var items: [UIMenuElement] = [
            makeCopyAction(snapshot: snapshot),
            makeSelectAllAction(at: context.sourcePoint),
        ]
        if canPaste() {
            items.append(makePasteAction())
        }
        recordBuiltMenu(items)
        return items
    }
    private func makeCopyAction(snapshot: String) -> UIAction {
        UIAction(title: AppLocale.string("Copy"), identifier: UIAction.Identifier("terminal.copy")) { [weak self] _ in
            _ = self?.copySnapshotToPasteboard(snapshot)
        }
    }
    private func makeSelectAllAction(at point: CGPoint) -> UIAction {
        UIAction(
            title: AppLocale.string("Select All"),
            identifier: UIAction.Identifier("terminal.selectAll"),
            attributes: [.keepsMenuPresented]
        ) { [weak self] _ in
            self?.performSelectAll(at: point)
        }
    }
    private func makePasteAction() -> UIAction {
        UIAction(title: AppLocale.string("Paste"), identifier: UIAction.Identifier("terminal.paste")) { [weak self] _ in
            self?.paste(nil)
        }
    }
    @discardableResult
    private func copySnapshotToPasteboard(_ snapshot: String) -> Bool {
        isBlankMenuPresented = false
        guard !snapshot.isEmpty else { return false }
        UIPasteboard.general.string = snapshot
        clearTouchSelection()
        return true
    }
    @discardableResult
    override func copySelectedTextToPasteboard() -> Bool {
        isBlankMenuPresented = false
        if hasTouchSelection, let snapshot = selectedTextSnapshot {
            return copySnapshotToPasteboard(snapshot)
        }
        selectedTextSnapshot = nil
        return super.copySelectedTextToPasteboard()
    }
    override func copy(_ sender: Any?) {
        _ = copySelectedTextToPasteboard()
    }
    override func selectAll(_ sender: Any?) {
        _ = selectAllBuffer(at: .zero)
    }
    override func paste(_ sender: Any?) {
        let allowed = canPaste()
        clearTouchSelection()
        if allowed, let onSystemPaste { onSystemPaste(); return }
        guard allowed, let text = UIPasteboard.general.string, !text.isEmpty else { return }
        onPaste?(text)
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) || action == #selector(selectAll(_:)) {
            return hasTouchSelection
        }
        if action == #selector(paste(_:)) {
            return canPaste()
        }
        return false
    }
    static func rowHasVisibleText(in viewport: String, row: Int, column: Int) -> Bool {
        guard row >= 0, column >= 0 else { return false }
        let lines = viewport.split(separator: "\n", omittingEmptySubsequences: false)
        guard row < lines.count else { return false }
        var currentColumn = 0
        for character in lines[row] {
            let width = cellWidth(of: character)
            if column < currentColumn + width {
                return !character.isWhitespace
            }
            currentColumn += width
        }
        return false
    }
    private static func cellWidth(of character: Character) -> Int {
        if character.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }) {
            return 2
        }
        guard let scalar = character.unicodeScalars.first else { return 1 }
        switch scalar.value {
        case 0x1100 ... 0x115F, 0x2329 ... 0x232A,
             0x2E80 ... 0x303E, 0x3040 ... 0x33BF,
             0x3400 ... 0x4DBF, 0x4E00 ... 0xA4CF,
             0xA960 ... 0xA97C, 0xAC00 ... 0xD7A3,
             0xF900 ... 0xFAFF, 0xFE10 ... 0xFE19,
             0xFE30 ... 0xFE6F, 0xFF01 ... 0xFF60,
             0xFFE0 ... 0xFFE6, 0x1F000 ... 0x1FAFF,
             0x20000 ... 0x3FFFD:
            return 2
        default:
            return 1
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let content = CGSize(width: max(1, bounds.width), height: max(1, bounds.height) * 9)
        if scrollDriver.frame != bounds || scrollDriver.contentSize != content {
            stopScrolling()
            recentering = true
            scrollDriver.frame = bounds
            scrollDriver.contentSize = content
            recentering = false
        }
        recenterIfIdle()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            isBlankMenuPresented = false
            stopScrolling()
        }
    }
    func setScrollRoute(_ route: TerminalScrollRoute) {
        if scrollRoute != route { stopScrolling() }
        scrollRoute = route
        scrollDriver.panGestureRecognizer.isEnabled = programScrolling
    }
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === scrollDriver.panGestureRecognizer {
            return programScrolling && !hasTouchSelection && !shouldSuppressScrollPan(scrollDriver.panGestureRecognizer)
        }
        if gestureRecognizer === selectionLongPressRecognizer {
            guard momentumCatchAt == nil, super.gestureRecognizerShouldBegin(gestureRecognizer) else { return false }
            let point = gestureRecognizer.location(in: self)
            onLongPressBegan?()
            if hasVisibleText(at: point) {
                isBlankMenuPresented = false
                return true
            }
            clearTouchSelection()
            guard canPaste() else { return false }
            isBlankMenuPresented = true
            return true
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard programScrolling, !hasTouchSelection else { return }
        if isCoasting || scrollView.isDecelerating { recordDragCatch() }
        dismissBlankMenuIfNeeded()
        onScrollCancelled?()
        motion = TerminalScrollMotion()
        lastOffsetY = scrollView.contentOffset.y
        let pan = scrollView.panGestureRecognizer
        let point = pan.location(in: self)
        scrollPoint = touchOrigin ?? point
        scrolling = true
        if scrollRoute == .wheel, pan.numberOfTouches == 1, let touchOrigin {
            // UIKit excludes the distance traveled before the pan was recognized.
            let initial = point.y - touchOrigin.y - pan.translation(in: self).y
            advanceScroll(by: initial)
        }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrolling, programScrolling, !recentering else { return }
        let delta = lastOffsetY - scrollView.contentOffset.y
        lastOffsetY = scrollView.contentOffset.y
        advanceScroll(by: delta)
    }
    private func advanceScroll(by delta: CGFloat) {
        guard scrollDriver.panGestureRecognizer.numberOfTouches <= 1, !hasActiveSelectionOrMenu else {
            stopScrolling()
            return
        }
        let step = motion.move(delta: delta, rowHeight: rowHeight, route: scrollRoute, at: scrollTime())
        if step.reversed { onScrollCancelled?() }
        if step.lines != 0 { onScroll?(step.lines, scrollPoint) }
        if step.finished { finishScrolling() }
    }
    private func beginWheelCoast() -> Bool {
        guard scrollRoute == .wheel, rowHeight > 0 else { return false }
        return motion.coast(at: scrollTime(), viewportRows: max(1, Int(bounds.height / rowHeight)))
    }
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if !beginWheelCoast() {
            scrolling = false
            targetContentOffset.pointee = scrollView.contentOffset
        }
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        dragCatchPending = false
        if scrolling && scrollView.panGestureRecognizer.state == .cancelled {
            stopScrolling()
        } else if !scrolling || !decelerate || !beginWheelCoast() {
            finishScrolling()
        }
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finishScrolling()
    }
    private func finishScrolling() {
        scrolling = false
        motion = TerminalScrollMotion()
        scrollPoint = .zero
        touchOrigin = nil
        if scrollDriver.isDecelerating { scrollDriver.stopScrollingAndZooming() }
        recenterIfIdle()
    }
    func catchMomentum() {
        onScrollCancelled?()
        finishScrolling()
    }
    func stopScrolling() {
        dragCatchPending = false
        catchMomentum()
        scrollFrame?.invalidate()
        scrollFrame = nil
        scrollDriver.panGestureRecognizer.isEnabled = false
        scrollDriver.panGestureRecognizer.isEnabled = programScrolling
        recenterIfIdle()
    }
    func requestScrollFrame() {
        guard scrollFrame == nil else { return }
        let frame = CADisplayLink(target: self, selector: #selector(presentScrollFrame(_:)))
        scrollFrame = frame
        frame.add(to: .main, forMode: .common)
    }
    @objc private func presentScrollFrame(_ frame: CADisplayLink) {
        frame.invalidate()
        scrollFrame = nil
        // The public wake also synchronizes metrics, so coalesce it to one call per frame.
        fitToSize()
    }
    private func recenterIfIdle() {
        guard !scrolling, !scrollDriver.isTracking, !scrollDriver.isDragging, !scrollDriver.isDecelerating else { return }
        recentering = true
        lastOffsetY = max(0, (scrollDriver.contentSize.height - scrollDriver.bounds.height) / 2)
        scrollDriver.setContentOffset(CGPoint(x: 0, y: lastOffsetY), animated: false)
        recentering = false
    }
}

final class TerminalDocumentScrollView: UIScrollView {
    var shouldBeginPan: ((UIPanGestureRecognizer) -> Bool)?
    var isSelectionHandleView: ((UIView) -> Bool)?
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, let shouldBeginPan, !shouldBeginPan(panGestureRecognizer) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
    override func touchesShouldCancel(in view: UIView) -> Bool {
        if isSelectionHandleView?(view) == true { return false }
        return super.touchesShouldCancel(in: view)
    }
}

final class TerminalScrollDriver: UIScrollView {
    var shouldBeginPan: ((UIPanGestureRecognizer) -> Bool)?
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, let shouldBeginPan, !shouldBeginPan(panGestureRecognizer) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

@MainActor private final class ImmediateEditMenuAnimator: NSObject, UIEditMenuInteractionAnimating {
    func addAnimations(_ animations: @escaping () -> Void) { animations() }
    func addCompletion(_ completion: @escaping () -> Void) { completion() }
}

struct GhosttyGridProbe: UIViewRepresentable {
    let size: CGSize
    let style: TerminalMetricsStyle
    let onGrid: (TerminalGrid) -> Void

    init(size: CGSize, style: TerminalMetricsStyle, onGrid: @escaping (TerminalGrid) -> Void) {
        self.size = size
        self.style = style
        self.onGrid = onGrid
    }

    init(size: CGSize, fontSize: Double, onGrid: @escaping (TerminalGrid) -> Void) {
        self.init(size: size, style: TerminalMetricsStyle(fontSize: fontSize), onGrid: onGrid)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> DisplayTerminalView {
        let view = context.coordinator.state.makePlatformView!() as! DisplayTerminalView
        view.delegate = context.coordinator
        context.coordinator.appliedStyle = style
        view.configuration = .init(backend: .inMemory(context.coordinator.session), fontSize: Float(style.fontSize), scrollBehavior: .rowAtATime)
        view.controller = context.coordinator.state.controller
        view.setSurfaceVisible(false)
        return view
    }
    func updateUIView(_ view: DisplayTerminalView, context: Context) {
        context.coordinator.size = size; context.coordinator.onGrid = onGrid
        if context.coordinator.appliedStyle != style {
            let sizeChanged = view.configuration.fontSize != Float(style.fontSize)
            context.coordinator.appliedStyle = style
            context.coordinator.cellSize = nil
            if sizeChanged {
                view.configuration = .init(backend: .inMemory(context.coordinator.session), fontSize: Float(style.fontSize), scrollBehavior: .rowAtATime)
            } else {
                view.controller = nil
                view.controller = context.coordinator.state.controller
            }
        }
        context.coordinator.publish(scale: view.contentScaleFactor)
    }
    static func dismantleUIView(_ view: DisplayTerminalView, coordinator: Coordinator) {
        view.controller = nil; view.delegate = nil
    }
    @MainActor final class Coordinator: NSObject, TerminalSurfaceGridResizeDelegate {
        let state = GhosttyRuntime.state()
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        var size = CGSize.zero
        var cellSize: CGSize?
        var appliedStyle: TerminalMetricsStyle?
        var onGrid: ((TerminalGrid) -> Void)?
        private var lastGrid: TerminalGrid?
        func terminalDidResize(_ metrics: TerminalGridMetrics) {
            guard metrics.cellWidthPixels > 0, metrics.cellHeightPixels > 0 else { return }
            cellSize = CGSize(width: CGFloat(metrics.cellWidthPixels), height: CGFloat(metrics.cellHeightPixels))
            publish(scale: UIScreen.main.nativeScale)
        }
        func publish(scale: CGFloat) {
            let inset = GhosttyViewport.insetSize(for: size)
            guard scale > 0, scale.isFinite, inset.width > 0, inset.height > 0, let cellSize, cellSize.width > 0, cellSize.height > 0 else { return }
            let cell = CGSize(width: cellSize.width / scale, height: cellSize.height / scale)
            let grid = TerminalGrid(size: inset, cellSize: cell)
            guard grid != lastGrid else { return }
            lastGrid = grid
            DispatchQueue.main.async { [weak self] in self?.onGrid?(grid) }
        }
    }
}

enum TerminalLicenses {
    static let text = try! String(contentsOf: Bundle.main.url(forResource: "TerminalLicenses", withExtension: "txt")!, encoding: .utf8)
}
