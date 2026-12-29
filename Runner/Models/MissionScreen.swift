import CoreGraphics
import Foundation
import Observation
import SwiftUI

struct MissionHeader: Equatable {
    let viewName: String
    let glyph: StatusGlyphKind?
    let otherNeedsYou: Bool
    let stopped: Bool
    var pendingAskCount: Int = 0
    var dimmed: Bool { stopped && glyph != .error && glyph != .interrupted }
    var accessibilityState: String {
        if pendingAskCount >= 2 && glyph != .error {
            return AppLocale.string("\(pendingAskCount) pending questions")
        }
        if let glyph { return glyph.rollupAccessibilityLabel }
        return stopped ? AppLocale.string("Stopped") : ""
    }
}

struct MissionViewRow: Identifiable {
    let slot: DemoSlot?
    let title: String
    let detail: String
    let header: MissionHeader
    var id: String { slot?.id.local ?? "feed" }
}

@MainActor extension Hosts {
    func missionViewRows(_ id: MissionID) -> [MissionViewRow] {
        guard let mission = mission(id), let host = computer(id.host) else { return [] }
        return [MissionViewRow(slot: nil, title: AppLocale.string("Feed"), detail: host.missionFeedDetail(id.local), header: host.missionHeader(id.local))]
            + mission.slots.map { slot in
                MissionViewRow(slot: slot, title: "@" + slot.handle, detail: "\(slot.runtime.displayName) · \(host.missionAgentState(slot.sessionID.local))", header: host.missionHeader(id.local, session: slot.sessionID.local))
            }
    }
}

@MainActor extension HostStore {
    func missionHeader(_ id: String, session: String? = nil) -> MissionHeader {
        let mission = mission(id), members = mission?.members ?? []
        let selected = members.first { $0.session == session }
        let stopped = selected.map { sessionStopped($0.session) } ?? missionStopped(id)
        let missionIsStopped = missionStopped(id)
        let pendingCount = missionIsStopped ? 0 : pendingQuestions(for: id).count
        let needs = members.filter { !sessionStopped($0.session) && overview?.sessions[$0.session]?.status.effective == .needsYou }
        let glyph: StatusGlyphKind?
        if let selected {
            glyph = statusGlyph(forSession: selected.session, includeUnread: false)
        } else if let mission {
            glyph = statusGlyph(forMission: mission, includeUnread: false)
        } else {
            glyph = stopped ? .stopped : nil
        }
        return MissionHeader(
            viewName: selected.map { "@" + $0.handle } ?? AppLocale.string("Feed"),
            glyph: glyph,
            otherNeedsYou: (selected != nil && !missionIsStopped && pendingCount > 0) || needs.contains { $0.session != session },
            stopped: stopped,
            pendingAskCount: pendingCount
        )
    }
    func missionAgentState(_ session: String) -> String {
        switch statusGlyph(forSession: session, includeUnread: false) {
        case .error: AppLocale.string("Error")
        case .stopped: AppLocale.string("Stopped")
        case .approval, .answer, .needsYou: AppLocale.string("Needs you")
        case .working: AppLocale.string("Working")
        case .interrupted: AppLocale.string("Interrupted")
        case .idle, .unread, nil: AppLocale.string("Idle")
        }
    }
    func missionFeedDetail(_ id: String) -> String {
        let members = mission(id)?.members ?? []
        let agentSummary = AppLocale.string("\(members.count) agents")
        let pendingCount = missionStopped(id) ? 0 : pendingQuestions(for: id).count
        if pendingCount > 0 {
            let pendingSummary = AppLocale.string("\(pendingCount) pending questions")
            return "\(agentSummary) · \(pendingSummary)"
        }
        let count = members.filter { member in
            !sessionStopped(member.session) && overview?.sessions[member.session]?.status.effective == .needsYou
        }.count
        guard count > 0 else { return agentSummary }
        let needsSummary = AppLocale.string("\(count) need you")
        return "\(agentSummary) · \(needsSummary)"
    }
    func missionMenu(_ id: String, session: String? = nil) -> [[MissionAction]] {
        var groups: [[MissionAction]] = []
        if let session { groups.append([sessionStopped(session) ? .resume : .stop]) }
        groups += [[.rename, .pin, .linkMission, .unlinkMission], [missionStopped(id) ? .resumeAll : .stopAll], [.archive]]
        return groups.map { $0.filter { supports($0, mission: id, session: session) } }.filter { !$0.isEmpty }
    }
    func missionResumeButton(_ id: String, session: String? = nil, gridReady: Bool = true) -> StoppedChatOverlay.ResumeButton {
        let action: MissionAction = session == nil ? .resumeAll : .resume
        guard let mission = mission(id), (state == .connected ? features : lastFeatures).contains(action.rawValue),
              session == nil || mission.members.contains(where: { $0.session == session }) else { return .hidden }
        return state == .connected && overviewCurrent && !actingOnMission.contains(id) && !archivingMissions.contains(id) && gridReady && !mission.members.isEmpty ? .enabled : .disabled
    }
}

