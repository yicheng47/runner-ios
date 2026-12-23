import CoreGraphics
import Foundation

enum TopologyMode: Equatable, Sendable {
    case mixed
    case relayOnly
    case directOnly
    case allOffline
    case empty
}

enum TopologyEdgeStyle: Equatable, Sendable {
    case solidActive
    case dashedStandby
    case dottedUnpaired
    case dottedRevoked
    case dashedWarning
}

enum TopologyTone: Equatable, Sendable {
    case accent
    case warning
    case danger
    case neutral
    case muted
}

struct TopologyPeerInput: Equatable, Identifiable, Sendable {
    let id: HostID
    let name: String
    let symbol: String
    let isPaired: Bool
    let isOpenSessionsHost: Bool
    let state: ConnectionState
    let activeRoute: RouteKind?
    let latencyMs: Int?
    let onlineOnRelay: Bool
    let hasUsableRelay: Bool
    let effectiveRoutes: [RouteKind]
    let configuredDirectRoutes: [RouteKind]
    let lastSeenAt: String?
    let needsYouCount: Int
    var reachableDirectRoutes: Set<RouteKind> = []
    var turnedOff = false

    var hasUsableEnabledRelay: Bool {
        onlineOnRelay && hasUsableRelay && effectiveRoutes.contains(.relay)
    }

    var standbyRoute: RouteKind? {
        guard isPaired, !turnedOff, !isOpenSessionsHost, !state.isTerminalError, state != .paused,
              state != .localNetworkDenied, state != .busy, state != .tooManyChannels else { return nil }
        return effectiveRoutes.first { $0 == .relay ? hasUsableEnabledRelay : reachableDirectRoutes.contains($0) }
    }

    var liveRoute: RouteKind? {
        guard isPaired, !turnedOff, isOpenSessionsHost, state == .connected else { return nil }
        return activeRoute
    }

    var liveLatencyMs: Int? {
        guard liveRoute != nil else { return nil }
        return latencyMs
    }

    var enabledDirectAheadOfRelay: RouteKind? {
        for route in effectiveRoutes {
            if route == .relay { return nil }
            return route
        }
        return nil
    }

    var isRelayFallback: Bool {
        liveRoute == .relay && enabledDirectAheadOfRelay != nil
    }
}

struct TopologyInput: Equatable, Sendable {
    let isSignedIn: Bool
    let isCellularOnly: Bool
    let peers: [TopologyPeerInput]
    let now: Date

    init(
        isSignedIn: Bool,
        isCellularOnly: Bool = false,
        peers: [TopologyPeerInput],
        now: Date = Date()
    ) {
        self.isSignedIn = isSignedIn
        self.isCellularOnly = isCellularOnly
        self.peers = peers
        self.now = now
    }
}

struct TopologyPeerNode: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case active(route: RouteKind, latencyMs: Int?, fallbackBadge: String?)
        case connecting(reconnecting: Bool)
        case turnedOff
        case paused
        case revoked
        case localNetworkDenied
        case error(label: String, isDanger: Bool)
        case standby(route: RouteKind, onlineOnRelay: Bool)
        case unpairedOnline
    }

    let id: HostID
    let name: String
    let symbol: String
    let kind: Kind
    let edgeStyle: TopologyEdgeStyle
    let tone: TopologyTone
    let statusText: String
    let statusSymbol: String?
    let trailingBadge: String?
    let rttLabel: String?
    let showsStatusDot: Bool
    let frame: CGRect
}

struct TopologyOverflowRow: Equatable, Sendable {
    let hiddenCount: Int
    let hiddenUnpairedCount: Int
    let label: String
    let frame: CGRect
}

struct TopologyEdge: Equatable, Sendable {
    let start: CGPoint
    let end: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let style: TopologyEdgeStyle
    let tone: TopologyTone
    let hasArrowhead: Bool
    let pillRoute: RouteKind?
    let pillText: String?
    let pillCenter: CGPoint?
}

struct TopologyOfflinePill: Equatable, Identifiable, Sendable {
    let id: HostID
    let name: String
    let shortAge: String?

    var label: String {
        if let shortAge { return "\(name) · \(shortAge)" }
        return name
    }
}

struct TopologyEmptySlot: Equatable, Identifiable, Sendable {
    enum Action: Equatable, Sendable {
        case scanQR
        case signIn
    }

    let action: Action
    let title: String
    let symbol: String
    let isAccent: Bool
    let frame: CGRect

    var id: Action { action }
}

struct TopologyLayout: Equatable, Sendable {
    static let compactWidthThreshold: CGFloat = 340
    static let maxVisiblePeerRows = 4

