import SwiftUI
import UIKit

struct TeamListView: View {
    let host: HostStore
    let mode: SidebarViewMode
    @Binding var query: String
    var dismissFocus: Bool = false
    var onFilterFocusChange: (Bool) -> Void = { _ in }
    let open: (AppDestination) -> Void

    @FocusState private var filterFocused: Bool
    @UIScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 38
    @UIScaledMetric(relativeTo: .body) private var rowMinHeight: CGFloat = 64

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hostID: HostID { HostID(rawValue: host.computer.id) }
    private var isCrews: Bool { mode == .crews }
    private var hasItems: Bool {
        guard let catalog = host.catalog else { return false }
        return isCrews
            ? !NewSessionPickerCatalog.crews(in: catalog).isEmpty
            : !NewSessionPickerCatalog.roles(in: catalog).isEmpty
    }

    var body: some View {
        VStack(spacing: 8) {
            if hasItems {
                filterBar
                    .padding(.horizontal, 16)
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: "\(host.computer.id)/\(mode.rawValue)") {
            host.refreshCatalogIfNeeded()
        }
        .onChange(of: mode) { _, _ in
            filterFocused = false
        }
        .onChange(of: dismissFocus) { _, dismiss in
            if dismiss { filterFocused = false }
        }
        .onChange(of: filterFocused) { _, focused in
            onFilterFocusChange(focused)
        }
        .onDisappear {
            onFilterFocusChange(false)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .uiScaledFont(14, weight: .medium, relativeTo: .subheadline)
                .foregroundStyle(filterFocused ? Palette.accent : Palette.muted)
                .accessibilityHidden(true)
            TextField(isCrews ? AppLocale.string("Filter crews…") : AppLocale.string("Filter roles…"), text: $query)
                .uiFont(.subbody)
                .foregroundStyle(Palette.text)
                .focused($filterFocused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("team.filter")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .uiScaledFont(16, weight: .medium)
                        .foregroundStyle(Palette.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
                .accessibilityIdentifier("team.filter.clear")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(filterFocused ? Palette.accent : Palette.line, lineWidth: 1)
        )
    }

    @ViewBuilder private var content: some View {
        if let catalog = host.catalog {
            if isCrews {
                crewsContent(catalog)
            } else {
                rolesContent(catalog)
            }
        } else if host.isLoadingCatalog {
            VStack {
                ProgressView(isCrews ? AppLocale.string("Loading crews…") : AppLocale.string("Loading roles…"))
                    .padding(.top, 40)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("team.loading")
        } else if let catalogError = host.catalogError {
            VStack(spacing: 12) {
                Panel(cornerRadius: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(isCrews ? AppLocale.string("Couldn’t load crews") : AppLocale.string("Couldn’t load roles"))
                            .uiFont(.subbody, weight: .semibold)
                            .foregroundStyle(Palette.text)
                        Text(catalogError)
                            .uiFont(.meta)
                            .foregroundStyle(Palette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Try again") { host.refreshCatalogIfNeeded() }
                            .uiFont(.meta, weight: .semibold)
                            .foregroundStyle(Palette.accent)
                            .disabled(host.state != .connected)
                            .accessibilityIdentifier("team.retry")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .padding(.horizontal, 16)
                .padding(.top, 20)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("team.error")
        } else if host.state == .connected && host.features.contains("catalog") {
            VStack {
                ProgressView(isCrews ? AppLocale.string("Loading crews…") : AppLocale.string("Loading roles…"))
                    .padding(.top, 40)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("team.loading")
        } else if host.state != .connected {
            VStack(spacing: 8) {
                Text(isCrews
                    ? AppLocale.string("Connect to \(host.computer.name) to load crews.")
                    : AppLocale.string("Connect to \(host.computer.name) to load roles."))
                    .uiFont(.subbody)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 40)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("team.offlineEmpty")
        } else {
            emptyState
        }
    }

    @ViewBuilder private func crewsContent(_ catalog: Companion.Catalog) -> some View {
        let all = NewSessionPickerCatalog.crews(in: catalog)
        if all.isEmpty {
            emptyState
        } else {
            let matches = NewSessionPickerCatalog.filterCrews(all, query: query)
            if matches.isEmpty {
                zeroMatchState
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { crew in
                            crewRow(crew)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { _ = try? await host.loadCatalog() }
                .opacity(host.state == .connected ? 1 : 0.45)
            }
        }
    }

    @ViewBuilder private func rolesContent(_ catalog: Companion.Catalog) -> some View {
        let all = NewSessionPickerCatalog.roles(in: catalog)
        if all.isEmpty {
            emptyState
        } else {
            let matches = NewSessionPickerCatalog.filterRoles(all, in: catalog, query: query)
            if matches.isEmpty {
                zeroMatchState
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { role in
                            roleRow(role, in: catalog)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { _ = try? await host.loadCatalog() }
                .opacity(host.state == .connected ? 1 : 0.45)
            }
        }
    }

    private func crewRow(_ crew: Companion.CatalogCrew) -> some View {
        let canOpen = host.canReadCrew
        let handles = TeamCatalog.crewHandlesSummary(crew.slots)
        let rowBody = HStack(spacing: 12) {
            CrewPicture(handles: crew.slots.map(\.handle), size: avatarSize)
            VStack(alignment: .leading, spacing: 3) {
                Text(crew.name)
                    .uiFont(.callout, weight: .semibold)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(handles)
                    .uiFont(.badge, design: .monospaced)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if canOpen {
                Image(systemName: "chevron.right")
                    .uiScaledFont(13, weight: .semibold, relativeTo: .caption)
                    .foregroundStyle(Palette.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: rowMinHeight)
        .contentShape(Rectangle())

        let label = "\(crew.name), \(handles)"
        return Group {
            if canOpen {
                Button {
                    filterFocused = false
                    open(.crew(CrewID(host: hostID, local: crew.id)))
                } label: {
                    rowBody
                }
                .buttonStyle(.plain)
            } else {
                rowBody
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityIdentifier("team.crew.\(host.computer.id).\(crew.id)")
    }

    private func roleRow(_ role: Companion.CatalogRole, in catalog: Companion.Catalog) -> some View {
        let canOpen = host.canReadRole
        let subtitle = TeamCatalog.roleListSubtitle(role, in: catalog)
        let rowBody = HStack(spacing: 12) {
            PixelAvatar(seed: TeamCatalog.cleanHandle(role.handle), size: avatarSize)
            VStack(alignment: .leading, spacing: 3) {
                Text(role.name)
                    .uiFont(.callout, weight: .semibold)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .uiFont(.meta)
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            if canOpen {
                Image(systemName: "chevron.right")
                    .uiScaledFont(13, weight: .semibold, relativeTo: .caption)
                    .foregroundStyle(Palette.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: rowMinHeight)
        .contentShape(Rectangle())

        let label = subtitle.isEmpty ? role.name : "\(role.name), \(subtitle)"
        return Group {
            if canOpen {
                Button {
                    filterFocused = false
                    open(.role(RoleID(host: hostID, local: role.id), backLabel: AppLocale.string("Roles")))
                } label: {
                    rowBody
                }
                .buttonStyle(.plain)
            } else {
                rowBody
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityIdentifier("team.role.\(host.computer.id).\(role.id)")
    }

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: isCrews ? "person.2" : "person")
                    .uiScaledFont(28, weight: .medium, relativeTo: .title2)
                    .foregroundStyle(Palette.muted)
                    .accessibilityHidden(true)
                Text(isCrews ? AppLocale.string("No crews on \(host.computer.name)") : AppLocale.string("No roles on \(host.computer.name)"))
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(.center)
                Text(isCrews
                    ? AppLocale.string("Create crews in Runner on desktop to browse or start missions here.")
                    : AppLocale.string("Create roles in Runner on desktop to browse or start chats here."))
                    .uiFont(.meta)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .frame(maxWidth: .infinity)
        }
        .refreshable { _ = try? await host.loadCatalog() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("team.empty")
    }

    private var zeroMatchState: some View {
        VStack(spacing: 12) {
            Text(isCrews ? AppLocale.string("No crews match \"\(trimmedQuery)\"") : AppLocale.string("No roles match \"\(trimmedQuery)\""))
                .uiFont(.subbody, weight: .medium)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
            Button {
                query = ""
            } label: {
                Text("Clear search")
                    .uiFont(.meta, weight: .semibold)
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Palette.accentTint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("team.clearSearch")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("team.zeroMatch")
    }
}

struct TeamBackPill: View {
    let label: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .uiScaledFont(15, weight: .semibold, relativeTo: .subheadline)
                Text(label)
                    .uiFont(.subbody, weight: .medium)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(Palette.text)
            .padding(.leading, 10)
            .padding(.trailing, 14)
            .frame(minHeight: 38)
            .glass(in: Capsule())
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .uiTextCappedAtLarge()
        .accessibilityLabel("Back to \(label)")
        .accessibilityIdentifier(identifier)
    }
}

private struct TeamSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing

    init(title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title.uppercased())
                .uiFont(.badge, weight: .semibold)
                .foregroundStyle(Palette.muted)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 4)
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
    }
}

private struct TeamCopyButton: View {
    let copied: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                Text(copied ? AppLocale.string("Copied") : AppLocale.string("Copy"))
                    .uiFont(.badge, weight: .semibold)
            }
            .foregroundStyle(Palette.accent)
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? AppLocale.string("Copied system prompt") : AppLocale.string("Copy system prompt"))
        .accessibilityIdentifier(identifier)
    }
}

private struct TeamConfigRow<ValueAccessory: View>: View {
    let title: String
    let value: String
    var isOverridden = false
    var mutedValue = false
    @ViewBuilder let accessory: ValueAccessory
    @UIScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 46

    init(
        title: String,
        value: String,
        isOverridden: Bool = false,
        mutedValue: Bool = false,
        @ViewBuilder accessory: () -> ValueAccessory = { EmptyView() }
    ) {
        self.title = title
        self.value = value
        self.isOverridden = isOverridden
        self.mutedValue = mutedValue
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .uiFont(.subbody)
                .foregroundStyle(Palette.secondary)
            if isOverridden {
                Text("Override")
                    .uiScaledFont(10.5, weight: .semibold, relativeTo: .caption2)
                    .foregroundStyle(Palette.info)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Palette.info.opacity(0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .fixedSize()
            }
            Spacer(minLength: 8)
            accessory
            Text(value)
                .uiFont(.subbody, weight: isOverridden ? .semibold : .medium)
                .foregroundStyle(mutedValue ? Palette.secondary : Palette.text)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: minHeight)
        .accessibilityElement(children: .combine)
    }
}

struct CrewDetailView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: CrewID
    let open: (AppDestination) -> Void

    @State private var detail: Companion.CrewDetail?
    @State private var loading = true
    @State private var error: String?
    @State private var notFound = false
    @State private var showingStartMission = false
    @State private var startNavigation = SessionStartNavigation()
    @State private var localGrid: TerminalGrid?

    private var host: HostStore? { store.computer(id.host) }
    private var catalogCrew: Companion.CatalogCrew? { host?.catalog?.crews.first { $0.id == id.local } }
    private var effectiveGrid: TerminalGrid { localGrid ?? store.lastTerminalGrid ?? TerminalGrid(columns: 80, rows: 24) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TeamBackPill(label: AppLocale.string("Crews"), identifier: "crew.back") { dismiss() }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 6)

            if let host {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        DemoNotice(offline: host.state != .connected, reconnecting: host.isReconnecting, state: host.state)

                        if let title = detail?.name ?? catalogCrew?.name {
                            identityHeader(
                                name: title,
                                handles: detail?.slots.map(\.handle) ?? catalogCrew?.slots.map(\.handle) ?? [],
                                slotCount: detail?.slots.count ?? catalogCrew?.slots.count ?? 0,
                                hostName: host.computer.name
                            )

                            let canStart = host.state == .connected
                                && NewSessionKind.mission.isSupported(by: host.features)
                                && !notFound
                            Button {
                                startNavigation.sheetPresented = true
                                showingStartMission = true
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "flag")
                                        .uiScaledFont(15, weight: .semibold, relativeTo: .body)
                                    Text("Start mission")
                                }
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(!canStart)
                            .opacity(canStart ? 1 : 0.45)
                            .accessibilityIdentifier("crew.startMission")
                        }

                        if loading && detail == nil {
                            ProgressView("Loading crew…")
                                .frame(maxWidth: .infinity)
                                .padding(.top, 24)
                                .accessibilityIdentifier("crew.loading")
                        } else if let error, detail == nil {
                            errorCard(error, retryable: !notFound)
                        }

                        if let detail {
                            if let conventions = TeamCatalog.nonEmpty(detail.conventions) {
                                VStack(alignment: .leading, spacing: 8) {
                                    TeamSectionHeader(title: AppLocale.string("CONVENTIONS"))
                                    Panel(cornerRadius: 20) {
                                        Text(conventions)
                                            .uiFont(.subbody)
                                            .foregroundStyle(Palette.text)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(16)
                                    }
                                    .accessibilityIdentifier("crew.conventions")
                                }
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                TeamSectionHeader(title: AppLocale.string("SLOTS · \(detail.slots.count)"))
                                if detail.slots.isEmpty {
                                    Panel(cornerRadius: 20) {
                                        Text("No slots configured.")
                                            .uiFont(.subbody)
                                            .foregroundStyle(Palette.secondary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(16)
                                    }
                                } else {
                                    Panel(cornerRadius: 20) {
                                        ForEach(Array(detail.slots.enumerated()), id: \.element.id) { index, slot in
                                            if index > 0 {
                                                Palette.line.frame(height: 1)
                                            }
                                            slotRow(slot, crew: detail, host: host)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
                .sheet(isPresented: $showingStartMission, onDismiss: { [startNavigation] in startNavigation.sheetPresented = false }) {
                    NewSessionSheet(
                        host: host,
                        kind: .mission,
                        project: nil,
                        initialCrew: id.local,
                        grid: effectiveGrid,
                        recency: store.pickerRecency
                    ) { [startNavigation] destination in
                        startNavigation.pending = destination
                    }
                    .runnerSheetAppearance(store)
                }
            } else {
                ContentUnavailableView("Computer unavailable", systemImage: "desktopcomputer")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.background.ignoresSafeArea())
        .background {
            GeometryReader { geometry in
                GhosttyGridProbe(size: geometry.size, style: TerminalMetricsStyle(preferences: store.preferences)) {
                    localGrid = $0
                    store.lastTerminalGrid = $0
                }
                .frame(width: 1, height: 1).opacity(0).accessibilityHidden(true)
            }
        }
        .background { SwipeBackEnabler().frame(width: 0, height: 0) }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: "\(id.host.rawValue)/\(id.local)") { await load() }
        .onChange(of: host?.canReadCrew) { _, canRead in
            if canRead == true, detail == nil, !loading, !notFound {
                Task { await load() }
            }
        }
        .onChange(of: startNavigation.ready(in: store)) { _, destination in
            if destination != nil, let ready = startNavigation.takeReady(in: store) {
                open(ready)
            }
        }
    }

    private func identityHeader(name: String, handles: [String], slotCount: Int, hostName: String) -> some View {
        HStack(spacing: 14) {
            CrewPicture(handles: handles, size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .uiFont(.title2, weight: .bold)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(AppLocale.string("\(slotCount) slots")) · \(hostName)")
                    .uiFont(.meta)
                    .foregroundStyle(Palette.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("crew.header")
    }

    private func slotRow(_ slot: Companion.CrewSlotDetail, crew: Companion.CrewDetail, host: HostStore) -> some View {
        let baseRole = host.catalog?.roles.first { $0.id == slot.role }
        let handle = TeamCatalog.cleanHandle(slot.handle)
        let roleSummary = TeamCatalog.slotRoleSummary(slot, baseRole: baseRole, in: host.catalog)
        let overrideSummary = TeamCatalog.slotOverrideSummary(slot, baseRole: baseRole, in: host.catalog)
        return Button {
            open(.slot(SlotDestination(host: id.host, crewID: crew.id, crewName: crew.name, slot: slot)))
        } label: {
            HStack(spacing: 12) {
                PixelAvatar(seed: handle, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(handle)
                            .uiFont(.subbody, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                        if slot.lead {
                            Text("LEAD")
                                .uiScaledFont(10, weight: .bold, design: .monospaced, relativeTo: .caption2)
                                .foregroundStyle(Palette.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Palette.accentTint, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    Text(roleSummary)
                        .uiFont(.meta)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let overrideSummary {
                        HStack(spacing: 6) {
                            Text("Override")
                                .uiScaledFont(11, weight: .semibold, relativeTo: .caption2)
                                .foregroundStyle(Palette.info)
                            Text(overrideSummary)
                                .uiScaledFont(11, weight: .regular, design: .monospaced, relativeTo: .caption2)
                                .foregroundStyle(Palette.text)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .uiScaledFont(13, weight: .semibold, relativeTo: .caption)
                    .foregroundStyle(Palette.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("crew.slot.\(slot.id)")
    }

    private func errorCard(_ message: String, retryable: Bool) -> some View {
        Panel(cornerRadius: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text(notFound ? AppLocale.string("Crew not found") : AppLocale.string("Couldn’t load crew"))
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.text)
                Text(message)
                    .uiFont(.meta)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if retryable {
                    Button("Try again") { Task { await load() } }
                        .uiFont(.meta, weight: .semibold)
                        .foregroundStyle(Palette.accent)
                        .accessibilityIdentifier("crew.retry")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .accessibilityIdentifier("crew.error")
    }

    private func load() async {
        guard let host else { return }
        host.refreshCatalogIfNeeded()
        loading = true
        error = nil
        notFound = false
        defer { loading = false }
        do {
            let loaded = try await host.loadCrew(id.local)
            detail = loaded
            let missingRole = loaded.slots.contains { slot in
                host.catalog?.roles.contains(where: { $0.id == slot.role }) != true
            }
            if missingRole, host.state == .connected, host.features.contains("catalog") {
                _ = try? await host.loadCatalog()
            }
        } catch is CancellationError {
            return
        } catch let failure as ServiceFailure {
            notFound = failure.code == "notFound"
            error = failure.message
        } catch {
            self.error = error.localizedDescription
        }
    }
}

@MainActor
@Observable
final class SlotBaseRoleLoader {
    private(set) var role: Companion.RoleDetail?
    private(set) var loading = false
    private(set) var error: String?
    private(set) var notFound = false
    private var activeScope: String?

    func canOpenRole(on host: HostStore) -> Bool {
        host.canReadRole && !notFound
    }

    func load(host: HostStore?, roleID: String, force: Bool = false) async {
        guard let host else { return }
        let scope = "\(host.computer.id)/\(roleID)"
        if activeScope != scope {
            activeScope = scope
            role = nil
            error = nil
            notFound = false
        }
        host.refreshCatalogIfNeeded()
        guard host.canReadRole else { return }
        if !force, role != nil || notFound || loading { return }
        loading = true
        error = nil
        notFound = false
        defer { loading = false }
        do {
            let loaded = try await host.loadRole(roleID)
            guard activeScope == scope else { return }
            role = loaded
        } catch is CancellationError {
            return
        } catch let failure as ServiceFailure {
            guard activeScope == scope else { return }
            if failure.code == "notFound" {
                role = nil
                notFound = true
                error = failure.message
            } else {
                error = failure.message
            }
        } catch {
            guard activeScope == scope else { return }
            self.error = error.localizedDescription
        }
    }
}

struct SlotDetailView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let destination: SlotDestination
    let open: (AppDestination) -> Void

    @State private var roleLoader = SlotBaseRoleLoader()
    @State private var copiedPrompt = false
    @State private var copyResetTask: Task<Void, Never>?

    private var host: HostStore? { store.computer(destination.host) }
    private var slot: Companion.CrewSlotDetail { destination.slot }
    private var catalogRole: Companion.CatalogRole? { host?.catalog?.roles.first { $0.id == slot.role } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TeamBackPill(label: destination.crewName, identifier: "slot.back") { dismiss() }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 6)

            if let host {
                let handle = TeamCatalog.cleanHandle(slot.handle)
                let config = EffectiveSlotConfiguration.resolve(
                    slot: slot,
                    baseRole: roleLoader.role,
                    catalogRole: roleLoader.notFound ? nil : catalogRole,
                    catalog: host.catalog
                )
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        DemoNotice(offline: host.state != .connected, reconnecting: host.isReconnecting, state: host.state)

                        HStack(spacing: 14) {
                            PixelAvatar(seed: handle, size: 56)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(handle)
                                        .uiScaledFont(21, weight: .bold, design: .monospaced, relativeTo: .title2)
                                        .foregroundStyle(Palette.text)
                                        .lineLimit(1)
                                    if slot.lead {
                                        Text("LEAD")
                                            .uiScaledFont(10.5, weight: .bold, design: .monospaced, relativeTo: .caption2)
                                            .foregroundStyle(Palette.accent)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Palette.accentTint, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    } else {
                                        Text("Slot")
                                            .uiScaledFont(11, weight: .semibold, relativeTo: .caption2)
                                            .foregroundStyle(Palette.secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    }
                                }
                                Text("In \(destination.crewName) · \(host.computer.name)")
                                    .uiFont(.meta)
                                    .foregroundStyle(Palette.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("slot.header")

                        VStack(alignment: .leading, spacing: 8) {
                            TeamSectionHeader(title: AppLocale.string("BASE ROLE"))
                            baseRoleCard(host: host, slotHandle: handle)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            TeamSectionHeader(title: AppLocale.string("EFFECTIVE CONFIGURATION"))
                            Panel(cornerRadius: 20) {
                                TeamConfigRow(
                                    title: AppLocale.string("Runtime"),
                                    value: config.runtimeField.value,
                                    isOverridden: config.runtimeField.isOverridden,
                                    mutedValue: !config.runtimeField.isOverridden
                                ) {
                                    RuntimeMark(runtime: config.runtime, size: 18)
                                }
                                Palette.line.frame(height: 1)
                                TeamConfigRow(
                                    title: AppLocale.string("Model"),
                                    value: config.modelField.value,
                                    isOverridden: config.modelField.isOverridden,
                                    mutedValue: !config.modelField.isOverridden
                                )
                                Palette.line.frame(height: 1)
                                TeamConfigRow(
                                    title: AppLocale.string("Effort"),
                                    value: config.effortField.value,
                                    isOverridden: config.effortField.isOverridden,
                                    mutedValue: !config.effortField.isOverridden
                                )
                                if let speedField = config.speedField {
                                    Palette.line.frame(height: 1)
                                    TeamConfigRow(
                                        title: AppLocale.string("Speed"),
                                        value: speedField.value,
                                        isOverridden: speedField.isOverridden,
                                        mutedValue: !speedField.isOverridden
                                    )
                                }
                                if let permissionField = config.permissionModeField {
                                    Palette.line.frame(height: 1)
                                    TeamConfigRow(
                                        title: AppLocale.string("Permission mode"),
                                        value: permissionField.value,
                                        isOverridden: permissionField.isOverridden,
                                        mutedValue: !permissionField.isOverridden
                                    )
                                }
                            }
                            .accessibilityIdentifier("slot.effectiveConfig")
                        }

                        if roleLoader.loading && roleLoader.role == nil {
                            ProgressView("Loading base role…")
                                .frame(maxWidth: .infinity)
                                .padding(.top, 8)
                        } else if let roleError = roleLoader.error, roleLoader.role == nil, !roleLoader.notFound {
                            HStack(spacing: 8) {
                                Text(roleError)
                                    .uiFont(.badge)
                                    .foregroundStyle(Palette.warning)
                                Spacer(minLength: 4)
                                Button("Retry") { Task { await roleLoader.load(host: host, roleID: slot.role, force: true) } }
                                    .uiFont(.badge, weight: .semibold)
                                    .foregroundStyle(Palette.accent)
                            }
                            .padding(.horizontal, 4)
                        }

                        if let prompt = TeamCatalog.meaningfulPrompt(roleLoader.role?.systemPrompt) {
                            VStack(alignment: .leading, spacing: 8) {
                                TeamSectionHeader(title: AppLocale.string("SYSTEM PROMPT · FROM ROLE")) {
                                    TeamCopyButton(copied: copiedPrompt, identifier: "slot.copyPrompt") {
                                        copyPrompt(prompt)
                                    }
                                }
                                Panel(cornerRadius: 20) {
                                    Text(prompt)
                                        .uiFont(.subbody)
                                        .foregroundStyle(Palette.text)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(16)
                                }
                                .accessibilityIdentifier("slot.systemPrompt")
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            } else {
                ContentUnavailableView("Computer unavailable", systemImage: "desktopcomputer")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.background.ignoresSafeArea())
        .background { SwipeBackEnabler().frame(width: 0, height: 0) }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: "\(destination.host.rawValue)/\(destination.slot.role)/\(host?.canReadRole == true)") {
            await roleLoader.load(host: host, roleID: destination.slot.role)
        }
        .onDisappear { copyResetTask?.cancel(); copyResetTask = nil }
    }

    private func baseRoleCard(host: HostStore, slotHandle: String) -> some View {
        let roleName = roleLoader.role?.name ?? catalogRole?.name ?? slot.role
        let roleHandle = TeamCatalog.cleanHandle(roleLoader.role?.handle ?? catalogRole?.handle ?? slot.role)
        let subtitle = roleLoader.notFound
            ? (roleLoader.error ?? AppLocale.string("Role not found on \(host.computer.name)"))
            : TeamCatalog.baseRoleSubtitle(role: roleLoader.role, catalogRole: catalogRole, in: host.catalog)
        let canPushRole = roleLoader.canOpenRole(on: host)

        let cardBody = Panel(cornerRadius: 20) {
            HStack(spacing: 12) {
                PixelAvatar(seed: roleHandle, size: 36)
                    .opacity(roleLoader.notFound ? 0.45 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(roleName)
                        .uiFont(.callout, weight: .semibold)
                        .foregroundStyle(roleLoader.notFound ? Palette.secondary : Palette.text)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .uiFont(.meta)
                            .foregroundStyle(roleLoader.notFound ? Palette.warning : Palette.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                if canPushRole {
                    Image(systemName: "chevron.right")
                        .uiScaledFont(13, weight: .semibold, relativeTo: .caption)
                        .foregroundStyle(Palette.muted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }

        return Group {
            if canPushRole {
                Button {
                    open(.role(RoleID(host: destination.host, local: slot.role), backLabel: slotHandle))
                } label: {
                    cardBody
                }
                .buttonStyle(.plain)
            } else {
                cardBody
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("slot.baseRole")
    }

    private func copyPrompt(_ prompt: String) {
        UIPasteboard.general.string = prompt
        copiedPrompt = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            copiedPrompt = false
        }
    }
}

struct RoleDetailView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: RoleID
    let backLabel: String
    let open: (AppDestination) -> Void

    @State private var detail: Companion.RoleDetail?
    @State private var loading = true
    @State private var error: String?
    @State private var notFound = false
    @State private var showingStartChat = false
    @State private var startNavigation = SessionStartNavigation()
    @State private var localGrid: TerminalGrid?
    @State private var copiedPrompt = false
    @State private var copyResetTask: Task<Void, Never>?

    private var host: HostStore? { store.computer(id.host) }
    private var catalogRole: Companion.CatalogRole? { host?.catalog?.roles.first { $0.id == id.local } }
    private var effectiveGrid: TerminalGrid { localGrid ?? store.lastTerminalGrid ?? TerminalGrid(columns: 80, rows: 24) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TeamBackPill(label: backLabel, identifier: "role.back") { dismiss() }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 6)

            if let host {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        DemoNotice(offline: host.state != .connected, reconnecting: host.isReconnecting, state: host.state)

                        if let name = detail?.name ?? catalogRole?.name,
                           let rawHandle = detail?.handle ?? catalogRole?.handle {
                            let handle = TeamCatalog.cleanHandle(rawHandle)
                            HStack(spacing: 14) {
                                PixelAvatar(seed: handle, size: 56)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(name)
                                        .uiFont(.title2, weight: .bold)
                                        .foregroundStyle(Palette.text)
                                        .fixedSize(horizontal: false, vertical: true)
                                    HStack(spacing: 8) {
                                        Text(verbatim: "@\(handle)")
                                            .uiFont(.badge, weight: .semibold, design: .monospaced)
                                            .foregroundStyle(Palette.text)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        Text(host.computer.name)
                                            .uiFont(.meta)
                                            .foregroundStyle(Palette.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 4)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("role.header")

                            let canStart = host.state == .connected
                                && NewSessionKind.chat.isSupported(by: host.features)
                                && !notFound
                            Button {
                                startNavigation.sheetPresented = true
                                showingStartChat = true
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "square.and.pencil")
                                        .uiScaledFont(15, weight: .semibold, relativeTo: .body)
                                    Text("Start chat")
                                }
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(!canStart)
                            .opacity(canStart ? 1 : 0.45)
                            .accessibilityIdentifier("role.startChat")
                        }

                        if loading && detail == nil {
                            ProgressView("Loading role…")
                                .frame(maxWidth: .infinity)
                                .padding(.top, 24)
                                .accessibilityIdentifier("role.loading")
                        } else if let error, detail == nil {
                            errorCard(error, retryable: !notFound)
                        }

                        if let detail {
                            configurationSection(detail, host: host)
                            executionSection(detail, host: host)
                            if let prompt = TeamCatalog.meaningfulPrompt(detail.systemPrompt) {
                                VStack(alignment: .leading, spacing: 8) {
                                    TeamSectionHeader(title: AppLocale.string("SYSTEM PROMPT")) {
                                        TeamCopyButton(copied: copiedPrompt, identifier: "role.copyPrompt") {
                                            copyPrompt(prompt)
                                        }
                                    }
                                    Panel(cornerRadius: 20) {
                                        Text(prompt)
                                            .uiFont(.subbody)
                                            .foregroundStyle(Palette.text)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(16)
                                    }
                                    .accessibilityIdentifier("role.systemPrompt")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
                .sheet(isPresented: $showingStartChat, onDismiss: { [startNavigation] in startNavigation.sheetPresented = false }) {
                    NewSessionSheet(
                        host: host,
                        kind: .chat,
                        project: nil,
                        initialRole: id.local,
                        grid: effectiveGrid,
                        recency: store.pickerRecency
                    ) { [startNavigation] destination in
                        startNavigation.pending = destination
                    }
                    .runnerSheetAppearance(store)
                }
            } else {
                ContentUnavailableView("Computer unavailable", systemImage: "desktopcomputer")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.background.ignoresSafeArea())
        .background {
            GeometryReader { geometry in
                GhosttyGridProbe(size: geometry.size, style: TerminalMetricsStyle(preferences: store.preferences)) {
                    localGrid = $0
                    store.lastTerminalGrid = $0
                }
                .frame(width: 1, height: 1).opacity(0).accessibilityHidden(true)
            }
        }
        .background { SwipeBackEnabler().frame(width: 0, height: 0) }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: "\(id.host.rawValue)/\(id.local)") { await load() }
        .onChange(of: host?.canReadRole) { _, canRead in
            if canRead == true, detail == nil, !loading, !notFound {
                Task { await load() }
            }
        }
        .task(id: "\(id.host.rawValue)/home") {
            if let host, host.homeFolder == nil, host.features.contains("folders") {
                _ = try? await host.loadHomeFolder()
            }
        }
        .onDisappear { copyResetTask?.cancel(); copyResetTask = nil }
        .onChange(of: startNavigation.ready(in: store)) { _, destination in
            if destination != nil, let ready = startNavigation.takeReady(in: store) {
                open(ready)
            }
        }
    }

    private func configurationSection(_ detail: Companion.RoleDetail, host: HostStore) -> some View {
        let runtimeLabel = TeamCatalog.runtimeLabel(detail.runtime, in: host.catalog)
        let modelLabel = TeamCatalog.modelLabel(detail.model, runtime: detail.runtime, in: host.catalog) ?? AppLocale.string("Default")
        let effortLabel = TeamCatalog.effortDetailLabel(detail.effort, runtime: detail.runtime, in: host.catalog) ?? AppLocale.string("Default")
        let speedLabel = TeamCatalog.speedDetailLabel(detail.speed)
        let showSpeed = speedLabel != nil || TeamCatalog.runtimeSupportsSpeed(detail.runtime, in: host.catalog)
        let permissionLabel = TeamCatalog.permissionModeLabel(detail.permissionMode)

        return VStack(alignment: .leading, spacing: 8) {
            TeamSectionHeader(title: AppLocale.string("CONFIGURATION"))
            Panel(cornerRadius: 20) {
                TeamConfigRow(title: AppLocale.string("Runtime"), value: runtimeLabel) {
                    RuntimeMark(runtime: Runtime(key: detail.runtime), size: 18)
                }
                Palette.line.frame(height: 1)
                TeamConfigRow(title: AppLocale.string("Model"), value: modelLabel)
                Palette.line.frame(height: 1)
                TeamConfigRow(title: AppLocale.string("Effort"), value: effortLabel)
                if showSpeed {
                    Palette.line.frame(height: 1)
                    TeamConfigRow(title: AppLocale.string("Speed"), value: speedLabel ?? AppLocale.string("Default"))
                }
                if let permissionLabel {
                    Palette.line.frame(height: 1)
                    TeamConfigRow(title: AppLocale.string("Permission mode"), value: permissionLabel)
                }
            }
            .accessibilityIdentifier("role.config")
        }
    }

    @ViewBuilder private func executionSection(_ detail: Companion.RoleDetail, host: HostStore) -> some View {
        let commandText = TeamCatalog.formatCommand(command: detail.command, args: detail.args)
        let workingDir = TeamCatalog.nonEmpty(detail.workingDir).map { SessionPlace.compact($0, home: host.homeFolder) }
        if !commandText.isEmpty || workingDir != nil {
            VStack(alignment: .leading, spacing: 8) {
                TeamSectionHeader(title: AppLocale.string("EXECUTION"))
                Panel(cornerRadius: 20) {
                    if !commandText.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Command & args")
                                .uiFont(.meta)
                                .foregroundStyle(Palette.secondary)
                            Text(commandText)
                                .uiFont(.meta, design: .monospaced)
                                .foregroundStyle(Palette.text)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    }
                    if !commandText.isEmpty, workingDir != nil {
                        Palette.line.frame(height: 1)
                    }
                    if let workingDir {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Working folder")
                                .uiFont(.meta)
                                .foregroundStyle(Palette.secondary)
                            Text(workingDir)
                                .uiFont(.meta, design: .monospaced)
                                .foregroundStyle(Palette.text)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    }
                }
                .accessibilityIdentifier("role.execution")
            }
        }
    }

    private func errorCard(_ message: String, retryable: Bool) -> some View {
        Panel(cornerRadius: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text(notFound ? AppLocale.string("Role not found") : AppLocale.string("Couldn’t load role"))
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.text)
                Text(message)
                    .uiFont(.meta)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if retryable {
                    Button("Try again") { Task { await load() } }
                        .uiFont(.meta, weight: .semibold)
                        .foregroundStyle(Palette.accent)
                        .accessibilityIdentifier("role.retry")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .accessibilityIdentifier("role.error")
    }

    private func load() async {
        guard let host else { return }
        host.refreshCatalogIfNeeded()
        loading = true
        error = nil
        notFound = false
        defer { loading = false }
        do {
            detail = try await host.loadRole(id.local)
        } catch is CancellationError {
            return
        } catch let failure as ServiceFailure {
            notFound = failure.code == "notFound"
            error = failure.message
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func copyPrompt(_ prompt: String) {
        UIPasteboard.general.string = prompt
        copiedPrompt = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            copiedPrompt = false
        }
    }
}