@MainActor @Observable final class MissionComposer {
    struct Recipient: Equatable {
        let id: SlotID
        let handle: String
    }

    private(set) var recipient: Recipient?
    private(set) var unavailable = false
    var message = "" {
        didSet { if photos.items.isEmpty { photos.notice = nil } }
    }
    var answer = ""
    let photos = PhotoDraft()
    var setAside = false

    var caption: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
    var leadingHandle: String? {
        guard recipient == nil, caption.hasPrefix("@") else { return nil }
        return String(caption.dropFirst().prefix { !$0.isWhitespace && $0 != "," && $0 != ":" })
    }
    var hasContent: Bool { !caption.isEmpty || !photos.items.isEmpty }

    func address(_ slot: DemoSlot?) {
        guard !photos.locked, !photos.unconfirmed else { return }
        if photos.items.isEmpty { photos.notice = nil }
        if slot != nil, let leadingHandle {
            var rest = message.drop(while: \.isWhitespace).dropFirst(1 + leadingHandle.count)
            if rest.first == "," || rest.first == ":" { rest = rest.dropFirst() }
            message = String(rest.drop(while: \.isWhitespace))
        }
        recipient = slot.map { Recipient(id: $0.id, handle: $0.handle) }
        unavailable = false
    }

    func validRecipient(in slots: [DemoSlot]) -> Bool {
        guard let recipient else { return leadingHandle == nil }
        return !unavailable && slots.contains { $0.id == recipient.id && $0.handle == recipient.handle }
    }

    func rosterChanged(_ slots: [DemoSlot]) {
        guard recipient != nil, !validRecipient(in: slots) else { return }
        markRecipientUnavailable()
    }

    func markRecipientUnavailable() {
        unavailable = true
        photos.cancel(interrupted: true)
    }

    func freeQuestion(in store: Hosts, mission: MissionID) -> DemoQuestion? {
        guard !photos.locked, !photos.unconfirmed || setAside,
              let host = store.computer(mission.host), host.activeFeatures.contains("answer"),
              let question = store.openFreeQuestion(for: mission) else { return nil }
        return question
    }

    func canPostPhotos(in store: Hosts, mission: MissionID) -> Bool {
        guard let host = store.computer(mission.host), store.canAct(on: mission.host),
              host.photoGeneration != nil, host.features.canPostPhotos,
              !host.missionStopped(mission.local), !host.actingOnMission.contains(mission.local),
              !host.archivingMissions.contains(mission.local),
              host.overview?.missions.first(where: { $0.id == mission.local })?.state.effective == .running,
              let current = store.mission(mission) else { return false }
        return validRecipient(in: current.slots)
    }

