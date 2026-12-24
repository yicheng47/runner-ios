import SwiftUI
import UIKit

struct MissionView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let id: MissionID
    @State private var selectedSlot: SlotID?
    @State private var composer = MissionComposer()
    @FocusState private var composing: Bool
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmingStop = false
    @State private var feedGrid: TerminalGrid?
    @State private var menu: Menu?
    @State private var viewingToken = UUID()
    @AccessibilityFocusState private var recipientFocus: String?
    private enum Menu { case views, actions, recipients }

    init(id: MissionID, initialSlot: SlotID? = nil) {
        self.id = id
        _selectedSlot = State(initialValue: initialSlot)
    }
    var body: some View {
        let _ = locale
        Group {
            if let mission = store.mission(id), let host = store.computer(id.host) {
                missionContent(mission, host)
            }
        }
        .background { SwipeBackEnabler().frame(width: 0, height: 0) }
        .onChange(of: store.mission(id) == nil) { _, removed in if removed { dismiss() } }
    }

    private func missionContent(_ mission: DemoMission, _ host: HostStore) -> some View {
        VStack(spacing: 0) {
            header(mission, host)
            DemoNotice(offline: !store.canAct(on: id.host), reconnecting: host.isReconnecting, state: host.state).padding(.horizontal, 16).padding(.bottom, 8)
            if let error = host.missionErrors[id.local] {
                Text(error).uiFont(.badge).foregroundStyle(Palette.warning).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8).accessibilityIdentifier("mission.actionError")
            }
            ZStack {
                if selectedSlot == nil {
                    feed(mission, host)
                } else if let slot = mission.slots.first(where: { $0.id == selectedSlot }),
                          let session = store.session(slot.sessionID) {
                    TerminalPane(session: session, onResume: { perform(.resume, host, session: session.id.local) })
                        .id(session.id)
                }
            }
        }
        .background(selectedSlot == nil ? Palette.background : Palette.terminal)
        .toolbar(.hidden, for: .navigationBar)
        .keepTerminalSessionAwake()
        .overlay { if let menu { presenter(menu, mission, host) } }
        .alert("Rename mission", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { perform(.rename, host) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog(
            AppLocale.string("Stop all \(host.runningSlots(id.local)) running slots?"),
            isPresented: $confirmingStop,
            titleVisibility: .visible
        ) {
            Button("Stop all", role: .destructive) { perform(.stopAll, host) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every agent stops. The feed and event log stay, and Resume picks the conversation up.")
        }
        .onAppear {
            store.markRead(.mission(id))
            if let sessionID = selectedSessionID(in: mission) {
                store.beginViewing(sessionID, token: viewingToken)
            }
        }
        .onChange(of: selectedSessionID(in: mission)) { oldSession, newSession in
            if let oldSession { store.endViewing(oldSession, token: viewingToken) }
            if let newSession { store.beginViewing(newSession, token: viewingToken) }
        }
        .task { await host.loadFeed(id.local) }
        .onDisappear { host.endViewing(token: viewingToken); host.unfollow(id.local) }
        .onChange(of: host.missionStopped(id.local)) { _, stopped in if stopped { composing = false } }
        .onChange(of: host.archivingMissions.contains(id.local)) { _, archiving in if archiving { composing = false; confirmingStop = false; menu = nil } }
        .onChange(of: store.canAct(on: id.host) && !host.actingOnMission.contains(id.local) && !host.archivingMissions.contains(id.local)) { _, enabled in
            if !enabled { menu = nil }
        }
        .onChange(of: composer.freeQuestion(in: store, mission: id)?.id) { _, _ in composer.answer = "" }
        .onChange(of: mission.slots.map(\.id)) { _, slots in
            if let selectedSlot, !slots.contains(selectedSlot) { self.selectedSlot = nil }
            if let recipient = composer.recipient, !slots.contains(recipient) { composer.recipient = nil }
        }
    }

    private func selectedSessionID(in mission: DemoMission) -> SessionID? {
        guard let selectedSlot else { return nil }
        return mission.slots.first { $0.id == selectedSlot }?.sessionID
    }

    private func header(_ mission: DemoMission, _ host: HostStore) -> some View {
        let slot = mission.slots.first { $0.id == selectedSlot }
        let state = host.missionHeader(id.local, session: slot?.sessionID.local)
        let actions = host.missionMenu(id.local, session: slot?.sessionID.local)
        let archiving = host.archivingMissions.contains(id.local)
        let dimmed = state.dimmed || archiving
        return HStack(spacing: 4) {
            GlassCircleButton(symbol: "chevron.left", label: AppLocale.string("Back"), identifier: "mission.back") { dismiss() }
            Button { toggle(.views) } label: {
                HStack(spacing: 6) {
                    if let slot {
                        HStack(spacing: 5) {
                            PixelAvatar(seed: slot.handle, size: 20).opacity(dimmed ? 0.45 : 1)
                            Text("@" + slot.handle).uiFont(.callout, weight: .semibold).foregroundStyle(dimmed ? Palette.secondary : Palette.hue(slot.handle)).lineLimit(1).truncationMode(.tail)
                        }
                    } else {
                        Image(systemName: "flag").uiScaledFont(15).foregroundStyle(dimmed ? Palette.markOff : Palette.accent)
                        Text(mission.title).uiFont(.callout, weight: .semibold).foregroundStyle(dimmed ? Palette.secondary : Palette.text).lineLimit(1).truncationMode(.tail)
                    }
                    Image(systemName: "chevron.down").uiScaledFont(11, weight: .semibold).foregroundStyle(Palette.secondary)
                    if !archiving {
                        if state.glyph == .error {
                            StatusGlyph(kind: .error, size: .large, label: StatusGlyphKind.error.rollupAccessibilityLabel)
                            if state.pendingAskCount >= 2 {
                                PendingAskCountPill(count: state.pendingAskCount)
                            }
                        } else if state.pendingAskCount >= 2 {
                            PendingAskCountPill(count: state.pendingAskCount)
                        } else if state.pendingAskCount == 1 {
                            StatusGlyph(kind: .approval, size: .large, label: AppLocale.string("\(state.pendingAskCount) pending questions"))
                        } else {
                            if state.otherNeedsYou { Circle().fill(Palette.warning).frame(width: 7, height: 7) }
                            if let glyph = state.glyph { StatusGlyph(kind: glyph, size: .large, label: glyph.rollupAccessibilityLabel) }
                        }
                    }
                }
            }.buttonStyle(.plain).frame(maxWidth: .infinity).accessibilityLabel("Views, \(mission.title), \(state.viewName)")
                .accessibilityValue(
                    archiving
                        ? AppLocale.string("Archiving")
                        : state.otherNeedsYou
                            ? AppLocale.string("\(state.accessibilityState), another view needs you")
                            : state.accessibilityState
                ).accessibilityIdentifier("mission.views")
            let actionsDisabled = !store.canAct(on: id.host) || host.actingOnMission.contains(id.local) || archiving
            GlassCircleButton(symbol: "ellipsis", label: AppLocale.string("Mission actions"), identifier: "mission.actions") { toggle(.actions) }
                .disabled(actionsDisabled)
                .opacity(actions.isEmpty ? 0 : actionsDisabled ? 0.45 : 1).allowsHitTesting(!actions.isEmpty).accessibilityHidden(actions.isEmpty)
        }.padding(.horizontal, 12).frame(minHeight: 50).uiTextCappedAtLarge()
    }
    private func toggle(_ value: Menu) {
        composing = false
        withAnimation(.snappy(duration: 0.2)) { menu = menu == value ? nil : value }
    }
    private func close() { withAnimation(.easeOut(duration: 0.15)) { menu = nil } }
    private func select(_ slot: SlotID?) {
        selectedSlot = slot
        composing = false
    }
    @ViewBuilder private func presenter(_ menu: Menu, _ mission: DemoMission, _ host: HostStore) -> some View {
        switch menu {
        case .views:
            GlassMenuPresenter(page: viewsPage(mission, host), placement: .top(.top, inset: 50), identifier: "mission.viewList", close: close)
        case .actions:
            GlassMenuPresenter(page: actionsPage(mission, host), placement: .top(.topTrailing, inset: 50), identifier: "mission.menu", close: close)
        case .recipients:
            GlassMenuOverlay(alignment: .bottomLeading, top: 16, bottom: 66, width: 240, anchor: .bottomLeading, identifier: "mission.recipientList", close: close) {
                GlassMenuPresenterRows(page: recipientsPage(mission), focus: $recipientFocus, close: close)
                    .onAppear { recipientFocus = "mission.recipient." + (composer.recipient.flatMap { target in mission.slots.first { $0.id == target }?.handle } ?? "crew") }
            }
        }
    }
    static func viewItemTrailing(for row: MissionViewRow, selectedSlot: SlotID?) -> GlassMenuItem.Trailing {
        .mission(row.header.glyph, pendingAsks: row.slot == nil ? row.header.pendingAskCount : 0, selected: selectedSlot == row.slot?.id)
    }
    private func viewsPage(_ mission: DemoMission, _ host: HostStore) -> GlassMenuPage {
        let rows = store.missionViewRows(id)
        let items = rows.map { row in
            GlassMenuItem(id: "mission.view." + (row.slot?.handle ?? "feed"),
                leading: row.slot.map { .avatar($0.handle) } ?? .tile("flag", size: 30, tint: Palette.accent),
                title: row.title, detail: Text(row.detail),
                trailing: Self.viewItemTrailing(for: row, selectedSlot: selectedSlot),
                height: 52, titleWeight: .semibold, titleColor: row.slot.map { Palette.hue($0.handle) }, symbolSize: 16) { select(row.slot?.id) }
        }
        return GlassMenuPage(title: mission.title, titleLabel: AppLocale.string("MISSION"), groups: [Array(items.prefix(1)), Array(items.dropFirst())], width: 300, groupTitles: [1: AppLocale.string("Agents")])
    }
    private func recipientsPage(_ mission: DemoMission) -> GlassMenuPage {
        GlassMenuPage(groups: [
            [GlassMenuItem(id: "mission.recipient.crew", leading: .symbol("person.2"), title: AppLocale.string("Crew"), trailing: composer.recipient == nil ? .check : .none) { composer.recipient = nil }],
            mission.slots.map { slot in
                GlassMenuItem(id: "mission.recipient.\(slot.handle)", leading: .avatar(slot.handle), title: "@\(slot.handle)", trailing: composer.recipient == slot.id ? .check : .none, titleColor: Palette.hue(slot.handle)) { composer.recipient = slot.id }
            }
        ])
    }
    static func actionsPage(
        mission: DemoMission,
        host: HostStore,
        store: Hosts,
        selectedSlot: SlotID?,
        gridReady: Bool,
        onAction: @escaping (HostStore.MissionAction, String?) -> Void = { _, _ in }
    ) -> GlassMenuPage {
        let missionID = mission.id.local
        let session = mission.slots.first { $0.id == selectedSlot }?.sessionID.local
        let groups = host.missionMenu(missionID, session: session).map { group in
            group.map { action in
                let pinned = host.missionPinned(missionID)
                let handle = mission.slots.first { $0.id == selectedSlot }?.handle ?? ""
                let title: String = switch action {
                case .rename: AppLocale.string("Rename")
                case .pin: pinned
                    ? AppLocale.string("Unpin")
                    : AppLocale.string(LocalizedStringResource("sidebar.action.pin", defaultValue: "Pin", comment: "Sidebar action to pin a session"))
                case .linkMission: AppLocale.string("Link to chat…")
                case .unlinkMission: host.unlinkMissionLabel(missionID)
                case .archive: AppLocale.string("Archive")
                case .stopAll: AppLocale.string("Stop all")
                case .resumeAll: AppLocale.string("Resume all")
                case .stop: AppLocale.string("Stop @\(handle)")
                case .resume: AppLocale.string("Resume @\(handle)")
                }
                let symbol: String = switch action {
                case .rename: "pencil"
                case .pin: pinned ? "pin.slash" : "pin"
                case .linkMission: "link"
                case .unlinkMission: "cable.connector.slash"
                case .archive: "archivebox"
                case .stopAll, .stop: "stop"
                case .resumeAll, .resume: "play"
                }
                return GlassMenuItem(
                    id: "mission.\(action.rawValue)",
                    leading: .symbol(symbol),
                    title: title,
                    danger: action == .archive,
                    trailing: action == .linkMission ? .chevron : .none,
                    enabled: action == .resumeAll ? host.missionResumeButton(missionID, gridReady: gridReady) == .enabled : host.overviewCurrent || !action.changesRunState,
                    next: action == .linkMission ? .linkMission(host, mission: missionID, store: store) : nil
                ) {
                    if action != .linkMission {
                        onAction(action, session)
                    }
                }
            }
        }
        return GlassMenuPage(
            groups: groups,
            actionChangeKey: groups.flatMap { $0 }.map { "\($0.id):\($0.title)" }
        )
    }
    private func actionsPage(_ mission: DemoMission, _ host: HostStore) -> GlassMenuPage {
        Self.actionsPage(
            mission: mission,
            host: host,
            store: store,
            selectedSlot: selectedSlot,
            gridReady: feedGrid != nil
        ) { action, session in
            if action == .rename { name = mission.title; renaming = true }
            else if action == .stopAll { composing = false; confirmingStop = true }
            else { perform(action, host, session: session) }
        }
    }
    private func perform(_ action: HostStore.MissionAction, _ host: HostStore, session: String? = nil) {
        let newName = name.trimmingCharacters(in: .whitespacesAndNewlines), grid = feedGrid
        Task { _ = await host.actOnMission(action, mission: id.local, session: session, name: newName, columns: grid?.columns, rows: grid?.rows) }
    }

    private func feed(_ mission: DemoMission, _ host: HostStore) -> some View {
        let activeFeatures = host.activeFeatures
        let slotHandles = Dictionary(mission.slots.map { ($0.id, $0.handle) }, uniquingKeysWith: { first, _ in first })
        return MissionFeedSection(
            mission: mission,
            host: host,
            store: store,
            projection: host.feedProjection(for: id.local),
            slotHandles: slotHandles,
            canAct: store.canAct(on: id.host),
            missionStopped: host.missionStopped(id.local),
            missionArchiving: host.archivingMissions.contains(id.local),
            actingOnMission: host.actingOnMission.contains(id.local),
            supportsAnswer: activeFeatures.contains("answer"),
            supportsPost: activeFeatures.contains("post"),
            supportsDismiss: host.features.contains("dismissQuestion"),
            supportsReopen: host.features.contains("reopenQuestion"),
            composer: composer,
            composing: $composing,
            feedGrid: $feedGrid,
            onOpenRecipients: { toggle(.recipients) },
            onResumeAll: { perform(.resumeAll, host) }
        )
        .id(mission.id)
    }
}

private struct MissionFeedJumpRequest: Equatable {
    let token: Int
    let targetID: FeedID
}

enum MissionFeedStyle {
    static func senderName(_ sender: String?, neutral: String? = nil) -> String {
        if let sender {
            return sender == "you" ? AppLocale.string("you") : "@" + sender
        }
        return neutral ?? AppLocale.string("Agent")
    }
    // Your messages use the desktop's human seed.
    static func avatarSeed(_ sender: String) -> String { sender == "you" ? "human" : sender }
    @MainActor static func senderColor(_ sender: String?) -> Color {
        if let sender { Palette.hue(avatarSeed(sender)) } else { Palette.secondary }
    }
    static func previewText(_ prompt: String) -> String {
        prompt
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
    static func outcomeDetail(sender: String?, reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = sender.map { $0 == "you" ? AppLocale.string("you") : "@" + $0 }
        switch (prefix, trimmed.isEmpty) {
        case (let name?, false): return "\(name) · \(trimmed)"
        case (let name?, true): return name
        case (nil, false): return trimmed
        case (nil, true): return ""
        }
    }
}

@MainActor @Observable
private final class MissionFeedScrollState {
    private(set) var visibleAsks: Set<FeedID> = []
    private(set) var askPositions: [FeedID: MissionAskScrollPosition] = [:]
    private(set) var loadingOlder = false
    @ObservationIgnored var planner: MissionFeedScrollPlanner

    init(initialSnapshot: MissionFeedSnapshot? = nil) {
        self.planner = MissionFeedScrollPlanner(lastSnapshot: initialSnapshot)
    }

    func setAskVisibility(visible: Set<FeedID>, positions: [FeedID: MissionAskScrollPosition]) {
        if visibleAsks != visible {
            visibleAsks = visible
        }
        if askPositions != positions {
            askPositions = positions
        }
    }

    func setLoadingOlder(_ next: Bool) {
        if loadingOlder != next {
            loadingOlder = next
        }
    }

    func clearOnDisappear() {
        if !visibleAsks.isEmpty { visibleAsks.removeAll() }
        if !askPositions.isEmpty { askPositions.removeAll() }
        if loadingOlder { loadingOlder = false }
    }
}

private struct MissionFeedSection: View {
    let mission: DemoMission
    let host: HostStore
    let store: Hosts
    let projection: MissionFeedProjection
    let slotHandles: [SlotID: String]
    let canAct: Bool
    let missionStopped: Bool
    let missionArchiving: Bool
    let actingOnMission: Bool
    let supportsAnswer: Bool
    let supportsPost: Bool
    let supportsDismiss: Bool
    let supportsReopen: Bool
    let composer: MissionComposer
    let composing: FocusState<Bool>.Binding
    @Binding var feedGrid: TerminalGrid?
    let onOpenRecipients: () -> Void
    let onResumeAll: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.uiTextSize) private var uiTextSize
    @Environment(\.uiTextSizeCap) private var uiTextSizeCap
    @State private var scrollState: MissionFeedScrollState
    @State private var pendingBarState = MissionPendingBarState()
    @State private var sendScrollToken = 0
    @State private var jumpRequest: MissionFeedJumpRequest?
    @UIScaledMetric(relativeTo: .body) private var messageAvatarSize: CGFloat = 28
    @UIScaledMetric(relativeTo: .body) private var askAvatarSize: CGFloat = 22
    @UIScaledMetric(relativeTo: .body) private var choiceMinHeight: CGFloat = 40
    @UIScaledMetric(relativeTo: .body) private var askScrollHeight: CGFloat = 280

    init(
        mission: DemoMission,
        host: HostStore,
        store: Hosts,
        projection: MissionFeedProjection,
        slotHandles: [SlotID: String],
        canAct: Bool,
        missionStopped: Bool,
        missionArchiving: Bool,
        actingOnMission: Bool,
        supportsAnswer: Bool,
        supportsPost: Bool,
        supportsDismiss: Bool,
        supportsReopen: Bool,
        composer: MissionComposer,
        composing: FocusState<Bool>.Binding,
        feedGrid: Binding<TerminalGrid?>,
        onOpenRecipients: @escaping () -> Void,
        onResumeAll: @escaping () -> Void
    ) {
        self.mission = mission
        self.host = host
        self.store = store
        self.projection = projection
        self.slotHandles = slotHandles
        self.canAct = canAct
        self.missionStopped = missionStopped
        self.missionArchiving = missionArchiving
        self.actingOnMission = actingOnMission
        self.supportsAnswer = supportsAnswer
        self.supportsPost = supportsPost
        self.supportsDismiss = supportsDismiss
        self.supportsReopen = supportsReopen
        self.composer = composer
        self.composing = composing
        _feedGrid = feedGrid
        self.onOpenRecipients = onOpenRecipients
        self.onResumeAll = onResumeAll
        _scrollState = State(initialValue: MissionFeedScrollState(initialSnapshot: MissionFeedSnapshot(events: projection.events)))
    }

    private func triggerJump(to targetID: FeedID) {
        scrollState.planner.userDidNavigateAwayFromBottom()
        jumpRequest = MissionFeedJumpRequest(token: (jumpRequest?.token ?? 0) + 1, targetID: targetID)
    }

    var body: some View {
        let _ = projection.events.count
        let canActOnMission = canAct && !missionStopped && !actingOnMission && !missionArchiving
        VStack(spacing: 0) {
            MissionPendingQuestionsHeader(
                missionID: mission.id,
                pendingQuestions: projection.pendingQuestions,
                hasEarlier: projection.hasEarlier,
                loadingOlder: scrollState.loadingOlder,
                visibleAsks: scrollState.visibleAsks,
                askPositions: scrollState.askPositions,
                stopped: missionStopped || missionArchiving,
                canActOnMission: canActOnMission,
                supportsAnswer: supportsAnswer,
                supportsDismiss: supportsDismiss,
                composerFreeQuestionID: composer.freeQuestion(in: store, mission: mission.id)?.id,
                host: host,
                store: store,
                barState: $pendingBarState,
                onJump: triggerJump,
                onLoadOlder: loadEarlier,
                onFocusComposer: { composing.wrappedValue = true }
            )

            MissionFeedTableViewRepresentable(
                missionID: mission.id,
                projection: projection,
                eventsVersion: projection.version,
                fullRebuildVersion: projection.fullRebuildVersion,
                hasEarlier: projection.hasEarlier,
                loadingOlder: scrollState.loadingOlder,
                slotHandles: slotHandles,
                canActOnMission: canActOnMission,
                supportsAnswer: supportsAnswer,
                supportsDismiss: supportsDismiss,
                supportsReopen: supportsReopen,
                theme: store.preferences.theme,
                locale: locale,
                uiTextSize: uiTextSize,
                uiTextSizeCap: uiTextSizeCap,
                host: host,
                store: store,
                scrollState: scrollState,
                sendScrollToken: sendScrollToken,
                jumpRequest: jumpRequest,
                messageAvatarSize: messageAvatarSize,
                askAvatarSize: askAvatarSize,
                choiceMinHeight: choiceMinHeight,
                askScrollHeight: askScrollHeight,
                onLoadEarlier: loadEarlier,
                onJump: triggerJump
            )
            .allowsHitTesting(!missionArchiving)
            .accessibilityHidden(missionArchiving)
            .background {
                GeometryReader { geometry in
                    GhosttyGridProbe(size: geometry.size, style: TerminalMetricsStyle(preferences: store.preferences)) { feedGrid = $0 }
                        .frame(width: 1, height: 1).opacity(0).accessibilityHidden(true)
                }
            }
            .overlay {
                if missionArchiving {
                    ArchivingOverlayView(
                        identifier: "mission",
                        scrimColor: Palette.background
                    )
                    .transition(.opacity)
                } else if missionStopped {
                    StoppedChatOverlayView(
                        state: .card(host.missionResumeButton(mission.id.local, gridReady: feedGrid != nil)),
                        title: AppLocale.string("Mission stopped"),
                        detail: AppLocale.string("Every agent is stopped, but the feed and event log are kept. Resume all to pick up where the crew left off."),
                        resumeLabel: AppLocale.string("Resume all"),
                        identifier: "mission",
                        scrimColor: Palette.background,
                        resume: onResumeAll
                    )
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: missionArchiving)

            if supportsPost {
                MissionComposerBar(
                    mission: mission,
                    host: host,
                    store: store,
                    composer: composer,
                    composing: composing,
                    onOpenRecipients: onOpenRecipients,
                    onConfirmedSend: { echoAlreadyArrived in
                        _ = scrollState.planner.confirmSendSuccess(echoAlreadyArrived: echoAlreadyArrived)
                        sendScrollToken += 1
                    }
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Palette.background)
            } else {
                // Keep the feed bounded above the bottom safe area when no composer is shown.
                Color.clear.frame(height: 0)
            }
        }
        .onChange(of: projection.pendingQuestions) { _, next in
            if let loadedFeedID = pendingBarState.reconcile(with: next, visibleAsks: scrollState.visibleAsks) {
                triggerJump(to: loadedFeedID)
            }
        }
        .onChange(of: scrollState.visibleAsks) { _, nextVisible in
            _ = pendingBarState.reconcile(with: projection.pendingQuestions, visibleAsks: nextVisible)
        }
        .onChange(of: missionStopped || missionArchiving) { _, stopped in
            if stopped {
                pendingBarState = MissionPendingBarState()
            }
        }
        .onDisappear {
            scrollState.clearOnDisappear()
        }
    }

    private func loadEarlier() {
        guard !scrollState.loadingOlder else { return }
        let missionLocalID = mission.id.local
        let previousFirstID = projection.events.first?.id
        scrollState.setLoadingOlder(true)
        scrollState.planner.beginExplicitPrepend()
        Task {
            await host.olderFeed(missionLocalID)
            scrollState.planner.cancelExplicitPrependIfUnchanged(
                previousFirstID: previousFirstID,
                currentFirstID: projection.events.first?.id
            )
            scrollState.setLoadingOlder(false)
        }
    }
}

private struct MissionLoadEarlierButton: View {
    let loadingOlder: Bool
    let onLoadEarlier: () -> Void

    var body: some View {
        Button("Load earlier messages", action: onLoadEarlier)
            .uiFont(.subbody, weight: .medium)
            .disabled(loadingOlder)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MissionFeedRowAppearance: Equatable {
    let canActOnMission: Bool
    let supportsAnswer: Bool
    let supportsDismiss: Bool
    let supportsReopen: Bool
    let theme: TerminalThemeID
    let locale: Locale
    let uiTextSize: UITextSizePreset
    let uiTextSizeCap: UITextSizePreset?
    let dynamicTypeSize: DynamicTypeSize
    let messageAvatarSize: CGFloat
    let askAvatarSize: CGFloat
    let choiceMinHeight: CGFloat
    let askScrollHeight: CGFloat
    let slotHandles: [SlotID: String]

    func typographyDiffers(from other: Self) -> Bool {
        locale != other.locale
            || uiTextSize != other.uiTextSize
            || uiTextSizeCap != other.uiTextSizeCap
            || dynamicTypeSize != other.dynamicTypeSize
            || messageAvatarSize != other.messageAvatarSize
            || askAvatarSize != other.askAvatarSize
            || choiceMinHeight != other.choiceMinHeight
            || askScrollHeight != other.askScrollHeight
    }
}

private final class MissionFeedCell: UITableViewCell {
    static let loadEarlierReuseID = "mission.feed.loadEarlier"
    static let signalReuseID = "mission.feed.signal"
    static let goalReuseID = "mission.feed.goal"
    static let messageReuseID = "mission.feed.message"
    static let askReuseID = "mission.feed.ask"

    var representedEventID: FeedID?
    var configuredItem: MissionFeedItem?
    var configuredEvent: DemoFeedEvent?
    var configuredAppearance: MissionFeedRowAppearance?
    var configuredLoadingOlder: Bool?
}

private final class MissionFeedTableView: UITableView {
    private(set) var isResizingBounds = false
    private var lastReportedBoundsSize = CGSize.zero
    var onBoundsSizeChanged: ((CGSize, CGSize) -> Void)?
    var onDidLayoutSubviews: (() -> Void)?
    var onDidMoveToWindow: (() -> Void)?

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer,
           !MissionFeedScrollMetrics.shouldBeginFeedPan(
               translation: panGestureRecognizer.translation(in: self),
               velocity: panGestureRecognizer.velocity(in: self)
           ) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    override var bounds: CGRect {
        willSet {
            if abs(newValue.size.width - bounds.size.width) > 0.5
                || abs(newValue.size.height - bounds.size.height) > 0.5 {
                isResizingBounds = true
            }
        }
        didSet {
            if isResizingBounds {
                isResizingBounds = false
                if abs(bounds.size.width - lastReportedBoundsSize.width) > 0.5
                    || abs(bounds.size.height - lastReportedBoundsSize.height) > 0.5 {
                    let oldSize = lastReportedBoundsSize
                    lastReportedBoundsSize = bounds.size
                    onBoundsSizeChanged?(oldSize, bounds.size)
                }
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onDidMoveToWindow?()
        }
    }

    override func layoutSubviews() {
        let sizeChanged = abs(bounds.size.width - lastReportedBoundsSize.width) > 0.5
            || abs(bounds.size.height - lastReportedBoundsSize.height) > 0.5
        if sizeChanged {
            isResizingBounds = true
        }
        // Apply estimate corrections in the same frame as the rows, before a nested pan can start.
        let atBottom = !sizeChanged && abs(bounds.maxY - contentSize.height - adjustedContentInset.bottom) < 1
        if atBottom && !isDragging && !isDecelerating {
            UIView.performWithoutAnimation { super.layoutSubviews() }
        } else {
            super.layoutSubviews()
        }
        if sizeChanged {
            isResizingBounds = false
            let oldSize = lastReportedBoundsSize
            lastReportedBoundsSize = bounds.size
            onBoundsSizeChanged?(oldSize, bounds.size)
        }
        onDidLayoutSubviews?()
    }
}

private struct MissionFeedTableViewRepresentable: UIViewRepresentable {
    let missionID: MissionID
    let projection: MissionFeedProjection
    let eventsVersion: UInt64
    let fullRebuildVersion: UInt64
    let hasEarlier: Bool
    let loadingOlder: Bool
    let slotHandles: [SlotID: String]
    let canActOnMission: Bool
    let supportsAnswer: Bool
    let supportsDismiss: Bool
    let supportsReopen: Bool
    let theme: TerminalThemeID
    let locale: Locale
    let uiTextSize: UITextSizePreset
    let uiTextSizeCap: UITextSizePreset?
    let host: HostStore
    let store: Hosts
    let scrollState: MissionFeedScrollState
    let sendScrollToken: Int
    let jumpRequest: MissionFeedJumpRequest?
    let messageAvatarSize: CGFloat
    let askAvatarSize: CGFloat
    let choiceMinHeight: CGFloat
    let askScrollHeight: CGFloat
    let onLoadEarlier: () -> Void
    let onJump: (FeedID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(missionID: missionID, host: host, store: store, scrollState: scrollState)
    }

    func makeUIView(context: Context) -> MissionFeedTableView {
        let tableView = MissionFeedTableView(frame: .zero, style: .plain)
        // Keep UIKit from invalidating row heights before the coordinator captures the reading position.
        tableView.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory(context.environment.dynamicTypeSize)
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.allowsSelection = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 80
        tableView.sectionHeaderHeight = 0
        tableView.sectionFooterHeight = 0
        tableView.sectionHeaderTopPadding = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.contentInsetAdjustmentBehavior = .never
        let topSpacer = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: MissionFeedListLayout.topHeaderHeight))
        topSpacer.backgroundColor = .clear
        topSpacer.isUserInteractionEnabled = false
        tableView.tableHeaderView = topSpacer
        tableView.contentInset = UIEdgeInsets(
            top: 0,
            left: 0,
            bottom: MissionFeedListLayout.bottomContentInset,
            right: 0
        )
        tableView.verticalScrollIndicatorInsets = .zero
        tableView.keyboardDismissMode = .interactive
        tableView.alwaysBounceHorizontal = false
        tableView.showsHorizontalScrollIndicator = false
        tableView.alwaysBounceVertical = true
        tableView.accessibilityIdentifier = "mission.feed"

        tableView.register(MissionFeedCell.self, forCellReuseIdentifier: MissionFeedCell.loadEarlierReuseID)
        tableView.register(MissionFeedCell.self, forCellReuseIdentifier: MissionFeedCell.signalReuseID)
        tableView.register(MissionFeedCell.self, forCellReuseIdentifier: MissionFeedCell.goalReuseID)
        tableView.register(MissionFeedCell.self, forCellReuseIdentifier: MissionFeedCell.messageReuseID)
        tableView.register(MissionFeedCell.self, forCellReuseIdentifier: MissionFeedCell.askReuseID)

        let coordinator = context.coordinator
        coordinator.attach(to: tableView)
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.onBoundsSizeChanged = { [weak coordinator] oldSize, newSize in
            coordinator?.handleBoundsSizeChanged(from: oldSize, to: newSize)
        }
        tableView.onDidLayoutSubviews = { [weak coordinator] in
            coordinator?.handleDidLayoutSubviews()
        }
        tableView.onDidMoveToWindow = { [weak coordinator] in
            coordinator?.handleDidMoveToWindow()
        }
        return tableView
    }

    func updateUIView(_ tableView: MissionFeedTableView, context: Context) {
        let appearance = MissionFeedRowAppearance(
            canActOnMission: canActOnMission,
            supportsAnswer: supportsAnswer,
            supportsDismiss: supportsDismiss,
            supportsReopen: supportsReopen,
            theme: theme,
            locale: locale,
            uiTextSize: uiTextSize,
            uiTextSizeCap: uiTextSizeCap,
            dynamicTypeSize: context.environment.dynamicTypeSize,
            messageAvatarSize: messageAvatarSize,
            askAvatarSize: askAvatarSize,
            choiceMinHeight: choiceMinHeight,
            askScrollHeight: askScrollHeight,
            slotHandles: slotHandles
        )
        context.coordinator.applyUpdate(
            projection: projection,
            eventsVersion: eventsVersion,
            fullRebuildVersion: fullRebuildVersion,
            hasEarlier: hasEarlier,
            loadingOlder: loadingOlder,
            appearance: appearance,
            sendScrollToken: sendScrollToken,
            jumpRequest: jumpRequest,
            onLoadEarlier: onLoadEarlier,
            onJump: onJump
        )
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        private let missionID: MissionID
        private let host: HostStore
        private let store: Hosts
        private let scrollState: MissionFeedScrollState
        private weak var tableView: MissionFeedTableView?

        private var items: [MissionFeedItem] = []
        private var eventsByID: [FeedID: DemoFeedEvent] = [:]
        private var loadingOlder = false
        private var onLoadEarlier: () -> Void = {}
        private var onJump: (FeedID) -> Void = { _ in }
        private var appearance = MissionFeedRowAppearance(
            canActOnMission: false,
            supportsAnswer: false,
            supportsDismiss: false,
            supportsReopen: false,
            theme: .runner,
            locale: .autoupdatingCurrent,
            uiTextSize: .default,
            uiTextSizeCap: nil,
            dynamicTypeSize: .large,
            messageAvatarSize: 28,
            askAvatarSize: 22,
            choiceMinHeight: 40,
            askScrollHeight: 280,
            slotHandles: [:]
        )

        private var measuredHeights: [FeedID: CGFloat] = [:]
        private var estimatedHeights: [FeedID: CGFloat] = [:]
        private var openAskRows: [(row: Int, id: FeedID)] = []
        private let documents = NSCache<NSString, MissionMarkdown>()
        private var lastMeasuredWidth: CGFloat = 0

        private var hasLoadedTableData = false
        private weak var lastProjection: MissionFeedProjection?
        private var lastEventsVersion: UInt64?
        private var lastFullRebuildVersion: UInt64?
        private var lastHasEarlier = false
        private var needsInitialBottomScroll = true
        private var lastSendScrollToken = 0
        private var lastJumpRequestToken = 0
        private var pendingBottomFollow = false
        private var pendingJumpTarget: FeedID?
        private var userDragActive = false
        private var isProgrammaticScroll = false
        private var isApplyingDataUpdate = false
        private var isInSwiftUIUpdate = false
        private var pendingVisibleAsksPublish = false

        init(missionID: MissionID, host: HostStore, store: Hosts, scrollState: MissionFeedScrollState) {
            self.missionID = missionID
            self.host = host
            self.store = store
            self.scrollState = scrollState
            documents.countLimit = 128
            documents.totalCostLimit = 1_048_576
        }

        func attach(to tableView: MissionFeedTableView) {
            self.tableView = tableView
        }

        private var isUserScrolling: Bool {
            guard let tableView else { return false }
            return tableView.isDragging || tableView.isDecelerating || userDragActive
        }

        private var lastEventRowIndex: Int? {
            items.lastIndex { item in
                if case .event = item { return true }
                return false
            }
        }

        private func indexPath(for eventID: FeedID) -> IndexPath? {
            guard let row = items.firstIndex(of: .event(eventID)) else { return nil }
            return IndexPath(row: row, section: 0)
        }

        private var bottomContentOffsetY: CGFloat {
            guard let tableView else { return 0 }
            return MissionFeedScrollMetrics.maxContentOffsetY(
                contentHeight: tableView.contentSize.height,
                topInset: tableView.adjustedContentInset.top,
                bottomInset: tableView.adjustedContentInset.bottom,
                boundsHeight: tableView.bounds.height
            )
        }

        private func clampContentOffsetY(_ offsetY: CGFloat) -> CGFloat {
            guard let tableView else { return offsetY }
            return MissionFeedScrollMetrics.clampContentOffsetY(
                offsetY,
                contentHeight: tableView.contentSize.height,
                topInset: tableView.adjustedContentInset.top,
                bottomInset: tableView.adjustedContentInset.bottom,
                boundsHeight: tableView.bounds.height
            )
        }

        private func currentDistanceFromBottom() -> CGFloat {
            guard let tableView else { return 0 }
            return MissionFeedScrollMetrics.distanceFromBottom(
                contentOffsetY: tableView.contentOffset.y,
                contentHeight: tableView.contentSize.height,
                topInset: tableView.adjustedContentInset.top,
                bottomInset: tableView.adjustedContentInset.bottom,
                boundsHeight: tableView.bounds.height
            )
        }

        private func isCurrentlyNearBottom() -> Bool {
            guard let tableView else { return true }
            return MissionFeedScrollMetrics.isNearBottom(
                contentOffsetY: tableView.contentOffset.y,
                contentHeight: tableView.contentSize.height,
                topInset: tableView.adjustedContentInset.top,
                bottomInset: tableView.adjustedContentInset.bottom,
                boundsHeight: tableView.bounds.height
            )
        }

        func applyUpdate(
            projection: MissionFeedProjection,
            eventsVersion: UInt64,
            fullRebuildVersion: UInt64,
            hasEarlier: Bool,
            loadingOlder: Bool,
            appearance: MissionFeedRowAppearance,
            sendScrollToken: Int,
            jumpRequest: MissionFeedJumpRequest?,
            onLoadEarlier: @escaping () -> Void,
            onJump: @escaping (FeedID) -> Void
        ) {
            let events = projection.events
            isInSwiftUIUpdate = true
            defer { isInSwiftUIUpdate = false }

            self.onLoadEarlier = onLoadEarlier
            self.onJump = onJump
            let oldAppearance = self.appearance
            let oldLoadingOlder = self.loadingOlder
            self.appearance = appearance
            self.loadingOlder = loadingOlder

            if let pendingJumpTarget, !events.contains(where: { $0.id == pendingJumpTarget }) {
                self.pendingJumpTarget = nil
            }

            let typographyChanged = hasLoadedTableData && oldAppearance.typographyDiffers(from: appearance)
            if typographyChanged {
                measuredHeights.removeAll()
                estimatedHeights.removeAll()
            }

            let appearanceChanged = hasLoadedTableData && oldAppearance != appearance
            let loadingOlderChanged = hasLoadedTableData && oldLoadingOlder != loadingOlder
            let snapshot = MissionFeedSnapshot(events: events)
            let action = scrollState.planner.handleFeedChange(
                to: snapshot,
                isUserScrolling: isUserScrolling
            )

            let sameProjection = lastProjection === projection
            let oldEventCount = items.count - (lastHasEarlier ? 1 : 0)
            let unchangedFeedData = hasLoadedTableData
                && sameProjection
                && !typographyChanged
                && lastEventsVersion == eventsVersion
                && lastFullRebuildVersion == fullRebuildVersion
                && lastHasEarlier == hasEarlier
                && oldEventCount == events.count

            if unchangedFeedData {
                if appearanceChanged || loadingOlderChanged {
                    reconfigureVisibleCells(
                        changedEventIDs: [],
                        allVisible: appearanceChanged,
                        includeLoadEarlier: loadingOlderChanged || appearanceChanged,
                        invalidateLayout: false
                    )
                }
            } else if let tableView,
                      hasLoadedTableData,
                      sameProjection,
                      !typographyChanged,
                      lastFullRebuildVersion == fullRebuildVersion,
                      lastHasEarlier == hasEarlier,
                      oldEventCount > 0,
                      events.count > oldEventCount,
                      case .event(let oldLastID) = items.last,
                      events[oldEventCount - 1].id == oldLastID,
                      case .event(let oldFirstID) = items[lastHasEarlier ? 1 : 0],
                      events[0].id == oldFirstID,
                      tableView.window != nil,
                      tableView.bounds.width > 0,
                      tableView.numberOfRows(inSection: 0) == items.count {
                // Strictly ordered tail append: prefix events[0..<oldEventCount] did not change.
                let oldItemCount = items.count
                let addedEvents = events[oldEventCount...]
                for event in addedEvents {
                    let row = items.count
                    items.append(.event(event.id))
                    eventsByID[event.id] = event
                    if event.ask?.open == true {
                        openAskRows.append((row: row, id: event.id))
                    }
                }
                lastProjection = projection
                lastEventsVersion = eventsVersion
                lastFullRebuildVersion = fullRebuildVersion
                lastHasEarlier = hasEarlier
                let addedIndexPaths = (oldItemCount ..< items.count).map { IndexPath(row: $0, section: 0) }
                performDataUpdate {
                    UIView.performWithoutAnimation {
                        tableView.insertRows(at: addedIndexPaths, with: .none)
                    }
                }
                if appearanceChanged || loadingOlderChanged {
                    reconfigureVisibleCells(
                        changedEventIDs: [],
                        allVisible: appearanceChanged,
                        includeLoadEarlier: loadingOlderChanged || appearanceChanged,
                        invalidateLayout: false
                    )
                }
                if let targetID = pendingJumpTarget, let targetPath = indexPath(for: targetID) {
                    jumpToTargetImmediate(at: targetPath)
                } else if needsInitialBottomScroll {
                    needsInitialBottomScroll = false
                    scrollToBottomImmediate()
                } else if case .scrollToBottom(let animated) = action {
                    scrollToBottom(animated: animated)
                }
            } else {
                let oldItems = items
                let oldEventsByID = eventsByID
                let newItems = MissionFeedListLayout.items(for: events, hasEarlier: hasEarlier)
                var newEventsByID: [FeedID: DemoFeedEvent] = [:]
                newEventsByID.reserveCapacity(events.count)
                var newOpenAskRows: [(row: Int, id: FeedID)] = []
                let rowOffset = hasEarlier ? 1 : 0
                for (index, event) in events.enumerated() {
                    newEventsByID[event.id] = event
                    if event.ask?.open == true {
                        newOpenAskRows.append((row: index + rowOffset, id: event.id))
                    }
                }
                openAskRows = newOpenAskRows

                var changedEventIDs: Set<FeedID> = []
                for (id, newEvent) in newEventsByID {
                    if let oldEvent = oldEventsByID[id], oldEvent != newEvent {
                        changedEventIDs.insert(id)
                        measuredHeights.removeValue(forKey: id)
                        estimatedHeights.removeValue(forKey: id)
                    }
                }

                lastProjection = projection
                lastEventsVersion = eventsVersion
                lastFullRebuildVersion = fullRebuildVersion
                lastHasEarlier = hasEarlier

                applyItemChanges(
                    oldItems: oldItems,
                    newItems: newItems,
                    newEventsByID: newEventsByID,
                    changedEventIDs: changedEventIDs,
                    appearanceChanged: appearanceChanged,
                    typographyChanged: typographyChanged,
                    loadingOlderChanged: loadingOlderChanged,
                    action: action
                )
            }

            if sendScrollToken != lastSendScrollToken {
                lastSendScrollToken = sendScrollToken
                pendingJumpTarget = nil
                scrollState.planner.updateIsNearBottom(true)
                scrollToBottom(animated: true)
            }

            if let jumpRequest, jumpRequest.token != lastJumpRequestToken {
                lastJumpRequestToken = jumpRequest.token
                pendingBottomFollow = false
                scrollState.planner.userDidNavigateAwayFromBottom()
                jumpToTarget(jumpRequest.targetID)
            }

            scheduleVisibleAsksRefresh()
        }

        private func applyItemChanges(
            oldItems: [MissionFeedItem],
            newItems: [MissionFeedItem],
            newEventsByID: [FeedID: DemoFeedEvent],
            changedEventIDs: Set<FeedID>,
            appearanceChanged: Bool,
            typographyChanged: Bool,
            loadingOlderChanged: Bool,
            action: MissionFeedScrollAction
        ) {
            guard let tableView else {
                items = newItems
                eventsByID = newEventsByID
                return
            }

            if !hasLoadedTableData {
                items = newItems
                eventsByID = newEventsByID
                hasLoadedTableData = true
                performDataUpdate {
                    tableView.reloadData()
                }
                if !items.isEmpty && tableView.window != nil && tableView.bounds.width > 0 && tableView.bounds.height > 0 {
                    needsInitialBottomScroll = false
                    scrollToBottomImmediate()
                } else {
                    needsInitialBottomScroll = true
                }
                return
            }

            let isPureAppend = !oldItems.isEmpty
                && newItems.count > oldItems.count
                && newItems.starts(with: oldItems)
                && tableView.window != nil
                && tableView.bounds.width > 0
                && tableView.numberOfRows(inSection: 0) == oldItems.count

            // Typography changes invalidate the heights of offscreen rows too. Reuse the anchored reload below.
            if newItems == oldItems && !typographyChanged {
                items = newItems
                eventsByID = newEventsByID
                if !changedEventIDs.isEmpty || appearanceChanged || loadingOlderChanged {
                    reconfigureVisibleCells(
                        changedEventIDs: changedEventIDs,
                        allVisible: appearanceChanged,
                        includeLoadEarlier: loadingOlderChanged || appearanceChanged,
                        invalidateLayout: !changedEventIDs.isEmpty
                    )
                    if scrollState.planner.isNearBottom && !isUserScrolling && !changedEventIDs.isEmpty {
                        pinToBottomIfNeeded()
                    }
                }
                return
            }

            if isPureAppend && !typographyChanged {
                items = newItems
                eventsByID = newEventsByID
                let addedIndexPaths = (oldItems.count ..< newItems.count).map { IndexPath(row: $0, section: 0) }
                performDataUpdate {
                    UIView.performWithoutAnimation {
                        tableView.insertRows(at: addedIndexPaths, with: .none)
                    }
                }
                if !changedEventIDs.isEmpty || appearanceChanged || loadingOlderChanged {
                    reconfigureVisibleCells(
                        changedEventIDs: changedEventIDs,
                        allVisible: appearanceChanged,
                        includeLoadEarlier: loadingOlderChanged || appearanceChanged,
                        invalidateLayout: !changedEventIDs.isEmpty
                    )
                }
                if let targetID = pendingJumpTarget, let targetPath = indexPath(for: targetID) {
                    jumpToTargetImmediate(at: targetPath)
                } else if needsInitialBottomScroll {
                    needsInitialBottomScroll = false
                    scrollToBottomImmediate()
                } else if case .scrollToBottom(let animated) = action {
                    scrollToBottom(animated: animated)
                }
                return
            }

            // Prepend, initial empty -> non-empty fill, or structural change (such as toggling Load earlier).
            let visibleAnchor = captureVisibleEventAnchor()
            items = newItems
            eventsByID = newEventsByID

            performDataUpdate {
                UIView.performWithoutAnimation {
                    if typographyChanged {
                        tableView.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory(appearance.dynamicTypeSize)
                        tableView.updateTraitsIfNeeded()
                    }
                    tableView.reloadData()
                }
            }

            guard !items.isEmpty else {
                needsInitialBottomScroll = true
                pendingBottomFollow = false
                pendingJumpTarget = nil
                return
            }

            guard tableView.window != nil && tableView.bounds.width > 0 && tableView.bounds.height > 0 else {
                if action == .scrollToBottom(animated: false) || action == .scrollToBottom(animated: true) {
                    needsInitialBottomScroll = true
                }
                return
            }

            if let targetID = pendingJumpTarget, let targetPath = indexPath(for: targetID) {
                jumpToTargetImmediate(at: targetPath)
                return
            }

            switch action {
            case .scrollToBottom:
                needsInitialBottomScroll = false
                scrollToBottomImmediate()
            case .preservePrependAnchor:
                needsInitialBottomScroll = false
                if let anchor = visibleAnchor, let targetPath = indexPath(for: anchor.eventID) {
                    restoreAnchorImmediate(at: targetPath, targetScreenMinY: anchor.screenMinY)
                }
            case .none:
                if needsInitialBottomScroll {
                    needsInitialBottomScroll = false
                    scrollToBottomImmediate()
                } else if scrollState.planner.isNearBottom && !isUserScrolling {
                    scrollToBottomImmediate()
                } else if let anchor = visibleAnchor, let targetPath = indexPath(for: anchor.eventID) {
                    restoreAnchorImmediate(at: targetPath, targetScreenMinY: anchor.screenMinY)
                }
            }
        }

        private func reconfigureVisibleCells(
            changedEventIDs: Set<FeedID>,
            allVisible: Bool,
            includeLoadEarlier: Bool,
            invalidateLayout: Bool
        ) {
            guard let tableView else { return }
            var targetPaths: Set<IndexPath> = []
            if !changedEventIDs.isEmpty {
                for (row, item) in items.enumerated() {
                    if case .event(let id) = item, changedEventIDs.contains(id) {
                        targetPaths.insert(IndexPath(row: row, section: 0))
                    }
                }
            }
            if includeLoadEarlier, items.first == .loadEarlier {
                targetPaths.insert(IndexPath(row: 0, section: 0))
            }
            if allVisible {
                for indexPath in tableView.indexPathsForVisibleRows ?? [] where indexPath.row < items.count {
                    targetPaths.insert(indexPath)
                }
            }
            guard !targetPaths.isEmpty else { return }
            let sortedPaths = targetPaths.sorted()
            let canUseReconfigureRows = tableView.window != nil
                && tableView.bounds.width > 0
                && tableView.numberOfRows(inSection: 0) == items.count
            if canUseReconfigureRows {
                performDataUpdate {
                    UIView.performWithoutAnimation {
                        tableView.reconfigureRows(at: sortedPaths)
                    }
                }
            } else {
                var reconfiguredAny = false
                for indexPath in sortedPaths {
                    if let cell = tableView.cellForRow(at: indexPath) as? MissionFeedCell {
                        configure(cell, for: items[indexPath.row])
                        reconfiguredAny = true
                    }
                }
                if reconfiguredAny && invalidateLayout {
                    performDataUpdate {
                        UIView.performWithoutAnimation {
                            tableView.performBatchUpdates(nil)
                        }
                    }
                }
            }
        }

        private func captureVisibleEventAnchor() -> (eventID: FeedID, screenMinY: CGFloat)? {
            guard let tableView else { return nil }
            let visibleTop = tableView.contentOffset.y + tableView.adjustedContentInset.top
            let visibleBottom = tableView.bounds.maxY - tableView.adjustedContentInset.bottom
            let sorted = (tableView.indexPathsForVisibleRows ?? []).sorted()
            for indexPath in sorted {
                guard indexPath.row < items.count, case .event(let id) = items[indexPath.row] else { continue }
                let rect = tableView.rectForRow(at: indexPath)
                if MissionFeedScrollMetrics.isRowContentVisible(rowRect: rect, visibleTop: visibleTop, visibleBottom: visibleBottom) {
                    return (eventID: id, screenMinY: rect.minY - tableView.contentOffset.y)
                }
            }
            return nil
        }

        private func performDataUpdate(_ body: () -> Void) {
            let previous = isApplyingDataUpdate
            isApplyingDataUpdate = true
            defer { isApplyingDataUpdate = previous }
            body()
        }

        private func performProgrammaticScroll(_ body: () -> Void) {
            let previous = isProgrammaticScroll
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = previous }
            body()
        }

        private func scrollToBottom(animated: Bool) {
            guard let tableView, let lastRow = lastEventRowIndex else { return }
            guard tableView.window != nil && tableView.bounds.width > 0 && tableView.bounds.height > 0 else {
                needsInitialBottomScroll = true
                return
            }
            needsInitialBottomScroll = false
            let lastIndexPath = IndexPath(row: lastRow, section: 0)
            let distance = currentDistanceFromBottom()
            if distance <= 1 && tableView.cellForRow(at: lastIndexPath) != nil {
                pendingBottomFollow = false
                return
            }
            let shouldAnimate = MissionFeedScrollMetrics.shouldAnimateBottomScroll(
                requestedAnimated: animated,
                distanceFromBottom: distance,
                viewportHeight: tableView.bounds.height
            )
            if shouldAnimate {
                pendingBottomFollow = true
                performProgrammaticScroll {
                    tableView.scrollToRow(at: lastIndexPath, at: .bottom, animated: true)
                }
            } else {
                pendingBottomFollow = false
                scrollToBottomImmediate()
            }
        }

        private func scrollToBottomImmediate() {
            guard let tableView, let lastRow = lastEventRowIndex, tableView.bounds.height > 0 else { return }
            let lastIndexPath = IndexPath(row: lastRow, section: 0)
            pendingBottomFollow = false
            performProgrammaticScroll {
                UIView.performWithoutAnimation {
                    // Up to 4 synchronous layout passes inside one CA commit so newly realized
                    // bottom rows settle to their real self-sized heights before the frame draws.
                    for _ in 0..<4 {
                        tableView.scrollToRow(at: lastIndexPath, at: .bottom, animated: false)
                        tableView.layoutIfNeeded()
                        // A nested scroll can remeasure the row just above the viewport before it ever displays.
                        if let first = tableView.indexPathsForVisibleRows?.min(), first.row > 0,
                           case .event(let id) = items[first.row - 1], measuredHeights[id] == nil {
                            let adjacent = IndexPath(row: first.row - 1, section: 0)
                            measuredHeights[id] = tableView.rectForRow(at: adjacent).height
                            tableView.layoutIfNeeded()
                        }
                        let targetY = bottomContentOffsetY
                        if abs(tableView.contentOffset.y - targetY) < 0.5 {
                            break
                        }
                        tableView.contentOffset = CGPoint(x: 0, y: targetY)
                        tableView.layoutIfNeeded()
                    }
                }
            }
            scheduleVisibleAsksRefresh()
        }

        private func pinToBottomIfNeeded() {
            guard let tableView, tableView.bounds.height > 0, !items.isEmpty else { return }
            let targetY = bottomContentOffsetY
            guard abs(tableView.contentOffset.y - targetY) > 0.5 else { return }
            performProgrammaticScroll {
                tableView.contentOffset = CGPoint(x: 0, y: targetY)
            }
        }

        private func restoreAnchorImmediate(at indexPath: IndexPath, targetScreenMinY: CGFloat) {
            guard let tableView, tableView.bounds.height > 0, indexPath.row < items.count else { return }
            pendingBottomFollow = false
            performProgrammaticScroll {
                UIView.performWithoutAnimation {
                    tableView.scrollToRow(at: indexPath, at: .top, animated: false)
                    tableView.layoutIfNeeded()
                    for _ in 0..<4 {
                        let rowRect = tableView.rectForRow(at: indexPath)
                        let desiredY = clampContentOffsetY(rowRect.minY - targetScreenMinY)
                        if abs(tableView.contentOffset.y - desiredY) < 0.5 {
                            break
                        }
                        tableView.contentOffset = CGPoint(x: 0, y: desiredY)
                        tableView.layoutIfNeeded()
                    }
                }
            }
            scheduleVisibleAsksRefresh()
        }

        private func jumpToTarget(_ targetID: FeedID) {
            guard let tableView, let targetPath = indexPath(for: targetID) else { return }
            guard tableView.window != nil && tableView.bounds.height > 0 else { return }
            if isRowSettledInViewport(at: targetPath) {
                pendingJumpTarget = nil
                scheduleVisibleAsksRefresh()
                return
            }
            let visibleRows = tableView.indexPathsForVisibleRows ?? []
            let isNearby = visibleRows.contains { abs($0.row - targetPath.row) <= 5 }
            if isNearby {
                pendingJumpTarget = targetID
                performProgrammaticScroll {
                    tableView.scrollToRow(at: targetPath, at: .middle, animated: true)
                }
            } else {
                pendingJumpTarget = nil
                jumpToTargetImmediate(at: targetPath)
            }
        }

        private func jumpToTargetImmediate(at targetPath: IndexPath) {
            guard let tableView, tableView.bounds.height > 0, targetPath.row < items.count else { return }
            pendingJumpTarget = nil
            performProgrammaticScroll {
                UIView.performWithoutAnimation {
                    for _ in 0..<4 {
                        tableView.scrollToRow(at: targetPath, at: .middle, animated: false)
                        tableView.layoutIfNeeded()
                        if isRowSettledInViewport(at: targetPath) {
                            break
                        }
                    }
                }
            }
            scheduleVisibleAsksRefresh()
        }

        private func isRowSettledInViewport(at indexPath: IndexPath) -> Bool {
            guard let tableView, tableView.cellForRow(at: indexPath) != nil else { return false }
            let rowRect = tableView.rectForRow(at: indexPath)
            let visibleTop = tableView.contentOffset.y + tableView.adjustedContentInset.top
            let visibleBottom = tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom
            guard MissionFeedScrollMetrics.isRowContentVisible(
                rowRect: rowRect,
                visibleTop: visibleTop,
                visibleBottom: visibleBottom
            ) else { return false }
            let inset = min(MissionFeedListLayout.rowVerticalPadding, max(0, rowRect.height / 2))
            let contentRect = rowRect.insetBy(dx: 0, dy: inset)
            let visibleRect = CGRect(
                x: 0,
                y: visibleTop,
                width: tableView.bounds.width,
                height: max(0, visibleBottom - visibleTop)
            )
            if visibleRect.contains(contentRect) || abs(contentRect.midY - visibleRect.midY) < 24 {
                return true
            }
            let minOffsetY = MissionFeedScrollMetrics.minContentOffsetY(topInset: tableView.adjustedContentInset.top)
            if tableView.contentOffset.y <= minOffsetY + 1 && contentRect.minY >= visibleTop - 1 {
                return true
            }
            if tableView.contentOffset.y >= bottomContentOffsetY - 1 && contentRect.maxY <= visibleBottom + 1 {
                return true
            }
            return false
        }

        func handleBoundsSizeChanged(from oldSize: CGSize, to newSize: CGSize) {
            guard let tableView, newSize.width > 0 && newSize.height > 0 else { return }
            let widthChanged = abs(newSize.width - lastMeasuredWidth) > 0.5
            if widthChanged {
                lastMeasuredWidth = newSize.width
                measuredHeights.removeAll()
                estimatedHeights.removeAll()
            }

            if needsInitialBottomScroll && !items.isEmpty && tableView.window != nil {
                needsInitialBottomScroll = false
                scrollToBottomImmediate()
                return
            }

            guard oldSize.height > 0 && !items.isEmpty && !isUserScrolling else { return }

            if widthChanged {
                let anchor = scrollState.planner.isNearBottom ? nil : captureVisibleEventAnchor()
                performDataUpdate {
                    UIView.performWithoutAnimation {
                        tableView.reloadData()
                    }
                }
                if let anchor, let path = indexPath(for: anchor.eventID) {
                    restoreAnchorImmediate(at: path, targetScreenMinY: anchor.screenMinY)
                    return
                }
            }

            if scrollState.planner.isNearBottom {
                pendingBottomFollow = false
                if widthChanged || lastEventRowIndex.map({ tableView.cellForRow(at: IndexPath(row: $0, section: 0)) == nil }) == true {
                    scrollToBottomImmediate()
                } else {
                    let targetY = MissionFeedScrollMetrics.reconciledOffsetForBoundsChange(
                        currentOffsetY: tableView.contentOffset.y,
                        contentHeight: tableView.contentSize.height,
                        topInset: tableView.adjustedContentInset.top,
                        bottomInset: tableView.adjustedContentInset.bottom,
                        newBoundsHeight: newSize.height,
                        wasNearBottom: true
                    )
                    performProgrammaticScroll {
                        tableView.contentOffset = CGPoint(x: 0, y: targetY)
                    }
                }
            } else {
                let clampedY = MissionFeedScrollMetrics.reconciledOffsetForBoundsChange(
                    currentOffsetY: tableView.contentOffset.y,
                    contentHeight: tableView.contentSize.height,
                    topInset: tableView.adjustedContentInset.top,
                    bottomInset: tableView.adjustedContentInset.bottom,
                    newBoundsHeight: newSize.height,
                    wasNearBottom: false
                )
                if abs(tableView.contentOffset.y - clampedY) > 0.5 {
                    performProgrammaticScroll {
                        tableView.contentOffset = CGPoint(x: 0, y: clampedY)
                    }
                }
            }
            scheduleVisibleAsksRefresh()
        }

        func handleDidMoveToWindow() {
            guard let tableView, needsInitialBottomScroll, !items.isEmpty,
                  tableView.bounds.width > 0 && tableView.bounds.height > 0 else { return }
            needsInitialBottomScroll = false
            scrollToBottomImmediate()
        }

        func handleDidLayoutSubviews() {
            guard let tableView, needsInitialBottomScroll, !items.isEmpty,
                  tableView.window != nil && tableView.bounds.width > 0 && tableView.bounds.height > 0 else { return }
            needsInitialBottomScroll = false
            scrollToBottomImmediate()
        }

        private func scheduleVisibleAsksRefresh() {
            if isInSwiftUIUpdate {
                guard !pendingVisibleAsksPublish else { return }
                pendingVisibleAsksPublish = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.pendingVisibleAsksPublish = false
                    self.publishVisibleAsksNow()
                }
            } else {
                publishVisibleAsksNow()
            }
        }

        private func publishVisibleAsksNow() {
            guard let tableView else { return }
            guard !openAskRows.isEmpty else {
                scrollState.setAskVisibility(visible: [], positions: [:])
                return
            }
            let visibleTop = tableView.contentOffset.y + tableView.adjustedContentInset.top
            let visibleBottom = tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom
            let visibleIndexPaths = tableView.indexPathsForVisibleRows ?? []
            let visibleRowSet = Set(visibleIndexPaths.map(\.row))
            let firstVisibleRow = visibleIndexPaths.map(\.row).min()
            let lastVisibleRow = visibleIndexPaths.map(\.row).max()

            var visible: Set<FeedID> = []
            var positions: [FeedID: MissionAskScrollPosition] = [:]

            for (row, id) in openAskRows {
                if visibleRowSet.contains(row) {
                    let rect = tableView.rectForRow(at: IndexPath(row: row, section: 0))
                    if MissionFeedScrollMetrics.isRowContentVisible(
                        rowRect: rect,
                        visibleTop: visibleTop,
                        visibleBottom: visibleBottom
                    ) {
                        visible.insert(id)
                        positions[id] = .visible
                    } else {
                        positions[id] = rect.midY < visibleTop ? .above : .below
                    }
                } else if let firstVisibleRow, row < firstVisibleRow {
                    positions[id] = .above
                } else if let lastVisibleRow, row > lastVisibleRow {
                    positions[id] = .below
                } else {
                    positions[id] = .above
                }
            }
            scrollState.setAskVisibility(visible: visible, positions: positions)
        }

        private func estimatedHeight(for event: DemoFeedEvent) -> CGFloat {
            if let measured = measuredHeights[event.id], measured > 1 {
                return max(MissionFeedRowHeightEstimator.minimumRowHeight, measured)
            }
            if let cached = estimatedHeights[event.id] {
                return cached
            }
            let effectiveSize = appearance.uiTextSizeCap.map { appearance.uiTextSize.capped(at: $0) } ?? appearance.uiTextSize
            let width = tableView?.bounds.width ?? 393
            let estimate = MissionFeedRowHeightEstimator.estimate(
                for: event,
                contentWidth: width > 0 ? width : 393,
                bodyFontSize: UITextRole.body.pointSize(for: effectiveSize),
                metaFontSize: UITextRole.meta.pointSize(for: effectiveSize),
                avatarSize: appearance.messageAvatarSize,
                choiceMinHeight: appearance.choiceMinHeight,
                askScrollHeight: appearance.askScrollHeight
            )
            estimatedHeights[event.id] = estimate
            return estimate
        }

        private func isCellConfigurationStale(_ cell: MissionFeedCell, for item: MissionFeedItem) -> Bool {
            if cell.configuredItem != item || cell.configuredAppearance != appearance {
                return true
            }
            switch item {
            case .loadEarlier:
                return cell.configuredLoadingOlder != loadingOlder
            case .event(let id):
                return cell.configuredEvent != eventsByID[id]
            }
        }

        private func markdown(_ source: String) -> MissionMarkdown {
            if let document = documents.object(forKey: source as NSString) { return document }
            let document = MissionMarkdown(source)
            documents.setObject(document, forKey: source as NSString, cost: source.utf8.count)
            return document
        }

        private func configure(_ cell: MissionFeedCell, for item: MissionFeedItem) {
            cell.backgroundColor = .clear
            cell.contentView.backgroundColor = .clear
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.selectionStyle = .none
            cell.configuredItem = item
            cell.configuredAppearance = appearance
            cell.configuredLoadingOlder = (item == .loadEarlier) ? loadingOlder : nil
            if case .event(let id) = item {
                cell.configuredEvent = eventsByID[id]
            } else {
                cell.configuredEvent = nil
            }

            let locale = appearance.locale
            let uiTextSize = appearance.uiTextSize
            let uiTextSizeCap = appearance.uiTextSizeCap
            switch item {
            case .loadEarlier:
                cell.representedEventID = nil
                let isLoading = loadingOlder
                let action = onLoadEarlier
                cell.contentConfiguration = UIHostingConfiguration {
                    MissionLoadEarlierButton(loadingOlder: isLoading, onLoadEarlier: action)
                        .padding(.horizontal, MissionFeedListLayout.rowHorizontalPadding)
                        .padding(.vertical, MissionFeedListLayout.rowVerticalPadding)
                        .environment(\.locale, locale)
                        .environment(\.uiTextSize, uiTextSize)
                        .environment(\.uiTextSizeCap, uiTextSizeCap)
                }
                .margins(.all, 0)

            case .event(let id):
                cell.representedEventID = id
                guard let event = eventsByID[id] else {
                    cell.contentConfiguration = nil
                    return
                }
                if let ask = event.ask {
                    let replacementTargetID: FeedID? = if !ask.open, case .replaced(let replacement, _) = ask.outcome {
                        lastProjection?.eventID(forQuestion: replacement)
                    } else {
                        nil
                    }
                    let askCellView = MissionFeedAskCellView(
                        missionID: missionID,
                        event: event,
                        document: markdown(event.text),
                        ask: ask,
                        canActOnMission: appearance.canActOnMission,
                        supportsAnswer: appearance.supportsAnswer,
                        supportsDismiss: appearance.supportsDismiss,
                        supportsReopen: appearance.supportsReopen,
                        replacementTargetID: replacementTargetID,
                        host: host,
                        store: store,
                        messageAvatarSize: appearance.messageAvatarSize,
                        askAvatarSize: appearance.askAvatarSize,
                        choiceMinHeight: appearance.choiceMinHeight,
                        askScrollHeight: appearance.askScrollHeight,
                        onJumpToReplacement: onJump
                    )
                    cell.contentConfiguration = UIHostingConfiguration {
                        askCellView
                            .padding(.horizontal, MissionFeedListLayout.rowHorizontalPadding)
                            .padding(.vertical, MissionFeedListLayout.rowVerticalPadding)
                            .environment(\.locale, locale)
                            .environment(\.uiTextSize, uiTextSize)
                            .environment(\.uiTextSizeCap, uiTextSizeCap)
                    }
                    .margins(.all, 0)
                } else if event.kind == "GOAL" {
                    let goalRow = MissionFeedGoalRow(
                        event: event,
                        document: markdown(event.text),
                        avatarSize: appearance.messageAvatarSize
                    )
                    cell.contentConfiguration = UIHostingConfiguration {
                        goalRow
                            .padding(.horizontal, MissionFeedListLayout.rowHorizontalPadding)
                            .padding(.vertical, MissionFeedListLayout.rowVerticalPadding)
                            .environment(\.locale, locale)
                            .environment(\.uiTextSize, uiTextSize)
                            .environment(\.uiTextSizeCap, uiTextSizeCap)
                    }
                    .margins(.all, 0)
                } else if event.kind == "SIGNAL" {
                    let signalRow = MissionFeedSignalRow(
                        event: event,
                        recipientHandle: event.recipient.flatMap { appearance.slotHandles[$0] },
                        avatarSize: appearance.messageAvatarSize
                    )
                    cell.contentConfiguration = UIHostingConfiguration {
                        signalRow
                            .padding(.horizontal, MissionFeedListLayout.rowHorizontalPadding)
                            .padding(.vertical, MissionFeedListLayout.rowVerticalPadding)
                            .environment(\.locale, locale)
                            .environment(\.uiTextSize, uiTextSize)
                            .environment(\.uiTextSizeCap, uiTextSizeCap)
                    }
                    .margins(.all, 0)
                } else {
                    let messageRow = MissionFeedMessageRow(
                        event: event,
                        document: event.kind == "ANSWER" ? nil : markdown(event.text),
                        recipientHandle: event.recipient.flatMap { appearance.slotHandles[$0] },
                        avatarSize: appearance.messageAvatarSize
                    )
                    cell.contentConfiguration = UIHostingConfiguration {
                        messageRow
                            .padding(.horizontal, MissionFeedListLayout.rowHorizontalPadding)
                            .padding(.vertical, MissionFeedListLayout.rowVerticalPadding)
                            .environment(\.locale, locale)
                            .environment(\.uiTextSize, uiTextSize)
                            .environment(\.uiTextSizeCap, uiTextSizeCap)
                    }
                    .margins(.all, 0)
                }
            }
        }

        // MARK: - UITableViewDataSource

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            items.count
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let item = items[indexPath.row]
            let reuseID: String
            switch item {
            case .loadEarlier:
                reuseID = MissionFeedCell.loadEarlierReuseID
            case .event(let id):
                if let event = eventsByID[id] {
                    if event.ask != nil {
                        reuseID = MissionFeedCell.askReuseID
                    } else if event.kind == "GOAL" {
                        reuseID = MissionFeedCell.goalReuseID
                    } else if event.kind == "SIGNAL" {
                        reuseID = MissionFeedCell.signalReuseID
                    } else {
                        reuseID = MissionFeedCell.messageReuseID
                    }
                } else {
                    reuseID = MissionFeedCell.messageReuseID
                }
            }
            let cell = (tableView.dequeueReusableCell(withIdentifier: reuseID, for: indexPath) as? MissionFeedCell)
                ?? MissionFeedCell(style: .default, reuseIdentifier: reuseID)
            configure(cell, for: item)
            return cell
        }

        // MARK: - UITableViewDelegate

        func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
            guard indexPath.row < items.count else { return 80 }
            switch items[indexPath.row] {
            case .loadEarlier:
                return MissionFeedRowHeightEstimator.loadEarlierHeight
            case .event(let id):
                guard let event = eventsByID[id] else { return 80 }
                return estimatedHeight(for: event)
            }
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            if let feedCell = cell as? MissionFeedCell {
                if indexPath.row < items.count {
                    let item = items[indexPath.row]
                    if isCellConfigurationStale(feedCell, for: item) {
                        configure(feedCell, for: item)
                    }
                }
                if let id = feedCell.representedEventID, feedCell.bounds.height > 1 {
                    measuredHeights[id] = feedCell.bounds.height
                }
            }
            scheduleVisibleAsksRefresh()
        }

        func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            if let feedCell = cell as? MissionFeedCell,
               let id = feedCell.representedEventID,
               feedCell.configuredAppearance == appearance,
               feedCell.configuredEvent == eventsByID[id],
               abs(feedCell.bounds.width - tableView.bounds.width) < 1,
               feedCell.bounds.height > 1 {
                measuredHeights[id] = feedCell.bounds.height
            }
            scheduleVisibleAsksRefresh()
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            userDragActive = true
            pendingBottomFollow = false
            pendingJumpTarget = nil
            scrollState.planner.cancelPendingFollowAfterSend()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            scheduleVisibleAsksRefresh()
            guard let tableView,
                  !isProgrammaticScroll,
                  !isApplyingDataUpdate,
                  !tableView.isResizingBounds else { return }

            if pendingBottomFollow && !isUserScrolling {
                if isCurrentlyNearBottom() {
                    scrollState.planner.updateIsNearBottom(true)
                }
                return
            }

            if pendingJumpTarget != nil && !isUserScrolling {
                return
            }

            scrollState.planner.updateIsNearBottom(isCurrentlyNearBottom())
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                userDragActive = false
                scrollState.planner.updateIsNearBottom(isCurrentlyNearBottom())
                scheduleVisibleAsksRefresh()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            userDragActive = false
            scrollState.planner.updateIsNearBottom(isCurrentlyNearBottom())
            scheduleVisibleAsksRefresh()
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            guard !isProgrammaticScroll else { return }
            if pendingBottomFollow {
                pendingBottomFollow = false
                if !isUserScrolling && abs(scrollView.contentOffset.y - bottomContentOffsetY) > 1 {
                    scrollToBottomImmediate()
                }
                scrollState.planner.updateIsNearBottom(true)
            } else if let targetID = pendingJumpTarget {
                pendingJumpTarget = nil
                if !isUserScrolling, let targetPath = indexPath(for: targetID), !isRowSettledInViewport(at: targetPath) {
                    jumpToTargetImmediate(at: targetPath)
                }
            }
            scheduleVisibleAsksRefresh()
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            pendingBottomFollow = false
            pendingJumpTarget = nil
            scrollState.planner.updateIsNearBottom(isCurrentlyNearBottom())
            scheduleVisibleAsksRefresh()
        }
    }
}