    let mode: TopologyMode
    let headerTitle: String
    let headerSubtitle: String
    let headerTone: TopologyTone
    let phoneBadges: [RouteKind]
    let activePhoneRoute: RouteKind?
    let phoneSubtitle: String?
    let phoneTone: TopologyTone
    let wellSize: CGSize
    let phoneFrame: CGRect
    let peerNodes: [TopologyPeerNode]
    let overflowRow: TopologyOverflowRow?
    let emptySlots: [TopologyEmptySlot]
    let edges: [TopologyEdge]
    let offlinePeers: [TopologyOfflinePill]
    let footerLeft: String?
    let footerRight: String?

    static func shouldUseCompactStrip(availableWidth: CGFloat, isAccessibilityDynamicType: Bool) -> Bool {
        availableWidth < compactWidthThreshold || isAccessibilityDynamicType
    }

    static func compute(input: TopologyInput, width: CGFloat) -> TopologyLayout {
        let clampedWidth = max(320, width)
        let paired = input.peers.filter(\.isPaired)
        let unpairedOnline = input.peers.filter { !$0.isPaired && $0.onlineOnRelay && $0.hasUsableRelay }

        if paired.isEmpty && unpairedOnline.isEmpty {
            return computeEmpty(input: input, width: clampedWidth)
        }

        var classified: [(peer: TopologyPeerInput, kind: TopologyPeerNode.Kind)] = []
        var offline: [TopologyOfflinePill] = []

        for peer in paired {
            if peer.state == .unknownDevice {
                classified.append((peer, .revoked))
            } else if peer.turnedOff {
                classified.append((peer, .turnedOff))
            } else if peer.state == .localNetworkDenied {
                classified.append((peer, .localNetworkDenied))
            } else if peer.state == .paused {
                classified.append((peer, .paused))
            } else if peer.state.isTerminalError || peer.state == .busy || peer.state == .tooManyChannels {
                let isDanger = peer.state == .keyMismatch || peer.state == .badHandshake
                classified.append((peer, .error(label: shortErrorLabel(peer.state), isDanger: isDanger)))
            } else if let route = peer.liveRoute {
                let fallbackBadge: String? = peer.isRelayFallback ? AppLocale.string("Fallback") : nil
                classified.append((peer, .active(route: route, latencyMs: peer.liveLatencyMs, fallbackBadge: fallbackBadge)))
            } else if peer.isOpenSessionsHost && (peer.state == .connecting || peer.state == .reconnecting || peer.state == .connected) {
                classified.append((peer, .connecting(reconnecting: peer.state == .reconnecting)))
            } else if let preferred = peer.standbyRoute {
                classified.append((peer, .standby(route: preferred, onlineOnRelay: peer.hasUsableEnabledRelay)))
            } else {
                offline.append(TopologyOfflinePill(
                    id: peer.id,
                    name: peer.name,
                    shortAge: shortOfflineAge(seen: peer.lastSeenAt, now: input.now)
                ))
            }
        }

        for peer in unpairedOnline {
            classified.append((peer, .unpairedOnline))
        }

        if classified.isEmpty {
            return computeAllOffline(offline: offline, pairedCount: paired.count, width: clampedWidth)
        }

        let activePeer = classified.first {
            if case .active = $0.kind { return true }
            return false
        }
        let hasAttention = classified.contains {
            switch $0.kind {
            case .revoked, .localNetworkDenied, .paused, .error: true
            default: false
            }
        }
        let hasDirectCapablePeer = classified.contains { item in
            switch item.kind {
            case .active(let route, _, _): route != .relay
            case .standby(let route, _): route != .relay
            case .localNetworkDenied: true
            case .revoked, .error: !item.peer.configuredDirectRoutes.isEmpty
            default: false
            }
        }
        let hasVerifiedDirectStandby = classified.contains { item in
            if case .standby(let route, _) = item.kind {
                return route != .relay
            }
            return false
        }

        let mode: TopologyMode
        if !input.isSignedIn {
            mode = .directOnly
        } else if !hasDirectCapablePeer {
            mode = .relayOnly
        } else if let activePeer, case .active(let route, _, _) = activePeer.kind, route == .relay, !hasAttention, !hasVerifiedDirectStandby {
            mode = .relayOnly
        } else {
            mode = .mixed
        }

        let visibleCount = classified.count > maxVisiblePeerRows ? maxVisiblePeerRows - 1 : classified.count
        if let openIndex = classified[visibleCount...].firstIndex(where: { $0.peer.isOpenSessionsHost }) {
            classified.swapAt(visibleCount - 1, openIndex)
        }
        let displayedItems = classified.prefix(visibleCount)
        let hiddenItems = classified.dropFirst(visibleCount)

        let rowCount = displayedItems.count + (hiddenItems.isEmpty ? 0 : 1)
        let topPad: CGFloat = 12
        let bottomPad: CGFloat = 12
        let rowHeight: CGFloat = 46
        let rowGap: CGFloat = 10
        let rowsHeight = CGFloat(rowCount) * rowHeight + CGFloat(max(0, rowCount - 1)) * rowGap
        let minWellHeight: CGFloat = 118
        let wellHeight = max(minWellHeight, topPad + rowsHeight + bottomPad)

        let leftX: CGFloat = 12
        let leftWidth: CGFloat = min(100, max(92, (clampedWidth * 0.26).rounded()))
        let gap: CGFloat = min(76, max(66, (clampedWidth * 0.20).rounded()))
        let peerX = leftX + leftWidth + gap
        let peerWidth = max(140, clampedWidth - peerX - 12)

        let activePhoneRoute: RouteKind? = {
            if let activePeer, case .active(let route, _, _) = activePeer.kind {
                return route
            }
            return nil
        }()
        let relayIsFallback: Bool = {
            if let activePeer, case .active(let route, _, let fallbackBadge) = activePeer.kind {
                return route == .relay && fallbackBadge != nil
            }
            return false
        }()

        var phoneBadges = [RouteKind.lan, .tailscale].filter { route in
            classified.contains { item in
                !item.peer.turnedOff && (item.peer.liveRoute == route || item.peer.reachableDirectRoutes.contains(route)
                    || (route == .lan && item.peer.state == .localNetworkDenied))
            }
        }
        let hasRelayPresence = input.isSignedIn && classified.contains { item in
            item.peer.liveRoute == .relay
                || item.peer.hasUsableEnabledRelay
                || (!item.peer.isPaired && item.peer.onlineOnRelay && item.peer.hasUsableRelay)
        }
        if hasRelayPresence {
            phoneBadges.append(.relay)
        }

        let phoneSubtitle: String? = (mode == .relayOnly && input.isCellularOnly) ? AppLocale.string("Away · Cellular") : nil
        let phoneHeight: CGFloat = {
            if !phoneBadges.isEmpty && phoneSubtitle != nil { return 84 }
            if !phoneBadges.isEmpty || phoneSubtitle != nil { return 74 }
            return 58
        }()
        let phoneFrame = CGRect(
            x: leftX,
            y: ((wellHeight - phoneHeight) / 2).rounded(),
            width: leftWidth,
            height: phoneHeight
        )

        let startRowsY = ((wellHeight - rowsHeight) / 2).rounded()
        var peerNodes: [TopologyPeerNode] = []
        var edges: [TopologyEdge] = []

        for (index, item) in displayedItems.enumerated() {
            let y = startRowsY + CGFloat(index) * (rowHeight + rowGap)
            let frame = CGRect(x: peerX, y: y, width: peerWidth, height: rowHeight)
            let built = makePeerNode(peer: item.peer, kind: item.kind, frame: frame)
            peerNodes.append(built)
            if built.kind == .turnedOff { continue }

            let activeRoute: RouteKind? = {
                if case .active(let route, _, _) = built.kind { return route }
                return nil
            }()
            let hasArrowhead = activeRoute != nil
            let geom = edgeGeometry(from: phoneFrame, to: CGPoint(x: frame.minX, y: frame.midY), hasPill: built.rttLabel != nil)
            edges.append(TopologyEdge(
                start: geom.start,
                end: geom.end,
                control1: geom.c1,
                control2: geom.c2,
                style: built.edgeStyle,
                tone: built.tone,
                hasArrowhead: hasArrowhead,
                pillRoute: built.rttLabel != nil ? activeRoute : nil,
                pillText: built.rttLabel,
                pillCenter: built.rttLabel != nil ? geom.pillCenter : nil
            ))
        }

        var overflowRow: TopologyOverflowRow?
        if !hiddenItems.isEmpty {
            let y = startRowsY + CGFloat(displayedItems.count) * (rowHeight + rowGap)
            let frame = CGRect(x: peerX, y: y, width: peerWidth, height: rowHeight)
            let hiddenUnpaired = hiddenItems.filter { !$0.peer.isPaired }.count
            let label = hiddenUnpaired > 0
                ? AppLocale.string("+\(hiddenItems.count) more (\(hiddenUnpaired) pair)")
                : AppLocale.string("+\(hiddenItems.count) more")
            overflowRow = TopologyOverflowRow(
                hiddenCount: hiddenItems.count,
                hiddenUnpairedCount: hiddenUnpaired,
                label: label,
                frame: frame
            )
            let geom = edgeGeometry(from: phoneFrame, to: CGPoint(x: frame.minX, y: frame.midY), hasPill: false)
            edges.append(TopologyEdge(
                start: geom.start,
                end: geom.end,
                control1: geom.c1,
                control2: geom.c2,
                style: .dottedUnpaired,
                tone: .muted,
                hasArrowhead: false,
                pillRoute: nil,
                pillText: nil,
                pillCenter: nil
            ))
        }

        let header = makeHeader(
            mode: mode,
            classified: classified,
            offlineCount: offline.count,
            totalCount: paired.count + unpairedOnline.count
        )
        let phoneTone: TopologyTone = header.tone
        let footer = makeFooter(mode: mode, hasRevoked: classified.contains { if case .revoked = $0.kind { return true }; return false }, relayIsFallback: relayIsFallback, hasOverflow: overflowRow != nil)

        return TopologyLayout(
            mode: mode,
            headerTitle: header.title,
            headerSubtitle: header.subtitle,
            headerTone: header.tone,
            phoneBadges: phoneBadges,
            activePhoneRoute: activePhoneRoute,
            phoneSubtitle: phoneSubtitle,
            phoneTone: phoneTone,
            wellSize: CGSize(width: clampedWidth, height: wellHeight),
            phoneFrame: phoneFrame,
            peerNodes: peerNodes,
            overflowRow: overflowRow,
            emptySlots: [],
            edges: edges,
            offlinePeers: offline,
            footerLeft: footer.left,
            footerRight: footer.right
        )
    }