    func canSend(in store: Hosts, mission: MissionID) -> Bool {
        guard let host = store.computer(mission.host), store.canAct(on: mission.host), !host.missionStopped(mission.local), !host.actingOnMission.contains(mission.local), !host.archivingMissions.contains(mission.local) else { return false }
        if let question = freeQuestion(in: store, mission: mission) {
            return host.features.contains("answer") && !host.isMutatingQuestion(question.id.local) && !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard host.features.contains("post"), !host.posting.contains(mission.local),
              let current = store.mission(mission), validRecipient(in: current.slots) else { return false }
        if photos.items.isEmpty { return !caption.isEmpty }
        return photos.ready && canPostPhotos(in: store, mission: mission)
    }

    func send(in store: Hosts, mission: MissionID) async {
        _ = await submit(in: store, mission: mission)
    }

    func submit(in store: Hosts, mission: MissionID) async -> Bool {
        guard canSend(in: store, mission: mission) else { return false }
        if let question = freeQuestion(in: store, mission: mission) {
            let draft = answer
            guard await store.answer(question.id, choice: draft) else { return false }
            if answer == draft { answer = "" }
            return true
        }
        let draft = message, target = recipient
        if photos.items.isEmpty {
            photos.notice = nil
            guard await store.post(to: mission, text: draft, recipient: target?.id) else { return false }
        } else {
            guard let host = store.computer(mission.host), let generation = host.photoGeneration else { return false }
            setAside = false
            let sent = await host.postPhotos(photos, mission: mission.local, text: caption,
                                             to: target.map { [$0.handle] } ?? [], generation: generation) { [self] in
                host === store.computer(mission.host) && host.photoGeneration == generation &&
                    recipient == target && message == draft && canPostPhotos(in: store, mission: mission)
            }
            guard sent else { return false }
        }
        if message == draft, recipient == target {
            message = ""
            recipient = nil
            unavailable = false
        }
        return true
    }
}

@MainActor @Observable
final class MissionFeedProjection {
    let composer = MissionComposer()
    private(set) var events: [DemoFeedEvent] = []
    private(set) var openAsks: [DemoFeedEvent] = []
    private(set) var openAskIDs: [FeedID] = []
    private(set) var pendingQuestions: [PendingMissionQuestion] = []
    private(set) var hasEarlier = false
    @ObservationIgnored private(set) var askEventIDs: [String: FeedID] = [:]
    @ObservationIgnored private(set) var rebuildCount = 0
    @ObservationIgnored private(set) var version: UInt64 = 0
    @ObservationIgnored private(set) var fullRebuildVersion: UInt64 = 0
    @ObservationIgnored var cacheKey: HostStore.FeedProjectionKey?

    func eventID(forQuestion question: String) -> FeedID? {
        askEventIDs[question]
    }

    func update(
        events next: [DemoFeedEvent],
        pendingQuestions nextPending: [PendingMissionQuestion] = [],
        askEventIDs nextAskEventIDs: [String: FeedID] = [:]
    ) {
        rebuildCount += 1
        askEventIDs = nextAskEventIDs
        if pendingQuestions != nextPending {
            pendingQuestions = nextPending
        }
        if events != next {
            events = next
            version &+= 1
            fullRebuildVersion &+= 1
            let nextOpenAsks = next.filter { $0.ask?.open == true }
            if openAsks != nextOpenAsks {
                openAsks = nextOpenAsks
            }
            let nextOpenAskIDs = nextOpenAsks.map(\.id)
            if openAskIDs != nextOpenAskIDs {
                openAskIDs = nextOpenAskIDs
            }
        }
    }

    func append(events added: [DemoFeedEvent]) {
        guard !added.isEmpty else { return }
        assert(added.allSatisfy { $0.ask == nil })
        rebuildCount += 1
        withMutation(keyPath: \.events) {
            _events.append(contentsOf: added)
        }
        version &+= 1
    }

    func update(hasEarlier next: Bool) {
        if hasEarlier != next {
            hasEarlier = next
        }
    }
}

enum MissionAskScrollPosition: Equatable, Sendable {
    case above
    case visible
    case below
}

struct MissionPendingBarState: Equatable, Sendable {
    var selectedQuestionID: InteractionID?
    var reviewingQuestionID: InteractionID?

