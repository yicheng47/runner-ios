import Darwin
import Foundation

enum RouteKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case lan
    case tailscale
    case relay

    var id: Self { self }

    static let defaultPriority: [RouteKind] = [.lan, .tailscale, .relay]
    /// All Phase 2b routes dialed and presented.
    static let supportedRoutes: [RouteKind] = [.lan, .tailscale, .relay]

    static func normalizePriority(_ order: [RouteKind]) -> [RouteKind] {
        var out: [RouteKind] = []
        out.reserveCapacity(defaultPriority.count)
        for route in order where !out.contains(route) {
            out.append(route)
        }
        for route in defaultPriority where !out.contains(route) {
            out.append(route)
        }
        return out
    }

    var shortLabel: String {
        switch self {
        case .lan: AppLocale.string("LAN")
        case .tailscale: "Tailscale"
        case .relay: AppLocale.string("Relay")
        }
    }

    var title: String {
        switch self {
        case .lan: AppLocale.string("Local network")
        case .tailscale: "Tailscale"
        case .relay: AppLocale.string("Runner relay")
        }
    }
}

struct DirectEndpoint: Codable, Equatable, Hashable, Sendable {
    static let defaultPort: UInt16 = 41920

    var address: String
    var port: UInt16

    init(address: String, port: UInt16 = Self.defaultPort) {
        self.address = address
        self.port = port
    }

    var formattedAddress: String {
        if port == Self.defaultPort {
            return address
        }
        if address.contains(":") {
            return "[\(address)]:\(port)"
        }
        return "\(address):\(port)"
    }

    var isValid: Bool {
        port != 0 && Self.validateAddress(address) == nil
    }

    /// Structural check used when loading persisted `paired-computers.json` so a previously
    /// saved editable manual endpoint (such as an older `host:port`) does not quarantine the
    /// entire local directory file and hide unrelated paired LAN computers.
    var isStorableShape: Bool {
        guard port != 0 else { return false }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !trimmed.contains("://")
            && !trimmed.contains("/")
            && !trimmed.contains("?")
            && !trimmed.contains("#")
            && !trimmed.contains("[")
            && !trimmed.contains("]")
            && !trimmed.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7f })
    }

    static func normalizedAddress(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst().dropLast())
            var ipv6 = in6_addr()
            if !inner.isEmpty, !inner.utf8.contains(0), inet_pton(AF_INET6, inner, &ipv6) == 1 {
                return inner
            }
        }
        if trimmed.hasSuffix("."), trimmed.count > 1, !trimmed.contains(":") {
            var ipv4 = in_addr()
            let dropped = String(trimmed.dropLast())
            if !dropped.hasSuffix("."), !dropped.utf8.contains(0), inet_pton(AF_INET, dropped, &ipv4) != 1 {
                trimmed = dropped
            }
        }
        return trimmed
    }

    static func validateAddress(_ raw: String, for route: RouteKind = .lan) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return route == .tailscale
                ? AppLocale.string("Enter a MagicDNS hostname or Tailscale IP.")
                : AppLocale.string("Enter a local IP address or hostname.")
        }
        if trimmed.contains("://")
            || trimmed.contains("/")
            || trimmed.contains("?")
            || trimmed.contains("#")
            || trimmed.contains("[")
            || trimmed.contains("]")
            || trimmed.contains("@")
            || trimmed.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7f }) {
            return route == .tailscale
                ? AppLocale.string("Enter a MagicDNS hostname or Tailscale IP without a scheme or spaces.")
                : AppLocale.string("Enter a host IP address or hostname without a scheme or spaces.")
        }
        if trimmed.contains(":") {
            var ipv6 = in6_addr()
            if !trimmed.utf8.contains(0), inet_pton(AF_INET6, trimmed, &ipv6) == 1 {
                return nil
            }
            let parts = trimmed.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 2,
               !parts[0].isEmpty,
               !parts[1].isEmpty,
               parts[1].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
                return AppLocale.string("Enter the address without a port; use the Port field below.")
            }
            return route == .tailscale
                ? AppLocale.string("Enter a valid MagicDNS hostname or Tailscale IP.")
                : AppLocale.string("Enter a valid IPv4 address, IPv6 address, or hostname.")
        }
        var ipv4 = in_addr()
        if !trimmed.utf8.contains(0), inet_pton(AF_INET, trimmed, &ipv4) == 1 {
            return nil
        }
        let host = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        guard !host.isEmpty,
              host.utf8.count <= 253,
              !host.hasPrefix("."),
              !host.hasSuffix(".")
        else {
            return route == .tailscale
                ? AppLocale.string("Enter a valid MagicDNS hostname or Tailscale IP.")
                : AppLocale.string("Enter a valid IPv4 address, IPv6 address, or hostname.")
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard !label.isEmpty,
                  label.utf8.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.utf8.allSatisfy({ byte in
                      (byte >= 48 && byte <= 57)
                          || (byte >= 65 && byte <= 90)
                          || (byte >= 97 && byte <= 122)
                          || byte == 45
                  })
            else {
                return route == .tailscale
                    ? AppLocale.string("Enter a valid MagicDNS hostname or Tailscale IP.")
                    : AppLocale.string("Enter a valid IPv4 address, IPv6 address, or hostname.")
            }
        }
        if let last = labels.last, last.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
            return route == .tailscale
                ? AppLocale.string("Enter a valid MagicDNS hostname or Tailscale IP.")
                : AppLocale.string("Enter a valid IPv4 address, IPv6 address, or hostname.")
        }
        return nil
    }

    static func parsePort(_ raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let port = UInt16(trimmed),
              port != 0
        else { return nil }
        return port
    }
}

