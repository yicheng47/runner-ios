import SwiftUI

struct NewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let host: HostStore
    let created: (String) -> Void
    @State private var catalog: Companion.Catalog?
    @State private var draft = NewProjectDraft()
    @State private var pickerPath: [PickerRoute] = []
    @State private var submitting = false
    @State private var error: String?

    private enum PickerRoute: Hashable {
        case chooseFolder
        case browse
    }

    private var choices: ProjectFolderChoices {
        ProjectFolderChoices.forHost(host, catalog: catalog)
    }

    private var createDisabled: Bool {
        !draft.canCreate || submitting || !host.canCreateProject
    }

    private var helpText: String {
        if draft.trimmedFolder.isEmpty {
            return AppLocale.string("Adds a folder on \(host.computer.name) as a project. Nothing in the folder changes.")
        }
        return AppLocale.string("Adds \(SessionPlace.compact(draft.trimmedFolder, home: host.homeFolder)) on \(host.computer.name) as a project. Nothing in the folder changes.")
    }

    var body: some View {
        NavigationStack(path: $pickerPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Panel(cornerRadius: 14) {
                        Button {
                            error = nil
                            pickerPath.append(.chooseFolder)
                        } label: {
                            HStack(spacing: 8) {
                                Text("Folder").foregroundStyle(Palette.text)
                                Spacer(minLength: 8)
                                Text(draft.trimmedFolder.isEmpty ? AppLocale.string("Choose…") : SessionPlace.compact(draft.trimmedFolder, home: host.homeFolder))
                                    .foregroundStyle(Palette.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "chevron.right")
                                    .uiFont(.badge)
                                    .foregroundStyle(Palette.muted)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Folder")
                        .accessibilityValue(draft.trimmedFolder.isEmpty ? AppLocale.string("Choose…") : SessionPlace.compact(draft.trimmedFolder, home: host.homeFolder))
                        .accessibilityIdentifier("newProject.folder")

                        Divider().overlay(Palette.line).padding(.horizontal, 14)

                        HStack(spacing: 8) {
                            Text("Name").foregroundStyle(Palette.text)
                            TextField(
                                "Folder name",
                                text: Binding(
                                    get: { draft.name },
                                    set: {
                                        draft.editName($0)
                                        error = nil
                                    }
                                )
                            )
                            .foregroundStyle(Palette.text)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .accessibilityIdentifier("newProject.name")
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 48)
                    }
                    .disabled(submitting)

                    if let error {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .uiScaledFont(14, weight: .medium, relativeTo: .subheadline)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(error)
                                .uiFont(.meta)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(Palette.warning)
                        .padding(.horizontal, 4)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("newProject.error")
                    }

                    Text(helpText)
                        .uiFont(.meta)
                        .foregroundStyle(Palette.muted)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("newProject.help")

                    if submitting {
                        ProgressView("Creating on \(host.computer.name)")
                            .frame(maxWidth: .infinity)
                    }
                }
                .uiFont(.subbody)
                .padding(16)
            }
            .background(Palette.background)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarAppearanceSync()
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 2) {
                        Text("New project")
                            .uiFont(.subbody, weight: .semibold)
                            .accessibilityIdentifier("newProject.heading")
                        Text("on \(host.computer.name)")
                            .uiFont(.badge)
                            .foregroundStyle(Palette.muted)
                    }
                    .uiTextCappedAtLarge()
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .uiFont(.body)
                        .uiTextCappedAtLarge()
                        .disabled(submitting)
                        .accessibilityIdentifier("newProject.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { create() }
                        .uiFont(.body, weight: .semibold)
                        .uiTextCappedAtLarge()
                        .disabled(createDisabled)
                        .accessibilityIdentifier("newProject.create")
                }
            }
            .navigationDestination(for: PickerRoute.self) { route in
                switch route {
                case .chooseFolder:
                    ChooseProjectFolderView(
                        host: host,
                        catalog: $catalog,
                        onChoose: selectFolder,
                        onBrowse: { pickerPath.append(.browse) }
                    )
                case .browse:
                    BrowseProjectFoldersView(
                        host: host,
                        catalog: $catalog,
                        onChoose: selectFolder
                    )
                }
            }
        }
        .tint(Palette.accent)
        .presentationDragIndicator(.visible)
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(submitting)
        .task {
            async let loadedCatalog = loadCatalogIfAvailable()
            async let homeLoad: Void = loadHomeIfAvailable()
            catalog = await loadedCatalog
            await homeLoad
            await host.resolveProjectFolderAliases(for: choices.projects.map(\.path))
        }
    }

    private func selectFolder(_ path: String) {
        draft.selectFolder(path)
        error = nil
        pickerPath.removeAll()
    }

    private func loadCatalogIfAvailable() async -> Companion.Catalog? {
        guard host.features.contains("catalog") else { return nil }
        return try? await host.loadCatalog()
    }

    private func loadHomeIfAvailable() async {
        _ = try? await host.loadHomeFolder()
    }

    private func create() {
        guard !createDisabled else { return }
        submitting = true
        error = nil
        let currentDraft = draft
        Task {
            defer { submitting = false }
            do {
                let projectID = try await host.createProject(currentDraft)
                created(projectID)
                dismiss()
            } catch {
                self.error = (error as? ServiceFailure)?.message ?? error.localizedDescription
            }
        }
    }
}

