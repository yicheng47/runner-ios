import SwiftUI

struct SessionsView: View {
    @Environment(Hosts.self) private var store
    let open: (AppDestination) -> Void
    @State private var search = ""
    @State private var showSearch = false
    @FocusState private var searchFocused: Bool
    @State private var teamFilter = ""
    @State private var teamFilterFocused = false
    @State private var pendingScrollProject: PendingScrollProject?
    @State private var menu: ToolbarMenu?
    @State private var anchoredMenu: AnchoredMenu?
    @State private var rowConfirmation: RowConfirmation?
    @AccessibilityFocusState private var menuFocus: String?
    @State private var initializedComputer: HostID?
    @State private var newSession: NewRequest?
    @State private var newProjectTarget: NewProjectTarget?
    @State private var retryDeleteProject: String?
    @State private var refreshingDeleteCounts = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @UIScaledMetric(relativeTo: .subheadline) private var headerSize: CGFloat = 14
    @UIScaledMetric(relativeTo: .body) private var projectRowMinHeight: CGFloat = 52
    @UIScaledMetric(relativeTo: .body) private var sectionMinHeight: CGFloat = 44
    @UIScaledMetric(relativeTo: .body) private var folderIconSize: CGFloat = 18
    @State private var startNavigation = SessionStartNavigation()
    @State private var grid: TerminalGrid?
    @State private var startError: String?
    @State private var directStarting = false
    @State private var pendingPlacements: [HostID: SessionPlacement] = [:]
    @State private var controlsHeight: CGFloat = 0
    @State private var bottomControlsMinY: CGFloat?
    @State private var bottomControlsAppeared = false
    @State private var loadingPulse = false
    @State private var dragController = MissionDragController()
    @State private var swipeController = SessionSwipeController()
    @State private var dragFrames = DragFrameRegistry()

