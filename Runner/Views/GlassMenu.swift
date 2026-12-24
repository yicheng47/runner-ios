import SwiftUI
import UIKit

struct GlassMenuItem: Identifiable {
    enum Leading: Equatable { case none, symbol(String), tile(String, size: CGFloat, tint: Color? = nil), mark(Runtime, tint: MarkTint, avatarSeed: String? = nil), avatar(String) }
    enum Trailing: Equatable { case none, check, chevron, dot, status(StatusGlyphKind), count(Int?, selected: Bool), mission(StatusGlyphKind?, pendingAsks: Int = 0, selected: Bool), host(latency: HostLatency?, selected: Bool) }
    let id: String
    var leading: Leading
    let title: String
    var detail: Text? = nil
    var detailColor: Color? = nil
    var danger = false
    var trailing: Trailing = .none
    var height: CGFloat = 44
    var titleWeight: Font.Weight = .regular
    var titleColor: Color? = nil
    var symbolColor: Color? = nil
    var symbolSize: CGFloat = 17
    var highlightSelected = false
    var enabled = true
    var next: GlassMenuPage? = nil
    var action: () -> Void = {}
    var selected: Bool {
        switch trailing {
        case .check: true
        case .count(_, let selected), .mission(_, _, let selected), .host(_, let selected): selected
        default: false
        }
    }
}

struct GlassMenuPage {
    var title: String? = nil
    /// A small label over the title, which then reads as the page's heading and wraps.
    var titleLabel: String? = nil
    var subtitle: String? = nil
    var groups: [[GlassMenuItem]]
    var width: CGFloat = 260
    var groupTitles: [Int: String] = [:]
    var scrollableGroups: [Int: CGFloat] = [:]
    var scrollSelectedIntoView = false
    var emptyMessage: String? = nil
    /// When set, a live change to these top-level action identities dismisses the open menu instead of swapping actions under the finger.
    var actionChangeKey: [String]? = nil
    var isEmpty: Bool { groups.allSatisfy(\.isEmpty) && emptyMessage == nil }
    fileprivate var firstID: String? { groups.lazy.flatMap { $0 }.first?.id }
    fileprivate var selectedID: String? { groups.lazy.flatMap { $0 }.first(where: \.selected)?.id }
    var initialFocusID: String? { scrollSelectedIntoView ? (selectedID ?? firstID) : firstID }
    /// The page a tapped item stepped into, as this page now lists it.
    func showing(_ item: String?) -> GlassMenuPage {
        showing(item.map { [$0] } ?? [])
    }
    func showing(_ path: [String]) -> GlassMenuPage {
        var current = self
        for item in path {
            guard let next = current.groups.lazy.flatMap({ $0 }).first(where: { $0.id == item })?.next else { return current }
            current = next
        }
        return current
    }
    // Decides which side of a pressed row the menu opens on, before it has been measured.
    func estimatedHeight(rowMinHeight: CGFloat = 44) -> CGFloat {
        let rows = groups.enumerated().reduce(CGFloat.zero) { total, entry in
            let rowSum = entry.element.reduce(CGFloat.zero) { $0 + max($1.height, rowMinHeight) }
            let spacing = CGFloat(max(entry.element.count - 1, 0)) * 2
            let height = rowSum + spacing
            return total + (scrollableGroups[entry.offset].map { min(height, $0) } ?? height)
        }
        let headerHeight: CGFloat = title == nil ? 0 : (titleLabel != nil || subtitle != nil) ? 58 : 35
        let emptyHeight: CGFloat = groups.allSatisfy(\.isEmpty) && emptyMessage != nil ? 72 : 0
        return rows + emptyHeight + CGFloat(max(groups.count - 1, 0)) * 3 + CGFloat(groupTitles.count) * 24 + headerHeight + 16
    }

    var estimatedHeight: CGFloat { estimatedHeight(rowMinHeight: 44) }
}

