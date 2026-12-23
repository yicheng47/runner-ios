import SwiftUI

@MainActor
extension TopologyTone {
    var strokeColor: Color {
        switch self {
        case .accent: Palette.accent
        case .warning: Palette.warning
        case .danger: Palette.danger
        case .neutral: Palette.topoEdgeNeutral
        case .muted: Palette.topoEdgeMuted
        }
    }

    var textColor: Color {
        switch self {
        case .accent: Palette.accentText
        case .warning: Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning
        case .danger: Palette.danger
        case .neutral: Palette.secondary
        case .muted: Palette.muted
        }
    }

    var tintColor: Color {
        switch self {
        case .accent: Palette.accentTint
        case .warning: Palette.warnTint
        case .danger: Palette.dangerTint
        case .neutral, .muted: Palette.raised
        }
    }

    var borderColor: Color {
        let isLight = Palette.activeTheme.isLight
        switch self {
        case .accent: return Palette.accent.opacity(isLight ? 0.42 : 0.36)
        case .warning: return Palette.warning.opacity(isLight ? 0.45 : 0.38)
        case .danger: return Palette.danger.opacity(isLight ? 0.45 : 0.38)
        case .neutral: return Palette.lineStrong
        case .muted: return Palette.line
        }
    }
}

private func topologyRouteSymbol(_ route: RouteKind) -> String {
    switch route {
    case .lan: "wifi"
    case .tailscale: "network"
    case .relay: "cloud"
    }
}

struct RemoteTopologyCard: View {
    let input: TopologyInput
    let onSelectHost: (HostID) -> Void
    let onPairPIN: (HostID) -> Void
    let onScanQR: () -> Void
    let onSignIn: () -> Void
    let onScrollToList: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var measuredWidth: CGFloat = 358

    var body: some View {
        let useCompact = TopologyLayout.shouldUseCompactStrip(
            availableWidth: measuredWidth,
            isAccessibilityDynamicType: dynamicTypeSize.isAccessibilitySize
        )
        let layout = TopologyLayout.compute(input: input, width: max(320, measuredWidth))

        VStack(spacing: 0) {
            header(layout)
            SettingsSeparator()

            if useCompact {
                compactStrip(layout)
            } else {
                graphWell(layout)
            }

            if !layout.offlinePeers.isEmpty || layout.footerLeft != nil || layout.footerRight != nil {
                SettingsSeparator()
                footerBar(layout, compact: useCompact)
            }
        }
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.line, lineWidth: 1)
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0, abs(width - measuredWidth) > 0.5 {
                measuredWidth = width
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("computers.topology")
    }