    func isVisible(
        pendingQuestions: [PendingMissionQuestion],
        visibleAsks: Set<FeedID>,
        stopped: Bool
    ) -> Bool {
        guard !stopped, !pendingQuestions.isEmpty else { return false }
        return pendingQuestions.contains { question in
            guard let feedID = question.feedEventID else { return true }
            return !visibleAsks.contains(feedID)
        }
    }

    func currentIndex(
        in pendingQuestions: [PendingMissionQuestion],
        visibleAsks: Set<FeedID>
    ) -> Int? {
        guard !pendingQuestions.isEmpty else { return nil }
        if let selectedQuestionID,
           let index = pendingQuestions.firstIndex(where: { $0.id == selectedQuestionID }) {
            return index
        }
        if let buriedIndex = pendingQuestions.firstIndex(where: { question in
            guard let feedID = question.feedEventID else { return true }
            return !visibleAsks.contains(feedID)
        }) {
            return buriedIndex
        }
        return 0
    }

    func currentQuestion(
        in pendingQuestions: [PendingMissionQuestion],
        visibleAsks: Set<FeedID>
    ) -> PendingMissionQuestion? {
        guard let index = currentIndex(in: pendingQuestions, visibleAsks: visibleAsks) else { return nil }
        return pendingQuestions[index]
    }

    func isReviewing(
        _ question: PendingMissionQuestion,
        stopped: Bool
    ) -> Bool {
        !stopped && question.isOffPage && reviewingQuestionID == question.id
    }

    mutating func step(
        by delta: Int,
        in pendingQuestions: [PendingMissionQuestion],
        visibleAsks: Set<FeedID>
    ) {
        guard pendingQuestions.count > 1,
              let current = currentIndex(in: pendingQuestions, visibleAsks: visibleAsks) else { return }
        let count = pendingQuestions.count
        let next = ((current + delta) % count + count) % count
        let target = pendingQuestions[next]
        selectedQuestionID = target.id
        if let reviewingQuestionID, reviewingQuestionID != target.id {
            self.reviewingQuestionID = nil
        }
    }

    mutating func toggleReview(for question: PendingMissionQuestion) {
        guard question.isOffPage else {
            reviewingQuestionID = nil
            return
        }
        selectedQuestionID = question.id
        if reviewingQuestionID == question.id {
            reviewingQuestionID = nil
        } else {
            reviewingQuestionID = question.id
        }
    }

    @discardableResult
    mutating func reconcile(
        with pendingQuestions: [PendingMissionQuestion],
        visibleAsks: Set<FeedID>
    ) -> FeedID? {
        var loadedReviewedFeedID: FeedID?
        if let reviewingID = reviewingQuestionID {
            if let match = pendingQuestions.first(where: { $0.id == reviewingID }) {
                if let feedID = match.feedEventID {
                    reviewingQuestionID = nil
                    loadedReviewedFeedID = feedID
                }
            } else {
                reviewingQuestionID = nil
            }
        }
        if let selectedID = selectedQuestionID,
           !pendingQuestions.contains(where: { $0.id == selectedID }) {
            selectedQuestionID = nil
        }
        if pendingQuestions.isEmpty || !isVisible(pendingQuestions: pendingQuestions, visibleAsks: visibleAsks, stopped: false) {
            selectedQuestionID = nil
            reviewingQuestionID = nil
        }
        return loadedReviewedFeedID
    }
}

enum MissionFeedItem: Hashable, Sendable {
    case loadEarlier
    case event(FeedID)
}

enum MissionFeedListLayout {
    static let rowVerticalPadding: CGFloat = 11
    static let rowHorizontalPadding: CGFloat = 16
    static let topHeaderHeight: CGFloat = 23
    static let bottomContentInset: CGFloat = 4