extension GlassMenuPage {
    /// Rename, Pin, Move, Fork and Move to its own tab; then Stop or Resume; then the destructive action, each group only if it has anything left.
    static func actions(
        _ actions: [SidebarAction],
        label: (SidebarAction) -> String = \.title,
        symbol: (SidebarAction) -> String = \.symbol,
        enabled: (SidebarAction) -> Bool = { _ in true },
        move: GlassMenuPage? = nil,
        linkMission: GlassMenuPage? = nil,
        linkGroupToggle: (open: Bool, action: () -> Void)? = nil,
        tap: @escaping (SidebarAction) -> Void
    ) -> GlassMenuPage {
        let order: [[SidebarAction]] = [[.rename, .pin, .move, .linkToChat, .unlink, .fork, .moveToOwnTab], [.stop, .stopAll, .resume], [.archive, .close]]
        var groups: [[GlassMenuItem]] = order.map { group in
            actions.filter(group.contains).map { action in
                let next: GlassMenuPage? = switch action {
                case .move: move
                case .linkToChat: linkMission
                default: nil
                }
                let hasSubmenu = action == .move || action == .linkToChat
                return GlassMenuItem(id: "menu.\(action)", leading: .symbol(symbol(action)), title: label(action), danger: action == .archive || action == .close,
                                     trailing: hasSubmenu ? .chevron : .none, enabled: enabled(action), next: next) { tap(action) }
            }
        }
        if let linkGroupToggle {
            groups[0].append(
                GlassMenuItem(
                    id: "menu.toggleLinkGroup",
                    leading: .symbol(linkGroupToggle.open ? "rectangle.compress.vertical" : "rectangle.expand.vertical"),
                    title: linkGroupToggle.open ? AppLocale.string("Collapse missions") : AppLocale.string("Expand missions"),
                    action: linkGroupToggle.action
                )
            )
        }
        let nonEmptyGroups = groups.filter { !$0.isEmpty }
        return GlassMenuPage(
            groups: nonEmptyGroups,
            actionChangeKey: nonEmptyGroups.flatMap { $0 }.map { "\($0.id):\($0.title)" }
        )
    }
    @MainActor static func move(_ host: HostStore, target: Companion.ActionTarget, current: String?) -> GlassMenuPage {
        func item(_ id: String, _ symbol: String, _ title: String, _ project: String?) -> GlassMenuItem {
            GlassMenuItem(id: id, leading: .symbol(symbol), title: title, trailing: project == current ? .check : .none) { Task { await host.move(target, project: project) } }
        }
        return GlassMenuPage(title: AppLocale.string("Move to project"), groups: [
            (host.overview?.projects ?? []).map { item("menu.move.\($0.id)", "folder", $0.name, $0.id) },
            [item("menu.move.none", "clock.arrow.circlepath", AppLocale.string("No project"), nil)]
        ].filter { !$0.isEmpty })
    }
    @MainActor static func linkMission(
        _ host: HostStore,
        mission id: String,
        inTab tabID: String? = nil,
        store: Hosts? = nil,
        animateExpand: ((@MainActor () -> Void) -> Void)? = nil
    ) -> GlassMenuPage {
        guard let mission = host.mission(id) else { return GlassMenuPage(groups: []) }
        let missionProject = host.sidebarNodes.first { $0.kind.rawValue == "mission" && $0.id == id }?.parent ?? mission.project
        let projectName = missionProject.flatMap { pid in host.overview?.projects.first { $0.id == pid }?.name ?? pid }
        let title = tabID == nil ? AppLocale.string("Link to chat") : AppLocale.string("Choose a chat in this tab")
        let subtitle = tabID == nil
            ? (projectName.map { AppLocale.string("In \($0)") } ?? AppLocale.string("Outside projects"))
            : AppLocale.string("Split tab · \(projectName ?? AppLocale.string("No project"))")
        let emptyMessage = tabID == nil
            ? (projectName.map { AppLocale.string("No direct chats in \($0). Start a chat in this project to link a mission.") } ?? AppLocale.string("No direct chats outside projects. Start a chat outside projects to link a mission."))
            : AppLocale.string("No direct chats in this tab.")
        let current = mission.linkedChat?.sessionId
        let enabled = host.state == .connected && host.features.contains("linkMission") && !host.actingOnMission.contains(id)
        let items = host.linkableChatCandidates(forMission: id, inTab: tabID).compactMap { sessionID -> GlassMenuItem? in
            guard let session = host.overview?.sessions[sessionID] else { return nil }
            let runtime = Runtime(key: session.runtime)
            let stopped = host.sessionStopped(sessionID)
            let selected = sessionID == current
            return GlassMenuItem(
                id: "mission.link.\(sessionID)",
                leading: .mark(runtime, tint: .of(kind: .chat, runtime: runtime, stopped: stopped), avatarSeed: session.chatAvatarSeed),
                title: session.title,
                detail: Text(verbatim: "\(runtime.displayName) · \(host.paneState(sessionID))"),
                trailing: selected ? .check : .none,
                height: 52,
                titleWeight: .semibold,
                highlightSelected: selected,
                enabled: enabled
            ) {
                Task {
                    if let store {
                        await store.linkMission(id, to: sessionID, on: host, inTab: tabID, animateExpand: animateExpand)
                    } else {
                        await host.linkMission(id, to: sessionID)
                    }
                }
            }
        }
        return GlassMenuPage(
            title: title,
            subtitle: subtitle,
            groups: items.isEmpty ? [] : [items],
            width: 290,
            scrollableGroups: items.count > 5 ? [0: 270] : [:],
            emptyMessage: items.isEmpty ? emptyMessage : nil
        )
    }
    @MainActor private static func newSessionItems(for host: HostStore?, enabled: Bool, tap: @escaping (NewSessionKind) -> Void) -> [GlassMenuItem] {
        let features = host.map { $0.state == .connected ? $0.features : $0.lastFeatures }
        return NewSessionKind.allCases.filter { kind in features.map { kind.isSupported(by: $0) } ?? true }.map { kind in
            GlassMenuItem(id: "menu.new.\(kind.rawValue)", leading: .symbol(kind.symbol), title: kind.title, enabled: enabled) {
                tap(kind)
            }
        }
    }
    @MainActor static func new(
        _ host: HostStore?,
        project: String?,
        sessionBlocked: Bool = false,
        startSession: @escaping (NewSessionKind) -> Void = { _ in },
        newProject: @escaping () -> Void = {},
        scan: @escaping () -> Void = {}
    ) -> GlassMenuPage {
        let connected = host?.state == .connected
        let createItems = newSessionItems(for: connected ? host : nil, enabled: connected && !sessionBlocked, tap: startSession)
        let projectItems: [GlassMenuItem] = !connected || host?.canCreateProject == true ? [
            GlassMenuItem(
                id: "sessions.newProject",
                leading: .symbol("folder.badge.plus"),
                title: AppLocale.string("New project…"),
                enabled: host?.canCreateProject == true,
                action: newProject
            )
        ] : []
        var groups = [createItems, projectItems].filter { !$0.isEmpty }
        let scanIndex = groups.count
        groups.append([GlassMenuItem(
            id: "sessions.scan",
            leading: .symbol("qrcode.viewfinder"),
            title: AppLocale.string("Scan QR code…"),
            detail: Text("Pair a computer or add routes"),
            height: 54,
            titleWeight: .semibold,
            titleColor: Palette.accent,
            action: scan
        )])
        return GlassMenuPage(
            title: project.map { id in AppLocale.string("In \(host?.overview?.projects.first { $0.id == id }?.name ?? id)") },
            groups: groups,
            groupTitles: [scanIndex: AppLocale.string("COMPUTERS")]
        )
    }
    @MainActor static func project(
        _ host: HostStore,
        project id: String,
        newBlocked: Bool = false,
        startNew: @escaping (NewSessionKind) -> Void = { _ in },
        delete: @escaping () -> Void = {}
    ) -> GlassMenuPage {
        let createItems = newSessionItems(for: host, enabled: !newBlocked, tap: startNew)
        let deleteItems: [GlassMenuItem] = host.canDeleteProject ? [
            GlassMenuItem(
                id: "menu.deleteProject",
                leading: .symbol("trash"),
                title: AppLocale.string("Delete project…"),
                danger: true,
                enabled: !host.actingOnSidebar.contains(id),
                action: delete
            )
        ] : []
        let name = host.overview?.projects.first { $0.id == id }?.name ?? id
        return GlassMenuPage(title: name, groups: [createItems, deleteItems].filter { !$0.isEmpty })
    }
}