struct LearnedEndpoint: Codable, Equatable, Hashable, Sendable {
    var endpoint: DirectEndpoint
    var autoLearned: Bool

    enum CodingKeys: String, CodingKey {
        case endpoint
        case autoLearned = "auto_learned"
    }

    init(endpoint: DirectEndpoint, autoLearned: Bool = true) {
        self.endpoint = endpoint
        self.autoLearned = autoLearned
    }
}

struct RouteUpdate: Equatable, Sendable {
    struct Direct: Equatable, Sendable {
        enum Status: String, Sendable {
            case new = "New"
            case updated = "Updated"
            case unchanged = "Unchanged"

            var title: String {
                switch self {
                case .new: AppLocale.string(LocalizedStringResource("route.update.new", defaultValue: "New", comment: "Badge for a newly added route"))
                case .updated: AppLocale.string("Updated")
                case .unchanged: AppLocale.string("Unchanged")
                }
            }
        }

        let route: RouteKind
        let saved: LearnedEndpoint?
        let endpoint: DirectEndpoint

        var status: Status {
            guard let saved else { return .new }
            return saved.endpoint == endpoint ? .unchanged : .updated
        }
    }

    enum Relay: String, Sendable {
        case active = "Active"
        case disabled = "Disabled"
        case signIn = "Sign in"
        case unavailable = "Unavailable"

        var title: String {
            switch self {
            case .active: AppLocale.string(LocalizedStringResource("route.relay.active", defaultValue: "Active", comment: "Relay route is active"))
            case .disabled: AppLocale.string("Disabled")
            case .signIn: AppLocale.string("Sign in")
            case .unavailable: AppLocale.string("Unavailable")
            }
        }
    }

    let id: HostID
    let name: String
    let direct: [Direct]
    let relay: Relay?
    var changes: [Direct] { direct.filter { $0.status != .unchanged } }

    init(link: PairingLink, entry: LocalComputerDirectory.Entry, relay: Relay?) {
        id = HostID(rawValue: link.fingerprint)
        name = entry.name
        self.relay = relay
        let lan = link.lan.map {
            Direct(route: .lan, saved: entry.lan, endpoint: DirectEndpoint(address: $0, port: link.port))
        }
        let tailscale = link.tailscale.map {
            Direct(route: .tailscale, saved: entry.tailscale, endpoint: DirectEndpoint(address: $0, port: link.port))
        }
        direct = [lan, tailscale].compactMap { $0 }.sorted { $0.status != .unchanged && $1.status == .unchanged }
    }
}

struct ComputerRoutePolicy: Codable, Equatable, Hashable, Sendable {
    var useDefault: Bool = true
    var order: [RouteKind] = []
    var disabled: [RouteKind] = []
    var turnedOff = false

