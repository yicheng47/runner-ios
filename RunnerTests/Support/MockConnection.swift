import Foundation
import Testing
@testable import Runner

/// The connection the suites give the real stores. By default it behaves like a host: requests change its overview and
/// it pushes the result. `scripted` records requests and answers with canned replies, so a test decides what gets pushed.
/// `connects: false` leaves the connection state to the test. Like a real host, a simulated attach holds its reply until the
/// snapshot is applied, so a test without a renderer credits it with `appliedOutput(through:)` and can't await `drainCommands()`.
actor MockConnection: CompanionConnection {
    static let actionFeatures = ["close", "stop", "markViewed", "resume", "restart", "fork", "rename", "archive", "pin", "stopMission", "resumeMission", "linkMission", "unlinkMission", "dismissQuestion", "reopenQuestion", "catalog", "crew", "role", "startChat", "startMission", "startShell", "layout", "move", "createProject", "deleteProject", "folders"]
    static let features = ["post", "answer", "takeControl", "viewport"] + actionFeatures
    static let pairingSecret = "AQIDBAUGBwgJCgsMDQ4PEA"
    static let expiredSecret = "AAAAAAAAAAAAAAAAAAAAAA"
    static let wrongSecret = "BBBBBBBBBBBBBBBBBBBBBB"
    static let pairingPin = "123456"
    static let lockedPin = "000000"
    static let noPinCode = "999999"

    private(set) var lastPairMode: PairMode?
    private(set) var policyChanges = 0
    private(set) var probes = 0
    private var probeGate: AsyncGate?
    func holdProbes(until gate: AsyncGate) { probeGate = gate }
    func probe() async {
        probes += 1
        if let probeGate { _ = await probeGate.wait(timeout: .seconds(2)) }
    }
    private(set) var activeRouteProbeCalls = 0
    private var activeRouteProbeHandler: (@Sendable (RouteKind, Double) async -> DirectProbeResult?)?
    func setActiveRouteProbeHandler(_ handler: (@Sendable (RouteKind, Double) async -> DirectProbeResult?)?) {
        activeRouteProbeHandler = handler
    }
    func probeActiveRoute(_ route: RouteKind, timeout: Double) async -> DirectProbeResult? {
        activeRouteProbeCalls += 1
        return await activeRouteProbeHandler?(route, timeout)
    }
    func notifyPolicyChanged() async { policyChanges += 1 }

    private(set) var messages: [Companion.ClientMessage] = []
    private(set) var overview: Companion.Overview
    private(set) var held: CheckedContinuation<JSONValue, Error>?
    private let features: [String], scripted: Bool, connects: Bool
    private var catalog: Companion.Catalog
    private var crewDetails: [String: Companion.CrewDetail] = [:]
    private var roleDetails: [String: Companion.RoleDetail] = [:]
    private var folderPages: [String: Companion.FolderPage]
    private var canonicalFolders: [String: String] = [:]
    private var folderRequestDelay: Duration?
    private var activeFolderRequests = 0
    private(set) var maxConcurrentFolderRequests = 0
    private var homeDirectory = "/Users/demo"
    private var missingPaths: Set<String> = []
    private var deferCreateOverviewPush = false
    private var onBeforeDeleteProject: (@Sendable (inout Companion.Overview) -> Void)?
    private var overviewFailures: [ServiceFailure] = []
    private var feeds: [String: Companion.FeedPage]
    private var dismissedAsks: [String: [String: Companion.Ask]] = [:]
    private var transcripts: [String: Data]
    private var failure: ServiceFailure?
    private var holding: String?
    private var layoutFailures: Int
    private var layoutAttempts = 0
    private var failedLayoutAttempts: Set<Int> = []
    private var holdAttempt: (name: String, attempt: Int, seen: Int)?
    private var missionStopFailures: Int
    private(set) var deliver: (@Sendable (HostEvent) async -> Void)?
    private var lifetime: CheckedContinuation<Void, Never>?
    private var stopped = false
    private var generation = 0
    private var receipts: [UUID: AppliedMessage] = [:]
    private var unplacedSessions: [String: Companion.Session] = [:]
    private var sequence: UInt64 = 0
    private var terminalSequence: [String: UInt64] = [:]
    private var nextID: UInt64 = 1
    private var followed: Set<String> = []
    private var attached: Set<String> = []
    private var sizes: [String: (UInt16, UInt16)] = [:]
    private var controllers: [String: Companion.Controller] = [:]

    init(overview: Companion.Overview = MockData.empty, feeds: [String: Companion.FeedPage] = [:], transcripts: [String: Data] = [:], features: [String] = MockConnection.features, scripted: Bool = false, connects: Bool = true, failure: ServiceFailure? = nil, layoutFailures: Int = 0, missionStopFailures: Int = 0) {
        self.overview = overview; self.feeds = feeds; self.transcripts = transcripts; self.features = features
        self.scripted = scripted; self.connects = connects; self.failure = failure
        self.layoutFailures = layoutFailures; self.missionStopFailures = missionStopFailures
        let initialCatalog = Self.makeCatalog(overview)
        catalog = initialCatalog
        folderPages = Self.makeFolderPages(initialCatalog)
    }

    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        generation += 1
        let token = generation
        stopped = false
        self.deliver = deliver
        lastPairMode = secret?.mode
        if connects {
            if let secret {
                switch secret.mode {
                case .link:
                    if secret.value != Self.pairingSecret {
                        await deliver(.state(secret.value == Self.expiredSecret ? .noPin : .wrongPin))
                        return
                    }
                case .pin:
                    if secret.value == Self.lockedPin {
                        await deliver(.state(.pinLocked))
                        return
                    }
                    if secret.value == Self.noPinCode {
                        await deliver(.state(.noPin))
                        return
                    }
                    if secret.value != Self.pairingPin {
                        await deliver(.state(.wrongPin))
                        return
                    }
                }
            }
            let welcome = Companion.Welcome(version: 1, name: "", runnerVersion: "0.18.0", platform: "macos", features: features)
            if secret != nil {
                let key = MockData.publicKey(for: HostID(rawValue: fingerprint)) ?? Data(0..<32)
                await deliver(.paired(PairedComputer(privateKey: pairing?.privateKey ?? Data(repeating: 1, count: 32), publicKey: key, name: "", pairedAt: pairing?.pairedAt ?? Date()), welcome))
                guard !stopped, token == generation else { return }
            }
            await deliver(.state(.connected))
            await push(.welcome(welcome), generation: token)
        }
        guard !stopped, token == generation else { return }
        await withCheckedContinuation { lifetime = $0 }
    }
    private var stopGate: AsyncGate?
    func holdStop(until gate: AsyncGate) { stopGate = gate }
    func stop(detaching: [String]) async {
        generation += 1; stopped = true; deliver = nil; attached = []; followed = []; controllers = [:]
        release(failure: .init(code: "failed", message: "Disconnected"))
        lifetime?.resume(); lifetime = nil
        let pending = receipts.values; receipts = [:]
        for receipt in pending { await receipt.applied() }
        if let stopGate { _ = await stopGate.wait(timeout: .seconds(5)) }
    }

    var hasClient: Bool { deliver != nil }
    func state(_ value: ConnectionState) async { await deliver?(.state(value)) }
    func event(_ value: HostEvent) async { await deliver?(value) }
    func push(_ message: Companion.HostMessage) async { await push(message, generation: generation) }
    func status(_ id: String, _ status: Companion.Status, reason: Companion.NeedsYouReason? = nil, unread: Bool = false, errorAcknowledged: Bool? = nil) async {
        overview.sessions[id]?.status = WireValue(status)
        overview.sessions[id]?.reason = reason.map(WireValue.init)
        overview.sessions[id]?.unread = unread
        overview.sessions[id]?.errorAcknowledged = errorAcknowledged
        await push(.status(.init(session: id, status: WireValue(status), reason: reason.map(WireValue.init), unread: unread, errorAcknowledged: errorAcknowledged)))
    }
    func update(_ change: @Sendable (inout Companion.Overview) -> Void) async {
        change(&overview)
        await push(.overview(overview))
    }
    func setFailure(_ value: ServiceFailure?) { failure = value }
    func setFeed(_ mission: String, _ page: Companion.FeedPage) { feeds[mission] = page }
    func setTranscript(_ session: String, _ data: Data) { transcripts[session] = data }
    func setCatalog(_ value: Companion.Catalog) {
        catalog = value
        folderPages = Self.makeFolderPages(value, home: homeDirectory)
    }
    func setCrewDetail(_ detail: Companion.CrewDetail) {
        crewDetails[detail.id] = detail
    }
    func setRoleDetail(_ detail: Companion.RoleDetail) {
        roleDetails[detail.id] = detail
    }
    func setHomeDirectory(_ path: String, folderPages pages: [String: Companion.FolderPage] = [:]) {
        homeDirectory = path
        if folderPages[path] == nil {
            folderPages[path] = pages[path] ?? .init(path: path, parent: nil, folders: [])
        }
        for (key, page) in pages {
            folderPages[key] = page
        }
    }
    func setCanonicalFolders(_ value: [String: String]) { canonicalFolders = value }
    func setFolderRequestDelay(_ value: Duration?) { folderRequestDelay = value }
    func setMissingPaths(_ value: Set<String>) { missingPaths = value }
    func setDeferCreateOverviewPush(_ value: Bool) { deferCreateOverviewPush = value }
    func beforeNextDelete(_ change: @escaping @Sendable (inout Companion.Overview) -> Void) { onBeforeDeleteProject = change }
    func failNextOverview(_ value: ServiceFailure) { overviewFailures.append(value) }
    func failNextOverviews(_ count: Int, with value: ServiceFailure) {
        overviewFailures.append(contentsOf: Array(repeating: value, count: max(0, count)))
    }
    func clearOverviewFailures() { overviewFailures.removeAll() }
    func failNextLayout() { layoutFailures = 1 }
    func failLayoutAttempt(_ attempt: Int) { failedLayoutAttempts.insert(attempt) }
    func hold(_ name: String, onAttempt attempt: Int = 1) { holding = name; holdAttempt = (name, attempt, 0) }
    func release(failure: ServiceFailure? = nil) {
        if let failure { held?.resume(throwing: failure) } else { held?.resume(returning: .null) }
        held = nil; holding = nil
    }

    func submit(on generation: UInt64, _ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> Task<JSONValue, Error> {
        guard !stopped, generation == 0 else { throw RouteFailure(state: .disconnected) }
        let message = make(nextID); nextID += 1
        messages.append(message)
        return Task {
            if case .uploadStart(let start) = message {
                if message.requestName == holding { _ = try await reply(to: message) }
                return try value(Companion.UploadStartResult(uploadId: "photo-\(start.id)", chunkSize: 65_536))
            }
            if case .terminalPasteUploads(let request) = message {
                if message.requestName == holding { _ = try await reply(to: message) }
                return try value(Companion.TerminalPasteUploadsResult(count: UInt32(request.uploads.count)))
            }
            return try await reply(to: message)
        }
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        let message = make(nextID); nextID += 1
        messages.append(message)
        return try await scripted ? reply(to: message) : simulate(message)
    }

    private func reply(to message: Companion.ClientMessage) async throws -> JSONValue {
        if case .overview = message {
            if !overviewFailures.isEmpty {
                throw overviewFailures.removeFirst()
            }
            return try value(overview)
        }
        if message.requestName == holding { return try await withCheckedThrowingContinuation { held = $0 } }
        if let failure { throw failure }
        switch message {
        case .layout where layoutFailures > 0:
            layoutFailures -= 1
            throw ServiceFailure(code: "failed", message: "Placement failed")
        case .resume(let request): return .object(["session": .string(request.session)])
        case .restart: throw ServiceFailure(code: "failed", message: "Only mission slots can be restarted.")
        case .fork: return .object(["session": .string("forked")])
        case .resumeMission(let request):
            return try value(Companion.ResumeMissionResult(mission: request.mission, sessions: overview.missions.first { $0.id == request.mission }?.members.map(\.session) ?? []))
        case .startChat, .startShell: return .object(["session": .string("not-in-overview-yet")])
        case .startMission: return .object(["mission": .string("not-in-overview-yet")])
        case .createProject: return try value(Companion.ProjectResult(project: "not-in-overview-yet"))
        case .deleteProject: return try value(Companion.DeleteProjectResult(archivedMissions: [], archivedSessions: []))
        case .crew(let request): return try value(resolveCrewDetail(request.crew))
        case .role(let request): return try value(resolveRoleDetail(request.role))
        case .feed(let request) where feeds[request.mission] != nil: return try value(feeds[request.mission]!)
        case .folders(let request):
            let key = request.path ?? homeDirectory
            let page = folderPages[key] ?? .init(path: key, parent: "/Users", folders: [])
            return try value(page)
        default: return .null
        }
    }

    private func simulate(_ message: Companion.ClientMessage) async throws -> JSONValue {
        guard deliver != nil, !stopped else { throw RouteFailure(state: .disconnected) }
        if message.requestName == holding, var gate = holdAttempt, gate.name == message.requestName {
            gate.seen += 1
            if gate.seen >= gate.attempt {
                holding = nil; holdAttempt = nil
                _ = try await withCheckedThrowingContinuation { held = $0 }
                guard deliver != nil, !stopped else { throw RouteFailure(state: .disconnected) }
            } else {
                holdAttempt = gate
            }
        }
        if case .overview = message {
            if !overviewFailures.isEmpty {
                throw overviewFailures.removeFirst()
            }
        } else if let failure {
            throw failure
        }
        let token = generation
        switch message {
        case .catalog: return try value(catalog)
        case .crew(let request): return try value(resolveCrewDetail(request.crew))
        case .role(let request): return try value(resolveRoleDetail(request.role))
        case .folders(let request):
            activeFolderRequests += 1
            maxConcurrentFolderRequests = max(maxConcurrentFolderRequests, activeFolderRequests)
            defer { activeFolderRequests -= 1 }
            if let folderRequestDelay {
                try? await Task.sleep(for: folderRequestDelay)
            }
            let path = request.path?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (path == nil || path?.isEmpty == true) ? homeDirectory : path!
            let target = canonicalMockPath(resolved)
            guard let page = folderPages[target] else {
                throw ServiceFailure(code: "notFound", message: "Folder not found: \(resolved)")
            }
            return try value(page)
        case .createProject(let request):
            let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = request.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw ServiceFailure(code: "badRequest", message: "project name is empty") }
            let isAbsolute = path.hasPrefix("/") || path.hasPrefix(#"\\"#)
                || (path.count >= 3 && Array(path)[1] == ":" && (Array(path)[2] == "\\" || Array(path)[2] == "/"))
            guard isAbsolute, !missingPaths.contains(path) else {
                throw ServiceFailure(code: "failed", message: "cwd must be an absolute path to an existing directory")
            }
            let slug = name.lowercased().replacingOccurrences(of: " ", with: "-")
            let id = overview.projects.contains(where: { $0.id == slug }) ? "project-\(overview.projects.count + 1)" : slug
            overview.projects.append(.init(id: id, name: name))
            catalog.projects.append(.init(id: id, name: name, path: path))
            if !deferCreateOverviewPush {
                await pushOverview(generation: token)
            }
            return try value(Companion.ProjectResult(project: id))
        case .deleteProject(let request):
            if let hook = onBeforeDeleteProject {
                onBeforeDeleteProject = nil
                hook(&overview)
            }
            guard overview.projects.contains(where: { $0.id == request.project }) else {
                throw ServiceFailure(code: "notFound", message: "The project no longer exists.")
            }
            let tabParents = Dictionary((overview.sidebar ?? []).filter { $0.kind.rawValue == "tab" }.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })
            let missionParents = Dictionary((overview.sidebar ?? []).filter { $0.kind.rawValue == "mission" }.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })
            let projectTabs = overview.tabs.filter { (tabParents[$0.id] ?? $0.project) == request.project }
            let projectMissions = overview.missions.filter { (missionParents[$0.id] ?? $0.project) == request.project }
            let tabSessionIDs = Set(projectTabs.flatMap { $0.panes.sessionIDs + $0.shells })
            let missionSessionIDs = Set(projectMissions.flatMap { $0.members.map(\.session) + $0.shells })
            let allProjectSessionIDs = tabSessionIDs.union(missionSessionIDs)
            let directSessionIDs = tabSessionIDs.union(Set(projectMissions.flatMap(\.shells)))
            let hasRunningSession = directSessionIDs.contains { id in
                guard let status = overview.sessions[id]?.status.effective else { return false }
                return status != .stopped && status != .error
            }
            let hasRunningMission = projectMissions.contains { $0.state.effective == .running }
            if !request.force && (hasRunningSession || hasRunningMission) {
                throw ServiceFailure(code: "failed", message: "The project has running chats or missions.")
            }
            let archivedMissions = projectMissions.map(\.id)
            let archivedSessions = allProjectSessionIDs.sorted().filter { overview.sessions[$0]?.kind.effective != .shell && overview.sessions[$0] != nil }
            let closedShells = allProjectSessionIDs.sorted().filter { overview.sessions[$0]?.kind.effective == .shell }
            overview.projects.removeAll { $0.id == request.project }
            catalog.projects.removeAll { $0.id == request.project }
            overview.tabs.removeAll { tab in projectTabs.contains { $0.id == tab.id } }
            overview.missions.removeAll { mission in projectMissions.contains { $0.id == mission.id } }
            for session in archivedSessions {
                overview.sessions.removeValue(forKey: session)
                attached.remove(session); controllers.removeValue(forKey: session)
                await push(.closed(.init(session: session, reason: WireValue(.archived))), generation: token)
            }
            for shell in closedShells {
                overview.sessions.removeValue(forKey: shell)
                attached.remove(shell); controllers.removeValue(forKey: shell)
                transcripts.removeValue(forKey: shell); sizes.removeValue(forKey: shell)
                await push(.closed(.init(session: shell, reason: WireValue(.exited))), generation: token)
            }
            await pushOverview(generation: token)
            return try value(Companion.DeleteProjectResult(archivedMissions: archivedMissions, archivedSessions: archivedSessions))
        case .startChat(let request):
            let runtime = request.role.flatMap { role in catalog.roles.first { $0.id == role }?.runtime } ?? request.runtime ?? "claude"
            let session = addSession(kind: .chat, title: "New chat", runtime: runtime, cwd: request.cwd, cols: request.cols, rows: request.rows)
            return try value(Companion.SessionResult(session: session))
        case .startShell(let request):
            let session = addSession(kind: .shell, title: request.cwd ?? "Terminal", runtime: "zsh", cwd: request.cwd, cols: request.cols, rows: request.rows)
            return try value(Companion.SessionResult(session: session))
        case .layout(let request):
            layoutAttempts += 1
            if failedLayoutAttempts.remove(layoutAttempts) != nil {
                throw ServiceFailure(code: "failed", message: "Placement failed")
            }
            if layoutFailures > 0 {
                layoutFailures -= 1
                throw ServiceFailure(code: "failed", message: "Placement failed")
            }
            guard request.target.kind == .tab else { throw ServiceFailure(code: "failed", message: "Only tabs can be placed.") }
            guard request.shells.isEmpty else { throw ServiceFailure(code: "badRequest", message: "Chat tabs have no terminal drawer; add a shell pane instead.") }
            let moved = Set(request.panes.overviewPane.sessionIDs + request.shells)
            for otherIndex in overview.tabs.indices where overview.tabs[otherIndex].id != request.target.id {
                overview.tabs[otherIndex].panes = nulling(overview.tabs[otherIndex].panes, sessions: moved)
                overview.tabs[otherIndex].shells.removeAll { moved.contains($0) }
            }
            let index = overview.tabs.firstIndex { $0.id == request.target.id }
            let tab = Companion.Tab(id: request.target.id, project: request.project, name: request.name, pinned: index.map { overview.tabs[$0].pinned } ?? false, panes: request.panes.overviewPane, shells: request.shells)
            for session in tab.panes.sessionIDs + tab.shells {
                if let value = unplacedSessions.removeValue(forKey: session) { overview.sessions[session] = value }
            }
            if let index { overview.tabs[index] = tab } else { overview.tabs.append(tab) }
            if let index = overview.sidebar?.firstIndex(where: { $0.kind.rawValue == "tab" && $0.id == tab.id }) { overview.sidebar?[index].parent = tab.project }
            await pushOverview(generation: token)
            return .object(["target": try value(request.target)])
        case .startMission(let request):
            guard let crew = catalog.crews.first(where: { $0.id == request.crew }) else { throw ServiceFailure(code: "notFound", message: "The crew no longer exists.") }
            let id = "mission-\(UUID().uuidString)"
            let members: [Companion.Member] = crew.slots.map { slot in
                let session = "\(id)-\(slot.handle)"
                let runtime = catalog.roles.first { $0.id == slot.role }?.runtime ?? "codex"
                overview.sessions[session] = .init(kind: WireValue(.agent), title: "@\(slot.handle)", runtime: runtime, cwd: request.cwd, status: WireValue(.working), reason: nil, unread: false)
                transcripts[session] = Data("Mission agent ready.\r\n".utf8); sizes[session] = (request.cols, request.rows)
                return .init(handle: slot.handle, session: session, lead: slot.lead)
            }
            overview.missions.append(.init(id: id, project: request.project, title: request.title, crew: crew.name, state: WireValue(.running), pinned: false, members: members, asks: [], shells: []))
            feeds[id] = .init(goal: request.goal, entries: [], before: nil)
            await pushOverview(generation: token)
            return try value(Companion.MissionResult(mission: id))
        case .move(let request):
            if request.target.kind == .tab, let index = overview.tabs.firstIndex(where: { $0.id == request.target.id }) { overview.tabs[index].project = request.project }
            if request.target.kind == .mission, let index = overview.missions.firstIndex(where: { $0.id == request.target.id }) { overview.missions[index].project = request.project }
            if let index = overview.sidebar?.firstIndex(where: { $0.id == request.target.id && $0.kind.rawValue == request.target.kind.rawValue }) { overview.sidebar?[index].parent = request.project }
            for (position, target) in request.order.enumerated() {
                if let index = overview.sidebar?.firstIndex(where: { $0.id == target.id && $0.kind.rawValue == target.kind.rawValue }) { overview.sidebar?[index].position = Int64(position) }
            }
            await pushOverview(generation: token)
        case .stopMission(let request):
            guard let mission = overview.missions.first(where: { $0.id == request.mission }) else { throw ServiceFailure(code: "notFound", message: "The mission no longer exists.") }
            if missionStopFailures > 0 {
                missionStopFailures -= 1
                throw ServiceFailure(code: "failed", message: "Couldn’t stop the mission. Try again.")
            }
            for member in mission.members {
                overview.sessions[member.session]?.status = WireValue(.stopped)
                overview.sessions[member.session]?.reason = nil
                attached.remove(member.session); controllers.removeValue(forKey: member.session)
                await push(.closed(.init(session: member.session, reason: WireValue(.stopped))), generation: token)
            }
            await pushOverview(generation: token)
        case .resumeMission(let request):
            guard let mission = overview.missions.first(where: { $0.id == request.mission }) else { throw ServiceFailure(code: "notFound", message: "The mission no longer exists.") }
            var resumed: [String] = []
            for member in mission.members {
                let status = overview.sessions[member.session]?.status.effective
                guard status == .stopped || status == .error else { continue }
                sizes[member.session] = (request.cols, request.rows)
                overview.sessions[member.session]?.status = WireValue(.working)
                overview.sessions[member.session]?.reason = nil
                resumed.append(member.session)
            }
            await pushOverview(generation: token)
            return try value(Companion.ResumeMissionResult(mission: request.mission, sessions: resumed))
        case .linkMission(let request):
            guard let missionIndex = overview.missions.firstIndex(where: { $0.id == request.mission }) else {
                throw ServiceFailure(code: "notFound", message: "The mission no longer exists.")
            }
            guard let session = overview.sessions[request.session] else {
                throw ServiceFailure(code: "notFound", message: "no chat \(request.session)")
            }
            switch session.kind.effective {
            case .agent:
                throw ServiceFailure(code: "failed", message: "session \(request.session) is a mission member; only a direct agent chat can be linked")
            case .shell:
                throw ServiceFailure(code: "failed", message: "session \(request.session) is a terminal; only a direct agent chat can be linked")
            case .chat:
                break
            }
            let chatTab = overview.tabs.first { $0.panes.sessionIDs.contains(request.session) }
            let chatProject = overview.sidebar?.first { $0.kind.rawValue == "tab" && $0.id == chatTab?.id }?.parent ?? chatTab?.project
            let missionProject = overview.sidebar?.first { $0.kind.rawValue == "mission" && $0.id == request.mission }?.parent ?? overview.missions[missionIndex].project
            guard chatTab != nil, chatProject == missionProject else {
                throw ServiceFailure(code: "failed", message: "chat \(request.session) is in another project; a mission links only to a chat in its own project")
            }
            overview.missions[missionIndex].linkedChat = .init(sessionId: request.session, title: session.title, archived: false, reports: true)
            overview.missions[missionIndex].pinned = false
            if let nodeIndex = overview.sidebar?.firstIndex(where: { $0.kind.rawValue == "mission" && $0.id == request.mission }) {
                overview.sidebar?[nodeIndex].pinnedPosition = nil
            }
            await pushOverview(generation: token)
        case .unlinkMission(let request):
            guard let missionIndex = overview.missions.firstIndex(where: { $0.id == request.mission }) else {
                throw ServiceFailure(code: "notFound", message: "The mission no longer exists.")
            }
            overview.missions[missionIndex].linkedChat = nil
            await pushOverview(generation: token)
        case .close(let request):
            guard overview.sessions[request.session]?.kind.effective == .shell else {
                throw ServiceFailure(code: "failed", message: "Only shell terminals can be closed.")
            }
            overview.sessions.removeValue(forKey: request.session)
            for index in overview.tabs.indices { overview.tabs[index].shells.removeAll { $0 == request.session } }
            for index in overview.missions.indices { overview.missions[index].shells.removeAll { $0 == request.session } }
            overview.tabs.removeAll { $0.panes.sessionIDs.isEmpty && $0.shells.isEmpty }
            attached.remove(request.session); controllers.removeValue(forKey: request.session)
            transcripts.removeValue(forKey: request.session); sizes.removeValue(forKey: request.session)
            await push(.closed(.init(session: request.session, reason: WireValue(.exited))), generation: token)
            await pushOverview(generation: token)
        case .stop(let request):
            overview.sessions[request.session]?.status = WireValue(.stopped)
            overview.sessions[request.session]?.reason = nil
            attached.remove(request.session); controllers.removeValue(forKey: request.session)
            await push(.closed(.init(session: request.session, reason: WireValue(.stopped))), generation: token)
            await pushOverview(generation: token)
        case .markViewed(let request):
            if var session = overview.sessions[request.session] {
                session.unread = false
                if session.status.effective == .error {
                    session.errorAcknowledged = true
                }
                overview.sessions[request.session] = session
                await push(.status(.init(session: request.session, status: session.status, reason: session.reason, unread: session.unread, errorAcknowledged: session.errorAcknowledged)), generation: token)
            }
            return .null
        case .resume(let action), .restart(let action):
            if case .restart = message, !overview.missions.contains(where: { $0.members.contains(where: { $0.session == action.session }) }) {
                throw ServiceFailure(code: "failed", message: "Only mission slots can be restarted.")
            }
            if attached.remove(action.session) != nil {
                await push(.closed(.init(session: action.session, reason: WireValue(.stopped))), generation: token)
            }
            sizes[action.session] = (action.cols, action.rows)
            overview.sessions[action.session]?.status = WireValue(.working)
            overview.sessions[action.session]?.reason = nil
            await pushOverview(generation: token)
            return try value(Companion.SessionResult(session: action.session))
        case .fork(let request):
            guard var session = overview.sessions[request.session] else { throw ServiceFailure(code: "notFound", message: "The chat no longer exists.") }
            let next = "fork-\(UUID().uuidString)"
            session.title = request.title ?? "\(session.title) (fork)"; session.status = WireValue(.working); session.reason = nil
            unplacedSessions[next] = session; transcripts[next] = transcripts[request.session]; sizes[next] = (request.cols, request.rows)
            return try value(Companion.SessionResult(session: next))
        case .rename(let request):
            if request.target.kind == .mission {
                if let index = overview.missions.firstIndex(where: { $0.id == request.target.id }) { overview.missions[index].title = request.name }
            } else if request.target.kind == .tab {
                if let index = overview.tabs.firstIndex(where: { $0.id == request.target.id }) { overview.tabs[index].name = request.name }
            } else { overview.sessions[request.target.id]?.title = request.name }
            await pushOverview(generation: token)
        case .pin(let request):
            if request.target.kind == .mission {
                if let index = overview.missions.firstIndex(where: { $0.id == request.target.id }) { overview.missions[index].pinned = request.pinned }
            } else if let index = overview.tabs.firstIndex(where: { $0.id == request.target.id }) { overview.tabs[index].pinned = request.pinned }
            await pushOverview(generation: token)
        case .archive(let request):
            let sessions: [String]
            if request.target.kind == .mission {
                let mission = overview.missions.first { $0.id == request.target.id }
                sessions = (mission?.members.map(\.session) ?? []) + (mission?.shells ?? [])
                overview.missions.removeAll { $0.id == request.target.id }
            } else if request.target.kind == .tab {
                guard let tab = overview.tabs.first(where: { $0.id == request.target.id }) else { throw ServiceFailure(code: "notFound", message: "No sidebar item has that id.") }
                guard (tab.panes.sessionIDs + tab.shells).isEmpty else { throw ServiceFailure(code: "failed", message: "tab \(tab.id) still has sessions") }
                sessions = []
                overview.tabs.removeAll { $0.id == request.target.id }
            } else { sessions = [request.target.id] }
            for session in sessions {
                overview.sessions.removeValue(forKey: session)
                attached.remove(session); controllers.removeValue(forKey: session)
                await push(.closed(.init(session: session, reason: WireValue(.archived))), generation: token)
            }
            await pushOverview(generation: token)
        case .overview: return try value(overview)
        case .feed(let request):
            let page = feeds[request.mission]
            let all = page?.entries ?? []
            let end = request.before.flatMap { cursor in all.firstIndex { $0.id == cursor } } ?? all.count, start = max(0, end - Int(request.limit))
            return try value(Companion.FeedPage(goal: request.before == nil ? page?.goal : nil, entries: Array(all[start..<end]), before: start > 0 ? all[start].id : nil))
        case .follow(let request): followed.insert(request.mission)
        case .unfollow(let request): followed.remove(request.mission)
        case .answer(let request):
            guard let index = overview.missions.firstIndex(where: { $0.id == request.mission }),
                  let ask = overview.missions[index].asks.first(where: { $0.question == request.question }) else {
                throw ServiceFailure(code: "notFound", message: "That question is no longer pending.")
            }
            overview.missions[index].asks.removeAll { $0.question == request.question }
            if let session = overview.missions[index].members.first(where: { $0.handle == ask.from })?.session {
                overview.sessions[session]?.status = WireValue(.working)
            }
            await append(request.mission, content: .answer(question: request.question, text: request.text), to: [], generation: token)
            await pushOverview(generation: token)
        case .dismissQuestion(let request):
            guard let index = overview.missions.firstIndex(where: { $0.id == request.mission }),
                  let ask = overview.missions[index].asks.first(where: { $0.question == request.question }) else {
                throw ServiceFailure(code: "failed", message: "question is not pending")
            }
            overview.missions[index].asks.removeAll { $0.question == request.question }
            dismissedAsks[request.mission, default: [:]][request.question] = ask
            if let session = overview.missions[index].members.first(where: { $0.handle == ask.from })?.session {
                overview.sessions[session]?.status = WireValue(.working)
            }
            await append(request.mission, content: .questionUpdate(question: request.question, status: WireValue(.dismissed), reason: nil, asker: ask.from, prompt: ask.prompt), to: [], generation: token)
            await pushOverview(generation: token)
        case .reopenQuestion(let request):
            guard let index = overview.missions.firstIndex(where: { $0.id == request.mission }),
                  let ask = dismissedAsks[request.mission]?.removeValue(forKey: request.question) else {
                throw ServiceFailure(code: "failed", message: "question is not dismissed")
            }
            overview.missions[index].asks.append(ask)
            await append(request.mission, content: .questionUpdate(question: request.question, status: WireValue(.reopened), reason: nil, asker: ask.from, prompt: ask.prompt), to: [], generation: token)
            await pushOverview(generation: token)
        case .post(let request): await append(request.mission, content: .message(request.text), to: request.to, generation: token)
        case .attach(let request):
            guard overview.sessions[request.session]?.status.effective != .stopped else {
                throw ServiceFailure(code: "notRunning", message: "The session has no live terminal.")
            }
            attached.insert(request.session)
            let taking = request.control.effective == .take
            if taking { sizes[request.session] = (request.cols, request.rows) }
            let (cols, rows) = sizes[request.session] ?? (120, 40)
            let controller: Companion.Controller = taking ? .you : .desktop
            controllers[request.session] = controller
            terminalSequence[request.session, default: 0] += 1
            let sequence = terminalSequence[request.session]!
            let data = transcripts[request.session] ?? Data()
            let snapshot = try JSONDecoder().decode(Companion.Snapshot.self, from: JSONEncoder().encode(JSONValue.object([
                "session": .string(request.session), "seq": .unsigned(sequence), "cols": .unsigned(UInt64(cols)), "rows": .unsigned(UInt64(rows)), "data": .string(data.base64EncodedString()), "more": .bool(false)])))
            await push(.snapshot(snapshot), generation: token)
            await push(.resized(.init(session: request.session, seq: sequence, cols: cols, rows: rows, controller: controller)), generation: token)
        case .input(let request):
            guard attached.contains(request.session), controllers[request.session] == .you else { throw ServiceFailure(code: "failed", message: "Take control before typing.") }
            terminalSequence[request.session, default: 0] += 1
            let sequence = terminalSequence[request.session]!
            let text = request.data.data.flatMap { byte -> [UInt8] in byte == 13 ? Array("\r\n[input recorded]\r\n".utf8) : byte == 127 ? [8, 32, 8] : [byte] }
            transcripts[request.session, default: Data()] += Data(text)
            await push(.output(.init(session: request.session, seq: sequence, data: .init(Data(text)))), generation: token)
        case .viewport(let request), .takeControl(let request):
            if case .takeControl = message { controllers[request.session] = .you }
            guard controllers[request.session] == .you else { throw ServiceFailure(code: "failed", message: "Take control before resizing.") }
            sizes[request.session] = (request.cols, request.rows)
            terminalSequence[request.session, default: 0] += 1
            let sequence = terminalSequence[request.session]!
            await push(.resized(.init(session: request.session, seq: sequence, cols: request.cols, rows: request.rows, controller: controllers[request.session] ?? .none)), generation: token)
        case .detach(let request): attached.remove(request.session); controllers.removeValue(forKey: request.session)
        case .hello, .ping, .uploadStart, .uploadChunk, .uploadCancel, .terminalPasteUploads, .attachmentFetch: break
        }
        guard token == generation, !stopped else { throw RouteFailure(state: .disconnected) }
        return .object([:])
    }

    private func resolveCrewDetail(_ id: String) throws -> Companion.CrewDetail {
        if let existing = crewDetails[id] { return existing }
        guard let crew = catalog.crews.first(where: { $0.id == id }) else {
            throw ServiceFailure(code: "notFound", message: "The crew no longer exists.")
        }
        return Companion.CrewDetail(
            id: crew.id,
            name: crew.name,
            conventions: "Review before committing.",
            slots: crew.slots.enumerated().map { index, slot in
                Companion.CrewSlotDetail(
                    id: "\(crew.id)-slot-\(index + 1)",
                    handle: slot.handle,
                    role: slot.role,
                    lead: slot.lead,
                    runtime: nil,
                    model: nil,
                    effort: nil,
                    speed: nil
                )
            }
        )
    }
    private func resolveRoleDetail(_ id: String) throws -> Companion.RoleDetail {
        if let existing = roleDetails[id] { return existing }
        guard let role = catalog.roles.first(where: { $0.id == id }) else {
            throw ServiceFailure(code: "notFound", message: "The role no longer exists.")
        }
        return Companion.RoleDetail(
            id: role.id,
            handle: role.handle,
            name: role.name,
            runtime: role.runtime,
            command: role.runtime,
            args: [],
            workingDir: "/Users/demo/repos/runner",
            systemPrompt: "Default prompt for \(role.name).",
            model: role.model,
            effort: role.effort,
            speed: role.speed,
            permissionMode: WireValue(.auto)
        )
    }
    private func canonicalMockPath(_ path: String) -> String {
        var current = path
        for _ in 0..<8 {
            if let exact = canonicalFolders[current] {
                current = exact
                continue
            }
            guard let match = canonicalFolders
                .filter({ current.hasPrefix($0.key + "/") })
                .max(by: { $0.key.count < $1.key.count })
            else { break }
            current = match.value + String(current.dropFirst(match.key.count))
        }
        return current
    }

    private func push(_ message: Companion.HostMessage, generation token: Int) async {
        guard token == generation, !stopped, let deliver else { return }
        let applied = AppliedMessage(), id = UUID()
        receipts[id] = applied
        await deliver(.message(message, applied))
        await applied.wait()
        receipts.removeValue(forKey: id)
    }
    private static func makeCatalog(_ overview: Companion.Overview) -> Companion.Catalog {
        let codex = Companion.CatalogRuntime(name: "codex", label: "Codex", available: true, nativeFork: true, defaultModel: nil, defaultEffort: nil, models: [.init(value: "gpt-5", label: "GPT-5", supportedEfforts: nil)], efforts: [], speeds: [])
        let claude = Companion.CatalogRuntime(name: "claude", label: "Claude Code", available: true, nativeFork: true, defaultModel: nil, defaultEffort: nil, models: [.init(value: "sonnet", label: "Sonnet", supportedEfforts: nil)], efforts: [], speeds: [])
        return .init(roles: [.init(id: "coder", name: "Coder", handle: "coder", runtime: "codex", model: nil, effort: nil, speed: nil), .init(id: "reviewer", name: "Reviewer", handle: "reviewer", runtime: "codex", model: nil, effort: nil, speed: nil), .init(id: "qa", name: "QA", handle: "qa", runtime: "claude", model: nil, effort: nil, speed: nil)], runtimes: [claude, codex], accounts: [.init(id: "default", name: "Default")], activeAccount: "default", crews: [.init(id: "trio", name: "codex trio", slots: [.init(handle: "coder", role: "coder", lead: true), .init(handle: "reviewer", role: "reviewer", lead: false), .init(handle: "qa", role: "qa", lead: false)])], projects: overview.projects.map { .init(id: $0.id, name: $0.name, path: "/Users/demo/repos/\($0.name)") }, recentFolders: ["/Users/demo", "/Users/demo/work"])
    }
    private static func makeFolderPages(_ catalog: Companion.Catalog, home: String = "/Users/demo") -> [String: Companion.FolderPage] {
        let repoNames = Array(Set(catalog.projects.compactMap { project -> String? in
            guard project.path.hasPrefix("/Users/demo/repos/") else { return nil }
            return String(project.path.dropFirst("/Users/demo/repos/".count))
        } + ["new-app", "docs-site"])).sorted()
        var pages: [String: Companion.FolderPage] = [
            "/": .init(path: "/", parent: nil, folders: ["Users", "tmp"]),
            "/Users": .init(path: "/Users", parent: "/", folders: ["demo"]),
            "/Users/demo": .init(path: "/Users/demo", parent: "/Users", folders: ["notes", "repos", "work"]),
            "/Users/demo/notes": .init(path: "/Users/demo/notes", parent: "/Users/demo", folders: []),
            "/Users/demo/work": .init(path: "/Users/demo/work", parent: "/Users/demo", folders: ["sandbox"]),
            "/Users/demo/work/sandbox": .init(path: "/Users/demo/work/sandbox", parent: "/Users/demo/work", folders: []),
            "/Users/demo/repos": .init(path: "/Users/demo/repos", parent: "/Users/demo", folders: repoNames),
        ]
        for repo in repoNames {
            pages["/Users/demo/repos/\(repo)"] = .init(path: "/Users/demo/repos/\(repo)", parent: "/Users/demo/repos", folders: ["src"])
            pages["/Users/demo/repos/\(repo)/src"] = .init(path: "/Users/demo/repos/\(repo)/src", parent: "/Users/demo/repos/\(repo)", folders: [])
        }
        if pages[home] == nil {
            pages[home] = .init(path: home, parent: nil, folders: [])
        }
        return pages
    }
    private func nulling(_ pane: Companion.Pane, sessions: Set<String>) -> Companion.Pane {
        switch pane {
        case .leaf(let id?): sessions.contains(id) ? .leaf(nil) : pane
        case .split(let direction, let sizes, let a, let b):
            .split(direction, sizes, nulling(a, sessions: sessions), nulling(b, sessions: sessions))
        default: pane
        }
    }
    private func addSession(kind: Companion.SessionKind, title: String, runtime: String, cwd: String?, cols: UInt16, rows: UInt16) -> String {
        let id = "new-\(UUID().uuidString)"
        unplacedSessions[id] = .init(kind: WireValue(kind), title: title, runtime: runtime, cwd: cwd, status: WireValue(.working), reason: nil, unread: false)
        transcripts[id] = Data("\(kind == .shell ? "Terminal" : "Chat") ready.\r\n".utf8); sizes[id] = (cols, rows)
        return id
    }
    private func pushOverview(generation token: Int) async {
        let sessionIDs = Set(overview.sessions.keys)
        overview.tabs.removeAll { tab in !(tab.panes.sessionIDs + tab.shells).contains { sessionIDs.contains($0) } }
        if var nodes = overview.sidebar {
            nodes.removeAll { node in
                switch node.kind.rawValue {
                case "project": !overview.projects.contains { $0.id == node.id }
                case "tab": !overview.tabs.contains { $0.id == node.id }
                case "mission": !overview.missions.contains { $0.id == node.id }
                default: false
                }
            }
            for project in overview.projects {
                if !nodes.contains(where: { $0.id == project.id && $0.kind.rawValue == "project" }) {
                    nodes.append(.init(kind: WireValue(.project), id: project.id, parent: nil, position: Int64(nodes.count), pinnedPosition: nil))
                }
            }
            for tab in overview.tabs {
                if !nodes.contains(where: { $0.id == tab.id && $0.kind.rawValue == "tab" }) { nodes.append(.init(kind: WireValue(.tab), id: tab.id, parent: tab.project, position: Int64(nodes.count), pinnedPosition: nil)) }
            }
            for mission in overview.missions {
                if !nodes.contains(where: { $0.id == mission.id && $0.kind.rawValue == "mission" }) { nodes.append(.init(kind: WireValue(.mission), id: mission.id, parent: mission.project, position: Int64(nodes.count), pinnedPosition: nil)) }
            }
            for index in nodes.indices where nodes[index].kind.rawValue != "project" {
                let pinned = nodes[index].kind.rawValue == "tab" ? overview.tabs.first { $0.id == nodes[index].id }?.pinned == true : overview.missions.first { $0.id == nodes[index].id }?.pinned == true
                if !pinned { nodes[index].pinnedPosition = nil }
                else if nodes[index].pinnedPosition == nil { nodes[index].pinnedPosition = (nodes.compactMap(\.pinnedPosition).max() ?? -1) + 1 }
            }
            overview.sidebar = nodes
        }
        await push(.overview(overview), generation: token)
    }
    private func nextTimestamp(for mission: String) -> String {
        let defaultTS = "2026-10-26T09:53:00Z"
        let formatter = ISO8601DateFormatter()
        let base = formatter.date(from: defaultTS) ?? Date(timeIntervalSince1970: 0)
        guard let latest = (feeds[mission]?.entries ?? []).compactMap({ formatter.date(from: $0.ts) }).max(),
              latest >= base else {
            return defaultTS
        }
        return formatter.string(from: latest.addingTimeInterval(1))
    }
    private func append(_ mission: String, content: Companion.FeedContent, to: [String], generation token: Int) async {
        sequence += 1
        let ts = nextTimestamp(for: mission)
        let entry = try! JSONDecoder().decode(Companion.FeedEntry.self, from: JSONEncoder().encode(Entry(id: "mock-\(sequence)", ts: ts, from: "human", to: to, content: content)))
        feeds[mission, default: .init(entries: [], before: nil)].entries.append(entry)
        if followed.contains(mission) { await push(.feedAppended(.init(mission: mission, entries: [entry])), generation: token) }
    }
    private struct Entry: Encodable {
        var id: String; var ts: String; var from: String; var to: [String]; var content: Companion.FeedContent
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(id, forKey: .id); try c.encode(ts, forKey: .ts); try c.encode(from, forKey: .from); try c.encode(to, forKey: .to)
            try content.encode(to: encoder)
        }
        enum Keys: String, CodingKey { case id, ts, from, to }
    }
    private func value<T: Encodable>(_ value: T) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value)) }
}

extension MockConnection {
    @MainActor func expectInputs(_ expected: [String], from terminal: TerminalSession, location: SourceLocation = #_sourceLocation) async {
        await terminal.drainCommands()
        let inputs = await messages.compactMap { message -> Companion.InputRequest? in
            if case .input(let input) = message { return input }
            return nil
        }
        #expect(inputs.allSatisfy { $0.session == terminal.id }, sourceLocation: location)
        #expect(inputs.map(\.data.data) == expected.map { Data($0.utf8) }, sourceLocation: location)
    }
}
