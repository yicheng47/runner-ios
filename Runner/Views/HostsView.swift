import SwiftUI
import UIKit

// Settings → Computers: adaptive remote topology hero, paired computers, account computers, and optional sign-in.
struct ComputersView: View {
    @Environment(Hosts.self) private var store
    var onScrollToList: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            if let error = store.directoryError {
                Text(error)
                    .uiFont(.subbody)
                    .foregroundStyle(Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 6)
            }

            if let accountNotice = store.accountMembershipNotice {
                Text(accountNotice)
                    .uiFont(.subbody)
                    .foregroundStyle(Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 6)
                    .accessibilityIdentifier("computers.accountNotice")
            }

            if !(store.hosts.isEmpty && (store.isLoadingDirectory || store.isDirectoryUnavailable)) {
                RemoteTopologyCard(
                    input: store.topologyInput(),
                    onSelectHost: { store.path.append(.host($0)) },
                    onPairPIN: { store.presentPinPairing(target: $0) },
                    onScanQR: { store.presentPairing() },
                    onSignIn: { store.account.signIn() },
                    onScrollToList: onScrollToList
                )
                .padding(.bottom, 4)
            }

            if !store.pairedHosts.isEmpty {
                SettingsSection(title: AppLocale.string("Paired"))
                    .id("computers.pairedSection")
                Panel(cornerRadius: 14) {
                    ForEach(store.pairedHosts) { host in
                        let row = Self.pairedRowPresentation(for: host.id, store: store)
                        NavigationLink(value: AppDestination.host(host.id)) {
                            PairedComputerRow(
                                title: host.name,
                                detail: row.detail,
                                detailDot: row.dot,
                                detailSymbol: row.symbol,
                                routeBadge: row.badge,
                                symbol: host.symbol,
                                dimmed: row.dimmed
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("host.\(host.id.rawValue)")
                        if host.id != store.pairedHosts.last?.id { SettingsSeparator() }
                    }
                }
            }

            if !store.unpairedHosts.isEmpty {
                SettingsSection(title: AppLocale.string("Not paired"))
                    .id("computers.unpairedSection")
                Panel(cornerRadius: 14) {
                    ForEach(store.unpairedHosts) { host in
                        let computer = store.computer(host.id)?.computer
                        let online = computer?.online == true
                        let canPairWithPIN = online && computer?.relayHostID != nil
                        HStack(spacing: 0) {
                            SettingsRow(
                                title: host.name,
                                detail: online ? AppLocale.string("Online · Runner relay") : Hosts.offline(seen: computer?.lastSeenAt, now: Date()),
                                symbol: host.symbol,
                                chevron: false,
                                dimmed: !online
                            )
                            Button("Pair with PIN") { store.presentPinPairing(target: host.id) }
                                .uiFont(.subbody, weight: .semibold)
                                .foregroundStyle(canPairWithPIN ? Palette.accentText : Palette.muted)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                                .disabled(!canPairWithPIN)
                                .accessibilityIdentifier("pair.\(host.id.rawValue)")
                        }
                        if host.id != store.unpairedHosts.last?.id { SettingsSeparator() }
                    }
                }
            }

            if store.account.credential == nil && !store.hosts.isEmpty {
                let hasLAN = store.pairedHosts.contains { store.computer($0.id)?.lanEndpoint != nil }
                let hasTailscale = store.pairedHosts.contains { store.computer($0.id)?.tailscaleEndpoint != nil }
                let relayDetail: String = switch (hasLAN, hasTailscale) {
                case (false, true): AppLocale.string("Fallback when away from your tailnet")
                case (true, false): AppLocale.string("Fallback when away from your local network")
                default: AppLocale.string("Fallback when direct routes are unavailable")
                }
                SettingsSection(title: AppLocale.string("Runner relay (optional)"))
                Panel(cornerRadius: 14) {
                    Button {
                        store.account.signIn()
                    } label: {
                        SettingsRow(
                            title: AppLocale.string("Sign in for Runner relay"),
                            detail: relayDetail,
                            symbol: "person.badge.plus"
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("computers.signInForRelay")
                }
            }

            if !store.hosts.isEmpty {
                Text(store.account.credential != nil
                    ? AppLocale.string("Tap the scan button to pair a new computer or add routes to an existing one. Use a relay PIN while you’re away.")
                    : AppLocale.string("Scan a QR code or paste a link to connect over Wi-Fi or Tailscale without an account."))
                    .uiFont(.badge)
                    .foregroundStyle(Palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
            }

            if store.hosts.isEmpty {
                if store.isLoadingDirectory {
                    ProgressView("Finding computers…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else if store.isDirectoryUnavailable {
                    ContentUnavailableView("Can’t reach Runner Hub", systemImage: "wifi.slash", description: Text("Computers will appear once Runner Hub responds."))
                }
            }
        }
        .onAppear { store.setRouteSurface(.computers, visible: true) }
        .onDisappear { store.setRouteSurface(.computers, visible: false) }
    }

    struct PairedRowInfo {
        let detail: String
        let dot: Color?
        var symbol: String? = nil
        let badge: (label: String, tone: TopologyTone)?
        let dimmed: Bool
    }

    static func pairedRowPresentation(for id: HostID, store: Hosts) -> PairedRowInfo {
        guard let host = store.computer(id) else {
            return PairedRowInfo(detail: AppLocale.string("Offline"), dot: nil, badge: nil, dimmed: true)
        }
        if store.routesTurnedOff(for: id) {
            return PairedRowInfo(detail: AppLocale.string("Turned off"), dot: nil, symbol: "power", badge: nil, dimmed: false)
        }
        if host.state == .unknownDevice {
            return PairedRowInfo(detail: AppLocale.string("Pairing removed"), dot: Palette.danger, badge: (AppLocale.string("Revoked"), .danger), dimmed: false)
        }
        if host.state == .paused {
            return PairedRowInfo(detail: AppLocale.string("Paused"), dot: Palette.warning, badge: nil, dimmed: false)
        }
        if host.state == .localNetworkDenied {
            return PairedRowInfo(detail: AppLocale.string("Local network access off"), dot: Palette.warning, badge: (RouteKind.lan.shortLabel, .warning), dimmed: false)
        }
        if host.state.isTerminalError || host.state == .busy || host.state == .tooManyChannels {
            let isDanger = host.state == .keyMismatch || host.state == .badHandshake
            let tone: TopologyTone = isDanger ? .danger : .warning
            return PairedRowInfo(
                detail: TopologyLayout.shortErrorLabel(host.state),
                dot: tone.strokeColor,
                badge: nil,
                dimmed: false
            )
        }

        let isOpen = id == store.openSessionsHost

        if isOpen {
            if host.isReconnecting {
                return PairedRowInfo(detail: host.state == .connecting ? AppLocale.string("Connecting") : AppLocale.string("Reconnecting"), dot: Palette.warning, badge: nil, dimmed: false)
            }
            if host.state == .connected {
                guard let route = host.activeRoute else {
                    return PairedRowInfo(detail: AppLocale.string("Connecting"), dot: nil, badge: nil, dimmed: false)
                }
                let badge: (String, TopologyTone) = (route == .tailscale ? "TS" : route.shortLabel, .accent)
                var parts = [AppLocale.string("Connected")]
                if let latency = store.computerLatency(id) {
                    parts.append(latency.label)
                }
                let count = store.needsYouCount(id)
                if count > 0 {
                    parts.append(AppLocale.string("\(count) need you"))
                }
                return PairedRowInfo(
                    detail: parts.joined(separator: " · "),
                    dot: TopologyTone.accent.strokeColor,
                    badge: badge,
                    dimmed: false
                )
            }
            return PairedRowInfo(
                detail: Hosts.offline(seen: host.computer.lastSeenAt, now: Date()),
                dot: nil,
                badge: nil,
                dimmed: true
            )
        }

        if let preferred = store.standbyRoute(for: id) {
            let badgeLabel = preferred == .tailscale ? "TS" : preferred.shortLabel
            let tone: TopologyTone = .neutral
            return PairedRowInfo(
                detail: preferred == .relay ? AppLocale.string("Online · Standby") : AppLocale.string("Standby · Direct ready"),
                dot: tone.strokeColor,
                badge: (badgeLabel, tone),
                dimmed: false
            )
        }

        return PairedRowInfo(
            detail: Hosts.offline(seen: host.computer.lastSeenAt, now: Date()),
            dot: nil,
            badge: nil,
            dimmed: true
        )
    }
}

private struct PairedComputerRow: View {
    let title: String
    let detail: String
    let detailDot: Color?
    var detailSymbol: String? = nil
    let routeBadge: (label: String, tone: TopologyTone)?
    let symbol: String
    let dimmed: Bool

    @UIScaledMetric(relativeTo: .body) private var tileSize: CGFloat = 32
    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 56

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .settingsFont(15, weight: .medium)
                .foregroundStyle(dimmed ? Palette.muted : Palette.text)
                .frame(width: tileSize, height: tileSize)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .settingsFont(15, weight: .semibold)
                    .foregroundStyle(dimmed ? Palette.secondary : Palette.text)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    if let detailDot {
                        Circle()
                            .fill(detailDot)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    } else if let detailSymbol {
                        Image(systemName: detailSymbol)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.muted)
                            .accessibilityHidden(true)
                    }
                    Text(detail)
                        .settingsFont(12, relativeTo: .caption)
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if let routeBadge {
                Text(routeBadge.label)
                    .settingsFont(11, weight: .semibold, relativeTo: .caption2)
                    .foregroundStyle(routeBadge.tone.textColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(routeBadge.tone.tintColor, in: Capsule())
                    .fixedSize()
            }

            Image(systemName: "chevron.right")
                .uiFont(.badge)
                .foregroundStyle(Palette.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: minRowHeight, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct HostDetailView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title) private var hostTileSize: CGFloat = 56
    @ScaledMetric(relativeTo: .body) private var minFingerprintHeight: CGFloat = 52
    let id: HostID
    @State private var forgetting = false
    @State private var routePolicyError: String?
    @State private var rowFrames: [RouteKind: CGRect] = [:]
    @State private var dragSession: RouteRowReorder.Session?

    private struct RouteRowBounds: PreferenceKey {
        static let defaultValue: [RouteKind: CGRect] = [:]
        static func reduce(value: inout [RouteKind: CGRect], nextValue: () -> [RouteKind: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, next in next })
        }
    }

    var body: some View {
        if let host = store.host(id), let hostStore = store.computer(id) {
            let linkState = store.hostLinkPathState(for: id)
            let isPaired = hostStore.pairing != nil
            let isRevoked = hostStore.state == .unknownDevice
            let order = store.routeOrder(for: id)
            let metadataLine = [
                host.version.isEmpty ? nil : "Runner \(host.version)",
                host.platform.isEmpty ? nil : host.platform
            ].compactMap { $0 }.joined(separator: " · ")

            ScrollView {
                VStack(spacing: 0) {
                    headerView(host: host, hostStore: hostStore, linkState: linkState, metadataLine: metadataLine)

                    if isRevoked {
                        RevokedDeviceCard(
                            name: host.name,
                            pinEligibility: store.revokedPinEligibility(for: id),
                            showSavedRoutesNote: true,
                            hostSymbol: host.symbol,
                            onPairQR: { store.presentPairing(target: id) },
                            onPairPIN: { store.presentPinPairing(target: id) }
                        )
                        .padding(.top, 12)
                    } else {
                        HostLinkPathCard(
                            hostName: host.name,
                            hostSymbol: host.symbol,
                            state: linkState
                        )
                        .padding(.top, 12)

                        if store.openSessionsHost != id && linkState != .turnedOff {
                            sessionsActionCard(linkState: linkState)
                                .padding(.top, 14)
                        }
                    }

                    if hostStore.state == .localNetworkDenied {
                        LocalNetworkDeniedCard(name: host.name) {
                            Task { await store.probeConnections(for: id) }
                        }
                        .padding(.top, 14)
                    }

                    if isPaired {
                        if isRevoked {
                            preservedRoutesSection(hostStore: hostStore, order: order)
                        } else {
                            routesSection(host: host, hostStore: hostStore, order: order, linkState: linkState)
                        }
                    }

                    SettingsSection(title: AppLocale.string("Pairing"), detail: true)
                    Panel(cornerRadius: 14) {
                        SettingsDetailRow(
                            title: AppLocale.string(LocalizedStringResource("host.detail.paired_at", defaultValue: "Paired", comment: "Row label for the date this computer was paired")),
                            value: AppLocale.abbreviatedDate(
                                hostStore.pairing?.pairedAt ?? store.localPairedAt(id) ?? Date(timeIntervalSince1970: 1792962000),
                                locale: AppLocale.override ?? AppLocale.activeLocale ?? locale
                            )
                        )
                        SettingsSeparator()
                        Group {
                            if dynamicTypeSize.isAccessibilitySize {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Fingerprint").settingsFont(15)
                                    Text(host.key)
                                        .settingsFont(12, design: .monospaced, relativeTo: .caption)
                                        .foregroundStyle(Palette.secondary)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                HStack(alignment: .top, spacing: 12) {
                                    Text("Fingerprint").settingsFont(15)
                                    Spacer(minLength: 8)
                                    Text(host.key)
                                        .settingsFont(12, design: .monospaced, relativeTo: .caption)
                                        .foregroundStyle(Palette.secondary)
                                        .multilineTextAlignment(.trailing)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: minFingerprintHeight, alignment: .center)
                    }

                    Panel(cornerRadius: 14) {
                        Button(role: .destructive) { forgetting = true } label: {
                            SettingsDangerRow(title: AppLocale.string("Forget \(host.name)"), symbol: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("host.forget")
                    }
                    .padding(.top, 22)

                    SettingsNote(text: store.account.credential != nil
                        ? AppLocale.string("Forget removes this iPhone’s key for \(host.name). Pair again via QR, pairing link, or relay PIN.")
                        : AppLocale.string("Forget removes this iPhone’s key for \(host.name). Pair again via QR or pairing link."))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .foregroundStyle(Palette.text)
            .background(Palette.background)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarAppearanceSync()
            .confirmationDialog("Forget \(host.name)?", isPresented: $forgetting, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { Task { await store.forgetHost(id); dismiss() } }
            }
            .onAppear { store.setRouteSurface(.detail(id), visible: true) }
            .onDisappear {
                dragSession = nil
                store.setRouteSurface(.detail(id), visible: false)
            }
            .onChange(of: order) { _, newOrder in
                if let current = dragSession, current.originalOrder != newOrder {
                    dragSession = nil
                }
                UIAccessibility.post(notification: .layoutChanged, argument: nil)
            }
        } else {
            ContentUnavailableView("Computer removed", systemImage: "desktopcomputer")
        }
    }

    private func headerView(host: DemoHost, hostStore: HostStore, linkState: HostLinkPathState, metadataLine: String) -> some View {
        let headerStatus = detailHeaderStatus(hostStore: hostStore, linkState: linkState)
        return HStack(spacing: 14) {
            Image(systemName: host.symbol)
                .settingsFont(28, weight: .medium, relativeTo: .title)
                .foregroundStyle(Palette.text)
                .frame(width: hostTileSize, height: hostTileSize)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(host.name).settingsFont(22, weight: .bold, relativeTo: .title2)
                HStack(spacing: 6) {
                    if let dotColor = headerStatus.dotColor {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    } else if let symbol = headerStatus.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(headerStatus.textColor)
                            .accessibilityHidden(true)
                    }
                    Text(headerStatus.text)
                }
                .settingsFont(13, relativeTo: .footnote)
                .foregroundStyle(headerStatus.textColor)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("host.connection")
                if !metadataLine.isEmpty {
                    Text(metadataLine)
                        .settingsFont(12, relativeTo: .caption)
                        .foregroundStyle(Palette.muted)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.init(top: 16, leading: 4, bottom: 4, trailing: 4))
    }

    private func detailHeaderStatus(hostStore: HostStore, linkState: HostLinkPathState) -> (text: String, dotColor: Color?, symbol: String?, textColor: Color) {
        if hostStore.state == .unknownDevice {
            let text: String = switch store.revokedPinEligibility(for: id) {
            case .available: AppLocale.string("Revoked · Runner relay online")
            case .relayOffline: AppLocale.string("Revoked · Offline on relay")
            case .unavailable: AppLocale.string("Revoked")
            }
            return (text, Palette.danger, nil, Palette.danger)
        }
        switch linkState {
        case .turnedOff:
            return (store.hostDetailStatus(id).text, nil, "power", Palette.secondary)
        case .connecting(_, let route):
            if hostStore.state == .connected && hostStore.activeRoute == nil && route == nil {
                return (AppLocale.string("Connecting…"), nil, nil, Palette.secondary)
            }
            return (store.hostDetailStatus(id).text, nil, nil, Palette.secondary)
        default: break
        }
        if case .activeDirect(let route, let latencyMs) = linkState {
            let tone: TopologyTone = .accent
            let text = if let latencyMs {
                AppLocale.string("Connected · \(route.shortLabel) · \(HostLatency(milliseconds: latencyMs).label) · encrypted")
            } else {
                AppLocale.string("Connected · \(route.shortLabel) · encrypted")
            }
            return (text, tone.strokeColor, nil, tone.textColor)
        }
        if case .activeRelay(let latencyMs, let isFallback) = linkState {
            let text: String
            if isFallback {
                let suffix = store.relayFallbackSuffix(for: id)
                text = if let latencyMs {
                    AppLocale.string("Connected · Relay · \(HostLatency(milliseconds: latencyMs).label)\(suffix) · encrypted")
                } else {
                    AppLocale.string("Connected · Relay\(suffix) · encrypted")
                }
            } else {
                text = if let latencyMs {
                    AppLocale.string("Connected · Relay · \(HostLatency(milliseconds: latencyMs).label) · encrypted")
                } else {
                    AppLocale.string("Connected · Relay · encrypted")
                }
            }
            return (text, Palette.accent, nil, Palette.accentText)
        }
        if case .standby(_, let onlineOnRelay) = linkState {
            let text = onlineOnRelay ? AppLocale.string("Online · Standby (not currently open)") : AppLocale.string("Standby · Direct ready")
            return (text, linkState.tone.strokeColor, nil, Palette.secondary)
        }
        if case .error(_, let isDanger) = linkState {
            let status = store.hostDetailStatus(id)
            let warnText = Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning
            return (status.text, isDanger ? Palette.danger : Palette.warning, nil, isDanger ? Palette.danger : warnText)
        }
        let status = store.hostDetailStatus(id)
        return (status.text, status.onlineDot ? Palette.accent : Palette.muted, nil, Palette.secondary)
    }

    private func sessionsActionCard(linkState: HostLinkPathState) -> some View {
        let isStandby: Bool = {
            if case .standby = linkState { return true }
            return false
        }()
        return Panel(cornerRadius: 14) {
            Button { store.showSessions(for: id) } label: {
                SettingsNavigationDetailRow(
                    title: isStandby ? AppLocale.string("Open in Sessions") : AppLocale.string("Show in Sessions"),
                    symbol: "folder",
                    symbolColor: isStandby ? Palette.accentText : Palette.text
                ) {
                    if isStandby {
                        Text("Switch & connect")
                            .settingsFont(13, relativeTo: .footnote)
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else if case .offline = linkState {
                        Text("Offline")
                            .settingsFont(13, relativeTo: .footnote)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("host.showSessions")
        }
    }

    @ViewBuilder
    private func preservedRoutesSection(hostStore: HostStore, order: [RouteKind]) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            SettingsSection(title: AppLocale.string("Routes (preserved)"), detail: true)
            Text("Reuses saved order")
                .settingsFont(11, weight: .medium, relativeTo: .caption2)
                .foregroundStyle(Palette.muted)
                .padding(.trailing, 10)
                .padding(.bottom, 7)
                .fixedSize()
        }
        Panel(cornerRadius: 14) {
            ForEach(Array(order.enumerated()), id: \.element) { index, route in
                if index > 0 { SettingsSeparator() }
                preservedRouteRow(route: route, hostStore: hostStore)
            }
        }
    }

    private func preservedRouteRow(route: RouteKind, hostStore: HostStore) -> some View {
        let configured: Bool = switch route {
        case .lan: hostStore.lanEndpoint != nil
        case .tailscale: hostStore.tailscaleEndpoint != nil
        case .relay: store.hasUsableRelay(for: id.rawValue)
        }
        let subtitle: String = switch route {
        case .lan:
            hostStore.lanEndpoint?.formattedAddress ?? AppLocale.string("No address saved")
        case .tailscale:
            hostStore.tailscaleEndpoint?.formattedAddress ?? AppLocale.string("No address saved")
        case .relay:
            store.hasUsableRelay(for: id.rawValue)
                ? (hostStore.computer.online ? AppLocale.string("Fallback · Ready") : AppLocale.string("Fallback · Offline"))
                : (store.account.credential == nil ? AppLocale.string("Signed out") : AppLocale.string("Not on this account"))
        }
        return HStack(spacing: 12) {
            routeTransportIcon(route: route, tone: .muted)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(route.title)
                        .settingsFont(15, weight: .medium)
                        .foregroundStyle(Palette.text)
                    if configured {
                        borderlessStatusTag(AppLocale.string("Saved"), tone: .neutral, dot: false)
                    }
                }
                Text(subtitle)
                    .settingsFont(12, design: route != .relay && configured ? .monospaced : .default, relativeTo: .caption)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 54)
    }

    @ViewBuilder
    private func routesSection(host: DemoHost, hostStore: HostStore, order: [RouteKind], linkState: HostLinkPathState) -> some View {
        let policy = hostStore.routeOverride
        let header = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: 0))
        header {
            SettingsSection(title: AppLocale.string("Routes"), detail: true)
            if policy != nil {
                Button {
                    dragSession = nil
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        applyRoutePolicy(.init())
                    }
                } label: {
                    Text("Reset to default")
                        .settingsFont(11, weight: .semibold, relativeTo: .caption2)
                        .foregroundStyle(Palette.accentText)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 7)
                        .frame(minHeight: 44, alignment: .bottom)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("host.routes.reset")
            }
        }

        let configured = store.availableRoutes(for: id)
        let disabled = configured.filter { store.isRouteDisabled($0, for: id) }
        let highlighted = Self.highlightedPriorityRoute(for: linkState)
        Panel(cornerRadius: 14) {
            RoutePriorityHeader(
                order: order,
                highlightedRoute: highlighted,
                configured: Set(configured),
                disabled: Set(disabled)
            )

            SettingsSeparator()

            ZStack(alignment: .topLeading) {
                if let session = dragSession {
                    let isLastSlot = session.targetIndex == order.count - 1
                    UnevenRoundedRectangle(
                        topLeadingRadius: 0,
                        bottomLeadingRadius: isLastSlot ? 14 : 0,
                        bottomTrailingRadius: isLastSlot ? 14 : 0,
                        topTrailingRadius: 0,
                        style: .continuous
                    )
                    .fill(Palette.accentTint)
                    .frame(height: session.landingSlotHeight)
                    .offset(y: session.landingSlotMinY)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: session.targetIndex)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }

                VStack(spacing: 0) {
                    ForEach(Array(order.enumerated()), id: \.element) { index, route in
                        if index > 0 {
                            SettingsSeparator()
                                .opacity(dragSession == nil ? 1 : 0.45)
                        }
                        routeRow(
                            route,
                            index: index,
                            order: order,
                            hostStore: hostStore,
                            linkState: linkState
                        )
                    }
                }
                .zIndex(2)

                if let session = dragSession {
                    RouteInsertionIndicator()
                        .offset(y: session.insertionLineY - 4)
                        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: session.targetIndex)
                        .zIndex(20)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(name: "routeRows")
            .onPreferenceChange(RouteRowBounds.self) { bounds in
                if dragSession == nil {
                    rowFrames = bounds
                }
            }
        }
        .zIndex(dragSession == nil ? 0 : 10)

        if let routePolicyError {
            Text(routePolicyError)
                .settingsFont(12, relativeTo: .caption)
                .foregroundStyle(Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .accessibilityIdentifier("host.routes.error")
        }

        if store.isMissingFromCurrentAccount(id) {
            let notice = store.hasLeftCurrentAccount(id)
                ? AppLocale.string("\(host.name) is no longer on this Runner account. Runner relay is unavailable.")
                : AppLocale.string("\(host.name) isn’t on this Runner account. Runner relay is unavailable.")
            Text(notice)
                .settingsFont(12, relativeTo: .caption)
                .foregroundStyle(Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .accessibilityIdentifier("host.routes.accountNotice")
        }

        SettingsNote(text: guidance(for: host, configured: configured, linkState: linkState))
        RouteScanRow(id: id)
            .padding(.top, 16)
    }

    nonisolated static func highlightedPriorityRoute(for linkState: HostLinkPathState) -> RouteKind? {
        switch linkState {
        case .activeDirect(let route, _): route
        case .activeRelay: .relay
        default: nil
        }
    }

    private func guidance(for host: DemoHost, configured: [RouteKind], linkState: HostLinkPathState) -> String {
        if let session = dragSession {
            if session.hasMoved {
                switch session.targetIndex {
                case 0: return AppLocale.string("Release to put \(session.dragged.title) first.")
                case 1: return AppLocale.string("Release to put \(session.dragged.title) second.")
                case 2: return AppLocale.string("Release to put \(session.dragged.title) third.")
                default: return AppLocale.string("Release to put \(session.dragged.title) at position \(session.targetIndex + 1).")
                }
            }
            return AppLocale.string("Drag up or down to change priority.")
        }
        let enabled = store.effectiveRoutes(for: id)
        if linkState == .turnedOff {
            if configured.count == 1, let route = configured.first {
                return AppLocale.string("\(host.name) is still paired. Turn on \(route.title) to reconnect.")
            }
            return AppLocale.string("Turn on a route to reconnect. This iPhone stays paired with \(host.name).")
        }
        if enabled.count == 1, let route = enabled.first {
            if case .connecting(false, _) = linkState {
                return route == .relay
                    ? AppLocale.string("Runner is trying relay for \(host.name).")
                    : AppLocale.string("Runner is trying the saved \(route.shortLabel) address. Your other routes stay off.")
            }
            if route == .relay, configured.count == 1 {
                return AppLocale.string("Add a direct connection to use Local network or Tailscale. You can turn off relay and stay paired.")
            }
            if configured.count == 1 {
                return AppLocale.string("You can turn off \(route.title) and stay paired with \(host.name). Turn it back on to reconnect.")
            }
            return AppLocale.string("Only \(route.title) is on. Your other routes keep their saved settings.")
        }
        return AppLocale.string("Drag rows to reorder. Tap a route for details. Turning a route off keeps its settings.")
    }

    private func moveRoute(_ route: RouteKind, by delta: Int) {
        let currentOrder = store.routeOrder(for: id)
        guard let index = currentOrder.firstIndex(of: route) else { return }
        let target = index + delta
        guard target >= 0 && target < currentOrder.count else { return }
        var updated = currentOrder
        updated.swapAt(index, target)
        let policy = store.computer(id)?.routeOverride ?? .init()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            applyRoutePolicy(policy.reordered(updated))
        }
    }

    private func routeRow(
        _ route: RouteKind,
        index: Int,
        order: [RouteKind],
        hostStore: HostStore,
        linkState: HostLinkPathState
    ) -> some View {
        let configured = store.availableRoutes(for: id).contains(route)
        let disabled = configured && store.isRouteDisabled(route, for: id)
        let row = Self.routeHeaderPresentation(store: store, id: id, route: route,
            hostStore: hostStore, linkState: linkState)
        let signIn = route == .relay && store.account.credential == nil
        let unavailable = route == .relay && !configured && !signIn
        let isDragging = dragSession?.dragged == route
        let offsetY = dragSession?.rowOffsetY(for: route) ?? 0
        // Keyed only on saved order so touch drags keep stable identities while post-move AX elements refresh cleanly.
        let orderIdentity = order.map(\.rawValue).joined(separator: ",")
        return HStack(spacing: 0) {
            ZStack {
                RouteReorderHandle(
                    isDragging: isDragging,
                    onBegan: {
                        guard dragSession == nil else { return }
                        let metrics = RouteRowReorder.Metrics(order: order, frames: rowFrames)
                        guard let session = RouteRowReorder.Session(dragged: route, order: order, metrics: metrics) else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        dragSession = session
                    },
                    onChanged: { dy in
                        guard var session = dragSession, session.dragged == route else { return }
                        let moved = session.update(translationY: dy)
                        dragSession = session
                        if moved {
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    },
                    onEnded: { dy in
                        guard var session = dragSession, session.dragged == route else { return }
                        _ = session.update(translationY: dy)
                        let committed = session.committedOrder()
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            if let committed {
                                let policy = store.computer(id)?.routeOverride ?? .init()
                                applyRoutePolicy(policy.reordered(committed))
                            }
                            dragSession = nil
                        }
                    },
                    onCancelled: {
                        guard var session = dragSession, session.dragged == route else { return }
                        session.cancel()
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            dragSession = nil
                        }
                    }
                )
                .accessibilityHidden(true)

                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Reorder \(route.title)")
                    .accessibilityValue("Priority \(index + 1) of \(order.count)")
                    .accessibilityHint("Drag up or down, or use actions to change priority")
                    .accessibilityIdentifier("host.routes.handle.\(route.rawValue)")
                    .accessibilityActions {
                        if index > 0 {
                            Button("Move up") { moveRoute(route, by: -1) }
                        }
                        if index + 1 < order.count {
                            Button("Move down") { moveRoute(route, by: 1) }
                        }
                    }
                    .id("handle.\(route.rawValue).\(orderIdentity)")
                    .transition(.identity)
                    .transaction { $0.animation = nil }
            }
            .frame(width: 44, height: 44)

            Button {
                guard dragSession == nil else { return }
                routePolicyError = nil
                if signIn { store.account.signIn() }
                else { store.path.append(.route(id, route)) }
            } label: {
                HStack(spacing: 10) {
                    routeTransportIcon(route: route, tone: row.iconTone, lifted: isDragging)
                    VStack(alignment: .leading, spacing: 3) {
                        let layout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                            : AnyLayout(HStackLayout(spacing: 6))
                        layout {
                            Text(route.title).settingsFont(15, weight: .medium)
                                .foregroundStyle(disabled ? Palette.secondary : Palette.text)
                            if let tag = row.tag {
                                borderlessStatusTag(tag.text, tone: tag.tone, dot: tag.dot, symbol: tag.symbol, mono: tag.mono, lifted: isDragging)
                            }
                        }
                        Text(row.subtitle)
                            .settingsFont(12, design: row.monoSubtitle ? .monospaced : .default, relativeTo: .caption)
                            .foregroundStyle(row.subtitleColor)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if !configured && !unavailable {
                        Text(signIn ? AppLocale.string("Sign in") : AppLocale.string("Add"))
                            .settingsFont(14, weight: .semibold)
                            .foregroundStyle(Palette.accentText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Palette.accentTint, in: Capsule())
                            .fixedSize()
                    }
                }
                .padding(.trailing, configured ? 3 : 14)
                .padding(.vertical, 10)
                .frame(minHeight: 58)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(unavailable)
            .accessibilityIdentifier(signIn ? "host.routes.signIn" : "host.routes.row.\(route.rawValue)")
            .accessibilityActions {
                if index > 0 {
                    Button("Move up") { moveRoute(route, by: -1) }
                }
                if index + 1 < order.count {
                    Button("Move down") { moveRoute(route, by: 1) }
                }
            }
            .id("row.\(route.rawValue).\(orderIdentity)")
            .transition(.identity)
            .transaction { $0.animation = nil }

            if configured {
                Button {
                    guard dragSession == nil else { return }
                    let policy = hostStore.routeOverride ?? .init()
                    applyRoutePolicy(policy.toggling(route, configured: store.availableRoutes(for: id)))
                } label: {
                    Capsule()
                        .fill(disabled ? Palette.muted.opacity(0.48) : Palette.accent)
                        .frame(width: 42, height: 24)
                        .overlay(alignment: disabled ? .leading : .trailing) {
                            Circle().fill(.white).frame(width: 20, height: 20).padding(2)
                        }
                        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: disabled)
                        .frame(width: 52, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(route.title)
                .accessibilityValue(disabled ? AppLocale.string("Off") : AppLocale.string("On"))
                .accessibilityAddTraits(.isToggle)
                .accessibilityIdentifier("host.routes.\(route.rawValue).switch")
                .padding(.trailing, 9)
            }
        }
        .background {
            if isDragging {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Palette.raised)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Palette.lineStrong, lineWidth: 1)
                    )
                    .shadow(color: Palette.floatingShadow, radius: 10, x: 0, y: 5)
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: RouteRowBounds.self, value: [route: proxy.frame(in: .named("routeRows"))])
            }
        }
        .scaleEffect(isDragging ? 1.015 : 1.0)
        .offset(y: offsetY)
        .animation(isDragging || reduceMotion ? nil : .snappy(duration: 0.2), value: offsetY)
        .zIndex(isDragging ? 10 : 0)
    }

    struct RouteHeaderPresentation {
        let iconTone: TopologyTone
        let tag: (text: String, tone: TopologyTone, dot: Bool, symbol: String?, mono: Bool)?
        let subtitle: String
        let subtitleColor: Color
        let monoSubtitle: Bool
    }

    static func routeHeaderPresentation(
        store: Hosts,
        id: HostID,
        route: RouteKind,
        hostStore: HostStore,
        linkState: HostLinkPathState
    ) -> RouteHeaderPresentation {
        let isOpen = id == store.openSessionsHost
        let isActive = isOpen && hostStore.state == .connected && hostStore.activeRoute == route
        let endpoint = route == .lan ? hostStore.lanEndpoint : hostStore.tailscaleEndpoint
        let subtitle = route == .relay ? AppLocale.string("Cloud fallback") : (endpoint?.formattedAddress ?? AppLocale.string("No address saved"))
        if !store.availableRoutes(for: id).contains(route) {
            let relayText = store.account.credential == nil ? AppLocale.string("Requires a Runner account") : AppLocale.string("Not on this account")
            return RouteHeaderPresentation(iconTone: .muted, tag: nil, subtitle: route == .relay ? relayText : subtitle,
                                           subtitleColor: Palette.secondary, monoSubtitle: false)
        }
        func row(_ text: String, tone: TopologyTone, dot: Bool = false, symbol: String? = nil, mono: Bool = false, color: Color = Palette.secondary) -> RouteHeaderPresentation {
            RouteHeaderPresentation(iconTone: tone, tag: (text, tone, dot, symbol, mono), subtitle: subtitle, subtitleColor: color, monoSubtitle: route != .relay)
        }
        if store.isRouteDisabled(route, for: id) { return row(AppLocale.string("Off"), tone: .neutral) }
        if isActive {
            let hasLatency = hostStore.latencyMs != nil
            let activeText = hostStore.latencyMs.map { HostLatency(milliseconds: $0).label }
                ?? AppLocale.string(LocalizedStringResource("route.status.active", defaultValue: "Active", comment: "Route status badge when currently connected without latency"))
            return row(activeText, tone: .accent, dot: true, mono: hasLatency)
        }
        if case .connecting(false, route) = linkState {
            return row(AppLocale.string("Connecting"), tone: .neutral)
        }
        if route != .relay {
            let state = store.directReachability(for: id, route: route)?.state
            let warning = Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning
            if (route == .lan && hostStore.state == .localNetworkDenied) || state == .result(.localNetworkDenied) {
                return row(AppLocale.string("Permission off"), tone: .warning, symbol: "exclamationmark.triangle", color: warning)
            }
            switch state {
            case .result(.identityMismatch):
                return row(AppLocale.string("Mismatch"), tone: .danger, symbol: "exclamationmark.shield", color: Palette.danger)
            case .result(.rejected):
                return row(AppLocale.string("Rejected"), tone: .warning, symbol: "exclamationmark.triangle", color: warning)
            case .checking:
                return row(AppLocale.string("Checking…"), tone: .muted)
            case .result(.reachable) where linkState != .offline:
                if case .standby(let preferred, _) = linkState, preferred == route {
                    return row(AppLocale.string("Standby"), tone: .neutral, dot: true)
                }
                return row(AppLocale.string("Ready"), tone: .neutral, dot: true)
            default:
                return row(AppLocale.string("Offline"), tone: .muted)
            }
        }

        if !hostStore.computer.online || linkState == .offline {
            return row(AppLocale.string("Offline"), tone: .muted)
        }
        return row(AppLocale.string("Ready"), tone: .neutral, dot: true)
    }

    private func routeTransportIcon(route: RouteKind, tone: TopologyTone, lifted: Bool = false) -> some View {
        let symbol: String = switch route {
        case .lan: "wifi"
        case .tailscale: "network"
        case .relay: "cloud"
        }
        let bg = lifted && tone == .neutral ? Palette.panel : tone.tintColor
        return Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tone == .muted ? Palette.muted : tone == .neutral ? Palette.text : tone.textColor)
            .frame(width: 28, height: 28)
            .background(bg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }

    private func borderlessStatusTag(_ text: String, tone: TopologyTone, dot: Bool, symbol: String? = nil, mono: Bool = false, lifted: Bool = false) -> some View {
        let fill = lifted && tone == .neutral ? Palette.panel : tone.tintColor
        let fg = (tone == .neutral && dot) ? Palette.text : tone.textColor
        return HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .accessibilityHidden(true)
            } else if dot {
                Circle()
                    .fill(tone == .neutral ? Palette.secondary : tone.strokeColor)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
            }
            Text(text)
                .settingsFont(11, weight: .semibold, design: mono ? .monospaced : .default, relativeTo: .caption2)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(fill, in: Capsule())
        .fixedSize()
    }

    private func applyRoutePolicy(_ policy: ComputerRoutePolicy) {
        do {
            try store.setRoutePolicy(policy, for: id)
            routePolicyError = nil
        } catch {
            routePolicyError = error.localizedDescription
        }
    }
}

// MARK: - Route Priority Header & Row Reordering

enum RouteRowReorder {
    struct Metrics: Equatable, Sendable {
        let originY: CGFloat
        let heights: [RouteKind: CGFloat]
        let separatorHeight: CGFloat
        let fallbackHeight: CGFloat

        static let defaultHeight: CGFloat = 58
        static let defaultSeparatorHeight: CGFloat = 1

        init(order: [RouteKind], frames: [RouteKind: CGRect], separatorHeight: CGFloat = Self.defaultSeparatorHeight) {
            let valid = order.compactMap { frames[$0] }.filter { $0.height > 0 }
            if valid.count == order.count, let first = order.first, let firstFrame = frames[first] {
                var measured: [RouteKind: CGFloat] = [:]
                for route in order {
                    measured[route] = frames[route]?.height ?? Self.defaultHeight
                }
                self.heights = measured
                let orderedFrames = order.compactMap { frames[$0] }
                let monotonic = zip(orderedFrames, orderedFrames.dropFirst()).allSatisfy { $0.maxY <= $1.minY + 1 }
                if monotonic {
                    self.originY = firstFrame.minY
                    if order.count >= 2, let secondFrame = frames[order[1]] {
                        self.separatorHeight = max(0, secondFrame.minY - firstFrame.maxY)
                    } else {
                        self.separatorHeight = separatorHeight
                    }
                } else {
                    self.originY = valid.map(\.minY).min() ?? 0
                    self.separatorHeight = separatorHeight
                }
                self.fallbackHeight = Self.defaultHeight
            } else {
                self.originY = 0
                self.heights = [:]
                self.separatorHeight = separatorHeight
                self.fallbackHeight = Self.defaultHeight
            }
        }

        init(originY: CGFloat = 0, heights: [RouteKind: CGFloat], separatorHeight: CGFloat = Self.defaultSeparatorHeight) {
            self.originY = originY
            self.heights = heights
            self.separatorHeight = separatorHeight
            self.fallbackHeight = Self.defaultHeight
        }

        func height(for route: RouteKind) -> CGFloat {
            heights[route] ?? fallbackHeight
        }

        func slotSpan(at targetIndex: Int, in order: [RouteKind]) -> (minY: CGFloat, maxY: CGFloat, midY: CGFloat) {
            var cursor = originY
            for (idx, route) in order.enumerated() {
                let h = height(for: route)
                if idx == targetIndex {
                    return (cursor, cursor + h, cursor + h / 2)
                }
                cursor += h + separatorHeight
            }
            return (originY, originY + fallbackHeight, originY + fallbackHeight / 2)
        }

        func slotSpan(for route: RouteKind, in order: [RouteKind]) -> (minY: CGFloat, maxY: CGFloat, midY: CGFloat) {
            guard let idx = order.firstIndex(of: route) else {
                return (originY, originY + fallbackHeight, originY + fallbackHeight / 2)
            }
            return slotSpan(at: idx, in: order)
        }

        func totalHeight(for order: [RouteKind]) -> CGFloat {
            guard !order.isEmpty else { return 0 }
            let sum = order.reduce(CGFloat(0)) { $0 + height(for: $1) }
            return sum + CGFloat(max(0, order.count - 1)) * separatorHeight
        }
    }

    struct Session: Equatable, Sendable {
        let dragged: RouteKind
        let originalOrder: [RouteKind]
        let metrics: Metrics
        private(set) var targetOrder: [RouteKind]
        private(set) var translationY: CGFloat = 0
        private(set) var isCancelled = false

        var sourceIndex: Int {
            originalOrder.firstIndex(of: dragged) ?? 0
        }

        var targetIndex: Int {
            targetOrder.firstIndex(of: dragged) ?? sourceIndex
        }

        var hasMoved: Bool {
            !isCancelled && targetOrder != originalOrder
        }

        init?(dragged: RouteKind, order: [RouteKind], metrics: Metrics) {
            guard order.count >= 2, order.contains(dragged) else { return nil }
            self.dragged = dragged
            self.originalOrder = order
            self.targetOrder = order
            self.metrics = metrics
        }

        func candidateOrder(at index: Int) -> [RouteKind] {
            var remaining = originalOrder.filter { $0 != dragged }
            let clamped = min(remaining.count, max(0, index))
            remaining.insert(dragged, at: clamped)
            return remaining
        }

        func landingCenterY(at index: Int) -> CGFloat {
            let order = candidateOrder(at: index)
            return metrics.slotSpan(at: index, in: order).midY
        }

        @discardableResult
        mutating func update(translationY: CGFloat) -> Bool {
            guard !isCancelled else { return false }
            let originalSpan = metrics.slotSpan(for: dragged, in: originalOrder)
            let rawCenter = originalSpan.midY + translationY

            // Clamp the lifted row's visual travel separately from target selection so taller rows
            // can always reach every landing slot and returning to zero restores the original slot.
            let minVisualCenter = landingCenterY(at: 0) - 4
            let maxVisualCenter = landingCenterY(at: originalOrder.count - 1) + 4
            let clampedVisualCenter = min(maxVisualCenter, max(minVisualCenter, rawCenter))
            self.translationY = clampedVisualCenter - originalSpan.midY

            var bestIndex = sourceIndex
            var bestDistance = abs(rawCenter - landingCenterY(at: sourceIndex))
            for index in 0..<originalOrder.count {
                let distance = abs(rawCenter - landingCenterY(at: index))
                if distance + 0.001 < bestDistance {
                    bestDistance = distance
                    bestIndex = index
                }
            }

            let updated = candidateOrder(at: bestIndex)
            let moved = updated != targetOrder
            targetOrder = updated
            return moved
        }

        mutating func cancel() {
            isCancelled = true
            targetOrder = originalOrder
            translationY = 0
        }

        func rowOffsetY(for route: RouteKind) -> CGFloat {
            if route == dragged {
                return translationY
            }
            let origY = metrics.slotSpan(for: route, in: originalOrder).minY
            let targetY = metrics.slotSpan(for: route, in: targetOrder).minY
            return targetY - origY
        }

        var landingSlotMinY: CGFloat {
            metrics.slotSpan(for: dragged, in: targetOrder).minY
        }

        var landingSlotHeight: CGFloat {
            metrics.height(for: dragged)
        }

        var insertionLineY: CGFloat {
            landingSlotMinY
        }

        func committedOrder() -> [RouteKind]? {
            hasMoved ? targetOrder : nil
        }
    }
}

private struct RoutePriorityHeader: View {
    let order: [RouteKind]
    let highlightedRoute: RouteKind?
    let configured: Set<RouteKind>
    let disabled: Set<RouteKind>

    var body: some View {
        ViewThatFits(in: .horizontal) {
            spreadRow
            ScrollView(.horizontal, showsIndicators: false) {
                compactRow
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 14,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 14,
                style: .continuous
            )
            .fill(Palette.raised)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("host.routes.priority")
    }

    private var spreadRow: some View {
        HStack(spacing: 0) {
            priorityLabel
            ForEach(Array(order.enumerated()), id: \.element) { index, route in
                Spacer(minLength: index == 0 ? 8 : 4)
                if index > 0 {
                    priorityArrow
                    Spacer(minLength: 4)
                }
                priorityPill(route: route, index: index)
            }
        }
    }

    private var compactRow: some View {
        HStack(spacing: 6) {
            priorityLabel
            ForEach(Array(order.enumerated()), id: \.element) { index, route in
                if index > 0 {
                    priorityArrow
                }
                priorityPill(route: route, index: index)
            }
        }
    }

    private var priorityLabel: some View {
        Text("Priority")
            .settingsFont(12, weight: .medium, relativeTo: .caption)
            .foregroundStyle(Palette.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var priorityArrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Palette.muted)
            .fixedSize()
            .accessibilityHidden(true)
    }

    private func priorityPill(route: RouteKind, index: Int) -> some View {
        let isConfigured = configured.contains(route)
        let isOff = isConfigured && disabled.contains(route)
        let isHighlighted = !isOff && highlightedRoute == route
        let isEnabled = isConfigured && !isOff
        let neutralBg = Palette.activeTheme.isLight ? Palette.panel : Palette.background
        let fill = isHighlighted ? Palette.accentTint : neutralBg
        let border = isHighlighted ? TopologyTone.accent.borderColor : Palette.lineStrong
        let textColor = isHighlighted ? Palette.accentText : isEnabled ? Palette.text : Palette.secondary

        return HStack(spacing: 4) {
            Text(verbatim: "\(index + 1)")
            Text(route.shortLabel)
        }
        .settingsFont(12, weight: .medium, relativeTo: .caption)
        .foregroundStyle(textColor)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(border, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(route.title), priority \(index + 1) of \(order.count)")
        .accessibilityValue(
            isHighlighted
                ? AppLocale.string(LocalizedStringResource("route.status.active", defaultValue: "Active", comment: "Route status badge when currently connected without latency"))
                : isOff ? AppLocale.string("Off") : ""
        )
        .accessibilityIdentifier("host.routes.priority.\(route.rawValue)")
    }
}

private struct RouteInsertionIndicator: View {
    var body: some View {
        HStack(spacing: -1) {
            Circle()
                .fill(Palette.accent)
                .frame(width: 8, height: 8)
            Rectangle()
                .fill(Palette.accent)
                .frame(height: 2)
        }
        .padding(.leading, 2)
        .padding(.trailing, 4)
    }
}

private struct RouteReorderHandle: View {
    let isDragging: Bool
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void
    let onCancelled: () -> Void

    var body: some View {
        ZStack {
            GripDots()
                .foregroundStyle(isDragging ? Palette.accent : Palette.secondary)
                .allowsHitTesting(false)
            RouteReorderPanSurface(
                onBegan: onBegan,
                onChanged: onChanged,
                onEnded: onEnded,
                onCancelled: onCancelled
            )
        }
        .contentShape(Rectangle())
    }
}

private struct RouteReorderPanSurface: UIViewRepresentable {
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onBegan: onBegan, onChanged: onChanged, onEnded: onEnded, onCancelled: onCancelled)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.name = "route.reorder.pan"
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onBegan = onBegan
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onCancelled = onCancelled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onBegan: () -> Void
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat) -> Void
        var onCancelled: () -> Void

        init(
            onBegan: @escaping () -> Void,
            onChanged: @escaping (CGFloat) -> Void,
            onEnded: @escaping (CGFloat) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.onBegan = onBegan
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view?.window)
            let t = pan.translation(in: pan.view?.window)
            return abs(v.y) >= abs(v.x) * 0.35 || abs(t.y) >= 4
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIScreenEdgePanGestureRecognizer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if otherGestureRecognizer is UIScreenEdgePanGestureRecognizer { return false }
            // Wait for the handle pan before letting an enclosing ScrollView scroll vertically.
            return otherGestureRecognizer.view is UIScrollView
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            let dy = pan.translation(in: pan.view?.window).y
            switch pan.state {
            case .began:
                onBegan()
                onChanged(dy)
            case .changed:
                onChanged(dy)
            case .ended:
                onEnded(dy)
            case .cancelled, .failed:
                onCancelled()
            default:
                break
            }
        }
    }
}

private struct GripDots: View {
    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 3) {
                    Circle().frame(width: 2.4, height: 2.4)
                    Circle().frame(width: 2.4, height: 2.4)
                }
            }
        }
    }
}