    var isDefault: Bool {
        !turnedOff && disabled.isEmpty && (useDefault || RouteKind.normalizePriority(order) == RouteKind.defaultPriority)
    }

    func isDisabled(_ route: RouteKind) -> Bool {
        turnedOff || disabled.contains(route)
    }

    func toggling(_ route: RouteKind, configured: [RouteKind]) -> Self {
        var policy = self
        if turnedOff {
            // Routes added while off stay off. Preserve hidden switches such as a signed-out relay.
            policy.turnedOff = false
            policy.disabled = disabled.filter { !configured.contains($0) } + configured.filter { $0 != route }
        } else if disabled.contains(route) {
            policy.disabled.removeAll { $0 == route }
        } else {
            policy.disabled.append(route)
        }
        return policy
    }

    func reordered(_ order: [RouteKind]) -> Self {
        var policy = self
        policy.useDefault = false
        policy.order = order
        return policy
    }

    init(useDefault: Bool = true, order: [RouteKind] = [], disabled: [RouteKind] = []) {
        self.useDefault = useDefault
        self.order = order
        self.disabled = disabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        useDefault = try c.decodeIfPresent(Bool.self, forKey: .useDefault) ?? true
        order = try c.decodeIfPresent([RouteKind].self, forKey: .order) ?? []
        disabled = try c.decodeIfPresent([RouteKind].self, forKey: .disabled) ?? []
        turnedOff = try c.decodeIfPresent(Bool.self, forKey: .turnedOff) ?? false
    }

    enum CodingKeys: String, CodingKey { case useDefault, order, disabled, turnedOff }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(useDefault, forKey: .useDefault)
        try c.encode(order, forKey: .order)
        try c.encode(disabled, forKey: .disabled)
        if turnedOff { try c.encode(true, forKey: .turnedOff) }
    }
}

enum RoutePolicyError: Error, Equatable, Sendable, LocalizedError {
    case notPaired
    case directRouteOnly
    case invalidAddress(String)
    case invalidPort
    case staleReview

    var errorDescription: String? {
        switch self {
        case .notPaired:
            AppLocale.string("Computer is not paired.")
        case .directRouteOnly:
            AppLocale.string("Only direct routes can have a manual address.")
        case .invalidAddress(let message):
            message
        case .invalidPort:
            AppLocale.string("Port must be between 1 and 65535.")
        case .staleReview:
            AppLocale.string("This computer’s routes changed. Review the link again.")
        }
    }
}

struct LocalComputerDirectory: Codable, Equatable, Sendable {
    struct RelayRef: Codable, Equatable, Sendable {
        var hostID: String
        var origin: String

        enum CodingKeys: String, CodingKey {
            case hostID = "host_id"
            case origin
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        var name: String
        var info: AccountComputer.Info
        var relay: RelayRef?
        var lan: LearnedEndpoint?
        var tailscale: LearnedEndpoint?
        var routeOverride: ComputerRoutePolicy?
        var pairedAt: Date
        var lastSeenAt: String?

        var hasDirect: Bool {
            lan != nil || tailscale != nil
        }

        enum CodingKeys: String, CodingKey {
            case name
            case info
            case relay
            case lan
            case tailscale
            case routeOverride = "route_override"
            case pairedAt = "paired_at"
            case lastSeenAt = "last_seen_at"
        }

        init(
            name: String,
            info: AccountComputer.Info,
            relay: RelayRef? = nil,
            lan: LearnedEndpoint? = nil,
            tailscale: LearnedEndpoint? = nil,
            routeOverride: ComputerRoutePolicy? = nil,
            pairedAt: Date,
            lastSeenAt: String? = nil
        ) {
            self.name = name
            self.info = info
            self.relay = relay
            self.lan = lan
            self.tailscale = tailscale
            self.routeOverride = routeOverride
            self.pairedAt = pairedAt
            self.lastSeenAt = lastSeenAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            info = try c.decode(AccountComputer.Info.self, forKey: .info)
            relay = try c.decodeIfPresent(RelayRef.self, forKey: .relay)
            lan = try c.decodeIfPresent(LearnedEndpoint.self, forKey: .lan)
            tailscale = try c.decodeIfPresent(LearnedEndpoint.self, forKey: .tailscale)
            routeOverride = try c.decodeIfPresent(ComputerRoutePolicy.self, forKey: .routeOverride)
            if routeOverride?.isDefault == true { routeOverride = nil }
            pairedAt = try c.decode(Date.self, forKey: .pairedAt)
            lastSeenAt = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
        }
    }

