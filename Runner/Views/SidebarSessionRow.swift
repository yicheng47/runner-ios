import SwiftUI

struct SidebarSessionRow: View {
    @Environment(Hosts.self) private var store
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: SidebarRow
    let host: HostStore
    let grid: TerminalGrid?
    var liveGrid: (@MainActor () -> TerminalGrid?)? = nil
    var showProject = false
    var link: LinkPosition? = nil
    var linkedCount = 0
    var linkedRollup: StatusGlyphKind? = nil
    var linkGroupOpen = true
    var location: RowLocation = .empty
    var active = false
    var draggingMission: String? = nil
    var isDropTarget = false
    var onRowFrameChange: (String, UUID, CGRect) -> Void = { _, _, _ in }
    var onRowFrameRemove: (String, UUID) -> Void = { _, _ in }
    var isTapBlocked: () -> Bool = { false }
    var onMenuBuilderChange: (String, UUID, (@MainActor () -> GlassMenuPage?)?) -> Void = { _, _, _ in }
    var swipeController: SessionSwipeController? = nil
    let open: () -> Void
    let started: (AppDestination) -> Void
    var showMenu: (@escaping @MainActor () -> GlassMenuPage?, CGPoint) -> Void = { _, _ in }
    var confirm: (RowConfirmation) -> Void = { _ in }
    @State private var renaming = false
    @State private var name = ""
    @UIScaledMetric(relativeTo: .body) private var placeRowMinHeight: CGFloat = 60
    @UIScaledMetric(relativeTo: .body) private var groupedRowMinHeight: CGFloat = 48
    @UIScaledMetric(relativeTo: .body) private var singleRowMinHeight: CGFloat = 52
    @UIScaledMetric(relativeTo: .body) private var markSize: CGFloat = 17
    @UIScaledMetric(relativeTo: .footnote) private var subtitleIconSize: CGFloat = 12
    @State private var rowFrame: CGRect = .zero
    @State private var isAppeared = false
    @State private var registrationToken = UUID()

