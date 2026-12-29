import Foundation
import Observation
import os

struct ScrollDispatch: Sendable {
    let cancelled: OSAllocatedUnfairLock<Bool>
    private let deadline: ContinuousClock.Instant

    init(cancelled: OSAllocatedUnfairLock<Bool>, deadline: ContinuousClock.Instant = .now + .milliseconds(100)) {
        self.cancelled = cancelled
        self.deadline = deadline
    }
    var isCurrent: Bool { ContinuousClock.now <= deadline && !cancelled.withLock { $0 } }
}

@MainActor @Observable
final class TerminalSession {
    let id: String
    private let connection: any CompanionConnection
    private(set) var output: [UInt8] = []
    private(set) var replay: [UInt8] = []
    struct ParserContext { var split: Int; var preceding: String? }
    private(set) var parserContext: ParserContext?
    private(set) var revision = 0
    private(set) var outputStart = 0
    private(set) var columns = 120
    private(set) var rows = 40
    private(set) var isAttached = false {
        didSet { syncInputAvailability() }
    }
    private(set) var wantsAttachment = false
    private(set) var controller: Companion.Controller = .none {
        didSet {
            if controller != .none {
                heldControl = controller == .you
                lastConfirmedController = .some(controller)
            }
            syncInputAvailability()
        }
    }
    private var heldControl = false
    private var lastConfirmedController: Companion.Controller? = nil
    private var canResume = false
    private var resumingAttach = false {
        didSet { syncInputAvailability() }
    }
    private(set) var state: ConnectionState = .disconnected {
        didSet { syncInputAvailability() }
    }
    private(set) var closed = false {
        didSet { syncInputAvailability() }
    }
    private(set) var error: String?
    private(set) var rendererReplyCount = 0
    private(set) var outputActivity = TerminalOutputActivity()
    private(set) var tracksStartupActivity = false
    /// The draft's text stays until Send or Cancel, through leaving the session, switching panes and reconnecting.
    var draft = ""
    var draftSelection: NSRange?
    let photos = PhotoDraft()

    func pastePhotos(generation: UInt64, eligible: @escaping @MainActor () -> Bool) async -> Bool {
        let session = id, count = photos.items.count
        return await photos.deliver(on: connection, generation: generation, terminal: id, eligible: { [weak self] in
            self?.canInput == true && eligible()
        }) {
            .terminalPasteUploads(.init(id: $0, session: session, uploads: $1))
        } validate: {
            try $0.decode(Companion.TerminalPasteUploadsResult.self).count == count
        }
    }