    private enum ToolbarMenu: Equatable { case host, view, new }
    private struct PendingScrollProject: Equatable {
        let host: HostID
        let project: String
    }
    private struct AnchoredMenu { let id = UUID(); let page: @MainActor () -> GlassMenuPage?; let point: CGPoint }
    // The project travels with the sheet's item, so the sheet never reads a stale one.
    private struct NewRequest: Identifiable {
        let kind: NewSessionKind
        let project: String?
        var id: String { "\(kind.rawValue)/\(project ?? "")" }
    }
    private struct NewProjectTarget: Identifiable {
        let host: HostID
        var id: HostID { host }
    }
    private var host: HostStore? { store.openSessionsHost.flatMap { store.computer($0) } }
    private var hideBottomControlsForKeyboard: Bool { showSearch || (teamFilterFocused && store.sidebarView.isTeamView) }
    private var rowConfirmationPresented: Binding<Bool> {
        Binding(
            get: { rowConfirmation != nil },
            set: { presented in
                if !presented {
                    let dismissedSwipeRow = rowConfirmation?.swipeRowID
                    rowConfirmation = nil
                    if let dismissedSwipeRow {
                        swipeController.dismissConfirmation(for: dismissedSwipeRow)
                    }
                }
            }
        )
    }
    var body: some View {
        sessionsStage
            .onChange(of: showSearch) { _, searching in
                swipeController.close(animated: !reduceMotion)
                if searching {
                    menu = nil
                    clearBottomControlsGeometry()
                }
            }
            .onChange(of: search) { _, _ in
                swipeController.close(animated: !reduceMotion)
            }
            .onChange(of: searchFocused) { _, focused in
                if focused {
                    swipeController.close(animated: !reduceMotion)
                }
            }
            .onChange(of: store.sidebarView) { _, next in
                swipeController.close(animated: !reduceMotion)
                dragController.cancel()
                teamFilter = ""
                teamFilterFocused = false
                if !next.isSessionView, showSearch { endSearch() }
                if next.isTeamView { host?.refreshCatalogIfNeeded() }
                else if let host {
                    syncDragHost(host)
                    syncSwipeHost(host)
                }
            }
            .onChange(of: store.needsPairing || host == nil) { _, noSearchHost in
                if noSearchHost, showSearch { endSearch() }
            }
            .onChange(of: store.openSessionsHost) { oldID, newID in
                if showSearch, oldID != newID { endSearch() }
            }
            .onDisappear {
                menu = nil
                anchoredMenu = nil
                teamFilterFocused = false
                dragController.teardown()
                if rowConfirmation == nil {
                    swipeController.teardown()
                }
            }
            .confirmationDialog(rowConfirmation?.title ?? "", isPresented: rowConfirmationPresented, titleVisibility: .visible, presenting: rowConfirmation) { confirmation in
                Button(confirmation.button, role: .destructive) {
                    if let swipeRowID = confirmation.swipeRowID {
                        swipeController.completeConfirmation(for: swipeRowID, animated: !reduceMotion)
                    }
                    confirmation.perform()
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .background(Palette.background)
            .sheet(item: $newSession, onDismiss: { [startNavigation] in startNavigation.sheetPresented = false }) { request in
                if let host, let grid {
                    NewSessionSheet(host: host, kind: request.kind, project: request.project, grid: grid, recency: store.pickerRecency) { [startNavigation] in startNavigation.pending = $0 }
                        .runnerSheetAppearance(store)
                }
            }
            .sheet(item: $newProjectTarget) { target in
                if let host = store.computer(target.host) {
                    NewProjectSheet(host: host) { projectID in
                        store.revealProject(projectID, on: target.host)
                        pendingScrollProject = PendingScrollProject(host: target.host, project: projectID)
                        if showSearch { endSearch() }
                    }
                    .runnerSheetAppearance(store)
                }
            }
            .onChange(of: startNavigation.ready(in: store)) { _, destination in
                if destination != nil, let ready = startNavigation.takeReady(in: store) { open(ready) }
            }
    }

    private var sessionsStage: some View {
        Group {
            if store.needsPairing { PairingGuide { open(.settingsPage(.computers)) } }
            else if store.isLoadingSessions {
                let opacity = reduceMotion || !loadingPulse ? 1.0 : 0.55
                VStack(spacing: 8) {
                    toolbar(nil, placeholderOpacity: opacity).padding(.top, 2)
                    loadingList.opacity(opacity)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: loadingPulse)
                .onAppear { loadingPulse = !reduceMotion }
                .onChange(of: reduceMotion) { _, value in loadingPulse = !value }
                .onDisappear { loadingPulse = false }
            }
            else if let id = store.openSessionsHost, store.routesTurnedOff(for: id) {
                ContentUnavailableView {
                    Label("Turned off", systemImage: "power")
                } description: {
                    if let name = store.sessionsComputerName {
                        Text("Turn on a route to reconnect to \(name).")
                    } else {
                        Text("Turn on a route to reconnect to this computer.")
                    }
                } actions: {
                    Button("Manage routes") { open(.host(id)) }
                        .foregroundStyle(Palette.accentText)
                }
            }
            else if let host {
                hostContent(host)
            } else if store.isDirectoryUnavailable {
                ContentUnavailableView {
                    Label("Can’t reach Runner Hub", systemImage: "wifi.slash")
                } description: {
                    Text(store.directoryError ?? AppLocale.string("Runner Hub is unavailable. Try again."))
                }
                .accessibilityIdentifier("sessions.directoryUnavailable")
            } else {
                ContentUnavailableView {
                    Label("No computers online", systemImage: "desktopcomputer")
                } description: { Text("Sessions will appear when a paired computer is online.") }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { geometry in
                GhosttyGridProbe(size: geometry.size, style: TerminalMetricsStyle(preferences: store.preferences)) {
                    grid = $0
                    store.lastTerminalGrid = $0
                    dragFrames.grid = $0
                }
                    .frame(width: 1, height: 1).opacity(0).accessibilityHidden(true)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.needsPairing || (host == nil && !store.isLoadingSessions) {
                newButton
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, 2).padding(.trailing, 12)
                    .uiTextCappedAtLarge()
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        // The list scrolls under the floating controls and its last row clears them; hiding them during search or team-filter input gives results the space above the keyboard.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !hideBottomControlsForKeyboard {
                bottomControls
            }
        }
        .overlay {
            if let menu { menuOverlay(menu) }
            else if let anchoredMenu { GlassMenuPresenter(page: anchoredMenu.page() ?? GlassMenuPage(groups: []), placement: .at(anchoredMenu.point), identifier: "sessions.rowMenu", close: closeMenu).id(anchoredMenu.id) }
        }
        // Keep the returning dock grounded behind the dismissing keyboard while letting the search/filter list clear the keyboard.
        .ignoresSafeArea(hideBottomControlsForKeyboard ? [] : .keyboard, edges: .bottom)
        .overlay {
            if let dragState = dragController.dragState {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .global)
                    MissionDragPreview(title: dragState.title, linked: dragState.linked)
                        .position(
                            x: min(max(dragState.point.x - frame.minX, 90), max(90, frame.width - 90)),
                            y: max(28, dragState.point.y - frame.minY - 44)
                        )
                        .accessibilityIdentifier("sessions.dragPreview")
                }
                .ignoresSafeArea(.keyboard)
                .allowsHitTesting(false)
            }
        }
    }

    private func hostContent(_ host: HostStore) -> some View {
        let id = HostID(rawValue: host.computer.id)
        let showingSessions = showSearch || store.sidebarView.isSessionView
        return VStack(spacing: 8) {
            toolbar(host).padding(.top, 2)
            if host.state == .unknownDevice {
                RevokedDeviceCard(
                    name: host.computer.name,
                    pinEligibility: store.revokedPinEligibility(for: id),
                    onPairQR: { store.presentPairing(target: id) },
                    onPairPIN: { store.presentPinPairing(target: id) }
                )
                .padding(.horizontal, 16)
            } else if host.state == .localNetworkDenied {
                LocalNetworkDeniedCard(name: host.computer.name) {
                    Task { await store.probeConnections(for: id) }
                }
                .padding(.horizontal, 16)
            } else {
                DemoNotice(
                    offline: host.state != .connected,
                    reconnecting: host.isReconnecting,
                    state: host.state,
                    missingFromAccount: store.hasLeftCurrentAccount(id)
                ).padding(.horizontal, 16)
            }
            if showingSessions {
                if let error = startError ?? host.sidebarError {
                    Text(error).uiFont(.badge).foregroundStyle(Palette.warning).padding(.horizontal, 16).accessibilityIdentifier("sessions.actionError")
                    if let projectID = retryDeleteProject,
                       startError == nil,
                       host.sidebarError != nil,
                       host.overview?.projects.contains(where: { $0.id == projectID }) == true {
                        Button("Refresh counts") { refreshAndRetryDelete(host, project: projectID) }
                            .uiFont(.badge)
                            .disabled(refreshingDeleteCounts || host.state != .connected || !host.canDeleteProject)
                            .accessibilityIdentifier("sessions.retryDelete")
                    }
                }
                if let placement = pendingPlacements[id] {
                    Button("Retry placing the started terminal") { retryPlacement(placement, host: host) }
                        .uiFont(.badge).disabled(directStarting || host.state != .connected || !host.features.contains("layout"))
                        .accessibilityIdentifier("sessions.retryPlacement")
                }
                if let draggingMission = dragController.draggingMission, host.canDropOnUnlinkBanner(mission: draggingMission) {
                    unlinkDropZone(host, mission: draggingMission)
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                sidebar(host)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { dragFrames.list = $0 }
            } else {
                TeamListView(
                    host: host,
                    mode: store.sidebarView,
                    query: $teamFilter,
                    dismissFocus: menu != nil,
                    onFilterFocusChange: { teamFilterFocused = $0 },
                    open: open
                )
            }
        }
        .background {
            if showingSessions {
                ZStack {
                    MissionGestureBridge(controller: dragController) { configureDragCallbacks(host) }
                    SessionSwipeBridge(controller: swipeController) { configureSwipeCallbacks(host) }
                }
            }
        }
        .onChange(of: host.state, initial: true) { _, _ in
            syncDragHost(host)
            syncSwipeHost(host)
            if store.sidebarView.isTeamView { host.refreshCatalogIfNeeded() }
        }
        .onChange(of: host.features) { _, _ in
            syncDragHost(host)
            syncSwipeHost(host)
            if store.sidebarView.isTeamView { host.refreshCatalogIfNeeded() }
        }
        .onChange(of: host.archivingChats) { _, _ in syncSwipeHost(host) }
        .onChange(of: host.archivingMissions) { _, _ in
            syncDragHost(host)
            syncSwipeHost(host)
        }
        .onChange(of: dragController.activeMissionID != nil ? host.overview : nil) { _, _ in syncDragHost(host) }
        .onChange(of: (swipeController.activeRowID != nil || rowConfirmation?.target != nil) ? host.overview : nil) { _, _ in syncSwipeHost(host) }
        .onChange(of: [id.rawValue] + host.orderedProjects.map(\.id), initial: true) { _, _ in
            store.rememberProjects(on: id)
        }
        .onChange(of: store.openSessionsHost, initial: true) { _, id in
            guard let id else { return }
            store.selectSessionsHost(id)
            if initializedComputer != id {
                initializedComputer = id
                teamFilter = ""
                teamFilterFocused = false
                pendingScrollProject = nil
                endSearch(); menu = nil; anchoredMenu = nil; newProjectTarget = nil; retryDeleteProject = nil; rowConfirmation = nil; dragController.cancel(); swipeController.teardown()
            }
            if store.sidebarView.isTeamView { store.computer(id)?.refreshCatalogIfNeeded() }
        }
    }

    private func toolbar(_ host: HostStore?, placeholderOpacity: Double = 1) -> some View {
        let loading = host == nil
        let view = store.sidebarView
        let showSearchButton = view.isSessionView
        return HStack(spacing: 4) {
            if host != nil, showSearch {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .uiScaledFont(14, weight: .medium, relativeTo: .subheadline)
                        .foregroundStyle(searchFocused ? Palette.accent : Palette.muted)
                    TextField("Search this computer", text: $search)
                        .uiFont(.subbody)
                        .focused($searchFocused)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("sessions.search")
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Palette.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(searchFocused ? Palette.accent : Palette.line, lineWidth: 1)
                )
                Button("Cancel") { endSearch() }
                    .uiFont(.subbody, weight: .medium)
                    .foregroundStyle(Palette.accent)
                    .padding(.leading, 6)
            } else {
                Button {
                    host?.refreshCatalogIfNeeded()
                    toggle(.view)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: loading ? "folder" : view.symbol)
                            .uiScaledFont(14, weight: .medium, relativeTo: .subheadline)
                            .foregroundStyle(!loading && view.usesAccentIconInToolbar ? Palette.accent : Palette.text)
                        if host != nil {
                            Text(view.title).uiFont(.subbody, weight: .semibold).foregroundStyle(Palette.text).lineLimit(1)
                        } else {
                            RoundedRectangle(cornerRadius: 5).fill(Palette.raised).frame(width: 58, height: 10).opacity(placeholderOpacity).accessibilityHidden(true)
                        }
                        Image(systemName: "chevron.down").uiScaledFont(11, weight: .semibold, relativeTo: .caption).foregroundStyle(Palette.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 36).glass(in: Capsule())
                    .padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(loading)
                .accessibilityLabel(loading ? AppLocale.string("View") : AppLocale.string("View, \(view.title)"))
                .accessibilityIdentifier("sessions.viewSwitcher")
                Spacer(minLength: 4)
                HStack(spacing: 0) {
                    if showSearchButton {
                        Button { swipeController.close(animated: !reduceMotion); menu = nil; showSearch = true; searchFocused = true } label: {
                            Image(systemName: "magnifyingglass")
                                .uiScaledFont(16, weight: .medium)
                                .foregroundStyle(Palette.text)
                                .frame(width: 36, height: 36)
                                .glass(in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(loading)
                        .opacity(loading ? 0.4 : 1)
                        .accessibilityLabel("Search sessions")
                        .accessibilityIdentifier("sessions.searchButton")
                    }
                    newButton
                }
            }
        // Trailing circular buttons have a 44-point target overhanging the 36-point circle, so trailing padding is 4 points short.
        }.padding(.leading, 16).padding(.trailing, showSearch ? 16 : 12).uiTextCappedAtLarge()
    }
    private var newButton: some View {
        Button { toggle(.new) } label: {
            Image(systemName: "plus")
                .uiScaledFont(16, weight: .semibold)
                .foregroundStyle(Palette.accent)
                .frame(width: 36, height: 36)
                .background { Circle().fill(Palette.accentTint) }
                .glass(in: Circle())
                .overlay { Circle().strokeBorder(Palette.accent.opacity(0.25), lineWidth: 1) }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New session or scan QR code")
        .accessibilityIdentifier("sessions.new")
    }
    private var loadingList: some View {
        ScrollView {
            VStack(spacing: 0) {
                loadingSection(52)
                loadingRow(150)
                loadingRow(212)
                loadingSection(70)
                ForEach([184, 122, 240, 168, 204, 136], id: \.self) { loadingRow(CGFloat($0)) }
            }.frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
        }.padding(.horizontal, 16)
            .accessibilityElement(children: .ignore).accessibilityLabel("Loading sessions")
    }
    private func loadingSection(_ width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(Palette.lineStrong).frame(width: width, height: 8)
            .padding(.top, 18).frame(maxWidth: .infinity, alignment: .leading).frame(height: 44).padding(.horizontal, 10)
    }
    private func loadingRow(_ width: CGFloat) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 5).fill(Palette.raised).frame(width: 16, height: 16).frame(width: 20, height: 20)
            RoundedRectangle(cornerRadius: 5).fill(Palette.raised).frame(width: width, height: 10)
        }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 52).padding(.horizontal, 10)
    }
    private var bottomControls: some View {
        HStack(spacing: 8) {
            computerPill
            Spacer(minLength: 0)
            Button { swipeController.close(animated: false); menu = nil; open(.settings) } label: {
                Image(systemName: "gearshape").uiScaledFont(20, weight: .medium).foregroundStyle(Palette.text)
                    .frame(width: 52, height: 52).glass(in: Circle()).contentShape(Circle())
            }.buttonStyle(.plain).accessibilityLabel("Settings").accessibilityIdentifier("sessions.settings")
        }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 6)
            .uiTextCappedAtLarge()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                guard !hideBottomControlsForKeyboard, rect.height > 0 else { return }
                controlsHeight = rect.height
                bottomControlsMinY = rect.minY
                if bottomControlsAppeared {
                    dragFrames.bottomControlsMinY = rect.minY
                }
            }
            .onAppear {
                guard !hideBottomControlsForKeyboard else { return }
                bottomControlsAppeared = true
                if let bottomControlsMinY {
                    dragFrames.bottomControlsMinY = bottomControlsMinY
                }
            }
            .onDisappear {
                bottomControlsAppeared = false
                dragFrames.bottomControlsMinY = nil
                if hideBottomControlsForKeyboard {
                    controlsHeight = 0
                    bottomControlsMinY = nil
                }
            }
    }
    private var computerPill: some View {
        let id = host.map { HostID(rawValue: $0.computer.id) }
        let finding = store.isLoadingDirectory && store.sessionsComputerName == nil
        let canSwitch = !store.pairedHosts.isEmpty
        let unavailable = store.isDirectoryUnavailable && !canSwitch
        let name = store.sessionsComputerName ?? (finding ? AppLocale.string("Finding computers…") : unavailable ? "Runner Hub" : AppLocale.string("No computer"))
        let pill = store.computerPillStatus(id)
        let activeRoute = (host?.state == .connected) ? host?.activeRoute : nil
        return Button { toggle(.host) } label: {
            HStack(spacing: 10) {
                Image(systemName: id.flatMap { store.host($0)?.symbol } ?? "desktopcomputer").uiScaledFont(17, weight: .medium)
                    .foregroundStyle(finding || id == nil && !store.isLoadingSessions ? Palette.muted : Palette.text)
                    .frame(width: 40, height: 40).background(Palette.raised, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).uiFont(.subbody, weight: finding ? .medium : .semibold).foregroundStyle(finding ? Palette.secondary : Palette.text)
                        .lineLimit(1).truncationMode(.tail)
                    if !finding {
                        HStack(spacing: 5) {
                            if let activeRoute {
                                Circle()
                                    .fill(activeRoute != .relay ? Palette.accent : Palette.secondary)
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            computerPillSubtitle(pill)
                                .uiFont(.badge)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                }
                if canSwitch { Image(systemName: "chevron.up.chevron.down").uiScaledFont(12, weight: .semibold, relativeTo: .caption).foregroundStyle(Palette.secondary).fixedSize() }
            }.padding(.leading, 6).padding(.trailing, 14).padding(.vertical, 6).frame(minHeight: 52).glass(in: Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain).disabled(!canSwitch)
            .onChange(of: canSwitch) { _, available in
                if !available && menu == .host { closeMenu() }
            }
            .accessibilityLabel("Computer, \(name)").accessibilityValue(store.computerPillAccessibilityValue(id))
            .accessibilityIdentifier("sessions.computer")
    }
    private func computerPillSubtitle(_ pill: ComputerPillStatus) -> Text {
        guard let highlight = pill.highlight else { return Text(pill.text).foregroundStyle(Palette.secondary) }
        let color = highlight.tier == .slow ? Palette.warning : Palette.danger
        var base = AttributedString(pill.text)
        base.foregroundColor = Palette.secondary
        var suffix = AttributedString(highlight.spokenLabel)
        suffix.foregroundColor = color
        suffix.inlinePresentationIntent = .stronglyEmphasized
        return Text(base + suffix)
    }
    private func toggle(_ value: ToolbarMenu) {
        dragController.cancel()
        swipeController.close(animated: !reduceMotion)
        withAnimation(.snappy(duration: 0.2)) { anchoredMenu = nil; menu = menu == value ? nil : value }
    }
    private func closeMenu() { withAnimation(.easeOut(duration: 0.15)) { menu = nil; anchoredMenu = nil } }
    private func showMenu(_ page: @escaping @MainActor () -> GlassMenuPage?, at point: CGPoint) {
        if case .dragging = dragController.phase { dragController.cancel() }
        swipeController.close(animated: !reduceMotion)
        withAnimation(.snappy(duration: 0.2)) { menu = nil; anchoredMenu = .init(page: page, point: point) }
    }
    private func chooseView(_ mode: SidebarViewMode) {
        swipeController.close(animated: !reduceMotion)
        dragController.cancel()
        store.sidebarView = mode
        closeMenu()
        if !mode.isSessionView, showSearch { endSearch() }
        if mode.isTeamView { host?.refreshCatalogIfNeeded() }
    }
    private func openProjectInProjects(_ projectID: String, on host: HostStore) {
        let hostID = HostID(rawValue: host.computer.id)
        endSearch()
        store.revealProject(projectID, on: hostID)
        pendingScrollProject = PendingScrollProject(host: hostID, project: projectID)
    }
    private func projectScrollID(_ projectID: String) -> String {
        "sessions.project.\(projectID)"
    }
    private func endSearch() {
        swipeController.close(animated: false)
        showSearch = false
        search = ""
        searchFocused = false
    }
    private func clearBottomControlsGeometry() {
        controlsHeight = 0
        bottomControlsMinY = nil
        bottomControlsAppeared = false
        dragFrames.bottomControlsMinY = nil
    }

    // The view switcher hangs under the toolbar; the host menu opens upward from the computer pill.
    @ViewBuilder private func menuOverlay(_ menu: ToolbarMenu) -> some View {
        let up = menu == .host
        if menu == .new {
            GlassMenuPresenter(page: newPage, placement: .top(.topTrailing, inset: 50), identifier: "sessions.newMenu", close: closeMenu)
        } else if up || host != nil {
            GlassMenuOverlay(alignment: up ? .bottomLeading : .topLeading, top: up ? 16 : 50, bottom: up ? controlsHeight + 2 : 16, width: up ? 300 : 248, radius: up ? 24 : 20,
                             anchor: up ? .bottomLeading : .topLeading, identifier: up ? "sessions.computerMenu" : "sessions.viewMenu", close: closeMenu) {
                menuContent(menu)
            }.onAppear { menuFocus = up ? store.pairedHosts.first.map { "computer.\($0.id.rawValue)" } : "view.\(store.sidebarView.rawValue)" }
        }
    }
    @ViewBuilder private func menuContent(_ menu: ToolbarMenu) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch menu {
            case .host:
                let open = host.map { HostID(rawValue: $0.computer.id) }
                viewMenuSection(AppLocale.string("COMPUTERS"))
                    .onAppear { store.setRouteSurface(.selector, visible: true) }
                    .onDisappear { store.setRouteSurface(.selector, visible: false) }
                ForEach(store.pairedHosts) { computer in
                    let offline = store.isOffline(computer.id), current = computer.id == open
                    GlassMenuRow(
                        item: GlassMenuItem(
                            id: "computer.\(computer.id.rawValue)",
                            leading: .tile(computer.symbol, size: 32),
                            title: computer.name,
                            detail: Text(store.computerStatus(computer.id, includeLatency: false)).foregroundStyle(Palette.secondary),
                            trailing: .host(latency: store.computerLatency(computer.id), selected: current),
                            height: 54,
                            titleWeight: current ? .semibold : .medium,
                            symbolSize: 15
                        ),
                        focus: $menuFocus
                    ) {
                        store.selectSessionsHost(computer.id); closeMenu()
                    }.disabled(offline).opacity(offline ? 0.45 : 1).accessibilityIdentifier("sessions.computer.\(computer.id.rawValue)")
                }
            case .view:
                let crewsCount = host?.catalog.map { NewSessionPickerCatalog.crews(in: $0).count }
                let rolesCount = host?.catalog.map { NewSessionPickerCatalog.roles(in: $0).count }
                viewMenuSection(AppLocale.string("VIEWS"))
                viewMenuItem(.projects, count: nil)
                viewMenuItem(.active, count: nil)
                menuDivider
                viewMenuSection(AppLocale.string("TEAM"))
                viewMenuItem(.crews, count: crewsCount)
                viewMenuItem(.roles, count: rolesCount)
            case .new: EmptyView()
            }
        }
    }
    private func viewMenuSection(_ title: String) -> some View {
        Text(title)
            .uiScaledFont(11, weight: .semibold, relativeTo: .caption2)
            .foregroundStyle(Palette.muted)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
    private func viewMenuItem(_ mode: SidebarViewMode, count: Int?) -> some View {
        let selected = store.sidebarView == mode
        return GlassMenuRow(
            item: GlassMenuItem(
                id: "view.\(mode.rawValue)",
                leading: .symbol(mode.symbol),
                title: mode.title,
                trailing: .count(count, selected: selected),
                height: 44,
                titleWeight: selected ? .semibold : .medium,
                symbolColor: selected ? Palette.accent : Palette.secondary,
                symbolSize: 16,
                highlightSelected: selected
            ),
            focus: $menuFocus
        ) {
            chooseView(mode)
        }
        .accessibilityIdentifier("sessions.view.\(mode.rawValue)")
    }
    private var menuDivider: some View { GlassMenuDivider() }
    private func menuItem(_ key: String, symbol: String, tile: CGFloat?, title: String, detail: Text? = nil, selected: Bool = false, dot: Bool = false, height: CGFloat, action: @escaping () -> Void) -> some View {
        GlassMenuRow(item: GlassMenuItem(id: key, leading: tile.map { .tile(symbol, size: $0) } ?? .symbol(symbol), title: title, detail: detail, trailing: selected ? .check : dot ? .dot : .none, height: height,
                                         titleWeight: selected ? .semibold : .medium, symbolSize: 15), focus: $menuFocus, tap: action)
    }

    private func sidebar(_ host: HostStore) -> some View {
        let hostID = HostID(rawValue: host.computer.id)
        return ScrollViewReader { proxy in
            List {
                if showSearch { searchList(host) }
                else if store.sidebarView == .active { activeList(host) }
                else { allProjects(host) }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 44)
            .listRowSeparator(.hidden).padding(.horizontal, 16).opacity(host.state == .connected ? 1 : 0.45)
            .onScrollPhaseChange { _, phase in
                if phase == .interacting {
                    swipeController.close(animated: !reduceMotion)
                }
            }
            .onChange(of: pendingScrollProject, initial: true) { _, _ in
                scrollToPendingProjectIfReady(host: host, hostID: hostID, proxy: proxy)
            }
            .onChange(of: host.orderedProjects.map(\.id)) { _, _ in
                scrollToPendingProjectIfReady(host: host, hostID: hostID, proxy: proxy)
            }
            .onChange(of: showSearch) { _, _ in
                scrollToPendingProjectIfReady(host: host, hostID: hostID, proxy: proxy)
            }
        }
    }
    private func scrollToPendingProjectIfReady(host: HostStore, hostID: HostID, proxy: ScrollViewProxy) {
        guard let target = pendingScrollProject,
              target.host == hostID,
              !showSearch,
              store.sidebarView == .projects,
              host.orderedProjects.contains(where: { $0.id == target.project })
        else { return }
        pendingScrollProject = nil
        let targetID = projectScrollID(target.project)
        Task { @MainActor in
            await Task.yield()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                proxy.scrollTo(targetID, anchor: .top)
            }
        }
    }
    @ViewBuilder private func allProjects(_ host: HostStore) -> some View {
        let id = HostID(rawValue: host.computer.id)
        let projection = host.projectsSidebar
        let pinned = projection.pinned, projects = projection.projects, recents = projection.recents
        let locationOf: (SidebarRow) -> RowLocation = { projection.location(of: $0, on: host) }
        if !pinned.isEmpty {
            sectionLabel(AppLocale.string("Pinned"))
            ForEach(pinned) { item in itemRows(item, host, locationOf: locationOf) }
        }
        if !projects.isEmpty {
            let open = store.isOpen(.projects, on: id)
            sectionHeader(.projects, count: open ? nil : projects.count, on: id)
            if open {
                ForEach(projects, id: \.id) { project in
                    let projectOpen = store.isProjectOpen(project.id, on: id, defaultOpen: projection.startsOpen(project.id))
                    projectRow(host, project, open: projectOpen, summary: projection.summary(for: project.id), on: id)
                        .id(projectScrollID(project.id))
                    if projectOpen {
                        ForEach(projection.items(for: project.id)) { item in itemRows(item, host, indent: 22, locationOf: locationOf) }
                    }
                }
            }
        }
        if !recents.isEmpty {
            sectionHeader(.recents, count: projection.recentsRowCount, on: id)
            if store.isOpen(.recents, on: id) { ForEach(recents) { item in itemRows(item, host, locationOf: locationOf) } }
        }
        if projection.isEmpty { emptyRow(AppLocale.string("No sessions on \(host.computer.name)")) }
    }
    private func projectRow(_ host: HostStore, _ project: Companion.Project, open: Bool, summary: ScopeSummary, on id: HostID) -> some View {
        let empty = summary.count == 0
        let canOpenProjectMenu = !newKinds(host).isEmpty || host.canDeleteProject
        // A tap gesture rather than a Button: inside a List, a Button's own tap handling keeps a long-press from firing.
        return HStack(spacing: 12) {
                Image(systemName: open ? "chevron.down" : "chevron.right").uiScaledFont(12, weight: .semibold, relativeTo: .caption).foregroundStyle(Palette.muted).frame(width: 14)
                TemplateIcon(name: open ? "FolderOpen" : "FolderClosed", size: folderIconSize, color: empty ? Palette.muted : Palette.secondary)
                    .accessibilityHidden(true)
                Text(project.name).uiFont(.body, weight: .semibold).foregroundStyle(empty ? Palette.secondary : Palette.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !open {
                    if let glyph = summary.glyph {
                        StatusGlyph(kind: glyph, size: .regular, label: glyph.rollupAccessibilityLabel)
                    } else if !empty {
                        Text(verbatim: "\(summary.count)").uiFont(.meta).foregroundStyle(Palette.muted)
                    }
                }
            }.padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: projectRowMinHeight).contentShape(Rectangle())
            .onTapGesture {
                if swipeController.consumeTapToClose(animated: !reduceMotion) { return }
                withAnimation(.snappy(duration: 0.2)) { store.toggleProject(project.id, on: id) }
            }
            .gesture(LongPressMenuGesture(enabled: canOpenProjectMenu) { showMenu(liveProjectPage(host, project: project.id), at: $0) })
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            .accessibilityAction { withAnimation(.snappy(duration: 0.2)) { store.toggleProject(project.id, on: id) } }
            .accessibilityActions {
                if !newKinds(host).isEmpty { Button("New") { showMenu(liveProjectPage(host, project: project.id), at: .init(x: 0, y: 200)) } }
                if host.canDeleteProject { Button("Delete project", role: .destructive) { askToDeleteProject(host, project: project.id) } }
            }
            .accessibilityLabel(project.name)
            .accessibilityValue([open ? AppLocale.string("Expanded") : AppLocale.string("Collapsed"), open || empty ? nil : (summary.glyph?.rollupAccessibilityLabel ?? "\(summary.count)")].compactMap(\.self).joined(separator: ", "))
            .accessibilityIdentifier("sessions.project.\(project.id)")
            .listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
    @ViewBuilder private func activeList(_ host: HostStore) -> some View {
        let projection = host.activeSidebar
        let id = HostID(rawValue: host.computer.id)
        let locationOf: (SidebarRow) -> RowLocation = { projection.location(of: $0, on: host) }
        if projection.isEmpty {
            emptyRow(AppLocale.string("Nothing active on \(host.computer.name)"))
        }
        if !projection.pinned.isEmpty {
            sectionLabel(AppLocale.string("Pinned"))
            ForEach(projection.pinned) { item in itemRows(item, host, active: true, locationOf: locationOf) }
        }
        if !projection.agents.isEmpty {
            sectionHeader(.agents, count: projection.agents.flatMap(\.rows).count, on: id)
            if store.isOpen(.agents, on: id) {
                ForEach(projection.agents) { item in itemRows(item, host, active: true, locationOf: locationOf) }
            }
        }
        if !projection.terminals.isEmpty {
            sectionHeader(.terminals, count: projection.terminals.flatMap(\.rows).count, on: id)
            if store.isOpen(.terminals, on: id) {
                ForEach(projection.terminals) { item in itemRows(item, host, active: true, locationOf: locationOf) }
            }
        }
    }
    @ViewBuilder private func searchList(_ host: HostStore) -> some View {
        let results = host.searchSidebar(search)
        let rows = results.rows, projects = results.projects
        sectionLabel(AppLocale.string("On \(host.computer.name)"), count: rows.count + projects.count)
        ForEach(rows) { row in sidebarRow(row, host, projectName: true, location: results.location(of: row, on: host)) }
        ForEach(projects, id: \.id) { project in projectResult(host, project) }
    }
    private func projectResult(_ host: HostStore, _ project: Companion.Project) -> some View {
        let canOpenProjectMenu = !newKinds(host).isEmpty || host.canDeleteProject
        return HStack(spacing: 12) {
            TemplateIcon(name: "FolderClosed", size: folderIconSize, color: Palette.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).uiFont(.body, weight: .semibold).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
                Text("Open in Projects").uiFont(.badge).foregroundStyle(Palette.muted)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").uiFont(.badge).foregroundStyle(Palette.muted)
        }.padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: projectRowMinHeight).contentShape(Rectangle())
            .onTapGesture {
                if swipeController.consumeTapToClose(animated: !reduceMotion) { return }
                openProjectInProjects(project.id, on: host)
            }
            .gesture(LongPressMenuGesture(enabled: canOpenProjectMenu) { showMenu(liveProjectPage(host, project: project.id), at: $0) })
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            .accessibilityAction { openProjectInProjects(project.id, on: host) }
            .accessibilityActions {
                if !newKinds(host).isEmpty { Button("New") { showMenu(liveProjectPage(host, project: project.id), at: .init(x: 0, y: 200)) } }
                if host.canDeleteProject { Button("Delete project", role: .destructive) { askToDeleteProject(host, project: project.id) } }
            }
            .accessibilityIdentifier("sessions.project.\(project.id)")
            .listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
    private func sectionContent(_ title: String, count: Int?, chevron: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(title.uppercased()).foregroundStyle(Palette.secondary)
            Spacer(minLength: 0)
            if let count { Text(verbatim: "\(count)").foregroundStyle(Palette.muted) }
            if let chevron { Image(systemName: chevron).uiScaledFont(13, weight: .semibold, relativeTo: .subheadline).foregroundStyle(Palette.secondary).frame(width: 15) }
        }.font(.system(size: headerSize, weight: .semibold)).padding(.top, 14).frame(minHeight: sectionMinHeight).contentShape(Rectangle())
    }
    private func sectionLabel(_ title: String, count: Int? = nil) -> some View {
        sectionContent(title, count: count)
            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
    private func sectionHeader(_ section: SessionsSection, count: Int?, on id: HostID) -> some View {
        let open = store.isOpen(section, on: id)
        return Button {
            if swipeController.consumeTapToClose(animated: !reduceMotion) { return }
            withAnimation(.snappy(duration: 0.2)) { store.toggle(section, on: id) }
        } label: {
            sectionContent(section.title, count: count, chevron: open ? "chevron.down" : "chevron.right")
        }.buttonStyle(.plain)
            .accessibilityLabel(section.title)
            .accessibilityValue([open ? AppLocale.string("Expanded") : AppLocale.string("Collapsed"), count.map(String.init)].compactMap(\.self).joined(separator: ", "))
            .accessibilityIdentifier("sessions.section.\(section.rawValue)")
            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
    private func emptyRow(_ text: String) -> some View {
        Text(text).uiFont(.subbody).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.top, 40).accessibilityIdentifier("sessions.empty")
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }
    @ViewBuilder private func itemRows(
        _ item: SidebarItem,
        _ host: HostStore,
        indent: CGFloat = 0,
        active: Bool = false,
        locationOf: ((SidebarRow) -> RowLocation)? = nil
    ) -> some View {
        let hostID = HostID(rawValue: host.computer.id)
        let hasLinked = !item.linked.isEmpty
        let isOpen = !hasLinked || store.isLinkGroupOpen(item.head.node.id, on: hostID)
        let headLink: LinkPosition? = hasLinked ? (isOpen ? .head : .collapsedHead) : nil
        sidebarRow(
            item.head,
            host,
            link: headLink,
            linkedCount: item.linked.count,
            linkedRollup: item.linkedRollupGlyph,
            linkGroupOpen: isOpen,
            location: locationOf?(item.head),
            indent: indent,
            active: active
        )
        if isOpen {
            ForEach(item.linked) { row in
                sidebarRow(
                    row,
                    host,
                    link: row.id == item.linked.last?.id ? .last : .middle,
                    location: locationOf?(row),
                    indent: indent,
                    active: active
                )
            }
        }
    }
    private func sidebarRow(
        _ row: SidebarRow,
        _ host: HostStore,
        projectName: Bool = false,
        link: LinkPosition? = nil,
        linkedCount: Int = 0,
        linkedRollup: StatusGlyphKind? = nil,
        linkGroupOpen: Bool = true,
        location: RowLocation? = nil,
        indent: CGFloat = 0,
        active: Bool = false
    ) -> some View {
        SidebarSessionRow(
            row: row,
            host: host,
            grid: grid,
            liveGrid: { dragFrames.grid },
            showProject: projectName,
            link: link,
            linkedCount: linkedCount,
            linkedRollup: linkedRollup,
            linkGroupOpen: linkGroupOpen,
            location: location ?? host.location(of: row),
            active: active,
            draggingMission: dragController.draggingMission,
            isDropTarget: dragController.hoveredRowID == row.id,
            onRowFrameChange: { dragFrames.setRowFrame($2, for: $0, token: $1) },
            onRowFrameRemove: { id, token in
                dragFrames.removeRowFrame(for: id, token: token)
                if dragFrames.rows[id] == nil {
                    swipeController.handleRowDisappeared(id)
                    if rowConfirmation?.swipeRowID == id {
                        rowConfirmation = nil
                    }
                }
            },
            isTapBlocked: { row.kind == .mission && dragController.tapSuppressed },
            onMenuBuilderChange: { id, token, builder in
                if let builder {
                    dragFrames.menuBuilders[id] = .init(token: token, build: builder)
                } else if dragFrames.menuBuilders[id]?.token == token {
                    dragFrames.menuBuilders.removeValue(forKey: id)
                }
            },
            swipeController: swipeController,
            open: { open(row.destination) },
            started: { [startNavigation] in startNavigation.pending = $0 },
            showMenu: { showMenu($0, at: $1) },
            confirm: { confirmation in
                if let swipeRowID = confirmation.swipeRowID {
                    swipeController.beginConfirmation(for: swipeRowID)
                } else {
                    swipeController.close(animated: !reduceMotion)
                }
                rowConfirmation = confirmation
            }
        )
            .disabled(host.state != .connected)
            .listRowInsets(EdgeInsets(top: 1, leading: 2 + indent, bottom: 1, trailing: 2))
            .listRowSeparator(.hidden)
            .listRowBackground(Group { if let link, active { GroupTint(position: link).fill(Palette.groupTint) } else { Color.clear } })
    }
    private func unlinkDropZone(_ host: HostStore, mission: String) -> some View {
        let chatTitle = host.linkedChatTitle(forMission: mission)
        let targeted = dragController.dragState?.target == .unlinkBanner
        return HStack(spacing: 10) {
            Image(systemName: "cable.connector.slash")
                .font(.system(size: 14, weight: .semibold))
            Text(chatTitle.map { AppLocale.string("Drop here to unlink from \($0)") } ?? AppLocale.string("Drop here to unlink from chat"))
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(Palette.accent)
        .frame(maxWidth: .infinity, minHeight: 46)
        .padding(.horizontal, 12)
        .background(targeted ? Palette.accent.opacity(0.22) : Palette.accentTint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.accent, lineWidth: targeted ? 2 : 1.2))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sessions.unlinkDropZone")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { dragFrames.unlinkBanner = $0 }
        .onDisappear { dragFrames.unlinkBanner = .zero }
    }
    private func configureDragCallbacks(_ host: HostStore) {
        dragController.callbacks.isMenuBlocking = { menu != nil || anchoredMenu != nil || rowConfirmation != nil || swipeController.isDragging || (!showSearch && !store.sidebarView.isSessionView) }
        dragController.callbacks.onResolveTouchedMission = { point in
            guard !swipeController.isPointInOpenActionTray(
                point,
                rowFrames: dragFrames.rows,
                isRTL: layoutDirection == .rightToLeft
            ) else { return nil }
            guard let touched = host.resolveTouchedMission(at: point, listFrame: dragFrames.effectiveListFrame, rowFrames: dragFrames.rows),
                  !swipeController.isOpen(touched.rowID)
            else { return nil }
            return touched
        }
        dragController.callbacks.onResolveDropTarget = { mission, point in
            host.resolveMissionDragTarget(
                mission: mission,
                at: point,
                unlinkFrame: dragFrames.unlinkBanner,
                listFrame: dragFrames.effectiveListFrame,
                rowFrames: dragFrames.rows
            )
        }
        dragController.callbacks.onOpenMenu = { rowID, point in
            swipeController.close(animated: !reduceMotion)
            guard let page = dragFrames.menuBuilders[rowID]?.build else { return }
            showMenu(page, at: point)
        }
        dragController.callbacks.onWillStartDrag = {
            swipeController.close(animated: !reduceMotion)
            menu = nil
            anchoredMenu = nil
        }
        dragController.callbacks.onDropCompleted = { mission, target, point in
            performDrop(host, mission: mission, target: target, at: point)
        }
    }
    private func configureSwipeCallbacks(_ host: HostStore) {
        swipeController.callbacks.isInteractionBlocked = {
            menu != nil || anchoredMenu != nil || rowConfirmation != nil || dragController.phase != .idle || host.state != .connected || (!showSearch && !store.sidebarView.isSessionView)
        }
        swipeController.callbacks.isReduceMotion = { reduceMotion }
        swipeController.callbacks.isRightToLeft = { layoutDirection == .rightToLeft }
        swipeController.callbacks.onRowFrames = { dragFrames.rows }
        swipeController.callbacks.onResolveRow = { point in
            SessionSwipeController.resolveHitTarget(
                at: point,
                listFrame: dragFrames.effectiveListFrame,
                rowFrames: dragFrames.rows
            ) { rowID, frame in
                swipeTarget(for: rowID, frame: frame, in: host)
            }
        }
    }
    private func swipeTarget(for rowID: String, frame: CGRect, in host: HostStore) -> SwipeRowTarget? {
        guard host.state == .connected,
              let row = host.row(id: rowID),
              !host.isArchiving(row)
        else { return nil }
        let maxRowWidth: CGFloat? = frame.width > 0 ? frame.width : nil
        let leading = host.swipeActions(for: row, leading: true)
        let trailing = host.swipeActions(for: row, leading: false)
        let leadingWidth = SessionSwipeController.trayWidth(
            for: leading,
            maxRowWidth: maxRowWidth
        )
        let trailingWidth = SessionSwipeController.trayWidth(
            for: trailing,
            maxRowWidth: maxRowWidth
        )
        guard leadingWidth > 0 || trailingWidth > 0 else { return nil }
        return SwipeRowTarget(
            rowID: rowID,
            frame: frame,
            leadingWidth: leadingWidth,
            trailingWidth: trailingWidth,
            leadingActions: leading.map { .init(action: $0, label: host.menuLabel($0, row: row)) },
            trailingActions: trailing.map { .init(action: $0, label: host.menuLabel($0, row: row)) }
        )
    }
    private func syncDragHost(_ host: HostStore) {
        dragController.refreshHostState(connected: host.state == .connected) { host.canDragMission($0) }
    }
    private func syncSwipeHost(_ host: HostStore) {
        if let target = rowConfirmation?.target,
           SidebarSessionRow.validatedConfirmationRow(for: target, in: host) == nil {
            rowConfirmation = nil
            if target.fromSwipe {
                swipeController.close(animated: false, force: true)
            }
        }
        swipeController.reconcile(connected: host.state == .connected, animated: !reduceMotion) { rowID in
            swipeTarget(for: rowID, frame: dragFrames.rows[rowID] ?? .zero, in: host)
        }
    }
    private func performDrop(_ host: HostStore, mission: String, target: HostStore.MissionDragTarget, at point: CGPoint) {
        let store = self.store
        let reduceMotion = self.reduceMotion
        let animate: (@MainActor () -> Void) -> Void = { body in
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { body() }
        }
        switch target {
        case .unlinkBanner:
            Task { await host.unlinkMission(mission) }
        case .row(let rowID, let result):
            switch result {
            case .link(let session):
                Task {
                    await store.linkMission(mission, to: session, on: host, animateExpand: animate)
                }
            case .choose(let tabID, _):
                let rowFrame = dragFrames.rows[rowID] ?? .zero
                let anchor = rowFrame == .zero ? point : CGPoint(x: rowFrame.minX, y: rowFrame.midY)
                showMenu({
                    guard host.mission(mission) != nil else { return nil }
                    return .linkMission(host, mission: mission, inTab: tabID, store: store, animateExpand: animate)
                }, at: anchor)
            }
        }
    }
    private func newKinds(_ host: HostStore) -> [NewSessionKind] {
        let features = host.state == .connected ? host.features : host.lastFeatures
        return NewSessionKind.allCases.filter { $0.isSupported(by: features) }
    }
    private func liveProjectPage(_ host: HostStore, project: String) -> @MainActor () -> GlassMenuPage? {
        { (!newKinds(host).isEmpty || host.canDeleteProject) && host.overview?.projects.contains { $0.id == project } == true ? projectPage(host, project: project) : nil }
    }
    private func projectPage(_ host: HostStore, project: String) -> GlassMenuPage {
        let blocked = grid == nil || host.state != .connected || directStarting || host.starting || pendingPlacements[HostID(rawValue: host.computer.id)] != nil
        return .project(host, project: project, newBlocked: blocked, startNew: { kind in
            startError = nil
            if kind == .terminal { startTerminal(host, project: project) }
            else { presentNewSession(kind, project: project) }
        }, delete: {
            askToDeleteProject(host, project: project)
        })
    }
    private func askToDeleteProject(_ host: HostStore, project: String, forceRetry: Bool = false) {
        guard host.canDeleteProject, host.overview?.projects.contains(where: { $0.id == project }) == true else { return }
        swipeController.close(animated: !reduceMotion)
        retryDeleteProject = nil
        let summary = host.projectDeleteSummary(project, forceRetry: forceRetry)
        rowConfirmation = RowConfirmation(title: summary.title, button: summary.button, message: summary.message) {
            performDeleteProject(host, project: project, force: summary.force)
        }
    }
    private func performDeleteProject(_ host: HostStore, project: String, force: Bool) {
        startError = nil
        retryDeleteProject = nil
        let hostID = HostID(rawValue: host.computer.id)
        Task {
            switch await host.deleteProject(project, force: force) {
            case .deleted:
                if pendingScrollProject == PendingScrollProject(host: hostID, project: project) {
                    pendingScrollProject = nil
                }
                store.didDeleteProject(project, on: hostID)
            case .needsForce:
                rowConfirmation = nil
                try? await Task.sleep(for: .milliseconds(200))
                askToDeleteProject(host, project: project, forceRetry: true)
            case .refreshFailed:
                retryDeleteProject = project
            case .failed, .ignored:
                break
            }
        }
    }
    private func refreshAndRetryDelete(_ host: HostStore, project: String) {
        guard !refreshingDeleteCounts else { return }
        refreshingDeleteCounts = true
        Task {
            defer { refreshingDeleteCounts = false }
            if await host.refreshOverviewAfterDeleteFailure() {
                retryDeleteProject = nil
                askToDeleteProject(host, project: project)
            }
        }
    }
    private var newPage: GlassMenuPage {
        let host = host
        let blocked = grid == nil || directStarting || host?.starting == true || store.openSessionsHost.flatMap { pendingPlacements[$0] } != nil
        return .new(host, project: nil, sessionBlocked: blocked, startSession: { kind in
            startError = nil
            presentNewSession(kind, project: nil)
        }, newProject: {
            guard let host else { return }
            startError = nil
            newProjectTarget = NewProjectTarget(host: HostID(rawValue: host.computer.id))
        }, scan: {
            store.presentPairing()
        })
    }
    private func presentNewSession(_ kind: NewSessionKind, project: String?) {
        startNavigation.sheetPresented = true
        newSession = NewRequest(kind: kind, project: project)
    }
    private func startTerminal(_ host: HostStore, project: String) {
        guard let grid else { return }
        directStarting = true
        Task {
            defer { directStarting = false }
            do {
                let catalog = try await host.loadCatalog()
                guard let project = catalog.projects.first(where: { $0.id == project }) else { throw ServiceFailure(code: "notFound", message: AppLocale.string("The project no longer exists.")) }
                startNavigation.pending = try await host.start(.init(kind: .terminal, project: project.id, folder: project.path), grid: grid)
            } catch let failure as SessionPlacementFailure {
                pendingPlacements[HostID(rawValue: host.computer.id)] = failure.placement
                startError = failure.localizedDescription
            } catch { startError = (error as? ServiceFailure)?.message ?? error.localizedDescription }
        }
    }
    private func retryPlacement(_ placement: SessionPlacement, host: HostStore) {
        directStarting = true; startError = nil
        Task {
            defer { directStarting = false }
            do {
                startNavigation.pending = try await host.retryPlacement(placement)
                pendingPlacements.removeValue(forKey: HostID(rawValue: host.computer.id))
            } catch { startError = (error as? ServiceFailure)?.message ?? error.localizedDescription }
        }
    }
}

@MainActor
@Observable
final class SessionStartNavigation {
    var sheetPresented = false
    var pending: AppDestination?

    func ready(in store: Hosts) -> AppDestination? {
        guard !sheetPresented else { return nil }
        switch pending {
        case .mission(let id) where store.computer(id.host)?.mission(id.local) != nil: return pending
        case .terminal(let id) where store.computer(id.host)?.overview?.sessions[id.local] != nil: return pending
        default: return nil
        }
    }

    func takeReady(in store: Hosts) -> AppDestination? {
        guard let destination = ready(in: store) else { return nil }
        pending = nil
        return destination
    }
}

// Sessions' empty state while no computer is paired.
private struct PairingGuide: View {
    @Environment(Hosts.self) private var store
    let onPairWithPIN: () -> Void
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "desktopcomputer").uiScaledFont(52, relativeTo: .largeTitle).foregroundStyle(Palette.secondary).accessibilityHidden(true)
                    VStack(spacing: 8) {
                        Text("No computers paired").uiFont(.title2, weight: .bold).foregroundStyle(Palette.text)
                        Text(store.account.credential != nil
                            ? AppLocale.string("Pair a computer to see its sessions here. If you’re away, use its relay PIN.")
                            : AppLocale.string("Pair a computer to see its sessions here.")).uiFont(.subbody).foregroundStyle(Palette.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 16) {
                        step("1", title: AppLocale.string("Open pairing on your computer"), detail: AppLocale.string("In Runner, open Settings → Remote access. Turn on Local network or Tailscale, then click Pair a device."))
                        step("2", title: AppLocale.string("Pair this iPhone"), detail: AppLocale.string("Scan the QR code or paste the pairing link from your computer."))
                    }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
                    Button { store.presentPairing() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "qrcode.viewfinder")
                                .uiScaledFont(17, weight: .semibold)
                            Text("Scan QR code or paste link")
                                .uiFont(.body, weight: .semibold)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundStyle(Palette.accentInk)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Palette.accent, in: Capsule())
                        .contentShape(Capsule())
                    }.buttonStyle(.plain).accessibilityIdentifier("sessions.pairComputer")
                    if store.account.credential != nil {
                        Button(action: onPairWithPIN) {
                            HStack(spacing: 8) {
                                Image(systemName: "key")
                                    .uiScaledFont(16, weight: .semibold)
                                Text("Pair with PIN")
                                    .uiFont(.body, weight: .semibold)
                            }
                            .foregroundStyle(Palette.accent)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("sessions.pairWithPIN")
                    } else {
                        SignInDiscoveryLink {
                            store.signInToFindComputers()
                        }
                        .accessibilityIdentifier("sessions.signInToFindComputers")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - 48))
                .padding(24)
            }
        }
    }
    private func step(_ number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).uiFont(.badge, weight: .semibold).foregroundStyle(Palette.secondary)
                .frame(width: 24, height: 24).background(Palette.raised, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).uiFont(.sender, weight: .semibold).foregroundStyle(Palette.text)
                Text(detail).uiFont(.meta).foregroundStyle(Palette.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .combine)
    }
}

// The tint behind a chat and its linked missions, drawn one list row at a time.
struct GroupTint: Shape {
    let position: LinkPosition
    var topRadius: CGFloat { position.isHead ? 12 : 0 }
    var bottomRadius: CGFloat { position == .last || position == .collapsedHead ? 12 : 0 }
    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        ).path(in: rect)
    }
}