/// The glass panel and its tap-to-dismiss backdrop, shared by every menu in the app.
struct GlassMenuOverlay<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let alignment: Alignment
    var top: CGFloat = 16
    var bottom: CGFloat = 16
    var width: CGFloat = 260
    var radius: CGFloat = 18
    var anchor: UnitPoint = .top
    let identifier: String
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        let wide = typeSize.isAccessibilitySize
        ZStack(alignment: alignment) {
            Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { close() }.accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
            }
            .padding(8).frame(width: wide ? nil : width).frame(maxWidth: wide ? .infinity : nil)
            .glass(in: RoundedRectangle(cornerRadius: radius, style: .continuous), floating: true)
            .padding(.horizontal, 16).padding(.top, top).padding(.bottom, bottom)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { close() }
            .accessibilityIdentifier(identifier)
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: anchor)))
        }
        .uiTextCappedAtLarge()
    }
}

struct GlassMenuRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @UIScaledMetric(relativeTo: .body) private var scaledRowMinHeight: CGFloat = 44
    let item: GlassMenuItem
    var focus: AccessibilityFocusState<String?>.Binding
    let tap: () -> Void

    private var isHostRow: Bool { if case .host = item.trailing { true } else { false } }
    private var hasLeading: Bool { if case .none = item.leading { false } else { true } }

    var body: some View {
        Button(action: tap) {
            HStack(spacing: hasLeading ? 12 : 10) {
                if hasLeading {
                    leading
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .uiFont(.callout, weight: item.titleWeight)
                        .foregroundStyle(item.danger ? Palette.danger : item.titleColor ?? Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = item.detail {
                        detail
                            .uiFont(.badge)
                            .foregroundStyle(item.detailColor ?? Palette.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    }
                }
                Spacer(minLength: 4)
                trailing
            }
            .padding(.horizontal, hasLeading ? 10 : 12)
            .padding(.vertical, 6)
            .frame(minHeight: max(item.height, scaledRowMinHeight))
            .contentShape(Rectangle())
        }.buttonStyle(GlassMenuItemStyle(selected: item.highlightSelected))
            .accessibilityAddTraits(item.selected ? .isSelected : [])
            .accessibilityFocused(focus, equals: item.id)
    }
    @ViewBuilder private var leading: some View {
        switch item.leading {
        case .none:
            EmptyView()
        case .symbol(let name):
            Image(systemName: name).uiScaledFont(item.symbolSize, weight: .medium).foregroundStyle(item.danger ? Palette.danger : item.symbolColor ?? item.titleColor ?? Palette.text).frame(width: 30, height: 30)
        case .tile(let name, let size, let tint):
            Image(systemName: name).uiScaledFont(item.symbolSize, weight: .medium).foregroundStyle(tint ?? Palette.text)
                .frame(width: size, height: size).background(tint.map { $0.opacity(0.12) } ?? Palette.raised, in: RoundedRectangle(cornerRadius: 8))
        case .mark(let runtime, let tint, let avatarSeed):
            SessionMark(runtime: runtime, avatarSeed: avatarSeed, tint: tint, placement: .menu)
        case .avatar(let seed):
            PixelAvatar(seed: seed, size: 30)
        }
    }
    @ViewBuilder private var trailing: some View {
        switch item.trailing {
        case .mission(let glyph, let pendingAsks, let selected):
            HStack(spacing: 8) {
                if pendingAsks >= 2 && glyph != .error {
                    PendingAskCountPill(count: pendingAsks)
                } else if pendingAsks == 1 && glyph != .error {
                    StatusGlyph(kind: .approval, size: .regular, label: AppLocale.string("\(1) pending questions"))
                } else if let glyph {
                    StatusGlyph(kind: glyph, size: .regular, label: glyph.rollupAccessibilityLabel)
                }
                if selected { Image(systemName: "checkmark").uiScaledFont(14, weight: .semibold).foregroundStyle(Palette.accent) }
            }
        case .host(let latency, let selected):
            if latency != nil || selected {
                HStack(spacing: 12) {
                    if let latency {
                        HostLatencyBadge(latency: latency)
                    }
                    ZStack {
                        if selected {
                            Image(systemName: "checkmark").uiScaledFont(14, weight: .semibold).foregroundStyle(Palette.accent)
                        }
                    }.frame(width: 17, height: 17)
                }
            }
        case .none: EmptyView()
        case .check: Image(systemName: "checkmark").uiScaledFont(14, weight: .semibold).foregroundStyle(Palette.accent)
        case .chevron: Image(systemName: "chevron.right").uiScaledFont(13, weight: .semibold).foregroundStyle(Palette.muted).accessibilityHidden(true)
        case .dot: Circle().fill(Palette.accent).frame(width: 8, height: 8).accessibilityLabel("Needs you")
        case .status(let kind): StatusGlyph(kind: kind, size: .regular)
        case .count(let count, let selected):
            if count != nil || selected {
                HStack(spacing: 8) {
                    if let count {
                        Text(verbatim: "\(count)")
                            .uiFont(.badge, weight: .medium, design: .monospaced)
                            .monospacedDigit()
                            .foregroundStyle(Palette.secondary)
                            .fixedSize()
                    }
                    if selected {
                        Image(systemName: "checkmark")
                            .uiScaledFont(14, weight: .semibold)
                            .foregroundStyle(Palette.accent)
                    }
                }
            }
        }
    }
}

struct HostLatencyBadge: View {
    let latency: HostLatency
    @UIScaledMetric(relativeTo: .caption2) private var normalSize: CGFloat = 11.5
    @UIScaledMetric(relativeTo: .caption2) private var badgeSize: CGFloat = 11

    var body: some View {
        switch latency.tier {
        case .normal:
            Text(latency.label)
                .font(.system(size: normalSize, weight: .semibold, design: .monospaced))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(latency.spokenLabel)
        case .slow, .verySlow:
            let tint = latency.tier == .slow ? Palette.warning : Palette.danger
            let strokeOpacity = latency.tier == .slow ? 0.27 : 0.33
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            Text(latency.label)
                .font(.system(size: badgeSize, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
                .padding(.vertical, 2)
                .padding(.horizontal, 6)
                .background(shape.fill(tint.opacity(0.12)))
                .overlay(shape.strokeBorder(tint.opacity(strokeOpacity), lineWidth: 1))
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(latency.spokenLabel)
        }
    }
}

struct GlassMenuDivider: View {
    var body: some View { Palette.glassSeparator.frame(height: 1).padding(.vertical, 1).accessibilityHidden(true) }
}

private struct GlassMenuItemStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? Palette.text.opacity(0.08) : selected ? Palette.surfaceSelected : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Shows a page of menu items, stepping into a submenu such as Move to project in place.
struct GlassMenuPresenter: View {
    enum Placement { case top(Alignment, inset: CGFloat), at(CGPoint) }
    let page: GlassMenuPage
    let placement: Placement
    let identifier: String
    let close: () -> Void
    @State private var stepPath: [String] = []
    @State private var initialActionKey: [String]?
    @AccessibilityFocusState private var focus: String?
    private var shown: GlassMenuPage { page.showing(stepPath) }
    private var actionsChanged: Bool {
        guard let initialActionKey else { return false }
        return page.actionChangeKey != initialActionKey
    }

    init(page: GlassMenuPage, placement: Placement, identifier: String, close: @escaping () -> Void) {
        self.page = page
        self.placement = placement
        self.identifier = identifier
        self.close = close
        _initialActionKey = State(initialValue: page.actionChangeKey)
    }

    var body: some View {
        ZStack {
            Color.clear.allowsHitTesting(false)
            if !shown.isEmpty && !actionsChanged {
                Group {
                    switch placement {
                    case .top(let alignment, let inset):
                        overlay(alignment: alignment, top: inset, bottom: 16, anchor: alignment == .topTrailing ? .topTrailing : .top)
                    case .at(let point):
                        GeometryReader { proxy in
                            let frame = proxy.frame(in: .global), y = point.y - frame.minY
                            let fits = y + Self.rowOffset + shown.estimatedHeight <= frame.height - 16
                            overlay(alignment: fits ? .topLeading : .bottomLeading, top: fits ? y + Self.rowOffset : 16,
                                    bottom: fits ? 16 : max(16, frame.height - y + Self.rowOffset), anchor: fits ? .topLeading : .bottomLeading)
                        }
                    }
                }.onAppear { focus = shown.initialFocusID }
            }
        }
        // Nothing left to offer, say after a disconnect, so it must not reappear on its own.
        .onChange(of: shown.isEmpty) { _, empty in if empty { close() } }
        .onChange(of: actionsChanged) { _, changed in if changed { close() } }
    }
    // Clears the rest of the pressed row and the finger.
    private static let rowOffset: CGFloat = 34

    private func overlay(alignment: Alignment, top: CGFloat, bottom: CGFloat, anchor: UnitPoint) -> some View {
        let back: (() -> Void)? = stepPath.isEmpty ? nil : {
            var next = stepPath
            guard !next.isEmpty else { return }
            next.removeLast()
            withAnimation(.snappy(duration: 0.18)) { stepPath = next }
            focus = page.showing(next).firstID
        }
        return GlassMenuOverlay(alignment: alignment, top: top, bottom: bottom, width: shown.width, anchor: anchor, identifier: identifier, close: close) {
            GlassMenuPresenterRows(page: shown, focus: $focus, back: back, close: close) { item in
                if let page = item.next {
                    withAnimation(.snappy(duration: 0.18)) { stepPath.append(item.id) }
                    focus = page.firstID
                }
                else { close(); item.action() }
            }
        }
    }
}

struct GlassMenuPresenterRows: View {
    let page: GlassMenuPage
    var focus: AccessibilityFocusState<String?>.Binding
    var back: (() -> Void)? = nil
    let close: () -> Void
    var tap: ((GlassMenuItem) -> Void)? = nil
    @UIScaledMetric(relativeTo: .body) private var headerMinHeight: CGFloat = 32
    @UIScaledMetric(relativeTo: .body) private var groupTitleMinHeight: CGFloat = 24
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title = page.title, let label = page.titleLabel {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).uiScaledFont(11, weight: .semibold, relativeTo: .caption).foregroundStyle(Palette.muted)
                    Text(title).uiFont(.subbody, weight: .semibold).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
                }.padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                GlassMenuDivider()
            } else if let title = page.title, let subtitle = page.subtitle {
                HStack(spacing: 6) {
                    if let back {
                        Button(action: back) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Palette.secondary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Back")
                        .accessibilityIdentifier("menu.back")
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.text).lineLimit(1)
                        Text(subtitle).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, back == nil ? 10 : 6).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                GlassMenuDivider()
            } else if let title = page.title {
                Text(title).uiFont(.meta, weight: .semibold).foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: headerMinHeight, alignment: .leading).accessibilityAddTraits(.isHeader)
                GlassMenuDivider()
            }
            if page.groups.allSatisfy(\.isEmpty), let emptyMessage = page.emptyMessage {
                Text(emptyMessage)
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("menu.empty")
            }
            ForEach(Array(page.groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { GlassMenuDivider() }
                if let title = page.groupTitles[index] {
                    Text(title).uiFont(.badge, weight: .medium).foregroundStyle(Palette.secondary)
                        .padding(.horizontal, 10).frame(minHeight: groupTitleMinHeight).accessibilityAddTraits(.isHeader)
                }
                if let maxHeight = page.scrollableGroups[index] {
                    let scrollToID = page.scrollSelectedIntoView ? group.first(where: \.selected)?.id : nil
                    ScrollableMenuGroup(group: group, maxHeight: maxHeight, scrollToID: scrollToID) {
                        groupRows(group)
                    }
                    .id(group.map(\.id))
                } else {
                    groupRows(group)
                }
            }
        }
    }

    @ViewBuilder private func groupRows(_ group: [GlassMenuItem]) -> some View {
        ForEach(group) { item in
            GlassMenuRow(item: item, focus: focus) {
                if let tap { tap(item) } else { close(); item.action() }
            }.disabled(!item.enabled).opacity(item.enabled ? 1 : 0.45).accessibilityIdentifier(item.id).id(item.id)
        }
    }
}