    var version: Int = 1
    var computers: [String: Entry] = [:]

    var isValid: Bool {
        guard version == 1 else { return false }
        return computers.allSatisfy { fingerprint, entry in
            guard ComputerFingerprint.isValid(fingerprint) else { return false }
            if let relay = entry.relay {
                guard RelayHostID.isValid(relay.hostID),
                      CanonicalOrigin.canonicalize(relay.origin) == relay.origin
                else { return false }
            }
            if let lan = entry.lan, !lan.endpoint.isStorableShape {
                return false
            }
            if let tailscale = entry.tailscale, !tailscale.endpoint.isStorableShape {
                return false
            }
            return true
        }
    }

    func relayHostID(for fingerprint: String, origin: String? = nil) -> String? {
        guard let relay = computers[fingerprint]?.relay else { return nil }
        if let origin, relay.origin != origin { return nil }
        return relay.hostID
    }

    func fingerprint(forRelayHostID hostID: String, origin: String) -> String? {
        computers.first { _, entry in
            entry.relay?.origin == origin && entry.relay?.hostID == hostID
        }?.key
    }

    /// Returns fingerprints in the local list for `origin` whose relay `host_id` is now claimed by a different
    /// fingerprint in `relayHosts` (desktop identity reset).
    func orphanedFingerprints(origin: String, relayHosts: [AccountComputer]) -> [String] {
        let relayFingerprints = Set(relayHosts.map(\.fingerprint))
        return computers.compactMap { fingerprint, entry in
            guard !relayFingerprints.contains(fingerprint),
                  let relay = entry.relay,
                  relay.origin == origin,
                  relayHosts.contains(where: { $0.fingerprint != fingerprint && $0.matchesRelayID(relay.hostID) })
            else { return nil }
            return fingerprint
        }
    }

    @discardableResult
    mutating func upsert(
        fingerprint: String,
        name: String,
        info: AccountComputer.Info,
        relay: RelayRef?,
        lan: LearnedEndpoint? = nil,
        tailscale: LearnedEndpoint? = nil,
        routeOverride: ComputerRoutePolicy? = nil,
        pairedAt: Date,
        lastSeenAt: String?
    ) -> Bool {
        let saved = computers[fingerprint]
        let entry = Entry(
            name: name,
            info: info,
            relay: relay ?? saved?.relay,
            lan: lan ?? saved?.lan,
            tailscale: tailscale ?? saved?.tailscale,
            routeOverride: routeOverride ?? saved?.routeOverride,
            pairedAt: pairedAt,
            lastSeenAt: lastSeenAt ?? saved?.lastSeenAt
        )
        if saved == entry { return false }
        computers[fingerprint] = entry
        return true
    }

    mutating func apply(_ update: RouteUpdate) throws {
        guard var entry = computers[update.id.rawValue] else { throw RoutePolicyError.notPaired }
        for change in update.changes {
            guard change.endpoint.isValid else { throw RoutePolicyError.invalidAddress(AppLocale.string("Invalid direct address.")) }
            let learned = LearnedEndpoint(endpoint: change.endpoint)
            switch change.route {
            case .lan: entry.lan = learned
            case .tailscale: entry.tailscale = learned
            case .relay: throw RoutePolicyError.directRouteOnly
            }
        }
        computers[update.id.rawValue] = entry
    }

    mutating func setRouteOverride(
        fingerprint: String,
        policy rawPolicy: ComputerRoutePolicy
    ) throws {
        guard var entry = computers[fingerprint] else {
            throw RoutePolicyError.notPaired
        }
        var policy = rawPolicy
        var dedupDisabled: [RouteKind] = []
        for route in policy.disabled where !dedupDisabled.contains(route) {
            dedupDisabled.append(route)
        }
        policy.disabled = dedupDisabled
        policy.order = RouteKind.normalizePriority(policy.order)

        entry.routeOverride = policy.isDefault ? nil : policy
        computers[fingerprint] = entry
    }