    private var actions: [SidebarAction] { host.actions(for: row) }
    private var rowTab: Companion.Tab? { row.node.kind == .tab ? host.overview?.tabs.first { $0.id == row.node.id } : nil }
    private var archiving: Bool { host.isArchiving(row) }
    private var rowInteractive: Bool { isEnabled && !archiving }
    private var busy: Bool { isBusy(row) }
    private var error: String? { host.chatErrors[row.localID] ?? host.shellErrors[row.localID] ?? host.missionErrors[row.localID] }
    private var identifier: String { "sessions.\(row.kind == .mission ? "mission" : "session").\(host.computer.id).\(row.localID)" }
    private var isDraggedSource: Bool { row.kind == .mission && draggingMission == row.localID }
    private var activeDropResult: HostStore.MissionDropResult? { draggingMission.flatMap { host.dropResult(mission: $0, ontoRow: row) } }
    private var isDropHighlight: Bool { isDropTarget && activeDropResult != nil }
    private var rowOpacity: Double {
        guard draggingMission != nil else { return 1 }
        if isDraggedSource { return 0.3 }
        return activeDropResult != nil ? 1 : 0.55
    }
    private func isBusy(_ row: SidebarRow) -> Bool {
        host.isArchiving(row) || host.actingOnChat.contains(row.localID) || host.actingOnShell.contains(row.localID) || host.actingOnMission.contains(row.localID) || host.actingOnSidebar.contains(row.node.id)
    }
    private var leadingSwipeActions: [SidebarAction] {
        host.swipeActions(for: row, leading: true)
    }
    private var trailingSwipeActions: [SidebarAction] {
        host.swipeActions(for: row, leading: false)
    }
    private var swipeOffset: CGFloat {
        swipeController?.offset(for: row.id) ?? 0
    }
    private var isSwipeOpen: Bool {
        swipeController?.isOpen(row.id) ?? false
    }
    private var isSwipeDragging: Bool {
        swipeController?.isDragging ?? false
    }
    var body: some View {
        SwipeRowLayout(
            offset: swipeOffset,
            hasLeading: !leadingSwipeActions.isEmpty,
            hasTrailing: !trailingSwipeActions.isEmpty
        ) {
            VStack(alignment: .leading, spacing: 4) {
                rowHeader
                if let error { Text(error).uiFont(.badge).foregroundStyle(Palette.warningInk).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("sessions.rowError") }
                if host.pendingChatPlacements[row.localID] != nil {
                    Button("Retry placing fork") {
                        if swipeController?.consumeTapToClose(animated: !reduceMotion) == true { return }
                        perform(.fork, row: row)
                    }
                        .uiFont(.badge).disabled(busy || host.state != .connected || !host.supports(.fork, session: row.localID))
                        .accessibilityIdentifier("sessions.retryFork")
                }
            }
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isDropHighlight ? Palette.accentTint : isDraggedSource ? Palette.sidebarSelected : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isDropHighlight ? Palette.accent : activeDropResult != nil ? Palette.sidebarSelectedBorder : Color.clear, lineWidth: isDropHighlight ? 1.5 : 1)
            )
            .opacity(rowOpacity)
        } leading: { revealedWidth in
            if isSwipeTrayValid(actions: leadingSwipeActions, edge: .leading) {
                swipeTray(actions: leadingSwipeActions, edge: .leading, revealedWidth: revealedWidth)
            }
        } trailing: { revealedWidth in
            if isSwipeTrayValid(actions: trailingSwipeActions, edge: .trailing) {
                swipeTray(actions: trailingSwipeActions, edge: .trailing, revealedWidth: revealedWidth)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
            rowFrame = rect
            if isAppeared {
                onRowFrameChange(row.id, registrationToken, rect)
            }
        }
        .onChange(of: menuRegistrationKey, initial: true) { _, _ in registerMenuBuilder() }
        .onChange(of: row.id) { oldID, newID in
            guard oldID != newID else { return }
            onRowFrameRemove(oldID, registrationToken)
            onMenuBuilderChange(oldID, registrationToken, nil)
            if isAppeared {
                if !rowFrame.isEmpty {
                    onRowFrameChange(newID, registrationToken, rowFrame)
                }
                registerMenuBuilder()
            }
        }
        .onAppear {
            isAppeared = true
            // SwiftUI preserves @State across NavigationStack pops and List offscreen reuse without re-firing onGeometryChange when the frame is unchanged.
            if !rowFrame.isEmpty {
                onRowFrameChange(row.id, registrationToken, rowFrame)
            }
            registerMenuBuilder()
        }
        .onDisappear {
            isAppeared = false
            onRowFrameRemove(row.id, registrationToken)
            if row.kind == .mission {
                onMenuBuilderChange(row.id, registrationToken, nil)
            }
        }
        .alert(row.kind == .mission ? AppLocale.string("Rename mission") : host.renameAlertTitle(for: row.localID, in: rowTab), isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { perform(.rename, row: row) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
    private var subtitleColor: Color { location.kind.isWarning ? Palette.warningInk : Palette.secondary }
    private var subtitleText: String? { location.subtitleText(active: active) }
    private var hasSubtitle: Bool { subtitleText != nil }
    private var showLinkGroupToggle: Bool { linkedCount > 0 && !archiving && !isDropHighlight }
    private var rowMinHeight: CGFloat {
        hasSubtitle ? placeRowMinHeight : link == .middle || link == .last ? groupedRowMinHeight : singleRowMinHeight
    }
    private var groupedRowAccessibilityLabel: String {
        [
            row.runtime?.displayName ?? AppLocale.string("Mission"),
            row.title,
            subtitleText,
            (showProject && row.project != nil) ? row.projectName : nil,
            row.glyph.accessibilityLabel
        ]
        .compactMap { $0 }
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
    }
    private var rowMark: some View {
        Group {
            if let runtime = row.runtime {
                SessionMark(runtime: runtime, avatarSeed: row.avatarSeed, tint: row.markTint, placement: .sidebar(runtimeSize: markSize))
            } else {
                Image(systemName: "flag").uiScaledFont(15).foregroundStyle(Palette.mark(row.markTint)).accessibilityLabel("Mission")
            }
        }.frame(width: 20, height: 20).opacity(archiving ? 0.55 : 1)
    }
    private var rowTitleAndSubtitle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.title)
                .uiFont(.body, weight: active && link?.isHead == true ? .semibold : .regular)
                .foregroundStyle(row.dimmed ? Palette.secondary : Palette.text)
                .lineLimit(archiving ? 1 : 2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: !archiving)
            if let subtitleText {
                subtitleView(subtitleText)
            }
        }.opacity(archiving ? 0.55 : 1)
    }
    private func toggleLinkGroup() {
        Self.toggleLinkGroup(
            tabID: row.node.id,
            hostID: HostID(rawValue: host.computer.id),
            store: store,
            animate: { body in withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { body() } }
        )
    }
    static func linkGroupActionTitle(open: Bool) -> String {
        open ? AppLocale.string("Collapse missions") : AppLocale.string("Expand missions")
    }
    private func groupedRowAccessibilityNode(expanded: Bool) -> some View {
        Text(groupedRowAccessibilityLabel)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(groupedRowAccessibilityLabel)
            .accessibilityValue(Text(verbatim: ""))
            .accessibilityAction { if rowInteractive { open() } }
            .accessibilityActions {
                if usesGlassMenu && !archiving {
                    Button("Actions") { showMenu(livePage, .init(x: 0, y: 200)) }
                }
                Button(Self.linkGroupActionTitle(open: expanded)) { toggleLinkGroup() }
                swipeAccessibilityActions
            }
            .accessibilityAddTraits(rowInteractive ? .isButton : [])
            .accessibilityRemoveTraits(rowInteractive ? .isStaticText : [.isButton, .isStaticText])
            .accessibilityIdentifier(identifier)
    }
    @ViewBuilder private var swipeAccessibilityActions: some View {
        if !archiving && host.state == .connected {
            ForEach(leadingSwipeActions + trailingSwipeActions, id: \.self) { action in
                Button(label(action), role: Self.isDestructiveSwipeAction(action) ? .destructive : nil) {
                    trigger(action, row: row)
                }
                .disabled(isActionDisabled(action))
            }
        }
    }
    @ViewBuilder private var rowHeader: some View {
        if showLinkGroupToggle {
            HStack(spacing: 10) {
                HStack(spacing: 12) {
                    rowMark
                    rowTitleAndSubtitle
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if showProject, row.project != nil {
                        Text(row.projectName).uiFont(.badge).foregroundStyle(Palette.secondary).lineLimit(1)
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: rowMinHeight, alignment: .leading)
                .allowsHitTesting(false)
                // Rebuilding the accessibility proxy on fold changes forces UIKit/AX to drop cached custom actions without disturbing visual identity.
                .accessibilityRepresentation {
                    if linkGroupOpen {
                        groupedRowAccessibilityNode(expanded: true)
                            .id("collapse")
                    } else {
                        groupedRowAccessibilityNode(expanded: false)
                            .id("expand")
                    }
                }

                LinkGroupToggle(
                    count: linkedCount,
                    expanded: linkGroupOpen,
                    rollup: linkedRollup,
                    identifier: "sessions.linkGroup.toggle.\(host.computer.id).\(row.node.id)",
                    action: {
                        if swipeController?.consumeTapToClose(animated: !reduceMotion) == true { return }
                        toggleLinkGroup()
                    }
                )

                RowStatus(row: row, large: active)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: rowMinHeight)
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if swipeController?.consumeTapToClose(animated: !reduceMotion) == true { return }
                        if rowInteractive, !isTapBlocked() { open() }
                    }
                    .accessibilityHidden(true)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: archiving)
            .gesture(LongPressMenuGesture(enabled: row.kind != .mission && usesGlassMenu && rowInteractive && !isSwipeOpen && !isSwipeDragging) { showMenu(livePage, $0) })
            .allowsHitTesting(rowInteractive)
            .disabled(archiving)
        } else {
            HStack(spacing: 12) {
                if let link, !link.isHead { Color.clear.frame(width: 16) }
                rowMark
                rowTitleAndSubtitle
                Spacer(minLength: 4)
                if showProject, row.project != nil, !archiving { Text(row.projectName).uiFont(.badge).foregroundStyle(Palette.secondary).lineLimit(1) }
                if archiving {
                    ArchivingPill(style: .compact)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                } else if isDropHighlight, let activeDropResult {
                    DropTargetBadge(result: activeDropResult)
                } else {
                    RowStatus(row: row, large: active)
                }
            }.padding(.vertical, 6).frame(minHeight: rowMinHeight).contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: archiving)
                .overlay(alignment: .leading) { if let link, !link.isHead { LinkConnector(position: link) } }
                .onTapGesture {
                    if swipeController?.consumeTapToClose(animated: !reduceMotion) == true { return }
                    if rowInteractive, !isTapBlocked() { open() }
                }
                .gesture(LongPressMenuGesture(enabled: row.kind != .mission && usesGlassMenu && rowInteractive && !isSwipeOpen && !isSwipeDragging) { showMenu(livePage, $0) })
                .allowsHitTesting(rowInteractive)
                .accessibilityElement(children: .combine)
                .accessibilityValue(archiving ? AppLocale.string("Archiving") : "")
                .accessibilityAction { if rowInteractive { open() } }
                .accessibilityActions {
                    if usesGlassMenu && !archiving { Button("Actions") { showMenu(livePage, .init(x: 0, y: 200)) } }
                    swipeAccessibilityActions
                }
                .accessibilityAddTraits(rowInteractive ? .isButton : [])
                .accessibilityRemoveTraits(rowInteractive ? [] : .isButton)
                .accessibilityIdentifier(identifier)
                .disabled(archiving)
        }
    }
    @ViewBuilder private func subtitleView(_ text: String) -> some View {
        HStack(alignment: .center, spacing: 5) {
            TemplateIcon(name: location.kind.iconName, size: subtitleIconSize).accessibilityHidden(true)
            if active, let missing = location.activeMissing {
                HStack(spacing: 0) {
                    if !missing.prefix.isEmpty {
                        Text(missing.prefix)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: " › ")
                            .lineLimit(1)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                    Text("missing · ")
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                    if !missing.label.isEmpty {
                        Text(missing.label)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            } else {
                Text(text)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .uiFont(.meta)
        .foregroundStyle(subtitleColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
    private struct MenuRegistrationKey: Equatable {
        let available: Bool
        let grid: TerminalGrid?
    }
    private var menuRegistrationKey: MenuRegistrationKey {
        MenuRegistrationKey(available: usesGlassMenu, grid: grid)
    }
    static func toggleLinkGroup(
        tabID: String,
        hostID: HostID,
        store: Hosts,
        animate: ((@MainActor () -> Void) -> Void)? = nil
    ) {
        if let animate {
            animate { store.toggleLinkGroup(tabID, on: hostID) }
        } else {
            store.toggleLinkGroup(tabID, on: hostID)
        }
    }
    static func hasRowMenu(for row: SidebarRow, host: HostStore, linkedCount: Int) -> Bool {
        !host.actions(for: row).isEmpty || linkedCount > 0
    }
    static func rowMenuPage(
        for row: SidebarRow,
        host: HostStore,
        store: Hosts,
        linkedCount: Int,
        grid: TerminalGrid?,
        busy: Bool = false,
        animate: ((@MainActor () -> Void) -> Void)? = nil,
        tap: @escaping (SidebarAction) -> Void = { _ in }
    ) -> GlassMenuPage {
        let hostID = HostID(rawValue: host.computer.id)
        let hasLinked = linkedCount > 0 && !(host.sidebarItem(for: row.id)?.linked.isEmpty ?? true)
        let linkGroupToggle: (open: Bool, action: () -> Void)? = hasLinked ? (
            open: store.isLinkGroupOpen(row.node.id, on: hostID),
            action: {
                Self.toggleLinkGroup(tabID: row.node.id, hostID: hostID, store: store, animate: animate)
            }
        ) : nil
        return .actions(
            host.actions(for: row),
            label: { host.menuLabel($0, row: row) },
            symbol: { $0 == .pin && row.pinned ? "pin.slash" : $0.symbol },
            enabled: { action in !busy && host.state == .connected && (host.overviewCurrent || !action.changesRunState) && !(action == .resume && row.kind == .mission && grid == nil) },
            move: .move(host, target: row.node, current: row.project),
            linkMission: row.kind == .mission ? .linkMission(host, mission: row.localID, store: store, animateExpand: animate) : nil,
            linkGroupToggle: linkGroupToggle,
            tap: tap
        )
    }
    private var currentGrid: TerminalGrid? { liveGrid?() ?? grid }
    private var usesGlassMenu: Bool { Self.hasRowMenu(for: row, host: host, linkedCount: linkedCount) }
    private func registerMenuBuilder() {
        guard isAppeared, row.kind == .mission else { return }
        onMenuBuilderChange(row.id, registrationToken, usesGlassMenu ? livePage : nil)
    }
    // Read from the host each time, so an open menu follows the row's status and goes when the row does.
    private var livePage: @MainActor () -> GlassMenuPage? {
        let id = row.id
        return { host.row(id: id).map(glassPage) }
    }
    private func glassPage(_ row: SidebarRow) -> GlassMenuPage {
        let reduceMotion = self.reduceMotion
        return Self.rowMenuPage(
            for: row,
            host: host,
            store: store,
            linkedCount: linkedCount,
            grid: currentGrid,
            busy: isBusy(row),
            animate: { body in withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { body() } }
        ) { action in
            trigger(action, row: row)
        }
    }
    static func requiresConfirmation(_ action: SidebarAction) -> Bool {
        [.stopAll, .archive, .close].contains(action)
    }
    static func validatedConfirmationRow(
        for target: RowConfirmation.SessionTarget,
        in host: HostStore
    ) -> SidebarRow? {
        guard host.state == .connected,
              let row = host.row(id: target.rowID),
              !host.isArchiving(row),
              host.actions(for: row).contains(target.action)
        else { return nil }
        if target.fromSwipe, !host.swipeActions(for: row, leading: false).contains(target.action) {
            return nil
        }
        return row
    }
    static func isDestructiveSwipeAction(_ action: SidebarAction) -> Bool {
        [.archive, .close, .stopAll, .stop].contains(action)
    }
    private func isActionDisabled(_ action: SidebarAction) -> Bool {
        busy || host.state != .connected || !host.overviewCurrent && action.changesRunState || action == .resume && row.kind == .mission && currentGrid == nil
    }
    private func actionSymbol(_ action: SidebarAction) -> String {
        action == .pin && row.pinned ? "pin.slash" : action.symbol
    }
    private func swipeTint(for action: SidebarAction, edge: SwipeEdge) -> Color {
        if edge == .leading { return Palette.accent }
        return action == .archive || action == .close ? Palette.danger : Palette.muted
    }
    private func swipeForeground(for action: SidebarAction, edge: SwipeEdge) -> Color {
        if edge == .leading { return Palette.accentInk }
        if action == .archive || action == .close {
            return Palette.activeTheme.isLight ? .white : Palette.background
        }
        return Palette.activeTheme.isLight ? .black : .white
    }
    @ViewBuilder private func swipeTray(actions: [SidebarAction], edge: SwipeEdge, revealedWidth: CGFloat) -> some View {
        let gap = SessionSwipeController.actionGap
        let available = max(0, revealedWidth - gap)
        let spacing = gap
        let count = max(actions.count, 1)
        let totalSpacing = spacing * CGFloat(max(count - 1, 0))
        let buttonWidth = max(0, (available - totalSpacing) / CGFloat(count))
        HStack(spacing: spacing) {
            ForEach(actions, id: \.self) { action in
                swipeButton(
                    action,
                    edge: edge,
                    width: buttonWidth,
                    targetWidth: SessionSwipeController.actionWidth(for: action, count: actions.count)
                )
            }
        }
        .frame(width: available)
        .frame(maxHeight: .infinity)
        .padding(edge == .leading ? .trailing : .leading, gap)
        .frame(width: revealedWidth, alignment: edge == .leading ? .leading : .trailing)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(isSwipeOpen)
        .uiTextCappedAtLarge()
    }
    private func isSwipeTrayValid(actions: [SidebarAction], edge: SwipeEdge) -> Bool {
        guard let swipeController else { return true }
        let identities = actions.map { SwipeActionIdentity(action: $0, label: label($0)) }
        return swipeController.displaysActions(identities, for: row.id, on: edge)
    }
    private func swipeButton(_ action: SidebarAction, edge: SwipeEdge, width: CGFloat, targetWidth: CGFloat) -> some View {
        let disabled = isActionDisabled(action)
        let contentOpacity = min(1, max(0, (width - 14) / 20))
        return Button {
            handleSwipeActionTap(action, edge: edge)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: actionSymbol(action))
                    .uiScaledFont(16, weight: .semibold, relativeTo: .subheadline)
                Text(label(action))
                    .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(swipeForeground(for: action, edge: edge))
            .padding(.horizontal, 6)
            .frame(width: max(width, targetWidth))
            .opacity(contentOpacity)
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(swipeTint(for: action, edge: edge))
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .padding(.vertical, 2)
        .accessibilityLabel(label(action))
        .accessibilityIdentifier("sessions.swipe.\(action.rawValue.lowercased().replacingOccurrences(of: " ", with: "_"))")
    }
    private func handleSwipeActionTap(_ action: SidebarAction, edge: SwipeEdge) {
        guard !isActionDisabled(action) else { return }
        let identity = SwipeActionIdentity(action: action, label: label(action))
        if let swipeController, !swipeController.allowsAction(identity, for: row.id, on: edge) {
            return
        }
        if Self.requiresConfirmation(action) {
            swipeController?.beginConfirmation(for: row.id)
            askToConfirm(action, row: row, fromSwipe: true)
        } else {
            swipeController?.close(animated: !reduceMotion)
            trigger(action, row: row)
        }
    }
    private func trigger(_ action: SidebarAction, row: SidebarRow) {
        if action == .rename { name = row.title; renaming = true }
        else if Self.requiresConfirmation(action) { askToConfirm(action, row: row) }
        else { perform(action, row: row) }
    }
    private func tab(for row: SidebarRow) -> Companion.Tab? {
        row.node.kind == .tab ? host.overview?.tabs.first { $0.id == row.node.id } : nil
    }
    private func label(_ action: SidebarAction) -> String { host.menuLabel(action, row: row) }
    private func perform(_ action: SidebarAction, row: SidebarRow) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tab = tab(for: row)
        let resolvedGrid = currentGrid
        Task {
            if action == .rename, row.node.kind == .tab {
                await host.performRename(session: row.localID, in: tab, name: name)
                return
            }
            if row.isSplit, let action = HostStore.TabAction(rawValue: action.rawValue.lowercased()) {
                await host.actOnTab(action, tab: row.node.id, name: name)
                return
            }
            switch row.kind {
            case .chat:
                guard let action = HostStore.ChatAction(rawValue: action.rawValue.lowercased()) else { return }
                if let next = await host.actOnChat(action, session: row.localID, name: name, columns: resolvedGrid?.columns, rows: resolvedGrid?.rows), next != row.localID {
                    started(.terminal(.init(host: HostID(rawValue: host.computer.id), local: next)))
                }
            case .terminal:
                guard let action = HostStore.ShellAction(rawValue: action == .close ? "close" : action.rawValue.lowercased()) else { return }
                await host.actOnShell(action, session: row.localID, name: name)
            case .mission:
                let action: HostStore.MissionAction? = switch action {
                case .stopAll: .stopAll; case .resume: .resumeAll; case .rename: .rename; case .pin: .pin; case .archive: .archive; case .unlink: .unlinkMission; default: nil
                }
                if let action { _ = await host.actOnMission(action, mission: row.localID, name: name, columns: resolvedGrid?.columns, rows: resolvedGrid?.rows) }
            }
        }
    }
    private func askToConfirm(_ action: SidebarAction, row: SidebarRow, fromSwipe: Bool = false) {
        let target = RowConfirmation.SessionTarget(rowID: row.id, action: action, fromSwipe: fromSwipe)
        confirm(
            RowConfirmation(
                title: confirmationTitle(action, row: row),
                button: confirmationButton(action, row: row),
                message: confirmationMessage(action, row: row),
                target: target
            ) {
                guard let liveRow = Self.validatedConfirmationRow(for: target, in: host) else { return }
                perform(action, row: liveRow)
            }
        )
    }
    private func confirmationTitle(_ action: SidebarAction, row: SidebarRow) -> String {
        if action == .stopAll {
            let count = host.runningSlots(row.localID)
            return AppLocale.string("Stop all \(count) running slots?")
        }
        return action == .close
            ? AppLocale.string("Close \(row.title)?")
            : AppLocale.string("Archive \(row.title)?")
    }
    private func confirmationButton(_ action: SidebarAction, row: SidebarRow) -> String {
        action == .close
            ? AppLocale.string("Close terminal")
            : action == .stopAll
                ? AppLocale.string("Stop all")
                : row.kind == .mission ? AppLocale.string("Archive Mission") : AppLocale.string("Archive Chat")
    }
    private func confirmationMessage(_ action: SidebarAction, row: SidebarRow) -> String {
        switch action {
        case .stopAll: return AppLocale.string("Every agent stops. The feed and event log stay, and Resume picks the conversation up.")
        case .close: return AppLocale.string("This ends the shell on \(host.computer.name).")
        default:
            if row.kind == .mission {
                return AppLocale.string("The feed and event log go to Archived on \(host.computer.name).")
            }
            if row.stopped {
                return AppLocale.string("Restore the chat from Archived on \(host.computer.name).")
            }
            if let runtime = row.runtime {
                return AppLocale.string("\(runtime.displayName) is still working. Archiving stops it; restore the chat from Archived on \(host.computer.name).")
            }
            return AppLocale.string("The agent is still working. Archiving stops it; restore the chat from Archived on \(host.computer.name).")
        }
    }
}

// Shown by the Sessions screen: a dialog presented from a list row crashed UICollectionView when dismissed with the row's swipe open.
struct RowConfirmation {
    struct SessionTarget: Equatable, Sendable {
        let rowID: String
        let action: SidebarAction
        let fromSwipe: Bool
    }

    let title: String
    let button: String
    let message: String
    var target: SessionTarget? = nil
    let perform: () -> Void

    var swipeRowID: String? {
        guard let target, target.fromSwipe else { return nil }
        return target.rowID
    }
}

private struct SwipeRowLayout<Content: View, Leading: View, Trailing: View>: View, Animatable {
    @Environment(\.layoutDirection) private var layoutDirection
    var offset: CGFloat
    let hasLeading: Bool
    let hasTrailing: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let leading: (_ width: CGFloat) -> Leading
    @ViewBuilder let trailing: (_ width: CGFloat) -> Trailing

    nonisolated var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        let visualOffset = SessionSwipeController.visualOffset(
            for: offset,
            isRTL: layoutDirection == .rightToLeft
        )
        ZStack(alignment: .leading) {
            content()
                .offset(x: visualOffset)
        }
        .overlay(alignment: .leading) {
            if hasLeading, offset > 0.5 {
                leading(offset)
            }
        }
        .overlay(alignment: .trailing) {
            if hasTrailing, offset < -0.5 {
                trailing(-offset)
            }
        }
        .clipped()
    }
}

enum LinkPosition: Equatable {
    case head, collapsedHead, middle, last
    var isHead: Bool { self == .head || self == .collapsedHead }
}

struct LinkGroupToggle: View {
    let count: Int
    let expanded: Bool
    let rollup: StatusGlyphKind?
    let identifier: String
    let action: () -> Void

    @UIScaledMetric(relativeTo: .caption) private var glyphSize: CGFloat = 11
    @UIScaledMetric(relativeTo: .caption) private var unreadDotSize: CGFloat = 7
    @UIScaledMetric(relativeTo: .caption) private var pillHeight: CGFloat = 24

    static func accessibilityLabel(count: Int) -> String {
        AppLocale.string("\(count) linked missions")
    }

    static func accessibilityValue(expanded: Bool, rollup: StatusGlyphKind?) -> String {
        if expanded { return AppLocale.string("Expanded") }
        if let rollup, rollup.rollupPriority > 0 {
            return AppLocale.string("Collapsed, \(rollup.rollupAccessibilityLabel)")
        }
        return AppLocale.string("Collapsed")
    }

    private var fillColor: Color? {
        guard !expanded else { return nil }
        switch rollup {
        case .error: return Palette.dangerTint
        case .approval, .answer, .needsYou, .interrupted: return Palette.warnTint
        case .working, .unread, .idle, .stopped, nil: return Palette.raised
        }
    }

    private var countColor: Color {
        guard !expanded else { return Palette.secondary }
        switch rollup {
        case .error: return Palette.danger
        case .approval, .answer, .needsYou, .interrupted: return Palette.warning
        case .unread: return Palette.text
        case .working, .idle, .stopped, nil: return Palette.secondary
        }
    }

    private var chevronColor: Color {
        guard !expanded else { return Palette.muted }
        switch rollup {
        case .error: return Palette.danger
        case .approval, .answer, .needsYou, .interrupted: return Palette.warning
        case .working, .unread: return Palette.secondary
        case .idle, .stopped, nil: return Palette.muted
        }
    }

    @ViewBuilder private var leadingGlyph: some View {
        if expanded {
            Image(systemName: "flag")
                .uiScaledFont(11, weight: .medium, relativeTo: .caption)
                .foregroundStyle(Palette.muted)
        } else {
            switch rollup {
            case .error:
                TemplateIcon(name: "StatusCircleAlert", size: glyphSize, color: Palette.danger)
            case .approval:
                TemplateIcon(name: "StatusHand", size: glyphSize, color: Palette.warning)
            case .answer:
                TemplateIcon(name: "StatusMessageCircle", size: glyphSize, color: Palette.warning)
            case .needsYou:
                TemplateIcon(name: "StatusTriangleAlert", size: glyphSize, color: Palette.warning)
            case .interrupted:
                TemplateIcon(name: "StatusCirclePause", size: glyphSize, color: Palette.warning)
            case .working:
                WorkingSpinnerView(size: glyphSize, color: Palette.secondary)
            case .unread:
                Circle()
                    .fill(Palette.accent)
                    .frame(width: unreadDotSize, height: unreadDotSize)
            case .idle, .stopped, nil:
                Image(systemName: "flag")
                    .uiScaledFont(11, weight: .medium, relativeTo: .caption)
                    .foregroundStyle(Palette.muted)
            }
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                leadingGlyph
                Text(verbatim: "\(count)")
                    .uiFont(.badge, weight: expanded ? .medium : .semibold)
                    .foregroundStyle(countColor)
                    .lineLimit(1)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                    .foregroundStyle(chevronColor)
            }
            .padding(.horizontal, expanded ? 4 : 8)
            .frame(minHeight: pillHeight)
            .background {
                if let fillColor {
                    Capsule().fill(fillColor)
                }
            }
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Self.accessibilityLabel(count: count))
        .accessibilityValue(Self.accessibilityValue(expanded: expanded, rollup: rollup))
        .accessibilityIdentifier(identifier)
    }
}
// The line from a chat to each mission linked to it.
private struct LinkConnector: View {
    let position: LinkPosition
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                let middle = geometry.size.height / 2
                path.addRect(CGRect(x: 8, y: 0, width: 2, height: position == .last ? middle + 1 : geometry.size.height))
                path.addRect(CGRect(x: 8, y: middle - 1, width: 9, height: 2))
            }.fill(Palette.muted)
        }.frame(width: 17).allowsHitTesting(false).accessibilityHidden(true)
    }
}
// A row's trailing state, sized for its slot: 16 points in a list, 18 in the Active view's taller rows.
private struct RowStatus: View {
    let row: SidebarRow
    let large: Bool
    var body: some View {
        StatusGlyph(kind: row.glyph, size: large ? .large : .regular)
    }
}

struct MissionDragPreview: View {
    let title: String
    let linked: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "flag")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.accent)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
            Image(systemName: linked ? "cable.connector.slash" : "link")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1.2))
        .shadow(color: .black.opacity(Palette.activeTheme.isLight ? 0.10 : 0.25), radius: 10, y: 4)
    }
}

private struct DropTargetBadge: View {
    let result: HostStore.MissionDropResult

    private var text: String {
        switch result {
        case .link: AppLocale.string("Drop to link")
        case .choose(_, let sessions): AppLocale.string("\(sessions.count) chats")
        }
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Palette.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Palette.accentTint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .fixedSize()
    }
}