private struct ChooseProjectFolderView: View {
    let host: HostStore
    @Binding var catalog: Companion.Catalog?
    let onChoose: (String) -> Void
    let onBrowse: () -> Void
    @State private var typedPath = ""

    private var choices: ProjectFolderChoices {
        ProjectFolderChoices.forHost(host, catalog: catalog)
    }

    private var trimmedTypedPath: String {
        typedPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "character.cursor.ibeam")
                        .uiScaledFont(14, weight: .medium, relativeTo: .subheadline)
                        .foregroundStyle(Palette.muted)
                        .accessibilityHidden(true)
                    TextField("Type a path, like ~/repos/app", text: $typedPath)
                        .uiFont(.subbody)
                        .foregroundStyle(Palette.text)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                        .onSubmit { chooseTypedPath() }
                        .accessibilityIdentifier("newProject.pathField")
                    if !typedPath.isEmpty {
                        Button { typedPath = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Palette.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear typed path")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if !choices.recentFolders.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel(title: AppLocale.string("Recent folders"))
                        Panel(cornerRadius: 14) {
                            ForEach(Array(choices.recentFolders.enumerated()), id: \.element) { index, folder in
                                if index > 0 {
                                    Divider().overlay(Palette.line).padding(.leading, 46)
                                }
                                Button { onChoose(folder) } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "folder")
                                            .uiScaledFont(16)
                                            .foregroundStyle(Palette.secondary)
                                            .frame(width: 20)
                                        Text(SessionPlace.compact(folder, home: host.homeFolder))
                                            .uiFont(.subbody)
                                            .foregroundStyle(Palette.text)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 48)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(SessionPlace.compact(folder, home: host.homeFolder))
                                .accessibilityIdentifier("newProject.recent.\(SessionPlace.compact(folder, home: host.homeFolder))")
                            }
                        }
                    }
                }

                if !choices.projects.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel(title: AppLocale.string("Projects"))
                        Panel(cornerRadius: 14) {
                            ForEach(Array(choices.projects.enumerated()), id: \.element.id) { index, project in
                                if index > 0 {
                                    Divider().overlay(Palette.line).padding(.leading, 46)
                                }
                                HStack(spacing: 12) {
                                    Image(systemName: "folder")
                                        .uiScaledFont(16)
                                        .foregroundStyle(Palette.muted)
                                        .frame(width: 20)
                                    Text(SessionPlace.compact(project.path, home: host.homeFolder))
                                        .uiFont(.subbody)
                                        .foregroundStyle(Palette.muted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 8)
                                    Text(project.name)
                                        .uiFont(.meta)
                                        .foregroundStyle(Palette.muted)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 48)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("\(SessionPlace.compact(project.path, home: host.homeFolder)), already project \(project.name)")
                                .accessibilityIdentifier("newProject.existing.\(project.id)")
                            }
                        }
                    }
                }

                if host.features.contains("folders") {
                    Panel(cornerRadius: 14) {
                        Button(action: onBrowse) {
                            HStack(spacing: 12) {
                                Image(systemName: "internaldrive")
                                    .uiScaledFont(16)
                                    .foregroundStyle(Palette.secondary)
                                    .frame(width: 20)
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
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(host.state != .connected)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("newProject.browse")
                    }
                }
            }
            .padding(16)
        }
        .background(Palette.background)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarAppearanceSync()
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text("Choose a folder")
                        .uiFont(.subbody, weight: .semibold)
                        .accessibilityIdentifier("newProject.chooseHeading")
                    Text("on \(host.computer.name)")
                        .uiFont(.badge)
                        .foregroundStyle(Palette.muted)
                }
                .uiTextCappedAtLarge()
            }
            if !trimmedTypedPath.isEmpty {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") { chooseTypedPath() }
                        .uiFont(.body, weight: .semibold)
                        .uiTextCappedAtLarge()
                        .accessibilityIdentifier("newProject.useTypedPath")
                }
            }
        }
    }

    private func chooseTypedPath() {
        let value = trimmedTypedPath
        guard !value.isEmpty else { return }
        onChoose(value)
    }
}

struct BrowseProjectFoldersView: View {
    let host: HostStore
    @Binding var catalog: Companion.Catalog?
    let onChoose: (String) -> Void
    @State private var page: Companion.FolderPage?
    @State private var loading = true
    @State private var error: String?

    private var choices: ProjectFolderChoices {
        ProjectFolderChoices.forHost(host, catalog: catalog)
    }

    private var isHome: Bool {
        guard let path = page?.path else { return false }
        if SessionPlace.compact(path, home: host.homeFolder) == "~" { return true }
        guard let home = host.homeFolder else { return false }
        return ProjectFolderChoices.normalizedKey(path, aliases: host.folderAliases)
            == ProjectFolderChoices.normalizedKey(home, aliases: host.folderAliases)
    }