private struct MissionPendingQuestionsHeader: View {
    let missionID: MissionID
    let pendingQuestions: [PendingMissionQuestion]
    let hasEarlier: Bool
    let loadingOlder: Bool
    let visibleAsks: Set<FeedID>
    let askPositions: [FeedID: MissionAskScrollPosition]
    let stopped: Bool
    let canActOnMission: Bool
    let supportsAnswer: Bool
    let supportsDismiss: Bool
    let composerFreeQuestionID: InteractionID?
    let host: HostStore
    let store: Hosts
    @Binding var barState: MissionPendingBarState
    let onJump: (FeedID) -> Void
    let onLoadOlder: () -> Void
    let onFocusComposer: () -> Void

    @UIScaledMetric(relativeTo: .body) private var choiceMinHeight: CGFloat = 40

    var body: some View {
        let visible = barState.isVisible(
            pendingQuestions: pendingQuestions,
            visibleAsks: visibleAsks,
            stopped: stopped
        )
        if visible,
           let index = barState.currentIndex(in: pendingQuestions, visibleAsks: visibleAsks) {
            let current = pendingQuestions[index]
            let isReviewing = barState.isReviewing(current, stopped: stopped)
            let warningStroke = Palette.warning.opacity(Palette.activeTheme.isLight ? 0.48 : 0.6)
            let warningFill = Palette.warning.opacity(Palette.activeTheme.isLight ? 0.095 : 0.10)

            VStack(spacing: 0) {
                Group {
                    if pendingQuestions.count == 1 && !current.isOffPage {
                        singleLineBar(for: current, warningStroke: warningStroke)
                    } else {
                        twoLineBar(for: current, index: index, total: pendingQuestions.count, isReviewing: isReviewing, warningStroke: warningStroke)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .background(warningFill)
                .overlay(alignment: .top) { Rectangle().fill(warningStroke).frame(height: 1) }
                .overlay(alignment: .bottom) { Rectangle().fill(warningStroke).frame(height: 1) }
                .uiTextCappedAtLarge()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("mission.pendingBar")

                if isReviewing {
                    inlineReviewSheet(for: current)
                }
            }
        }
    }

    private var warningForeground: Color {
        Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning
    }

    private func jumpArrowSymbol(for question: PendingMissionQuestion) -> String {
        guard let feedID = question.feedEventID else { return "arrow.up" }
        return askPositions[feedID] == .below ? "arrow.down" : "arrow.up"
    }

    private func previewLine(for question: PendingMissionQuestion) -> some View {
        let sender = MissionFeedStyle.senderName(question.sender)
        let prompt = MissionFeedStyle.previewText(question.prompt)
        var senderText = AttributedString(sender)
        senderText.inlinePresentationIntent = .stronglyEmphasized
        senderText.foregroundColor = MissionFeedStyle.senderColor(question.sender)
        var promptText = AttributedString(" " + prompt)
        promptText.foregroundColor = Palette.text
        return Text(senderText + promptText)
            .uiFont(.meta)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func singleLineBar(for question: PendingMissionQuestion, warningStroke: Color) -> some View {
        let arrow = jumpArrowSymbol(for: question)
        return HStack(spacing: 8) {
            TemplateIcon(name: "StatusHand", size: 14, color: Palette.warning)
                .accessibilityHidden(true)
            previewLine(for: question)
            if let feedID = question.feedEventID {
                jumpButton(arrow: arrow, warningStroke: warningStroke) { onJump(feedID) }
                    .layoutPriority(2)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func twoLineBar(
        for question: PendingMissionQuestion,
        index: Int,
        total: Int,
        isReviewing: Bool,
        warningStroke: Color
    ) -> some View {
        let arrow = jumpArrowSymbol(for: question)
        let badgeCount = question.isOffPage ? 2 : 1
        return VStack(alignment: .leading, spacing: 6) {
            PendingBarControlsLayout(badgeCount: badgeCount, itemSpacing: 6, groupSpacing: 6, rowSpacing: 6) {
                HStack(spacing: 6) {
                    TemplateIcon(name: "StatusHand", size: 14, color: Palette.warning)
                        .accessibilityHidden(true)
                    Text("\(total) pending")
                        .uiFont(.badge, weight: .semibold)
                        .foregroundStyle(warningForeground)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(warningStroke, lineWidth: 1))
                }
                if question.isOffPage {
                    Text("Earlier page")
                        .uiFont(.badge, weight: .medium)
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(Palette.line, lineWidth: 1))
                }
                if total >= 2 {
                    HStack(spacing: 4) {
                        Button {
                            barState.step(by: -1, in: pendingQuestions, visibleAsks: visibleAsks)
                        } label: {
                            Image(systemName: "chevron.left")
                                .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                                .foregroundStyle(Palette.secondary)
                                .frame(minWidth: 18, minHeight: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Previous pending question")
                        .accessibilityIdentifier("mission.askPrev")

                        Text(verbatim: "\(index + 1)/\(total)")
                            .uiFont(.badge, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(Palette.text)
                            .fixedSize()

                        Button {
                            barState.step(by: 1, in: pendingQuestions, visibleAsks: visibleAsks)
                        } label: {
                            Image(systemName: "chevron.right")
                                .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                                .foregroundStyle(Palette.secondary)
                                .frame(minWidth: 18, minHeight: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Next pending question")
                        .accessibilityIdentifier("mission.askNext")
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Palette.panel, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(Palette.lineStrong, lineWidth: 1))
                }
                if question.isOffPage {
                    Button {
                        barState.toggleReview(for: question)
                    } label: {
                        HStack(spacing: 4) {
                            Text(isReviewing ? AppLocale.string("Hide") : AppLocale.string("Review"))
                                .uiFont(.badge, weight: .semibold)
                            Image(systemName: isReviewing ? "chevron.up" : "chevron.down")
                                .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                        }
                        .foregroundStyle(warningForeground)
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(warningStroke, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isReviewing ? AppLocale.string("Hide earlier question") : AppLocale.string("Review earlier question"))
                    .accessibilityIdentifier("mission.askReview")
                } else if let feedID = question.feedEventID {
                    jumpButton(arrow: arrow, warningStroke: warningStroke) { onJump(feedID) }
                }
            }

            previewLine(for: question)
        }
    }

    private func jumpButton(arrow: String, warningStroke: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: arrow)
                    .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                Text("Jump")
                    .uiFont(.badge, weight: .semibold)
            }
            .foregroundStyle(warningForeground)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(warningStroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to question")
        .accessibilityHint("Shows the question")
        .accessibilityIdentifier("mission.askJump")
    }

    private func inlineReviewSheet(for question: PendingMissionQuestion) -> some View {
        let enabled = canActOnMission && !host.isMutatingQuestion(question.question.local)
        let metaText = question.time.map { AppLocale.string("→ you · \($0)") } ?? AppLocale.string("→ you")
        let sheetContent = VStack(alignment: .leading, spacing: 10) {
            MissionMarkdownView(document: MissionMarkdown(question.prompt), isQuestion: true)
            if !question.choices.isEmpty && supportsAnswer {
                VStack(spacing: 8) {
                    ForEach(Array(question.choices.enumerated()), id: \.offset) { index, choice in
                        let primary = index == 0
                        Button {
                            Task { _ = await store.answer(question.question, choice: choice) }
                        } label: {
                            Text(verbatim: choice)
                                .uiFont(.subbody, weight: primary ? .semibold : .medium)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: choiceMinHeight)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .foregroundStyle(primary ? Palette.accentInk : Palette.text)
                                .background(primary ? Palette.accent : Palette.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(primary ? .clear : Palette.lineStrong, lineWidth: 1))
                        }
                        .buttonStyle(MissionChoiceStyle(open: true))
                        .disabled(!enabled)
                        .accessibilityIdentifier("mission.askReview.choice.\(index)")
                    }
                }
            } else if question.isFreeText && supportsAnswer {
                if composerFreeQuestionID == question.id {
                    Button(action: onFocusComposer) {
                        Text("Reply in the answer bar below")
                            .uiFont(.meta, weight: .medium)
                            .foregroundStyle(warningForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                } else {
                    Text("Answer earlier free-text questions first or load older messages to inspect context.")
                        .uiFont(.meta)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return VStack(alignment: .leading, spacing: 10) {
            FeedHeaderLayout(itemSpacing: 6, trailingSpacing: 8, lineSpacing: 6) {
                Text(MissionFeedStyle.senderName(question.sender))
                    .uiFont(.meta, weight: .semibold)
                    .foregroundStyle(MissionFeedStyle.senderColor(question.sender))
                    .lineLimit(1)
                Text(metaText)
                    .uiFont(.badge)
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                HStack(spacing: 10) {
                    if hasEarlier {
                        Button(action: onLoadOlder) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up")
                                    .uiScaledFont(11, weight: .medium, relativeTo: .caption)
                                Text("Load older")
                                    .uiFont(.badge, weight: .medium)
                            }
                            .foregroundStyle(Palette.secondary)
                            .fixedSize()
                        }
                        .buttonStyle(.plain)
                        .disabled(loadingOlder)
                        .opacity(loadingOlder ? 0.45 : 1)
                        .accessibilityIdentifier("mission.askReview.loadOlder")
                    }
                    if canActOnMission && supportsDismiss {
                        Button {
                            Task { _ = await store.dismissQuestion(question.question, in: missionID) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "xmark")
                                    .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                                Text(AppLocale.string(LocalizedStringResource("mission.question.dismiss", defaultValue: "Dismiss", comment: "Action to dismiss a pending mission question without sending a reply")))
                                    .uiFont(.badge, weight: .medium)
                            }
                            .foregroundStyle(Palette.secondary)
                            .fixedSize()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Palette.text.opacity(Palette.activeTheme.isLight ? 0.06 : 0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(!enabled)
                        .opacity(enabled ? 1 : 0.45)
                        .accessibilityLabel("Dismiss question")
                        .accessibilityIdentifier("mission.askReview.dismiss")
                    }
                }
            }

            ViewThatFits(in: .vertical) {
                sheetContent
                ScrollView {
                    sheetContent
                }
                .frame(maxHeight: 260)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.lineStrong).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mission.askReviewSheet")
    }
}

private struct MissionFeedGoalRow: View, Equatable {
    let event: DemoFeedEvent
    let document: MissionMarkdown
    let avatarSize: CGFloat

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.event == rhs.event && lhs.avatarSize == rhs.avatarSize
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            PixelAvatar(seed: "human", size: avatarSize)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Goal")
                        .uiFont(.sender, weight: .semibold)
                        .foregroundStyle(Palette.secondary)
                    Spacer(minLength: 4)
                    if !event.time.isEmpty {
                        Text(event.time)
                            .uiFont(.badge)
                            .foregroundStyle(Palette.muted)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
                MissionMarkdownView(document: document).id(event.id)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mission.goal")
    }
}

private struct MissionFeedSenderTile: View, Equatable {
    let sender: String?
    let size: CGFloat

    var body: some View {
        if let sender {
            PixelAvatar(seed: MissionFeedStyle.avatarSeed(sender), size: size)
        } else {
            Image(systemName: "questionmark.bubble").font(.system(size: size * 0.55)).foregroundStyle(Palette.secondary)
                .frame(width: size, height: size).background(Palette.raised, in: RoundedRectangle(cornerRadius: Avatar.cornerRadius(size))).accessibilityHidden(true)
        }
    }
}

private struct MissionFeedSignalRow: View, Equatable {
    let event: DemoFeedEvent
    let recipientHandle: String?
    let avatarSize: CGFloat

    var body: some View {
        let target = recipientHandle.map { " → @\($0)" } ?? ""
        let time = event.time.isEmpty ? "" : " · " + event.time
        Label(
            MissionFeedStyle.senderName(event.sender, neutral: "Runner") + target + " · " + event.text + time,
            systemImage: "arrow.turn.down.right"
        )
        .uiFont(.meta)
        .foregroundStyle(Palette.muted)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, avatarSize + 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MissionFeedMessageRow: View, Equatable {
    let event: DemoFeedEvent
    let document: MissionMarkdown?
    let recipientHandle: String?
    let avatarSize: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            MissionFeedSenderTile(sender: event.sender, size: avatarSize)
            VStack(alignment: .leading, spacing: 5) {
                header
                if let document {
                    MissionMarkdownView(document: document).id(event.id)
                } else {
                    Text(verbatim: event.text)
                        .uiFont(.body)
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var header: some View {
        let senderLabel = Text(MissionFeedStyle.senderName(event.sender))
            .uiFont(.sender, weight: .semibold)
            .foregroundStyle(MissionFeedStyle.senderColor(event.sender))
        let timeLabel = Text(event.time)
            .uiFont(.badge)
            .foregroundStyle(Palette.muted)

        if let recipientHandle {
            FeedHeaderLayout(itemSpacing: 6, trailingSpacing: 8, lineSpacing: 2) {
                senderLabel
                Text(verbatim: "→ @\(recipientHandle)")
                    .uiFont(.meta)
                    .foregroundStyle(Palette.secondary)
                if !event.time.isEmpty {
                    timeLabel
                }
            }
        } else {
            HStack(spacing: 6) {
                senderLabel
                Spacer(minLength: 4)
                if !event.time.isEmpty {
                    timeLabel.fixedSize().layoutPriority(1)
                }
            }
        }
    }
}

private struct MissionFeedAskCellView: View, Equatable {
    let missionID: MissionID
    let event: DemoFeedEvent
    let document: MissionMarkdown
    let ask: DemoFeedAsk
    let canActOnMission: Bool
    let supportsAnswer: Bool
    let supportsDismiss: Bool
    let supportsReopen: Bool
    let replacementTargetID: FeedID?
    let host: HostStore
    let store: Hosts
    let messageAvatarSize: CGFloat
    let askAvatarSize: CGFloat
    let choiceMinHeight: CGFloat
    let askScrollHeight: CGFloat
    let onJumpToReplacement: (FeedID) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.missionID == rhs.missionID
            && lhs.event == rhs.event
            && lhs.ask == rhs.ask
            && lhs.canActOnMission == rhs.canActOnMission
            && lhs.supportsAnswer == rhs.supportsAnswer
            && lhs.supportsDismiss == rhs.supportsDismiss
            && lhs.supportsReopen == rhs.supportsReopen
            && lhs.replacementTargetID == rhs.replacementTargetID
            && lhs.host === rhs.host
            && lhs.store === rhs.store
            && lhs.messageAvatarSize == rhs.messageAvatarSize
            && lhs.askAvatarSize == rhs.askAvatarSize
            && lhs.choiceMinHeight == rhs.choiceMinHeight
            && lhs.askScrollHeight == rhs.askScrollHeight
    }

    var body: some View {
        if !ask.open, let outcome = ask.outcome {
            MissionFeedAskHistoryRow(
                missionID: missionID,
                event: event,
                document: document,
                ask: ask,
                outcome: outcome,
                canActOnMission: canActOnMission,
                supportsReopen: supportsReopen,
                replacementTargetID: replacementTargetID,
                host: host,
                store: store,
                avatarSize: messageAvatarSize,
                onJumpToReplacement: onJumpToReplacement
            )
        } else {
            let canActOnAsk = ask.open && canActOnMission
            let showChoices = !ask.choices.isEmpty && (!ask.open || supportsAnswer)
            let showDismiss = ask.open && canActOnMission && supportsDismiss
            MissionFeedAskRow(
                missionID: missionID,
                event: event,
                document: document,
                ask: ask,
                canActOnAsk: canActOnAsk,
                showChoices: showChoices,
                showDismiss: showDismiss,
                host: host,
                store: store,
                avatarSize: askAvatarSize,
                choiceMinHeight: choiceMinHeight,
                askScrollHeight: askScrollHeight
            )
        }
    }
}

private struct MissionFeedAskHistoryRow: View, Equatable {
    let missionID: MissionID
    let event: DemoFeedEvent
    let document: MissionMarkdown
    let ask: DemoFeedAsk
    let outcome: DemoFeedAskOutcome
    let canActOnMission: Bool
    let supportsReopen: Bool
    let replacementTargetID: FeedID?
    let host: HostStore
    let store: Hosts
    let avatarSize: CGFloat
    let onJumpToReplacement: (FeedID) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.missionID == rhs.missionID
            && lhs.event == rhs.event
            && lhs.ask == rhs.ask
            && lhs.outcome == rhs.outcome
            && lhs.canActOnMission == rhs.canActOnMission
            && lhs.supportsReopen == rhs.supportsReopen
            && lhs.replacementTargetID == rhs.replacementTargetID
            && lhs.host === rhs.host
            && lhs.store === rhs.store
            && lhs.avatarSize == rhs.avatarSize
    }

    private var statusInfo: (symbol: String, label: String, identifier: String) {
        switch outcome {
        case .answered:
            ("arrowshape.turn.up.left", AppLocale.string("Answered"), "mission.askAnswered")
        case .dismissed:
            ("minus.circle", AppLocale.string("Dismissed by you"), "mission.askDismissed")
        case .withdrawn:
            ("arrow.uturn.backward", AppLocale.string("Withdrawn"), "mission.askWithdrawn")
        case .replaced:
            ("arrow.left.arrow.right", AppLocale.string("Replaced"), "mission.askReplaced")
        case .unknown:
            ("questionmark.circle", AppLocale.string("Resolved"), "mission.askResolved")
        }
    }

    var body: some View {
        let info = statusInfo
        let senderLabel = Text(MissionFeedStyle.senderName(event.sender))
            .uiFont(.sender, weight: .semibold)
            .foregroundStyle(MissionFeedStyle.senderColor(event.sender))
        let timeLabel = Text(event.time)
            .uiFont(.badge)
            .foregroundStyle(Palette.muted)
        let statusPill = HStack(spacing: 4) {
            Image(systemName: info.symbol)
                .uiScaledFont(11, weight: .medium, relativeTo: .caption)
                .foregroundStyle(Palette.secondary)
            Text(info.label)
                .uiFont(.badge, weight: .medium)
                .foregroundStyle(Palette.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(Palette.line, lineWidth: 1))

        HStack(alignment: .top, spacing: 10) {
            MissionFeedSenderTile(sender: event.sender, size: avatarSize)
            VStack(alignment: .leading, spacing: 5) {
                FeedHeaderLayout(itemSpacing: 6, trailingSpacing: 8, lineSpacing: 4) {
                    senderLabel
                    statusPill
                    if !event.time.isEmpty {
                        timeLabel
                    }
                }
                if !event.text.isEmpty {
                    MissionMarkdownView(document: document, isQuestion: true).id(event.id)
                }
                outcomeView
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(info.identifier)
    }

    @ViewBuilder private var outcomeView: some View {
        switch outcome {
        case .answered(let choice, let note):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark")
                    .uiScaledFont(12, weight: .semibold, relativeTo: .footnote)
                    .foregroundStyle(Palette.accentText)
                Text(verbatim: DemoFeedAskOutcome.formatAnswerText(choice: choice, note: note))
                    .uiFont(.meta, weight: .medium)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .dismissed:
            let askerName = MissionFeedStyle.senderName(event.sender, neutral: AppLocale.string("the agent"))
            Text("No reply sent to \(askerName).")
                .uiFont(.meta)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if canActOnMission && supportsReopen {
                let mutating = host.isMutatingQuestion(ask.question.local)
                Button {
                    Task { _ = await store.reopenQuestion(ask.question, in: missionID) }
                } label: {
                    secondaryPill(symbol: "arrow.uturn.backward", label: AppLocale.string("Reopen"))
                }
                .buttonStyle(.plain)
                .disabled(mutating)
                .opacity(mutating ? 0.45 : 1)
                .padding(.top, 2)
                .accessibilityIdentifier("mission.ask.reopen")
            }
        case .withdrawn(let reason):
            let detail = MissionFeedStyle.outcomeDetail(sender: event.sender, reason: reason)
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .uiFont(.meta)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .replaced(_, let reason):
            let detail = MissionFeedStyle.outcomeDetail(sender: event.sender, reason: reason)
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .uiFont(.meta)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let targetID = replacementTargetID {
                Button {
                    onJumpToReplacement(targetID)
                } label: {
                    secondaryPill(symbol: "arrow.down", label: AppLocale.string("View new question"))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
                .accessibilityIdentifier("mission.ask.viewReplacement")
            }
        case .unknown:
            EmptyView()
        }
    }

    private func secondaryPill(symbol: String, label: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .uiScaledFont(12, weight: .medium, relativeTo: .footnote)
                .foregroundStyle(Palette.secondary)
            Text(label)
                .uiFont(.meta, weight: .medium)
                .foregroundStyle(Palette.text)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Palette.lineStrong, lineWidth: 1))
    }
}

private struct MissionFeedAskRow: View, Equatable {
    let missionID: MissionID
    let event: DemoFeedEvent
    let document: MissionMarkdown
    let ask: DemoFeedAsk
    let canActOnAsk: Bool
    let showChoices: Bool
    let showDismiss: Bool
    let host: HostStore
    let store: Hosts
    let avatarSize: CGFloat
    let choiceMinHeight: CGFloat
    let askScrollHeight: CGFloat

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.missionID == rhs.missionID
            && lhs.event == rhs.event
            && lhs.ask == rhs.ask
            && lhs.canActOnAsk == rhs.canActOnAsk
            && lhs.showChoices == rhs.showChoices
            && lhs.showDismiss == rhs.showDismiss
            && lhs.host === rhs.host
            && lhs.store === rhs.store
            && lhs.avatarSize == rhs.avatarSize
            && lhs.choiceMinHeight == rhs.choiceMinHeight
            && lhs.askScrollHeight == rhs.askScrollHeight
    }

    var body: some View {
        let enabled = canActOnAsk && !host.isMutatingQuestion(ask.question.local)
        let strokeOpacity = Palette.activeTheme.isLight ? 0.48 : 0.6
        let content = VStack(alignment: .leading, spacing: 12) {
            MissionMarkdownView(document: document, isQuestion: true).id(event.id)
            if showChoices {
                choices.disabled(!enabled)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        let badge = Text("Needs your input").uiFont(.badge, weight: .semibold).foregroundStyle(Palette.warning)
            .padding(.horizontal, 5).padding(.vertical, 3).background(Palette.warnTint, in: RoundedRectangle(cornerRadius: 4))
        let senderCluster = HStack(spacing: 6) {
            MissionFeedSenderTile(sender: event.sender, size: avatarSize)
            Text(MissionFeedStyle.senderName(event.sender))
                .uiFont(.sender, weight: .semibold)
                .foregroundStyle(MissionFeedStyle.senderColor(event.sender))
        }
        let timeLabel = Text(event.time).uiFont(.badge).foregroundStyle(Palette.muted)
        let dismissButton = Button {
            Task { _ = await store.dismissQuestion(ask.question, in: missionID) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "xmark")
                    .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                Text(AppLocale.string(LocalizedStringResource("mission.question.dismiss", defaultValue: "Dismiss", comment: "Action to dismiss a pending mission question without sending a reply")))
                    .uiFont(.badge, weight: .medium)
            }
            .foregroundStyle(Palette.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Palette.text.opacity(Palette.activeTheme.isLight ? 0.06 : 0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .accessibilityLabel("Dismiss question")
        .accessibilityIdentifier("mission.ask.dismiss")

        VStack(alignment: .leading, spacing: 12) {
            if ask.open {
                if showDismiss {
                    FeedHeaderLayout(itemSpacing: 6, trailingSpacing: 8, lineSpacing: 6) {
                        senderCluster
                        HStack(spacing: 6) {
                            badge
                            if !event.time.isEmpty { timeLabel.fixedSize() }
                        }
                        dismissButton
                    }
                } else {
                    FeedHeaderLayout(itemSpacing: 6, trailingSpacing: 8, lineSpacing: 4) {
                        senderCluster
                        badge
                        if !event.time.isEmpty { timeLabel }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    senderCluster
                    Spacer(minLength: 4)
                    if !event.time.isEmpty { timeLabel.fixedSize().layoutPriority(1) }
                }
            }
            if ask.choices.count > 5 {
                ScrollView { content }.id(event.id).frame(height: askScrollHeight).scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.never)
            } else {
                content
            }
            if let answer = ask.answer {
                Text("Answered: \(answer)").uiFont(.meta).foregroundStyle(Palette.muted)
            }
        }
        .padding(14)
        .background(Palette.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Palette.warning.opacity(strokeOpacity), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ask.open ? "mission.ask" : "mission.askAnswered")
    }

    private var choices: some View {
        VStack(spacing: 8) {
            ForEach(Array(ask.choices.enumerated()), id: \.offset) { index, choice in
                let chosen = !ask.open && choice == ask.answerChoice
                let primary = index == 0 && !chosen
                Button { Task { _ = await store.answer(ask.question, choice: choice) } } label: {
                    Text(verbatim: choice).uiFont(.subbody, weight: .semibold).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: choiceMinHeight).padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(chosen ? Palette.accent : primary ? Palette.accentInk : Palette.text)
                        .background(primary ? Palette.accent : Palette.panel, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(chosen ? Palette.accent : primary ? .clear : Palette.lineStrong, lineWidth: 1))
                        .opacity(ask.open || chosen ? 1 : 0.6)
                }
                .buttonStyle(MissionChoiceStyle(open: ask.open))
                .allowsHitTesting(ask.open)
                .accessibilityIdentifier("mission.choice.\(index)")
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }
}

private struct MissionComposerBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let mission: DemoMission
    let host: HostStore
    let store: Hosts
    @Bindable var composer: MissionComposer
    let composing: FocusState<Bool>.Binding
    let onOpenRecipients: () -> Void
    let onConfirmedSend: (Bool) -> Void

    @UIScaledMetric(relativeTo: .body) private var composerMinHeight: CGFloat = 50
    @UIScaledMetric(relativeTo: .body) private var recipientPillMinHeight: CGFloat = 36
    @UIScaledMetric(relativeTo: .body) private var sendButtonSize: CGFloat = 38

    var body: some View {
        let id = mission.id
        let question = composer.freeQuestion(in: store, mission: id)
        let recipient = mission.slots.first { $0.id == composer.recipient }
        let answerer = mission.slots.first { $0.id == question?.slotID }
        let answerLabel = answerer.map { AppLocale.string("Answer @\($0.handle)") } ?? AppLocale.string("Answer")
        let canAct = store.canAct(on: id.host)
        let stopped = host.missionStopped(id.local)
        let archiving = host.archivingMissions.contains(id.local)
        let tint = question != nil ? Palette.warning : Palette.accent
        let text = Binding(
            get: { question == nil ? composer.message : composer.answer },
            set: { if question == nil { composer.message = $0 } else { composer.answer = $0 } }
        )
        let isEmpty = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stacked = dynamicTypeSize.isAccessibilitySize
        let resolvedSendSize: CGFloat = stacked ? 44 : sendButtonSize
        let resolvedRecipientHeight: CGFloat = stacked ? 44 : recipientPillMinHeight
        let placeholder = archiving ? AppLocale.string("Archiving mission…")
            : stopped ? AppLocale.string("Resume to message the crew")
            : question != nil ? AppLocale.string("Your answer")
            : recipient.map { AppLocale.string("Message @\($0.handle)") } ?? AppLocale.string("Message the crew")

        let recipientButton = Button(action: onOpenRecipients) {
            HStack(spacing: 4) {
                Text(question != nil ? answerLabel : recipient.map { "@" + $0.handle } ?? AppLocale.string("Crew"))
                    .uiFont(.sender, weight: .semibold)
                    .lineLimit(1)
                if question == nil {
                    Image(systemName: "chevron.down")
                        .uiScaledFont(9, weight: .semibold, relativeTo: .caption)
                }
            }
            .foregroundStyle(question != nil ? Palette.warning : recipient == nil ? Palette.text : Palette.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: resolvedRecipientHeight)
            .background(question != nil ? Palette.warnTint : recipient == nil ? Palette.raised : Palette.accentTint, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canAct || question != nil || host.posting.contains(id.local) || host.actingOnMission.contains(id.local) || archiving)
        .accessibilityLabel(question != nil ? answerLabel : AppLocale.string("Select message recipient"))
        .accessibilityIdentifier("mission.recipient")

        let inputField = TextField(
            stacked ? "" : placeholder,
            text: text,
            axis: .vertical
        )
        .uiFont(.body)
        .lineLimit(1...4)
        .focused(composing)
        .disabled((!canAct && !composing.wrappedValue) || archiving)
        .accessibilityLabel(question == nil ? AppLocale.string("Crew message") : AppLocale.string("Your answer"))
        .accessibilityIdentifier("mission.message")

        let sendButton = Button {
            let previousLastID = host.feedProjection(for: id.local).events.last?.id
            Task {
                let sent = await composer.submit(in: store, mission: id)
                guard sent else { return }
                composing.wrappedValue = false
                let echoAlreadyArrived = MissionFeedScrollPlanner.hasHumanEcho(
                    in: host.feedProjection(for: id.local).events,
                    after: previousLastID
                )
                onConfirmedSend(echoAlreadyArrived)
            }
        } label: {
            Group {
                if stacked {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 20, weight: .semibold))
                } else {
                    Image(systemName: "arrow.up")
                        .uiScaledFont(18, weight: .semibold)
                }
            }
            .foregroundStyle(isEmpty ? Palette.muted : Palette.accentInk)
            .frame(width: resolvedSendSize, height: resolvedSendSize)
            .background(isEmpty ? Palette.raised : tint, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!composer.canSend(in: store, mission: id))
        .accessibilityLabel(question == nil ? AppLocale.string("Post message") : AppLocale.string("Send answer"))
        .accessibilityIdentifier("mission.send")

        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        recipientButton
                            .layoutPriority(1)
                        Spacer(minLength: 8)
                        sendButton
                            .layoutPriority(2)
                    }
                    ZStack(alignment: .topLeading) {
                        if text.wrappedValue.isEmpty {
                            Text(placeholder)
                                .font(.caption2)
                                .foregroundStyle(Palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        inputField
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if canAct && !archiving { composing.wrappedValue = true }
                    }
                    .padding(.horizontal, 6)
                }
                .uiTextCappedAtLarge()
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                HStack(spacing: 8) {
                    recipientButton
                    inputField
                    sendButton
                }
                .padding(6)
                .frame(minHeight: composerMinHeight)
                .glass(in: Capsule())
            }
        }
        .disabled(stopped || archiving)
        .opacity(stopped || archiving ? 0.45 : 1)
    }
}

/// Lays out pending-bar badges and controls on one line (trailing controls right-aligned) when they fit,
/// or flow-wraps them onto additional rows so Jump/Review controls stay inside narrow viewports at large text sizes.
private struct PendingBarControlsLayout: Layout {
    let badgeCount: Int
    let itemSpacing: CGFloat
    let groupSpacing: CGFloat
    let rowSpacing: CGFloat

    private struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat?, subviews: Subviews) -> (singleLine: Bool, rows: [Row]) {
        guard !subviews.isEmpty else { return (true, []) }
        let ideals = subviews.map { subview -> CGSize in
            let ideal = subview.sizeThatFits(.unspecified)
            guard let maxWidth, ideal.width > maxWidth else { return ideal }
            return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        }
        let splitIndex = min(max(badgeCount, 0), subviews.count)
        let hasSplit = splitIndex > 0 && splitIndex < subviews.count
        let singleLineWidth = ideals.reduce(CGFloat.zero) { $0 + $1.width }
            + CGFloat(max(subviews.count - 1, 0)) * itemSpacing
            + (hasSplit ? max(0, groupSpacing - itemSpacing) : 0)

        if maxWidth == nil || singleLineWidth <= maxWidth! + 0.01 {
            let row = Row(
                indices: Array(subviews.indices),
                sizes: ideals,
                width: singleLineWidth,
                height: ideals.map(\.height).max() ?? 0
            )
            return (true, [row])
        }

        let limit = max(0, maxWidth!)
        var rows: [Row] = []
        var current = Row()
        for (index, size) in ideals.enumerated() {
            let addition = current.indices.isEmpty ? size.width : itemSpacing + size.width
            if !current.indices.isEmpty && current.width + addition > limit + 0.01 {
                rows.append(current)
                current = Row()
            }
            let step = current.indices.isEmpty ? size.width : itemSpacing + size.width
            current.indices.append(index)
            current.sizes.append(size)
            current.width += step
            current.height = max(current.height, size.height)
        }
        if !current.indices.isEmpty {
            rows.append(current)
        }
        return (false, rows)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = computeRows(maxWidth: proposal.width, subviews: subviews)
        let totalHeight = result.rows.reduce(CGFloat.zero) { $0 + $1.height }
            + CGFloat(max(result.rows.count - 1, 0)) * rowSpacing
        let width = proposal.width ?? (result.rows.map(\.width).max() ?? 0)
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = computeRows(maxWidth: bounds.width, subviews: subviews)
        guard !result.rows.isEmpty else { return }

        if result.singleLine, let row = result.rows.first {
            let splitIndex = min(max(badgeCount, 0), subviews.count)
            let midY = bounds.minY + row.height / 2
            var leftX = bounds.minX
            for idx in 0..<splitIndex {
                let size = row.sizes[idx]
                subviews[idx].place(
                    at: CGPoint(x: leftX, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                leftX += size.width + itemSpacing
            }
            var rightX = bounds.maxX
            for idx in stride(from: subviews.count - 1, through: splitIndex, by: -1) {
                let size = row.sizes[idx]
                subviews[idx].place(
                    at: CGPoint(x: rightX, y: midY),
                    anchor: .trailing,
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                rightX -= size.width + itemSpacing
            }
            return
        }

        var y = bounds.minY
        for row in result.rows {
            var x = bounds.minX
            let midY = y + row.height / 2
            for (offset, index) in row.indices.enumerated() {
                let size = row.sizes[offset]
                subviews[index].place(
                    at: CGPoint(x: x, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                x += size.width + itemSpacing
            }
            y += row.height + rowSpacing
        }
    }
}

/// Lays out `[leading, middle, optional trailing]` on one line when they fit, or wraps `middle` onto a second line
/// while keeping `trailing` pinned to the right edge of line 1 — avoiding `ViewThatFits`'s double view-tree build.
private struct FeedHeaderLayout: Layout {
    let itemSpacing: CGFloat
    let trailingSpacing: CGFloat
    let lineSpacing: CGFloat

    struct Cache {
        var wraps = false
        var leadingSize = CGSize.zero
        var middleSize = CGSize.zero
        var trailingSize = CGSize.zero
        var leadingMaxWidth: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        if subviews.count == 1 {
            let size = subviews[0].sizeThatFits(proposal)
            cache = Cache(wraps: false, leadingSize: size)
            return CGSize(width: proposal.width ?? size.width, height: size.height)
        }
        let leading = subviews[0]
        let middle = subviews[1]
        let trailing = subviews.count > 2 ? subviews[2] : nil

        let leadingIdeal = leading.sizeThatFits(.unspecified)
        let middleIdeal = middle.sizeThatFits(.unspecified)
        let trailingIdeal = trailing?.sizeThatFits(.unspecified) ?? .zero

        let singleLineWidth = leadingIdeal.width + itemSpacing + middleIdeal.width
            + (trailing != nil ? trailingSpacing + trailingIdeal.width : 0)

        if proposal.width == nil || singleLineWidth <= proposal.width! + 0.01 {
            cache = Cache(
                wraps: false,
                leadingSize: leadingIdeal,
                middleSize: middleIdeal,
                trailingSize: trailingIdeal,
                leadingMaxWidth: leadingIdeal.width
            )
            let height = max(leadingIdeal.height, max(middleIdeal.height, trailingIdeal.height))
            return CGSize(width: proposal.width ?? singleLineWidth, height: height)
        }

        let maxWidth = max(0, proposal.width!)
        let trailingWidth = trailing != nil ? min(ceil(trailingIdeal.width), maxWidth) : 0
        let leadingMaxWidth = max(0, maxWidth - (trailing != nil ? trailingWidth + trailingSpacing : 0))
        let leadingWrapped = leading.sizeThatFits(ProposedViewSize(width: leadingMaxWidth, height: nil))
        let middleWrapped = middle.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        let trailingSize = trailing != nil ? CGSize(width: trailingWidth, height: trailingIdeal.height) : .zero

        cache = Cache(
            wraps: true,
            leadingSize: leadingWrapped,
            middleSize: middleWrapped,
            trailingSize: trailingSize,
            leadingMaxWidth: leadingMaxWidth
        )
        let line1Height = max(leadingWrapped.height, trailingSize.height)
        return CGSize(width: maxWidth, height: line1Height + lineSpacing + middleWrapped.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard !subviews.isEmpty else { return }
        if subviews.count == 1 {
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: bounds.width, height: nil))
            return
        }
        let leading = subviews[0]
        let middle = subviews[1]
        let trailing = subviews.count > 2 ? subviews[2] : nil

        if !cache.wraps {
            leading.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            middle.place(at: CGPoint(x: bounds.minX + cache.leadingSize.width + itemSpacing, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            trailing?.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        } else {
            let line1Height = max(cache.leadingSize.height, cache.trailingSize.height)
            let line1MidY = bounds.minY + line1Height / 2
            leading.place(at: CGPoint(x: bounds.minX, y: line1MidY), anchor: .leading, proposal: ProposedViewSize(width: cache.leadingMaxWidth, height: nil))
            trailing?.place(at: CGPoint(x: bounds.maxX, y: line1MidY), anchor: .trailing, proposal: ProposedViewSize(width: cache.trailingSize.width, height: nil))
            middle.place(at: CGPoint(x: bounds.minX, y: bounds.minY + line1Height + lineSpacing), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
}

private struct MissionChoiceStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    let open: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(open && !isEnabled ? 0.45 : configuration.isPressed ? 0.7 : 1)
    }
}