struct ScrollableMenuGroup<Content: View>: View {
    let estimatedHeight: CGFloat
    let maxHeight: CGFloat
    let scrollToID: String?
    @ViewBuilder let content: () -> Content
    @State private var measuredHeight: CGFloat?
    @State private var lastScrolledID: String?

    init(group: [GlassMenuItem], maxHeight: CGFloat, scrollToID: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.estimatedHeight = group.reduce(CGFloat.zero) { $0 + $1.height } + CGFloat(max(group.count - 1, 0)) * 2
        self.maxHeight = maxHeight
        self.scrollToID = scrollToID
        self.content = content
    }

    init(estimatedHeight: CGFloat, maxHeight: CGFloat, scrollToID: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.estimatedHeight = estimatedHeight
        self.maxHeight = maxHeight
        self.scrollToID = scrollToID
        self.content = content
    }

    var body: some View {
        let height = measuredHeight ?? estimatedHeight
        let overflows = height > maxHeight
        let scrollKey = (overflows && measuredHeight != nil) ? scrollToID : nil
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    content()
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                .background {
                    ScrollIndicatorFlashBridge(active: overflows && measuredHeight != nil)
                }
            }
            .scrollIndicators(overflows ? .visible : .hidden)
            .scrollDisabled(!overflows)
            .frame(height: min(height, maxHeight))
            .task(id: scrollKey) {
                guard let targetID = scrollKey, lastScrolledID != targetID else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                lastScrolledID = targetID
                proxy.scrollTo(targetID)
            }
        }
    }
}

