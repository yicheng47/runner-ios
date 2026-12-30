import Darwin
import Foundation
import Network
import Observation
import os
import SwiftUI

struct NetworkPathSnapshot: Equatable, Sendable {
    var available: Bool
    var interfaces: Set<NWInterface.InterfaceType>
    var interfaceNames: Set<String> = []
    var gateways: Set<String> = []
    var localAddresses: Set<String> = []
    var interruptionEpoch: UInt64 = 0

    struct Interruptions {
        private var unsatisfied = false
        private var epoch: UInt64 = 0

        mutating func observe(available: Bool) -> UInt64 {
            if available && unsatisfied { epoch &+= 1 }
            unsatisfied = !available
            return epoch
        }
    }
}

extension NetworkPathSnapshot {
    init(path: NWPath, interruptionEpoch: UInt64 = 0) {
        available = path.status == .satisfied
        let candidates: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet, .other, .loopback]
        interfaces = Set(candidates.filter { path.usesInterfaceType($0) })
        interfaceNames = Set(path.availableInterfaces.map(\.name))
        gateways = Set(path.gateways.compactMap {
            guard case .hostPort(let host, _) = $0 else { return nil }
            return String(describing: host)
        })
        localAddresses = Self.addresses(on: interfaceNames)
        self.interruptionEpoch = interruptionEpoch
    }

    static func ipv6Prefix(_ address: IPv6Address) -> String? {
        guard !address.isLoopback, !address.isLinkLocal else { return nil }
        let prefix = address.rawValue.prefix(8) + Data(repeating: 0, count: 8)
        return IPv6Address(prefix).map { "\($0)/64" }
    }

    private static func addresses(on interfaces: Set<String>) -> Set<String> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        return Set(sequence(first: first, next: { $0.pointee.ifa_next }).compactMap {
            Self.signature($0.pointee, on: interfaces)
        })
    }

    static func signature(_ item: ifaddrs, on interfaces: Set<String>) -> String? {
        guard let rawName = item.ifa_name, let address = item.ifa_addr else { return nil }
        let name = String(cString: rawName)
        guard interfaces.contains(name) else { return nil }
        let bytes = UnsafeRawBufferPointer(start: address, count: Int(address.pointee.sa_len))
        guard bytes.count >= 2 else { return nil }
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            let size = MemoryLayout<in_addr>.size
            guard let offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr),
                  bytes.count >= offset + size, let mask = item.ifa_netmask else { return nil }
            // Darwin can omit trailing zero bytes from a netmask, including the entire /0 mask.
            let maskBytes = UnsafeRawBufferPointer(start: mask, count: Int(mask.pointee.sa_len)).dropFirst(offset).prefix(size)
            var paddedMask = Data(count: size)
            paddedMask.replaceSubrange(0..<maskBytes.count, with: maskBytes)
            guard let ip = IPv4Address(Data(bytes[offset..<(offset + size)])),
                  let subnet = IPv4Address(paddedMask) else { return nil }
            return "\(name):\(ip)/\(subnet)"
        case AF_INET6:
            let size = MemoryLayout<in6_addr>.size
            guard let offset = MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr),
                  bytes.count >= offset + size,
                  let ip = IPv6Address(Data(bytes[offset..<(offset + size)])),
                  let prefix = ipv6Prefix(ip) else { return nil }
            return "\(name):\(prefix)"
        default: return nil
        }
    }
}

struct DirectRouteKey: Hashable {
    let hostID: HostID
    let route: RouteKind
}

struct DirectReachabilityRecord {
    enum State: Equatable {
        case checking
        case result(DirectProbeResult)
    }

    let endpoint: DirectEndpoint
    let networkGeneration: UInt64
    let checkedAt: ContinuousClock.Instant?
    let state: State
}

enum RouteStatusSurface: Hashable {
    case computers, selector, detail(HostID)
}

@MainActor
struct ManualRouteEditBaseline {
    fileprivate let id: HostID
    fileprivate let route: RouteKind
    fileprivate weak var host: HostStore?
    fileprivate let pairing: PairedComputer
    fileprivate let savedEndpoint: DirectEndpoint?
    fileprivate let localLearned: LearnedEndpoint?
    fileprivate let endpointRevision: UInt64
    fileprivate let networkGeneration: UInt64
    fileprivate let pairedAt: Date?
    fileprivate let localDirectoryWasLoaded: Bool

    var endpoint: DirectEndpoint? { savedEndpoint }
    var generation: UInt64 { networkGeneration }
}

enum ManualRouteSaveResult: Equatable, Sendable {
    case saved(endpoint: DirectEndpoint, milliseconds: Int)
    case verificationFailed(DirectProbeResult)
    case invalid(RoutePolicyError)
    case saveFailed(String)
    case cancelled
    case stale
}

struct HostLatency: Equatable, Sendable {
    enum Tier: Equatable, Sendable { case normal, slow, verySlow }
    let milliseconds: Int
    init(milliseconds: Int) { self.milliseconds = max(0, milliseconds) }
    var tier: Tier {
        if milliseconds < 120 { .normal }
        else if milliseconds < 350 { .slow }
        else { .verySlow }
    }
    var label: String { tier == .normal ? "\(milliseconds) ms" : "\(milliseconds)ms" }
    var spokenLabel: String { "\(milliseconds) ms" }
}

struct ComputerPillStatus: Equatable, Sendable {
    var text: String
    var highlight: HostLatency? = nil
}

struct HostDetailStatus: Equatable, Sendable {
    var onlineDot: Bool
    var text: String
    var route: RouteKind? = nil
}

enum PairingFailure: Equatable, Sendable {
    case notSignedIn
    case noRelayRoute
    case localNetworkDenied
    case wrongOrigin(String)
    case targetMismatch(expectedName: String)
    case alreadyPaired
    case orphanedSavedKey
    case expired
    case replaced
    case wrongPin
    case pinLocked
    case noPin
    case keyMismatch
    case wrongAccount
    case offline
    case saveFailed(rollbackFailed: Bool)
    case connection(ConnectionState)

    static func from(mode: PairMode = .link, state: ConnectionState?, saveError: PairingSaveError?) -> PairingFailure {
        if let saveError { return .saveFailed(rollbackFailed: saveError.rollbackFailed) }
        guard let state else { return .connection(.disconnected) }
        switch mode {
        case .link:
            switch state {
            case .noPin, .pinLocked: return .expired
            case .wrongPin: return .replaced
            case .keyMismatch: return .keyMismatch
            case .notFound: return .wrongAccount
            case .offline: return .offline
            case .signedOut: return .notSignedIn
            case .localNetworkDenied: return .localNetworkDenied
            case .unknownDevice: return .connection(.badHandshake)
            case .reconnecting, .connecting, .disconnected: return .connection(.disconnected)
            default: return .connection(state)
            }
        case .pin:
            switch state {
            case .wrongPin: return .wrongPin
            case .pinLocked: return .pinLocked
            case .noPin: return .noPin
            case .keyMismatch: return .keyMismatch
            case .notFound: return .wrongAccount
            case .offline: return .offline
            case .signedOut: return .notSignedIn
            case .unknownDevice: return .connection(.badHandshake)
            case .reconnecting, .connecting, .disconnected: return .connection(.disconnected)
            default: return .connection(state)
            }
        }
    }

    func pinMessage(for name: String) -> String {
        switch self {
        case .wrongPin:
            AppLocale.string("Incorrect PIN. \(name) locks PIN entry after five wrong attempts.")
        case .keyMismatch:
            AppLocale.string("The computer’s identity didn’t match the account listing.")
        case .offline:
            AppLocale.string("\(name) is offline. Make sure Runner is open and online, then try again.")
        case .notSignedIn:
            AppLocale.string("Sign in to your Runner account to pair with a PIN.")
        case .wrongAccount:
            AppLocale.string("\(name) is no longer on this account.")
        case .alreadyPaired:
            AppLocale.string("\(name) is already paired. Forget it in Settings → Computers before pairing again.")
        case .saveFailed(let rollbackFailed):
            rollbackFailed
                ? AppLocale.string("This iPhone couldn’t finish saving or revert the pairing keys. Check Settings → Computers, then try again.")
                : AppLocale.string("This iPhone couldn’t save the pairing locally. Try again.")
        case .connection(.reconnecting), .connection(.connecting), .connection(.disconnected):
            AppLocale.string("Couldn’t reach \(name) over Runner relay. Enter the PIN again.")
        case .connection(let state):
            state.message
        default:
            AppLocale.string("Couldn’t pair with \(name). Enter the PIN again.")
        }
    }

    func linkConnectionMessage(for name: String, hasLAN: Bool, hasTailscale: Bool = false, hasRelay: Bool) -> String {
        guard case .connection(let state) = self else { return "" }
        switch state {
        case .reconnecting, .connecting, .disconnected:
            if hasTailscale && !hasLAN && !hasRelay {
                return AppLocale.string("Turn on Tailscale in the Tailscale iOS app and make sure this iPhone and \(name) are signed in to the same tailnet.")
            }
            if hasLAN && !hasTailscale && !hasRelay {
                return AppLocale.string("Couldn’t reach \(name) on the local network. Make sure both devices are on the same Wi-Fi, then try again.")
            }
            if hasRelay && !hasLAN && !hasTailscale {
                return AppLocale.string("Couldn’t reach \(name) over Runner relay. Make sure Runner is open, then try again.")
            }
            return AppLocale.string("Couldn’t reach \(name). Make sure Runner is open and try again.")
        default:
            return state.message
        }
    }
}

enum PairingAttemptState: Equatable, Sendable {
    case idle
    case pairing(fingerprint: String, displayName: String)
    case failed(PairingFailure)
}

struct PairingPresentation: Identifiable, Equatable {
    enum Start: Equatable {
        case scanner
        case link(parsed: PairingLink? = nil, error: PairingLinkError? = nil)
        case pin(HostID)
    }

    var id = UUID()
    var start: Start = .scanner
    var targetHost: HostID? = nil
    var revision: Int = 0
}

enum RevokedPinEligibility: Equatable, Sendable {
    case available
    case relayOffline
    case unavailable
}