    private static func computeAllOffline(offline: [TopologyOfflinePill], pairedCount: Int, width: CGFloat) -> TopologyLayout {
        let wellHeight: CGFloat = 96
        let phoneWidth: CGFloat = min(196, width - 48)
        let phoneHeight: CGFloat = 58
        let phoneFrame = CGRect(
            x: ((width - phoneWidth) / 2).rounded(),
            y: ((wellHeight - phoneHeight) / 2).rounded(),
            width: phoneWidth,
            height: phoneHeight
        )
        let countLabel = AppLocale.string("\(pairedCount) paired computers offline")
        return TopologyLayout(
            mode: .allOffline,
            headerTitle: AppLocale.string("This iPhone · All offline"),
            headerSubtitle: countLabel,
            headerTone: .muted,
            phoneBadges: [],
            activePhoneRoute: nil,
            phoneSubtitle: AppLocale.string("No active links right now"),
            phoneTone: .muted,
            wellSize: CGSize(width: width, height: wellHeight),
            phoneFrame: phoneFrame,
            peerNodes: [],
            overflowRow: nil,
            emptySlots: [],
            edges: [],
            offlinePeers: offline,
            footerLeft: nil,
            footerRight: nil
        )
    }

    private static func computeEmpty(input: TopologyInput, width: CGFloat) -> TopologyLayout {
        let leftX: CGFloat = 12
        let leftWidth: CGFloat = min(100, max(86, (width * 0.26).rounded()))
        let gap: CGFloat = 34
        let slotX = leftX + leftWidth + gap
        let slotWidth = max(160, width - slotX - 12)
        let slotHeight: CGFloat = 40
        let slotGap: CGFloat = 10
        let showSignIn = !input.isSignedIn
        let slotCount = showSignIn ? 2 : 1
        let slotsHeight = CGFloat(slotCount) * slotHeight + CGFloat(slotCount - 1) * slotGap
        let wellHeight: CGFloat = max(116, slotsHeight + 28)
        let phoneHeight: CGFloat = 56
        let phoneFrame = CGRect(x: leftX, y: ((wellHeight - phoneHeight) / 2).rounded(), width: leftWidth, height: phoneHeight)
        let startY = ((wellHeight - slotsHeight) / 2).rounded()

        var slots: [TopologyEmptySlot] = []
        var edges: [TopologyEdge] = []

        let qrFrame = CGRect(x: slotX, y: startY, width: slotWidth, height: slotHeight)
        slots.append(TopologyEmptySlot(
            action: .scanQR,
            title: AppLocale.string("Scan QR code or paste link"),
            symbol: "qrcode.viewfinder",
            isAccent: true,
            frame: qrFrame
        ))
        let startPt = CGPoint(x: phoneFrame.maxX, y: phoneFrame.midY)
        edges.append(TopologyEdge(
            start: startPt,
            end: CGPoint(x: qrFrame.minX, y: qrFrame.midY),
            control1: CGPoint(x: startPt.x + gap * 0.5, y: startPt.y),
            control2: CGPoint(x: qrFrame.minX - gap * 0.5, y: qrFrame.midY),
            style: .dashedStandby,
            tone: .accent,
            hasArrowhead: false,
            pillRoute: nil,
            pillText: nil,
            pillCenter: nil
        ))

        if showSignIn {
            let signInFrame = CGRect(x: slotX, y: startY + slotHeight + slotGap, width: slotWidth, height: slotHeight)
            slots.append(TopologyEmptySlot(
                action: .signIn,
                title: AppLocale.string("Sign in for Runner relay"),
                symbol: "cloud",
                isAccent: false,
                frame: signInFrame
            ))
            edges.append(TopologyEdge(
                start: startPt,
                end: CGPoint(x: signInFrame.minX, y: signInFrame.midY),
                control1: CGPoint(x: startPt.x + gap * 0.5, y: startPt.y),
                control2: CGPoint(x: signInFrame.minX - gap * 0.5, y: signInFrame.midY),
                style: .dashedStandby,
                tone: .muted,
                hasArrowhead: false,
                pillRoute: nil,
                pillText: nil,
                pillCenter: nil
            ))
        }

        return TopologyLayout(
            mode: .empty,
            headerTitle: AppLocale.string("This iPhone · No computers"),
            headerSubtitle: input.isSignedIn
                ? AppLocale.string("Scan a QR code or paste a link to add a computer")
                : AppLocale.string("Scan a QR code or sign in to discover hosts"),
            headerTone: .muted,
            phoneBadges: [],
            activePhoneRoute: nil,
            phoneSubtitle: nil,
            phoneTone: .muted,
            wellSize: CGSize(width: width, height: wellHeight),
            phoneFrame: phoneFrame,
            peerNodes: [],
            overflowRow: nil,
            emptySlots: slots,
            edges: edges,
            offlinePeers: [],
            footerLeft: nil,
            footerRight: nil
        )
    }