    private var seq: UInt64?
    private var snapshotting = false
    private var awaitingResize = false
    private var pendingViewport = false
    private var snapshotMetadata: Companion.Snapshot?
    private var snapshotBytes = 0
    private(set) var desiredColumns = 52
    private(set) var desiredRows = 36
    private var sessionStopped: Bool?
    private var sessionStatusCurrent = false
    private var lastAttachControl: Companion.ControlMode = .take
    private var receivedControl = false
    private var pendingManualAttach = false
    private var suspendedInBackground = false
    private var automaticAttachControl: Companion.ControlMode {
        (pendingManualAttach || heldControl || (!receivedControl && lastAttachControl == .take)) ? .take : .ifFree
    }
    private struct PendingStartupActivity {
        let offset: Int
        let seq: UInt64
        var activity: TerminalOutputActivity
    }
    @ObservationIgnored private var activityTracker: TerminalActivityTracker?
    @ObservationIgnored private var pendingActivities: [PendingStartupActivity] = []
    @ObservationIgnored private var latestStartupSeq: UInt64 = 0
    @ObservationIgnored private var receipts: [(Int, AppliedMessage)] = []
    @ObservationIgnored private var rendererOwner: UUID?
    @ObservationIgnored private var rendererLive = false
    private var commands: Task<Void, Never>?
    private var commandEpoch = 0
    private final class ScrollBatch {
        let dispatch: ScrollDispatch
        var bytes = Data()
        init(dispatch: ScrollDispatch) { self.dispatch = dispatch }
    }
    static let scrollRequestLimit = 32
    @ObservationIgnored private var scrollRequests = 0
    @ObservationIgnored private var pendingScroll: ScrollBatch?
    @ObservationIgnored private var scrollCancellation: OSAllocatedUnfairLock<Bool>?
    @ObservationIgnored var stopScrolling: (() -> Void)?
    @ObservationIgnored var encodeKey: ((TerminalInputKey) -> [UInt8])?
    @ObservationIgnored var encodePaste: ((String) -> [UInt8])?
    @ObservationIgnored var encodeKeyOwner: UUID? {
        didSet {
            if oldValue != nil && encodeKeyOwner == nil {
                onRetentionChange?()
            }
        }
    }
    var hasMountedRenderer: Bool { rendererLive || encodeKeyOwner != nil }
    @ObservationIgnored private var lastCanInput = false
    @ObservationIgnored var drawDraft: ((String?) -> Void)?
    @ObservationIgnored var holdCommittedDraft: ((String) -> Void)?
    @ObservationIgnored var onInputWriteSubmitted: ((UInt64) -> Void)?
    @ObservationIgnored private var nextInputWriteID: UInt64 = 0
    @ObservationIgnored private(set) var latestQueuedInputWriteID: UInt64 = 0
    @ObservationIgnored private(set) var latestSubmittedInputWriteID: UInt64 = 0
    @ObservationIgnored var clearSelection: (() -> Void)?
    @ObservationIgnored var onCanInputChange: ((Bool) -> Void)? {
        didSet { lastCanInput = canInput }
    }
    @ObservationIgnored var onActivityChange: (@MainActor () -> Void)?
    @ObservationIgnored var onClosed: (@MainActor () -> Void)?
    @ObservationIgnored var onRetentionChange: (@MainActor () -> Void)?
    @ObservationIgnored var returnToLatest: (() -> Void)?
    var canInput: Bool { state == .connected && isAttached && !resumingAttach && controller == .you && !closed }
    var canTakeControl: Bool {
        state == .connected && isAttached && !resumingAttach && !closed && seq != nil && !snapshotting && !awaitingResize && (receivedControl || controller != .none) && controller != .you
    }
    /// The phone had control and nothing has taken it away: the connection or the attach is coming back.
    var inputPaused: Bool {
        heldControl && wantsAttachment && !closed && error == nil && !canInput && !canTakeControl && state != .unknownDevice
    }
    /// Keeps the keyboard up and the capsule in place, as the reconnecting notice describes.
    var keepsInputPresented: Bool { canInput || inputPaused && (state == .connected || state == .reconnecting || state == .connecting) }
    init(id: String, connection: any CompanionConnection) { self.id = id; self.connection = connection }
    func attach(columns: Int, rows: Int) {
        if !wantsAttachment {
            pendingManualAttach = true
            suspendedInBackground = false
            if sessionStopped != true { closed = false }
        }
        wantsAttachment = true
        let columns = min(512, max(20, columns)), rows = min(256, max(8, rows))
        let changed = desiredColumns != columns || desiredRows != rows
        if changed { invalidateScroll() }
        desiredColumns = columns; desiredRows = rows
        guard state == .connected, !closed, sessionStopped != true else { return }
        if resumingAttach {
            if changed { pendingViewport = true }
            return
        }
        if isAttached {
            if controller == .you { viewport() }
            else if changed { pendingViewport = true }
            return
        }
        isAttached = true
        requestAttach(control: automaticAttachControl)
    }
    func sessionStatus(stopped: Bool) {
        let wasStopped = sessionStopped == true
        sessionStopped = stopped; sessionStatusCurrent = true
        if stopped { markClosed() }
        else if closed || !isAttached {
            let reopened = (closed || wasStopped) && !suspendedInBackground
            closed = false
            if wantsAttachment, state == .connected {
                isAttached = true
                requestAttach(control: reopened ? .take : automaticAttachControl)
            }
        }
    }
    func setCanResume(_ supported: Bool) {
        canResume = supported
    }
    func pauseForRouteSwitch() {
        guard state == .connected, isAttached else { return }
        cancelCommands()
        releaseReceipts()
        resumingAttach = true
    }
    @discardableResult
    func reattachForRouteSwitch() -> Task<Void, Never>? {
        guard state == .connected, wantsAttachment, !closed, sessionStopped != true else { return nil }
        cancelCommands()
        releaseReceipts()
        isAttached = true
        let control = automaticAttachControl
        if canResume, let resumeSeq = seq, !snapshotting, !awaitingResize, !pendingManualAttach {
            requestResumeAttach(control: control, resumeSeq: resumeSeq)
        } else {
            requestAttach(control: control)
        }
        return commands
    }
    private func requestAttach(control: Companion.ControlMode) {
        pendingManualAttach = false
        resumingAttach = false
        lastAttachControl = control
        receivedControl = false
        lastConfirmedController = nil
        closed = false; error = nil; controller = .none
        seq = nil; snapshotting = false; awaitingResize = false; pendingViewport = false; snapshotMetadata = nil; snapshotBytes = 0
        pendingActivities = []; latestStartupSeq = 0
        let cols = UInt16(desiredColumns), rows = UInt16(desiredRows), id = id
        enqueue(onFailure: { $0.attachFailed() }) { .attach(.init(id: $0, session: id, cols: cols, rows: rows, control: WireValue(control), history: nil, resume: nil)) }
    }
    private func requestResumeAttach(control: Companion.ControlMode, resumeSeq: UInt64) {
        pendingManualAttach = false
        resumingAttach = true
        lastAttachControl = control
        let priorController: Companion.Controller? = controller != .none ? .some(controller) : lastConfirmedController
        receivedControl = false
        closed = false; error = nil
        controller = .none
        let cols = UInt16(desiredColumns), rows = UInt16(desiredRows), id = id
        enqueue(
            onSuccess: { session, result in
                session.resumingAttach = false
                if case .object(let fields) = result, case .bool(true) = fields["resumed"] {
                    if !session.receivedControl, session.controller == .none {
                        if let priorController {
                            if priorController == .none {
                                session.receivedControl = true
                            } else {
                                session.controller = priorController
                            }
                        } else if session.heldControl {
                            session.controller = .you
                        }
                    }
                    let sizeChanged = session.pendingViewport
                        || session.columns != session.desiredColumns
                        || session.rows != session.desiredRows
                    if session.controller == .you, sizeChanged {
                        session.viewport()
                    } else if sizeChanged {
                        session.pendingViewport = true
                    }
                } else if !session.receivedControl {
                    // Fallback to full snapshot: drop stale control and seq until replacement snapshot + resized arrive.
                    session.controller = .none
                    session.lastConfirmedController = nil
                    if !session.snapshotting && !session.awaitingResize {
                        session.seq = nil
                    }
                }
            },
            onFailure: { $0.attachFailed() }
        ) {
            .attach(.init(id: $0, session: id, cols: cols, rows: rows, control: WireValue(control), history: nil, resume: resumeSeq))
        }
    }
    private func viewport() {
        pendingViewport = false
        let id = id, cols = UInt16(desiredColumns), rows = UInt16(desiredRows)
        enqueue { .viewport(.init(id: $0, session: id, cols: cols, rows: rows)) }
    }
    func takeControl() {
        guard canTakeControl else { return }
        suspendedInBackground = false
        let id = id, cols = UInt16(desiredColumns), rows = UInt16(desiredRows)
        enqueue { .takeControl(.init(id: $0, session: id, cols: cols, rows: rows)) }
    }
    func detach() {
        clearSelection?()
        wantsAttachment = false
        heldControl = false
        lastConfirmedController = nil
        pendingManualAttach = false
        suspendedInBackground = false
        resumingAttach = false
        releaseAttachment()
        onRetentionChange?()
    }
    private func releaseAttachment() {
        cancelCommands()
        guard isAttached else { return }
        isAttached = false; controller = .none
        pendingActivities = []; latestStartupSeq = 0
        releaseReceipts()
        if state == .connected { let id = id; enqueue { .detach(.init(id: $0, session: id)) } }
    }
    @discardableResult
    func connectionChanged(_ value: ConnectionState) -> Task<Void, Never>? {
        let wasReady = state == .connected; state = value
        if value != .connected {
            sessionStatusCurrent = false; isAttached = false; controller = .none; resumingAttach = false
            pendingActivities = []; latestStartupSeq = 0
            releaseReceipts(); cancelCommands()
            return nil
        }
        else if !wasReady, wantsAttachment, sessionStopped != true {
            isAttached = true
            let control = automaticAttachControl
            if canResume, let resumeSeq = seq, !snapshotting, !awaitingResize, !pendingManualAttach {
                requestResumeAttach(control: control, resumeSeq: resumeSeq)
                return commands
            } else {
                requestAttach(control: control)
                return nil
            }
        }
        return nil
    }
    func suspend(preservingTerminalError: Bool = false) {
        heldControl = false
        if lastConfirmedController == .you {
            lastConfirmedController = nil
        }
        pendingManualAttach = false
        suspendedInBackground = true
        lastAttachControl = .ifFree
        if preservingTerminalError && state.isTerminalError {
            connectionChanged(state)
        } else {
            connectionChanged(.disconnected)
        }
    }
    private func cancelCommands() {
        invalidateScroll()
        scrollRequests = 0
        commandEpoch += 1; commands?.cancel(); commands = nil
    }
    func setTracksStartupActivity(_ active: Bool) {
        guard tracksStartupActivity != active else { return }
        tracksStartupActivity = active
        pendingActivities = []
        latestStartupSeq = 0
        if active {
            activityTracker = TerminalActivityTracker()
            outputActivity = TerminalOutputActivity()
        } else {
            activityTracker = nil
            outputActivity = TerminalOutputActivity()
        }
    }
    func receive(_ message: Companion.HostMessage, applied: AppliedMessage) {
        guard isAttached else { Task { await applied.applied() }; return }
        switch message {
        case .snapshot(let snapshot):
            if snapshotting {
                guard let metadata = snapshotMetadata, metadata.seq == snapshot.seq, metadata.cols == snapshot.cols, metadata.rows == snapshot.rows,
                      metadata.precedingChar == snapshot.precedingChar, metadata.unfinishedLen == snapshot.unfinishedLen else { resync(applied); return }
            } else {
                pendingActivities = []; latestStartupSeq = 0
                controller = .none; receivedControl = false; lastConfirmedController = nil
                releaseReceipts(); output = []; replay = []; parserContext = nil; outputStart = 0; revision += 1
                snapshotMetadata = snapshot; snapshotBytes = 0
            }
            snapshotBytes += snapshot.data.data.count
            guard snapshotBytes <= 32 * 1024 * 1024, snapshot.more || snapshot.unfinishedLen <= snapshotBytes else { resync(applied); return }
            snapshotting = snapshot.more; awaitingResize = !snapshot.more; seq = snapshot.seq
            columns = Int(snapshot.cols); rows = Int(snapshot.rows)
            output += snapshot.data.data; replay += snapshot.data.data
            if !snapshot.more {
                let split = snapshotBytes - Int(snapshot.unfinishedLen)
                parserContext = ParserContext(split: split, preceding: snapshot.precedingChar)
                revision += 1
                if tracksStartupActivity, var tracker = activityTracker {
                    let nextActivity = tracker.applySnapshot(
                        seq: snapshot.seq,
                        bytes: replay,
                        split: split,
                        columns: columns,
                        rows: rows
                    )
                    activityTracker = tracker
                    if snapshot.seq > 0 {
                        latestStartupSeq = max(latestStartupSeq, snapshot.seq)
                    }
                    if rendererLive {
                        pendingActivities.append(PendingStartupActivity(
                            offset: outputStart + output.count,
                            seq: snapshot.seq,
                            activity: nextActivity
                        ))
                    } else {
                        commitActivity(nextActivity)
                    }
                }
            }
            if rendererLive { receipts.append((outputStart + output.count, applied)) }
            else { Task { await applied.applied() } }
        case .output(let chunk):
            guard !snapshotting, !awaitingResize, let seq, chunk.seq == seq + 1 else { resync(applied); return }
            guard replay.count + chunk.data.data.count <= 32 * 1024 * 1024 else { resync(applied); return }
            self.seq = chunk.seq; output += chunk.data.data; replay += chunk.data.data
            if tracksStartupActivity, var tracker = activityTracker {
                let nextActivity = tracker.applyOutput(
                    seq: chunk.seq,
                    bytes: chunk.data.data,
                    columns: columns,
                    rows: rows
                )
                activityTracker = tracker
                if !chunk.data.data.isEmpty, chunk.seq > 0 {
                    latestStartupSeq = max(latestStartupSeq, chunk.seq)
                }
                if rendererLive {
                    if !chunk.data.data.isEmpty {
                        pendingActivities.append(PendingStartupActivity(
                            offset: outputStart + output.count,
                            seq: chunk.seq,
                            activity: nextActivity
                        ))
                    } else if !pendingActivities.isEmpty {
                        pendingActivities[pendingActivities.count - 1].activity.lastSeq = chunk.seq
                    } else {
                        commitActivity(nextActivity)
                    }
                } else {
                    commitActivity(nextActivity)
                }
            }
            if rendererLive { receipts.append((outputStart + output.count, applied)) }
            else { Task { await applied.applied() } }
        case .resized(let size):
            guard !snapshotting, let seq,
                  awaitingResize ? size.seq == seq && Int(size.cols) == columns && Int(size.rows) == rows : size.seq == seq + 1 else { resync(applied); return }
            if columns != Int(size.cols) || rows != Int(size.rows) { invalidateScroll() }
            let resolved = size.controller.effective
            error = nil; awaitingResize = false; receivedControl = true; suspendedInBackground = false; self.seq = size.seq; columns = Int(size.cols); rows = Int(size.rows); controller = resolved
            heldControl = resolved == .you
            lastConfirmedController = .some(resolved)
            if tracksStartupActivity, var tracker = activityTracker {
                let nextActivity = tracker.applyResized(seq: size.seq, columns: columns, rows: rows)
                activityTracker = tracker
                if pendingActivities.isEmpty {
                    commitActivity(nextActivity)
                } else {
                    pendingActivities[pendingActivities.count - 1].activity.lastSeq = size.seq
                }
            }
            if controller == .you, pendingViewport {
                pendingViewport = false
                if columns != desiredColumns || rows != desiredRows { viewport() }
            }
            Task { await applied.applied() }
        case .closed:
            markClosed(); Task { await applied.applied() }
        default: Task { await applied.applied() }
        }
    }
    func drainCommands() async { await commands?.value }
    private func resync(_ applied: AppliedMessage) {
        Task { await applied.applied() }
        pendingActivities = []; latestStartupSeq = 0
        releaseReceipts(); controller = .none; error = AppLocale.string("The terminal changed while reconnecting. Refreshing its snapshot…")
        let control: Companion.ControlMode = receivedControl ? (heldControl ? .take : .ifFree) : lastAttachControl
        requestAttach(control: control)
    }
    func appliedOutput(through offset: Int, viewportHasVisiblePaint: Bool? = nil) {
        let done = receipts.filter { $0.0 <= offset }; receipts.removeAll { $0.0 <= offset }
        for (_, receipt) in done { Task { await receipt.applied() } }
        if tracksStartupActivity {
            let settled = pendingActivities.filter { $0.offset <= offset }
            pendingActivities.removeAll { $0.offset <= offset }
            var nextActivity = settled.last?.activity ?? outputActivity
            if let viewportHasVisiblePaint {
                if viewportHasVisiblePaint {
                    let paintSeq: UInt64 = settled.reversed().first(where: { $0.seq > 0 })?.seq ?? latestStartupSeq
                    if paintSeq > 0 {
                        nextActivity.lastPaintSeq = max(outputActivity.lastPaintSeq, paintSeq)
                        nextActivity.lastOutputSeq = max(nextActivity.lastOutputSeq, paintSeq)
                        if nextActivity.lastOutputAt == nil {
                            nextActivity.lastOutputAt = .now
                        }
                    }
                } else {
                    nextActivity.lastPaintSeq = outputActivity.lastPaintSeq
                }
            }
            if !settled.isEmpty || viewportHasVisiblePaint != nil {
                commitActivity(nextActivity)
            }
        }
        let count = min(output.count, max(0, offset - outputStart))
        if count > 0 {
            if count == output.count {
                // Reassign to [] so peak snapshot capacity is released instead of retained after draining.
                output = []
            } else {
                output.removeFirst(count)
            }
            outputStart += count
        }
    }
    private func commitActivity(_ value: TerminalOutputActivity) {
        guard tracksStartupActivity, outputActivity != value else { return }
        outputActivity = value
        onActivityChange?()
    }
    func registerRenderer(_ owner: UUID) {
        invalidateScroll()
        rendererOwner = owner
        rendererLive = false
        releaseReceipts()
    }
    func setRendererLive(_ owner: UUID, live: Bool) {
        guard rendererOwner == owner else { return }
        if live {
            rendererLive = true
        } else {
            let wasLive = rendererLive
            rendererLive = false
            releaseReceipts()
            if wasLive { onRetentionChange?() }
        }
    }
    private func releaseReceipts() {
        guard !receipts.isEmpty else { return }
        for (_, receipt) in receipts { Task { await receipt.applied() } }
        receipts = []
    }
    private func invalidateScroll() {
        cancelScroll()
        stopScrolling?()
    }
    func cancelScroll() {
        scrollCancellation?.withLock { $0 = true }
        scrollCancellation = nil
        pendingScroll = nil
    }
    func sendScroll(_ bytes: [UInt8], while valid: @escaping @MainActor () -> Bool) {
        guard canInput, !photos.locked, !bytes.isEmpty else { return }
        if let pendingScroll, pendingScroll.dispatch.isCurrent, pendingScroll.bytes.count + bytes.count <= 1024 {
            pendingScroll.bytes.append(contentsOf: bytes)
            return
        }
        // Cover a 250 ms round trip at 120 Hz. Never spool overflow for a later reply.
        guard scrollRequests < Self.scrollRequestLimit else { return }
        let cancellation = scrollCancellation ?? OSAllocatedUnfairLock(initialState: false)
        scrollCancellation = cancellation
        let batch = ScrollBatch(dispatch: ScrollDispatch(cancelled: cancellation))
        batch.bytes.append(contentsOf: bytes)
        pendingScroll = batch
        scrollRequests += 1
        enqueue(awaitingReply: false, onFinish: { $0.scrollRequests -= 1 }) { session in
            if session.pendingScroll === batch { session.pendingScroll = nil }
            guard session.canInput, !session.photos.locked, valid(), batch.dispatch.isCurrent else { return nil }
            let data = batch.bytes, id = session.id
            return await session.connection.submitScroll(batch.dispatch) {
                .input(.init(id: $0, session: id, data: .init(data)))
            }
        }
    }
    func send(_ bytes: [UInt8], allowed: Bool, returnsToLatest: Bool = true) {
        guard allowed, canInput, !photos.locked, !bytes.isEmpty else { return }
        if returnsToLatest {
            clearSelection?()
            returnToLatest?()
        }
        nextInputWriteID &+= 1
        let writeID = nextInputWriteID
        latestQueuedInputWriteID = writeID
        let id = id, data = Data(bytes)
        enqueue(
            awaitingReply: false,
            onSubmit: { session in
                session.latestSubmittedInputWriteID = writeID
                session.onInputWriteSubmitted?(writeID)
            }
        ) { .input(.init(id: $0, session: id, data: .init(data))) }
    }
    func sendKey(_ key: TerminalInputKey, modifiers: TerminalInputModifiers = .init()) {
        guard canInput, let bytes = encodeKey?(key) else { return }
        send(modifiers.apply(to: bytes), allowed: true)
    }
    func paste(_ text: String, allowed: Bool) {
        guard !text.isEmpty else { return }
        send(encodePaste?(text) ?? Array(text.utf8), allowed: allowed)
    }
    func compose(_ text: String, allowed: Bool) {
        guard !text.isEmpty else { return }
        send((encodePaste?(text) ?? Array(text.utf8)) + [13], allowed: allowed)
    }
    func receiveRendererReply(_ bytes: ArraySlice<UInt8>) { rendererReplyCount += bytes.count }
    private func syncInputAvailability() {
        let current = canInput
        if !current { photos.cancel(interrupted: true) }
        guard current != lastCanInput else { return }
        lastCanInput = current
        invalidateScroll()
        onCanInputChange?(current)
    }
    private func markClosed() {
        closed = true; isAttached = false; controller = .none; error = nil
        pendingActivities = []; latestStartupSeq = 0
        cancelCommands(); releaseReceipts()
        onClosed?()
    }
    private func attachFailed() {
        resumingAttach = false
        isAttached = false; controller = .none; releaseReceipts()
    }
    // The host handles a connection's requests in arrival order, so input only waits to be queued, not for each reply.
    private func enqueue(
        awaitingReply: Bool = true,
        onSubmit: (@MainActor (TerminalSession) -> Void)? = nil,
        onSuccess: (@MainActor (TerminalSession, JSONValue) -> Void)? = nil,
        onFailure: (@MainActor (TerminalSession) -> Void)? = nil,
        _ make: @escaping @Sendable (UInt64) -> Companion.ClientMessage
    ) {
        pendingScroll = nil
        enqueue(awaitingReply: awaitingReply, onSuccess: onSuccess, onFailure: onFailure) { session in
            onSubmit?(session)
            return await session.connection.submit(make)
        }
    }
    private func enqueue(
        awaitingReply: Bool,
        onSuccess: (@MainActor (TerminalSession, JSONValue) -> Void)? = nil,
        onFailure: (@MainActor (TerminalSession) -> Void)? = nil,
        onFinish: (@MainActor (TerminalSession) -> Void)? = nil,
        submit: @escaping @MainActor (TerminalSession) async -> Task<JSONValue, Error>?
    ) {
        let previous = commands, epoch = commandEpoch
        commands = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, self.state == .connected, self.commandEpoch == epoch else { return }
            guard let reply = await submit(self) else {
                if self.commandEpoch == epoch { onFinish?(self) }
                return
            }
            let settled = Task { [weak self] in
                defer { if let self, self.commandEpoch == epoch { onFinish?(self) } }
                do {
                    let value = try await reply.value
                    guard let self, self.commandEpoch == epoch else { return }
                    onSuccess?(self, value)
                }
                catch {
                    guard let self, self.commandEpoch == epoch else { return }
                    if let failure = error as? ServiceFailure, failure.code == "notRunning" { self.markClosed() }
                    else {
                        onFailure?(self)
                        self.error = (error as? ServiceFailure)?.message ?? error.localizedDescription
                    }
                }
            }
            if awaitingReply { await settled.value }
        }
    }
}