@MainActor @Observable
final class Hosts {
    private(set) var computers: [HostStore] = []
    private(set) var localDirectory: LocalComputerDirectory
    var defaultRouteOrder: [RouteKind] { RouteKind.defaultPriority }
    private(set) var isCellularOnlyNetwork = false
    private var directorySyncError: String?
    private var directoryWriteError: String?
    var directoryError: String? { directorySyncError ?? directoryWriteError }
    private var hasAttemptedDirectory = false
    private(set) var hasLoadedDirectory = false
    private(set) var leftAccountHostIDs: Set<HostID> = []
    let account: AccountStore
    let telemetry: TelemetryStore
    private(set) var sessionsHost: HostID?
    private var pendingLegacySessionsHost: String?
    private var sessionsHostName: String?
    private var sessionsOpen: [String: [String: Bool]]
    private(set) var hasSkippedFirstLaunch: Bool
    var sidebarView: SidebarViewMode {
        didSet {
            defaults.set(sidebarView.rawValue, forKey: Self.sidebarViewKey)
        }
    }
    var lastTerminalGrid: TerminalGrid?
    var path: [AppDestination] = []
    var appearance: AppearancePreferences {
        didSet {
            saveAppearance()
            applyTheme()
        }
    }
    var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            defaults.set(language.rawValue, forKey: Self.appLanguageKey)
            applyLanguage()
        }
    }
    var effectiveLocale: Locale { language.effectiveLocale }
    var systemScheme: ColorScheme {
        didSet { applyTheme() }
    }
    var effectiveTheme: TerminalThemeID { appearance.theme(for: systemScheme) }

    func resolvedSystemLanguage(
        environmentLocale: Locale? = nil,
        preferredLocalizations: [String] = Bundle.main.preferredLocalizations
    ) -> String {
        AppLocale.systemLanguageDisplayName(
            environmentLocale: language == .system ? environmentLocale : nil,
            preferredLocalizations: preferredLocalizations
        )
    }

    func languageRowDetail(
        environmentLocale: Locale? = nil,
        preferredLocalizations: [String] = Bundle.main.preferredLocalizations
    ) -> String {
        language.settingsRowDetail(
            resolvedSystemLanguage: resolvedSystemLanguage(
                environmentLocale: environmentLocale,
                preferredLocalizations: preferredLocalizations
            )
        )
    }

    private var terminalPreferences: TerminalPreferences
    var preferences: TerminalPreferences {
        get { terminalPreferences }
        set {
            var updated = newValue
            updated.theme = effectiveTheme
            guard updated != terminalPreferences else { return }
            terminalPreferences = updated
            savePreferences()
            keepAwake.setPreferenceEnabled(updated.keepAwake)
        }
    }

    private func applyTheme() {
        let theme = effectiveTheme
        Palette.apply(theme)
        if terminalPreferences.theme != theme {
            terminalPreferences.theme = theme
        }
    }

    private func applyLanguage() {
        if syncsAppLocale {
            AppLocale.setActiveLocale(language.explicitLocale)
        }
        for host in computers {
            host.refreshAllCachedFeedProjections()
        }
    }

    var pairingPresentation: PairingPresentation?
    private(set) var pairingAttempt: PairingAttemptState = .idle
    private var pendingPairingAfterSignIn: (link: PairingLink, baselineEpoch: UInt64)?
    var pendingPairingLinkAfterSignIn: PairingLink? { pendingPairingAfterSignIn?.link }
    private var pendingComputerDiscoveryAfterSignIn: UInt64?
    var hasPendingComputerDiscoveryAfterSignIn: Bool { pendingComputerDiscoveryAfterSignIn != nil }
    private(set) var activePairingHost: HostID?
    private var activePairingStore: HostStore?
    private var repairingSessionsHost: HostID?
    private var relayFingerprints: Set<String> = []
    @ObservationIgnored private var activeCredential: String?
    @ObservationIgnored private var pairingGeneration: UInt64 = 0
    @ObservationIgnored private var pendingOrphanDeletes: Set<String> = []
    @ObservationIgnored private var localDirectoryLoaded = false
    @ObservationIgnored private var directoryWriteRevision = 0
    @ObservationIgnored private var activePairingToken: UInt64 = 0
    @ObservationIgnored private var pendingStops: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let keepAwake: KeepAwakeController
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let syncsAppLocale: Bool
    @ObservationIgnored private let localDirectoryStore: LocalComputerStore
    @ObservationIgnored private let customConnectionFactory: ((AccountComputer, String) -> any CompanionConnection)?
    @ObservationIgnored private let routeFactory: (@Sendable (DialTarget) -> any ChannelRoute)?
    @ObservationIgnored private let directProbe: @Sendable (DirectEndpoint, RouteKind, PairedComputer?) async -> DirectProbeResult
    @ObservationIgnored private let relayProbe: @Sendable (URL, String, String, PairedComputer?) async -> DirectProbeResult
    @ObservationIgnored private let pathUpdates: @Sendable () -> AsyncStream<NetworkPathSnapshot>
    @ObservationIgnored private(set) var active = false
    @ObservationIgnored private(set) var sceneActive = true
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var pendingStopsDone: Task<Void, Never>?
    @ObservationIgnored private var lifecycleToken: UInt64 = 0
    @ObservationIgnored private var lifecycleActive = false
    private(set) var networkGeneration: UInt64 = 0
    private(set) var networkAvailable = true
    private struct DirectCheck {
        let token: UInt64
        var task: Task<Void, Never>?
        let record: DirectReachabilityRecord
    }
    private var directChecks: [DirectRouteKey: DirectCheck] = [:]
    @ObservationIgnored private var nextDirectToken: UInt64 = 0
    @ObservationIgnored private var routeEndpointRevision: [DirectRouteKey: UInt64] = [:]
    @ObservationIgnored private var activeManualEditToken: [DirectRouteKey: UInt64] = [:]
    @ObservationIgnored private var nextManualEditToken: UInt64 = 0
    @ObservationIgnored private var pendingChecks: [DirectRouteKey] = []
    @ObservationIgnored private var inFlightChecks = 0
    @ObservationIgnored private var visibleSurfaces = Set<RouteStatusSurface>()
    @ObservationIgnored private var selectorRetryTask: Task<Void, Never>?
    @ObservationIgnored private var connectionProbeTask: Task<Void, Never>?
    @ObservationIgnored private var pathTask: Task<Void, Never>?
    @ObservationIgnored private var lastPath: NetworkPathSnapshot?
    private static let preferencesKey = "terminalPreferences.v1"
    private static let appearancePreferencesKey = "appearancePreferences.v1"
    private static let appLanguageKey = "appLanguage.v1"
    private static let sidebarViewKey = "sidebarView.v1"
    private static let openKey = "sessionsOpen.v1"
    private static let skippedFirstLaunchKey = "hasSkippedFirstLaunch.v1"

    convenience init(
        systemScheme: ColorScheme = .light,
        service: AccountService = AccountService(),
        syncsAppLocale: Bool = true
    ) {
        self.init(
            defaults: .standard,
            systemScheme: systemScheme,
            service: service,
            keychain: KeychainStore(),
            account: nil,
            telemetry: .live(),
            localDirectoryStore: .file(at: LocalComputerStore.defaultURL()),
            connectionFactory: nil,
            idleTimerHandler: nil,
            pathUpdates: nil,
            syncsAppLocale: syncsAppLocale
        )
    }

    init(
        defaults: UserDefaults = .standard,
        systemScheme: ColorScheme = .light,
        service: AccountService = AccountService(),
        keychain: KeychainStore = KeychainStore(),
        account: AccountStore? = nil,
        telemetry: TelemetryStore = TelemetryStore(),
        localDirectoryStore: LocalComputerStore,
        connectionFactory: ((AccountComputer, String) -> any CompanionConnection)? = nil,
        idleTimerHandler: (@MainActor (Bool) -> Void)? = nil,
        pathUpdates: (@Sendable () -> AsyncStream<NetworkPathSnapshot>)? = nil,
        routeFactory: (@Sendable (DialTarget) -> any ChannelRoute)? = nil,
        directProbe: (@Sendable (DirectEndpoint, PairedComputer?) async -> DirectProbeResult)? = nil,
        directRouteProbe: (@Sendable (DirectEndpoint, RouteKind, PairedComputer?) async -> DirectProbeResult)? = nil,
        relayProbe: (@Sendable (URL, String, String, PairedComputer?) async -> DirectProbeResult)? = nil,
        syncsAppLocale: Bool? = nil
    ) {
        self.defaults = defaults
        self.telemetry = telemetry
        let resolvedSyncsAppLocale = syncsAppLocale ?? (defaults === UserDefaults.standard)
        self.syncsAppLocale = resolvedSyncsAppLocale
        self.language = defaults.string(forKey: Self.appLanguageKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.localDirectoryStore = localDirectoryStore
        let loadedDirectory: LocalComputerDirectory
        do {
            loadedDirectory = try localDirectoryStore.load()
            self.localDirectoryLoaded = true
        } catch {
            loadedDirectory = LocalComputerDirectory()
            self.localDirectoryLoaded = false
        }
        self.localDirectory = loadedDirectory
        let resolvedService = account?.service ?? service
        let origin = resolvedService.canonicalOrigin

        let rawSessionsHost = defaults.string(forKey: "sessionsComputer.v1")
        if let rawSessionsHost, !rawSessionsHost.isEmpty {
            if ComputerFingerprint.isValid(rawSessionsHost) {
                sessionsHost = HostID(rawValue: rawSessionsHost)
            } else if let resolved = loadedDirectory.fingerprint(forRelayHostID: rawSessionsHost, origin: origin) {
                sessionsHost = HostID(rawValue: resolved)
                defaults.set(resolved, forKey: "sessionsComputer.v1")
            } else {
                sessionsHost = nil
                pendingLegacySessionsHost = rawSessionsHost
            }
        } else {
            sessionsHost = nil
        }
        sessionsHostName = defaults.string(forKey: "sessionsComputerName.v1")
        hasSkippedFirstLaunch = defaults.bool(forKey: Self.skippedFirstLaunchKey)
        sidebarView = SidebarViewMode(stored: defaults.string(forKey: Self.sidebarViewKey))
        var loadedOpen = defaults.dictionary(forKey: Self.openKey) as? [String: [String: Bool]] ?? [:]
        var groupedLocalOpen: [String: [String]] = [:]
        var hasUnresolvedLegacyOpen = false
        for key in loadedOpen.keys where !ComputerFingerprint.isValid(key) {
            if let resolved = loadedDirectory.fingerprint(forRelayHostID: key, origin: origin) {
                groupedLocalOpen[resolved, default: []].append(key)
            } else {
                hasUnresolvedLegacyOpen = true
            }
        }
        if !hasUnresolvedLegacyOpen, !groupedLocalOpen.isEmpty {
            for (fingerprint, legacyKeys) in groupedLocalOpen {
                let currentRelayID = loadedDirectory.relayHostID(for: fingerprint, origin: origin)
                let ordered = Self.sortedLegacyKeys(legacyKeys, preferredID: currentRelayID)
                var merged = loadedOpen[fingerprint] ?? [:]
                for key in ordered {
                    guard let value = loadedOpen.removeValue(forKey: key) else { continue }
                    merged = Self.mergeSessionOpenFlags(existing: merged, incoming: value)
                }
                loadedOpen[fingerprint] = merged
            }
            defaults.set(loadedOpen, forKey: Self.openKey)
        }
        sessionsOpen = loadedOpen
        NewSessionPickerRecency(defaults: defaults).resolveFromLocal(directory: loadedDirectory, origin: origin)

        let account = account ?? AccountStore(service: resolvedService, keychain: keychain)
        self.account = account
        self.activeCredential = account.credential
        self.customConnectionFactory = connectionFactory
        self.routeFactory = routeFactory
        if let directRouteProbe {
            self.directProbe = directRouteProbe
        } else if let directProbe {
            self.directProbe = { endpoint, _, pairing in
                await directProbe(endpoint, pairing)
            }
        } else {
            self.directProbe = { endpoint, route, pairing in
                await DirectRoute.probeReachability(endpoint: endpoint, route: route, pairing: pairing)
            }
        }
        self.relayProbe = relayProbe ?? { url, hostID, credential, pairing in
            await RelayRoute.probeReachability(url: url, hostID: hostID, credential: credential, pairing: pairing)
        }
        self.pathUpdates = pathUpdates ?? Self.livePathStream
        let terminalData = defaults.data(forKey: Self.preferencesKey)
        let saved = defaults.data(forKey: Self.appearancePreferencesKey)
        let (appearance, needsSave) = AppearancePreferences.load(saved: saved, legacyTerminal: terminalData)
        var preferences = terminalData.flatMap { try? JSONDecoder().decode(TerminalPreferences.self, from: $0) } ?? TerminalPreferences()
        preferences.theme = appearance.theme(for: systemScheme)
        self.systemScheme = systemScheme
        self.appearance = appearance
        self.terminalPreferences = preferences
        self.keepAwake = KeepAwakeController(enabled: preferences.keepAwake, apply: idleTimerHandler)
        Palette.apply(preferences.theme)
        if resolvedSyncsAppLocale {
            AppLocale.setActiveLocale(language.explicitLocale)
        }
        if needsSave { saveAppearance() }
        seedLocalComputersIfNeeded()
        telemetry.routes = { [weak self] in self?.heartbeatRoutes() ?? .init() }
    }

    nonisolated private static func livePathStream() -> AsyncStream<NetworkPathSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            let interruptions = OSAllocatedUnfairLock(initialState: NetworkPathSnapshot.Interruptions())
            monitor.pathUpdateHandler = { path in
                let epoch = interruptions.withLock { $0.observe(available: path.status == .satisfied) }
                continuation.yield(NetworkPathSnapshot(path: path, interruptionEpoch: epoch))
            }
            continuation.onTermination = { _ in
                monitor.cancel()
            }
            monitor.start(queue: DispatchQueue(label: "com.yeelinks.runner.path-monitor"))
        }
    }
    var pickerRecency: NewSessionPickerRecency { NewSessionPickerRecency(defaults: defaults) }
    var hasContent: Bool { account.credential != nil || !pairedHosts.isEmpty || hasSkippedFirstLaunch }
    func skipFirstLaunch() {
        guard !hasSkippedFirstLaunch else { return }
        hasSkippedFirstLaunch = true
        defaults.set(true, forKey: Self.skippedFirstLaunchKey)
    }
    var isLoadingDirectory: Bool { account.credential != nil && !hasAttemptedDirectory }
    var isDirectoryUnavailable: Bool { account.credential != nil && hasAttemptedDirectory && !hasLoadedDirectory }
    var isLoadingSessions: Bool {
        if let id = openSessionsHost, let host = computer(id) {
            return host.isLoadingOverview
        }
        return isLoadingDirectory
    }
    var sessionsComputerName: String? {
        if let id = openSessionsHost { return computer(id)?.computer.name }
        return (isLoadingDirectory || isDirectoryUnavailable) && (sessionsHost != nil || pendingLegacySessionsHost != nil) ? sessionsHostName : nil
    }
    var activePairingRunning: Bool { activePairingStore?.isRunning == true }
    var isDirectoryPollingActive: Bool { lifecycleActive }
    func localPairedAt(_ id: HostID) -> Date? { localDirectory.computers[id.rawValue]?.pairedAt }
    func computer(_ id: HostID) -> HostStore? { computers.first { $0.computer.id == id.rawValue } }
    var hosts: [DemoHost] {
        computers.map { host in
            let info = host.computer
            let connection: HostConnection = if host.state == .connected {
                switch host.activeRoute {
                case .lan: .lan
                case .tailscale: .tailscale
                case .relay, .none: .relay
                }
            } else {
                .offline
            }
            return DemoHost(id: HostID(rawValue: info.id), name: info.name, symbol: info.info.platform == "windows" ? "desktopcomputer" : info.name.contains("Book") ? "laptopcomputer" : "server.rack", platform: info.info.platform == "macos" ? "macOS" : info.info.platform.capitalized, version: info.info.runnerVersion, connection: connection, routes: [], key: info.fingerprint)
        }
    }
    var projects: [DemoProject] {
        computers.flatMap { host in
            guard let overview = host.overview else { return [DemoProject]() }
            let id = HostID(rawValue: host.computer.id)
            var values = overview.projects.map { DemoProject(id: ProjectID(host: id, local: $0.id), name: $0.name) }
            if overview.tabs.contains(where: { $0.project == nil }) || overview.missions.contains(where: { $0.project == nil }) {
                values.append(DemoProject(id: ProjectID(host: id, local: "__ungrouped"), name: AppLocale.string("Recents")))
            }
            return values
        }
    }
    var missions: [DemoMission] {
        computers.flatMap { host in
            let hostID = HostID(rawValue: host.computer.id)
            return (host.overview?.missions ?? []).map { mission in
                DemoMission(id: MissionID(host: hostID, local: mission.id), projectID: ProjectID(host: hostID, local: mission.project ?? "__ungrouped"), title: mission.title, crew: mission.crew, age: "", slots: mission.members.map {
                    DemoSlot(id: SlotID(host: hostID, local: mission.id + "-" + $0.handle), handle: $0.handle, sessionID: SessionID(host: hostID, local: $0.session), runtime: Runtime(key: host.overview?.sessions[$0.session]?.runtime))
                })
            }
        }
    }
    var sessions: [DemoSession] {
        computers.flatMap { host in
            guard let overview = host.overview else { return [DemoSession]() }
            let hostID = HostID(rawValue: host.computer.id)
            return overview.sessions.keys.sorted().map { key in
                let value = overview.sessions[key]!
                let mission = overview.missions.first { $0.members.contains { $0.session == key } || $0.shells.contains(key) }
                let member = mission?.members.first { $0.session == key }
                let tab = overview.tabs.first { $0.shells.contains(key) || $0.panes.sessionIDs.contains(key) }
                let kind: SessionKind = value.kind.effective == .shell ? .shell : member == nil ? .chat : .agent
                let isWorkingOrStarting = value.status.effective == .working || value.status.effective == .starting || host.isStartingSession(key)
                let state: SessionState = kind == .shell ? .shell(isWorkingOrStarting ? .working : [.stopped, .error].contains(value.status.effective) ? .stopped : .idle) : .agent(value.status.effective == .needsYou ? .needsYou : isWorkingOrStarting ? .working : [.stopped, .error].contains(value.status.effective) ? .stopped : .idle)
                let id = SessionID(host: hostID, local: key)
                return DemoSession(id: id, projectID: ProjectID(host: hostID, local: mission?.project ?? tab?.project ?? "__ungrouped"), missionID: mission.map { MissionID(host: hostID, local: $0.id) }, slotID: member.flatMap { member in mission.map { SlotID(host: hostID, local: $0.id + "-" + member.handle) } }, title: value.title, runtime: kind == .shell ? .shell : Runtime(key: value.runtime), avatarSeed: mission == nil ? value.chatAvatarSeed : nil, kind: kind, state: state, unread: host.isUnread(key), age: "", detail: value.reason?.effective == .approval ? AppLocale.string("Approval needed") : value.status.effective == .working ? AppLocale.string("Using tools") : Runtime(key: value.runtime).displayName)
            }
        }
    }
    var questions: [DemoQuestion] {
        computers.flatMap { host in
            let hostID = HostID(rawValue: host.computer.id)
            return (host.overview?.missions ?? []).flatMap { mission in mission.asks.map {
                DemoQuestion(id: InteractionID(host: hostID, local: $0.question), missionID: MissionID(host: hostID, local: mission.id), slotID: SlotID(host: hostID, local: mission.id + "-" + $0.from), text: $0.prompt, choices: $0.choices ?? [], answer: nil)
            } }
        }
    }
    func feed(for id: MissionID) -> [DemoFeedEvent] {
        computer(id.host)?.feedProjection(for: id.local).events ?? []
    }
    var feeds: [MissionID: [DemoFeedEvent]] {
        var result: [MissionID: [DemoFeedEvent]] = [:]
        for host in computers {
            let hostID = HostID(rawValue: host.computer.id)
            for mission in host.feeds.keys {
                result[MissionID(host: hostID, local: mission)] = host.feedProjection(for: mission).events
            }
        }
        return result
    }
    func hasUsableRelay(for fingerprint: String) -> Bool {
        guard account.credential != nil else { return false }
        return computer(HostID(rawValue: fingerprint))?.computer.relayHostID != nil
    }
    func revokedPinEligibility(for id: HostID) -> RevokedPinEligibility {
        guard hasUsableRelay(for: id.rawValue), let host = computer(id) else { return .unavailable }
        return host.computer.online ? .available : .relayOffline
    }
    private func dialRelayHostID(for fingerprint: String) -> String? {
        guard account.credential != nil else { return nil }
        if let liveID = computer(HostID(rawValue: fingerprint))?.computer.relayHostID {
            return liveID
        }
        // Cold-start hint only before the current account's directory has loaded.
        guard !hasLoadedDirectory else { return nil }
        return localDirectory.relayHostID(for: fingerprint, origin: account.service.canonicalOrigin)
    }
    func isMissingFromCurrentAccount(_ id: HostID) -> Bool {
        account.credential != nil && hasLoadedDirectory && isPaired(id) && computer(id)?.computer.relayHostID == nil
    }
    func hasLeftCurrentAccount(_ id: HostID) -> Bool {
        isMissingFromCurrentAccount(id) && (leftAccountHostIDs.contains(id) || localDirectory.relayHostID(for: id.rawValue, origin: account.service.canonicalOrigin) != nil)
    }
    var accountMembershipNotice: String? {
        guard account.credential != nil, hasLoadedDirectory else { return nil }
        let names = computers.compactMap { host -> String? in
            let id = HostID(rawValue: host.computer.id)
            guard host.pairing != nil, hasLeftCurrentAccount(id) else { return nil }
            return host.computer.name
        }
        guard !names.isEmpty else { return nil }
        if names.count == 1 {
            return AppLocale.string("\(names[0]) is no longer on this Runner account. Runner relay is unavailable.")
        }
        let joined = AppLocale.formatList(names)
        return AppLocale.string("\(joined) are no longer on this Runner account. Runner relay is unavailable.")
    }
    func availableRoutes(for id: HostID) -> [RouteKind] {
        localDirectory.configuredRoutes(for: id.rawValue, hasUsableRelay: hasUsableRelay(for: id.rawValue))
    }
    func effectiveRoutes(for id: HostID, includeColdStartRelay: Bool = false) -> [RouteKind] {
        localDirectory.effectiveRoutes(
            for: id.rawValue,
            globalOrder: defaultRouteOrder,
            hasUsableRelay: includeColdStartRelay ? dialRelayHostID(for: id.rawValue) != nil : hasUsableRelay(for: id.rawValue)
        )
    }
    private func heartbeatRoutes() -> TelemetryStore.Routes {
        var routes = TelemetryStore.Routes()
        var paired = Set<String>()
        for host in computers where host.pairing != nil {
            paired.insert(host.computer.fingerprint)
            if host.state == .connected, let route = host.activeRoute {
                routes.connected.insert(route)
            }
        }
        // A relay-only pairing remains local while signed out or using a different account origin.
        for fingerprint in localDirectory.computers.keys where !paired.contains(fingerprint) {
            guard !pendingOrphanDeletes.contains(fingerprint),
                  (try? account.keychain.computer(fingerprint: fingerprint)) != nil else { continue }
            paired.insert(fingerprint)
        }
        routes.paired = !paired.isEmpty
        for fingerprint in paired {
            routes.enabled.formUnion(effectiveRoutes(for: HostID(rawValue: fingerprint), includeColdStartRelay: true))
        }
        return routes
    }
    func routeOrder(for id: HostID) -> [RouteKind] {
        let policy = localDirectory.computers[id.rawValue]?.routeOverride
        let full: [RouteKind] = if let policy, !policy.useDefault, !policy.order.isEmpty {
            RouteKind.normalizePriority(policy.order)
        } else {
            RouteKind.normalizePriority(defaultRouteOrder)
        }
        return full.filter { RouteKind.supportedRoutes.contains($0) }
    }
    func isRouteDisabled(_ route: RouteKind, for id: HostID) -> Bool {
        localDirectory.computers[id.rawValue]?.routeOverride?.isDisabled(route) == true
    }
    private func recordDirectoryWrite(_ error: Error?) {
        directoryWriteRevision &+= 1
        if error != nil || directoryWriteError != nil {
            directoryWriteError = error?.localizedDescription
        }
    }
    private func saveDirectory(_ next: LocalComputerDirectory) throws {
        try localDirectoryStore.save(next)
        recordDirectoryWrite(nil)
    }
    private func queueDirectorySave(_ next: LocalComputerDirectory) {
        localDirectory = next
        directoryWriteRevision &+= 1
        let revision = directoryWriteRevision
        localDirectoryStore.enqueueSave(next) { [weak self] error in
            guard let self, self.directoryWriteRevision == revision else { return }
            self.recordDirectoryWrite(error)
        }
    }
    func routesTurnedOff(for id: HostID) -> Bool {
        guard isPaired(id), computer(id)?.state != .unknownDevice,
              let entry = localDirectory.computers[id.rawValue], let policy = entry.routeOverride else { return false }
        if policy.turnedOff { return true }
        let saved = localDirectory.configuredRoutes(for: id.rawValue, hasUsableRelay: entry.relay != nil || hasUsableRelay(for: id.rawValue))
        return !saved.isEmpty && saved.allSatisfy { policy.disabled.contains($0) }
    }
    func setRoutePolicy(_ policy: ComputerRoutePolicy, for id: HostID) throws {
        try ensureLocalDirectoryLoaded()
        var nextLocal = localDirectory
        var policy = policy
        let previousRoutes = effectiveRoutes(for: id)
        let configured = availableRoutes(for: id)
        if !previousRoutes.isEmpty, configured.allSatisfy({ policy.disabled.contains($0) }) {
            policy.turnedOff = true
        }
        try nextLocal.setRouteOverride(fingerprint: id.rawValue, policy: policy)
        guard nextLocal != localDirectory || directoryWriteError != nil else { return }
        let previous = localDirectory.computers[id.rawValue]
        let before = previous?.routeOverride ?? .init()
        let after = nextLocal.computers[id.rawValue]?.routeOverride ?? .init()
        let wasOpen = openSessionsHost == id
        if before.disabled != after.disabled || before.turnedOff != after.turnedOff {
            try saveDirectory(nextLocal)
            localDirectory = nextLocal
        } else {
            queueDirectorySave(nextLocal)
        }
        if wasOpen && sessionsHost != id { rememberSessionsHost(id) }
        computer(id)?.syncLocalMetadata(from: nextLocal.computers[id.rawValue])
        refreshChangedRoutes(for: id, from: previous)
        if routesTurnedOff(for: id) {
            invalidateChecks(for: id)
            computer(id)?.retire()
            return
        }
        guard effectiveRoutes(for: id) != previousRoutes else { return }
        computer(id)?.clearRecoverableError(includeAccountErrors: effectiveRoutes(for: id).contains { $0 != .relay })
        reconcileConnections()
        if let host = computer(id), host.isRunning {
            Task { await host.notifyPolicyChanged() }
        }
    }
    func manualRouteEditBaseline(for id: HostID, route: RouteKind) -> ManualRouteEditBaseline? {
        guard route != .relay,
              let host = computer(id),
              let pairing = host.pairing,
              host.state != .unknownDevice
        else { return nil }
        let key = DirectRouteKey(hostID: id, route: route)
        let entry = localDirectory.computers[id.rawValue]
        return ManualRouteEditBaseline(
            id: id,
            route: route,
            host: host,
            pairing: pairing,
            savedEndpoint: route == .lan ? host.lanEndpoint : host.tailscaleEndpoint,
            localLearned: route == .lan ? entry?.lan : entry?.tailscale,
            endpointRevision: routeEndpointRevision[key, default: 0],
            networkGeneration: networkGeneration,
            pairedAt: entry?.pairedAt,
            localDirectoryWasLoaded: localDirectoryLoaded
        )
    }
    func isManualRouteEditCurrent(_ baseline: ManualRouteEditBaseline) -> Bool {
        guard networkGeneration == baseline.networkGeneration,
              let expectedHost = baseline.host,
              let currentHost = computer(baseline.id),
              currentHost === expectedHost,
              currentHost.pairing == baseline.pairing,
              currentHost.state != .unknownDevice
        else { return false }
        let key = DirectRouteKey(hostID: baseline.id, route: baseline.route)
        guard routeEndpointRevision[key, default: 0] == baseline.endpointRevision else { return false }
        let currentSaved = baseline.route == .lan ? currentHost.lanEndpoint : currentHost.tailscaleEndpoint
        guard currentSaved == baseline.savedEndpoint else { return false }
        if baseline.localDirectoryWasLoaded {
            guard let entry = localDirectory.computers[baseline.id.rawValue] else { return false }
            let currentLearned = baseline.route == .lan ? entry.lan : entry.tailscale
            guard currentLearned == baseline.localLearned, entry.pairedAt == baseline.pairedAt else { return false }
        }
        return true
    }
    func verifyAndSaveManualDirectEndpoint(
        for id: HostID,
        route: RouteKind,
        address: String,
        port: String,
        baseline suppliedBaseline: ManualRouteEditBaseline? = nil
    ) async -> ManualRouteSaveResult {
        guard !Task.isCancelled else { return .cancelled }
        guard route != .relay else { return .invalid(.directRouteOnly) }
        let normalized = DirectEndpoint.normalizedAddress(address)
        if let message = DirectEndpoint.validateAddress(normalized, for: route) {
            return .invalid(.invalidAddress(message))
        }
        guard DirectEndpoint.normalizedAddress(normalized) == normalized else {
            return .invalid(.invalidAddress(
                route == .tailscale
                    ? AppLocale.string("Enter a valid MagicDNS hostname or Tailscale IP.")
                    : AppLocale.string("Enter a valid IPv4 address, IPv6 address, or hostname.")
            ))
        }
        guard let parsedPort = DirectEndpoint.parsePort(port) else {
            return .invalid(.invalidPort)
        }
        let candidate = DirectEndpoint(address: normalized, port: parsedPort)

        let initialBaseline: ManualRouteEditBaseline
        if let suppliedBaseline {
            guard suppliedBaseline.id == id, suppliedBaseline.route == route else { return .stale }
            if suppliedBaseline.localDirectoryWasLoaded,
               suppliedBaseline.pairedAt == nil,
               localDirectory.computers[id.rawValue] == nil {
                return .invalid(.notPaired)
            }
            guard isManualRouteEditCurrent(suppliedBaseline) else { return .stale }
            initialBaseline = suppliedBaseline
        } else {
            guard let host = computer(id), host.pairing != nil else { return .invalid(.notPaired) }
            guard host.state != .unknownDevice else { return .stale }
            guard let captured = manualRouteEditBaseline(for: id, route: route) else { return .invalid(.notPaired) }
            if captured.localDirectoryWasLoaded, localDirectory.computers[id.rawValue] == nil {
                return .invalid(.notPaired)
            }
            initialBaseline = captured
        }

        if !localDirectoryLoaded {
            do {
                try ensureLocalDirectoryLoaded()
            } catch {
                return .saveFailed(error.localizedDescription)
            }
            for host in computers {
                host.syncLocalMetadata(from: localDirectory.computers[host.computer.fingerprint])
            }
        }
        guard let entry = localDirectory.computers[id.rawValue] else {
            return initialBaseline.pairedAt == nil ? .invalid(.notPaired) : .stale
        }
        let baseline: ManualRouteEditBaseline
        if !initialBaseline.localDirectoryWasLoaded {
            computer(id)?.syncLocalMetadata(from: entry)
            let loadedEndpoint = route == .lan ? entry.lan?.endpoint : entry.tailscale?.endpoint
            if loadedEndpoint != initialBaseline.savedEndpoint {
                return .stale
            }
            baseline = ManualRouteEditBaseline(
                id: initialBaseline.id,
                route: initialBaseline.route,
                host: initialBaseline.host,
                pairing: initialBaseline.pairing,
                savedEndpoint: initialBaseline.savedEndpoint,
                localLearned: route == .lan ? entry.lan : entry.tailscale,
                endpointRevision: initialBaseline.endpointRevision,
                networkGeneration: initialBaseline.networkGeneration,
                pairedAt: entry.pairedAt,
                localDirectoryWasLoaded: true
            )
        } else {
            baseline = initialBaseline
        }

        guard networkAvailable else {
            return .verificationFailed(.unreachable(AppLocale.string("Network unavailable.")))
        }

        let key = DirectRouteKey(hostID: id, route: route)
        nextManualEditToken &+= 1
        let editToken = nextManualEditToken
        activeManualEditToken[key] = editToken

        let outcome = await directProbe(candidate, route, baseline.pairing)

        guard !Task.isCancelled else { return .cancelled }
        guard activeManualEditToken[key] == editToken,
              networkAvailable,
              isManualRouteEditCurrent(baseline)
        else { return .stale }

        guard case .reachable(let milliseconds) = outcome else {
            if candidate == savedEndpoint(key) {
                recordDirectProbe(outcome, endpoint: candidate, route: route, for: id, generation: baseline.networkGeneration)
            }
            return .verificationFailed(outcome)
        }

        var next = localDirectory
        do {
            try next.setManualEndpoint(fingerprint: id.rawValue, route: route, address: candidate.address, port: candidate.port)
        } catch let error as RoutePolicyError {
            return .invalid(error)
        } catch {
            return .saveFailed(error.localizedDescription)
        }
        do {
            try commitEndpoints(
                next,
                for: id,
                verifiedProbe: (route: route, endpoint: candidate, result: outcome, generation: baseline.networkGeneration)
            )
        } catch {
            return .saveFailed(error.localizedDescription)
        }
        return .saved(endpoint: candidate, milliseconds: milliseconds)
    }
    private func bumpEndpointRevisions(for id: HostID, routes: [RouteKind] = [.lan, .tailscale]) {
        for route in routes where route != .relay {
            routeEndpointRevision[DirectRouteKey(hostID: id, route: route), default: 0] &+= 1
        }
    }
    private func commitEndpoints(
        _ nextLocal: LocalComputerDirectory,
        for id: HostID,
        verifiedProbe: (route: RouteKind, endpoint: DirectEndpoint, result: DirectProbeResult, generation: UInt64)? = nil
    ) throws {
        try saveDirectory(nextLocal)
        let previous = localDirectory.computers[id.rawValue]
        localDirectory = nextLocal
        let current = nextLocal.computers[id.rawValue]
        let bumped = [RouteKind.lan, .tailscale].filter { route in
            let changed = route == .lan ? previous?.lan != current?.lan : previous?.tailscale != current?.tailscale
            return changed || verifiedProbe?.route == route
        }
        bumpEndpointRevisions(for: id, routes: bumped)
        if computer(id) == nil { hydrateRecoveredLocalComputers() }
        computer(id)?.syncLocalMetadata(from: current)
        refreshChangedRoutes(for: id, from: previous, skippingAutoProbeFor: verifiedProbe?.route)
        computer(id)?.clearRecoverableError(includeAccountErrors: effectiveRoutes(for: id).contains { $0 != .relay })
        reconcileConnections()
        if let host = computer(id), host.isRunning {
            Task { await host.notifyPolicyChanged() }
        }
        if let verifiedProbe {
            recordDirectProbe(
                verifiedProbe.result,
                endpoint: verifiedProbe.endpoint,
                route: verifiedProbe.route,
                for: id,
                generation: verifiedProbe.generation
            )
        }
    }
    func testDirectEndpoint(_ endpoint: DirectEndpoint, route: RouteKind, for id: HostID) async -> DirectProbeResult {
        guard networkAvailable else { return .unreachable(AppLocale.string("Network unavailable.")) }
        guard route != .relay, let host = computer(id), host.state != .unknownDevice,
              let pairing = host.pairing else { return .identityMismatch }
        return await directProbe(endpoint, route, pairing)
    }
    func testLANEndpoint(_ endpoint: DirectEndpoint, for id: HostID) async -> DirectProbeResult {
        await testDirectEndpoint(endpoint, route: .lan, for: id)
    }
    func testRelayRoute(for id: HostID) async -> DirectProbeResult {
        guard let credential = account.credential else {
            return .unreachable(AppLocale.string("Sign in to your Runner account to use Runner relay."))
        }
        guard let host = computer(id), let relayHostID = host.computer.relayHostID else {
            return .unreachable(AppLocale.string("This computer isn’t on this Runner account."))
        }
        if id == openSessionsHost && host.state == .connected && host.activeRoute == .relay {
            if let activeResult = await host.probeActiveRoute(.relay) {
                return activeResult
            }
        }
        let relayURL = account.identity?.relayUrl ?? account.service.origin.appendingPathComponent("relay/client")
        return await relayProbe(relayURL, relayHostID, credential, host.pairing)
    }
    func dialPlan(for fingerprint: String) -> RoutePlan {
        let relayHostID = dialRelayHostID(for: fingerprint)
        let ordered = localDirectory.effectiveRoutes(
            for: fingerprint,
            globalOrder: defaultRouteOrder,
            hasUsableRelay: relayHostID != nil
        )
        var targets: [DialTarget] = []
        for route in ordered {
            switch route {
            case .lan:
                if let endpoint = localDirectory.computers[fingerprint]?.lan?.endpoint {
                    targets.append(.lan(endpoint))
                }
            case .tailscale:
                if let endpoint = localDirectory.computers[fingerprint]?.tailscale?.endpoint {
                    targets.append(.tailscale(endpoint))
                }
            case .relay:
                if let credential = account.credential, let relayHostID {
                    let relayURL = account.identity?.relayUrl ?? account.service.origin.appendingPathComponent("relay/client")
                    targets.append(.relay(url: relayURL, hostID: relayHostID, credential: credential))
                }
            }
        }
        return RoutePlan(targets: targets)
    }
    func pairingDialPlan(for link: PairingLink) -> RoutePlan {
        var targets: [DialTarget] = []
        if let lan = link.lan {
            targets.append(.lan(DirectEndpoint(address: lan, port: link.port)))
        }
        if let tailscale = link.tailscale {
            targets.append(.tailscale(DirectEndpoint(address: tailscale, port: link.port)))
        }
        if let relayHostID = link.relayHostID,
           link.origin == account.service.canonicalOrigin,
           let credential = account.credential {
            let relayURL = account.identity?.relayUrl ?? account.service.origin.appendingPathComponent("relay/client")
            targets.append(.relay(url: relayURL, hostID: relayHostID, credential: credential))
        }
        return RoutePlan(targets: targets)
    }
    func pinPairingDialPlan(for fingerprint: String, relayHostID explicitRelayHostID: String? = nil) -> RoutePlan {
        guard let credential = account.credential,
              let relayHostID = explicitRelayHostID ?? dialRelayHostID(for: fingerprint)
        else {
            return RoutePlan(targets: [])
        }
        let relayURL = account.identity?.relayUrl ?? account.service.origin.appendingPathComponent("relay/client")
        return RoutePlan(targets: [.relay(url: relayURL, hostID: relayHostID, credential: credential)])
    }
    private func makeConnection(for info: AccountComputer) -> any CompanionConnection {
        if let customConnectionFactory {
            return customConnectionFactory(info, account.credential ?? "")
        }
        let fingerprint = info.fingerprint
        return HostClient(
            planProvider: { [weak self] in
                await MainActor.run { self?.dialPlan(for: fingerprint) ?? RoutePlan(targets: []) }
            },
            routeFactory: routeFactory ?? HostClient.defaultRouteFactory
        )
    }
    private func makePairingConnection(for link: PairingLink, info: AccountComputer) -> any CompanionConnection {
        if let customConnectionFactory {
            return customConnectionFactory(info, account.credential ?? "")
        }
        let fingerprint = link.fingerprint
        let hostID = HostID(rawValue: fingerprint)
        return HostClient(
            planProvider: { [weak self] in
                await MainActor.run {
                    guard let self else { return RoutePlan(targets: []) }
                    if self.activePairingHost == hostID {
                        return self.pairingDialPlan(for: link)
                    }
                    return self.dialPlan(for: fingerprint)
                }
            },
            routeFactory: routeFactory ?? HostClient.defaultRouteFactory
        )
    }
    private func makePinPairingConnection(for info: AccountComputer, relayHostID: String) -> any CompanionConnection {
        if let customConnectionFactory {
            return customConnectionFactory(info, account.credential ?? "")
        }
        let fingerprint = info.fingerprint
        let hostID = HostID(rawValue: fingerprint)
        return HostClient(
            planProvider: { [weak self] in
                await MainActor.run {
                    guard let self else { return RoutePlan(targets: []) }
                    if self.activePairingHost == hostID {
                        return self.pinPairingDialPlan(for: fingerprint, relayHostID: relayHostID)
                    }
                    return self.dialPlan(for: fingerprint)
                }
            },
            routeFactory: routeFactory ?? HostClient.defaultRouteFactory
        )
    }
    private func configureHostStore(_ store: HostStore) {
        let fingerprint = store.computer.fingerprint
        store.setViewingActive(sceneActive)
        store.syncLocalMetadata(from: localDirectory.computers[fingerprint])
        store.onRouteConnected = { [weak self] host, endpoint in
            self?.routeConnected(host, endpoint: endpoint)
        }
        store.onRouteDropped = { [weak self] host, route, denied in
            self?.routeDropped(host, route: route, denied: denied)
        }
        store.onWelcome = { [weak self] in
            guard let self, self.localDirectoryLoaded, self.localDirectory.computers[fingerprint] != nil else { return }
            let now = ISO8601DateFormatter().string(from: Date())
            guard self.localDirectory.computers[fingerprint]?.lastSeenAt != now else { return }
            var next = self.localDirectory
            next.computers[fingerprint]?.lastSeenAt = now
            self.queueDirectorySave(next)
        }
    }
    private func notifyOpenHostPolicyChanged() {
        guard active, let openID = openSessionsHost, let host = computer(openID), host.isRunning else { return }
        Task { await host.notifyPolicyChanged() }
    }
    func setActive(_ value: Bool) {
        if value && account.credential != activeCredential {
            handleCredentialChanged()
        }
        guard value != active || (value && account.credential != nil && !lifecycleActive) else { return }
        restartLifecycle(active: value)
    }
    func handleCredentialChanged() {
        guard account.credential != activeCredential else { return }
        let hadCredential = activeCredential != nil
        if hadCredential {
            cancelActivePairing()
            repairingSessionsHost = nil
            if case .pairing = pairingAttempt { pairingAttempt = .idle }
        }
        guard account.credential != nil else {
            let removed = leaveAccountDirectory()
            retireHosts(removed)
            notifyRunningHostsOfPolicyChange()
            if active {
                reconcileConnections()
                refreshVisibleRoutes()
            }
            return
        }

        resetDirectoryState()
        if hadCredential {
            retireHosts(computers)
            computers = []
            if sessionsHost != nil { clearSessionsHostPreservingPendingLegacy() }
        }
        // Signing in from account-free mode keeps the open direct connection through the merge.
        seedLocalComputersIfNeeded()
        if active {
            restartLifecycle(active: true)
            if !hadCredential { notifyOpenHostPolicyChanged() }
        }
    }
    private func resetDirectoryState() {
        activeCredential = account.credential
        resetReachability()
        relayFingerprints = []
        leftAccountHostIDs = []
        hasAttemptedDirectory = false
        hasLoadedDirectory = false
        directorySyncError = nil
    }
    private func leaveAccountDirectory() -> [HostStore] {
        for host in computers { host.feedImages.clear() }
        stopDirectoryPolling()
        resetDirectoryState()
        var kept: [HostStore] = []
        var removed: [HostStore] = []
        for host in computers {
            guard host.pairing != nil,
                  let entry = localDirectory.computers[host.computer.fingerprint], entry.hasDirect else {
                removed.append(host)
                continue
            }
            host.computer.relayHostID = nil
            host.computer.relayHostAliases = []
            host.computer.online = false
            host.computer.connectedAt = nil
            host.syncLocalMetadata(from: entry)
            host.clearRecoverableError(includeAccountErrors: true)
            kept.append(host)
        }
        computers = kept
        if let sessionsHost, computer(sessionsHost) == nil {
            clearSessionsHostPreservingPendingLegacy()
        }
        sanitizeNavigationPathAfterSignOut()
        return removed
    }
    private func retireHosts(_ hosts: [HostStore]) {
        for host in hosts {
            host.retire()
            trackPendingStop(host.pendingStopTask)
        }
    }
    private func notifyRunningHostsOfPolicyChange() {
        for host in computers where host.isRunning {
            Task { await host.notifyPolicyChanged() }
        }
    }
    private func stopDirectoryPolling() {
        lifecycle?.cancel()
        lifecycle = nil
        lifecycleToken += 1
        lifecycleActive = false
    }
    @discardableResult
    private func restartLifecycle(active value: Bool, backgroundSuspend: Bool = false) -> Task<Void, Never> {
        let activating = value && !active
        active = value
        if activating {
            networkAvailable = true
            resetReachability()
            startPathMonitor()
        } else if !value {
            stopPathMonitor()
            resetReachability()
        }
        updateSelectorTimer()
        let previous = lifecycle
        previous?.cancel()
        lifecycleToken += 1
        let token = lifecycleToken
        let willPoll = value && account.credential != nil
        lifecycleActive = willPoll
        if !value {
            let pairingStoreToStop = activePairingStore
            activePairingStore = nil
            activePairingHost = nil
            repairingSessionsHost = nil
            activePairingToken += 1
            if case .pairing = pairingAttempt { pairingAttempt = .idle }
            let openID = openSessionsHost
            var stopTasks: [Task<Void, Never>] = []
            if let pairingStoreToStop {
                stopTasks.append(pairingStoreToStop.beginStop(releaseState: true))
            }
            for host in computers {
                if host.isRunning {
                    let release = HostID(rawValue: host.computer.id) != openID
                    let cleanClose = backgroundSuspend && !release
                    stopTasks.append(host.beginStop(releaseState: release, cleanClose: cleanClose))
                } else {
                    if backgroundSuspend && HostID(rawValue: host.computer.id) == openID {
                        host.suspendTerminalsForBackground()
                    }
                    if let pending = host.pendingStopTask {
                        stopTasks.append(pending)
                    }
                }
            }
            stopTasks.append(contentsOf: pendingStops.values)
            let stopsDone = Task {
                await withTaskGroup(of: Void.self) { group in
                    for task in stopTasks {
                        group.addTask { await task.value }
                    }
                }
            }
            pendingStopsDone = stopsDone
            let task = Task { [weak self] in
                defer {
                    if let self, self.lifecycleToken == token {
                        self.lifecycleActive = false
                    }
                }
                await stopsDone.value
                await previous?.value
            }
            lifecycle = task
            return stopsDone
        }

        pendingStopsDone = nil
        let task = Task { [weak self] in
            defer {
                if let self, self.lifecycleToken == token {
                    self.lifecycleActive = false
                }
            }
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            self.account.retrySignOuts()
            guard !Task.isCancelled else { return }
            self.seedLocalComputersIfNeeded()
            if let openID = self.openSessionsHost, let openHost = self.computer(openID), !openHost.isRunning {
                let hasDirect = self.effectiveRoutes(for: openID).contains { $0 != .relay }
                if openHost.state == .localNetworkDenied || (hasDirect && (openHost.state == .notFound || openHost.state == .signedOut)) {
                    openHost.clearRecoverableError(includeAccountErrors: hasDirect)
                }
            }
            // A slow or failed directory call must not hold up the open computer this launch already knows.
            self.reconcileConnections()
            self.refreshVisibleRoutes()
            while !Task.isCancelled, self.active, self.account.credential != nil {
                await self.refreshComputers()
                guard !Task.isCancelled, self.active, self.account.credential != nil else { break }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        lifecycle = task
        return task
    }
    func probeConnections(for expectedHost: HostID? = nil) async {
        guard active, let openID = openSessionsHost else { return }
        if let expectedHost, expectedHost != openID { return }
        guard let host = computer(openID), !routesTurnedOff(for: openID) else { return }
        if host.isRunning {
            await host.probe()
            return
        }
        let hasDirect = effectiveRoutes(for: openID).contains { $0 != .relay }
        if host.state == .localNetworkDenied
            || host.state == .offline
            || host.state == .paused
            || host.state == .disconnected
            || (hasDirect && (host.state == .notFound || host.state == .signedOut)) {
            host.clearRecoverableError(includeAccountErrors: hasDirect)
            reconcileConnections()
        }
    }
    private func seedLocalComputersIfNeeded() {
        guard computers.isEmpty else { return }
        hydrateRecoveredLocalComputers()
    }
    private func hydrateRecoveredLocalComputers() {
        let origin: String? = account.credential != nil ? account.service.canonicalOrigin : nil
        var pairings: [String: PairedComputer] = [:]
        for fingerprint in localDirectory.computers.keys {
            if let paired = try? account.keychain.computer(fingerprint: fingerprint) {
                pairings[fingerprint] = paired
            }
        }
        let localHosts = localDirectory.merged(origin: origin, relayHosts: [], isPaired: { pairings[$0] != nil })
        guard !localHosts.isEmpty else { return }
        let existingFingerprints = Set(computers.map(\.computer.fingerprint))
        for info in localHosts where !existingFingerprints.contains(info.fingerprint) {
            let store = HostStore(
                computer: info,
                pairing: pairings[info.fingerprint],
                connection: makeConnection(for: info)
            )
            configureHostStore(store)
            computers.append(store)
        }
    }
    private func reconcileConnections() {
        let openID = openSessionsHost
        let pairingID = activePairingHost
        let targetID = pairingPresentation?.targetHost
        for host in computers {
            let id = HostID(rawValue: host.computer.id)
            if id == pairingID || id == openID { continue }
            if id == targetID && !host.isRunning && !host.hasCachedState { continue }
            host.retire()
        }
        guard active else { return }
        guard let openID, openID != pairingID, let openHost = computer(openID),
              openHost.pairing != nil else { return }
        let routes = effectiveRoutes(for: openID)
        let hasDirect = routes.contains { $0 != .relay }
        let hasOnlineRelay = routes.contains(.relay)
            && account.credential != nil
            && openHost.computer.online
            && openHost.computer.relayHostID != nil
        guard hasDirect || hasOnlineRelay else {
            if routes.isEmpty && openHost.isRunning {
                openHost.retire()
            }
            return
        }
        guard !openHost.isRunning, openHost.state != .localNetworkDenied else { return }
        var outgoingStops = Array(pendingStops.values) + computers.compactMap { $0 === openHost ? nil : $0.pendingStopTask }
        if let pairingStop = activePairingStore?.pendingStopTask { outgoingStops.append(pairingStop) }
        openHost.start(after: outgoingStops) { [weak self] in
            self?.active == true && self?.openSessionsHost == openID && self?.activePairingHost != openID
        }
    }
    private func stopHosts(_ hosts: [HostStore]) async {
        var tasks: [(UUID, Task<Void, Never>)] = []
        for host in hosts {
            let task: Task<Void, Never>? = if host.isRunning {
                host.beginStop(releaseState: true, forceConnectionStop: false)
            } else {
                host.pendingStopTask
            }
            if let task {
                let key = UUID()
                pendingStops[key] = task
                tasks.append((key, task))
            }
        }
        defer {
            for (key, _) in tasks {
                pendingStops.removeValue(forKey: key)
            }
        }
        for (_, task) in tasks {
            await task.value
        }
    }
    private func startPathMonitor() {
        guard pathTask == nil else { return }
        lastPath = nil
        let stream = pathUpdates()
        pathTask = Task { [weak self] in
            for await snapshot in stream {
                guard !Task.isCancelled, let self, self.active else { return }
                self.handlePathChange(snapshot)
            }
        }
    }
    private func stopPathMonitor() {
        connectionProbeTask?.cancel()
        connectionProbeTask = nil
        pathTask?.cancel()
        pathTask = nil
        lastPath = nil
        isCellularOnlyNetwork = false
    }
    private func handlePathChange(_ snapshot: NetworkPathSnapshot) {
        guard active, snapshot != lastPath else { return }
        let baseline = lastPath == nil
        lastPath = snapshot
        networkAvailable = snapshot.available
        isCellularOnlyNetwork = snapshot.available
            && snapshot.interfaces.contains(.cellular)
            && !snapshot.interfaces.contains(.wifi)
            && !snapshot.interfaces.contains(.wiredEthernet)
        if !baseline || !networkAvailable { resetReachability() }
        updateSelectorTimer()
        guard !baseline else { return }
        if networkAvailable {
            if let openID = openSessionsHost, let openHost = computer(openID), !openHost.isRunning {
                openHost.clearRecoverableError(includeAccountErrors: effectiveRoutes(for: openID).contains { $0 != .relay })
            }
            reconcileConnections()
            refreshDirectReachability()
        }
        scheduleConnectionProbe()
    }
    private func scheduleConnectionProbe() {
        connectionProbeTask?.cancel()
        guard let id = openSessionsHost else { return }
        connectionProbeTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.active, self.openSessionsHost == id else { return }
            if self.networkAvailable {
                await self.probeConnections(for: id)
            } else if let host = self.computer(id), host.state == .connected {
                await host.probe()
            }
        }
    }
    func handleForegroundReturn() {
        guard active else { return }
        resetReachability()
        scheduleConnectionProbe()
        refreshDirectReachability()
    }
    @discardableResult
    func beginBackgroundSuspend() -> Task<Void, Never> {
        if active {
            return restartLifecycle(active: false, backgroundSuspend: true)
        }
        return pendingStopsDone ?? Task {}
    }

    func suspend() async {
        let stops = beginBackgroundSuspend()
        let suspendedLifecycle = lifecycle
        await stops.value
        await suspendedLifecycle?.value
    }
    private func ensureLocalDirectoryLoaded() throws {
        guard !localDirectoryLoaded else { return }
        localDirectory = try localDirectoryStore.load()
        localDirectoryLoaded = true
    }
    func refreshComputers(retryDepth: Int = 0) async {
        guard let credential = account.credential else { return }
        if activeCredential != credential {
            handleCredentialChanged()
        }
        let generationBeforeFetch = pairingGeneration
        do {
            let directory = try await account.service.computers(credential)
            guard active, account.credential == credential, !Task.isCancelled else { return }
            if pairingGeneration != generationBeforeFetch {
                if retryDepth < 2 {
                    await refreshComputers(retryDepth: retryDepth + 1)
                }
                return
            }
            var cleanupError: String?
            do {
                try ensureLocalDirectoryLoaded()
            } catch {
                cleanupError = error.localizedDescription
            }
            let origin = account.service.canonicalOrigin
            let relayHosts = LocalComputerDirectory.selectRelayHosts(directory).filter { !$0.isSelf }
            let previousComputers = computers
            let relayFingerprintSet = Set(relayHosts.map(\.fingerprint))

            // A fingerprint rediscovered in the relay list (for example after re-enrollment) is not orphaned.
            pendingOrphanDeletes.subtract(relayFingerprintSet)

            // Detect desktop identity resets: same relay host_id now advertised under a new fingerprint.
            var orphaned = Set(localDirectory.orphanedFingerprints(origin: origin, relayHosts: relayHosts))
            for old in previousComputers where old.pairing != nil {
                guard !relayFingerprintSet.contains(old.computer.fingerprint),
                      let oldRelayID = old.computer.relayHostID,
                      relayHosts.contains(where: { $0.fingerprint != old.computer.fingerprint && $0.matchesRelayID(oldRelayID) })
                else { continue }
                orphaned.insert(old.computer.fingerprint)
            }
            let previousLocal = localDirectory
            var nextLocal = localDirectory
            var localChanged = false
            for fingerprint in orphaned.union(pendingOrphanDeletes) {
                do {
                    try account.keychain.deleteComputer(fingerprint: fingerprint)
                    pendingOrphanDeletes.remove(fingerprint)
                    leftAccountHostIDs.remove(HostID(rawValue: fingerprint))
                    if nextLocal.remove(fingerprint: fingerprint) {
                        localChanged = true
                    }
                } catch {
                    pendingOrphanDeletes.insert(fingerprint)
                    cleanupError = cleanupError ?? error.localizedDescription
                }
            }

            // Migrate persisted relay host_id keys to fingerprints now that a relay list succeeded.
            migratePersistedStores(relayHosts: relayHosts)

            // Look up Keychain pairings for every fingerprint in the relay list or local directory.
            var pairings: [String: PairedComputer] = [:]
            for fingerprint in relayFingerprintSet.union(nextLocal.computers.keys) where !pendingOrphanDeletes.contains(fingerprint) {
                if let paired = try account.keychain.computer(fingerprint: fingerprint) {
                    pairings[fingerprint] = paired
                }
            }

            if nextLocal.update(origin: origin, relayHosts: relayHosts, pairingFor: { pairings[$0] }, preserving: pendingOrphanDeletes) {
                localChanged = true
            }
            if localDirectoryLoaded && (localChanged || directoryWriteError != nil) {
                do {
                    try saveDirectory(nextLocal)
                    localDirectory = nextLocal
                } catch {
                    recordDirectoryWrite(error)
                }
            }

            let hadLoadedDirectory = hasLoadedDirectory
            let effectiveLocal = localDirectoryLoaded ? nextLocal : localDirectory
            let mergedHosts = effectiveLocal.merged(origin: origin, relayHosts: relayHosts, isPaired: { pairings[$0] != nil })
            relayFingerprints = relayFingerprintSet

            var next: [HostStore] = []
            var toStop: [HostStore] = []
            var policyNotifies: [HostStore] = []
            var nextLeftAccount: Set<HostID> = []
            for info in mergedHosts {
                let pairing = pairings[info.fingerprint]
                let hostID = HostID(rawValue: info.fingerprint)
                let previousMatch = previousComputers.first(where: { $0.computer.fingerprint == info.fingerprint })
                let matchesExisting: (HostStore) -> Bool = { existing in
                    guard existing.computer.fingerprint == info.fingerprint,
                          (existing.pairing != nil) == (pairing != nil)
                    else { return false }
                    if existing.computer.relayHostID == info.relayHostID {
                        return true
                    }
                    guard existing.isRunning || existing.state == .unknownDevice else { return false }
                    let previousEffectiveRelayID = existing.computer.relayHostID
                        ?? (!hadLoadedDirectory ? previousLocal.relayHostID(for: existing.computer.fingerprint, origin: origin) : nil)
                    return previousEffectiveRelayID == info.relayHostID || existing.lanEndpoint != nil || existing.tailscaleEndpoint != nil
                }
                if pairing != nil, info.relayHostID == nil {
                    let hadRelayBefore = previousMatch?.computer.relayHostID != nil
                        || previousLocal.relayHostID(for: info.fingerprint, origin: origin) != nil
                        || leftAccountHostIDs.contains(hostID)
                    if hadRelayBefore {
                        nextLeftAccount.insert(hostID)
                    }
                }
                if let existing = previousComputers.first(where: matchesExisting) {
                    let previousEffectiveRelayID = existing.computer.relayHostID
                        ?? (!hadLoadedDirectory ? previousLocal.relayHostID(for: existing.computer.fingerprint, origin: origin) : nil)
                    let nextEffectiveRelayID = info.relayHostID
                    let effectiveRelayChanged = previousEffectiveRelayID != nextEffectiveRelayID
                    let cameOnlineOnRelay = !existing.computer.online && info.online
                    existing.computer = info
                    existing.syncLocalMetadata(from: effectiveLocal.computers[info.fingerprint])
                    if !existing.isRunning && nextEffectiveRelayID != nil && (effectiveRelayChanged || cameOnlineOnRelay) && existing.state == .localNetworkDenied {
                        existing.clearRecoverableError()
                    }
                    next.append(existing)
                    if effectiveRelayChanged && existing.isRunning {
                        policyNotifies.append(existing)
                    }
                } else {
                    if let previous = previousMatch {
                        toStop.append(previous)
                    }
                    let client = makeConnection(for: info)
                    let store = HostStore(computer: info, pairing: pairing, connection: client)
                    configureHostStore(store)
                    next.append(store)
                }
            }
            for host in previousComputers where !next.contains(where: { $0 === host }) && !toStop.contains(where: { $0 === host }) {
                toStop.append(host)
            }
            let invalidActivePairings = orphaned.union(pendingOrphanDeletes)
            if let pairingID = activePairingHost, invalidActivePairings.contains(pairingID.rawValue) {
                if let pairingStore = activePairingStore {
                    pairingStore.onPairingFinished = nil
                    toStop.append(pairingStore)
                    activePairingStore = nil
                }
                activePairingHost = nil
                activePairingToken += 1
                if case .pairing = pairingAttempt {
                    pairingAttempt = .failed(.keyMismatch)
                }
            }
            computers = next
            leftAccountHostIDs = nextLeftAccount
            for previous in previousComputers where previous.pairing != nil {
                let id = HostID(rawValue: previous.computer.id)
                if !isPaired(id) { invalidateChecks(for: id) }
            }
            for host in next where host.pairing != nil {
                let id = HostID(rawValue: host.computer.id)
                if previousComputers.contains(where: { $0.computer.id == id.rawValue && $0.pairing != nil }) {
                    refreshChangedRoutes(for: id, from: previousLocal.computers[id.rawValue])
                } else {
                    refreshDirectReachability(for: id)
                }
            }
            if let repairID = repairingSessionsHost,
               computer(repairID) == nil || invalidActivePairings.contains(repairID.rawValue) {
                repairingSessionsHost = nil
            }
            rememberSessionsHost(openSessionsHost)
            hasAttemptedDirectory = true
            hasLoadedDirectory = true
            directorySyncError = cleanupError
            if !toStop.isEmpty {
                await stopHosts(toStop)
                guard active, account.credential == credential, !Task.isCancelled else { return }
            }
            for host in policyNotifies {
                Task { await host.notifyPolicyChanged() }
            }
            reconcileConnections()
        } catch let error as ServiceFailure {
            guard active, account.credential == credential, !Task.isCancelled else { return }
            if error.code == "unauthenticated" {
                account.removed()
                await stopSignedOutHosts()
                guard account.credential == nil else { return }
                notifyRunningHostsOfPolicyChange()
                if active { reconcileConnections() }
            } else {
                hasAttemptedDirectory = true
                directorySyncError = error.localizedDescription
                if let after = error.retryAfter { try? await Task.sleep(for: .seconds(after)) }
            }
        } catch {
            guard active, account.credential == credential, !Task.isCancelled else { return }
            hasAttemptedDirectory = true
            directorySyncError = error.localizedDescription
        }
    }
    private func migratePersistedStores(relayHosts: [AccountComputer]) {
        if let legacy = pendingLegacySessionsHost {
            if sessionsHost == nil, let match = relayHosts.first(where: { $0.matchesRelayID(legacy) }) {
                sessionsHost = HostID(rawValue: match.fingerprint)
            }
            pendingLegacySessionsHost = nil
        }
        let legacyKeys = sessionsOpen.keys.filter { !ComputerFingerprint.isValid($0) }
        if !legacyKeys.isEmpty {
            var matchedByFingerprint: [String: (preferredID: String?, keys: [String])] = [:]
            for key in legacyKeys {
                if let match = relayHosts.first(where: { $0.matchesRelayID(key) }) {
                    var group = matchedByFingerprint[match.fingerprint] ?? (preferredID: match.relayHostID, keys: [])
                    group.keys.append(key)
                    matchedByFingerprint[match.fingerprint] = group
                } else {
                    sessionsOpen.removeValue(forKey: key)
                }
            }
            for (fingerprint, group) in matchedByFingerprint {
                let ordered = Self.sortedLegacyKeys(group.keys, preferredID: group.preferredID)
                var merged = sessionsOpen[fingerprint] ?? [:]
                for key in ordered {
                    guard let value = sessionsOpen.removeValue(forKey: key) else { continue }
                    merged = Self.mergeSessionOpenFlags(existing: merged, incoming: value)
                }
                sessionsOpen[fingerprint] = merged
            }
            defaults.set(sessionsOpen, forKey: Self.openKey)
        }
        pickerRecency.migrate(relayComputers: relayHosts)
    }
    private static func sortedLegacyKeys(_ keys: [String], preferredID: String?) -> [String] {
        keys.sorted { lhs, rhs in
            let lhsPreferred = lhs == preferredID
            let rhsPreferred = rhs == preferredID
            if lhsPreferred != rhsPreferred { return lhsPreferred }
            switch (UInt64(lhs), UInt64(rhs)) {
            case (.some(let a), .some(let b)) where a != b: return a > b
            case (.some, .none): return true
            case (.none, .some): return false
            default: return lhs < rhs
            }
        }
    }
    private static func mergeSessionOpenFlags(
        existing: [String: Bool],
        incoming: [String: Bool]
    ) -> [String: Bool] {
        var merged = existing
        for key in incoming.keys.sorted() where merged[key] == nil {
            merged[key] = incoming[key]
        }
        return merged
    }
    private func stopSignedOutHosts() async {
        var toStop = leaveAccountDirectory()
        if let pairingStore = activePairingStore {
            pairingStore.onPairingFinished = nil
            toStop.append(pairingStore)
        }
        activePairingHost = nil
        activePairingStore = nil
        activePairingToken += 1
        repairingSessionsHost = nil
        pairingPresentation = nil
        pairingAttempt = .idle
        pendingPairingAfterSignIn = nil
        pendingComputerDiscoveryAfterSignIn = nil
        await stopHosts(toStop)
    }
    func signOut() async {
        guard case .signedOut(let revoke) = account.beginSignOut() else { return }
        await stopSignedOutHosts()
        for host in computers where account.credential == nil && host.isRunning {
            await host.notifyPolicyChanged()
        }
        if account.credential == nil && active && !computers.isEmpty {
            reconcileConnections()
        }
        await account.finishSignOut(revoke)
    }
    private func sanitizeNavigationPathAfterSignOut() {
        if !hasContent {
            path = []
            return
        }
        if let index = path.firstIndex(where: { destination in
            switch destination {
            case .settingsPage(.account):
                return true
            case .route(let id, let route):
                return route == .relay || computer(id) == nil
            case .host(let id):
                return computer(id) == nil
            case .mission(let id):
                return computer(id.host) == nil
            case .terminal(let id):
                return computer(id.host) == nil
            case .crew(let id):
                return computer(id.host) == nil
            case .slot(let slot):
                return computer(slot.host) == nil
            case .role(let id, _):
                return computer(id.host) == nil
            case .settings, .settingsPage:
                return false
            }
        }) {
            path.removeSubrange(index...)
        }
    }
    func presentPairing(target: HostID? = nil) {
        pairingAttempt = .idle
        pairingPresentation = PairingPresentation(start: .scanner, targetHost: target)
    }
    func presentPinPairing(target: HostID) {
        cancelActivePairing()
        pairingAttempt = .idle
        pairingPresentation = PairingPresentation(start: .pin(target), targetHost: target)
    }
    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "runner", url.host == "pair" else { return }
        pendingPairingAfterSignIn = nil
        pendingComputerDiscoveryAfterSignIn = nil
        if account.showingSignIn {
            account.cancel()
        }
        cancelActivePairing()
        pairingAttempt = .idle
        do {
            showLink(.link(parsed: try PairingLink.parse(url.absoluteString)), target: pairingPresentation?.targetHost)
        } catch {
            showLink(.link(error: error as? PairingLinkError ?? .invalidFormat), target: pairingPresentation?.targetHost)
        }
    }
    private func showLink(_ start: PairingPresentation.Start, target: HostID?) {
        var presentation = pairingPresentation ?? PairingPresentation()
        presentation.start = start
        presentation.targetHost = target
        presentation.revision += 1
        pairingPresentation = presentation
    }
    func switchPairingComputer(to link: PairingLink) {
        clearPairingAttempt()
        showLink(.link(parsed: link), target: nil)
    }
    func signInForPairing(_ link: PairingLink) {
        cancelActivePairing()
        pendingComputerDiscoveryAfterSignIn = nil
        pendingPairingAfterSignIn = (link: link, baselineEpoch: account.signInEpoch)
        pairingPresentation = nil
        account.signIn()
    }
    func signInToFindComputers() {
        pendingPairingAfterSignIn = nil
        pendingComputerDiscoveryAfterSignIn = account.signInEpoch
        account.signIn()
    }
    private var hasApplicablePendingPairingAfterSignIn: Bool {
        guard let pending = pendingPairingAfterSignIn,
              account.credential != nil,
              account.signInEpoch > pending.baselineEpoch
        else { return false }
        return true
    }
    private var hasApplicablePendingComputerDiscoveryAfterSignIn: Bool {
        guard let baselineEpoch = pendingComputerDiscoveryAfterSignIn,
              account.credential != nil,
              account.signInEpoch > baselineEpoch
        else { return false }
        return true
    }
    func applyPostSignInNavigation() {
        guard account.credential != nil else { return }
        let openComputers = !hasApplicablePendingPairingAfterSignIn && hasApplicablePendingComputerDiscoveryAfterSignIn
        pendingComputerDiscoveryAfterSignIn = nil
        path = openComputers ? [.settingsPage(.computers)] : []
    }
    func resumePendingPairingAfterSignIn() {
        guard let pending = pendingPairingAfterSignIn,
              account.credential != nil,
              account.signInEpoch > pending.baselineEpoch
        else { return }
        pendingPairingAfterSignIn = nil
        pairingAttempt = .idle
        pairingPresentation = PairingPresentation(
            start: .link(parsed: pending.link, error: nil),
            targetHost: nil
        )
    }
    func handleSignInDismissed() {
        if hasApplicablePendingPairingAfterSignIn {
            resumePendingPairingAfterSignIn()
        } else if !account.showingSignIn {
            pendingPairingAfterSignIn = nil
        }
        if !account.showingSignIn && !hasApplicablePendingComputerDiscoveryAfterSignIn {
            pendingComputerDiscoveryAfterSignIn = nil
        }
    }
    private func targetMismatch(for link: PairingLink, target: HostID?) -> PairingFailure? {
        if let target {
            let origin = account.service.canonicalOrigin
            let expectedName = computer(target)?.computer.name
                ?? localDirectory.computers[target.rawValue]?.name
                ?? target.rawValue
            guard link.fingerprint == target.rawValue else {
                return .targetMismatch(expectedName: expectedName)
            }
            if let relayHostID = link.relayHostID, link.origin == origin {
                if let targetComputer = computer(target)?.computer,
                   targetComputer.relayHostID != nil || !targetComputer.relayHostAliases.isEmpty {
                    guard targetComputer.matchesRelayID(relayHostID) else {
                        return .targetMismatch(expectedName: expectedName)
                    }
                } else if let localRelayID = localDirectory.relayHostID(for: target.rawValue, origin: origin) {
                    guard localRelayID == relayHostID else {
                        return .targetMismatch(expectedName: expectedName)
                    }
                }
            }
        }
        return nil
    }

    func routeUpdate(for link: PairingLink, target: HostID? = nil) -> RouteUpdate? {
        let id = HostID(rawValue: link.fingerprint)
        let host = computer(id)
        guard targetMismatch(for: link, target: target) == nil,
              host?.state != .unknownDevice,
              let entry = localDirectory.computers[link.fingerprint],
              host?.pairing != nil || (host == nil && (try? account.keychain.computer(fingerprint: link.fingerprint)) != nil)
        else { return nil }
        let relay: RouteUpdate.Relay?
        if let relayID = link.relayHostID {
            if account.service.canonicalOrigin != link.origin {
                relay = .unavailable
            } else if account.credential == nil {
                relay = .signIn
            } else if host?.computer.matchesRelayID(relayID) == true {
                relay = isRouteDisabled(.relay, for: id) ? .disabled : .active
            } else {
                relay = .unavailable
            }
        } else {
            relay = nil
        }
        return RouteUpdate(link: link, entry: entry, relay: relay)
    }

    func applyRouteUpdate(_ review: RouteUpdate, from link: PairingLink) throws {
        guard routeUpdate(for: link, target: pairingPresentation?.targetHost) == review else {
            throw RoutePolicyError.staleReview
        }
        var next = localDirectory
        try next.apply(review)
        guard next != localDirectory else { return }
        try commitEndpoints(next, for: review.id)
    }

    private enum PairingValidation {
        case ready(PairedComputer?)
        case failed(PairingFailure)
    }

    private func validateLinkPairing(for link: PairingLink, target: HostID? = nil) -> PairingValidation {
        if let mismatch = targetMismatch(for: link, target: target) { return .failed(mismatch) }
        let hasLAN = link.lan != nil
        let hasTailscale = link.tailscale != nil
        let hasDirect = hasLAN || hasTailscale
        let hasRelay = link.relayHostID != nil
        guard hasDirect || hasRelay else {
            return .failed(.noRelayRoute)
        }
        let origin = account.service.canonicalOrigin
        let originMatches = link.origin == origin
        if !hasDirect {
            guard originMatches else {
                return .failed(.wrongOrigin(link.origin))
            }
            guard account.credential != nil else {
                return .failed(.notSignedIn)
            }
        }
        let savedKey: PairedComputer?
        do {
            savedKey = try account.keychain.computer(fingerprint: link.fingerprint)
        } catch {
            return .failed(.saveFailed(rollbackFailed: false))
        }
        var existingStore = computer(HostID(rawValue: link.fingerprint))
        let alreadyPaired = savedKey != nil || existingStore?.pairing != nil
        if alreadyPaired && existingStore?.state != .unknownDevice {
            if existingStore == nil && savedKey != nil && !isLoadingDirectory {
                if !localDirectoryLoaded {
                    do {
                        try ensureLocalDirectoryLoaded()
                        hydrateRecoveredLocalComputers()
                        existingStore = computer(HostID(rawValue: link.fingerprint))
                    } catch {
                        return .failed(.saveFailed(rollbackFailed: false))
                    }
                }
                if existingStore == nil && localDirectory.computers[link.fingerprint] == nil {
                    return .failed(.orphanedSavedKey)
                }
            }
            return .failed(.alreadyPaired)
        }
        return .ready(savedKey)
    }
    func pairingValidationFailure(for link: PairingLink, target: HostID? = nil) -> PairingFailure? {
        if case .failed(let failure) = validateLinkPairing(for: link, target: target) {
            return failure
        }
        return nil
    }
    func forgetOrphanedSavedKeyAndPair(link: PairingLink, target: HostID? = nil) async {
        let id = HostID(rawValue: link.fingerprint)
        guard !isLoadingDirectory else {
            pairingAttempt = .failed(.alreadyPaired)
            return
        }
        let wasLoaded = localDirectoryLoaded
        do {
            try ensureLocalDirectoryLoaded()
        } catch {
            pairingAttempt = .failed(.saveFailed(rollbackFailed: false))
            return
        }
        if !wasLoaded {
            hydrateRecoveredLocalComputers()
        }
        guard computer(id) == nil, localDirectory.computers[id.rawValue] == nil else {
            pairingAttempt = .failed(.alreadyPaired)
            return
        }
        if activePairingHost == id {
            cancelActivePairing()
        }
        do {
            try account.keychain.deleteComputer(fingerprint: link.fingerprint)
            pendingOrphanDeletes.remove(link.fingerprint)
            leftAccountHostIDs.remove(id)
            pairingGeneration &+= 1
        } catch {
            pairingAttempt = .failed(.saveFailed(rollbackFailed: false))
            return
        }
        await pair(link: link, target: target)
    }
    static func isValidPIN(_ pin: String) -> Bool {
        pin.count == 6 && pin.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
    private func validatePinPairing(for id: HostID) -> PairingValidation {
        guard account.credential != nil else {
            return .failed(.notSignedIn)
        }
        let existingStore = computer(id)
        guard dialRelayHostID(for: id.rawValue) != nil else {
            return .failed(.wrongAccount)
        }
        let savedKey: PairedComputer?
        do {
            savedKey = try account.keychain.computer(fingerprint: id.rawValue)
        } catch {
            return .failed(.saveFailed(rollbackFailed: false))
        }
        let alreadyPaired = savedKey != nil || existingStore?.pairing != nil
        if alreadyPaired && existingStore?.state != .unknownDevice {
            return .failed(.alreadyPaired)
        }
        return .ready(savedKey)
    }
    func pinPairingValidationFailure(for id: HostID) -> PairingFailure? {
        if case .failed(let failure) = validatePinPairing(for: id) {
            return failure
        }
        return nil
    }
    func dismissPairing() {
        cancelActivePairing()
        pairingPresentation = nil
        pairingAttempt = .idle
        if repairingSessionsHost != nil {
            repairingSessionsHost = nil
            reconcileConnections()
        }
    }
    func clearPairingAttempt() {
        cancelActivePairing()
        pairingAttempt = .idle
    }
    private func cancelActivePairing() {
        activePairingToken += 1
        activePairingHost = nil
        if let store = activePairingStore {
            activePairingStore = nil
            store.onPairingFinished = nil
            store.retire()
            trackPendingStop(store.pendingStopTask)
        }
    }
    private func trackPendingStop(_ task: Task<Void, Never>?) {
        guard let task else { return }
        let key = UUID()
        pendingStops[key] = task
        Task { @MainActor [weak self] in
            await task.value
            self?.pendingStops.removeValue(forKey: key)
        }
    }
    func pair(pin: String, for id: HostID) async {
        guard Self.isValidPIN(pin) else {
            pairingAttempt = .failed(.wrongPin)
            return
        }
        let savedKey: PairedComputer?
        switch validatePinPairing(for: id) {
        case .ready(let existingKey):
            savedKey = existingKey
        case .failed(let validationFailure):
            pairingAttempt = .failed(validationFailure)
            return
        }
        let origin = account.service.canonicalOrigin
        let existing = computer(id)
        let wasRevoked = existing?.state == .unknownDevice
        guard let relayHostID = dialRelayHostID(for: id.rawValue)
        else {
            pairingAttempt = .failed(.wrongAccount)
            return
        }
        let displayName = existing?.computer.name ?? localDirectory.computers[id.rawValue]?.name ?? id.rawValue
        activePairingToken += 1
        let token = activePairingToken

        var prerequisites: [Task<Void, Never>] = []
        if let previousStore = activePairingStore {
            activePairingStore = nil
            previousStore.retire()
            if let stopTask = previousStore.pendingStopTask {
                prerequisites.append(stopTask)
            }
        }

        activePairingHost = id
        pairingAttempt = .pairing(fingerprint: id.rawValue, displayName: displayName)
        let isRepairingOpen = openSessionsHost == id
        if isRepairingOpen {
            if sessionsHost != id { rememberSessionsHost(id) }
            repairingSessionsHost = id
        }

        if let existing {
            if existing.isRunning {
                await existing.stop(preserveTerminalError: wasRevoked)
            } else {
                await existing.waitForStop()
            }
            guard activePairingToken == token else { return }
        }

        let targetInfo = AccountComputer(
            id: id.rawValue,
            relayHostID: relayHostID,
            relayHostAliases: existing?.computer.relayHostAliases ?? [],
            name: displayName,
            info: existing?.computer.info ?? localDirectory.computers[id.rawValue]?.info ?? .init(),
            fingerprint: id.rawValue,
            online: existing?.computer.online ?? true,
            connectedAt: existing?.computer.connectedAt,
            lastSeenAt: existing?.computer.lastSeenAt,
            isSelf: false
        )
        let relayRef = LocalComputerDirectory.RelayRef(hostID: relayHostID, origin: origin)

        let pairingStore = HostStore(
            computer: targetInfo,
            pairing: nil,
            connection: makePinPairingConnection(for: targetInfo, relayHostID: relayHostID)
        )
        configureHostStore(pairingStore)
        pairingStore.setSavePairing { [weak self] paired, welcome in
            guard let self else { throw KeychainStore.StoreError.invalidKey }
            try self.savePairedAtomically(
                paired,
                relay: relayRef,
                lan: nil,
                welcome: welcome,
                fallbackName: targetInfo.name,
                fallbackInfo: targetInfo.info
            )
        }
        pairingStore.onPairingFinished = { [weak self, weak pairingStore] succeeded, state, saveError in
            guard let self, let pairingStore else { return }
            self.finishPairing(
                token: token,
                id: id,
                mode: .pin,
                wasRevoked: wasRevoked,
                store: pairingStore,
                succeeded: succeeded,
                state: state,
                saveError: saveError
            )
        }
        activePairingStore = pairingStore
        pairingStore.start(secret: PairingSecret(mode: .pin, value: pin), reusing: savedKey, after: prerequisites) { [weak self] in
            self?.activePairingToken == token && self?.activePairingHost == id
        }
    }
    func pair(link: PairingLink, target: HostID? = nil) async {
        let explicitTarget = target ?? pairingPresentation?.targetHost
        if routeUpdate(for: link, target: explicitTarget) != nil {
            pairingAttempt = .idle
            showLink(.link(parsed: link), target: explicitTarget)
            return
        }
        let savedKey: PairedComputer?
        switch validateLinkPairing(for: link, target: explicitTarget) {
        case .ready(let existingKey):
            savedKey = existingKey
        case .failed(let validationFailure):
            pairingAttempt = .failed(validationFailure)
            return
        }
        let origin = account.service.canonicalOrigin
        let usableRelayID: String? = (account.credential != nil && link.origin == origin) ? link.relayHostID : nil
        let relayRef: LocalComputerDirectory.RelayRef? = if let relayID = link.relayHostID, link.origin == origin {
            .init(hostID: relayID, origin: origin)
        } else {
            nil
        }
        let initialLAN: DirectEndpoint? = link.lan.map { DirectEndpoint(address: $0, port: link.port) }
        let initialTailscale: DirectEndpoint? = link.tailscale.map { DirectEndpoint(address: $0, port: link.port) }
        guard initialLAN != nil || initialTailscale != nil || usableRelayID != nil else {
            pairingAttempt = .failed(link.relayHostID != nil ? .notSignedIn : .noRelayRoute)
            return
        }

        let id = HostID(rawValue: link.fingerprint)
        let displayName = link.displayName
        activePairingToken += 1
        let token = activePairingToken

        var prerequisites: [Task<Void, Never>] = []
        if let previousStore = activePairingStore {
            activePairingStore = nil
            previousStore.retire()
            if let stopTask = previousStore.pendingStopTask {
                prerequisites.append(stopTask)
            }
        }

        activePairingHost = id
        pairingAttempt = .pairing(fingerprint: link.fingerprint, displayName: displayName)
        let existing = computer(id)
        let wasRevoked = existing?.state == .unknownDevice
        let isRepairingOpen = openSessionsHost == id
        if isRepairingOpen {
            if sessionsHost != id { rememberSessionsHost(id) }
            repairingSessionsHost = id
        }

        if let existing {
            if existing.isRunning {
                await existing.stop(preserveTerminalError: wasRevoked)
            } else {
                await existing.waitForStop()
            }
            guard activePairingToken == token else { return }
        }

        let targetInfo = AccountComputer(
            id: link.fingerprint,
            relayHostID: existing?.computer.relayHostID,
            relayHostAliases: existing?.computer.relayHostAliases ?? [],
            name: link.name ?? existing?.computer.name ?? link.fingerprint,
            info: existing?.computer.info ?? .init(),
            fingerprint: link.fingerprint,
            online: true,
            connectedAt: existing?.computer.connectedAt,
            lastSeenAt: existing?.computer.lastSeenAt,
            isSelf: false
        )

        let pairingStore = HostStore(
            computer: targetInfo,
            pairing: nil,
            connection: makePairingConnection(for: link, info: targetInfo)
        )
        configureHostStore(pairingStore)
        pairingStore.setSavePairing { [weak self] paired, welcome in
            guard let self else { throw KeychainStore.StoreError.invalidKey }
            try self.savePairedAtomically(
                paired,
                relay: relayRef,
                lan: initialLAN,
                tailscale: initialTailscale,
                welcome: welcome,
                fallbackName: targetInfo.name,
                fallbackInfo: targetInfo.info
            )
        }
        let linkHadDirect = initialLAN != nil || initialTailscale != nil
        pairingStore.onPairingFinished = { [weak self, weak pairingStore] succeeded, state, saveError in
            guard let self, let pairingStore else { return }
            self.finishPairing(
                token: token,
                id: id,
                mode: .link,
                wasRevoked: wasRevoked,
                store: pairingStore,
                succeeded: succeeded,
                state: state,
                saveError: saveError,
                linkRelayHostID: usableRelayID,
                linkHadDirect: linkHadDirect
            )
        }
        activePairingStore = pairingStore
        pairingStore.start(secret: PairingSecret(mode: .link, value: link.secret), reusing: savedKey, after: prerequisites) { [weak self] in
            self?.activePairingToken == token && self?.activePairingHost == id
        }
    }
    // A pairing callback may beat SwiftUI's credential observer. Direct pairing needs no account.
    private var pairingCredentialIsCurrent: Bool {
        activeCredential == nil || activeCredential == account.credential
    }
    func savePairedAtomically(
        _ paired: PairedComputer,
        relay: LocalComputerDirectory.RelayRef?,
        lan: DirectEndpoint? = nil,
        tailscale: DirectEndpoint? = nil,
        welcome: Companion.Welcome?,
        fallbackName: String,
        fallbackInfo: AccountComputer.Info,
        seenAt: Date = Date()
    ) throws {
        guard pairingCredentialIsCurrent else { throw CancellationError() }
        // Refuse to overwrite an unreadable local directory with only the new entry.
        try ensureLocalDirectoryLoaded()
        let previousKey = try account.keychain.computer(fingerprint: paired.fingerprint)
        let previousLocal = localDirectory

        let welcomeName = welcome?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = !welcomeName.isEmpty ? welcomeName : fallbackName
        var resolvedInfo = fallbackInfo
        if let welcome {
            if !welcomeName.isEmpty { resolvedInfo.hostname = welcomeName }
            if !welcome.platform.isEmpty { resolvedInfo.platform = welcome.platform }
            if !welcome.runnerVersion.isEmpty { resolvedInfo.runnerVersion = welcome.runnerVersion }
        }
        let preservedPairedAt = previousKey?.pairedAt ?? paired.pairedAt
        let updatedPaired = PairedComputer(
            privateKey: paired.privateKey,
            publicKey: paired.publicKey,
            name: resolvedName,
            pairedAt: preservedPairedAt
        )

        var nextLocal = localDirectory
        let nowISO = ISO8601DateFormatter().string(from: seenAt)
        let initialSetup = nextLocal.computers[paired.fingerprint] == nil
        let initialLAN = lan ?? (initialSetup ? welcome?.lan : nil)
        let initialTailscale = tailscale ?? (initialSetup ? welcome?.tailscale : nil)
        nextLocal.upsert(
            fingerprint: paired.fingerprint,
            name: resolvedName,
            info: resolvedInfo,
            relay: relay,
            lan: initialLAN.flatMap { $0.isValid ? LearnedEndpoint(endpoint: $0) : nil },
            tailscale: initialTailscale.flatMap { $0.isValid ? LearnedEndpoint(endpoint: $0) : nil },
            pairedAt: preservedPairedAt,
            lastSeenAt: nowISO
        )

        try account.keychain.saveComputer(updatedPaired)
        do {
            try saveDirectory(nextLocal)
        } catch {
            var rollbackFailed = false
            do {
                if let previousKey {
                    try account.keychain.saveComputer(previousKey)
                } else {
                    try account.keychain.deleteComputer(fingerprint: paired.fingerprint)
                }
            } catch {
                rollbackFailed = true
            }
            localDirectory = previousLocal
            throw PairingSaveError(rollbackFailed: rollbackFailed)
        }
        localDirectory = nextLocal
        bumpEndpointRevisions(for: HostID(rawValue: paired.fingerprint))
        pendingOrphanDeletes.remove(paired.fingerprint)
        pairingGeneration &+= 1
    }
    private func finishPairing(
        token: UInt64,
        id: HostID,
        mode: PairMode,
        wasRevoked: Bool = false,
        store: HostStore,
        succeeded: Bool,
        state: ConnectionState?,
        saveError: PairingSaveError?,
        linkRelayHostID: String? = nil,
        linkHadDirect: Bool = false
    ) {
        guard activePairingToken == token, activePairingStore === store else { return }
        guard pairingCredentialIsCurrent else {
            handleCredentialChanged()
            return
        }
        activePairingHost = nil
        activePairingStore = nil
        store.onPairingFinished = nil
        if succeeded {
            // A link can pair a second computer that reconciliation immediately retires.
            if let route = store.activeRoute { telemetry.record(route) }
            let hadOpenHost = openSessionsHost != nil
            let wasRepairingOpen = repairingSessionsHost == id
            let listedRelayID = computers.first(where: { $0.computer.fingerprint == id.rawValue })?.computer.relayHostID
            if mode == .link {
                // Only promote the link's relay ID to live account membership when authenticated
                // Relay pairing succeeded; on a direct win, keep only directory-verified membership.
                if store.activeRoute == .relay || (store.activeRoute == nil && !linkHadDirect) {
                    store.computer.relayHostID = linkRelayHostID ?? listedRelayID ?? store.computer.relayHostID
                } else {
                    store.computer.relayHostID = listedRelayID
                }
            }
            store.syncLocalMetadata(from: localDirectory.computers[id.rawValue])
            if let index = computers.firstIndex(where: { $0.computer.fingerprint == id.rawValue }) {
                let replaced = computers[index]
                if wasRevoked && replaced !== store {
                    store.seedForInPlaceRepair(from: replaced)
                }
                computers[index] = store
                if replaced !== store {
                    replaced.retire()
                    trackPendingStop(replaced.pendingStopTask)
                }
            } else {
                computers.append(store)
            }
            if store.computer.relayHostID != nil {
                relayFingerprints.insert(id.rawValue)
                leftAccountHostIDs.remove(id)
            }
            pairingPresentation = nil
            pairingAttempt = .idle
            repairingSessionsHost = nil
            if mode == .pin && !wasRevoked {
                rememberSessionsHost(id)
                path = []
            } else if !hadOpenHost || wasRepairingOpen {
                rememberSessionsHost(id)
            } else if let openID = openSessionsHost, openID != sessionsHost {
                rememberSessionsHost(openID)
            }
            invalidateChecks(for: id)
            reconcileConnections()
            refreshDirectReachability(for: id)
            if store.isRunning {
                Task { await store.notifyPolicyChanged() }
            }
        } else {
            store.retire()
            trackPendingStop(store.pendingStopTask)
            if state == .signedOut {
                pendingComputerDiscoveryAfterSignIn = nil
                account.clearInvalidCredential()
                let removed = leaveAccountDirectory()
                retireHosts(removed)
                notifyRunningHostsOfPolicyChange()
                if active && !computers.isEmpty {
                    reconcileConnections()
                }
            }
            pairingAttempt = .failed(PairingFailure.from(mode: mode, state: state, saveError: saveError))
            if pairingPresentation == nil && repairingSessionsHost == id {
                repairingSessionsHost = nil
                reconcileConnections()
            }
        }
    }
    func forgetHost(_ id: HostID) async {
        guard let host = computer(id) else { return }
        invalidateChecks(for: id)
        if activePairingHost == id {
            cancelActivePairing()
        }
        if repairingSessionsHost == id {
            repairingSessionsHost = nil
        }
        if host.isRunning {
            await host.stop()
        } else {
            await host.waitForStop()
        }
        do {
            try account.keychain.deleteComputer(fingerprint: host.computer.fingerprint)
            invalidateChecks(for: id)
            bumpEndpointRevisions(for: id)
            pendingOrphanDeletes.remove(host.computer.fingerprint)
            leftAccountHostIDs.remove(id)
            pairingGeneration &+= 1
            host.forget()
            if account.credential == nil || (host.computer.relayHostID == nil && !relayFingerprints.contains(host.computer.fingerprint)) {
                computers.removeAll { $0 === host }
            }
            try ensureLocalDirectoryLoaded()
            var nextLocal = localDirectory
            if nextLocal.remove(fingerprint: host.computer.fingerprint) {
                localDirectory = nextLocal
                do {
                    try saveDirectory(nextLocal)
                } catch {
                    recordDirectoryWrite(error)
                }
            }
        } catch {
            directorySyncError = error.localizedDescription
        }
        if sessionsHost == id { rememberSessionsHost(nil) }
        if !hasContent { path = [] }
        reconcileConnections()
    }
    func isPaired(_ id: HostID) -> Bool { computer(id)?.pairing != nil }
    func host(_ id: HostID) -> DemoHost? { hosts.first { $0.id == id } }
    func project(_ id: ProjectID) -> DemoProject? { projects.first { $0.id == id } }
    func mission(_ id: MissionID) -> DemoMission? {
        guard let host = computer(id.host), let mission = host.mission(id.local) else { return nil }
        return DemoMission(
            id: id,
            projectID: ProjectID(host: id.host, local: mission.project ?? "__ungrouped"),
            title: mission.title,
            crew: mission.crew,
            age: "",
            slots: mission.members.map {
                DemoSlot(
                    id: SlotID(host: id.host, local: mission.id + "-" + $0.handle),
                    handle: $0.handle,
                    sessionID: SessionID(host: id.host, local: $0.session),
                    runtime: Runtime(key: host.overview?.sessions[$0.session]?.runtime)
                )
            }
        )
    }
    func session(_ id: SessionID) -> DemoSession? { sessions.first { $0.id == id } }
    func canAct(on id: HostID) -> Bool { active && computer(id)?.state == .connected }
    func pendingQuestions(for id: MissionID) -> [PendingMissionQuestion] {
        computer(id.host)?.pendingQuestions(for: id.local) ?? []
    }
    func openQuestion(for id: MissionID) -> DemoQuestion? {
        guard let first = pendingQuestions(for: id).first else { return nil }
        return DemoQuestion(
            id: first.question,
            missionID: id,
            slotID: SlotID(host: id.host, local: id.local + "-" + (first.sender ?? "")),
            text: first.prompt,
            choices: first.choices,
            answer: nil
        )
    }
    func openFreeQuestion(for id: MissionID) -> DemoQuestion? {
        guard let first = pendingQuestions(for: id).first(where: \.isFreeText) else { return nil }
        return DemoQuestion(
            id: first.question,
            missionID: id,
            slotID: SlotID(host: id.host, local: id.local + "-" + (first.sender ?? "")),
            text: first.prompt,
            choices: [],
            answer: nil
        )
    }
    // A running mission with an ask or an agent that needs you counts once, and so does each chat or terminal that needs you.
    func needsYouCount(_ id: HostID) -> Int {
        let sessions = self.sessions.filter { $0.id.host == id }
        let missions = self.missions.filter { mission in
            mission.id.host == id && computer(id)?.missionStopped(mission.id.local) != true
                && (openQuestion(for: mission.id) != nil || sessions.contains { $0.missionID == mission.id && $0.state.needsYou })
        }
        return missions.count + sessions.filter { $0.kind != .agent && $0.state.needsYou }.count
    }
    func answer(_ id: InteractionID, choice: String) async -> Bool {
        guard canAct(on: id.host), let host = computer(id.host),
              host.features.contains("answer") else { return false }
        guard let missionLocal = (host.overview?.missions ?? []).first(where: { mission in
            host.pendingQuestions(for: mission.id).contains { $0.question == id }
        })?.id,
              !host.missionStopped(missionLocal),
              !host.actingOnMission.contains(missionLocal),
              !host.archivingMissions.contains(missionLocal) else { return false }
        return await host.answer(mission: missionLocal, question: id.local, text: choice)
    }
    func dismissQuestion(_ id: InteractionID, in mission: MissionID) async -> Bool {
        guard canAct(on: id.host), let host = computer(id.host) else { return false }
        return await host.dismissQuestion(mission: mission.local, question: id.local)
    }
    func reopenQuestion(_ id: InteractionID, in mission: MissionID) async -> Bool {
        guard canAct(on: id.host), let host = computer(id.host) else { return false }
        return await host.reopenQuestion(mission: mission.local, question: id.local)
    }
    func post(to id: MissionID, text: String, recipient: SlotID?) async -> Bool {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, canAct(on: id.host), computer(id.host)?.features.contains("post") == true,
              computer(id.host)?.missionStopped(id.local) == false, computer(id.host)?.actingOnMission.contains(id.local) == false,
              computer(id.host)?.archivingMissions.contains(id.local) == false, let mission = mission(id), recipient == nil || mission.slots.contains(where: { $0.id == recipient }) else { return false }
        return await computer(id.host)?.post(mission: id.local, text: content, to: mission.slots.filter { $0.id == recipient }.map(\.handle)) ?? false
    }
    func setSceneActive(_ value: Bool) {
        guard value != sceneActive else { return }
        sceneActive = value
        updateSelectorTimer()
        for host in computers {
            host.setViewingActive(value)
        }
    }
    func markRead(_ destination: InboxDestination) {
        switch destination {
        case .mission(let id): computer(id.host)?.markMissionLocallyRead(id.local)
        case .session(let id): computer(id.host)?.markRead(id.local)
        }
    }
    func beginViewing(_ id: SessionID, token: UUID) {
        computer(id.host)?.beginViewing(id.local, token: token)
    }
    func endViewing(_ id: SessionID, token: UUID) {
        computer(id.host)?.endViewing(token: token)
    }
    var pairedHosts: [DemoHost] { hosts.filter { isPaired($0.id) } }
    var unpairedHosts: [DemoHost] { hosts.filter { !isPaired($0.id) } }
    var computersSummary: String {
        if isLoadingDirectory && pairedHosts.isEmpty { return AppLocale.string("Finding computers…") }
        if isDirectoryUnavailable && pairedHosts.isEmpty { return AppLocale.string("Unavailable") }
        if account.credential == nil && !pairedHosts.isEmpty {
            let hasLAN = pairedHosts.contains { computer($0.id)?.lanEndpoint != nil }
            let hasTailscale = pairedHosts.contains { computer($0.id)?.tailscaleEndpoint != nil }
            let suffix: String = switch (hasLAN, hasTailscale) {
            case (true, true): AppLocale.string("LAN & Tailscale")
            case (false, true): "Tailscale"
            default: AppLocale.string("LAN")
            }
            let pairedLabel = AppLocale.string("\(pairedHosts.count) paired")
            return "\(pairedLabel) · \(suffix)"
        }
        let paired = pairedHosts.count == 0 ? AppLocale.string("None paired") : AppLocale.string("\(pairedHosts.count) paired")
        guard !unpairedHosts.isEmpty else { return paired }
        let unpaired = AppLocale.string("\(unpairedHosts.count) not paired")
        return "\(paired) · \(unpaired)"
    }
    var needsPairing: Bool {
        pairedHosts.isEmpty && (hasLoadedDirectory || (account.credential == nil && hasSkippedFirstLaunch))
    }
    var openSessionsHost: HostID? {
        if let sessionsHost, isPaired(sessionsHost) || (repairingSessionsHost == sessionsHost && computer(sessionsHost) != nil) {
            return sessionsHost
        }
        return pairedHosts.first { host in
            guard let store = computer(host.id) else { return false }
            return !routesTurnedOff(for: host.id) && (store.computer.online || effectiveRoutes(for: host.id).contains { $0 != .relay })
        }?.id
    }
    func selectSessionsHost(_ id: HostID) {
        guard isPaired(id) else { return }
        if repairingSessionsHost != id { repairingSessionsHost = nil }
        if let host = computer(id), !host.isRunning, host.state == .localNetworkDenied {
            host.clearRecoverableError()
        }
        rememberSessionsHost(id)
        reconcileConnections()
    }
    private func rememberSessionsHost(_ id: HostID?) {
        sessionsHost = id
        pendingLegacySessionsHost = nil
        sessionsHostName = id.flatMap { computer($0)?.computer.name }
        defaults.set(id?.rawValue, forKey: "sessionsComputer.v1")
        defaults.set(sessionsHostName, forKey: "sessionsComputerName.v1")
    }
    private func clearSessionsHostPreservingPendingLegacy() {
        if pendingLegacySessionsHost != nil {
            sessionsHost = nil
        } else {
            rememberSessionsHost(nil)
        }
    }
    func revealProject(_ project: String, on id: HostID) {
        sidebarView = .projects
        setOpen(true, key: SessionsSection.projects.rawValue, on: id)
        setOpen(true, key: "project:\(project)", on: id)
    }
    func didDeleteProject(_ project: String, on id: HostID) {
        if sessionsOpen[id.rawValue]?.removeValue(forKey: "project:\(project)") != nil {
            defaults.set(sessionsOpen, forKey: Self.openKey)
        }
    }
    func isOpen(_ section: SessionsSection, on id: HostID) -> Bool { sessionsOpen[id.rawValue]?[section.rawValue] ?? true }
    func toggle(_ section: SessionsSection, on id: HostID) { setOpen(!isOpen(section, on: id), key: section.rawValue, on: id) }
    func isProjectOpen(_ project: String, on id: HostID) -> Bool {
        sessionsOpen[id.rawValue]?["project:\(project)"] ?? computer(id)?.projectStartsOpen(project) ?? false
    }
    func isProjectOpen(_ project: String, on id: HostID, defaultOpen: @autoclosure () -> Bool) -> Bool {
        sessionsOpen[id.rawValue]?["project:\(project)"] ?? defaultOpen()
    }
    func toggleProject(_ project: String, on id: HostID) { setOpen(!isProjectOpen(project, on: id), key: "project:\(project)", on: id) }
    func isLinkGroupOpen(_ tabID: String, on id: HostID) -> Bool {
        sessionsOpen[id.rawValue]?["linkGroup:\(tabID)"] ?? true
    }
    func setLinkGroupOpen(_ open: Bool, tabID: String, on id: HostID) {
        setOpen(open, key: "linkGroup:\(tabID)", on: id)
    }
    func toggleLinkGroup(_ tabID: String, on id: HostID) {
        setLinkGroupOpen(!isLinkGroupOpen(tabID, on: id), tabID: tabID, on: id)
    }
    @discardableResult
    func linkMission(
        _ missionID: String,
        to sessionID: String,
        on host: HostStore,
        inTab tabID: String? = nil,
        animateExpand: ((@MainActor () -> Void) -> Void)? = nil
    ) async -> Bool {
        let hostID = HostID(rawValue: host.computer.id)
        let fallbackTabID = tabID ?? host.chatTab(sessionID)?.id
        guard await host.linkMission(missionID, to: sessionID) else { return false }
        if let resolvedTabID = host.chatTab(sessionID)?.id ?? fallbackTabID, !isLinkGroupOpen(resolvedTabID, on: hostID) {
            if let animateExpand {
                animateExpand { self.setLinkGroupOpen(true, tabID: resolvedTabID, on: hostID) }
            } else {
                setLinkGroupOpen(true, tabID: resolvedTabID, on: hostID)
            }
        }
        return true
    }
    // A project's first-time state is kept when it's first shown, so it doesn't change with later activity.
    func rememberProjects(on id: HostID) {
        guard let host = computer(id) else { return }
        let existing = sessionsOpen[id.rawValue]
        let missing = host.orderedProjects.filter { existing?["project:\($0.id)"] == nil }
        guard !missing.isEmpty else { return }
        let sidebar = host.projectsSidebar
        var updated = existing ?? [:]
        for project in missing {
            updated["project:\(project.id)"] = sidebar.startsOpen(project.id)
        }
        sessionsOpen[id.rawValue] = updated
        defaults.set(sessionsOpen, forKey: Self.openKey)
    }
    private func setOpen(_ open: Bool, key: String, on id: HostID) {
        sessionsOpen[id.rawValue, default: [:]][key] = open
        defaults.set(sessionsOpen, forKey: Self.openKey)
    }
    func hasUsableEnabledRelay(for id: HostID) -> Bool {
        hasUsableRelay(for: id.rawValue) && effectiveRoutes(for: id).contains(.relay) && computer(id)?.computer.online == true
    }
    func verifiedReachableDirectRoutes(for id: HostID) -> Set<RouteKind> {
        Set(effectiveRoutes(for: id).filter { route in
            guard route != .relay else { return false }
            if isLive(.init(hostID: id, route: route)) { return true }
            if case .result(.reachable) = directReachability(for: id, route: route)?.state { return true }
            return false
        })
    }
    func standbyRoute(for id: HostID) -> RouteKind? {
        topologyPeerInput(for: id)?.standbyRoute
    }
    func isOffline(_ id: HostID) -> Bool {
        guard let host = computer(id) else { return true }
        if id == openSessionsHost {
            return host.state != .connected && !host.isReconnecting
        }
        return standbyRoute(for: id) == nil
    }
    func computerLatency(_ id: HostID) -> HostLatency? {
        guard id == openSessionsHost, let host = computer(id), host.state == .connected, let ms = host.latencyMs else { return nil }
        return HostLatency(milliseconds: ms)
    }
    func computerPillStatus(_ id: HostID?, now: Date = Date()) -> ComputerPillStatus {
        if isLoadingSessions { return ComputerPillStatus(text: AppLocale.string("Connecting…")) }
        if isDirectoryUnavailable && id == nil && pairedHosts.isEmpty { return ComputerPillStatus(text: AppLocale.string("Unavailable")) }
        guard let id else { return ComputerPillStatus(text: pairedHosts.isEmpty ? AppLocale.string("Pair a computer to start") : AppLocale.string("None online")) }
        guard let host = computer(id) else { return ComputerPillStatus(text: AppLocale.string("Offline")) }
        if routesTurnedOff(for: id) { return ComputerPillStatus(text: AppLocale.string("Turned off")) }
        if host.state == .unknownDevice { return ComputerPillStatus(text: AppLocale.string("Revoked")) }
        if host.state == .paused { return ComputerPillStatus(text: AppLocale.string("Paused")) }
        if host.state == .localNetworkDenied { return ComputerPillStatus(text: AppLocale.string("Local network off")) }
        if host.isReconnecting { return ComputerPillStatus(text: AppLocale.string("Reconnecting")) }
        guard host.state == .connected else { return ComputerPillStatus(text: Self.offline(seen: host.computer.lastSeenAt, now: now)) }
        let base = host.activeRoute?.shortLabel ?? AppLocale.string("Online")
        guard let latency = computerLatency(id) else { return ComputerPillStatus(text: base) }
        switch latency.tier {
        case .normal: return ComputerPillStatus(text: "\(base) · \(latency.label)")
        case .slow, .verySlow: return ComputerPillStatus(text: "\(base) · ", highlight: latency)
        }
    }
    func computerPillAccessibilityValue(_ id: HostID?) -> String {
        guard let id, !isLoadingSessions else { return "" }
        return computerLatency(id)?.spokenLabel ?? ""
    }
    func computerStatus(_ id: HostID, now: Date = Date(), counting: Bool = true, includeLatency: Bool = true) -> String {
        guard let host = computer(id) else { return AppLocale.string("Offline") }
        if routesTurnedOff(for: id) { return AppLocale.string("Turned off") }
        if host.state == .unknownDevice { return AppLocale.string("Revoked") }
        if host.state == .paused { return AppLocale.string("Paused") }
        if host.state == .localNetworkDenied { return AppLocale.string("Local network access off") }
        guard id == openSessionsHost else {
            if let preferred = standbyRoute(for: id) {
                return hasUsableEnabledRelay(for: id) ? AppLocale.string("Online") : AppLocale.string("Online · \(preferred.shortLabel)")
            }
            if host.computer.lastSeenAt == nil {
                if host.tailscaleEndpoint != nil && host.lanEndpoint == nil {
                    return AppLocale.string("Offline · Tailscale")
                }
                if host.lanEndpoint != nil && host.tailscaleEndpoint == nil {
                    return AppLocale.string("Offline · LAN")
                }
                if host.lanEndpoint != nil && host.tailscaleEndpoint != nil {
                    return AppLocale.string(LocalizedStringResource("computer.status.offline_direct", defaultValue: "Offline · Direct", comment: "Offline status for a computer with direct network routes"))
                }
            }
            return Self.offline(seen: host.computer.lastSeenAt, now: now)
        }
        if host.isReconnecting { return AppLocale.string("Reconnecting") }
        guard host.state == .connected else { return Self.offline(seen: host.computer.lastSeenAt, now: now) }
        var parts = [host.activeRoute?.shortLabel ?? AppLocale.string("Online")]
        if includeLatency, host.activeRoute != nil, let latency = computerLatency(id) {
            parts.append(latency.label)
        }
        let count = counting ? needsYouCount(id) : 0
        if count > 0 {
            parts.append(AppLocale.string("\(count) need you"))
        }
        return parts.joined(separator: " · ")
    }
    func relayFallbackSuffix(for id: HostID) -> String {
        guard let first = effectiveRoutes(for: id).first(where: { $0 != .relay }),
              case .result(let result) = directReachability(for: id, route: first)?.state else {
            return " · " + AppLocale.string(LocalizedStringResource("route.fallback.suffix", defaultValue: "fallback", comment: "Lowercase fallback suffix appended to Relay route status"))
        }
        if case .reachable = result {
            return " · " + AppLocale.string(LocalizedStringResource("route.fallback.suffix", defaultValue: "fallback", comment: "Lowercase fallback suffix appended to Relay route status"))
        }
        return " · " + AppLocale.string("\(first.shortLabel) offline")
    }
    func hostDetailStatus(_ id: HostID, now: Date = Date()) -> HostDetailStatus {
        guard let host = computer(id) else { return HostDetailStatus(onlineDot: false, text: AppLocale.string("Offline")) }
        if routesTurnedOff(for: id) { return HostDetailStatus(onlineDot: false, text: AppLocale.string("Turned off")) }
        let isOpen = id == openSessionsHost
        if isOpen && host.state == .connecting {
            let routes = effectiveRoutes(for: id)
            if routes.count == 1, let route = routes.first {
                return HostDetailStatus(onlineDot: false, text: AppLocale.string("Connecting · \(route.shortLabel)"))
            }
        }
        if isOpen && host.state == .connected {
            if let route = host.activeRoute {
                if let latencyMs = host.latencyMs {
                    let latency = HostLatency(milliseconds: latencyMs).label
                    return HostDetailStatus(onlineDot: true, text: AppLocale.string("Connected · \(route.shortLabel) · \(latency) · encrypted"), route: route)
                }
                return HostDetailStatus(onlineDot: true, text: AppLocale.string("Connected · \(route.shortLabel) · encrypted"), route: route)
            }
            return HostDetailStatus(onlineDot: true, text: AppLocale.string("Connected · relay · encrypted"))
        }
        if host.state == .paused {
            return HostDetailStatus(onlineDot: false, text: AppLocale.string("Paused · remote access off"))
        }
        if host.state == .localNetworkDenied {
            return HostDetailStatus(onlineDot: false, text: ConnectionState.localNetworkDenied.message)
        }
        if host.state.isTerminalError || host.state == .busy || host.state == .tooManyChannels {
            return HostDetailStatus(onlineDot: false, text: host.state.message)
        }
        if isOpen && host.isReconnecting {
            return HostDetailStatus(onlineDot: false, text: host.state.message)
        }
        if isMissingFromCurrentAccount(id), effectiveRoutes(for: id).isEmpty {
            let disabledDirects: [RouteKind] = [.lan, .tailscale].filter { route in
                let configured = route == .lan ? host.lanEndpoint != nil : host.tailscaleEndpoint != nil
                return configured && isRouteDisabled(route, for: id)
            }
            if disabledDirects.count == 2 {
                return HostDetailStatus(onlineDot: false, text: AppLocale.string("Not on this account · Direct routes disabled"))
            }
            if let only = disabledDirects.first {
                return HostDetailStatus(onlineDot: false, text: AppLocale.string("Not on this account · \(only.shortLabel) disabled"))
            }
            return HostDetailStatus(onlineDot: false, text: AppLocale.string("Not on this account"))
        }
        if !isOpen, standbyRoute(for: id) != nil {
            return HostDetailStatus(onlineDot: true, text: AppLocale.string("Online"))
        }
        return HostDetailStatus(onlineDot: false, text: Self.offline(seen: host.computer.lastSeenAt, now: now))
    }
    func hostDetailSessionCount(_ id: HostID) -> Int? {
        guard id == openSessionsHost, let overview = computer(id)?.overview else { return nil }
        return overview.sessions.count
    }
    func topologyPeerInput(for id: HostID) -> TopologyPeerInput? {
        guard let host = computer(id), let demo = self.host(id) else { return nil }
        let isOpen = id == openSessionsHost
        let isPaired = host.pairing != nil
        var configuredDirect: [RouteKind] = []
        if host.lanEndpoint != nil { configuredDirect.append(.lan) }
        if host.tailscaleEndpoint != nil { configuredDirect.append(.tailscale) }
        return TopologyPeerInput(
            id: id,
            name: demo.name,
            symbol: demo.symbol,
            isPaired: isPaired,
            isOpenSessionsHost: isOpen,
            state: host.state,
            activeRoute: (isOpen && host.state == .connected) ? host.activeRoute : nil,
            latencyMs: (isOpen && host.state == .connected) ? host.latencyMs : nil,
            onlineOnRelay: host.computer.online,
            hasUsableRelay: hasUsableRelay(for: id.rawValue),
            effectiveRoutes: isPaired ? effectiveRoutes(for: id) : [],
            configuredDirectRoutes: configuredDirect,
            lastSeenAt: host.computer.lastSeenAt,
            needsYouCount: isOpen ? needsYouCount(id) : 0,
            reachableDirectRoutes: verifiedReachableDirectRoutes(for: id),
            turnedOff: routesTurnedOff(for: id)
        )
    }
    func topologyInput(now: Date = Date()) -> TopologyInput {
        let peers = hosts.compactMap { topologyPeerInput(for: $0.id) }
        return TopologyInput(
            isSignedIn: account.credential != nil,
            isCellularOnly: isCellularOnlyNetwork,
            peers: peers,
            now: now
        )
    }
    func hostLinkPathState(for id: HostID) -> HostLinkPathState {
        guard let peer = topologyPeerInput(for: id) else { return .offline }
        return HostLinkPathState.resolve(peer: peer)
    }
    static func offline(seen: String?, now: Date) -> String {
        guard let seen, let date = AppLocale.parseISO8601(seen) else { return AppLocale.string("Offline") }
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 1 {
            return AppLocale.string("Offline · seen just now")
        }
        if minutes < 60 {
            return AppLocale.string("Offline · seen \(minutes) min ago")
        }
        if minutes < 24 * 60 {
            let hours = minutes / 60
            return AppLocale.string("Offline · seen \(hours) h ago")
        }
        let days = minutes / (24 * 60)
        return AppLocale.string("Offline · seen \(days) d ago")
    }
    func showSessions(for id: HostID) {
        selectSessionsHost(id)
        path = []
    }
    func pairComputer() { presentPairing() }
    func terminal(for id: SessionID) -> TerminalSession? { computer(id.host)?.terminal(id.local) }
    static func feedTime(
        _ value: String,
        timeZone: TimeZone? = nil,
        locale: Locale? = nil
    ) -> String {
        guard let date = AppLocale.parseISO8601(value) else { return "" }
        return AppLocale.shortTime(from: date, timeZone: timeZone, locale: locale)
    }
    static func feedSender(_ from: String) -> String? {
        switch from {
        case "human": "you"
        case "router", "system", "runner", "": nil
        default: from
        }
    }
    static func feedTarget(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != "router", trimmed != "human" else { return nil }
        return trimmed
    }
    static func feedSignal(
        signal: String,
        payload: JSONValue,
        defaultSender: String?,
        defaultTarget: String?,
        allowLegacyMissionGoal: Bool = true
    ) -> (text: String, kind: String?, sender: String?, target: String?) {
        guard !payload.isEmptySignalPayload else { return (signal, "SIGNAL", defaultSender, defaultTarget) }
        switch signal {
        case "mission_goal" where allowLegacyMissionGoal:
            if let text = payload.nonEmptyString("text") { return (text, nil, "you", nil) }
        case "feedEntryTooLarge":
            if let message = payload.nonEmptyString("message") { return (message, "SIGNAL", defaultSender, nil) }
        case "mission_warning":
            if let message = payload.nonEmptyString("message") { return (AppLocale.string("Warning: \(message)"), "SIGNAL", defaultSender, nil) }
        case "mission_start":
            if let title = payload.nonEmptyString("title") { return (AppLocale.string("Mission started: \(title)"), "SIGNAL", defaultSender, nil) }
            if let summary = payload.signalSummary { return (AppLocale.string("Mission started (\(summary))"), "SIGNAL", defaultSender, nil) }
        case "mission_stopped":
            if let summary = payload.signalSummary { return (AppLocale.string("Mission stopped (\(summary))"), "SIGNAL", defaultSender, nil) }
        case "mission_reopened":
            if let summary = payload.signalSummary { return (AppLocale.string("Mission reopened (\(summary))"), "SIGNAL", defaultSender, nil) }
        case "role_joined":
            if let handle = payload.nonEmptyString("handle") {
                let text = payload.nonEmptyString("runtime").map { AppLocale.string("@\(handle) joined (\($0))") } ?? AppLocale.string("@\(handle) joined")
                return (text, "SIGNAL", defaultSender, nil)
            }
        case "role_removed":
            if let handle = payload.nonEmptyString("handle") { return (AppLocale.string("@\(handle) left"), "SIGNAL", defaultSender, nil) }
        case "slot_restarted":
            if let handle = payload.nonEmptyString("handle") {
                return (AppLocale.string("@\(handle) restarted (fresh conversation, brief re-sent)"), "SIGNAL", defaultSender, nil)
            }
        case "session_interrupted":
            if let detail = payload.nonEmptyString("message") ?? payload.nonEmptyString("reason") ?? payload.signalSummary {
                let text = defaultSender == nil
                    ? AppLocale.string("Session interrupted (\(detail))")
                    : AppLocale.string("Interrupted mid-turn (\(detail))")
                return (text, "SIGNAL", defaultSender, defaultTarget)
            }
            let base = defaultSender == nil ? AppLocale.string("Session interrupted") : AppLocale.string("Interrupted mid-turn")
            return (base, "SIGNAL", defaultSender, defaultTarget)
        default:
            break
        }
        if let message = payload.nonEmptyString("message") ?? payload.nonEmptyString("text") {
            return ("\(signal): \(message)", "SIGNAL", defaultSender, defaultTarget)
        }
        if let summary = payload.signalSummary {
            return ("\(signal): \(summary)", "SIGNAL", defaultSender, defaultTarget)
        }
        return (signal, "SIGNAL", defaultSender, defaultTarget)
    }
    private func savePreferences() { if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.preferencesKey) } }
    private func saveAppearance() { if let data = try? JSONEncoder().encode(appearance) { defaults.set(data, forKey: Self.appearancePreferencesKey) } }
}
private extension JSONValue {
    func nonEmptyString(_ key: String) -> String? {
        guard case .object(let fields) = self, case .string(let value) = fields[key],
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
    var isEmptySignalPayload: Bool { signalSummary == nil }
    var signalSummary: String? {
        switch self {
        case .object(let fields):
            let pairs = fields.keys.sorted().compactMap { key -> String? in
                guard let value = fields[key]?.inlineSummary else { return nil }
                return "\(key): \(value)"
            }
            return pairs.isEmpty ? nil : pairs.joined(separator: ", ")
        default:
            return inlineSummary
        }
    }
    var inlineSummary: String? {
        switch self {
        case .null: return nil
        case .bool(let v): return v ? "true" : "false"
        case .integer(let v): return String(v)
        case .unsigned(let v): return String(v)
        case .number(let v): return String(v)
        case .string(let v):
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .array(let items):
            let values = items.map { $0.inlineSummary ?? "null" }
            return items.isEmpty ? nil : "[\(values.joined(separator: ", "))]"
        case .object(let fields):
            let pairs = fields.keys.sorted().compactMap { key -> String? in
                guard let value = fields[key]?.inlineSummary else { return nil }
                return "\(key): \(value)"
            }
            return pairs.isEmpty ? nil : "{\(pairs.joined(separator: ", "))}"
        }
    }
}
extension Companion.Pane {
    var sessionIDs: [String] {
        switch self { case .leaf(let id): id.map { [$0] } ?? []; case .split(_, _, let a, let b): a.sessionIDs + b.sessionIDs; case .unknown: [] }
    }
}

extension Hosts {
    func setRouteSurface(_ surface: RouteStatusSurface, visible: Bool) {
        if visible {
            guard visibleSurfaces.insert(surface).inserted else { return }
            switch surface {
            case .detail(let id): refreshDirectReachability(for: id, staleAfter: 10)
            case .computers, .selector: refreshDirectReachability(staleAfter: 10)
            }
        } else {
            visibleSurfaces.remove(surface)
        }
        if surface == .selector { updateSelectorTimer() }
    }