    private var heading: String {
        guard let path = page?.path else { return AppLocale.string("Browse") }
        return isHome ? "~" : NewProjectDraft.defaultName(for: path)
    }

    private var subtitle: String {
        guard let path = page?.path else { return AppLocale.string("on \(host.computer.name)") }
        return AppLocale.string("\(SessionPlace.compact(path, home: host.homeFolder)) on \(host.computer.name)")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if loading && page == nil {
                        ProgressView("Loading folders")
                            .frame(maxWidth: .infinity)
                            .padding(32)
                    }
                    if let error {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .uiScaledFont(14, weight: .medium, relativeTo: .subheadline)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(error)
                                .uiFont(.meta)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(Palette.warning)
                        .padding(.horizontal, 4)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("newProject.browse.error")
                        if page == nil {
                            Button("Try again") { Task { await load(path: nil) } }
                                .uiFont(.subbody)
                        }
                    }
                    if let page {
                        let parent = page.parent.flatMap { $0.isEmpty ? nil : $0 }
                        if parent != nil || !page.folders.isEmpty {
                            LazyVStack(spacing: 0) {
                                if let parent {
                                    Button {
                                        Task { await load(path: parent) }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "arrow.turn.left.up")
                                                .uiScaledFont(15, weight: .medium)
                                                .foregroundStyle(Palette.accent)
                                                .frame(width: 20)
                                            Text(SessionPlace.compact(parent, home: host.homeFolder))
                                                .uiFont(.subbody, weight: .medium)
                                                .foregroundStyle(Palette.accent)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer(minLength: 4)
                                        }
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 48)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityLabel("Up to \(SessionPlace.compact(parent, home: host.homeFolder))")
                                    .accessibilityIdentifier("newProject.browse.up")
                                }
                                ForEach(Array(page.folders.enumerated()), id: \.element) { index, folder in
                                    let childPath = ProjectFolderChoices.childPath(parent: page.path, name: folder)
                                    let existingProject = choices.project(at: childPath)
                                    VStack(spacing: 0) {
                                        if parent != nil || index > 0 {
                                            Divider().overlay(Palette.line).padding(.leading, 46)
                                        }
                                        Button {
                                            Task { await load(path: childPath) }
                                        } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: "folder")
                                                    .uiScaledFont(16)
                                                    .foregroundStyle(existingProject == nil ? Palette.secondary : Palette.muted)
                                                    .frame(width: 20)
                                                Text(folder)
                                                    .uiFont(.subbody)
                                                    .foregroundStyle(existingProject == nil ? Palette.text : Palette.muted)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                Spacer(minLength: 8)
                                                if existingProject != nil {
                                                    Text("project")
                                                        .uiFont(.meta)
                                                        .foregroundStyle(Palette.muted)
                                                }
                                                Image(systemName: "chevron.right")
                                                    .uiFont(.badge)
                                                    .foregroundStyle(Palette.muted)
                                            }
                                            .padding(.horizontal, 14)
                                            .frame(minHeight: 48)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityElement(children: .combine)
                                        .accessibilityLabel(folder)
                                        .accessibilityValue(existingProject == nil ? "" : AppLocale.string("Already a project"))
                                        .accessibilityIdentifier("newProject.browse.folder.\(folder)")
                                    }
                                }
                            }
                            .id(page.path)
                            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
                            .disabled(loading)
                        }
                        if page.folders.isEmpty {
                            Text("No subfolders in \(SessionPlace.compact(page.path, home: host.homeFolder)). Tap Use to choose this folder.")
                                .uiFont(.meta)
                                .foregroundStyle(Palette.muted)
                                .padding(.horizontal, 4)
                                .accessibilityIdentifier("newProject.browse.empty")
                        }
                    }
                }
                .padding(16)
                .id("browseTop")
            }
            .onChange(of: page?.path) { _, _ in
                proxy.scrollTo("browseTop", anchor: .top)
            }
        }
        .background(Palette.background)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarAppearanceSync()
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text(heading)
                        .uiFont(.subbody, weight: .semibold)
                        .lineLimit(1)
                        .accessibilityIdentifier("newProject.browse.heading")
                    Text(subtitle)
                        .uiFont(.badge)
                        .foregroundStyle(Palette.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("newProject.browse.subtitle")
                }
                .uiTextCappedAtLarge()
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Use") {
                    if let path = page?.path { onChoose(path) }
                }
                .uiFont(.body, weight: .semibold)
                .uiTextCappedAtLarge()
                .disabled(loading || page == nil || host.state != .connected)
                .accessibilityIdentifier("newProject.browse.use")
            }
        }
        .task {
            if page == nil {
                await load(path: nil)
            }
        }
    }

    private func load(path: String?) async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            page = try await host.loadFolders(path: path)
        } catch {
            self.error = (error as? ServiceFailure)?.message ?? error.localizedDescription
        }
    }
}