/// Calls UIKit `flashScrollIndicators()` after layout because SwiftUI's `.scrollIndicatorsFlash` leaves `_UIScrollViewScrollIndicator` hidden inside `ViewThatFits`.
private struct ScrollIndicatorFlashBridge: UIViewRepresentable {
    let active: Bool

    @MainActor
    final class Coordinator {
        var flashed = false
        var pendingTask: Task<Void, Never>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coordinator = context.coordinator
        guard active else {
            coordinator.flashed = false
            coordinator.pendingTask?.cancel()
            coordinator.pendingTask = nil
            return
        }
        guard !coordinator.flashed, coordinator.pendingTask == nil else { return }
        coordinator.pendingTask = Task { @MainActor [weak uiView] in
            defer { coordinator.pendingTask = nil }
            await Task.yield()
            guard !Task.isCancelled,
                  let uiView, uiView.window != nil,
                  let scrollView = nearestScrollView(from: uiView),
                  scrollView.showsVerticalScrollIndicator,
                  scrollView.bounds.height > 1,
                  scrollView.contentSize.height > scrollView.bounds.height + 1
            else { return }
            coordinator.flashed = true
            scrollView.flashScrollIndicators()
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.pendingTask?.cancel()
        coordinator.pendingTask = nil
    }

    private func nearestScrollView(from view: UIView) -> UIScrollView? {
        var current = view.superview
        while let candidate = current {
            if let scrollView = candidate as? UIScrollView { return scrollView }
            current = candidate.superview
        }
        return nil
    }
}

/// A long-press for rows that also scroll, swipe and tap. It leaves those to UIKit, which a SwiftUI long-press does not.
struct LongPressMenuGesture: UIGestureRecognizerRepresentable {
    var enabled = true
    let began: (CGPoint) -> Void
    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.4
        return recognizer
    }
    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        recognizer.isEnabled = enabled
    }
    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        guard recognizer.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        began(context.converter.location(in: .global))
    }
}