    private func refreshVisibleRoutes() {
        if visibleSurfaces.contains(.computers) || visibleSurfaces.contains(.selector) {
            refreshDirectReachability()
        } else {
            if let id = openSessionsHost { refreshDirectReachability(for: id) }
            for case .detail(let id) in visibleSurfaces { refreshDirectReachability(for: id) }
        }
    }

    private var shouldRetrySelector: Bool {
        active && sceneActive && networkAvailable && visibleSurfaces.contains(.selector)
    }

    private func updateSelectorTimer() {
        guard shouldRetrySelector else {
            selectorRetryTask?.cancel()
            selectorRetryTask = nil
            return
        }
        guard selectorRetryTask == nil else { return }
        selectorRetryTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.retryUnreachableRoutes()
            }
        }
    }

    func retryUnreachableRoutes() {
        guard shouldRetrySelector else { return }
        for host in pairedHosts where host.id != openSessionsHost && hostLinkPathState(for: host.id) == .offline {
            for route in effectiveRoutes(for: host.id) where route != .relay {
                switch directReachability(for: host.id, route: route)?.state {
                case .result(.unreachable), .result(.timedOut):
                    enqueueCheck(.init(hostID: host.id, route: route))
                default:
                    continue
                }
            }
        }
    }

    private func resetReachability() {
        networkGeneration &+= 1
        for check in directChecks.values { check.task?.cancel() }
        directChecks.removeAll()
        pendingChecks.removeAll()
    }

    private func invalidateCheck(_ key: DirectRouteKey) {
        directChecks.removeValue(forKey: key)?.task?.cancel()
        pendingChecks.removeAll { $0 == key }
    }

    private func invalidateChecks(for id: HostID) {
        for route in [RouteKind.lan, .tailscale] { invalidateCheck(.init(hostID: id, route: route)) }
    }

    private func refreshChangedRoutes(
        for id: HostID,
        from prior: LocalComputerDirectory.Entry?,
        skippingAutoProbeFor verifiedRoute: RouteKind? = nil
    ) {
        let current = localDirectory.computers[id.rawValue]
        for route in [RouteKind.lan, .tailscale] {
            let changed = route == .lan ? prior?.lan != current?.lan : prior?.tailscale != current?.tailscale
            let wasDisabled = prior?.routeOverride?.isDisabled(route) == true
            guard changed || wasDisabled != isRouteDisabled(route, for: id) else { continue }
            let key = DirectRouteKey(hostID: id, route: route)
            invalidateCheck(key)
            if route != verifiedRoute {
                enqueueCheck(key)
            }
        }
    }

    private func savedEndpoint(_ key: DirectRouteKey) -> DirectEndpoint? {
        guard key.route != .relay, let host = computer(key.hostID), host.pairing != nil,
              !isRouteDisabled(key.route, for: key.hostID) else { return nil }
        return key.route == .lan ? host.lanEndpoint : host.tailscaleEndpoint
    }

    private func isLive(_ key: DirectRouteKey) -> Bool {
        guard key.hostID == openSessionsHost, let host = computer(key.hostID) else { return false }
        return host.state == .connected && host.activeRoute == key.route
    }

    func directReachability(for id: HostID, route: RouteKind) -> DirectReachabilityRecord? {
        let key = DirectRouteKey(hostID: id, route: route)
        guard networkAvailable, let record = directChecks[key]?.record,
              record.networkGeneration == networkGeneration, record.endpoint == savedEndpoint(key) else { return nil }
        return record
    }

    func refreshDirectReachability(for id: HostID? = nil, staleAfter: TimeInterval? = nil) {
        guard active, networkAvailable else { return }
        let ids = id.map { [$0] } ?? pairedHosts.map(\.id)
        for id in ids {
            for route in effectiveRoutes(for: id) where route != .relay {
                if let record = directReachability(for: id, route: route) {
                    guard let staleAfter, record.state != .checking else { continue }
                    if case .result(.reachable) = record.state, let checked = record.checkedAt,
                       checked.duration(to: .now) < .seconds(staleAfter) { continue }
                }
                enqueueCheck(.init(hostID: id, route: route))
            }
        }
    }

    private func enqueueCheck(_ key: DirectRouteKey) {
        guard active, networkAvailable, let endpoint = savedEndpoint(key), !isLive(key) else { return }
        invalidateCheck(key)
        nextDirectToken &+= 1
        directChecks[key] = DirectCheck(token: nextDirectToken, record: .init(
            endpoint: endpoint, networkGeneration: networkGeneration, checkedAt: nil, state: .checking
        ))
        pendingChecks.append(key)
        startPendingChecks()
    }

    private func startPendingChecks() {
        while inFlightChecks < 4, !pendingChecks.isEmpty {
            let key = pendingChecks.removeFirst()
            guard let check = directChecks[key], let pairing = computer(key.hostID)?.pairing else { continue }
            let record = check.record
            // Cancelled probes keep their slot until the transport has really returned.
            inFlightChecks += 1
            directChecks[key]?.task = Task { [weak self, directProbe] in
                defer {
                    self?.inFlightChecks -= 1
                    self?.startPendingChecks()
                }
                guard !Task.isCancelled else { return }
                let result = await directProbe(record.endpoint, key.route, pairing)
                guard let self, !Task.isCancelled, self.directChecks[key]?.token == check.token,
                      !self.isLive(key) else { return }
                self.directChecks[key]?.task = nil
                self.recordDirectProbe(result, endpoint: record.endpoint, route: key.route, for: key.hostID, generation: record.networkGeneration)
            }
        }
    }

    func recordDirectProbe(_ result: DirectProbeResult, endpoint: DirectEndpoint, route: RouteKind, for id: HostID, generation: UInt64) {
        let key = DirectRouteKey(hostID: id, route: route)
        guard active, networkAvailable, networkGeneration == generation, endpoint == savedEndpoint(key) else { return }
        invalidateCheck(key)
        nextDirectToken &+= 1
        directChecks[key] = DirectCheck(token: nextDirectToken, record: .init(
            endpoint: endpoint, networkGeneration: generation, checkedAt: .now, state: .result(result)
        ))
        if case .reachable = result, id == openSessionsHost, computer(id)?.state == .offline {
            scheduleConnectionProbe()
        }
    }

    private func routeConnected(_ host: HostStore, endpoint: DirectEndpoint?) {
        let id = HostID(rawValue: host.computer.id)
        guard id == openSessionsHost, host === computer(id) else { return }
        if host.pairing != nil, host.state == .connected, let route = host.activeRoute {
            telemetry.record(route)
        }
        if let route = host.activeRoute, route != .relay {
            let key = DirectRouteKey(hostID: id, route: route)
            if let endpoint, endpoint == savedEndpoint(key) {
                recordDirectProbe(.reachable(milliseconds: host.latencyMs ?? 0), endpoint: endpoint, route: route, for: id, generation: networkGeneration)
            } else if directChecks[key]?.record.state == .checking {
                invalidateCheck(key)
            }
        }
        refreshDirectReachability(for: id)
    }

    private func routeDropped(_ host: HostStore, route: RouteKind, denied: Bool) {
        let id = HostID(rawValue: host.computer.id)
        guard route != .relay, id == openSessionsHost, host === computer(id) else { return }
        let key = DirectRouteKey(hostID: id, route: route)
        invalidateCheck(key)
        if denied, route == .lan, let endpoint = savedEndpoint(key) {
            recordDirectProbe(.localNetworkDenied, endpoint: endpoint, route: route, for: id, generation: networkGeneration)
        }
    }
}