    private static func makePeerNode(
        peer: TopologyPeerInput,
        kind: TopologyPeerNode.Kind,
        frame: CGRect
    ) -> TopologyPeerNode {
        switch kind {
        case .active(let route, let latencyMs, let fallbackBadge):
            let rttText = latencyMs.map { HostLatency(milliseconds: $0).label }
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .solidActive,
                tone: .accent,
                statusText: AppLocale.string(LocalizedStringResource("topology.status.active_route", defaultValue: "Active · \(route.shortLabel)", comment: "Active route status on topology node")),
                statusSymbol: nil,
                trailingBadge: fallbackBadge,
                rttLabel: rttText,
                showsStatusDot: true,
                frame: frame
            )

        case .connecting(let reconnecting):
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dashedStandby,
                tone: .neutral,
                statusText: reconnecting ? AppLocale.string("Reconnecting…") : AppLocale.string("Connecting…"),
                statusSymbol: nil,
                trailingBadge: nil,
                rttLabel: nil,
                showsStatusDot: false,
                frame: frame
            )

        case .turnedOff:
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dashedStandby,
                tone: .muted,
                statusText: AppLocale.string("Turned off"),
                statusSymbol: "power",
                trailingBadge: nil,
                rttLabel: nil,
                showsStatusDot: false,
                frame: frame
            )

        case .paused:
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dashedWarning,
                tone: .warning,
                statusText: AppLocale.string("Paused"),
                statusSymbol: nil,
                trailingBadge: nil,
                rttLabel: nil,
                showsStatusDot: true,
                frame: frame
            )

        case .revoked:
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dottedRevoked,
                tone: .danger,
                statusText: AppLocale.string("Revoked"),
                statusSymbol: nil,
                trailingBadge: AppLocale.string("Re-pair"),
                rttLabel: nil,
                showsStatusDot: true,
                frame: frame
            )

        case .localNetworkDenied:
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dashedWarning,
                tone: .warning,
                statusText: AppLocale.string("LAN access off"),
                statusSymbol: nil,
                trailingBadge: nil,
                rttLabel: nil,
                showsStatusDot: true,
                frame: frame
            )

        case .error(let label, let isDanger):
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: isDanger ? .dottedRevoked : .dashedWarning,
                tone: isDanger ? .danger : .warning,
                statusText: label,
                statusSymbol: nil,
                trailingBadge: nil,
                rttLabel: nil,
                showsStatusDot: true,
                frame: frame
            )

        case .standby(let route, _):
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dashedStandby,
                tone: .neutral,
                statusText: AppLocale.string("Standby · \(route.shortLabel)"),
                statusSymbol: nil,
                trailingBadge: nil,
                rttLabel: nil,
                showsStatusDot: false,
                frame: frame
            )

        case .unpairedOnline:
            return TopologyPeerNode(
                id: peer.id,
                name: peer.name,
                symbol: peer.symbol,
                kind: kind,
                edgeStyle: .dottedUnpaired,
                tone: .muted,
                statusText: AppLocale.string("Online · Not paired"),
                statusSymbol: nil,
                trailingBadge: AppLocale.string("Pair"),
                rttLabel: nil,
                showsStatusDot: false,
                frame: frame
            )
        }
    }

    private static func edgeGeometry(
        from phoneFrame: CGRect,
        to endPoint: CGPoint,
        hasPill: Bool
    ) -> (start: CGPoint, end: CGPoint, c1: CGPoint, c2: CGPoint, pillCenter: CGPoint?) {
        if endPoint.y < phoneFrame.minY - 8 {
            let start = CGPoint(x: (phoneFrame.minX + phoneFrame.width * 0.74).rounded(), y: phoneFrame.minY)
            let dx = endPoint.x - start.x
            let c1 = CGPoint(x: start.x, y: endPoint.y)
            let c2 = CGPoint(x: start.x + dx * 0.35, y: endPoint.y)
            let pillCenter = hasPill ? CGPoint(x: (start.x + dx * 0.56).rounded(), y: endPoint.y) : nil
            return (start, endPoint, c1, c2, pillCenter)
        }
        if endPoint.y > phoneFrame.maxY + 8 {
            let start = CGPoint(x: (phoneFrame.minX + phoneFrame.width * 0.74).rounded(), y: phoneFrame.maxY)
            let dx = endPoint.x - start.x
            let c1 = CGPoint(x: start.x, y: endPoint.y)
            let c2 = CGPoint(x: start.x + dx * 0.35, y: endPoint.y)
            let pillCenter = hasPill ? CGPoint(x: (start.x + dx * 0.56).rounded(), y: endPoint.y) : nil
            return (start, endPoint, c1, c2, pillCenter)
        }
        let clampedY = min(phoneFrame.maxY - 12, max(phoneFrame.minY + 12, endPoint.y))
        let start = CGPoint(x: phoneFrame.maxX, y: (phoneFrame.midY * 0.55 + clampedY * 0.45).rounded())
        let dx = endPoint.x - start.x
        let c1 = CGPoint(x: start.x + dx * 0.48, y: start.y)
        let c2 = CGPoint(x: endPoint.x - dx * 0.48, y: endPoint.y)
        let pillCenter = hasPill ? cubicPoint(t: 0.46, p0: start, p1: c1, p2: c2, p3: endPoint) : nil
        return (start, endPoint, c1, c2, pillCenter)
    }

    private static func cubicPoint(t: CGFloat, p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint) -> CGPoint {
        let u = 1 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }

    private static func makeHeader(
        mode: TopologyMode,
        classified: [(peer: TopologyPeerInput, kind: TopologyPeerNode.Kind)],
        offlineCount: Int,
        totalCount: Int
    ) -> (title: String, subtitle: String, tone: TopologyTone) {
        let revokedCount = classified.filter { if case .revoked = $0.kind { return true }; return false }.count
        let errorCount = classified.filter { if case .error = $0.kind { return true }; return false }.count
        let dangerError = classified.contains { if case .error(_, let isDanger) = $0.kind { return isDanger }; return false }
        let deniedCount = classified.filter { if case .localNetworkDenied = $0.kind { return true }; return false }.count
        let offCount = classified.filter { $0.kind == .turnedOff }.count
        let standbyCount = classified.filter { if case .standby = $0.kind { return true }; return false }.count
        let unpairedCount = classified.filter { if case .unpairedOnline = $0.kind { return true }; return false }.count

        if revokedCount > 0 || errorCount > 0 || deniedCount > 0 {
            var parts: [String] = []
            if revokedCount > 0 { parts.append(AppLocale.string("\(revokedCount) revoked")) }
            if errorCount > 0 { parts.append(AppLocale.string("\(errorCount) issues")) }
            if deniedCount > 0 { parts.append(AppLocale.string("\(deniedCount) local network off")) }
            if standbyCount > 0 { parts.append(AppLocale.string("\(standbyCount) standby")) }
            if offCount > 0 { parts.append(AppLocale.string("\(offCount) turned off")) }
            if unpairedCount > 0 { parts.append(AppLocale.string("\(unpairedCount) unpaired")) }
            return (
                AppLocale.string("This iPhone · Needs attention"),
                parts.joined(separator: " · "),
                (revokedCount > 0 || dangerError) ? .danger : .warning
            )
        }

        let active = classified.first { if case .active = $0.kind { return true }; return false }

        if offCount == classified.count {
            if offlineCount > 0 {
                let offPart = AppLocale.string("\(offCount) turned off")
                let offlinePart = AppLocale.string("\(offlineCount) offline")
                return (AppLocale.string("This iPhone · No active link"), "\(offPart) · \(offlinePart)", .muted)
            }
            return (AppLocale.string("This iPhone · Turned off"), AppLocale.string("\(offCount) turned off"), .muted)
        }
        if mode == .directOnly {
            var parts = [AppLocale.string("No account")]
            if let active, case .active(let route, _, _) = active.kind {
                parts.append(AppLocale.string(LocalizedStringResource("topology.direct_only.active_route", defaultValue: "1 \(route.shortLabel)", comment: "Single active direct route in direct-only topology header, e.g. '1 LAN'")))
            }
            if standbyCount > 0 {
                parts.append(AppLocale.string("\(standbyCount) standby"))
            }
            if offCount > 0 { parts.append(AppLocale.string("\(offCount) turned off")) }
            if offlineCount > 0 {
                parts.append(AppLocale.string("\(offlineCount) offline"))
            }
            let tone: TopologyTone = active == nil ? .neutral : .accent
            return (AppLocale.string("This iPhone · Direct only"), parts.joined(separator: " · "), tone)
        }

        if mode == .relayOnly, let active, case .active(.relay, _, let fallbackBadge) = active.kind {
            var parts: [String] = []
            parts.append(fallbackBadge != nil ? AppLocale.string("1 active (Relay · fallback)") : AppLocale.string("1 active (Relay)"))
            if standbyCount > 0 { parts.append(AppLocale.string("\(standbyCount) standby")) }
            if offCount > 0 { parts.append(AppLocale.string("\(offCount) turned off")) }
            if unpairedCount > 0 { parts.append(AppLocale.string("\(unpairedCount) unpaired")) }
            return (
                AppLocale.string("This iPhone · Connected"),
                parts.joined(separator: " · "),
                .accent
            )
        }

        if classified.count > maxVisiblePeerRows {
            var parts: [String] = []
            if active != nil { parts.append(AppLocale.string("1 active")) }
            if standbyCount > 0 { parts.append(AppLocale.string("\(standbyCount) standby")) }
            if offCount > 0 { parts.append(AppLocale.string("\(offCount) turned off")) }
            if unpairedCount > 0 { parts.append(AppLocale.string("\(unpairedCount) unpaired")) }
            if offlineCount > 0 { parts.append(AppLocale.string("\(offlineCount) offline")) }
            return (AppLocale.string("This iPhone · \(totalCount) computers"), parts.joined(separator: " · "), active != nil ? .accent : .neutral)
        }

        var parts: [String] = []
        let tone: TopologyTone
        let title: String
        if let active, case .active(let route, _, _) = active.kind {
            title = AppLocale.string("This iPhone · Connected")
            parts.append(AppLocale.string("1 active (\(route.shortLabel))"))
            tone = .accent
        } else {
            title = standbyCount > 0 ? AppLocale.string("This iPhone · Standby") : AppLocale.string("This iPhone · Ready")
            tone = .neutral
        }
        if standbyCount > 0 { parts.append(AppLocale.string("\(standbyCount) standby")) }
        if offCount > 0 { parts.append(AppLocale.string("\(offCount) turned off")) }
        if unpairedCount > 0 { parts.append(AppLocale.string("\(unpairedCount) unpaired")) }
        return (title, parts.joined(separator: " · "), tone)
    }

    private static func makeFooter(
        mode: TopologyMode,
        hasRevoked: Bool,
        relayIsFallback: Bool,
        hasOverflow: Bool
    ) -> (left: String?, right: String?) {
        if mode == .directOnly {
            return (AppLocale.string("Account-free"), AppLocale.string("Zero cloud hop"))
        }
        if hasRevoked {
            return (AppLocale.string("Tap revoked node →"), AppLocale.string("QR / Link or PIN"))
        }
        if relayIsFallback {
            return (nil, AppLocale.string("Auto-upgrades on Wi-Fi"))
        }
        if hasOverflow {
            return (nil, AppLocale.string("Max \(maxVisiblePeerRows) rows"))
        }
        return (nil, AppLocale.string("LAN · TS · Relay"))
    }

    static func shortErrorLabel(_ state: ConnectionState) -> String {
        switch state {
        case .keyMismatch: AppLocale.string("Key mismatch")
        case .badHandshake: AppLocale.string("Handshake failed")
        case .unsupportedVersion: AppLocale.string("Update Runner")
        case .signedOut: AppLocale.string("Signed out")
        case .notFound: AppLocale.string("Not on account")
        case .tooManyChannels: AppLocale.string("Too many links")
        case .busy: AppLocale.string("Busy")
        default: AppLocale.string("Connection error")
        }
    }

    static func shortOfflineAge(seen: String?, now: Date) -> String? {
        guard let seen, let date = AppLocale.parseISO8601(seen) else { return nil }
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 1 {
            return AppLocale.string(LocalizedStringResource("topology.age.now", defaultValue: "now", comment: "Compact offline age under 1 minute"))
        }
        if minutes < 60 {
            return AppLocale.string(LocalizedStringResource("topology.age.minutes", defaultValue: "\(minutes)m", comment: "Compact offline age in minutes"))
        }
        if minutes < 24 * 60 {
            let hours = minutes / 60
            return AppLocale.string(LocalizedStringResource("topology.age.hours", defaultValue: "\(hours)h", comment: "Compact offline age in hours"))
        }
        let days = minutes / (24 * 60)
        return AppLocale.string(LocalizedStringResource("topology.age.days", defaultValue: "\(days)d", comment: "Compact offline age in days"))
    }
}

