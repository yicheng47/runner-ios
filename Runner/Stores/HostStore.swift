import Foundation
import Observation

struct PairingSaveError: Error, Equatable, Sendable {
    let rollbackFailed: Bool
}

@MainActor @Observable
final class HostStore {
    var computer: AccountComputer
    private(set) var pairing: PairedComputer?
    private(set) var state: ConnectionState = .disconnected
    private(set) var activeRoute: RouteKind?
    private(set) var latencyMs: Int?
    private(set) var lanEndpoint: DirectEndpoint?
    private(set) var tailscaleEndpoint: DirectEndpoint?
    private(set) var routeOverride: ComputerRoutePolicy?
    @ObservationIgnored private var establishedEndpoint: DirectEndpoint?
    @ObservationIgnored private var droppedRoute: RouteKind?
    private(set) var overview: Companion.Overview?
    private var firstOverviewPending = false
    // Kept across a reconnect so the screens show the last state, but Stop and Resume wait for the host's next overview.
    private(set) var overviewCurrent = false
    var isReconnecting: Bool { state == .connecting || state == .reconnecting }
    var isLoadingOverview: Bool { overview == nil && (state == .connecting || state == .connected && firstOverviewPending) }
    let feedImages = FeedImages()
    private(set) var feeds: [String: [Companion.FeedEntry]] = [:]
    private(set) var feedGoals: [String: String] = [:]
    private(set) var feedBefore: [String: String] = [:]
    private var questionAskers: [String: [String: String]] = [:]
    struct FeedProjectionKey: Equatable {
        var entriesVersion: UInt64
        var feedGoal: String?
        var missionExists: Bool
        var supportsQuestionLifecycle: Bool
        var overviewAsks: [Companion.Ask]
        var rememberedAskers: [String: String]
        var localeID: String
        var timeZoneID: String
    }
    @ObservationIgnored private var feedVersions: [String: UInt64] = [:]
    @ObservationIgnored private var feedEntryIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var feedAskSenders: [String: [String: String]] = [:]
    @ObservationIgnored private var feedProjections: [String: MissionFeedProjection] = [:]
    @ObservationIgnored private var liveFeedMissions: Set<String> = []
    private static let ignoredAskSenders: Set<String> = ["router", "human", "you"]
    private(set) var error: String?
    private(set) var posting: Set<String> = []
    private(set) var answering: Set<String> = []
    private(set) var dismissing: Set<String> = []
    private(set) var reopening: Set<String> = []
    private(set) var features: Set<String> = []
    private(set) var photoGeneration: UInt64? {
        didSet {
            guard oldValue != nil, oldValue != photoGeneration else { return }
            for projection in feedProjections.values { projection.composer.photos.cancel(interrupted: true) }
            for terminal in terminals.values { terminal.photos.cancel(interrupted: true) }
        }
    }
    private(set) var lastFeatures: Set<String> = []

    var activeFeatures: Set<String> {
        state == .connected && !features.isEmpty ? features : lastFeatures
    }
    var supportsQuestionLifecycle: Bool {
        activeFeatures.contains("dismissQuestion")
    }
    func isMutatingQuestion(_ question: String) -> Bool {
        answering.contains(question) || dismissing.contains(question) || reopening.contains(question)
    }
    struct PendingTabCleanup: Equatable, Sendable {
        let tabID: String
        let project: String?
        let name: String
        let panes: Companion.Pane
        let removedSession: String
    }

    struct StartingTransition: Equatable {
        let overlay: StartingSessionOverlay
        let startedAt: ContinuousClock.Instant
        let baselineSeq: UInt64
        let generation: UInt64
    }

    private(set) var actingOnChat: Set<String> = []
    // Outlasts the request: a resumed chat only counts as live when the host pushes its status.
    private(set) var resumingChats: Set<String> = []
    // Outlasts the request: stays active until the host's next overview removes the archived item.
    private(set) var archivingChats: Set<String> = []
    private(set) var archivingMissions: Set<String> = []
    // Client-side Starting transition mirroring desktop's chat_lifecycle::TransitionKind::Starting.
    private(set) var startingTransitions: [String: StartingTransition] = [:]
    @ObservationIgnored private var startingTransitionTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingStartingMissions: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var nextStartingTransitionGeneration: UInt64 = 0
    private(set) var chatErrors: [String: String] = [:]
    private(set) var pendingChatPlacements: [String: SessionPlacement] = [:]
    private(set) var pendingTabCleanups: [String: PendingTabCleanup] = [:]
    private(set) var actingOnShell: Set<String> = []
    private(set) var shellErrors: [String: String] = [:]
    private(set) var actingOnMission: Set<String> = []
    private(set) var missionErrors: [String: String] = [:]
    private enum SidebarError: Equatable {
        case raw(String)
        case deleteRefreshFailed(failureMessage: String, refreshMessage: String)
        case refreshCountsFailed(refreshMessage: String)