    static func items(for events: [DemoFeedEvent], hasEarlier: Bool) -> [MissionFeedItem] {
        var result: [MissionFeedItem] = []
        result.reserveCapacity(events.count + (hasEarlier ? 1 : 0))
        if hasEarlier {
            result.append(.loadEarlier)
        }
        for event in events {
            result.append(.event(event.id))
        }
        return result
    }
}

enum MissionFeedRowHeightEstimator {
    static let loadEarlierHeight: CGFloat = 44
    static let minimumRowHeight: CGFloat = 40

    static func estimate(
        for event: DemoFeedEvent,
        contentWidth: CGFloat,
        bodyFontSize: CGFloat,
        metaFontSize: CGFloat,
        avatarSize: CGFloat,
        choiceMinHeight: CGFloat,
        askScrollHeight: CGFloat
    ) -> CGFloat {
        let clampedWidth = max(160, contentWidth)
        let verticalPadding = MissionFeedListLayout.rowVerticalPadding * 2
        let bodyLineHeight = max(16, bodyFontSize * 1.35)

        if let ask = event.ask {
            if !ask.open, let outcome = ask.outcome {
                let textWidth = max(80, clampedWidth - MissionFeedListLayout.rowHorizontalPadding * 2 - avatarSize - 10)
                let promptLines = event.text.isEmpty ? 0 : wrappedLineCount(event.text, textWidth: textWidth, fontSize: bodyFontSize)
                let metaLineHeight = max(14, metaFontSize * 1.35)
                let hasActionPill: Bool = switch outcome {
                case .dismissed, .replaced: true
                default: false
                }
                let outcomeLines: Int = if case .answered(let choice, let note) = outcome {
                    wrappedLineCount(DemoFeedAskOutcome.formatAnswerText(choice: choice, note: note), textWidth: max(60, textWidth - 20), fontSize: metaFontSize)
                } else {
                    1
                }
                let outcomeHeight = CGFloat(outcomeLines) * metaLineHeight + 6 + (hasActionPill ? 36 : 0)
                return max(56, ceil(verticalPadding + 26 + CGFloat(promptLines) * bodyLineHeight + outcomeHeight))
            }
            let textWidth = max(80, clampedWidth - MissionFeedListLayout.rowHorizontalPadding * 2 - 28)
            let headerAndChrome: CGFloat = verticalPadding + 28 + 36
            let answerFooter: CGFloat = ask.answer != nil ? 24 : 0
            if ask.choices.count > 5 {
                return max(minimumRowHeight, ceil(headerAndChrome + askScrollHeight + answerFooter))
            }
            let textLines = wrappedLineCount(event.text, textWidth: textWidth, fontSize: bodyFontSize)
            let choicesHeight: CGFloat = ask.choices.isEmpty
                ? 0
                : 12 + CGFloat(ask.choices.count) * (choiceMinHeight + 8)
            return max(
                minimumRowHeight,
                ceil(headerAndChrome + CGFloat(textLines) * bodyLineHeight + choicesHeight + answerFooter)
            )
        }

        if event.kind == "SIGNAL" {
            let textWidth = max(80, clampedWidth - MissionFeedListLayout.rowHorizontalPadding * 2 - avatarSize - 34)
            let metaLineHeight = max(14, metaFontSize * 1.35)
            let lines = wrappedLineCount(event.text, textWidth: textWidth, fontSize: metaFontSize)
            return max(minimumRowHeight, ceil(verticalPadding + CGFloat(lines) * metaLineHeight))
        }

        let textWidth = max(80, clampedWidth - MissionFeedListLayout.rowHorizontalPadding * 2 - avatarSize - 10)
        let lines = event.text.isEmpty ? 0 : wrappedLineCount(event.text, textWidth: textWidth, fontSize: bodyFontSize)
        return max(56, ceil(verticalPadding + 26 + CGFloat(lines) * bodyLineHeight + event.attachmentHeight))
    }