enum HostLinkPathState: Equatable, Sendable {
    case activeDirect(route: RouteKind, latencyMs: Int?)
    case activeRelay(latencyMs: Int?, isFallback: Bool)
    case connecting(reconnecting: Bool, route: RouteKind?)
    case standby(route: RouteKind, onlineOnRelay: Bool)
    case paused
    case localNetworkDenied
    case revoked
    case error(label: String, isDanger: Bool)
    case offline
    case turnedOff

    var tone: TopologyTone {
        switch self {
        case .activeDirect, .activeRelay: .accent
        case .connecting, .standby: .neutral
        case .turnedOff: .muted
        case .paused, .localNetworkDenied: .warning
        case .revoked: .danger
        case .error(_, let isDanger): isDanger ? .danger : .warning
        case .offline: .muted
        }
    }

    var pillText: String {
        switch self {
        case .activeDirect(let route, let latencyMs):
            let routeLabel = route == .tailscale ? "TS" : AppLocale.string("LAN")
            if let latencyMs {
                return "\(routeLabel) · \(HostLatency(milliseconds: latencyMs).label)"
            }
            return routeLabel
        case .activeRelay(let latencyMs, _):
            let relayLabel = AppLocale.string("Relay")
            if let latencyMs {
                return "\(relayLabel) · \(HostLatency(milliseconds: latencyMs).label)"
            }
            return relayLabel
        case .connecting(let reconnecting, let route):
            return reconnecting ? AppLocale.string("Reconnecting") : route?.shortLabel ?? AppLocale.string("Connecting…")
        case .standby(let route, _):
            switch route {
            case .lan: return AppLocale.string("Standby · LAN")
            case .tailscale: return AppLocale.string("Standby · TS")
            case .relay: return AppLocale.string("Standby · Relay")
            }
        case .paused:
            return AppLocale.string("Paused")
        case .localNetworkDenied:
            return AppLocale.string("LAN off")
        case .revoked:
            return AppLocale.string("Revoked")
        case .error(let label, _):
            return label
        case .turnedOff:
            return AppLocale.string("Turned off")
        case .offline:
            return AppLocale.string("Offline")
        }
    }