    mutating func setManualEndpoint(
        fingerprint: String,
        route: RouteKind,
        address: String,
        port: UInt16?
    ) throws {
        guard route != .relay else { throw RoutePolicyError.directRouteOnly }
        guard var entry = computers[fingerprint] else { throw RoutePolicyError.notPaired }
        let normalized = DirectEndpoint.normalizedAddress(address)
        if let message = DirectEndpoint.validateAddress(normalized, for: route) {
            throw RoutePolicyError.invalidAddress(message)
        }
        let port = port ?? DirectEndpoint.defaultPort
        guard port != 0 else { throw RoutePolicyError.invalidPort }
        let next = LearnedEndpoint(endpoint: .init(address: normalized, port: port), autoLearned: false)
        if route == .lan { entry.lan = next } else { entry.tailscale = next }
        computers[fingerprint] = entry
    }

    func effectiveRoutes(
        for fingerprint: String,
        globalOrder: [RouteKind],
        hasUsableRelay: Bool
    ) -> [RouteKind] {
        let entry = computers[fingerprint]
        let policy = entry?.routeOverride
        guard policy?.turnedOff != true else { return [] }
        let ordered: [RouteKind] = if let policy, !policy.useDefault, !policy.order.isEmpty {
            RouteKind.normalizePriority(policy.order)
        } else {
            RouteKind.normalizePriority(globalOrder)
        }
        let disabled = Set(policy?.disabled ?? [])
        return ordered.filter { route in
            guard !disabled.contains(route) else { return false }
            switch route {
            case .lan: return entry?.lan != nil
            case .tailscale: return entry?.tailscale != nil
            case .relay: return hasUsableRelay
            }
        }
    }

    func configuredRoutes(
        for fingerprint: String,
        hasUsableRelay: Bool
    ) -> [RouteKind] {
        var routes: [RouteKind] = []
        if computers[fingerprint]?.lan != nil { routes.append(.lan) }
        if computers[fingerprint]?.tailscale != nil { routes.append(.tailscale) }
        if hasUsableRelay { routes.append(.relay) }
        return routes
    }

    @discardableResult
    mutating func remove(fingerprint: String) -> Bool {
        computers.removeValue(forKey: fingerprint) != nil
    }

    @discardableResult
    mutating func update(
        origin: String,
        relayHosts: [AccountComputer],
        pairingFor: (String) -> PairedComputer?,
        preserving: Set<String> = []
    ) -> Bool {
        let beforeCount = computers.count
        computers = computers.filter { fingerprint, _ in
            pairingFor(fingerprint) != nil || preserving.contains(fingerprint)
        }
        var changed = computers.count != beforeCount
        for host in relayHosts where !host.isSelf {
            guard let pairing = pairingFor(host.fingerprint),
                  let relayHostID = host.relayHostID
            else { continue }
            if upsert(
                fingerprint: host.fingerprint,
                name: host.name,
                info: host.info,
                relay: RelayRef(hostID: relayHostID, origin: origin),
                pairedAt: pairing.pairedAt,
                lastSeenAt: host.lastSeenAt
            ) {
                changed = true
            }
        }
        return changed
    }

    /// Merges the relay directory with locally remembered paired computers by fingerprint, matching desktop PR B/D.
    func merged(
        origin: String?,
        relayHosts: [AccountComputer],
        isPaired: (String) -> Bool
    ) -> [AccountComputer] {
        var result = relayHosts
        let seen = Set(relayHosts.map(\.fingerprint))
        for fingerprint in computers.keys.sorted() {
            guard !seen.contains(fingerprint),
                  isPaired(fingerprint),
                  let local = computers[fingerprint]
            else { continue }
            let hasDirect = local.lan != nil || local.tailscale != nil
            if origin == nil && !hasDirect {
                continue
            }
            if let origin, let relay = local.relay {
                if !hasDirect && relay.origin != origin {
                    continue
                }
                if relay.origin == origin && relayHosts.contains(where: { $0.matchesRelayID(relay.hostID) }) {
                    continue
                }
            }
            result.append(AccountComputer(
                id: fingerprint,
                relayHostID: nil,
                name: local.name,
                info: local.info,
                fingerprint: fingerprint,
                online: false,
                connectedAt: nil,
                lastSeenAt: local.lastSeenAt,
                isSelf: false
            ))
        }
        return result
    }