    static func wrappedLineCount(_ text: String, textWidth: CGFloat, fontSize: CGFloat) -> Int {
        let charsPerLine = max(12, Int(floor(textWidth / max(6, fontSize * 0.52))))
        var totalLines = 0
        var lineChars = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                totalLines += max(1, (lineChars + charsPerLine - 1) / charsPerLine)
                lineChars = 0
            } else {
                lineChars += 1
            }
        }
        totalLines += max(1, (lineChars + charsPerLine - 1) / charsPerLine)
        return max(1, totalLines)
    }
}

struct MissionFeedSnapshot: Equatable, Sendable {
    let firstID: FeedID?
    let lastID: FeedID?
    let count: Int

    init(firstID: FeedID?, lastID: FeedID?, count: Int) {
        self.firstID = firstID
        self.lastID = lastID
        self.count = count
    }

    init(events: [DemoFeedEvent]) {
        self.firstID = events.first?.id
        self.lastID = events.last?.id
        self.count = events.count
    }
}

enum MissionFeedScrollAction: Equatable, Sendable {
    case none
    case scrollToBottom(animated: Bool)
    case preservePrependAnchor
}

enum MissionFeedScrollMetrics {
    static let defaultNearBottomThreshold: CGFloat = 80

    static func shouldBeginFeedPan(translation: CGPoint, velocity: CGPoint) -> Bool {
        let direction = velocity == .zero ? translation : velocity
        return abs(direction.y) >= abs(direction.x)
    }

    static func minContentOffsetY(topInset: CGFloat) -> CGFloat {
        -topInset
    }

    static func maxContentOffsetY(
        contentHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        boundsHeight: CGFloat
    ) -> CGFloat {
        max(-topInset, contentHeight + bottomInset - boundsHeight)
    }

    static func clampContentOffsetY(
        _ offsetY: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        boundsHeight: CGFloat
    ) -> CGFloat {
        let minY = minContentOffsetY(topInset: topInset)
        let maxY = maxContentOffsetY(
            contentHeight: contentHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            boundsHeight: boundsHeight
        )
        return min(maxY, max(minY, offsetY))
    }

    static func distanceFromBottom(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        boundsHeight: CGFloat
    ) -> CGFloat {
        let maxY = maxContentOffsetY(
            contentHeight: contentHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            boundsHeight: boundsHeight
        )
        return max(0, maxY - contentOffsetY)
    }

    static func isNearBottom(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        boundsHeight: CGFloat,
        threshold: CGFloat = defaultNearBottomThreshold
    ) -> Bool {
        distanceFromBottom(
            contentOffsetY: contentOffsetY,
            contentHeight: contentHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            boundsHeight: boundsHeight
        ) <= threshold
    }

    static func shouldAnimateBottomScroll(
        requestedAnimated: Bool,
        distanceFromBottom: CGFloat,
        viewportHeight: CGFloat
    ) -> Bool {
        guard requestedAnimated, viewportHeight > 0 else { return false }
        return distanceFromBottom <= viewportHeight * 2
    }

    static func isRowContentVisible(
        rowRect: CGRect,
        verticalPadding: CGFloat = MissionFeedListLayout.rowVerticalPadding,
        visibleTop: CGFloat,
        visibleBottom: CGFloat
    ) -> Bool {
        let inset = min(verticalPadding, max(0, rowRect.height / 2))
        let contentMinY = rowRect.minY + inset
        let contentMaxY = rowRect.maxY - inset
        guard contentMaxY > contentMinY else { return false }
        return contentMaxY > visibleTop + 1 && contentMinY < visibleBottom - 1
    }

    static func reconciledOffsetForBoundsChange(
        currentOffsetY: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        newBoundsHeight: CGFloat,
        wasNearBottom: Bool
    ) -> CGFloat {
        if wasNearBottom {
            return maxContentOffsetY(
                contentHeight: contentHeight,
                topInset: topInset,
                bottomInset: bottomInset,
                boundsHeight: newBoundsHeight
            )
        }
        return clampContentOffsetY(
            currentOffsetY,
            contentHeight: contentHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            boundsHeight: newBoundsHeight
        )
    }
}