    static func resolve(peer: TopologyPeerInput) -> HostLinkPathState {
        if peer.state == .unknownDevice { return .revoked }
        if peer.turnedOff { return .turnedOff }
        if peer.state == .localNetworkDenied { return .localNetworkDenied }
        if peer.state == .paused { return .paused }
        if peer.state.isTerminalError || peer.state == .busy || peer.state == .tooManyChannels {
            let isDanger = peer.state == .keyMismatch || peer.state == .badHandshake
            return .error(label: TopologyLayout.shortErrorLabel(peer.state), isDanger: isDanger)
        }
        if let liveRoute = peer.liveRoute {
            if liveRoute == .relay {
                return .activeRelay(latencyMs: peer.liveLatencyMs, isFallback: peer.isRelayFallback)
            }
            return .activeDirect(route: liveRoute, latencyMs: peer.liveLatencyMs)
        }
        if peer.isOpenSessionsHost && (peer.state == .connecting || peer.state == .reconnecting) {
            return .connecting(reconnecting: peer.state == .reconnecting, route: peer.effectiveRoutes.count == 1 ? peer.effectiveRoutes.first : nil)
        }
        if peer.isOpenSessionsHost && peer.state == .connected {
            return .connecting(reconnecting: false, route: nil)
        }
        if let route = peer.standbyRoute {
            return .standby(route: route, onlineOnRelay: peer.hasUsableEnabledRelay)
        }
        return .offline
    }
}