    private func header(_ layout: TopologyLayout) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(layout.headerTone.tintColor)
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(layout.headerTone.strokeColor)
                    .frame(width: 8, height: 8)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(layout.headerTitle)
                    .settingsFont(15, weight: .semibold)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(layout.headerSubtitle)
                    .settingsFont(12, relativeTo: .caption)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("computers.topology.header")
    }

    private func graphWell(_ layout: TopologyLayout) -> some View {
        ZStack(alignment: .topLeading) {
            Palette.topoWell

            Canvas { context, size in
                drawDotGrid(in: &context, size: size)

                for edge in layout.edges {
                    var curve = Path()
                    curve.move(to: edge.start)
                    curve.addCurve(to: edge.end, control1: edge.control1, control2: edge.control2)
                    context.stroke(curve, with: .color(edge.tone.strokeColor), style: strokeStyle(for: edge.style))

                    if edge.hasArrowhead {
                        drawArrowhead(in: &context, tip: edge.end, color: edge.tone.strokeColor)
                    }
                }
            }
            .accessibilityHidden(true)

            // RTT pills on active edges (opaque $panel backing so Bézier curves never bleed through)
            ForEach(Array(layout.edges.enumerated()), id: \.offset) { _, edge in
                if let text = edge.pillText, let center = edge.pillCenter {
                    HStack(spacing: 3) {
                        if let route = edge.pillRoute {
                            Image(systemName: topologyRouteSymbol(route))
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        Text(text)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(edge.tone.textColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Palette.panel, in: Capsule())
                    .overlay(Capsule().strokeBorder(edge.tone.borderColor, lineWidth: 1))
                    .position(center)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }

            // Left column: This iPhone (always vertically centered against the devices)
            phoneNode(layout)
                .frame(width: layout.phoneFrame.width, height: layout.phoneFrame.height)
                .position(x: layout.phoneFrame.midX, y: layout.phoneFrame.midY)

            // Right column: Interactive peer buttons
            ForEach(layout.peerNodes) { node in
                peerButton(node)
                    .frame(width: node.frame.width, height: node.frame.height)
                    .position(x: node.frame.midX, y: node.frame.midY)
            }

            // Right column: Overflow pill (+N more online ↓)
            if let overflow = layout.overflowRow {
                Button(action: onScrollToList) {
                    HStack(spacing: 6) {
                        Text(overflow.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Palette.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Palette.lineStrong, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(width: overflow.frame.width, height: overflow.frame.height)
                .position(x: overflow.frame.midX, y: overflow.frame.midY)
                .accessibilityIdentifier("topology.overflow")
            }

            // Empty-state clickable slots
            ForEach(layout.emptySlots) { slot in
                Button {
                    switch slot.action {
                    case .scanQR: onScanQR()
                    case .signIn: onSignIn()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: slot.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(slot.isAccent ? Palette.accentText : Palette.secondary)
                            .accessibilityHidden(true)
                        Text(slot.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(slot.isAccent ? Palette.accentText : Palette.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        slot.isAccent ? Palette.accentTint : Palette.panel,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                slot.isAccent ? Palette.accent.opacity(0.45) : Palette.lineStrong,
                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(width: slot.frame.width, height: slot.frame.height)
                .position(x: slot.frame.midX, y: slot.frame.midY)
                .accessibilityIdentifier(slot.action == .scanQR ? "topology.empty.scan" : "topology.empty.signIn")
            }
        }
        .frame(height: layout.wellSize.height)
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("computers.topology.graph")
    }

    private func phoneNode(_ layout: TopologyLayout) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "iphone")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(layout.phoneTone == .muted ? Palette.secondary : layout.phoneTone.textColor)
                .accessibilityHidden(true)

            Text("This iPhone")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)

            if !layout.phoneBadges.isEmpty {
                HStack(spacing: 3) {
                    ForEach(layout.phoneBadges) { route in
                        let isActive = layout.activePhoneRoute == route
                        let tone: TopologyTone = isActive ? .accent : .neutral
                        Text(route == .tailscale ? "TS" : route.shortLabel)
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(tone.textColor)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(tone.tintColor, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .fixedSize()
                    }
                }
            }

            if let subtitle = layout.phoneSubtitle {
                Text(subtitle)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(layout.phoneTone.borderColor, lineWidth: 1.2)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("topology.phone")
    }

    private func peerButton(_ node: TopologyPeerNode) -> some View {
        let isUnpaired = node.kind == .unpairedOnline
        let peerLabel = node.rttLabel.map { "\(node.name), \(node.statusText), \($0)" }
            ?? "\(node.name), \(node.statusText)"
        return Button {
            if isUnpaired {
                onPairPIN(node.id)
            } else {
                onSelectHost(node.id)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: node.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isUnpaired ? Palette.secondary : Palette.text)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 4) {
                        if node.showsStatusDot {
                            Circle()
                                .fill(node.tone.strokeColor)
                                .frame(width: 5, height: 5)
                                .accessibilityHidden(true)
                        } else if let statusSymbol = node.statusSymbol {
                            Image(systemName: statusSymbol)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Palette.muted)
                                .accessibilityHidden(true)
                        }
                        Text(node.statusText)
                            .font(.system(size: 10.5, weight: node.showsStatusDot ? .semibold : .medium))
                            .foregroundStyle(node.tone == .muted ? Palette.muted : node.tone.textColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let badge = node.trailingBadge {
                    peerTrailingBadge(badge, kind: node.kind)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(node.tone.borderColor, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(peerLabel)
        .accessibilityHint(isUnpaired ? AppLocale.string("Pair with relay PIN") : AppLocale.string("Open computer routes and details"))
        .accessibilityIdentifier("topology.peer.\(node.id.rawValue)")
    }

    @ViewBuilder
    private func peerTrailingBadge(_ title: String, kind: TopologyPeerNode.Kind) -> some View {
        switch kind {
        case .unpairedOnline:
            HStack(spacing: 3) {
                Image(systemName: "key")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(Palette.accentText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Palette.accentTint, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.accent.opacity(0.4), lineWidth: 1))
        case .revoked:
            HStack(spacing: 3) {
                Image(systemName: "key")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(Palette.danger)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Palette.dangerTint, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.danger.opacity(0.4), lineWidth: 1))
        default:
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Palette.warnTint, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.warning.opacity(0.4), lineWidth: 1))
        }
    }

    private func compactStrip(_ layout: TopologyLayout) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if layout.mode == .empty {
                ForEach(layout.emptySlots) { slot in
                    Button {
                        switch slot.action {
                        case .scanQR: onScanQR()
                        case .signIn: onSignIn()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: slot.symbol)
                                .foregroundStyle(slot.isAccent ? Palette.accentText : Palette.secondary)
                            Text(slot.title)
                                .settingsFont(13, weight: .semibold, relativeTo: .footnote)
                                .foregroundStyle(slot.isAccent ? Palette.accentText : Palette.text)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(
                            slot.isAccent ? Palette.accentTint : Palette.panel,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(slot.isAccent ? Palette.accent.opacity(0.4) : Palette.lineStrong, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(slot.action == .scanQR ? "topology.empty.scan" : "topology.empty.signIn")
                }
            } else if layout.mode == .allOffline {
                HStack(spacing: 8) {
                    Image(systemName: "iphone")
                        .foregroundStyle(Palette.muted)
                        .accessibilityHidden(true)
                    Text("No active links right now")
                        .settingsFont(13, relativeTo: .footnote)
                        .foregroundStyle(Palette.secondary)
                }
                .accessibilityIdentifier("topology.compact.summary")
            } else {
                compactActiveOrAttentionStrip(layout)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.topoWell)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("computers.topology.compact")
    }

    @ViewBuilder
    private func compactActiveOrAttentionStrip(_ layout: TopologyLayout) -> some View {
        let activeNode = layout.peerNodes.first {
            if case .active = $0.kind { return true }
            return false
        }
        let attentionNodes = layout.peerNodes.filter {
            switch $0.kind {
            case .revoked, .error, .localNetworkDenied, .paused: true
            default: false
            }
        }
        let connectingNode = layout.peerNodes.first {
            if case .connecting = $0.kind { return true }
            return false
        }

        if let active = activeNode {
            compactLinkRow(node: active, isActive: true)
            if !attentionNodes.isEmpty {
                Text(attentionNodes.count == 1
                    ? AppLocale.string("\(attentionNodes[0].name) needs attention below")
                    : AppLocale.string("\(attentionNodes.count) computers need attention below"))
                    .settingsFont(12, relativeTo: .caption)
                    .foregroundStyle(attentionNodes.contains { $0.tone == .danger } ? Palette.danger : (Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning))
                    .accessibilityIdentifier("topology.compact.attentionNote")
            }
        } else if let topAttention = attentionNodes.first {
            compactLinkRow(node: topAttention, isActive: false)
            if attentionNodes.count > 1 {
                Text("+\(attentionNodes.count - 1) more needing attention below")
                    .settingsFont(12, relativeTo: .caption)
                    .foregroundStyle(Palette.secondary)
            }
        } else if let connecting = connectingNode {
            compactLinkRow(node: connecting, isActive: false)
        } else if let off = layout.peerNodes.first(where: { $0.kind == .turnedOff }) {
            compactLinkRow(node: off, isActive: false)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "iphone")
                        .foregroundStyle(Palette.secondary)
                        .accessibilityHidden(true)
                    Text("No active link")
                        .settingsFont(14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(Palette.text)
                }
                Text("Select a computer below to connect or pair.")
                    .settingsFont(12, relativeTo: .caption)
                    .foregroundStyle(Palette.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("topology.compact.summary")
        }
    }

    private func compactLinkRow(node: TopologyPeerNode, isActive: Bool) -> some View {
        let activeRoute: RouteKind? = {
            if case .active(let route, _, _) = node.kind { return route }
            return nil
        }()
        let statusLine = node.rttLabel.map { "\(node.statusText) · \($0)" } ?? node.statusText
        return Button {
            onSelectHost(node.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "iphone")
                        .foregroundStyle(node.tone == .muted ? Palette.secondary : node.tone.textColor)
                        .accessibilityHidden(true)
                    Text(node.kind == .turnedOff ? node.name : AppLocale.string("iPhone → \(node.name)"))
                        .settingsFont(14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if isActive, let badge = node.trailingBadge {
                        peerTrailingBadge(badge, kind: node.kind)
                    }
                }
                HStack(spacing: 5) {
                    if let activeRoute {
                        Image(systemName: topologyRouteSymbol(activeRoute))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(node.tone.textColor)
                            .accessibilityHidden(true)
                    } else if node.showsStatusDot {
                        Circle()
                            .fill(node.tone.strokeColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    } else if let statusSymbol = node.statusSymbol {
                        Image(systemName: statusSymbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Palette.muted)
                            .accessibilityHidden(true)
                    }
                    Text(statusLine)
                        .settingsFont(12, relativeTo: .caption)
                        .foregroundStyle(node.tone == .muted ? Palette.muted : node.tone.textColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(node.tone.borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("topology.compact.active")
    }

    @ViewBuilder
    private func footerBar(_ layout: TopologyLayout, compact: Bool) -> some View {
        if !layout.offlinePeers.isEmpty {
            offlineTray(peers: layout.offlinePeers, legend: layout.footerRight)
                .padding(.horizontal, 12)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("topology.offlineTray")
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    if let left = layout.footerLeft {
                        Text(left)
                            .settingsFont(11, weight: .medium, relativeTo: .caption2)
                            .foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 4)
                    if let right = layout.footerRight {
                        Text(right)
                            .settingsFont(11, weight: .medium, relativeTo: .caption2)
                            .foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let left = layout.footerLeft {
                        Text(left)
                            .settingsFont(11, weight: .medium, relativeTo: .caption2)
                            .foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let right = layout.footerRight {
                        Text(right)
                            .settingsFont(11, weight: .medium, relativeTo: .caption2)
                            .foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func offlineTray(peers: [TopologyOfflinePill], legend: String?) -> some View {
        let count = peers.count
        return ViewThatFits(in: .horizontal) {
            if count >= 2 {
                offlineTrayNamesRow(
                    visible: Array(peers.prefix(2)),
                    total: count,
                    hidden: count - 2,
                    legend: legend
                )
            }
            offlineTrayNamesRow(
                visible: Array(peers.prefix(1)),
                total: count,
                hidden: count - 1,
                legend: legend
            )
            offlineTrayTotalRow(count: count, legend: legend)
            offlineTrayStackedFallback(count: count, legend: legend)
        }
    }

    private func offlineTrayNamesRow(
        visible: [TopologyOfflinePill],
        total: Int,
        hidden: Int,
        legend: String?
    ) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Offline (\(total))")
                    .settingsFont(11, weight: .semibold, relativeTo: .caption2)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                ForEach(visible) { pill in
                    offlinePeerButton(pill)
                }

                if hidden > 0 {
                    offlineOverflowButton(hidden: hidden)
                }
            }

            Spacer(minLength: legend != nil ? 8 : 0)

            if let legend {
                offlineLegendText(legend, singleLine: true)
            }
        }
    }

    private func offlineTrayTotalRow(count: Int, legend: String?) -> some View {
        HStack(spacing: 0) {
            offlineTotalButton(count: count)
            Spacer(minLength: legend != nil ? 8 : 0)
            if let legend {
                offlineLegendText(legend, singleLine: true)
            }
        }
    }

    private func offlineTrayStackedFallback(count: Int, legend: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            offlineTotalButton(count: count)
            if let legend {
                offlineLegendText(legend, singleLine: false)
                    .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func offlinePeerButton(_ pill: TopologyOfflinePill) -> some View {
        Button {
            onSelectHost(pill.id)
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(Palette.muted)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
                Text(pill.label)
                    .settingsFont(11, weight: .medium, relativeTo: .caption2)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Palette.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.lineStrong, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("\(pill.label), offline")
        .accessibilityHint("Open computer routes and details")
        .accessibilityIdentifier("topology.offline.\(pill.id.rawValue)")
    }

    private func offlineOverflowButton(hidden: Int) -> some View {
        Button(action: onScrollToList) {
            HStack(spacing: 3) {
                Text("+\(hidden) more")
                    .settingsFont(11, weight: .semibold, relativeTo: .caption2)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "arrow.down")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Palette.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.lineStrong, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("+\(hidden) more offline")
        .accessibilityHint("Scroll to Paired computers")
        .accessibilityIdentifier("topology.offlineOverflow")
    }

    private func offlineTotalButton(count: Int) -> some View {
        Button(action: onScrollToList) {
            HStack(spacing: 3) {
                Text("\(count) offline")
                    .settingsFont(12, weight: .semibold, relativeTo: .caption)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Palette.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.lineStrong, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("\(count) offline computers")
        .accessibilityHint("Scroll to Paired computers")
        .accessibilityIdentifier("topology.offlineTotal")
    }

    private func offlineLegendText(_ text: String, singleLine: Bool) -> some View {
        Text(text)
            .settingsFont(10, weight: .regular, relativeTo: .caption2)
            .foregroundStyle(Palette.secondary)
            .lineLimit(singleLine ? 1 : nil)
            .fixedSize(horizontal: singleLine, vertical: !singleLine)
            .accessibilityIdentifier("topology.offlineLegend")
    }

    private func strokeStyle(for style: TopologyEdgeStyle) -> StrokeStyle {
        switch style {
        case .solidActive:
            StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round)
        case .dashedStandby:
            StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [2, 4])
        case .dashedWarning:
            StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4])
        case .dottedUnpaired:
            StrokeStyle(lineWidth: 1.3, lineCap: .round, dash: [2, 4])
        case .dottedRevoked:
            StrokeStyle(lineWidth: 1.7, lineCap: .round, dash: [2, 4])
        }
    }

    private func drawDotGrid(in context: inout GraphicsContext, size: CGSize) {
        let spacing: CGFloat = 14
        let dotColor = Palette.lineStrong.opacity(Palette.activeTheme.isLight ? 0.55 : 0.42)
        var y: CGFloat = 8
        while y < size.height {
            var x: CGFloat = 8
            while x < size.width {
                let rect = CGRect(x: x - 0.85, y: y - 0.85, width: 1.7, height: 1.7)
                context.fill(Path(ellipseIn: rect), with: .color(dotColor))
                x += spacing
            }
            y += spacing
        }
    }

    private func drawArrowhead(in context: inout GraphicsContext, tip: CGPoint, color: Color) {
        var arrow = Path()
        arrow.move(to: CGPoint(x: tip.x - 6, y: tip.y - 4))
        arrow.addLine(to: CGPoint(x: tip.x - 1, y: tip.y))
        arrow.addLine(to: CGPoint(x: tip.x - 6, y: tip.y + 4))
        context.stroke(arrow, with: .color(color), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
    }
}

struct HostLinkPathCard: View {
    let hostName: String
    let hostSymbol: String
    let state: HostLinkPathState

    var body: some View {
        let borderColor: Color = switch state {
        case .revoked, .error(_, isDanger: true): Palette.danger.opacity(0.42)
        case .error(_, isDanger: false): Palette.warning.opacity(0.42)
        default: Palette.line
        }

        HostLinkPathWell(hostName: hostName, hostSymbol: hostSymbol, state: state)
            .background(Palette.topoWell, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Link path, iPhone to \(hostName), \(state.pillText)")
            .accessibilityIdentifier("host.linkPath")
    }
}

struct HostLinkPathWell: View {
    static let compactWidthThreshold: CGFloat = 330

    let hostName: String
    let hostSymbol: String
    let state: HostLinkPathState

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var measuredWidth: CGFloat = 370

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize || measuredWidth < Self.compactWidthThreshold {
                compactAccessibilityBody
            } else {
                horizontalDiagram
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0, abs(width - measuredWidth) > 0.5 {
                measuredWidth = width
            }
        }
    }

    private var compactAccessibilityBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "iphone")
                    .foregroundStyle(state.tone == .muted ? Palette.secondary : state.tone.textColor)
                Text(state == .turnedOff ? hostName : AppLocale.string("iPhone → \(hostName)"))
                    .settingsFont(14, weight: .semibold, relativeTo: .subheadline)
                    .foregroundStyle(Palette.text)
            }
            linkPill
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.topoWell)
    }

    private var horizontalDiagram: some View {
        ZStack {
            Palette.topoWell

            Canvas { context, size in
                let spacing: CGFloat = 14
                let dotColor = Palette.lineStrong.opacity(Palette.activeTheme.isLight ? 0.55 : 0.42)
                var y: CGFloat = 8
                while y < size.height {
                    var x: CGFloat = 8
                    while x < size.width {
                        context.fill(Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)), with: .color(dotColor))
                        x += spacing
                    }
                    y += spacing
                }

                guard state != .turnedOff else { return }
                let midY = size.height / 2
                let leftEnd: CGFloat = 92
                let rightStart: CGFloat = max(leftEnd + 24, size.width - 122)

                var line = Path()
                line.move(to: CGPoint(x: leftEnd, y: midY))
                line.addLine(to: CGPoint(x: rightStart, y: midY))

                let stroke: StrokeStyle = switch state {
                case .activeDirect, .activeRelay:
                    StrokeStyle(lineWidth: 2.0, lineCap: .round)
                case .standby:
                    StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 4])
                case .revoked, .error(_, isDanger: true):
                    StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [2, 4])
                case .turnedOff, .connecting, .paused, .localNetworkDenied, .error(_, isDanger: false), .offline:
                    StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4])
                }
                context.stroke(line, with: .color(state.tone.strokeColor), style: stroke)

                let hasArrow: Bool = switch state {
                case .activeDirect, .activeRelay, .standby: true
                default: false
                }
                if hasArrow {
                    var arrow = Path()
                    arrow.move(to: CGPoint(x: rightStart - 6, y: midY - 4))
                    arrow.addLine(to: CGPoint(x: rightStart - 1, y: midY))
                    arrow.addLine(to: CGPoint(x: rightStart - 6, y: midY + 4))
                    context.stroke(arrow, with: .color(state.tone.strokeColor), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                }
            }
            .accessibilityHidden(true)

            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "iphone")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(state == .offline || state == .revoked ? Palette.secondary : state.tone.textColor)
                    Text(verbatim: "iPhone")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(width: 82, height: 40)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Palette.lineStrong, lineWidth: 1)
                )

                Spacer(minLength: 10)

                centerHop
                    .layoutPriority(1)

                Spacer(minLength: 14)

                HStack(spacing: 5) {
                    Image(systemName: hostSymbol)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(
                            (state == .revoked || { if case .error(_, isDanger: true) = state { return true }; return false }())
                                ? Palette.danger
                                : (state == .offline ? Palette.secondary : Palette.text)
                        )
                    Text(hostName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(state == .offline ? Palette.secondary : Palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 8)
                .frame(width: 112, height: 40)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(state.tone.borderColor, lineWidth: 1)
                )
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 74)
    }

    @ViewBuilder
    private var centerHop: some View {
        if state == .turnedOff {
            Image(systemName: "power")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.muted)
                .frame(width: 28, height: 28)
                .background(Palette.panel, in: Circle())
                .overlay(Circle().strokeBorder(Palette.lineStrong, lineWidth: 1))
                .accessibilityHidden(true)
        } else {
            linkPill
        }
    }

    private var linkPill: some View {
        HStack(spacing: 3.5) {
            switch state {
            case .activeRelay:
                Image(systemName: "cloud")
                    .font(.system(size: 10, weight: .semibold))
            case .activeDirect(let route, _):
                Image(systemName: topologyRouteSymbol(route))
                    .font(.system(size: 10, weight: .semibold))
            case .standby(let route, _):
                Image(systemName: topologyRouteSymbol(route))
                    .font(.system(size: 10, weight: .medium))
            case .turnedOff:
                Image(systemName: "power")
                    .font(.system(size: 10, weight: .medium))
            case .revoked:
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
            case .error:
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 9.5, weight: .semibold))
            default:
                EmptyView()
            }
            Text(state.pillText)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .foregroundStyle(state.tone == .muted ? Palette.secondary : state.tone.textColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        // Opaque $panel backing under the tint ensures dashed/dotted line never bleeds through the pill text.
        .background {
            Capsule().fill(Palette.panel)
            Capsule().fill(state.tone.tintColor)
        }
        .overlay(Capsule().strokeBorder(state.tone.borderColor, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(state.pillText)
        .accessibilityIdentifier("host.linkPath.pill")
    }
}
