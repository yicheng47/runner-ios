import SwiftUI

struct SplitSessionTarget: Identifiable, Sendable {
    let tab: Companion.Tab
    let beside: String
    var id: String { "\(tab.id):\(beside)" }
}

struct NewSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let host: HostStore
    let kind: NewSessionKind
    let project: String?
    let initialFolder: String?
    let initialCrew: String?
    let initialRole: String?
    let grid: TerminalGrid
    let splitTarget: SplitSessionTarget?
    let recency: NewSessionPickerRecency
    let started: (AppDestination) -> Void

    @State private var catalog: Companion.Catalog?
    @State private var draft: NewSessionDraft
    @State private var pickerPath: [PickerRoute] = []
    @State private var selectedDetent: PresentationDetent
    @State private var loading = true
    @State private var submitting = false
    @State private var error: String?
    @State private var missingPreselectionNotice: String?
    @State private var pendingPlacement: SessionPlacement?
    @State private var recordedRecency = false
    @State private var aliasTask: Task<Void, Never>?
    @State private var activeMenu: ChatMenuField?
    @State private var menuAnchorFrames: [ChatMenuField: CGRect] = [:]
    @AccessibilityFocusState private var chatMenuFocus: String?

    enum StartSubmissionResult {
        case completed(AppDestination)
        case needsPlacementRetry(SessionPlacement, String)
        case failed(String)
    }

    enum ChatMenuField: String, Hashable, CaseIterable, Sendable {
        case agent
        case model
        case effort
        case speed

        var rowIdentifier: String { "new.\(rawValue)" }
        var labelIdentifier: String { "new.label.\(rawValue)" }
        var menuIdentifier: String { "new.\(rawValue).menu" }

        var menuWidth: CGFloat {
            switch self {
            case .agent: 280
            case .model: 248
            case .effort, .speed: 220
            }
        }

        func optionIdentifier(_ value: String) -> String {
            switch self {
            case .agent:
                "new.agent.option.\(value)"
            case .model, .effort, .speed:
                "new.\(rawValue).option.\(value.isEmpty ? "default" : value)"
            }
        }
    }

    struct ChatMenuPlacement: Equatable, Sendable {
        static let maxScrollableGroupHeight: CGFloat = 208
        static let scrollThresholdCount = 4

        let opensUpward: Bool
        let alignment: Alignment
        let topInset: CGFloat
        let bottomInset: CGFloat
        let anchor: UnitPoint

        static func resolve(
            anchorRect: CGRect,
            containerHeight: CGFloat,
            menuHeight: CGFloat,
            gap: CGFloat = 4,
            topMargin: CGFloat = 8,
            bottomMargin: CGFloat = 12
        ) -> ChatMenuPlacement {
            let maxUsableHeight = max(0, containerHeight - topMargin - bottomMargin)
            let clampedMenuHeight = min(menuHeight, maxUsableHeight)
            let spaceBelow = containerHeight - bottomMargin - (anchorRect.maxY + gap)
            if spaceBelow >= clampedMenuHeight {
                let top = max(topMargin, anchorRect.maxY + gap)
                return ChatMenuPlacement(
                    opensUpward: false,
                    alignment: .topTrailing,
                    topInset: top,
                    bottomInset: bottomMargin,
                    anchor: .topTrailing
                )
            }
            let desiredBottom = containerHeight - (anchorRect.minY - gap)
            let maxBottom = max(bottomMargin, containerHeight - topMargin - clampedMenuHeight)
            let bottom = min(max(bottomMargin, desiredBottom), maxBottom)
            return ChatMenuPlacement(
                opensUpward: true,
                alignment: .bottomTrailing,
                topInset: topMargin,
                bottomInset: bottom,
                anchor: .bottomTrailing
            )
        }
    }

    private enum PickerRoute: Hashable {
        case project
        case role
        case folder
        case browseFolders
        case crew
    }

    init(
        host: HostStore,
        kind: NewSessionKind,
        project: String?,
        initialFolder: String? = nil,
        initialCrew: String? = nil,
        initialRole: String? = nil,
        grid: TerminalGrid,
        splitTarget: SplitSessionTarget? = nil,
        recency: NewSessionPickerRecency = NewSessionPickerRecency(),
        started: @escaping (AppDestination) -> Void
    ) {
        self.host = host
        self.kind = kind
        self.project = project
        self.initialFolder = initialFolder
        self.initialCrew = initialCrew
        self.initialRole = initialRole
        self.grid = grid
        self.splitTarget = splitTarget
        self.recency = recency
        self.started = started
        _draft = State(initialValue: NewSessionDraft(
            kind: kind,
            role: kind == .chat ? (initialRole ?? "") : "",
            crew: kind == .mission ? (initialCrew ?? "") : "",
            project: project ?? ""
        ))
        _selectedDetent = State(initialValue: Self.startingDetent(for: kind))
    }

    static func startingDetent(for kind: NewSessionKind) -> PresentationDetent {
        switch kind {
        case .chat: .medium
        case .mission: .fraction(0.75)
        case .terminal: .fraction(0.3)
        }
    }

    static func nextDetent(
        for kind: NewSessionKind,
        current: PresentationDetent,
        oldPathCount: Int,
        newPathCount: Int
    ) -> PresentationDetent {
        if newPathCount == 0 {
            return startingDetent(for: kind)
        }
        if newPathCount > oldPathCount {
            return .large
        }
        return current
    }

    @MainActor
    static func submitStart(
        draft: NewSessionDraft,
        host: HostStore,
        grid: TerminalGrid,
        splitTarget: SplitSessionTarget?,
        pendingPlacement: SessionPlacement?,
        recency: NewSessionPickerRecency,
        recordedRecency: inout Bool
    ) async -> StartSubmissionResult {
        do {
            let destination: AppDestination
            if let pendingPlacement {
                destination = try await host.retryPlacement(pendingPlacement)
            } else if let splitTarget {
                destination = try await host.startInSplit(draft, grid: grid, tab: splitTarget.tab, beside: splitTarget.beside)
            } else {
                destination = try await host.start(draft, grid: grid)
            }
            if !recordedRecency {
                recency.recordStart(draft: draft, computerID: host.computer.id)
                recordedRecency = true
            }
            return .completed(destination)
        } catch let failure as SessionPlacementFailure {
            if !recordedRecency {
                recency.recordStart(draft: draft, computerID: host.computer.id)
                recordedRecency = true
            }
            return .needsPlacementRetry(failure.placement, failure.localizedDescription)
        } catch {
            return .failed((error as? ServiceFailure)?.message ?? error.localizedDescription)
        }
    }

    @MainActor
    static func chatMenuPage(
        for field: ChatMenuField,
        draft: NewSessionDraft,
        catalog: Companion.Catalog,
        computerName: String,
        onSelectAgent: @escaping (String) -> Void = { _ in },
        onSelectModel: @escaping (String) -> Void = { _ in },
        onSelectEffort: @escaping (String) -> Void = { _ in },
        onSelectSpeed: @escaping (String) -> Void = { _ in }
    ) -> GlassMenuPage {
        let items: [GlassMenuItem]
        switch field {
        case .agent:
            guard draft.role.isEmpty else {
                return GlassMenuPage(groups: [], width: field.menuWidth, scrollSelectedIntoView: true)
            }
            items = NewSessionPickerCatalog.agentOptions(selectedRuntime: draft.runtime, in: catalog).map { option in
                let selected = option.name == draft.runtime
                let tint: MarkTint = option.available
                    ? .of(kind: .chat, runtime: option.runtime, stopped: false)
                    : .off
                return GlassMenuItem(
                    id: field.optionIdentifier(option.name),
                    leading: .mark(option.runtime, tint: tint),
                    title: option.label,
                    detail: option.available ? nil : Text("Unavailable on \(computerName)").foregroundStyle(Palette.warning),
                    detailColor: option.available ? nil : Palette.warning,
                    trailing: selected ? .check : .none,
                    height: option.available ? 44 : 50,
                    titleWeight: selected ? .semibold : .regular,
                    titleColor: option.available ? nil : Palette.muted,
                    highlightSelected: selected
                ) {
                    onSelectAgent(option.name)
                }
            }
        case .model:
            items = NewSessionPickerCatalog.modelOptions(runtime: draft.runtime, in: catalog).map { option in
                let selected = option.value == draft.model
                return GlassMenuItem(
                    id: field.optionIdentifier(option.value),
                    leading: .none,
                    title: option.label,
                    trailing: selected ? .check : .none,
                    height: 44,
                    titleWeight: selected ? .semibold : .regular,
                    highlightSelected: selected
                ) {
                    onSelectModel(option.value)
                }
            }
        case .effort:
            items = NewSessionPickerCatalog.effortMenuOptions(runtime: draft.runtime, model: draft.model, in: catalog).map { option in
                let selected = option.value == draft.effort
                return GlassMenuItem(
                    id: field.optionIdentifier(option.value),
                    leading: .none,
                    title: option.label,
                    trailing: selected ? .check : .none,
                    height: 44,
                    titleWeight: selected ? .semibold : .regular,
                    highlightSelected: selected
                ) {
                    onSelectEffort(option.value)
                }
            }
        case .speed:
            items = NewSessionPickerCatalog.speedMenuOptions(runtime: draft.runtime, in: catalog).map { option in
                let selected = option.value == draft.speed
                return GlassMenuItem(
                    id: field.optionIdentifier(option.value),
                    leading: .none,
                    title: option.label,
                    trailing: selected ? .check : .none,
                    height: 44,
                    titleWeight: selected ? .semibold : .regular,
                    highlightSelected: selected
                ) {
                    onSelectSpeed(option.value)
                }
            }
        }
        return GlassMenuPage(
            groups: items.isEmpty ? [] : [items],
            width: field.menuWidth,
            scrollableGroups: items.count > ChatMenuPlacement.scrollThresholdCount ? [0: ChatMenuPlacement.maxScrollableGroupHeight] : [:],
            scrollSelectedIntoView: true
        )
    }

    var body: some View {
        NavigationStack(path: $pickerPath) {
            ZStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if loading {
                            ProgressView("Loading catalog")
                                .frame(maxWidth: .infinity)
                                .padding(32)
                        } else if let catalog {
                            if let missingPreselectionNotice {
                                Text(missingPreselectionNotice)
                                    .uiFont(.subbody)
                                    .foregroundStyle(Palette.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 4)
                                    .accessibilityIdentifier("new.missingPreselection")
                            }
                            if kind == .chat {
                                chat(catalog)
                                    .disabled(submitting || pendingPlacement != nil)
                            }
                            if kind == .mission {
                                mission(catalog)
                                    .disabled(submitting)
                            }
                            placePanel(catalog)
                                .disabled(submitting || pendingPlacement != nil)
                            Text(help(catalog))
                                .uiFont(.badge)
                                .foregroundStyle(Palette.muted)
                                .padding(.horizontal, 4)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("new.help")
                        }
                        if let error {
                            Text(error)
                                .uiFont(.subbody)
                                .foregroundStyle(Palette.warning)
                                .accessibilityIdentifier("new.error")
                            if catalog == nil {
                                Button("Try again") { Task { await load() } }
                            }
                        }
                        if submitting {
                            ProgressView(pendingPlacement == nil ? AppLocale.string("Starting on \(host.computer.name)") : splitTarget == nil ? AppLocale.string("Placing in Sessions") : AppLocale.string("Adding to tab"))
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .uiFont(.subbody)
                    .padding(16)
                }
                .background(Palette.background)

                if let activeMenu, let catalog {
                    chatMenuOverlay(for: activeMenu, in: catalog)
                        .uiTextCappedAtLarge()
                        .id(activeMenu)
                        .zIndex(10)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarAppearanceSync()
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 2) {
                        Text(kind.title)
                            .uiFont(.subbody, weight: .semibold)
                            .accessibilityIdentifier("new.heading")
                        Text("on \(host.computer.name)")
                            .uiFont(.badge)
                            .foregroundStyle(Palette.muted)
                    }
                    .uiTextCappedAtLarge()
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        closeChatMenu(animated: false)
                        dismiss()
                    }
                        .uiFont(.body)
                        .uiTextCappedAtLarge()
                        .disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pendingPlacement == nil ? AppLocale.string("Start") : AppLocale.string("Retry")) { start() }
                        .uiFont(.body, weight: .semibold)
                        .uiTextCappedAtLarge()
                        .disabled(startDisabled)
                        .accessibilityIdentifier("new.start")
                }
            }
            .navigationDestination(for: PickerRoute.self) { route in
                if let catalog {
                    switch route {
                    case .project:
                        NewSessionProjectPickerView(
                            host: host,
                            catalog: catalog,
                            selectedProjectID: draft.project,
                            recency: recency
                        ) { projectID in
                            draft.selectProject(projectID, in: catalog)
                            if !pickerPath.isEmpty { pickerPath.removeLast() }
                        }
                    case .role:
                        NewSessionRolePickerView(
                            host: host,
                            catalog: catalog,
                            selectedRoleID: draft.role,
                            recency: recency
                        ) { roleID in
                            draft.selectRole(roleID, in: catalog)
                            if !roleID.isEmpty { missingPreselectionNotice = nil }
                            if !pickerPath.isEmpty { pickerPath.removeLast() }
                        }
                    case .folder:
                        NewSessionFolderPickerView(
                            host: host,
                            catalog: catalog,
                            selectedProjectID: draft.project,
                            selectedFolder: draft.folder,
                            onSelect: { folder in
                                draft.folder = folder
                                if !pickerPath.isEmpty { pickerPath.removeLast() }
                            },
                            onBrowse: {
                                pickerPath.append(.browseFolders)
                            }
                        )
                    case .browseFolders:
                        BrowseProjectFoldersView(
                            host: host,
                            catalog: $catalog
                        ) { path in
                            draft.folder = path
                            pickerPath.removeAll()
                        }
                    case .crew:
                        NewSessionCrewPickerView(
                            host: host,
                            catalog: catalog,
                            selectedCrewID: draft.crew,
                            recency: recency
                        ) { crewID in
                            draft.crew = crewID
                            if !crewID.isEmpty { missingPreselectionNotice = nil }
                            if !pickerPath.isEmpty { pickerPath.removeLast() }
                        }
                    }
                }
            }
        }
        .tint(Palette.accent)
        .presentationDragIndicator(.visible)
        .presentationDetents(detents, selection: $selectedDetent)
        .interactiveDismissDisabled(submitting || activeMenu != nil)
        .task { await load() }
        .task { _ = try? await host.loadHomeFolder() }
        .onDisappear { aliasTask?.cancel(); aliasTask = nil }
        .onChange(of: pickerPath.count) { oldCount, newCount in
            if newCount > 0 {
                closeChatMenu(animated: false)
            }
            selectedDetent = Self.nextDetent(
                for: kind,
                current: selectedDetent,
                oldPathCount: oldCount,
                newPathCount: newCount
            )
        }
        .onChange(of: draft.role) { _, newRole in
            if !newRole.isEmpty, activeMenu == .agent {
                closeChatMenu(animated: false)
            }
        }
    }

    private func openChatMenu(_ field: ChatMenuField) {
        guard !submitting, pendingPlacement == nil else { return }
        if field == .agent, !draft.role.isEmpty { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            activeMenu = activeMenu == field ? nil : field
        }
    }

    private func closeChatMenu(animated: Bool = true) {
        guard activeMenu != nil else { return }
        if animated, !reduceMotion {
            withAnimation(.easeOut(duration: 0.15)) {
                activeMenu = nil
            }
        } else {
            activeMenu = nil
        }
    }

    @ViewBuilder
    private func chatMenuOverlay(for field: ChatMenuField, in catalog: Companion.Catalog) -> some View {
        let menuPage = Self.chatMenuPage(
            for: field,
            draft: draft,
            catalog: catalog,
            computerName: host.computer.name,
            onSelectAgent: { next in
                draft.selectRuntime(next)
                if !next.isEmpty { missingPreselectionNotice = nil }
            },
            onSelectModel: { next in
                draft.selectModel(next, in: catalog)
            },
            onSelectEffort: { next in
                draft.effort = next
            },
            onSelectSpeed: { next in
                draft.speed = next
            }
        )
        if !menuPage.isEmpty {
            ChatMenuOverlayHost(
                field: field,
                menuPage: menuPage,
                anchorFrame: menuAnchorFrames[field],
                focus: $chatMenuFocus,
                close: { closeChatMenu() }
            )
        } else {
            Color.clear
                .allowsHitTesting(false)
                .onAppear { closeChatMenu(animated: false) }
        }
    }

    private var startDisabled: Bool {
        if loading || catalog == nil || !draft.canStart || submitting || host.state != .connected { return true }
        if let splitTarget, host.actingOnSidebar.contains(splitTarget.tab.id) || host.pendingTabCleanups[splitTarget.tab.id] != nil { return true }
        if pendingPlacement != nil { return !host.features.contains("layout") }
        return !kind.isSupported(by: host.features) || (splitTarget != nil && !host.canAddPane(to: splitTarget!.tab))
    }

    private var detents: Set<PresentationDetent> {
        [Self.startingDetent(for: kind), .large]
    }

    private func chat(_ catalog: Companion.Catalog) -> some View {
        let roleSelected = !draft.role.isEmpty
        let selectedRole = catalog.roles.first { $0.id == draft.role }
        let agentOptions = NewSessionPickerCatalog.agentOptions(selectedRuntime: draft.runtime, in: catalog)
        let agentAvailable = NewSessionPickerCatalog.isSelectedAgentAvailable(draft.runtime, in: catalog)
        let agentInteractive = !roleSelected && !agentOptions.isEmpty
        let agentValue = NewSessionPickerCatalog.selectedAgentLabel(runtime: draft.runtime, in: catalog)
        let agentValueColor: Color = roleSelected || !agentAvailable
            ? Palette.muted
            : (draft.runtime.isEmpty ? (activeMenu == .agent ? Palette.text : Palette.secondary) : Palette.text)
        let agentMarkTint: MarkTint? = (roleSelected || !agentAvailable) ? .off : nil

        let modelValue = NewSessionPickerCatalog.selectedModelLabel(runtime: draft.runtime, model: draft.model, in: catalog)
        let effortOptions = NewSessionPickerCatalog.effortOptions(runtime: draft.runtime, model: draft.model, in: catalog)
        let effortValue = NewSessionPickerCatalog.selectedEffortLabel(runtime: draft.runtime, model: draft.model, effort: draft.effort, in: catalog)
        let speedOptions = NewSessionPickerCatalog.speedOptions(runtime: draft.runtime, in: catalog)
        let speedValue = NewSessionPickerCatalog.selectedSpeedLabel(runtime: draft.runtime, speed: draft.speed, in: catalog)

        return Panel(cornerRadius: 14) {
            menuRow(
                field: .agent,
                title: AppLocale.string("Agent"),
                titleColor: roleSelected ? Palette.muted : Palette.text,
                value: agentValue,
                valueColor: agentValueColor,
                interactive: agentInteractive
            ) {
                if !draft.runtime.isEmpty {
                    RuntimeMark(runtime: Runtime(key: draft.runtime), tint: agentMarkTint, size: 16)
                        .accessibilityHidden(true)
                }
            } action: {
                openChatMenu(.agent)
            }

            Divider().overlay(Palette.line).padding(.horizontal, 14)

            pushRow(
                title: AppLocale.string("Role"),
                labelIdentifier: "new.label.role",
                value: selectedRole?.name ?? (missingPreselectionNotice != nil ? AppLocale.string("Unavailable") : AppLocale.string("None")),
                valueColor: selectedRole != nil ? Palette.text : Palette.secondary,
                identifier: "new.role"
            ) {
                if let selectedRole {
                    PixelAvatar(seed: selectedRole.handle, size: 18)
                }
            } action: {
                closeChatMenu(animated: false)
                pickerPath.append(.role)
            }

            Divider().overlay(Palette.line).padding(.horizontal, 14)

            menuRow(
                field: .model,
                title: AppLocale.string("Model"),
                value: modelValue,
                valueColor: activeMenu == .model ? Palette.text : Palette.secondary
            ) {
                EmptyView()
            } action: {
                openChatMenu(.model)
            }

            if !effortOptions.isEmpty {
                Divider().overlay(Palette.line).padding(.horizontal, 14)

                menuRow(
                    field: .effort,
                    title: AppLocale.string("Effort"),
                    value: effortValue,
                    valueColor: activeMenu == .effort ? Palette.text : Palette.secondary
                ) {
                    EmptyView()
                } action: {
                    openChatMenu(.effort)
                }
            }

            if !speedOptions.isEmpty {
                Divider().overlay(Palette.line).padding(.horizontal, 14)

                menuRow(
                    field: .speed,
                    title: AppLocale.string("Speed"),
                    value: speedValue,
                    valueColor: activeMenu == .speed ? Palette.text : Palette.secondary
                ) {
                    EmptyView()
                } action: {
                    openChatMenu(.speed)
                }
            }
        }
        .foregroundStyle(Palette.text)
    }

    private func mission(_ catalog: Companion.Catalog) -> some View {
        let selectedCrew = catalog.crews.first { $0.id == draft.crew }
        return VStack(spacing: 14) {
            Panel(cornerRadius: 14) {
                pushRow(
                    title: AppLocale.string("Crew"),
                    labelIdentifier: "new.label.crew",
                    value: selectedCrew?.name ?? AppLocale.string("Choose a crew"),
                    valueColor: selectedCrew != nil ? Palette.text : Palette.secondary,
                    identifier: "new.crew"
                ) {
                    Image(systemName: "person.2")
                        .foregroundStyle(Palette.secondary)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                } action: {
                    pickerPath.append(.crew)
                }

                if let crew = selectedCrew {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(crew.slots, id: \.handle) { slot in
                                let handle = NewSessionPickerCatalog.cleanHandle(slot.handle)
                                Text(slot.lead ? AppLocale.string("@\(handle) · lead") : "@\(handle)")
                                    .uiFont(.badge, weight: slot.lead ? .semibold : .medium)
                                    .foregroundStyle(slot.lead ? Palette.accent : Palette.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Palette.raised, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .padding(.bottom, 10)
                }

                Divider().overlay(Palette.line).padding(.horizontal, 14)

                HStack {
                    Text("Title")
                    TextField("From the goal", text: $draft.title)
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("new.title")
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
            }
            .foregroundStyle(Palette.text)

            VStack(alignment: .leading, spacing: 6) {
                Text("Goal")
                    .uiFont(.badge, weight: .semibold)
                    .foregroundStyle(Palette.secondary)
                TextField("What should the crew do?", text: $draft.goal, axis: .vertical)
                    .foregroundStyle(Palette.text)
                    .lineLimit(4...7)
                    .accessibilityIdentifier("new.goal")
            }
            .padding(14)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func placePanel(_ catalog: Companion.Catalog) -> some View {
        let projectName = catalog.projects.first { $0.id == draft.project }?.name ?? AppLocale.string("No project")
        let folderDisplay = draft.folder.isEmpty ? AppLocale.string("Default") : SessionPlace.compact(draft.folder, home: host.homeFolder)
        return Panel(cornerRadius: 14) {
            if splitTarget != nil {
                HStack(spacing: 8) {
                    Text("Project")
                        .foregroundStyle(Palette.text)
                        .accessibilityIdentifier("new.label.project")
                    Spacer(minLength: 8)
                    Text(projectName)
                        .uiFont(.subbody)
                        .foregroundStyle(Palette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Project")
                .accessibilityValue(projectName)
                .accessibilityIdentifier("new.project")
            } else {
                pushRow(
                    title: AppLocale.string("Project"),
                    labelIdentifier: "new.label.project",
                    value: projectName,
                    valueColor: Palette.secondary,
                    identifier: "new.project"
                ) {
                    EmptyView()
                } action: {
                    closeChatMenu(animated: false)
                    pickerPath.append(.project)
                }
            }

            Divider().overlay(Palette.line).padding(.horizontal, 14)

            pushRow(
                title: AppLocale.string("Folder"),
                labelIdentifier: "new.label.folder",
                value: folderDisplay,
                valueColor: Palette.secondary,
                truncationMode: .middle,
                identifier: "new.folder"
            ) {
                EmptyView()
            } action: {
                closeChatMenu(animated: false)
                pickerPath.append(.folder)
            }
        }
    }

    private func menuRow<Accessory: View>(
        field: ChatMenuField,
        title: String,
        titleColor: Color = Palette.text,
        value: String,
        valueColor: Color,
        interactive: Bool = true,
        @ViewBuilder accessory: () -> Accessory,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(titleColor)
                    .accessibilityIdentifier(field.labelIdentifier)
                Spacer(minLength: 8)
                accessory()
                Text(value)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if interactive {
                    Image(systemName: "chevron.up.chevron.down")
                        .uiFont(.badge)
                        .foregroundStyle(Palette.muted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!interactive)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
            menuAnchorFrames[field] = rect
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityIdentifier(field.rowIdentifier)
    }

    private func pushRow<Accessory: View>(
        title: String,
        labelIdentifier: String,
        value: String,
        valueColor: Color,
        truncationMode: Text.TruncationMode = .tail,
        identifier: String,
        @ViewBuilder accessory: () -> Accessory,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(Palette.text)
                    .accessibilityIdentifier(labelIdentifier)
                Spacer(minLength: 8)
                accessory()
                Text(value)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(truncationMode)
                Image(systemName: "chevron.right")
                    .uiFont(.badge)
                    .foregroundStyle(Palette.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityIdentifier(identifier)
    }

    private func help(_ catalog: Companion.Catalog) -> String {
        if splitTarget != nil {
            if let projectName = catalog.projects.first(where: { $0.id == draft.project })?.name {
                return AppLocale.string("Added as a pane in this split tab’s project (\(projectName)). You can still pick a different folder or role.")
            }
            return AppLocale.string("Added as a pane in this split tab. You can still pick a different folder or role.")
        }
        return switch kind {
        case .chat: AppLocale.string("Uses this computer’s agents and defaults. Choosing a role sets its agent; Folder follows the project.")
        case .mission: AppLocale.string("The lead gets the goal and every slot starts in the folder. Crews and roles are set up on the computer.")
        case .terminal: AppLocale.string("Opens a shell on \(host.computer.name) in this folder. Folder follows the project.")
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let value = try await host.loadCatalog()
            catalog = value
            recency.prune(computerID: host.computer.id, catalog: value)
            let preselection = draft.applyCatalog(
                value,
                initialFolder: initialFolder,
                initialCrew: initialCrew,
                initialRole: initialRole
            )
            switch preselection {
            case .applied:
                missingPreselectionNotice = nil
            case .missingRequestedCrew:
                missingPreselectionNotice = AppLocale.string("This crew is no longer available on \(host.computer.name). Choose another crew or cancel.")
            case .missingRequestedRole:
                missingPreselectionNotice = AppLocale.string("This role is no longer available on \(host.computer.name). Choose another role or agent, or cancel.")
            }
            if host.features.contains("folders") {
                aliasTask?.cancel()
                let paths = value.projects.map(\.path)
                aliasTask = Task {
                    _ = try? await host.loadHomeFolder()
                    guard !Task.isCancelled else { return }
                    await host.resolveProjectFolderAliases(for: paths)
                }
            }
        } catch {
            self.error = (error as? ServiceFailure)?.message ?? error.localizedDescription
        }
    }

    private func start() {
        closeChatMenu(animated: false)
        submitting = true
        error = nil
        let activeDraft = draft
        let placement = pendingPlacement
        Task {
            defer { submitting = false }
            var recorded = recordedRecency
            let outcome = await Self.submitStart(
                draft: activeDraft,
                host: host,
                grid: grid,
                splitTarget: splitTarget,
                pendingPlacement: placement,
                recency: recency,
                recordedRecency: &recorded
            )
            recordedRecency = recorded
            switch outcome {
            case .completed(let destination):
                started(destination)
                dismiss()
            case .needsPlacementRetry(let nextPlacement, let message):
                pendingPlacement = nextPlacement
                error = message
            case .failed(let message):
                error = message
            }
        }
    }
}

// MARK: - In-place chat GlassMenu host

struct ChatMenuOverlayHost: View {
    let field: NewSessionSheet.ChatMenuField
    let menuPage: GlassMenuPage
    let anchorFrame: CGRect?
    var focus: AccessibilityFocusState<String?>.Binding
    let close: () -> Void

    @UIScaledMetric(relativeTo: .body) private var scaledRowMinHeight: CGFloat = 44
    @State private var measuredContentHeight: CGFloat?

    var body: some View {
        let estimated = menuPage.estimatedHeight(rowMinHeight: scaledRowMinHeight)
        let menuHeight = max(estimated, measuredContentHeight.map { $0 + 16 } ?? 0)
        GeometryReader { proxy in
            let overlayFrame = proxy.frame(in: .global)
            let fallbackAnchor = CGRect(x: overlayFrame.minX, y: overlayFrame.minY + 16, width: overlayFrame.width, height: 48)
            let anchorRect = (anchorFrame ?? fallbackAnchor)
                .offsetBy(dx: -overlayFrame.minX, dy: -overlayFrame.minY)
            let placement = NewSessionSheet.ChatMenuPlacement.resolve(
                anchorRect: anchorRect,
                containerHeight: overlayFrame.height,
                menuHeight: menuHeight
            )
            GlassMenuOverlay(
                alignment: placement.alignment,
                top: placement.topInset,
                bottom: placement.bottomInset,
                width: menuPage.width,
                anchor: placement.anchor,
                identifier: field.menuIdentifier,
                close: close
            ) {
                GlassMenuPresenterRows(
                    page: menuPage,
                    focus: focus,
                    close: close
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if height > 0 { measuredContentHeight = height }
                }
            }
            .onAppear {
                focus.wrappedValue = menuPage.initialFocusID
            }
        }
        .background {
            ChatMenuOverlayBridge(onEscape: close)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct ChatMenuOverlayBridge: UIViewControllerRepresentable {
    let onEscape: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller(onEscape: onEscape)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onEscape = onEscape
        controller.activate()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.deactivate()
    }

    @MainActor
    private enum SheetScrollExpansionLock {
        private struct Entry {
            let original: Bool
            var tokens: Set<UUID>
        }

        private static var entries: [ObjectIdentifier: Entry] = [:]

        static func acquire(token: UUID, on sheet: UISheetPresentationController) {
            let key = ObjectIdentifier(sheet)
            if var entry = entries[key] {
                entry.tokens.insert(token)
                entries[key] = entry
            } else {
                entries[key] = Entry(original: sheet.prefersScrollingExpandsWhenScrolledToEdge, tokens: [token])
            }
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }

        static func release(token: UUID, on sheet: UISheetPresentationController) {
            let key = ObjectIdentifier(sheet)
            guard var entry = entries[key] else { return }
            entry.tokens.remove(token)
            if entry.tokens.isEmpty {
                entries.removeValue(forKey: key)
                sheet.prefersScrollingExpandsWhenScrolledToEdge = entry.original
            } else {
                entries[key] = entry
            }
        }
    }

    final class Controller: UIViewController {
        var onEscape: () -> Void
        private let lockToken = UUID()
        private var isActive = false
        private var escapeTriggered = false
        private weak var lockedSheet: UISheetPresentationController?

        init(onEscape: @escaping () -> Void) {
            self.onEscape = onEscape
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            let catcher = EscapeCatcherView()
            catcher.backgroundColor = .clear
            catcher.isUserInteractionEnabled = false
            catcher.isAccessibilityElement = false
            catcher.accessibilityElementsHidden = true
            catcher.onEscape = { [weak self] in self?.triggerEscape() }
            self.view = catcher
        }

        override var canBecomeFirstResponder: Bool { true }

        override var keyCommands: [UIKeyCommand]? {
            [Self.makeEscapeCommand(action: #selector(handleEscapeCommand))]
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(handleEscapeCommand) { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
                triggerEscape()
                return
            }
            super.pressesBegan(presses, with: event)
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil {
                activate()
            } else {
                deactivate()
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            escapeTriggered = false
            activate()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            deactivate()
        }

        func activate() {
            guard !escapeTriggered else { return }
            isActive = true
            acquireScrollLockIfPossible()
            claimFirstResponder()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, !self.escapeTriggered, self.parent != nil, self.view.window != nil else { return }
                self.acquireScrollLockIfPossible()
                self.claimFirstResponder()
            }
        }

        func deactivate() {
            isActive = false
            releaseScrollLock()
            if view.isFirstResponder {
                view.resignFirstResponder()
            }
            if isFirstResponder {
                resignFirstResponder()
            }
        }

        private func acquireScrollLockIfPossible() {
            guard isActive, let sheet = enclosingSheetPresentationController() else { return }
            if let existing = lockedSheet, existing !== sheet {
                SheetScrollExpansionLock.release(token: lockToken, on: existing)
            }
            lockedSheet = sheet
            SheetScrollExpansionLock.acquire(token: lockToken, on: sheet)
        }

        private func releaseScrollLock() {
            guard let sheet = lockedSheet else { return }
            lockedSheet = nil
            SheetScrollExpansionLock.release(token: lockToken, on: sheet)
        }

        private func enclosingSheetPresentationController() -> UISheetPresentationController? {
            var current: UIViewController? = self
            while let vc = current {
                if let sheet = vc.sheetPresentationController {
                    return sheet
                }
                current = vc.parent
            }
            return nil
        }

        private func claimFirstResponder() {
            guard isActive, view.window != nil else { return }
            if !view.isFirstResponder {
                _ = view.becomeFirstResponder()
            }
            if !view.isFirstResponder && !isFirstResponder {
                _ = becomeFirstResponder()
            }
        }

        @objc private func handleEscapeCommand() {
            triggerEscape()
        }

        private func triggerEscape() {
            guard !escapeTriggered else { return }
            escapeTriggered = true
            deactivate()
            onEscape()
        }

        static func makeEscapeCommand(action: Selector) -> UIKeyCommand {
            let command = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    final class EscapeCatcherView: UIView {
        var onEscape: (() -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        override var keyCommands: [UIKeyCommand]? {
            [Controller.makeEscapeCommand(action: #selector(handleEscapeCommand))]
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(handleEscapeCommand) { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
                onEscape?()
                return
            }
            super.pressesBegan(presses, with: event)
        }

        @objc private func handleEscapeCommand() {
            onEscape?()
        }
    }
}

// MARK: - Searchable pushed pickers

struct NewSessionProjectPickerView: View {
    let host: HostStore
    let catalog: Companion.Catalog
    let selectedProjectID: String
    let recency: NewSessionPickerRecency
    let onSelect: (String) -> Void

    @State private var query = ""

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var allProjects: [Companion.CatalogProject] { NewSessionPickerCatalog.projects(in: catalog) }
    private var recentProjects: [Companion.CatalogProject] {
        let ids = recency.recentIDs(computerID: host.computer.id, kind: .project, validIDs: Set(allProjects.map(\.id)))
        return NewSessionPickerCatalog.recentProjects(from: allProjects, ids: ids)
    }
    private var matches: [Companion.CatalogProject] {
        NewSessionPickerCatalog.filterProjects(allProjects, query: query, home: host.homeFolder)
    }
    private var showsRecent: Bool {
        NewSessionPickerRecency.showsRecentSection(catalogCount: allProjects.count, recentCount: recentProjects.count, query: query)
    }

    var body: some View {
        NewSessionPickerScaffold(
            title: AppLocale.string("Project"),
            computerName: host.computer.name,
            kindID: "project",
            searchPrompt: AppLocale.string("Search projects…"),
            query: $query
        ) {
            if trimmedQuery.isEmpty {
                Panel(cornerRadius: 14) {
                    PickerOptionRow(
                        title: AppLocale.string("No project"),
                        subtitle: AppLocale.string("Start outside any project"),
                        selected: selectedProjectID.isEmpty,
                        accessibilityLabel: AppLocale.string("No project, Start outside any project"),
                        identifier: "new.picker.project.none"
                    ) {
                        PickerLeadingIconBox(systemName: "minus", selected: selectedProjectID.isEmpty, muted: true)
                    } action: {
                        onSelect("")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        } content: {
            if !trimmedQuery.isEmpty {
                if matches.isEmpty {
                    PickerEmptySearchState(
                        headline: AppLocale.string("No projects match this search."),
                        detail: AppLocale.string("Try another project name or folder path."),
                        identifierPrefix: "new.picker.project"
                    ) {
                        query = ""
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            PickerSectionHeader(title: AppLocale.string("Matches"), count: matches.count)
                            projectPanel(matches, prefix: "new.picker.project.row")
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if showsRecent {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("Recent"))
                                projectPanel(recentProjects, prefix: "new.picker.project.recent")
                            }
                        }

                        if !allProjects.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("All projects"), count: allProjects.count)
                                projectPanel(allProjects, prefix: "new.picker.project.row")
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    private func projectPanel(_ projects: [Companion.CatalogProject], prefix: String) -> some View {
        Panel(cornerRadius: 14) {
            LazyVStack(spacing: 0) {
                ForEach(Array(projects.enumerated()), id: \.element.id) { index, project in
                    let selected = project.id == selectedProjectID
                    let compacted = SessionPlace.compact(project.path, home: host.homeFolder)
                    if index > 0 {
                        Divider().overlay(Palette.line).padding(.leading, 54)
                    }
                    PickerOptionRow(
                        title: project.name,
                        subtitle: compacted,
                        subtitleTruncation: .middle,
                        selected: selected,
                        accessibilityLabel: "\(project.name), \(compacted)",
                        identifier: "\(prefix).\(project.id)"
                    ) {
                        PickerLeadingIconBox(systemName: "folder", selected: selected)
                    } action: {
                        onSelect(project.id)
                    }
                }
            }
        }
    }
}

struct NewSessionRolePickerView: View {
    let host: HostStore
    let catalog: Companion.Catalog
    let selectedRoleID: String
    let recency: NewSessionPickerRecency
    let onSelect: (String) -> Void

    @State private var query = ""

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var allRoles: [Companion.CatalogRole] { NewSessionPickerCatalog.roles(in: catalog) }
    private var recentRoles: [Companion.CatalogRole] {
        let ids = recency.recentIDs(computerID: host.computer.id, kind: .role, validIDs: Set(allRoles.map(\.id)))
        return NewSessionPickerCatalog.recentRoles(from: allRoles, ids: ids)
    }
    private var matches: [Companion.CatalogRole] {
        NewSessionPickerCatalog.filterRoles(allRoles, in: catalog, query: query)
    }
    private var showsRecent: Bool {
        NewSessionPickerRecency.showsRecentSection(catalogCount: allRoles.count, recentCount: recentRoles.count, query: query)
    }

    var body: some View {
        NewSessionPickerScaffold(
            title: AppLocale.string("Role"),
            computerName: host.computer.name,
            kindID: "role",
            searchPrompt: AppLocale.string("Search roles…"),
            query: $query
        ) {
            if trimmedQuery.isEmpty {
                Panel(cornerRadius: 14) {
                    PickerOptionRow(
                        title: AppLocale.string("None"),
                        subtitle: AppLocale.string("Pick an agent and model directly"),
                        selected: selectedRoleID.isEmpty,
                        accessibilityLabel: AppLocale.string("None, Pick an agent and model directly"),
                        identifier: "new.picker.role.none"
                    ) {
                        PickerLeadingIconBox(systemName: "minus", selected: selectedRoleID.isEmpty, muted: true)
                    } action: {
                        onSelect("")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        } content: {
            if !trimmedQuery.isEmpty {
                if matches.isEmpty {
                    PickerEmptySearchState(
                        headline: AppLocale.string("No roles match this search."),
                        detail: AppLocale.string("Try another role name, @handle, or agent."),
                        identifierPrefix: "new.picker.role"
                    ) {
                        query = ""
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            PickerSectionHeader(title: AppLocale.string("Matches"), count: matches.count)
                            rolePanel(matches, prefix: "new.picker.role.row")
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if showsRecent {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("Recent"))
                                rolePanel(recentRoles, prefix: "new.picker.role.recent")
                            }
                        }

                        if !allRoles.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("All roles"), count: allRoles.count)
                                rolePanel(allRoles, prefix: "new.picker.role.row")
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    private func rolePanel(_ roles: [Companion.CatalogRole], prefix: String) -> some View {
        Panel(cornerRadius: 14) {
            LazyVStack(spacing: 0) {
                ForEach(Array(roles.enumerated()), id: \.element.id) { index, role in
                    let selected = role.id == selectedRoleID
                    let detail = NewSessionPickerCatalog.roleSubtitle(role, in: catalog)
                    if index > 0 {
                        Divider().overlay(Palette.line).padding(.leading, 54)
                    }
                    PickerOptionRow(
                        title: role.name,
                        subtitle: detail,
                        selected: selected,
                        accessibilityLabel: "\(role.name), \(detail)",
                        identifier: "\(prefix).\(role.id)"
                    ) {
                        PixelAvatar(seed: role.handle, size: 28)
                    } action: {
                        onSelect(role.id)
                    }
                }
            }
        }
    }
}

struct NewSessionFolderPickerView: View {
    let host: HostStore
    let catalog: Companion.Catalog
    let selectedProjectID: String
    let selectedFolder: String
    let onSelect: (String) -> Void
    let onBrowse: () -> Void

    @State private var query = ""

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selectedProject: Companion.CatalogProject? {
        catalog.projects.first { $0.id == selectedProjectID }
    }
    private var sections: (recent: [NewSessionPickerCatalog.FolderOption], projects: [NewSessionPickerCatalog.FolderOption]) {
        NewSessionPickerCatalog.folderSections(catalog: catalog, folderAliases: host.folderAliases)
    }
    private var matches: [NewSessionPickerCatalog.FolderOption] {
        NewSessionPickerCatalog.filterFolders(
            recent: sections.recent,
            projects: sections.projects,
            query: query,
            home: host.homeFolder
        )
    }
    private var defaultSelected: Bool {
        NewSessionPickerCatalog.isDefaultFolderSelected(
            draftFolder: selectedFolder,
            selectedProject: selectedProject,
            folderAliases: host.folderAliases
        )
    }
    private var defaultSubtitle: String {
        if let selectedProject {
            return AppLocale.string("Follows \(selectedProject.name) · \(SessionPlace.compact(selectedProject.path, home: host.homeFolder))")
        }
        return AppLocale.string("Uses \(host.computer.name)’s default folder")
    }

    var body: some View {
        NewSessionPickerScaffold(
            title: AppLocale.string("Folder"),
            computerName: host.computer.name,
            kindID: "folder",
            searchPrompt: AppLocale.string("Search folders…"),
            query: $query
        ) {
            if trimmedQuery.isEmpty {
                Panel(cornerRadius: 14) {
                    PickerOptionRow(
                        title: AppLocale.string("Default folder"),
                        subtitle: defaultSubtitle,
                        subtitleTruncation: .middle,
                        selected: defaultSelected,
                        accessibilityLabel: AppLocale.string("Default folder, \(defaultSubtitle)"),
                        identifier: "new.picker.folder.default"
                    ) {
                        PickerLeadingIconBox(systemName: "sparkles", selected: defaultSelected)
                    } action: {
                        onSelect("")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        } content: {
            if !trimmedQuery.isEmpty {
                if matches.isEmpty {
                    PickerEmptySearchState(
                        headline: AppLocale.string("No folders match this search."),
                        detail: AppLocale.string("Try another folder path or project name."),
                        identifierPrefix: "new.picker.folder"
                    ) {
                        query = ""
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            PickerSectionHeader(title: AppLocale.string("Matches"), count: matches.count)
                            folderPanel(matches, suppressProjectDefaultCheck: false)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !sections.recent.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("Recent folders"))
                                folderPanel(sections.recent, suppressProjectDefaultCheck: true)
                            }
                        }

                        if !sections.projects.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("Project folders"), count: sections.projects.count)
                                folderPanel(sections.projects, suppressProjectDefaultCheck: true)
                            }
                        }

                        if host.features.contains("folders") && host.state == .connected {
                            Panel(cornerRadius: 14) {
                                Button(action: onBrowse) {
                                    HStack(spacing: 12) {
                                        Image(systemName: "internaldrive")
                                            .uiScaledFont(16)
                                            .foregroundStyle(Palette.secondary)
                                            .frame(width: 20)
                                            .accessibilityHidden(true)
                                        Text("Browse \(host.computer.name)")
                                            .uiFont(.subbody)
                                            .foregroundStyle(Palette.text)
                                            .lineLimit(1)
                                        Spacer(minLength: 8)
                                        Text("from ~")
                                            .uiFont(.meta)
                                            .foregroundStyle(Palette.muted)
                                        Image(systemName: "chevron.right")
                                            .uiFont(.badge)
                                            .foregroundStyle(Palette.muted)
                                            .accessibilityHidden(true)
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 48)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("Browse \(host.computer.name), from ~")
                                .accessibilityIdentifier("new.picker.folder.browse")
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    private func folderPanel(_ options: [NewSessionPickerCatalog.FolderOption], suppressProjectDefaultCheck: Bool) -> some View {
        Panel(cornerRadius: 14) {
            LazyVStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    let compacted = SessionPlace.compact(option.path, home: host.homeFolder)
                    let rawMatch = NewSessionPickerCatalog.folderMatchesSelection(
                        option.path,
                        draftFolder: selectedFolder,
                        folderAliases: host.folderAliases
                    )
                    let selected = rawMatch && !(suppressProjectDefaultCheck && defaultSelected)
                    let identifier = option.projectID.map { "new.picker.folder.project.\($0)" } ?? "new.picker.folder.recent.\(compacted)"
                    let accessibilityLabel = option.projectName.map { AppLocale.string("\(compacted), project \($0)") } ?? compacted
                    if index > 0 {
                        Divider().overlay(Palette.line).padding(.leading, 54)
                    }
                    PickerOptionRow(
                        title: compacted,
                        titleTruncation: .middle,
                        trailingMeta: option.projectName,
                        selected: selected,
                        accessibilityLabel: accessibilityLabel,
                        identifier: identifier
                    ) {
                        PickerLeadingIconBox(systemName: "folder", selected: selected)
                    } action: {
                        onSelect(option.path)
                    }
                }
            }
        }
    }
}

struct NewSessionCrewPickerView: View {
    let host: HostStore
    let catalog: Companion.Catalog
    let selectedCrewID: String
    let recency: NewSessionPickerRecency
    let onSelect: (String) -> Void

    @State private var query = ""

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var allCrews: [Companion.CatalogCrew] { NewSessionPickerCatalog.crews(in: catalog) }
    private var recentCrews: [Companion.CatalogCrew] {
        let ids = recency.recentIDs(computerID: host.computer.id, kind: .crew, validIDs: Set(allCrews.map(\.id)))
        return NewSessionPickerCatalog.recentCrews(from: allCrews, ids: ids)
    }
    private var matches: [Companion.CatalogCrew] {
        NewSessionPickerCatalog.filterCrews(allCrews, query: query)
    }
    private var showsRecent: Bool {
        NewSessionPickerRecency.showsRecentSection(catalogCount: allCrews.count, recentCount: recentCrews.count, query: query)
    }

    var body: some View {
        NewSessionPickerScaffold(
            title: AppLocale.string("Crew"),
            computerName: host.computer.name,
            kindID: "crew",
            searchPrompt: AppLocale.string("Search crews…"),
            query: $query
        ) {
            if !trimmedQuery.isEmpty {
                if matches.isEmpty {
                    PickerEmptySearchState(
                        headline: AppLocale.string("No crews match this search."),
                        detail: AppLocale.string("Try another crew name or @handle."),
                        identifierPrefix: "new.picker.crew"
                    ) {
                        query = ""
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            PickerSectionHeader(title: AppLocale.string("Matches"), count: matches.count)
                            crewPanel(matches, prefix: "new.picker.crew.row")
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            } else if allCrews.isEmpty {
                Text("No crews on \(host.computer.name).")
                    .uiFont(.subbody)
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if showsRecent {
                            VStack(alignment: .leading, spacing: 6) {
                                PickerSectionHeader(title: AppLocale.string("Recent"))
                                crewPanel(recentCrews, prefix: "new.picker.crew.recent")
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            PickerSectionHeader(title: AppLocale.string("All crews"), count: allCrews.count)
                            crewPanel(allCrews, prefix: "new.picker.crew.row")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    private func crewPanel(_ crews: [Companion.CatalogCrew], prefix: String) -> some View {
        Panel(cornerRadius: 14) {
            LazyVStack(spacing: 0) {
                ForEach(Array(crews.enumerated()), id: \.element.id) { index, crew in
                    let selected = crew.id == selectedCrewID
                    let summary = NewSessionPickerCatalog.crewSlotsSummary(crew.slots)
                    if index > 0 {
                        Divider().overlay(Palette.line).padding(.leading, 54)
                    }
                    PickerOptionRow(
                        title: crew.name,
                        subtitle: summary.isEmpty ? nil : summary,
                        subtitleLineLimit: 2,
                        selected: selected,
                        accessibilityLabel: summary.isEmpty ? crew.name : "\(crew.name), \(summary)",
                        identifier: "\(prefix).\(crew.id)"
                    ) {
                        PickerLeadingIconBox(systemName: "person.2", selected: selected)
                    } action: {
                        onSelect(crew.id)
                    }
                }
            }
        }
    }
}

// MARK: - Shared picker components

private struct NewSessionPickerScaffold<Pinned: View, Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let computerName: String
    let kindID: String
    let searchPrompt: String
    @Binding var query: String
    @ViewBuilder let pinned: Pinned
    @ViewBuilder let content: Content

    init(
        title: String,
        computerName: String,
        kindID: String,
        searchPrompt: String,
        query: Binding<String>,
        @ViewBuilder pinned: () -> Pinned = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.computerName = computerName
        self.kindID = kindID
        self.searchPrompt = searchPrompt
        _query = query
        self.pinned = pinned()
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            PickerSearchField(
                prompt: searchPrompt,
                text: $query,
                identifierPrefix: "new.picker.\(kindID)"
            )
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)

            pinned

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.background)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .navigationBarAppearanceSync()
        .background { PickerSwipeBackEnabler().frame(width: 0, height: 0) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .uiScaledFont(15, weight: .semibold, relativeTo: .body)
                            .accessibilityHidden(true)
                        Text("Back")
                            .uiFont(.body)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Palette.accent)
                    .uiTextCappedAtLarge()
                }
                .tint(Palette.accent)
                .accessibilityLabel("Back")
                .accessibilityIdentifier("new.picker.\(kindID).back")
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text(title)
                        .uiFont(.subbody, weight: .semibold)
                        .accessibilityIdentifier("new.picker.\(kindID).heading")
                    Text("on \(computerName)")
                        .uiFont(.badge)
                        .foregroundStyle(Palette.muted)
                }
                .uiTextCappedAtLarge()
            }
        }
    }
}

// Sheet pickers hide the system back button to draw the accent "‹ Back" label; attach a per-sheet pop delegate
// without touching SwipeBackDelegate.shared, which belongs to the underlying session/mission NavigationStack.
private struct PickerSwipeBackEnabler: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.attach() }

    final class Probe: UIView {
        private let popDelegate = SwipeBackDelegate()
        private let edgeBackCoordinator = EdgeBackPanCoordinator()
        private weak var attachedNavigation: UINavigationController?
        private weak var previousPopDelegate: (any UIGestureRecognizerDelegate)?
        private weak var attachedHostView: UIView?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview == nil { detach() } else { attach() }
        }
        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil { detach() }
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }

        func attach() {
            guard window != nil else { detach(); return }
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let hostController = next as? UIViewController,
                   let navigation = hostController.navigationController,
                   navigation.viewControllers.contains(hostController) {
                    if attachedNavigation !== navigation {
                        detachNavigation()
                        attachedNavigation = navigation
                        previousPopDelegate = navigation.interactivePopGestureRecognizer?.delegate
                    }
                    popDelegate.attach(to: navigation)
                    attachEdgeBack(to: hostController, navigation: navigation)
                    return
                }
                responder = next
            }
        }

        private func attachEdgeBack(to hostController: UIViewController, navigation: UINavigationController) {
            guard let hostView = hostController.view else { return }
            edgeBackCoordinator.navigation = navigation
            edgeBackCoordinator.hostController = hostController
            if attachedHostView !== hostView {
                attachedHostView?.removeGestureRecognizer(edgeBackCoordinator.recognizer)
                hostView.addGestureRecognizer(edgeBackCoordinator.recognizer)
                attachedHostView = hostView
            }
        }

        private func detachNavigation() {
            if let pop = attachedNavigation?.interactivePopGestureRecognizer, pop.delegate === popDelegate {
                pop.delegate = previousPopDelegate
            }
            popDelegate.navigation = nil
            attachedNavigation = nil
            previousPopDelegate = nil
        }

        private func detach() {
            attachedHostView?.removeGestureRecognizer(edgeBackCoordinator.recognizer)
            attachedHostView = nil
            edgeBackCoordinator.navigation = nil
            edgeBackCoordinator.hostController = nil
            detachNavigation()
        }
    }
}

private struct PickerSearchField: View {
    let prompt: String
    @Binding var text: String
    let identifierPrefix: String
    @FocusState private var focused: Bool
    @UIScaledMetric(relativeTo: .subheadline) private var minHeight: CGFloat = 42

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .uiScaledFont(15, weight: .medium, relativeTo: .subheadline)
                .foregroundStyle(focused ? Palette.secondary : Palette.muted)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .uiFont(.subbody)
                .foregroundStyle(Palette.text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .focused($focused)
                .accessibilityIdentifier("\(identifierPrefix).search")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .uiScaledFont(15, relativeTo: .subheadline)
                        .foregroundStyle(Palette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("\(identifierPrefix).clearSearch")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: minHeight)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Palette.accent, lineWidth: 1.2)
            }
        }
    }
}

private struct PickerSectionHeader: View {
    let title: String
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title.uppercased())
                .foregroundStyle(Palette.muted)
            Spacer(minLength: 8)
            if let count {
                Text(verbatim: "\(count)")
                    .foregroundStyle(Palette.muted)
            }
        }
        .uiFont(.badge, weight: .semibold)
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }
}

private struct PickerLeadingIconBox: View {
    let systemName: String
    let selected: Bool
    var muted = false

    var body: some View {
        Image(systemName: systemName)
            .uiScaledFont(15, weight: .medium, relativeTo: .subheadline)
            .foregroundStyle(selected ? Palette.accent : muted ? Palette.muted : Palette.secondary)
            .frame(width: 28, height: 28)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct PickerOptionRow<Leading: View>: View {
    let title: String
    var subtitle: String? = nil
    var titleTruncation: Text.TruncationMode = .tail
    var subtitleTruncation: Text.TruncationMode = .tail
    var subtitleLineLimit: Int = 1
    var trailingMeta: String? = nil
    let selected: Bool
    let accessibilityLabel: String
    let identifier: String
    @ViewBuilder let leading: Leading
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                leading
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .uiFont(.subbody, weight: selected ? .semibold : .medium)
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .truncationMode(titleTruncation)
                    if let subtitle {
                        Text(subtitle)
                            .uiFont(.meta)
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(subtitleLineLimit)
                            .truncationMode(subtitleTruncation)
                            .fixedSize(horizontal: false, vertical: subtitleLineLimit > 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let trailingMeta {
                    Text(trailingMeta)
                        .uiFont(.meta)
                        .foregroundStyle(Palette.muted)
                        .lineLimit(1)
                }
                if selected {
                    Image(systemName: "checkmark")
                        .uiScaledFont(15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(Palette.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(selected ? AppLocale.string("Selected") : "")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier(identifier)
    }
}

private struct PickerEmptySearchState: View {
    let headline: String
    let detail: String
    let identifierPrefix: String
    let onClear: () -> Void
    @UIScaledMetric(relativeTo: .body) private var iconCircleSize: CGFloat = 44

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .uiScaledFont(19, weight: .medium, relativeTo: .body)
                .foregroundStyle(Palette.muted)
                .frame(width: iconCircleSize, height: iconCircleSize)
                .background(Palette.panel, in: Circle())
                .accessibilityHidden(true)
            Text(headline)
                .uiFont(.subbody, weight: .semibold)
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
            Text(detail)
                .uiFont(.meta)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
            Button(action: onClear) {
                Text("Clear search")
                    .uiFont(.meta, weight: .semibold)
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Palette.panel, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            .accessibilityIdentifier("\(identifierPrefix).emptyClear")
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifierPrefix).empty")
    }
}