        var localizedMessage: String {
            switch self {
            case .raw(let message):
                message
            case .deleteRefreshFailed(let failureMessage, let refreshMessage):
                AppLocale.string("\(failureMessage) Couldn’t refresh project counts: \(refreshMessage)")
            case .refreshCountsFailed(let refreshMessage):
                AppLocale.string("Couldn’t refresh project counts: \(refreshMessage)")
            }
        }
    }
    private var sidebarErrorState: SidebarError?
    var sidebarError: String? { sidebarErrorState?.localizedMessage }
    private var failedMove: (target: String, message: String)?
    func moveError(for target: String) -> String? { failedMove?.target == target ? failedMove?.message : nil }
    func tabError(for target: String) -> String? {
        if let failedMove { return failedMove.target == target ? failedMove.message : nil }
        return sidebarError
    }
    private(set) var actingOnSidebar: Set<String> = []
    private(set) var starting = false
    private(set) var projectPaths: [String: String] = [:]
    private(set) var catalog: Companion.Catalog?
    private(set) var isLoadingCatalog = false
    private(set) var catalogError: String?
    private(set) var folderAliases: [String: String] = [:]
    private(set) var homeFolder: String?
    @ObservationIgnored private var checkedAliasKeys: Set<String> = []
    @ObservationIgnored private var catalogRequested = false
    @ObservationIgnored private var catalogFetchTask: (epoch: Int, generation: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var homeTask: (epoch: Int, generation: Int, task: Task<String, Error>)?
    let connection: any CompanionConnection
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var stopToken = 0
    @ObservationIgnored private var transportStarted = false
    @ObservationIgnored private var pairingEpoch: Int?
    @ObservationIgnored private var pairedEpoch: Int?
    @ObservationIgnored private var pairingSeed: PairedComputer?
    private var epoch = 0
    private var connectionGeneration = 0
    private var recoveryGeneration = 0
    private struct RecoveryToken: Equatable {
        let epoch: Int
        let connectionGeneration: Int
        let recoveryGeneration: Int
    }
    private struct SessionStatusSnapshot: Equatable {
        let status: WireValue<Companion.Status>
        let reason: WireValue<Companion.NeedsYouReason>?
        let unread: Bool
        let errorAcknowledged: Bool

        init(_ session: Companion.Session) {
            status = session.status
            reason = session.reason
            unread = session.unread
            errorAcknowledged = session.errorAcknowledged == true
        }
    }

    @ObservationIgnored private var terminals: [String: TerminalSession] = [:]
    @ObservationIgnored private var permanentlyClosedTerminals: Set<String> = []
    @ObservationIgnored private var pendingDeletedProjectShells: [String: Set<String>] = [:]
    @ObservationIgnored private var following: Set<String> = []
    private var locallyRead: Set<String> = []
    @ObservationIgnored private var viewingActive = true
    @ObservationIgnored private var viewedSessions: [UUID: String] = [:]
    @ObservationIgnored private var sessionStatusEpochs: [String: UInt64] = [:]
    @ObservationIgnored private var ackedViewedEpochs: [String: UInt64] = [:]
    @ObservationIgnored private var overviewAppliedCount: UInt64 = 0
    @ObservationIgnored private var overviewRetryToken: UInt64 = 0
    @ObservationIgnored private var overviewRetryTask: (id: UInt64, token: RecoveryToken, task: Task<Void, Never>)?
    @ObservationIgnored private var recoveryTask: (token: RecoveryToken, task: Task<Void, Never>)?
    @ObservationIgnored private let overviewRetryDelay: @MainActor (Int) -> Duration
    @ObservationIgnored private var savePairing: (PairedComputer, Companion.Welcome?) throws -> Void
    @ObservationIgnored var onOverviewApplied: (@MainActor (Companion.Overview) -> Void)?
    @ObservationIgnored var onRouteConnected: (@MainActor (HostStore, DirectEndpoint?) -> Void)?
    @ObservationIgnored var onRouteDropped: (@MainActor (HostStore, RouteKind, Bool) -> Void)?
    @ObservationIgnored var onWelcome: (@MainActor () -> Void)?
    @ObservationIgnored var onPairingFinished: (@MainActor (Bool, ConnectionState?, PairingSaveError?) -> Void)?
    private var pairingSaveError: PairingSaveError?
    init(
        computer: AccountComputer,
        pairing: PairedComputer?,
        connection: any CompanionConnection,
        savePairing: @escaping (PairedComputer, Companion.Welcome?) throws -> Void = { _, _ in },
        overviewRetryDelay: @escaping @MainActor (Int) -> Duration = HostStore.overviewRetryDelay(forFailureCount:)
    ) {
        self.computer = computer; self.pairing = pairing; self.connection = connection; self.savePairing = savePairing; self.overviewRetryDelay = overviewRetryDelay
    }
    func setSavePairing(_ save: @escaping (PairedComputer, Companion.Welcome?) throws -> Void) {
        savePairing = save
    }
    func syncLocalMetadata(from entry: LocalComputerDirectory.Entry?) {
        lanEndpoint = entry?.lan?.endpoint
        tailscaleEndpoint = entry?.tailscale?.endpoint
        routeOverride = entry?.routeOverride
    }
    func seedForInPlaceRepair(from previous: HostStore) {
        if overview == nil, let cachedOverview = previous.overview {
            overview = cachedOverview
            overviewCurrent = false
            firstOverviewPending = false
        }
        if feeds.isEmpty && !previous.feeds.isEmpty {
            feeds = previous.feeds
            feedGoals = previous.feedGoals
            feedBefore = previous.feedBefore
            questionAskers = previous.questionAskers
            feedEntryIDs = previous.feedEntryIDs
            feedAskSenders = previous.feedAskSenders
            feedVersions = previous.feedVersions
        }
        following.formUnion(previous.following)
        liveFeedMissions.formUnion(previous.liveFeedMissions)
        locallyRead.formUnion(previous.locallyRead)
        if viewedSessions.isEmpty && !previous.viewedSessions.isEmpty {
            viewedSessions = previous.viewedSessions
        }
        if catalog == nil {
            catalog = previous.catalog
            projectPaths = previous.projectPaths
            folderAliases = previous.folderAliases
            homeFolder = previous.homeFolder
        }
    }
    func notifyPolicyChanged() async {
        await connection.notifyPolicyChanged()
    }
    func clearRecoverableError(includeAccountErrors: Bool = false) {
        guard !isRunning else { return }
        switch state {
        case .offline, .localNetworkDenied, .paused:
            state = .disconnected
            error = nil
        case .signedOut, .notFound:
            guard includeAccountErrors else { return }
            state = .disconnected
            error = nil
        default:
            break
        }
    }
    func applyOverview(_ value: Companion.Overview) {
        let previousOverview = overview
        let previousSessionIDs = previousOverview.map { Set($0.sessions.keys) } ?? []
        locallyRead = locallyRead.filter { id in
            guard let old = previousOverview?.sessions[id], let next = value.sessions[id] else { return false }
            return old.unread && next.unread && old.status == next.status && old.reason == next.reason
        }
        questionAskers = questionAskers.filter { id, _ in value.missions.contains { $0.id == id } }
        for mission in value.missions {
            for ask in mission.asks where mission.members.contains(where: { $0.handle == ask.from }) {
                questionAskers[mission.id, default: [:]][ask.question] = ask.from
            }
        }
        overview = value; firstOverviewPending = false; overviewCurrent = true
        for (id, projection) in feedProjections {
            let composer = projection.composer
            let mission = mission(id)
            if let recipient = composer.recipient, mission?.members.contains(where: { $0.handle == recipient.handle }) != true {
                composer.markRecipientUnavailable()
            }
            if composer.photos.locked, mission?.state.effective != .running || missionStopped(id) {
                composer.photos.cancel(interrupted: true)
            }
        }
        overviewAppliedCount &+= 1
        cancelOverviewRetry()
        updateStatusEpochs(from: previousOverview, to: value)
        archivingChats = archivingChats.filter { value.sessions[$0] != nil }
        archivingMissions = archivingMissions.filter { id in value.missions.contains { $0.id == id } }
        resumingChats = resumingChats.filter { id in
            guard let session = value.sessions[id] else { return true }
            return session.kind.effective == .shell || session.status.effective == .stopped || session.status.effective == .error
        }
        reconcileStartingTransitions(with: value, previousSessionIDs: previousSessionIDs)
        refreshAllCachedFeedProjections()
        let resolvedCleanups = pendingTabCleanups.compactMap { tabID, cleanup -> String? in
            guard let tab = value.tabs.first(where: { $0.id == tabID }) else { return tabID }
            return !tab.panes.hasEmptySlot && !tab.panes.sessionIDs.contains(cleanup.removedSession) ? tabID : nil
        }
        for tabID in resolvedCleanups {
            pendingTabCleanups.removeValue(forKey: tabID)
            if failedMove?.target == tabID { failedMove = nil }
        }
        for (id, terminal) in terminals { updateAgentTerminal(id, terminal) }
        for id in Array(permanentlyClosedTerminals) {
            if terminals[id] == nil || (previousOverview?.sessions[id] == nil && value.sessions[id] != nil) {
                permanentlyClosedTerminals.remove(id)
            }
        }
        for projectID in Array(pendingDeletedProjectShells.keys) where !value.projects.contains(where: { $0.id == projectID }) {
            if let shells = pendingDeletedProjectShells.removeValue(forKey: projectID) {
                for shellID in shells where value.sessions[shellID] == nil && terminals[shellID] != nil {
                    permanentlyClosedTerminals.insert(shellID)
                }
            }
        }
        pruneClosedTerminalsIfUnreferenced()
        syncViewedAcks()
        onOverviewApplied?(value)
    }
    private func updateAgentTerminal(_ id: String, _ terminal: TerminalSession) {
        guard let session = overview?.sessions[id] else {
            terminal.photos.cancel(interrupted: true)
            return
        }
        if sessionStopped(id) || (session.kind.effective != .shell && session.status.effective == .needsYou) {
            terminal.photos.cancel(interrupted: true)
        }
        guard session.kind.effective != .shell else { return }
        if !sessionStopped(id) { resumingChats.remove(id) }
        let stopped = session.status.effective == .stopped || session.status.effective == .error
        if stopped { clearStartingTransition(for: id) }
        terminal.sessionStatus(stopped: stopped)
    }
    nonisolated static func sessionNeedsViewedAck(_ session: Companion.Session) -> Bool {
        session.unread || (session.status.effective == .error && session.errorAcknowledged != true)
    }
    func markRead(_ id: String) {
        guard viewingActive else { return }
        if overview?.sessions[id]?.unread == true {
            locallyRead.insert(id)
        }
        ackViewedIfNeeded(id)
    }
    func markMissionLocallyRead(_ id: String) {
        guard viewingActive, let mission = mission(id) else { return }
        for session in mission.members.map(\.session) + mission.shells where overview?.sessions[session]?.unread == true {
            locallyRead.insert(session)
        }
    }
    func setViewingActive(_ active: Bool) {
        guard active != viewingActive else { return }
        viewingActive = active
        if active {
            syncViewedAcks()
        }
    }
    func beginViewing(_ id: String, token: UUID) {
        viewedSessions[token] = id
        if viewingActive {
            markRead(id)
        }
    }
    func endViewing(token: UUID) {
        if let sessionID = viewedSessions.removeValue(forKey: token) {
            pruneClosedTerminalIfUnreferenced(sessionID)
        }
    }
    private func isViewingSession(_ id: String) -> Bool {
        viewedSessions.values.contains(id)
    }
    private func syncViewedAcks() {
        guard viewingActive, !viewedSessions.isEmpty else { return }
        for sessionID in viewedSessions.values {
            markRead(sessionID)
        }
    }
    private func updateStatusEpochs(from previous: Companion.Overview?, to next: Companion.Overview) {
        let nextIDs = Set(next.sessions.keys)
        sessionStatusEpochs = sessionStatusEpochs.filter { nextIDs.contains($0.key) }
        ackedViewedEpochs = ackedViewedEpochs.filter { nextIDs.contains($0.key) }
        for (id, session) in next.sessions {
            let nextSnapshot = SessionStatusSnapshot(session)
            let oldSnapshot = previous?.sessions[id].map(SessionStatusSnapshot.init)
            if oldSnapshot != nextSnapshot || sessionStatusEpochs[id] == nil {
                sessionStatusEpochs[id, default: 0] &+= 1
            }
        }
    }
    private func ackViewedIfNeeded(_ id: String) {
        guard viewingActive,
              state == .connected,
              overviewCurrent,
              features.contains("markViewed"),
              let session = overview?.sessions[id],
              Self.sessionNeedsViewedAck(session)
        else { return }
        let statusEpoch = sessionStatusEpochs[id] ?? 0
        guard ackedViewedEpochs[id] != statusEpoch else { return }
        ackedViewedEpochs[id] = statusEpoch
        let token = epoch, generation = connectionGeneration
        let expectedSnapshot = SessionStatusSnapshot(session)
        Task { @MainActor [weak self] in
            guard let self,
                  self.epoch == token,
                  self.connectionGeneration == generation,
                  self.ackedViewedEpochs[id] == statusEpoch
            else { return }
            guard self.viewingActive,
                  self.state == .connected,
                  self.overviewCurrent,
                  self.features.contains("markViewed"),
                  self.sessionStatusEpochs[id] == statusEpoch,
                  let current = self.overview?.sessions[id],
                  SessionStatusSnapshot(current) == expectedSnapshot,
                  Self.sessionNeedsViewedAck(current)
            else {
                if self.sessionStatusEpochs[id] == statusEpoch {
                    self.ackedViewedEpochs.removeValue(forKey: id)
                }
                return
            }
            _ = try? await self.connection.request { .markViewed(.init(id: $0, session: id)) }
        }
    }
    func isUnread(_ id: String) -> Bool { overview?.sessions[id]?.unread == true && !locallyRead.contains(id) }
    var locallyReadSessions: Set<String> { locallyRead }
    func forget() {
        pairing = nil; activeRoute = nil; latencyMs = nil; lanEndpoint = nil; tailscaleEndpoint = nil; routeOverride = nil
        if !isRunning { state = .disconnected; photoGeneration = nil; features = []; firstOverviewPending = false }
        releaseCachedState()
    }
    func releaseCachedState() {
        photoGeneration = nil
        feedImages.clear()
        overview = nil; firstOverviewPending = false; overviewCurrent = false; feeds = [:]; feedGoals = [:]; feedBefore = [:]; questionAskers = [:]
        feedVersions = [:]; feedEntryIDs = [:]; feedAskSenders = [:]; liveFeedMissions = []
        for projection in feedProjections.values {
            projection.cacheKey = nil
            projection.update(hasEarlier: false)
            projection.update(events: [], pendingQuestions: [], askEventIDs: [:])
        }
        feedProjections = [:]
        following = []
        clearAllStartingTransitions()
        for terminal in terminals.values {
            terminal.onActivityChange = nil
            terminal.onClosed = nil
            terminal.onRetentionChange = nil
            terminal.suspend()
        }
        terminals = [:]; permanentlyClosedTerminals = []; pendingDeletedProjectShells = [:]; locallyRead = []; viewedSessions = [:]; sessionStatusEpochs = [:]; ackedViewedEpochs = [:]; resumingChats = []; archivingChats = []; archivingMissions = []
        cancelRecovery()
        cancelOverviewRetry()
        pendingChatPlacements = [:]; pendingTabCleanups = [:]; failedMove = nil; sidebarErrorState = nil
        chatErrors = [:]; shellErrors = [:]; missionErrors = [:]; error = nil; lastFeatures = []
        projectPaths = [:]; catalog = nil; isLoadingCatalog = false; catalogError = nil
        catalogFetchTask?.task.cancel(); catalogFetchTask = nil
        folderAliases = [:]; checkedAliasKeys = []; catalogRequested = false
        homeFolder = nil; homeTask?.task.cancel(); homeTask = nil
    }
    var hasCachedState: Bool {
        overview != nil || !feeds.isEmpty || !feedGoals.isEmpty || !feedBefore.isEmpty || !questionAskers.isEmpty
            || !feedEntryIDs.isEmpty || !feedProjections.isEmpty || !following.isEmpty || !terminals.isEmpty
            || !locallyRead.isEmpty || !viewedSessions.isEmpty || !sessionStatusEpochs.isEmpty || !ackedViewedEpochs.isEmpty || !startingTransitions.isEmpty || !pendingStartingMissions.isEmpty
            || catalog != nil || !projectPaths.isEmpty || !lastFeatures.isEmpty
            || error != nil || sidebarErrorState != nil || failedMove != nil
            || !chatErrors.isEmpty || !shellErrors.isEmpty || !missionErrors.isEmpty
            || !pendingChatPlacements.isEmpty || !pendingTabCleanups.isEmpty
            || !folderAliases.isEmpty || homeFolder != nil
    }
    var hasPendingStop: Bool { stopTask != nil }
    var pendingStopTask: Task<Void, Never>? { stopTask }
    var isRunning: Bool { runTask != nil }
    func start(
        secret: PairingSecret? = nil,
        reusing savedPairing: PairedComputer? = nil,
        after prerequisites: [Task<Void, Never>] = [],
        shouldConnect: (@MainActor () -> Bool)? = nil
    ) {
        guard runTask == nil, secret != nil || !state.isTerminalError else { return }
        cancelRecovery()
        cancelOverviewRetry()
        establishedEndpoint = nil
        droppedRoute = nil
        state = .connecting; activeRoute = nil; latencyMs = nil; photoGeneration = nil; features = []; overviewCurrent = false; ackedViewedEpochs = [:]; epoch += 1
        pairingSaveError = nil
        pairedEpoch = nil
        let token = epoch
        pairingEpoch = secret != nil ? token : nil
        let reusablePairing = secret != nil ? (savedPairing ?? pairing) : nil
        pairingSeed = reusablePairing
        let pendingStop = stopTask
        let connection = connection, connectionPairing = secret != nil ? reusablePairing : pairing, computer = computer
        runTask = Task { [weak self] in
            for task in prerequisites {
                await task.value
            }
            await pendingStop?.value
            guard let self, self.epoch == token, !Task.isCancelled else { return }
            if let shouldConnect, !shouldConnect() {
                if !self.state.isTerminalError { self.state = .disconnected }
                self.runTask = nil
                self.pairingSeed = nil
                if self.pairingEpoch == token {
                    self.pairingEpoch = nil
                    self.onPairingFinished?(false, nil, nil)
                }
                return
            }
            self.transportStarted = true
            await connection.run(secret: secret, pairing: connectionPairing, name: "iPhone", fingerprint: computer.fingerprint) { [weak self] event in
                await self?.receive(event, epoch: token)
            }
            if self.epoch == token {
                self.transportStarted = false
                self.runTask = nil
                self.pairingSeed = nil
                if self.pairingEpoch == token {
                    self.pairingEpoch = nil
                    let saveError = self.pairingSaveError
                    self.onPairingFinished?(false, self.state, saveError)
                }
            }
        }
    }
    private func receive(_ event: HostEvent, epoch token: Int) async {
        guard token == epoch else {
            if case .message(_, let applied) = event { await applied.applied() }
            return
        }
        switch event {
        case .route(let route, let endpoint):
            let priorRoute = activeRoute
            activeRoute = route
            establishedEndpoint = endpoint
            droppedRoute = route == nil ? priorRoute : nil
            if route == nil {
                latencyMs = nil
                if let priorRoute { onRouteDropped?(self, priorRoute, false) }
            } else if state == .connected {
                onRouteConnected?(self, endpoint)
            }
        case .routeSwitching:
            photoGeneration = nil
            recoveryGeneration += 1
            cancelRecovery()
            cancelOverviewRetry()
            for terminal in terminals.values {
                terminal.pauseForRouteSwitch()
            }
        case .routeSwitched(let route, let endpoint, let welcome):
            recoveryGeneration += 1
            cancelRecovery()
            cancelOverviewRetry()
            establishedEndpoint = endpoint
            droppedRoute = nil
            state = .connected
            activeRoute = route
            latencyMs = nil
            photoGeneration = welcome.channelGeneration
            features = Set(welcome.features)
            lastFeatures = features
            refreshAllCachedFeedProjections()
            let recovery = currentRecoveryToken
            onWelcome?()
            guard isCurrentRecovery(recovery) else { return }
            onRouteConnected?(self, endpoint)
            guard isCurrentRecovery(recovery) else { return }
            let resumable = features.contains("terminalResume")
            var attachTasks: [Task<Void, Never>] = []
            for id in terminals.keys.sorted() {
                guard let terminal = terminals[id] else { continue }
                terminal.setCanResume(resumable)
                if let task = terminal.reattachForRouteSwitch() {
                    attachTasks.append(task)
                }
            }
            firstOverviewPending = overview == nil
            loadProjectPaths()
            syncViewedAcks()
            scheduleRecovery(for: recovery, attachTasks: attachTasks)
        case .state(let value):
            let wasConnected = state == .connected
            state = value; latencyMs = nil
            if value != .connected {
                let priorRoute = activeRoute
                activeRoute = nil
                establishedEndpoint = nil
                if let priorRoute {
                    onRouteDropped?(self, priorRoute, value == .localNetworkDenied)
                } else if value == .localNetworkDenied, let droppedRoute {
                    onRouteDropped?(self, droppedRoute, true)
                }
                droppedRoute = nil
                cancelRecovery()
                cancelOverviewRetry()
                photoGeneration = nil; features = []; firstOverviewPending = false; overviewCurrent = false; ackedViewedEpochs = [:]; connectionGeneration += 1; catalogRequested = false; catalogFetchTask?.task.cancel(); catalogFetchTask = nil; isLoadingCatalog = false; catalogError = nil; resumingChats = []; archivingChats = []; archivingMissions = []; pendingDeletedProjectShells = [:]; homeFolder = nil; homeTask?.task.cancel(); homeTask = nil; folderAliases = [:]; checkedAliasKeys = []
                clearAllStartingTransitions()
            } else {
                if wasConnected {
                    recoveryGeneration += 1
                    cancelRecovery()
                    cancelOverviewRetry()
                }
                let resumable = features.contains("terminalResume") || lastFeatures.contains("terminalResume")
                for terminal in terminals.values { terminal.setCanResume(resumable) }
            }
            var resumeAttachTasks: [Task<Void, Never>] = []
            for id in terminals.keys.sorted() {
                guard let terminal = terminals[id] else { continue }
                if let task = terminal.connectionChanged(value), value == .connected {
                    resumeAttachTasks.append(task)
                }
            }
            if pairingEpoch == token {
                if value == .connected {
                    pairingEpoch = nil
                    pairingSeed = nil
                    let succeeded = pairingSaveError == nil && pairedEpoch == token && pairing != nil
                    let reportedState: ConnectionState? = succeeded ? value : (pairingSaveError == nil ? .badHandshake : nil)
                    onPairingFinished?(succeeded, reportedState, pairingSaveError)
                    guard token == epoch else { return }
                    if !succeeded {
                        retire()
                        return
                    }
                } else if value != .connecting && value != .reconnecting {
                    pairingEpoch = nil
                    pairingSeed = nil
                    onPairingFinished?(false, value, pairingSaveError)
                    guard token == epoch else { return }
                }
            }
            if value == .connected {
                let recovery = currentRecoveryToken
                onRouteConnected?(self, establishedEndpoint)
                guard isCurrentRecovery(recovery) else { return }
                firstOverviewPending = overview == nil
                loadProjectPaths()
                scheduleRecovery(for: recovery, attachTasks: resumeAttachTasks)
            }
        case .latency(let value):
            if state == .connected { latencyMs = max(0, value) }
        case .paired(let value, let welcome):
            let welcomeName = welcome?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolvedName = !welcomeName.isEmpty ? welcomeName : computer.name
            let preservedPairedAt = (pairingSeed ?? pairing)?.pairedAt ?? value.pairedAt
            let resolvedPairing = PairedComputer(
                privateKey: value.privateKey,
                publicKey: value.publicKey,
                name: resolvedName,
                pairedAt: preservedPairedAt
            )
            do {
                try savePairing(resolvedPairing, welcome)
                pairing = resolvedPairing
                pairedEpoch = token
                pairingSeed = nil
                computer.name = resolvedName
                if let welcome {
                    if !welcomeName.isEmpty { computer.info.hostname = welcomeName }
                    if !welcome.platform.isEmpty { computer.info.platform = welcome.platform }
                    if !welcome.runnerVersion.isEmpty { computer.info.runnerVersion = welcome.runnerVersion }
                }
                computer.online = true
                let nowISO = ISO8601DateFormatter().string(from: Date())
                computer.connectedAt = nowISO
                computer.lastSeenAt = nowISO
            } catch let saveError as PairingSaveError {
                pairingSaveError = saveError
                pairingSeed = nil
                self.error = AppLocale.string("Couldn’t save the pairing. Try again.")
                if pairingEpoch == token {
                    pairingEpoch = nil
                    onPairingFinished?(false, nil, saveError)
                }
                retire()
            } catch {
                let saveError = PairingSaveError(rollbackFailed: false)
                pairingSaveError = saveError
                pairingSeed = nil
                self.error = AppLocale.string("Couldn’t save the pairing. Try again.")
                if pairingEpoch == token {
                    pairingEpoch = nil
                    onPairingFinished?(false, nil, saveError)
                }
                retire()
            }
        case .message(let message, let applied):
            switch message {
            case .welcome(let value):
                photoGeneration = value.channelGeneration
                features = Set(value.features); lastFeatures = features
                refreshAllCachedFeedProjections()
                let resumable = features.contains("terminalResume")
                for terminal in terminals.values { terminal.setCanResume(resumable) }
                onWelcome?()
                loadProjectPaths(); syncViewedAcks()
            case .overview(let value): applyOverview(value)
            case .status(let value):
                let oldSession = overview?.sessions[value.session]
                let oldSnapshot = oldSession.map(SessionStatusSnapshot.init)
                if oldSession?.unread != true || oldSession?.status != value.status || oldSession?.reason != value.reason || !value.unread { locallyRead.remove(value.session) }
                overview?.sessions[value.session]?.status = value.status
                overview?.sessions[value.session]?.reason = value.reason
                overview?.sessions[value.session]?.unread = value.unread
                overview?.sessions[value.session]?.errorAcknowledged = value.errorAcknowledged
                if let updated = overview?.sessions[value.session] {
                    let nextSnapshot = SessionStatusSnapshot(updated)
                    if oldSnapshot != nextSnapshot || sessionStatusEpochs[value.session] == nil {
                        sessionStatusEpochs[value.session, default: 0] &+= 1
                    }
                }
                if value.status.effective == .stopped || value.status.effective == .error {
                    clearStartingTransition(for: value.session)
                } else {
                    resumingChats.remove(value.session)
                    permanentlyClosedTerminals.remove(value.session)
                }
                if let terminal = terminals[value.session] { updateAgentTerminal(value.session, terminal) }
                if viewingActive, isViewingSession(value.session) { markRead(value.session) }
            case .feedAppended(let value):
                liveFeedMissions.insert(value.mission)
                mergeFeed(value.mission, value.entries)
            case .snapshot(let value): terminalMessage(value.session, message, applied); return
            case .output(let value): terminalMessage(value.session, message, applied); return
            case .resized(let value): terminalMessage(value.session, message, applied); return
            case .closed(let value):
                let isPermanent = value.reason.effective == .archived
                    || (value.reason.effective == .exited && overview?.sessions[value.session]?.kind.effective == .shell)
                terminalMessage(value.session, message, applied)
                if isPermanent {
                    resumingChats.remove(value.session)
                    markTerminalPermanentlyClosed(value.session)
                }
                return
            default: break
            }
            await applied.applied()
        }
    }
    private func terminalMessage(_ id: String, _ message: Companion.HostMessage, _ applied: AppliedMessage) {
        if let terminal = terminals[id] { terminal.receive(message, applied: applied) }
        else { Task { await applied.applied() } }
    }
    nonisolated static func overviewRetryDelay(forFailureCount failures: Int) -> Duration {
        let shift = min(max(0, failures - 1), 5)
        return .seconds(min(30, 1 << shift))
    }
    private var currentRecoveryToken: RecoveryToken {
        RecoveryToken(epoch: epoch, connectionGeneration: connectionGeneration, recoveryGeneration: recoveryGeneration)
    }
    private func isCurrentRecovery(_ token: RecoveryToken) -> Bool {
        !Task.isCancelled && currentRecoveryToken == token && state == .connected
    }
    private func cancelRecovery() {
        recoveryTask?.task.cancel()
        recoveryTask = nil
    }
    private func scheduleRecovery(for token: RecoveryToken, attachTasks: [Task<Void, Never>]) {
        cancelRecovery()
        guard isCurrentRecovery(token) else { return }
        let task = Task { [weak self] in
            defer {
                if let self, self.recoveryTask?.token == token {
                    self.recoveryTask = nil
                }
            }
            // #1263 order: finish event-supplied terminal attachments before refreshing overview and followed feeds.
            for task in attachTasks { await task.value }
            guard let self, self.isCurrentRecovery(token) else { return }
            await self.refreshOverview()
            guard self.isCurrentRecovery(token) else { return }
            for mission in self.following.sorted() {
                guard self.isCurrentRecovery(token) else { return }
                guard self.following.contains(mission) else { continue }
                await self.fetchFollowedFeed(mission, token: token)
            }
        }
        recoveryTask = (token, task)
    }
    private func cancelOverviewRetry() {
        overviewRetryTask?.task.cancel()
        overviewRetryTask = nil
    }
    func refreshOverview() async {
        guard !Task.isCancelled, state == .connected else { return }
        let token = currentRecoveryToken
        let baselineOverviewCount = overviewAppliedCount
        cancelOverviewRetry()
        firstOverviewPending = overview == nil
        defer { if currentRecoveryToken == token { firstOverviewPending = false } }
        let succeeded = await performOverviewRefresh(token: token, baselineOverviewCount: baselineOverviewCount)
        if !succeeded {
            startOverviewRetryLoop(token: token, baselineOverviewCount: baselineOverviewCount)
        }
    }
    private func performOverviewRefresh(token: RecoveryToken, baselineOverviewCount: UInt64) async -> Bool {
        guard isCurrentRecovery(token) else { return false }
        do {
            let value = try await connection.request { .overview(.init(id: $0)) }.decode(Companion.Overview.self)
            guard isCurrentRecovery(token) else { return false }
            applyOverview(value); error = nil
            return true
        } catch {
            guard isCurrentRecovery(token), overviewAppliedCount == baselineOverviewCount else { return false }
            self.error = (error as? ServiceFailure)?.message ?? error.localizedDescription
            return false
        }
    }
    private func startOverviewRetryLoop(token: RecoveryToken, baselineOverviewCount: UInt64) {
        guard isCurrentRecovery(token),
              overviewAppliedCount == baselineOverviewCount
        else { return }
        if let active = overviewRetryTask, active.token == token {
            return
        }
        overviewRetryTask?.task.cancel()
        overviewRetryToken &+= 1
        let retryID = overviewRetryToken
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.overviewRetryTask?.id == retryID {
                    self.overviewRetryTask = nil
                }
            }
            var failures = 1
            while !Task.isCancelled {
                guard let self,
                      self.isCurrentRecovery(token),
                      self.overviewAppliedCount == baselineOverviewCount
                else { return }
                let delay = self.overviewRetryDelay(failures)
                do { try await Task.sleep(for: delay) } catch { return }
                guard self.isCurrentRecovery(token),
                      self.overviewAppliedCount == baselineOverviewCount
                else { return }
                let succeeded = await self.performOverviewRefresh(
                    token: token,
                    baselineOverviewCount: baselineOverviewCount
                )
                if succeeded { return }
                failures += 1
            }
        }
        overviewRetryTask = (retryID, token, task)
    }
    func loadFeed(_ mission: String) async {
        following.insert(mission)
        guard state == .connected else { return }
        await fetchFollowedFeed(mission, token: currentRecoveryToken)
    }
    private func fetchFollowedFeed(_ mission: String, token: RecoveryToken) async {
        guard isCurrentRecovery(token), following.contains(mission) else { return }
        let preFetchIDs = feedEntryIDs[mission] ?? []
        do {
            _ = try await connection.request { .follow(.init(id: $0, mission: mission)) }
            guard isCurrentRecovery(token), following.contains(mission) else { return }
            let page = try await connection.request { .feed(.init(id: $0, mission: mission, before: nil, limit: 100)) }.decode(Companion.FeedPage.self)
            guard isCurrentRecovery(token), following.contains(mission) else { return }
            applyFreshFeedHead(mission, page: page, preFetchIDs: preFetchIDs)
            missionErrors[mission] = nil
        } catch {
            guard isCurrentRecovery(token), following.contains(mission) else { return }
            missionErrors[mission] = (error as? ServiceFailure)?.message ?? error.localizedDescription
        }
    }
    private func applyFreshFeedHead(_ mission: String, page: Companion.FeedPage, preFetchIDs: Set<String>) {
        setFeedGoal(page.goal, for: mission)
        liveFeedMissions.insert(mission)
        let pageIDs = Set(page.entries.map(\.id))
        let disconnectedGap = page.before != nil
            && !preFetchIDs.isEmpty
            && !page.entries.isEmpty
            && pageIDs.isDisjoint(with: preFetchIDs)
        if disconnectedGap {
            replaceFeedKeepingLiveAppends(mission, headEntries: page.entries, discardIDs: preFetchIDs)
            setFeedBefore(page.before, for: mission)
        } else {
            mergeFeed(mission, page.entries)
            let mergedOldestID = _feeds[mission]?.first?.id
            if preFetchIDs.isEmpty
                || page.entries.isEmpty
                || mergedOldestID.map(pageIDs.contains) ?? true {
                setFeedBefore(page.before, for: mission)
            }
        }
        refreshFeedProjectionIfCached(mission)
    }
    private func replaceFeedKeepingLiveAppends(
        _ mission: String,
        headEntries: [Companion.FeedEntry],
        discardIDs: Set<String>
    ) {
        let liveDuringFetch = (_feeds[mission] ?? []).filter { !discardIDs.contains($0.id) }
        var byID = Dictionary(uniqueKeysWithValues: liveDuringFetch.map { ($0.id, $0) })
        for entry in headEntries { byID[entry.id] = entry }
        let sorted = byID.values.sorted(by: Self.isOrderedBefore)
        feeds[mission] = sorted
        feedEntryIDs[mission] = Set(byID.keys)
        var askSenders: [String: String] = [:]
        for entry in sorted {
            recordAskSender(from: entry, into: &askSenders)
        }
        feedAskSenders[mission] = askSenders
        feedVersions[mission, default: 0] &+= 1
        refreshFeedProjectionIfCached(mission)
    }
    private func setFeedGoal(_ goal: String?, for mission: String) {
        let trimmed = goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed?.isEmpty == false ? trimmed : nil
        if feedGoals[mission] != normalized {
            feedGoals[mission] = normalized
        }
    }
    func olderFeed(_ mission: String) async {
        guard state == .connected, let before = feedBefore[mission] else { return }
        let token = currentRecoveryToken
        do {
            let page = try await connection.request { .feed(.init(id: $0, mission: mission, before: before, limit: 100)) }.decode(Companion.FeedPage.self)
            guard isCurrentRecovery(token), following.contains(mission) else { return }
            mergeFeed(mission, page.entries); setFeedBefore(page.before, for: mission)
            missionErrors[mission] = nil
        } catch {
            guard isCurrentRecovery(token), following.contains(mission) else { return }
            missionErrors[mission] = (error as? ServiceFailure)?.message ?? error.localizedDescription
        }
    }
    private func setFeedBefore(_ before: String?, for mission: String) {
        if feedBefore[mission] != before {
            feedBefore[mission] = before
        }
        feedProjections[mission]?.update(hasEarlier: before != nil)
    }
    private static func isOrderedBefore(_ lhs: Companion.FeedEntry, _ rhs: Companion.FeedEntry) -> Bool {
        lhs.ts == rhs.ts ? lhs.id < rhs.id : lhs.ts < rhs.ts
    }
    private func canAppendStrictlyOrdered(_ entries: [Companion.FeedEntry], to mission: String) -> Bool {
        guard !entries.isEmpty,
              let existingLast = _feeds[mission]?.last,
              let knownIDs = feedEntryIDs[mission],
              knownIDs.count == _feeds[mission]?.count,
              let first = entries.first,
              Self.isOrderedBefore(existingLast, first),
              !knownIDs.contains(first.id)
        else { return false }
        if entries.count == 1 { return true }
        var seenIncoming: Set<String> = [first.id]
        seenIncoming.reserveCapacity(entries.count)
        var previous = first
        for entry in entries.dropFirst() {
            guard Self.isOrderedBefore(previous, entry),
                  !knownIDs.contains(entry.id),
                  seenIncoming.insert(entry.id).inserted
            else { return false }
            previous = entry
        }
        return true
    }
    private func recordAskSender(from entry: Companion.FeedEntry, into map: inout [String: String]) {
        switch entry.content {
        case .ask(let question, _, _, _, _, _):
            if map[question] == nil {
                map[question] = entry.from
            }
        case .questionUpdate(let question, let status, _, let asker?, _):
            let validStatus: Bool = switch status.effective {
            case .withdrawn: true
            case .dismissed, .reopened: entry.from == "human"
            case .unknown: false
            }
            if validStatus, !Self.ignoredAskSenders.contains(asker), !asker.isEmpty, map[question] == nil {
                map[question] = asker
            }
        default:
            break
        }
    }
    private func mergeFeed(_ mission: String, _ entries: [Companion.FeedEntry]) {
        if _feeds[mission] != nil, entries.isEmpty { return }
        if canAppendStrictlyOrdered(entries, to: mission) {
            let previousKey = feedProjections[mission] != nil ? feedProjectionKey(for: mission) : nil
            withMutation(keyPath: \.feeds) {
                _feeds[mission]?.append(contentsOf: entries)
            }
            var senders = feedAskSenders[mission] ?? [:]
            for entry in entries {
                feedEntryIDs[mission]?.insert(entry.id)
                recordAskSender(from: entry, into: &senders)
            }
            feedAskSenders[mission] = senders
            feedVersions[mission, default: 0] &+= 1
            appendToCachedFeedProjectionIfEligible(mission, entries: entries, previousKey: previousKey)
            return
        }
        let existing = _feeds[mission]
        var byID = Dictionary(uniqueKeysWithValues: (existing ?? []).map { ($0.id, $0) })
        for entry in entries { byID[entry.id] = entry }
        let sorted = byID.values.sorted(by: Self.isOrderedBefore)
        if let existing, sorted == existing { return }
        feeds[mission] = sorted
        feedEntryIDs[mission] = Set(byID.keys)
        var askSenders: [String: String] = [:]
        for entry in sorted {
            recordAskSender(from: entry, into: &askSenders)
        }
        feedAskSenders[mission] = askSenders
        feedVersions[mission, default: 0] &+= 1
        refreshFeedProjectionIfCached(mission)
    }
    func questionAsker(mission: String, question: String) -> String? {
        guard self.mission(mission) != nil else { return nil }
        if let from = feedAskSenders[mission]?[question], !Self.ignoredAskSenders.contains(from) {
            return from
        }
        return questionAskers[mission]?[question]
    }
    func pendingQuestions(for mission: String) -> [PendingMissionQuestion] {
        guard let overviewMission = self.mission(mission) else { return [] }
        if (following.contains(mission) || liveFeedMissions.contains(mission)),
           let entries = feeds[mission], !entries.isEmpty {
            return feedProjection(for: mission).pendingQuestions
        }
        let hostID = HostID(rawValue: computer.id)
        let missionID = MissionID(host: hostID, local: mission)
        return overviewMission.asks.map { ask in
            let sender: String? = Self.ignoredAskSenders.contains(ask.from) || ask.from.isEmpty ? nil : ask.from
            return PendingMissionQuestion(
                question: InteractionID(host: hostID, local: ask.question),
                missionID: missionID,
                feedEventID: nil,
                sender: sender,
                prompt: ask.prompt,
                choices: ask.choices ?? [],
                time: nil
            )
        }
    }
    func feedProjection(for mission: String) -> MissionFeedProjection {
        if let existing = feedProjections[mission] {
            return existing
        }
        let projection = MissionFeedProjection()
        projection.update(hasEarlier: _feedBefore[mission] != nil)
        feedProjections[mission] = projection
        refreshFeedProjectionIfCached(mission)
        return projection
    }
    private func feedProjectionKey(for mission: String) -> FeedProjectionKey {
        let overviewMission = _overview?.missions.first { $0.id == mission }
        let locale = AppLocale.current
        return FeedProjectionKey(
            entriesVersion: feedVersions[mission] ?? 0,
            feedGoal: _feedGoals[mission],
            missionExists: overviewMission != nil,
            supportsQuestionLifecycle: supportsQuestionLifecycle,
            overviewAsks: overviewMission?.asks ?? [],
            rememberedAskers: _questionAskers[mission] ?? [:],
            localeID: "\(locale.identifier)|\(locale.hourCycle)",
            timeZoneID: AppLocale.currentTimeZone.identifier
        )
    }
    func refreshAllCachedFeedProjections() {
        for mission in feedProjections.keys {
            refreshFeedProjectionIfCached(mission)
        }
    }
    private func refreshFeedProjectionIfCached(_ mission: String) {
        guard let projection = feedProjections[mission] else { return }
        let key = feedProjectionKey(for: mission)
        guard projection.cacheKey != key else { return }
        projection.cacheKey = key
        let projected = buildProjectedFeed(
            for: mission,
            feedGoal: key.feedGoal,
            overviewAsks: key.overviewAsks,
            missionExists: key.missionExists,
            supportsQuestionLifecycle: key.supportsQuestionLifecycle,
            rememberedAskers: key.rememberedAskers
        )
        projection.update(
            events: projected.events,
            pendingQuestions: projected.pendingQuestions,
            askEventIDs: projected.askEventIDs
        )
    }
    private func appendToCachedFeedProjectionIfEligible(
        _ mission: String,
        entries: [Companion.FeedEntry],
        previousKey: FeedProjectionKey?
    ) {
        guard let projection = feedProjections[mission] else { return }
        let goal = _feedGoals[mission]
        // Only self-contained message, non-goal-triggering signal, and unknown entries can append without refolding.
        let canAppendIncrementally = previousKey != nil
            && projection.cacheKey == previousKey
            && entries.allSatisfy { entry in
                switch entry.content {
                case .message, .unknown: true
                case .signal(let signal, _):
                    signal != "mission_start" || goal == nil
                case .ask, .answer, .questionUpdate: false
                }
            }
        guard canAppendIncrementally, var nextKey = previousKey else {
            refreshFeedProjectionIfCached(mission)
            return
        }
        nextKey.entriesVersion = feedVersions[mission] ?? 0
        guard projection.cacheKey != nextKey else { return }
        projection.cacheKey = nextKey
        let hostID = HostID(rawValue: _computer.id)
        let appended = entries.map { entry in
            projectSimpleEntry(
                entry,
                mission: mission,
                hostID: hostID,
                allowLegacyMissionGoal: goal == nil
            )
        }
        projection.append(events: appended)
    }
    private struct ProjectedFeedResult {
        var events: [DemoFeedEvent]
        var pendingQuestions: [PendingMissionQuestion]
        var askEventIDs: [String: FeedID]
    }
    private func buildProjectedFeed(
        for mission: String,
        feedGoal: String?,
        overviewAsks: [Companion.Ask],
        missionExists: Bool,
        supportsQuestionLifecycle: Bool,
        rememberedAskers: [String: String]
    ) -> ProjectedFeedResult {
        let hostID = HostID(rawValue: _computer.id)
        let missionID = MissionID(host: hostID, local: mission)
        let entries = _feeds[mission] ?? []
        let askSenders = feedAskSenders[mission] ?? [:]
        let openQuestionIDs = Set(overviewAsks.map(\.question))
        let overviewAskers = Dictionary(overviewAsks.map { ($0.question, $0.from) }, uniquingKeysWith: { first, _ in first })

        func resolvedAsker(_ question: String, explicit: String? = nil) -> String? {
            guard missionExists else { return nil }
            if let explicit, !Self.ignoredAskSenders.contains(explicit), !explicit.isEmpty {
                return explicit
            }
            if let from = askSenders[question], !Self.ignoredAskSenders.contains(from), !from.isEmpty {
                return from
            }
            if let remembered = rememberedAskers[question], !Self.ignoredAskSenders.contains(remembered), !remembered.isEmpty {
                return remembered
            }
            if let fromOverview = overviewAskers[question], !Self.ignoredAskSenders.contains(fromOverview), !fromOverview.isEmpty {
                return fromOverview
            }
            return nil
        }

        func normalizedNote(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }

        func convertOutcome(_ wire: Companion.QuestionOutcome?) -> DemoFeedAskOutcome? {
            guard let wire else { return nil }
            switch wire {
            case .answered(let choice, let note):
                return .answered(choice: choice, note: normalizedNote(note))
            case .dismissed:
                return .dismissed
            case .withdrawn(let reason):
                return .withdrawn(reason: reason.trimmingCharacters(in: .whitespacesAndNewlines))
            case .replaced(let replacement, let reason):
                return .replaced(replacement: replacement, reason: reason.trimmingCharacters(in: .whitespacesAndNewlines))
            case .unknown:
                return .unknown
            }
        }

        var projected: [DemoFeedEvent] = []
        projected.reserveCapacity(entries.count + (feedGoal == nil ? 0 : 1))
        var askIndexByQuestion: [String: Int] = [:]
        var partialIndexByQuestion: [String: Int] = [:]
        var resolvedPartialQuestions: Set<String> = []
        var hasPartialRows = false

        for entry in entries {
            let defaultSender = Hosts.feedSender(entry.from)
            let defaultTarget = Hosts.feedTarget(entry.to.first)
            let time = Hosts.feedTime(entry.ts)

            switch entry.content {
            case .message, .unknown:
                projected.append(projectSimpleEntry(entry, mission: mission, hostID: hostID, allowLegacyMissionGoal: feedGoal == nil))

            case .signal(let signal, _):
                projected.append(projectSimpleEntry(entry, mission: mission, hostID: hostID, allowLegacyMissionGoal: feedGoal == nil))
                if signal == "mission_start", let goal = feedGoal, !goal.isEmpty {
                    projected.append(DemoFeedEvent(
                        id: FeedID(host: hostID, local: "\(entry.id):goal"),
                        sender: "you",
                        recipient: nil,
                        kind: "GOAL",
                        text: goal,
                        time: time,
                        ask: nil
                    ))
                }

            case .ask(let question, let prompt, let choices, let replaces, let reason, let wireOutcome):
                if let replacedID = replaces {
                    resolvedPartialQuestions.insert(replacedID)
                    partialIndexByQuestion.removeValue(forKey: replacedID)
                    if let oldIndex = askIndexByQuestion[replacedID], var oldAsk = projected[oldIndex].ask {
                        oldAsk.outcome = .replaced(
                            replacement: question,
                            reason: reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        )
                        oldAsk.open = false
                        projected[oldIndex].ask = oldAsk
                    }
                }
                let outcome = convertOutcome(wireOutcome)
                let isOpen: Bool = if outcome != nil {
                    false
                } else if supportsQuestionLifecycle {
                    true
                } else {
                    openQuestionIDs.contains(question)
                }
                let card = DemoFeedAsk(
                    question: InteractionID(host: hostID, local: question),
                    choices: choices ?? [],
                    open: isOpen,
                    outcome: outcome,
                    isPartial: false
                )
                askIndexByQuestion[question] = projected.count
                partialIndexByQuestion.removeValue(forKey: question)
                projected.append(DemoFeedEvent(
                    id: FeedID(host: hostID, local: entry.id),
                    sender: resolvedAsker(question, explicit: entry.from),
                    recipient: nil,
                    kind: "ASK",
                    text: prompt,
                    time: time,
                    ask: card
                ))

            case .answer(let question, let value, let note):
                let cleanNote = normalizedNote(note)
                let formatted = DemoFeedAskOutcome.formatAnswerText(choice: value, note: cleanNote)
                guard entry.from == "human" else {
                    let signalText = formatted.isEmpty ? "respond" : "respond: \(formatted)"
                    projected.append(DemoFeedEvent(
                        id: FeedID(host: hostID, local: entry.id),
                        sender: defaultSender,
                        recipient: defaultTarget.map { SlotID(host: hostID, local: mission + "-" + $0) },
                        kind: "SIGNAL",
                        text: signalText,
                        time: time,
                        ask: nil
                    ))
                    continue
                }
                let answerOutcome = DemoFeedAskOutcome.answered(choice: value, note: cleanNote)
                if let askIndex = askIndexByQuestion[question], var ask = projected[askIndex].ask {
                    ask.outcome = answerOutcome
                    ask.open = false
                    projected[askIndex].ask = ask
                } else {
                    partialIndexByQuestion.removeValue(forKey: question)
                    resolvedPartialQuestions.insert(question)
                    let target = resolvedAsker(question) ?? defaultTarget
                    projected.append(DemoFeedEvent(
                        id: FeedID(host: hostID, local: entry.id),
                        sender: "you",
                        recipient: target.map { SlotID(host: hostID, local: mission + "-" + $0) },
                        kind: "ANSWER",
                        text: formatted,
                        time: time,
                        ask: nil
                    ))
                }

            case .questionUpdate(let question, let status, let reason, let asker, let prompt):
                switch status.effective {
                case .unknown:
                    continue
                case .dismissed:
                    guard entry.from == "human" else {
                        projected.append(DemoFeedEvent(
                            id: FeedID(host: hostID, local: entry.id),
                            sender: defaultSender,
                            recipient: defaultTarget.map { SlotID(host: hostID, local: mission + "-" + $0) },
                            kind: "SIGNAL",
                            text: "dismiss_question",
                            time: time,
                            ask: nil
                        ))
                        continue
                    }
                    if let askIndex = askIndexByQuestion[question], var ask = projected[askIndex].ask {
                        ask.outcome = .dismissed
                        ask.open = false
                        projected[askIndex].ask = ask
                    } else {
                        partialIndexByQuestion[question] = projected.count
                        resolvedPartialQuestions.insert(question)
                        hasPartialRows = true
                        let card = DemoFeedAsk(
                            question: InteractionID(host: hostID, local: question),
                            choices: [],
                            open: false,
                            outcome: .dismissed,
                            isPartial: true
                        )
                        projected.append(DemoFeedEvent(
                            id: FeedID(host: hostID, local: entry.id),
                            sender: resolvedAsker(question, explicit: asker),
                            recipient: nil,
                            kind: "ASK",
                            text: prompt ?? "",
                            time: time,
                            ask: card
                        ))
                    }
                case .reopened:
                    guard entry.from == "human" else {
                        projected.append(DemoFeedEvent(
                            id: FeedID(host: hostID, local: entry.id),
                            sender: defaultSender,
                            recipient: defaultTarget.map { SlotID(host: hostID, local: mission + "-" + $0) },
                            kind: "SIGNAL",
                            text: "reopen_question",
                            time: time,
                            ask: nil
                        ))
                        continue
                    }
                    if let askIndex = askIndexByQuestion[question], var ask = projected[askIndex].ask {
                        ask.outcome = nil
                        ask.open = supportsQuestionLifecycle ? true : openQuestionIDs.contains(question)
                        projected[askIndex].ask = ask
                    } else {
                        partialIndexByQuestion.removeValue(forKey: question)
                        resolvedPartialQuestions.remove(question)
                    }
                case .withdrawn:
                    let cleanReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let nextOutcome = DemoFeedAskOutcome.withdrawn(reason: cleanReason)
                    if let askIndex = askIndexByQuestion[question], var ask = projected[askIndex].ask {
                        ask.outcome = nextOutcome
                        ask.open = false
                        projected[askIndex].ask = ask
                    } else {
                        partialIndexByQuestion[question] = projected.count
                        resolvedPartialQuestions.insert(question)
                        hasPartialRows = true
                        let card = DemoFeedAsk(
                            question: InteractionID(host: hostID, local: question),
                            choices: [],
                            open: false,
                            outcome: nextOutcome,
                            isPartial: true
                        )
                        projected.append(DemoFeedEvent(
                            id: FeedID(host: hostID, local: entry.id),
                            sender: resolvedAsker(question, explicit: asker),
                            recipient: nil,
                            kind: "ASK",
                            text: prompt ?? "",
                            time: time,
                            ask: card
                        ))
                    }
                }
            }
        }

        if hasPartialRows {
            var kept: [DemoFeedEvent] = []
            kept.reserveCapacity(projected.count)
            for (index, event) in projected.enumerated() {
                if let ask = event.ask, ask.isPartial {
                    let qid = ask.question.local
                    guard askIndexByQuestion[qid] == nil, partialIndexByQuestion[qid] == index else { continue }
                }
                kept.append(event)
            }
            projected = kept
        }

        var askEventIDs: [String: FeedID] = [:]
        var representedOrResolved = resolvedPartialQuestions
        var loadedPending: [PendingMissionQuestion] = []
        for event in projected {
            guard let ask = event.ask else { continue }
            let qid = ask.question.local
            representedOrResolved.insert(qid)
            if !ask.isPartial {
                askEventIDs[qid] = event.id
            }
            if ask.open {
                loadedPending.append(PendingMissionQuestion(
                    question: ask.question,
                    missionID: missionID,
                    feedEventID: event.id,
                    sender: event.sender,
                    prompt: event.text,
                    choices: ask.choices,
                    time: event.time.isEmpty ? nil : event.time
                ))
            }
        }

        let loadedIndexByID = Dictionary(uniqueKeysWithValues: loadedPending.enumerated().map { ($0.element.id.local, $0.offset) })
        var orderedPending: [PendingMissionQuestion] = []
        orderedPending.reserveCapacity(loadedPending.count + overviewAsks.count)
        var emittedLoaded: Set<String> = []
        var emittedOverview: Set<String> = []
        var loadedCursor = 0

        func flushLoaded(through targetIndex: Int) {
            while loadedCursor <= targetIndex, loadedCursor < loadedPending.count {
                let item = loadedPending[loadedCursor]
                loadedCursor += 1
                if emittedLoaded.insert(item.id.local).inserted {
                    orderedPending.append(item)
                }
            }
        }

        if missionExists {
            for ask in overviewAsks {
                let qid = ask.question
                if let anchorIndex = loadedIndexByID[qid] {
                    flushLoaded(through: anchorIndex)
                } else if representedOrResolved.contains(qid) {
                    continue
                } else if emittedOverview.insert(qid).inserted {
                    orderedPending.append(PendingMissionQuestion(
                        question: InteractionID(host: hostID, local: qid),
                        missionID: missionID,
                        feedEventID: nil,
                        sender: resolvedAsker(qid, explicit: ask.from),
                        prompt: ask.prompt,
                        choices: ask.choices ?? [],
                        time: nil
                    ))
                }
            }
        }
        flushLoaded(through: loadedPending.count - 1)

        return ProjectedFeedResult(
            events: projected,
            pendingQuestions: orderedPending,
            askEventIDs: askEventIDs
        )
    }
    private func projectSimpleEntry(
        _ entry: Companion.FeedEntry,
        mission: String,
        hostID: HostID,
        allowLegacyMissionGoal: Bool
    ) -> DemoFeedEvent {
        let text: String, kind: String?
        var sender: String? = Hosts.feedSender(entry.from)
        var target = Hosts.feedTarget(entry.to.first)
        switch entry.content {
        case .message(let value):
            text = value; kind = nil
        case .signal(let signal, let payload):
            let mapped = Hosts.feedSignal(
                signal: signal,
                payload: payload,
                defaultSender: sender,
                defaultTarget: target,
                allowLegacyMissionGoal: allowLegacyMissionGoal
            )
            text = mapped.text; kind = mapped.kind; sender = mapped.sender; target = mapped.target
        case .unknown:
            text = AppLocale.string("This entry needs a newer Runner."); kind = nil
        case .ask, .answer, .questionUpdate:
            text = ""; kind = nil
        }
        return DemoFeedEvent(
            id: FeedID(host: hostID, local: entry.id),
            sender: sender,
            recipient: target.map { SlotID(host: hostID, local: mission + "-" + $0) },
            kind: kind,
            text: text,
            time: Hosts.feedTime(entry.ts),
            ask: nil,
            attachmentCount: Int(entry.attachmentCount ?? 0),
            attachments: entry.attachments ?? []
        )
    }
    func unfollow(_ mission: String) {
        following.remove(mission)
        liveFeedMissions.remove(mission)
        guard state == .connected else { return }
        let token = currentRecoveryToken
        Task { [weak self] in
            guard let self, self.isCurrentRecovery(token), !self.following.contains(mission) else { return }
            _ = try? await self.connection.request { .unfollow(.init(id: $0, mission: mission)) }
        }
    }
    func answer(mission: String, question: String, text: String) async -> Bool {
        guard !isMutatingQuestion(question) else { return false }
        answering.insert(question)
        defer { answering.remove(question) }
        let token = epoch, generation = connectionGeneration
        let recovery = currentRecoveryToken
        do {
            _ = try await connection.request { .answer(.init(id: $0, mission: mission, question: question, text: text)) }
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = nil
            return true
        } catch {
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = (error as? ServiceFailure)?.message ?? error.localizedDescription
            if error is ServiceFailure {
                await refreshAfterQuestionConflict(mission, token: recovery)
            }
            return false
        }
    }
    func dismissQuestion(mission: String, question: String) async -> Bool {
        guard state == .connected, features.contains("dismissQuestion"),
              !missionStopped(mission), !actingOnMission.contains(mission), !archivingMissions.contains(mission),
              !isMutatingQuestion(question) else { return false }
        dismissing.insert(question)
        defer { dismissing.remove(question) }
        let token = epoch, generation = connectionGeneration
        let recovery = currentRecoveryToken
        do {
            _ = try await connection.request { .dismissQuestion(.init(id: $0, mission: mission, question: question)) }
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = nil
            return true
        } catch {
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = (error as? ServiceFailure)?.message ?? error.localizedDescription
            if error is ServiceFailure {
                await refreshAfterQuestionConflict(mission, token: recovery)
            }
            return false
        }
    }
    func reopenQuestion(mission: String, question: String) async -> Bool {
        guard state == .connected, features.contains("reopenQuestion"),
              !missionStopped(mission), !actingOnMission.contains(mission), !archivingMissions.contains(mission),
              !isMutatingQuestion(question) else { return false }
        reopening.insert(question)
        defer { reopening.remove(question) }
        let token = epoch, generation = connectionGeneration
        let recovery = currentRecoveryToken
        do {
            _ = try await connection.request { .reopenQuestion(.init(id: $0, mission: mission, question: question)) }
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = nil
            return true
        } catch {
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = (error as? ServiceFailure)?.message ?? error.localizedDescription
            if error is ServiceFailure {
                await refreshAfterQuestionConflict(mission, token: recovery)
            }
            return false
        }
    }
    private func refreshAfterQuestionConflict(_ mission: String, token: RecoveryToken) async {
        guard state == .connected, isCurrentRecovery(token) else { return }
        let preFetchIDs = feedEntryIDs[mission] ?? []
        if let overview = try? await connection.request({ .overview(.init(id: $0)) }).decode(Companion.Overview.self),
           isCurrentRecovery(token) {
            applyOverview(overview)
        }
        guard state == .connected, isCurrentRecovery(token), following.contains(mission) else { return }
        if let page = try? await connection.request({ .feed(.init(id: $0, mission: mission, before: nil, limit: 100)) }).decode(Companion.FeedPage.self),
           isCurrentRecovery(token), following.contains(mission) {
            applyFreshFeedHead(mission, page: page, preFetchIDs: preFetchIDs)
        }
    }
    func postPhotos(_ photos: PhotoDraft, mission: String, text: String, to: [String], generation: UInt64,
                    eligible: @escaping @MainActor () -> Bool) async -> Bool {
        guard posting.insert(mission).inserted else { return false }
        defer { posting.remove(mission) }
        missionErrors[mission] = nil
        return await photos.deliver(on: connection, generation: generation, eligible: eligible) {
            .post(.init(id: $0, mission: mission, to: to, text: text, uploads: $1))
        } validate: { $0 == .null }
    }

    func post(mission: String, text: String, to: [String]) async -> Bool {
        guard posting.insert(mission).inserted else { return false }
        defer { posting.remove(mission) }
        let token = epoch, generation = connectionGeneration
        do {
            _ = try await connection.request { .post(.init(id: $0, mission: mission, to: to, text: text)) }
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = nil
            return true
        } catch {
            guard token == epoch, generation == connectionGeneration, !Task.isCancelled else { return false }
            missionErrors[mission] = (error as? ServiceFailure)?.message ?? error.localizedDescription
            return false
        }
    }
    func owns(_ terminal: TerminalSession) -> Bool { terminals[terminal.id] === terminal }

    func terminal(_ id: String) -> TerminalSession {
        if let terminal = terminals[id] { return terminal }
        permanentlyClosedTerminals.remove(id)
        let terminal = TerminalSession(id: id, connection: connection)
        terminal.setCanResume(features.contains("terminalResume") || lastFeatures.contains("terminalResume"))
        terminal.onActivityChange = { [weak self] in self?.evaluateStartingTransition(for: id) }
        terminal.onClosed = { [weak self] in self?.clearStartingTransition(for: id) }
        terminal.onRetentionChange = { [weak self] in self?.pruneClosedTerminalIfUnreferenced(id) }
        terminal.setTracksStartupActivity(startingTransitions[id] != nil)
        terminal.connectionChanged(state)
        updateAgentTerminal(id, terminal)
        terminals[id] = terminal; return terminal
    }
    private func isTerminalReferenced(_ id: String, _ terminal: TerminalSession) -> Bool {
        terminal.wantsAttachment
            || terminal.isAttached
            || terminal.hasMountedRenderer
            || isViewingSession(id)
            || startingTransitions[id] != nil
            || actingOnChat.contains(id)
            || actingOnShell.contains(id)
            || resumingChats.contains(id)
            || archivingChats.contains(id)
            || pendingChatPlacements[id] != nil
            || pendingChatPlacements.values.contains(where: { $0.session == id })
            || pendingTabCleanups.values.contains(where: { $0.removedSession == id })
    }
    private func markTerminalPermanentlyClosed(_ id: String) {
        guard terminals[id] != nil else { return }
        permanentlyClosedTerminals.insert(id)
        pruneClosedTerminalIfUnreferenced(id)
    }
    private func pruneClosedTerminalIfUnreferenced(_ id: String) {
        guard permanentlyClosedTerminals.contains(id),
              state == .connected,
              overviewCurrent,
              overview?.sessions[id] == nil
        else { return }
        guard let terminal = terminals[id] else {
            permanentlyClosedTerminals.remove(id)
            return
        }
        guard !isTerminalReferenced(id, terminal) else { return }
        terminals.removeValue(forKey: id)
        permanentlyClosedTerminals.remove(id)
        terminal.onActivityChange = nil
        terminal.onClosed = nil
        terminal.onRetentionChange = nil
        terminal.suspend()
    }
    private func pruneClosedTerminalsIfUnreferenced() {
        for id in Array(permanentlyClosedTerminals) {
            pruneClosedTerminalIfUnreferenced(id)
        }
    }
    func isTerminalClosed(_ id: String) -> Bool {
        terminals[id]?.closed == true
    }
    enum ChatAction: String, CaseIterable { case stop, resume, fork, rename, archive, pin }
    func chatTab(_ id: String) -> Companion.Tab? { overview?.tabs.first { $0.panes.sessionIDs.contains(id) } }
    func sessionStopped(_ id: String) -> Bool {
        let status = overview?.sessions[id]?.status.effective
        return status == .stopped || status == .error
    }
    func supports(_ action: ChatAction, session: String) -> Bool {
        guard let value = overview?.sessions[session], value.kind.effective == .chat,
              overview?.missions.contains(where: { $0.members.contains(where: { $0.session == session }) }) != true else { return false }
        return features.contains(action.rawValue) && (action != .pin || chatTab(session) != nil) && (action != .fork || features.contains("layout"))
    }
    func actOnChat(_ action: ChatAction, session: String, name: String = "", columns: Int? = nil, rows: Int? = nil) async -> String? {
        guard state == .connected, supports(action, session: session), !archivingChats.contains(session),
              action != .stop && action != .resume || matchesRunState(resume: action == .resume, stopped: sessionStopped(session)),
              actingOnChat.insert(session).inserted else { return nil }
        defer {
            actingOnChat.remove(session)
            pruneClosedTerminalIfUnreferenced(session)
        }
        chatErrors[session] = nil
        if action == .resume {
            resumingChats.insert(session)
            clearStartingTransition(for: session)
        }
        if action == .archive {
            resumingChats.remove(session)
            clearStartingTransition(for: session)
            archivingChats.insert(session)
        }
        let token = epoch, generation = connectionGeneration, terminal = terminals[session]
        let cols = UInt16(min(512, max(20, columns ?? terminal?.desiredColumns ?? 52))), rows = UInt16(min(256, max(8, rows ?? terminal?.desiredRows ?? 36)))
        let target = Companion.ActionTarget(kind: .session, id: session)
        let tab = chatTab(session)
        do {
            if action == .fork, let placement = pendingChatPlacements[session] {
                _ = try await place(placement)
                pendingChatPlacements[session] = nil
                return placement.session
            }
            let result = try await connection.request { id in
                switch action {
                case .stop: .stop(.init(id: id, session: session))
                case .resume: .resume(.init(id: id, session: session, cols: cols, rows: rows))
                case .fork: .fork(.init(id: id, session: session, title: nil, cols: cols, rows: rows))
                case .rename: .rename(.init(id: id, target: target, name: name))
                case .archive: .archive(.init(id: id, target: target))
                case .pin: .pin(.init(id: id, target: .init(kind: .tab, id: tab!.id), pinned: !tab!.pinned))
                }
            }
            if action == .fork {
                let next = try result.decode(Companion.SessionResult.self).session
                let placement = SessionPlacement(session: next, project: tab?.project)
                pendingChatPlacements[session] = placement
                guard token == epoch, generation == connectionGeneration else { throw RouteFailure(state: state) }
                _ = try await place(placement)
                pendingChatPlacements[session] = nil
                return next
            }
            guard token == epoch, generation == connectionGeneration, state == .connected else {
                resumingChats.remove(session)
                if action == .archive { archivingChats.remove(session) }
                return nil
            }
            if action == .archive {
                markTerminalPermanentlyClosed(session)
            }
            if action == .resume {
                let next = try result.decode(Companion.SessionResult.self).session
                if next != session || !sessionStopped(session) { resumingChats.remove(session) }
                return next
            }
        } catch {
            resumingChats.remove(session)
            if action == .archive { archivingChats.remove(session) }
            guard token == epoch, generation == connectionGeneration, state == .connected else { return nil }
            let message = (error as? ServiceFailure)?.message ?? error.localizedDescription
            chatErrors[session] = action == .fork && pendingChatPlacements[session] != nil
                ? AppLocale.string("The fork started but could not be placed in Sessions. \(message) Retry places the same fork.")
                : message
        }
        return nil
    }
    /// A Stop or Resume left on screen from an older state, or from before a reconnect, must not send the opposite.
    private func matchesRunState(resume: Bool, stopped: Bool) -> Bool { overviewCurrent && stopped == resume }
    enum ShellAction: String, CaseIterable { case rename, pin, close }
    func shellTab(_ id: String) -> Companion.Tab? { overview?.tabs.first { $0.panes.sessionIDs.contains(id) || $0.shells.contains(id) } }
    func supportsShell(_ action: ShellAction, session: String) -> Bool {
        overview?.sessions[session]?.kind.effective == .shell && features.contains(action.rawValue)
            && (action != .pin || shellTab(session) != nil)
    }
    func actOnShell(_ action: ShellAction, session: String, name: String = "") async {
        guard state == .connected, supportsShell(action, session: session), actingOnShell.insert(session).inserted else { return }
        defer {
            actingOnShell.remove(session)
            pruneClosedTerminalIfUnreferenced(session)
        }
        shellErrors[session] = nil
        let token = epoch, generation = connectionGeneration, tab = shellTab(session)
        do {
            _ = try await connection.request { id in
                switch action {
                case .rename: .rename(.init(id: id, target: .init(kind: .session, id: session), name: name))
                case .pin: .pin(.init(id: id, target: .init(kind: .tab, id: tab!.id), pinned: !tab!.pinned))
                case .close: .close(.init(id: id, session: session))
                }
            }
            guard token == epoch, generation == connectionGeneration, state == .connected else { return }
            if action == .close {
                markTerminalPermanentlyClosed(session)
            }
        } catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return }
            shellErrors[session] = (error as? ServiceFailure)?.message ?? error.localizedDescription
        }
    }
    enum MissionAction: String, CaseIterable {
        case stopAll = "stopMission", resumeAll = "resumeMission", stop, resume, rename, archive, pin, linkMission, unlinkMission
        var changesRunState: Bool { [.stopAll, .resumeAll, .stop, .resume].contains(self) }
    }
    func mission(_ id: String) -> Companion.Mission? { overview?.missions.first { $0.id == id } }
    func runningSlots(_ id: String) -> Int {
        (mission(id)?.members ?? []).filter {
            guard let status = overview?.sessions[$0.session]?.status.effective else { return false }
            return status != .stopped && status != .error
        }.count
    }
    func missionStopped(_ id: String) -> Bool { runningSlots(id) == 0 }
    func supports(_ action: MissionAction, mission id: String, session: String? = nil) -> Bool {
        guard features.contains(action.rawValue), let mission = mission(id) else { return false }
        if action == .stop || action == .resume {
            guard let session else { return false }
            return mission.members.contains { $0.session == session } && overview?.sessions[session] != nil
        }
        if action == .unlinkMission { return mission.linkedChat != nil }
        return true
    }
    @discardableResult
    func linkMission(_ id: String, to session: String) async -> Bool {
        await actOnMission(.linkMission, mission: id, session: session)
    }
    @discardableResult
    func unlinkMission(_ id: String) async -> Bool {
        await actOnMission(.unlinkMission, mission: id)
    }
    func actOnMission(_ action: MissionAction, mission id: String, session: String? = nil, name: String = "", columns: Int? = nil, rows: Int? = nil) async -> Bool {
        let runState = switch action {
        case .stop, .resume: matchesRunState(resume: action == .resume, stopped: session.map(sessionStopped) == true)
        case .stopAll, .resumeAll: matchesRunState(resume: action == .resumeAll, stopped: missionStopped(id))
        default: true
        }
        guard state == .connected, runState, supports(action, mission: id, session: session),
              action != .resumeAll || (columns != nil && rows != nil),
              action != .linkMission || session?.isEmpty == false,
              !archivingMissions.contains(id),
              actingOnMission.insert(id).inserted else { return false }
        let archivedMissionSessions: [String] = action == .archive
            ? (mission(id).map { $0.members.map(\.session) + $0.shells } ?? [])
            : []
        defer {
            actingOnMission.remove(id)
            for sessionID in archivedMissionSessions {
                pruneClosedTerminalIfUnreferenced(sessionID)
            }
        }
        missionErrors[id] = nil
        if action == .archive {
            archivingMissions.insert(id)
            pendingStartingMissions.removeValue(forKey: id)
            for sessionID in archivedMissionSessions {
                clearStartingTransition(for: sessionID)
            }
        } else if action == .resume, let session {
            clearStartingTransition(for: session)
        } else if action == .resumeAll, let mission = mission(id) {
            for member in mission.members {
                clearStartingTransition(for: member.session)
            }
        }
        let token = epoch, generation = connectionGeneration
        let target = Companion.ActionTarget(kind: .mission, id: id), pinned = missionPinned(id)
        let pinTarget = groupHead(ofMission: id)?.node ?? target
        let terminal = session.flatMap { terminals[$0] }
        let cols = UInt16(min(512, max(20, terminal?.desiredColumns ?? columns ?? 52)))
        let rows = UInt16(min(256, max(8, terminal?.desiredRows ?? rows ?? 36)))
        do {
            let result = try await connection.request { requestID in
                switch action {
                case .stopAll: .stopMission(.init(id: requestID, mission: id))
                case .resumeAll: .resumeMission(.init(id: requestID, mission: id, cols: cols, rows: rows))
                case .stop: .stop(.init(id: requestID, session: session!))
                case .resume: .resume(.init(id: requestID, session: session!, cols: cols, rows: rows))
                case .rename: .rename(.init(id: requestID, target: target, name: name))
                case .archive: .archive(.init(id: requestID, target: target))
                case .pin: .pin(.init(id: requestID, target: pinTarget, pinned: !pinned))
                case .linkMission: .linkMission(.init(id: requestID, mission: id, session: session!))
                case .unlinkMission: .unlinkMission(.init(id: requestID, mission: id))
                }
            }
            guard token == epoch, generation == connectionGeneration, state == .connected else {
                if action == .archive { archivingMissions.remove(id) }
                return false
            }
            if action == .archive {
                for sessionID in archivedMissionSessions {
                    resumingChats.remove(sessionID)
                    markTerminalPermanentlyClosed(sessionID)
                }
            }
            if action == .resumeAll { _ = try result.decode(Companion.ResumeMissionResult.self) }
            if action == .resume { _ = try result.decode(Companion.SessionResult.self) }
            return true
        } catch {
            if action == .archive { archivingMissions.remove(id) }
            guard token == epoch, generation == connectionGeneration, state == .connected else { return false }
            missionErrors[id] = (error as? ServiceFailure)?.message ?? error.localizedDescription
            return false
        }
    }
    var canReadCrew: Bool { state == .connected && features.contains("crew") }
    var canReadRole: Bool { state == .connected && features.contains("role") }

    func applyCatalog(_ value: Companion.Catalog) {
        catalog = value
        catalogError = nil
        projectPaths = Dictionary(value.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
    }

    func loadCatalog() async throws -> Companion.Catalog {
        guard state == .connected, features.contains("catalog") else { throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer does not provide a catalog.")) }
        let token = epoch, generation = connectionGeneration
        let catalog = try await connection.request { .catalog(.init(id: $0)) }.decode(Companion.Catalog.self)
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        applyCatalog(catalog)
        return catalog
    }

    func refreshCatalogIfNeeded() {
        guard state == .connected, features.contains("catalog"), catalog == nil else { return }
        startCatalogBackgroundFetch()
    }

    func loadCrew(_ id: String) async throws -> Companion.CrewDetail {
        guard canReadCrew else {
            throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer cannot read crew details right now."))
        }
        let token = epoch, generation = connectionGeneration
        let detail = try await connection.request { .crew(.init(id: $0, crew: id)) }.decode(Companion.CrewDetail.self)
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        return detail
    }

    func loadRole(_ id: String) async throws -> Companion.RoleDetail {
        guard canReadRole else {
            throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer cannot read role details right now."))
        }
        let token = epoch, generation = connectionGeneration
        let detail = try await connection.request { .role(.init(id: $0, role: id)) }.decode(Companion.RoleDetail.self)
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        return detail
    }
    func loadFolders(path: String? = nil) async throws -> Companion.FolderPage {
        guard state == .connected, features.contains("folders") else {
            throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer cannot browse folders right now."))
        }
        let token = epoch, generation = connectionGeneration
        let page = try await connection.request { .folders(.init(id: $0, path: path)) }.decode(Companion.FolderPage.self)
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        if path == nil, !page.path.isEmpty { homeFolder = page.path }
        if let requested = path { recordFolderAlias(requested: requested, canonical: page.path) }
        return page
    }
    func resolveProjectFolderAliases(for paths: [String], maxConcurrent: Int = 8) async {
        guard state == .connected, features.contains("folders") else { return }
        let token = epoch, generation = connectionGeneration
        var targets: [(path: String, key: String)] = []
        var seenInBatch: Set<String> = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = SessionPlace.normalizedComparisonKey(trimmed)
            guard !key.isEmpty,
                  seenInBatch.insert(key).inserted,
                  folderAliases[key] == nil,
                  !checkedAliasKeys.contains(key)
            else { continue }
            targets.append((trimmed, key))
        }
        guard !targets.isEmpty else { return }
        let limit = max(1, maxConcurrent)
        await withTaskGroup(of: (String, String?).self) { group in
            var nextIndex = 0
            var inFlight = 0
            var active = true

            while true {
                while active, inFlight < limit, nextIndex < targets.count {
                    guard !Task.isCancelled, token == epoch, generation == connectionGeneration, state == .connected else {
                        active = false
                        group.cancelAll()
                        break
                    }
                    let target = targets[nextIndex]
                    nextIndex += 1
                    guard folderAliases[target.key] == nil, checkedAliasKeys.insert(target.key).inserted else { continue }
                    inFlight += 1
                    group.addTask { [weak self] in
                        let page = try? await self?.loadFolders(path: target.path)
                        return (target.key, page?.path)
                    }
                }
                guard let (key, resolved) = await group.next() else { break }
                inFlight -= 1
                if token != epoch || generation != connectionGeneration {
                    group.cancelAll()
                    return
                }
                if resolved == nil {
                    checkedAliasKeys.remove(key)
                }
                if state != .connected || Task.isCancelled {
                    active = false
                    group.cancelAll()
                }
            }
        }
    }
    private func recordFolderAlias(requested: String, canonical: String) {
        let aliasKey = SessionPlace.normalizedComparisonKey(requested)
        let canonicalKey = SessionPlace.normalizedComparisonKey(canonical)
        guard !aliasKey.isEmpty, !canonicalKey.isEmpty, aliasKey != canonicalKey else { return }
        if folderAliases[aliasKey] != canonicalKey {
            folderAliases[aliasKey] = canonicalKey
        }
    }
    func loadHomeFolder() async throws -> String {
        guard state == .connected, features.contains("folders") else {
            throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer cannot browse folders right now."))
        }
        if let homeFolder, !homeFolder.isEmpty { return homeFolder }
        if let active = homeTask, active.epoch == epoch, active.generation == connectionGeneration {
            return try await active.task.value
        }
        let token = epoch, generation = connectionGeneration
        let task = Task<String, Error> { @MainActor [weak self] in
            guard let self else { throw RouteFailure(state: .disconnected) }
            defer {
                if self.homeTask?.epoch == token, self.homeTask?.generation == generation {
                    self.homeTask = nil
                }
            }
            let path = try await self.loadFolders(path: nil).path
            guard !path.isEmpty else {
                throw ServiceFailure(code: "failed", message: AppLocale.string("Could not resolve the home folder on this computer."))
            }
            return path
        }
        homeTask = (token, generation, task)
        return try await task.value
    }
    func createProject(_ draft: NewProjectDraft) async throws -> String {
        guard canCreateProject else {
            throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer cannot create projects right now."))
        }
        let token = epoch, generation = connectionGeneration
        let resolvedHome: String? = if draft.needsHomeExpansion {
            try await loadHomeFolder()
        } else {
            nil
        }
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        let resolvedPath = draft.resolvedPath(home: resolvedHome)
        let result = try await connection.request { draft.request(id: $0, home: resolvedHome) }.decode(Companion.ProjectResult.self)
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        projectPaths[result.project] = resolvedPath
        return result.project
    }
    enum DeleteProjectOutcome: Equatable, Sendable {
        case deleted(Companion.DeleteProjectResult)
        case needsForce
        case refreshFailed(String)
        case failed(String)
        case ignored
    }
    private func projectShellIDs(for project: String) -> Set<String> {
        guard let overview else { return [] }
        let tabParents = Dictionary(
            (overview.sidebar ?? []).filter { $0.kind.rawValue == "tab" }.map { ($0.id, $0.parent) },
            uniquingKeysWith: { first, _ in first }
        )
        let missionParents = Dictionary(
            (overview.sidebar ?? []).filter { $0.kind.rawValue == "mission" }.map { ($0.id, $0.parent) },
            uniquingKeysWith: { first, _ in first }
        )
        var ids: Set<String> = []
        for tab in overview.tabs where (tabParents[tab.id] ?? tab.project) == project {
            ids.formUnion(tab.panes.sessionIDs.filter { overview.sessions[$0]?.kind.effective == .shell })
            ids.formUnion(tab.shells)
        }
        for mission in overview.missions where (missionParents[mission.id] ?? mission.project) == project {
            ids.formUnion(mission.shells)
        }
        return ids
    }
    func deleteProject(_ id: String, force: Bool) async -> DeleteProjectOutcome {
        guard canDeleteProject, actingOnSidebar.insert(id).inserted else { return .ignored }
        let trackedShells = projectShellIDs(for: id)
        defer { actingOnSidebar.remove(id) }
        sidebarErrorState = nil; failedMove = nil
        let token = epoch, generation = connectionGeneration
        do {
            let result = try await connection.request {
                .deleteProject(.init(id: $0, project: id, force: force))
            }.decode(Companion.DeleteProjectResult.self)
            guard token == epoch, generation == connectionGeneration, state == .connected else { return .ignored }
            projectPaths.removeValue(forKey: id)
            for sessionID in result.archivedSessions {
                resumingChats.remove(sessionID)
                markTerminalPermanentlyClosed(sessionID)
            }
            if overview?.projects.contains(where: { $0.id == id }) == false {
                for shellID in trackedShells where overview?.sessions[shellID] == nil {
                    markTerminalPermanentlyClosed(shellID)
                }
            } else if !trackedShells.isEmpty {
                let liveTrackedShells = trackedShells.filter { terminals[$0] != nil }
                if !liveTrackedShells.isEmpty {
                    pendingDeletedProjectShells[id] = liveTrackedShells
                }
            }
            return .deleted(result)
        } catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return .ignored }
            if !force, let failure = error as? ServiceFailure, failure.message.localizedCaseInsensitiveContains("running") {
                do {
                    let value = try await connection.request { .overview(.init(id: $0)) }.decode(Companion.Overview.self)
                    guard token == epoch, generation == connectionGeneration, state == .connected else { return .ignored }
                    applyOverview(value)
                    self.error = nil
                    return .needsForce
                } catch {
                    guard token == epoch, generation == connectionGeneration, state == .connected else { return .ignored }
                    let refreshMessage = (error as? ServiceFailure)?.message ?? error.localizedDescription
                    let state = SidebarError.deleteRefreshFailed(failureMessage: failure.message, refreshMessage: refreshMessage)
                    sidebarErrorState = state
                    return .refreshFailed(state.localizedMessage)
                }
            }
            let message = (error as? ServiceFailure)?.message ?? error.localizedDescription
            sidebarErrorState = .raw(message)
            return .failed(message)
        }
    }
    func refreshOverviewAfterDeleteFailure() async -> Bool {
        guard state == .connected else { return false }
        let token = epoch, generation = connectionGeneration
        sidebarErrorState = nil; failedMove = nil
        do {
            let value = try await connection.request { .overview(.init(id: $0)) }.decode(Companion.Overview.self)
            guard token == epoch, generation == connectionGeneration, state == .connected else { return false }
            applyOverview(value)
            self.error = nil
            return true
        } catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return false }
            let refreshMessage = (error as? ServiceFailure)?.message ?? error.localizedDescription
            sidebarErrorState = .refreshCountsFailed(refreshMessage: refreshMessage)
            return false
        }
    }
    // The overview has no project folders, and the Active view's place line and Team views need catalog data.
    // The welcome can arrive either side of the connected state, so both call this and each connection fetches once.
    private func loadProjectPaths() {
        guard state == .connected, features.contains("catalog"), !catalogRequested else { return }
        catalogRequested = true
        startCatalogBackgroundFetch()
    }
    private func startCatalogBackgroundFetch() {
        if let active = catalogFetchTask, active.epoch == epoch, active.generation == connectionGeneration {
            return
        }
        let token = epoch, generation = connectionGeneration
        isLoadingCatalog = true
        catalogError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.catalogFetchTask?.epoch == token, self.catalogFetchTask?.generation == generation {
                    self.catalogFetchTask = nil
                    self.isLoadingCatalog = false
                }
            }
            do {
                _ = try await self.loadCatalog()
            } catch {
                guard token == self.epoch, generation == self.connectionGeneration, self.state == .connected else { return }
                self.catalogError = (error as? ServiceFailure)?.message ?? error.localizedDescription
            }
        }
        catalogFetchTask = (token, generation, task)
    }
    func start(_ draft: NewSessionDraft, grid: TerminalGrid) async throws -> AppDestination {
        guard state == .connected, draft.kind.isSupported(by: features), !starting else { throw ServiceFailure(code: "failed", message: AppLocale.string("This computer cannot start this session right now.")) }
        starting = true
        defer { starting = false }
        let token = epoch, generation = connectionGeneration
        let result = try await connection.request { draft.request(id: $0, columns: grid.columns, rows: grid.rows) }
        let host = HostID(rawValue: computer.id)
        if draft.kind == .mission {
            guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
            let missionID = try result.decode(Companion.MissionResult.self).mission
            beginMissionStartingTransitions(for: missionID)
            return .mission(.init(host: host, local: missionID))
        }
        let session = try result.decode(Companion.SessionResult.self).session
        if token == epoch, generation == connectionGeneration, state == .connected {
            beginStartingTransition(for: session, overlay: draft.kind == .terminal ? .terminal : .chat, baselineSeq: 0)
        }
        let placement = SessionPlacement(session: session, project: draft.project.isEmpty ? nil : draft.project)
        do {
            guard token == epoch, generation == connectionGeneration else { throw RouteFailure(state: state) }
            return try await place(placement)
        } catch { throw SessionPlacementFailure(placement: placement, message: (error as? ServiceFailure)?.message ?? error.localizedDescription) }
    }
    func paneGrid(for session: String) -> TerminalGrid {
        terminals[session].map { TerminalGrid(columns: $0.desiredColumns, rows: $0.desiredRows) } ?? TerminalGrid(columns: 80, rows: 24)
    }
    private func lockSidebarTargets(_ ids: String?...) -> [String]? {
        var acquired: [String] = []
        for id in ids.compactMap({ $0 }) where !acquired.contains(id) {
            guard actingOnSidebar.insert(id).inserted else {
                for locked in acquired { actingOnSidebar.remove(locked) }
                return nil
            }
            acquired.append(id)
        }
        return acquired
    }
    private func unlockSidebarTargets(_ ids: [String]) {
        for id in ids { actingOnSidebar.remove(id) }
    }
    func startInSplit(_ draft: NewSessionDraft, grid: TerminalGrid, tab: Companion.Tab, beside: String) async throws -> AppDestination {
        let liveTab = overview?.tabs.first { $0.id == tab.id } ?? tab
        guard state == .connected, draft.kind != .mission, draft.kind.isSupported(by: features), canAddPane(to: liveTab), !starting,
              actingOnSidebar.insert(tab.id).inserted else {
            throw ServiceFailure(code: "failed", message: AppLocale.string("This computer cannot add a pane right now."))
        }
        starting = true
        defer { starting = false; actingOnSidebar.remove(tab.id) }
        let token = epoch, generation = connectionGeneration
        return try await placeSession(
            using: token,
            generation: generation,
            overlay: draft.kind == .terminal ? .terminal : .chat,
            makePlacement: { SessionPlacement(session: $0, tab: liveTab, beside: beside) }
        ) {
            draft.request(id: $0, columns: grid.columns, rows: grid.rows)
        }
    }
    func startShellInSplit(tab: Companion.Tab, beside: String, fallbackGrid: TerminalGrid? = nil) async throws -> AppDestination {
        let initialTab = overview?.tabs.first { $0.id == tab.id } ?? tab
        guard state == .connected, features.contains("startShell"), canAddPane(to: initialTab), !starting,
              actingOnSidebar.insert(tab.id).inserted else {
            throw ServiceFailure(code: "failed", message: AppLocale.string("This computer cannot start a terminal right now."))
        }
        starting = true
        defer { starting = false; actingOnSidebar.remove(tab.id) }
        let activeCwd = overview?.sessions[beside]?.cwd
        var projectPath = initialTab.project.flatMap { projectPaths[$0] }
        if (activeCwd == nil || activeCwd?.isEmpty == true) && (projectPath == nil || projectPath?.isEmpty == true),
           let project = initialTab.project, features.contains("catalog") {
            if let catalog = try? await loadCatalog() {
                projectPaths = Dictionary(catalog.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
                projectPath = projectPaths[project]
            }
        }
        let liveTab = overview?.tabs.first { $0.id == tab.id } ?? tab
        guard state == .connected, features.contains("startShell"), features.contains("layout"),
              liveTab.shells.isEmpty, pendingTabCleanups[liveTab.id] == nil else {
            throw ServiceFailure(code: "failed", message: AppLocale.string("This computer cannot start a terminal right now."))
        }
        let folder = (activeCwd?.isEmpty == false ? activeCwd : nil) ?? projectPath ?? ""
        let grid = terminals[beside].map { TerminalGrid(columns: $0.desiredColumns, rows: $0.desiredRows) } ?? fallbackGrid ?? TerminalGrid(columns: 80, rows: 24)
        let draft = NewSessionDraft(kind: .terminal, project: liveTab.project ?? "", folder: folder)
        let token = epoch, generation = connectionGeneration
        return try await placeSession(
            using: token,
            generation: generation,
            overlay: .terminal,
            makePlacement: { SessionPlacement(session: $0, tab: liveTab, beside: beside) }
        ) {
            draft.request(id: $0, columns: grid.columns, rows: grid.rows)
        }
    }
    private func placeSession(
        using token: Int,
        generation: Int,
        overlay: StartingSessionOverlay,
        makePlacement: (String) -> SessionPlacement,
        start: @Sendable (UInt64) -> Companion.ClientMessage
    ) async throws -> AppDestination {
        let result = try await connection.request(start)
        let session = try result.decode(Companion.SessionResult.self).session
        if token == epoch, generation == connectionGeneration, state == .connected {
            beginStartingTransition(for: session, overlay: overlay, baselineSeq: 0)
        }
        let placement = makePlacement(session)
        do {
            guard token == epoch, generation == connectionGeneration else { throw RouteFailure(state: state) }
            return try await place(placement)
        } catch { throw SessionPlacementFailure(placement: placement, message: (error as? ServiceFailure)?.message ?? error.localizedDescription) }
    }
    func addExistingSession(_ session: String, to tab: Companion.Tab, beside: String) async -> Bool {
        let targetTab = overview?.tabs.first { $0.id == tab.id } ?? tab
        guard state == .connected, canAddPane(to: targetTab), existingPaneCandidates(for: targetTab).contains(session),
              let locks = lockSidebarTargets(targetTab.id, session, paneTab(session)?.id) else { return false }
        defer { unlockSidebarTargets(locks) }
        sidebarErrorState = nil; failedMove = nil
        let token = epoch, generation = connectionGeneration
        let placement = SessionPlacement(session: session, tab: targetTab, beside: beside)
        do {
            _ = try await place(placement)
            return true
        } catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return false }
            let message = (error as? ServiceFailure)?.message ?? error.localizedDescription
            sidebarErrorState = .raw(message); failedMove = (targetTab.id, message)
            return false
        }
    }
    func moveToOwnTab(_ session: String, from tab: Companion.Tab) async -> Bool {
        let sourceTab = overview?.tabs.first { $0.id == tab.id } ?? tab
        guard state == .connected, canMoveToOwnTab(session, in: sourceTab),
              let pruned = sourceTab.panes.pruningEmptySlots(andRemoving: session),
              let locks = lockSidebarTargets(sourceTab.id, session) else { return false }
        defer { unlockSidebarTargets(locks) }
        sidebarErrorState = nil; failedMove = nil
        let token = epoch, generation = connectionGeneration
        let newTabID = SessionPlacement.newID(), newPaneID = SessionPlacement.newID()
        do {
            _ = try await connection.request {
                .layout(.init(id: $0, target: .init(kind: .tab, id: newTabID), project: sourceTab.project, name: "", panes: .leaf(newPaneID, session), shells: []))
            }
        } catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return false }
            let message = (error as? ServiceFailure)?.message ?? error.localizedDescription
            sidebarErrorState = .raw(message); failedMove = (sourceTab.id, message)
            return false
        }
        let cleanup = PendingTabCleanup(tabID: sourceTab.id, project: sourceTab.project, name: sourceTab.name, panes: pruned, removedSession: session)
        pendingTabCleanups[sourceTab.id] = cleanup
        guard token == epoch else { return false }
        guard generation == connectionGeneration, state == .connected else {
            failedMove = (sourceTab.id, RouteFailure(state: state).localizedDescription)
            return false
        }
        return await sendSourceCleanup(for: cleanup, token: token, generation: generation)
    }
    func retryTabCleanup(tab id: String) async -> Bool {
        guard state == .connected, features.contains("layout"),
              let cleanup = pendingTabCleanups[id],
              actingOnSidebar.insert(id).inserted else { return false }
        defer { actingOnSidebar.remove(id) }
        sidebarErrorState = nil
        if failedMove?.target == id { failedMove = nil }
        let token = epoch, generation = connectionGeneration
        if let overview {
            guard let liveTab = overview.tabs.first(where: { $0.id == id }) else {
                pendingTabCleanups.removeValue(forKey: id)
                return true
            }
            guard liveTab.panes.hasEmptySlot || liveTab.panes.sessionIDs.contains(cleanup.removedSession) else {
                pendingTabCleanups.removeValue(forKey: id)
                return true
            }
            guard let pruned = liveTab.panes.pruningEmptySlots(andRemoving: cleanup.removedSession) else {
                pendingTabCleanups.removeValue(forKey: id)
                return true
            }
            let liveCleanup = PendingTabCleanup(tabID: id, project: liveTab.project, name: liveTab.name, panes: pruned, removedSession: cleanup.removedSession)
            pendingTabCleanups[id] = liveCleanup
            return await sendSourceCleanup(for: liveCleanup, token: token, generation: generation)
        }
        return await sendSourceCleanup(for: cleanup, token: token, generation: generation)
    }
    private func sendSourceCleanup(for cleanup: PendingTabCleanup, token: Int, generation: Int) async -> Bool {
        do {
            _ = try await connection.request {
                .layout(.init(id: $0, target: .init(kind: .tab, id: cleanup.tabID), project: cleanup.project, name: cleanup.name, panes: cleanup.panes.actionPane(), shells: []))
            }
            pendingTabCleanups.removeValue(forKey: cleanup.tabID)
            if failedMove?.target == cleanup.tabID { failedMove = nil }
            return token == epoch && generation == connectionGeneration && state == .connected
        } catch {
            guard token == epoch else { return false }
            let message = (error as? ServiceFailure)?.message ?? error.localizedDescription
            failedMove = (cleanup.tabID, message)
            if state == .connected && generation == connectionGeneration { sidebarErrorState = .raw(message) }
            return false
        }
    }
    func retryPlacement(_ placement: SessionPlacement) async throws -> AppDestination {
        if case .split = placement.kind {
            guard !starting, actingOnSidebar.insert(placement.tab).inserted else {
                throw SessionPlacementFailure(placement: placement, message: AppLocale.string("This computer cannot change this tab’s panes right now."))
            }
        } else {
            guard !starting else { throw ServiceFailure(code: "failed", message: AppLocale.string("This computer is already starting work.")) }
        }
        starting = true
        defer {
            starting = false
            if case .split = placement.kind { actingOnSidebar.remove(placement.tab) }
        }
        do { return try await place(placement) }
        catch { throw SessionPlacementFailure(placement: placement, message: (error as? ServiceFailure)?.message ?? error.localizedDescription) }
    }
    private func place(_ placement: SessionPlacement) async throws -> AppDestination {
        guard state == .connected, features.contains("layout") else { throw ServiceFailure(code: "unknownRequest", message: AppLocale.string("This computer cannot place the session right now.")) }
        let token = epoch, generation = connectionGeneration
        let activePlacement: SessionPlacement
        switch placement.kind {
        case .newTab:
            activePlacement = placement
        case .split(let beside):
            guard let liveTab = overview?.tabs.first(where: { $0.id == placement.tab }) else {
                throw ServiceFailure(code: "notFound", message: AppLocale.string("The tab no longer exists."))
            }
            if liveTab.panes.sessionIDs.contains(placement.session) {
                return .terminal(.init(host: HostID(rawValue: computer.id), local: placement.session))
            }
            guard pendingTabCleanups[liveTab.id] == nil else {
                throw ServiceFailure(code: "failed", message: AppLocale.string("Finish cleaning up the empty split slot before changing this tab's panes."))
            }
            activePlacement = SessionPlacement(session: placement.session, tab: liveTab, beside: beside)
        }
        _ = try await connection.request { activePlacement.request($0) }
        guard token == epoch, generation == connectionGeneration, state == .connected else { throw RouteFailure(state: state) }
        return .terminal(.init(host: HostID(rawValue: computer.id), local: placement.session))
    }
    func renameAlertTitle(for session: String, in tab: Companion.Tab?) -> String {
        let resolvedTab = tab ?? paneTab(session)
        if let resolvedTab, renamesTab(for: resolvedTab) { return AppLocale.string("Rename tab") }
        return overview?.sessions[session]?.kind.effective == .shell ? AppLocale.string("Rename terminal") : AppLocale.string("Rename chat")
    }
    func performRename(session: String, in tab: Companion.Tab?, name: String) async {
        let resolvedTab = tab ?? paneTab(session)
        if let resolvedTab, renamesTab(for: resolvedTab) {
            await actOnTab(.rename, tab: resolvedTab.id, name: name)
        } else if overview?.sessions[session]?.kind.effective == .shell {
            await actOnShell(.rename, session: session, name: name)
        } else {
            _ = await actOnChat(.rename, session: session, name: name)
        }
    }
    enum TabAction: String { case rename, pin }
    func actOnTab(_ action: TabAction, tab id: String, name: String = "") async {
        guard state == .connected, features.contains(action.rawValue),
              let tab = overview?.tabs.first(where: { $0.id == id }), actingOnSidebar.insert(id).inserted else { return }
        defer { actingOnSidebar.remove(id) }
        sidebarErrorState = nil; failedMove = nil
        let token = epoch, generation = connectionGeneration, target = Companion.ActionTarget(kind: .tab, id: id)
        do {
            _ = try await connection.request { requestID in
                switch action {
                case .rename: .rename(.init(id: requestID, target: target, name: name))
                case .pin: .pin(.init(id: requestID, target: target, pinned: !tab.pinned))
                }
            }
        } catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return }
            sidebarErrorState = .raw((error as? ServiceFailure)?.message ?? error.localizedDescription)
        }
    }
    func move(_ target: Companion.ActionTarget, project: String?) async {
        guard state == .connected, features.contains("move"), actingOnSidebar.insert(target.id).inserted else { return }
        defer { actingOnSidebar.remove(target.id) }
        sidebarErrorState = nil; failedMove = nil
        let order = moveOrder(for: target, project: project), token = epoch, generation = connectionGeneration
        do { _ = try await connection.request { .move(.init(id: $0, target: target, project: project, order: order)) } }
        catch {
            guard token == epoch, generation == connectionGeneration, state == .connected else { return }
            let message = (error as? ServiceFailure)?.message ?? error.localizedDescription
            sidebarErrorState = .raw(message); failedMove = (target.id, message)
        }
    }
    func probe() async {
        guard isRunning else { return }
        await connection.probe()
    }
    func probeActiveRoute(_ route: RouteKind, timeout: Double = 6) async -> DirectProbeResult? {
        guard isRunning else { return nil }
        return await connection.probeActiveRoute(route, timeout: timeout)
    }
    func beginStartingTransition(
        for session: String,
        overlay: StartingSessionOverlay,
        startedAt: ContinuousClock.Instant = .now,
        baselineSeq: UInt64? = nil
    ) {
        guard state == .connected, !isArchivingSession(session), !resumingChats.contains(session), !isTerminalClosed(session), !sessionStopped(session) else { return }
        nextStartingTransitionGeneration &+= 1
        let generation = nextStartingTransitionGeneration
        let baseline = baselineSeq ?? terminals[session]?.outputActivity.lastSeq ?? 0
        terminals[session]?.setTracksStartupActivity(true)
        startingTransitions[session] = StartingTransition(
            overlay: overlay,
            startedAt: startedAt,
            baselineSeq: baseline,
            generation: generation
        )
        startingTransitionTasks[session]?.cancel()
        startingTransitionTasks[session] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: StartingTransitionPolicy.pollInterval)
                guard !Task.isCancelled, let self else { return }
                guard let current = self.startingTransitions[session], current.generation == generation else { return }
                self.evaluateStartingTransition(for: session)
                if self.startingTransitions[session]?.generation != generation { return }
            }
        }
    }

    func beginMissionStartingTransitions(for missionID: String, startedAt: ContinuousClock.Instant = .now) {
        guard state == .connected, !archivingMissions.contains(missionID) else { return }
        if let mission = mission(missionID), !mission.members.isEmpty {
            pendingStartingMissions.removeValue(forKey: missionID)
            for member in mission.members where startingTransitions[member.session] == nil {
                beginStartingTransition(for: member.session, overlay: .chat, startedAt: startedAt, baselineSeq: 0)
            }
        } else {
            pendingStartingMissions[missionID] = startedAt
        }
    }

    func evaluateStartingTransition(for session: String, now: ContinuousClock.Instant = .now) {
        guard let transition = startingTransitions[session] else { return }
        if state != .connected || isArchivingSession(session) || resumingChats.contains(session) || isTerminalClosed(session) || sessionStopped(session) {
            clearStartingTransition(for: session)
            return
        }
        let elapsed = now > transition.startedAt ? transition.startedAt.duration(to: now) : .zero
        let activity = terminals[session]?.outputActivity
        if StartingTransitionPolicy.evaluateSettle(
            baselineSeq: transition.baselineSeq,
            elapsed: elapsed,
            activity: activity,
            now: now
        ) {
            clearStartingTransition(for: session)
        }
    }

    func clearStartingTransition(for session: String) {
        startingTransitions.removeValue(forKey: session)
        startingTransitionTasks.removeValue(forKey: session)?.cancel()
        terminals[session]?.setTracksStartupActivity(false)
    }

    private func clearAllStartingTransitions() {
        for task in startingTransitionTasks.values { task.cancel() }
        startingTransitionTasks = [:]
        startingTransitions = [:]
        pendingStartingMissions = [:]
        for terminal in terminals.values { terminal.setTracksStartupActivity(false) }
    }

    private func reconcileStartingTransitions(with value: Companion.Overview, previousSessionIDs: Set<String>) {
        let now = ContinuousClock.now
        for (missionID, startedAt) in Array(pendingStartingMissions) {
            let elapsed = now > startedAt ? startedAt.duration(to: now) : .zero
            if archivingMissions.contains(missionID) || elapsed >= StartingTransitionPolicy.hardTimeout {
                pendingStartingMissions.removeValue(forKey: missionID)
                continue
            }
            if let mission = value.missions.first(where: { $0.id == missionID }), !mission.members.isEmpty {
                pendingStartingMissions.removeValue(forKey: missionID)
                for member in mission.members where startingTransitions[member.session] == nil {
                    beginStartingTransition(for: member.session, overlay: .chat, startedAt: startedAt, baselineSeq: 0)
                }
            }
        }
        for sessionID in Array(startingTransitions.keys) {
            if (previousSessionIDs.contains(sessionID) && value.sessions[sessionID] == nil)
                || isArchivingSession(sessionID)
                || resumingChats.contains(sessionID)
                || sessionStopped(sessionID) {
                clearStartingTransition(for: sessionID)
            }
        }
    }

    @discardableResult
    func beginStop(
        releaseState: Bool = false,
        preserveTerminalError: Bool = false,
        forceConnectionStop: Bool = true,
        cleanClose: Bool = false
    ) -> Task<Void, Never> {
        epoch += 1
        pairingEpoch = nil
        pairedEpoch = nil
        pairingSeed = nil
        cancelRecovery()
        cancelOverviewRetry()
        if !(preserveTerminalError && state.isTerminalError) {
            state = .disconnected
        }
        activeRoute = nil; latencyMs = nil; photoGeneration = nil; features = []; firstOverviewPending = false; overviewCurrent = false; ackedViewedEpochs = [:]; catalogRequested = false; catalogFetchTask?.task.cancel(); catalogFetchTask = nil; isLoadingCatalog = false; catalogError = nil; resumingChats = []; archivingChats = []; archivingMissions = []; pendingDeletedProjectShells = [:]; homeFolder = nil; homeTask?.task.cancel(); homeTask = nil; folderAliases = [:]; checkedAliasKeys = []
        clearAllStartingTransitions()
        let attached = cleanClose ? [] : terminals.values.filter(\.isAttached).map(\.id)
        for terminal in terminals.values { terminal.suspend(preservingTerminalError: preserveTerminalError) }
        if releaseState { releaseCachedState() }
        let previousRun = runTask
        let hadTransport = transportStarted
        runTask = nil
        transportStarted = false
        if !hadTransport {
            previousRun?.cancel()
            if previousRun != nil || !forceConnectionStop {
                return stopTask ?? Task {}
            }
        }
        let previousStop = stopTask
        stopToken += 1
        let token = stopToken
        let connection = connection
        let task = Task { [weak self] in
            await previousStop?.value
            await connection.stop(detaching: attached, cleanClose: cleanClose)
            previousRun?.cancel()
            await previousRun?.value
            if let self, self.stopToken == token {
                self.stopTask = nil
            }
        }
        stopTask = task
        return task
    }

    func suspendTerminalsForBackground() {
        for terminal in terminals.values {
            terminal.suspend(preservingTerminalError: true)
        }
    }

    func stop(releaseState: Bool = false, preserveTerminalError: Bool = false, cleanClose: Bool = false) async {
        await beginStop(
            releaseState: releaseState,
            preserveTerminalError: preserveTerminalError,
            forceConnectionStop: true,
            cleanClose: cleanClose
        ).value
    }

    func waitForStop() async {
        await stopTask?.value
    }

    func retire() {
        if isRunning {
            beginStop(releaseState: true, preserveTerminalError: true, forceConnectionStop: false)
            return
        }
        let resetState = !state.isTerminalError && state != .disconnected
        guard hasCachedState || resetState || activeRoute != nil || latencyMs != nil || !features.isEmpty || firstOverviewPending || recoveryTask != nil || overviewRetryTask != nil else { return }
        epoch += 1
        pairingEpoch = nil
        pairedEpoch = nil
        pairingSeed = nil
        cancelRecovery()
        cancelOverviewRetry()
        ackedViewedEpochs = [:]
        if hasCachedState { releaseCachedState() }
        if resetState { state = .disconnected }
        activeRoute = nil
        latencyMs = nil
        features = []
        firstOverviewPending = false
    }
}