    /// Deduplicates relay rows sharing the same fingerprint (for example across relay re-enrollments),
    /// preserving the first occurrence's display order and recording losing relay IDs as aliases.
    static func selectRelayHosts(_ hosts: [AccountComputer]) -> [AccountComputer] {
        var selected: [AccountComputer] = []
        var positions: [String: Int] = [:]
        for var host in hosts {
            guard let index = positions[host.fingerprint] else {
                positions[host.fingerprint] = selected.count
                selected.append(host)
                continue
            }
            if isHigherRank(host, than: selected[index]) {
                host.relayHostAliases = selected[index].relayHostAliases
                swap(&selected[index], &host)
            }
            if let relayID = host.relayHostID, !selected[index].matchesRelayID(relayID) {
                selected[index].relayHostAliases.append(relayID)
            }
        }
        return selected
    }

    private static func isHigherRank(_ lhs: AccountComputer, than rhs: AccountComputer) -> Bool {
        if lhs.isSelf != rhs.isSelf { return lhs.isSelf }
        if lhs.online != rhs.online { return lhs.online }
        let lhsLatest = latestActivity(lhs)
        let rhsLatest = latestActivity(rhs)
        if lhsLatest != rhsLatest {
            switch (lhsLatest, rhsLatest) {
            case (.some(let a), .some(let b)): return a > b
            case (.some, .none): return true
            case (.none, _): return false
            }
        }
        let lhsID = lhs.relayHostID.flatMap(UInt64.init)
        let rhsID = rhs.relayHostID.flatMap(UInt64.init)
        switch (lhsID, rhsID) {
        case (.some(let a), .some(let b)): return a > b
        case (.some, .none): return true
        case (.none, _): return false
        }
    }

    private static func latestActivity(_ host: AccountComputer) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [host.connectedAt, host.lastSeenAt]
            .compactMap { $0 }
            .compactMap { plain.date(from: $0) ?? fractional.date(from: $0) }
            .max()
    }
}

struct LocalComputerStore: Sendable {
    let load: @Sendable () throws -> LocalComputerDirectory
    private let write: @Sendable (LocalComputerDirectory) throws -> Void
    private let writer = DispatchQueue(label: "com.wycstudios.runner.paired-computers", qos: .utility)

    init(
        load: @escaping @Sendable () throws -> LocalComputerDirectory,
        save: @escaping @Sendable (LocalComputerDirectory) throws -> Void
    ) {
        let queue = writer
        self.load = { try queue.sync(execute: load) }
        write = save
    }

    func enqueueSave(_ directory: LocalComputerDirectory, completion: @escaping @MainActor @Sendable (Error?) -> Void) {
        writer.async {
            let error: Error?
            do {
                try write(directory)
                error = nil
            } catch let failure {
                error = failure
            }
            DispatchQueue.main.async { completion(error) }
        }
    }

    // Pairing must know the durable result before committing or rolling back the Keychain change.
    func save(_ directory: LocalComputerDirectory) throws {
        var failure: Error?
        let operation = DispatchWorkItem {
            do { try write(directory) } catch { failure = error }
        }
        writer.async(execute: operation)
        operation.wait()
        if let failure { throw failure }
    }

    static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Runner", isDirectory: true)
            .appendingPathComponent("paired-computers.json", isDirectory: false)
    }

    static func file(at url: URL) -> LocalComputerStore {
        LocalComputerStore(
            load: {
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    return LocalComputerDirectory()
                } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                    return LocalComputerDirectory()
                }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let decoded = try? decoder.decode(LocalComputerDirectory.self, from: data),
                   decoded.isValid {
                    return decoded
                }
                // Mirror desktop directory.rs: set corrupt directory aside without touching Keychain.
                let badURL = url.appendingPathExtension("bad")
                let fm = FileManager.default
                if fm.fileExists(atPath: badURL.path) {
                    try? fm.removeItem(at: badURL)
                }
                try? fm.moveItem(at: url, to: badURL)
                return LocalComputerDirectory()
            },
            save: { directory in
                let parent = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(directory)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        )
    }
}