struct MissionFeedScrollPlanner: Equatable, Sendable {
    var lastSnapshot: MissionFeedSnapshot?
    var isNearBottom = true
    var explicitPrependPending = false
    var pendingFollowAfterSend = false

    mutating func beginExplicitPrepend() {
        explicitPrependPending = true
        pendingFollowAfterSend = false
    }

    mutating func cancelExplicitPrependIfUnchanged(previousFirstID: FeedID?, currentFirstID: FeedID?) {
        if currentFirstID == previousFirstID {
            explicitPrependPending = false
        }
    }

    mutating func confirmSendSuccess(echoAlreadyArrived: Bool) -> MissionFeedScrollAction {
        isNearBottom = true
        explicitPrependPending = false
        pendingFollowAfterSend = !echoAlreadyArrived
        return .scrollToBottom(animated: true)
    }

    mutating func cancelPendingFollowAfterSend() {
        pendingFollowAfterSend = false
    }

    mutating func userDidNavigateAwayFromBottom() {
        isNearBottom = false
        pendingFollowAfterSend = false
    }

    mutating func updateIsNearBottom(_ nearBottom: Bool) {
        if nearBottom {
            isNearBottom = true
        } else {
            userDidNavigateAwayFromBottom()
        }
    }

    mutating func handleFeedChange(
        to next: MissionFeedSnapshot,
        isUserScrolling: Bool = false
    ) -> MissionFeedScrollAction {
        defer { lastSnapshot = next }

        guard next.count > 0 else {
            explicitPrependPending = false
            pendingFollowAfterSend = false
            return .none
        }

        guard let previous = lastSnapshot, previous.count > 0 else {
            explicitPrependPending = false
            pendingFollowAfterSend = false
            isNearBottom = true
            return .scrollToBottom(animated: false)
        }

        let prepended = next.firstID != previous.firstID
        let appended = next.lastID != previous.lastID

        if prepended && !appended {
            if explicitPrependPending {
                explicitPrependPending = false
                isNearBottom = false
                pendingFollowAfterSend = false
                return .preservePrependAnchor
            }
            if isNearBottom && !isUserScrolling {
                return .scrollToBottom(animated: false)
            }
            return .preservePrependAnchor
        }

        if appended && !prepended {
            if isUserScrolling {
                pendingFollowAfterSend = false
                return .none
            }
            if pendingFollowAfterSend {
                pendingFollowAfterSend = false
                isNearBottom = true
                return .scrollToBottom(animated: true)
            }
            if isNearBottom {
                return .scrollToBottom(animated: true)
            }
            return .none
        }

        if prepended && appended {
            if explicitPrependPending {
                explicitPrependPending = false
                isNearBottom = false
                pendingFollowAfterSend = false
                return .preservePrependAnchor
            }
            if isUserScrolling {
                pendingFollowAfterSend = false
                return .preservePrependAnchor
            }
            if pendingFollowAfterSend {
                pendingFollowAfterSend = false
                isNearBottom = true
                return .scrollToBottom(animated: true)
            }
            if isNearBottom {
                return .scrollToBottom(animated: true)
            }
            return .preservePrependAnchor
        }

        if !prepended && !appended && next.count != previous.count {
            if isNearBottom && !isUserScrolling {
                return .scrollToBottom(animated: false)
            }
            return .preservePrependAnchor
        }

        return .none
    }

    static func hasHumanEcho(in events: [DemoFeedEvent], after previousLastID: FeedID?) -> Bool {
        for event in events.reversed() {
            if let previousLastID, event.id == previousLastID { return false }
            if event.sender == "you" { return true }
        }
        return false
    }

    static func hiddenOpenAsk(in events: [DemoFeedEvent], visibleAsks: Set<FeedID>) -> DemoFeedEvent? {
        events.first { $0.ask?.open == true && !visibleAsks.contains($0.id) }
    }
}
