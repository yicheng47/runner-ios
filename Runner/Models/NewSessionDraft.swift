import Foundation

struct NewSessionDraft: Sendable {
    var kind: NewSessionKind
    var runtime = ""
    var role = ""
    var model = ""
    var effort = ""
    var speed = ""
    var crew = ""
    var title = ""
    var goal = ""
    var project = ""
    var folder = ""
    var missionTitle: String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? String(goal.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false).first ?? "") : title
    }
    var canStart: Bool {
        switch kind { case .chat: !runtime.isEmpty || !role.isEmpty; case .mission: !crew.isEmpty && !missionTitle.isEmpty; case .terminal: true }
    }
    mutating func selectProject(_ id: String, in catalog: Companion.Catalog?) {
        guard id != project else { return }
        project = id
        folder = catalog?.projects.first { $0.id == id }?.path ?? ""
    }
    mutating func selectRole(_ id: String, in catalog: Companion.Catalog?) {
        guard id != role else { return }
        role = id
        if let match = catalog?.roles.first(where: { $0.id == id }) {
            runtime = match.runtime
        }
        model = ""
        effort = ""
        speed = ""
    }
    mutating func selectRuntime(_ name: String) {
        guard name != runtime else { return }
        runtime = name
        model = ""
        effort = ""
        speed = ""
    }
    mutating func selectModel(_ value: String, in catalog: Companion.Catalog?) {
        model = value
        if !effort.isEmpty {
            let supported = NewSessionPickerCatalog.effortOptions(runtime: runtime, model: value, in: catalog)
            if !supported.contains(where: { $0.value == effort }) {
                effort = ""
            }
        }
    }
    enum CatalogPreselectionOutcome: Equatable, Sendable {
        case applied
        case missingRequestedCrew(String)
        case missingRequestedRole(String)
    }

    @discardableResult
    mutating func applyCatalog(
        _ catalog: Companion.Catalog,
        initialFolder: String? = nil,
        initialCrew: String? = nil,
        initialRole: String? = nil
    ) -> CatalogPreselectionOutcome {
        let fallbackRuntime = catalog.runtimes.first { $0.available }?.name ?? ""
        var outcome: CatalogPreselectionOutcome = .applied
        switch kind {
        case .chat:
            if let initialRole, !initialRole.isEmpty {
                if let match = catalog.roles.first(where: { $0.id == initialRole }) {
                    role = match.id
                    runtime = match.runtime
                } else {
                    role = ""
                    runtime = ""
                    outcome = .missingRequestedRole(initialRole)
                }
            } else if !role.isEmpty, let match = catalog.roles.first(where: { $0.id == role }) {
                runtime = match.runtime
            } else {
                role = ""
                runtime = fallbackRuntime
            }
            model = ""
            effort = ""
            speed = ""
            crew = catalog.crews.first?.id ?? ""
        case .mission:
            runtime = fallbackRuntime
            if let initialCrew, !initialCrew.isEmpty {
                if catalog.crews.contains(where: { $0.id == initialCrew }) {
                    crew = initialCrew
                } else {
                    crew = ""
                    outcome = .missingRequestedCrew(initialCrew)
                }
            } else if crew.isEmpty || !catalog.crews.contains(where: { $0.id == crew }) {
                crew = catalog.crews.first?.id ?? ""
            }
        case .terminal:
            runtime = fallbackRuntime
            crew = catalog.crews.first?.id ?? ""
        }
        folder = (initialFolder?.isEmpty == false ? initialFolder : nil)
            ?? catalog.projects.first { $0.id == project }?.path ?? ""
        return outcome
    }
    func request(id: UInt64, columns: Int, rows: Int) -> Companion.ClientMessage {
        let project = project.isEmpty ? nil : project, cwd = folder.isEmpty ? nil : folder
        let cols = UInt16(min(512, max(20, columns))), rows = UInt16(min(256, max(8, rows)))
        switch kind {
        case .chat: return .startChat(.init(id: id, role: role.isEmpty ? nil : role, runtime: role.isEmpty ? runtime : nil, model: model.isEmpty ? nil : model, effort: effort.isEmpty ? nil : effort, speed: speed.isEmpty ? nil : speed, project: project, cwd: cwd, cols: cols, rows: rows))
        case .mission: return .startMission(.init(id: id, crew: crew, project: project, title: missionTitle, goal: goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : goal, cwd: cwd, cols: cols, rows: rows))
        case .terminal: return .startShell(.init(id: id, project: project, cwd: cwd, cols: cols, rows: rows))
        }
    }
}

enum NewSessionPickerRecencyKind: String, CaseIterable, Sendable {
    case project
    case role
    case crew
}

/// On-device per-computer LRU recency for New session pickers (Project, Role, Crew).
struct NewSessionPickerRecency {
    static let maxEntries = 3
    static let minimumCatalogCount = 6
    static let storageKey = "newSessionPickerRecency.v1"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func recentIDs(computerID: String, kind: NewSessionPickerRecencyKind, validIDs: Set<String>) -> [String] {
        guard !computerID.isEmpty else { return [] }
        let stored = loadAll()[computerID]?[kind.rawValue] ?? []
        return Self.normalized(stored, validIDs: validIDs)
    }

    func record(id: String, computerID: String, kind: NewSessionPickerRecencyKind) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !computerID.isEmpty else { return }
        var all = loadAll()
        var current = all[computerID]?[kind.rawValue] ?? []
        current.removeAll { $0 == trimmed }
        current.insert(trimmed, at: 0)
        let capped = Array(current.prefix(Self.maxEntries))
        all[computerID, default: [:]][kind.rawValue] = capped
        defaults.set(all, forKey: Self.storageKey)
    }

    func recordStart(draft: NewSessionDraft, computerID: String) {
        if !draft.project.isEmpty {
            record(id: draft.project, computerID: computerID, kind: .project)
        }
        switch draft.kind {
        case .chat:
            if !draft.role.isEmpty {
                record(id: draft.role, computerID: computerID, kind: .role)
            }
        case .mission:
            if !draft.crew.isEmpty {
                record(id: draft.crew, computerID: computerID, kind: .crew)
            }
        case .terminal:
            break
        }
    }

    func prune(computerID: String, catalog: Companion.Catalog) {
        guard !computerID.isEmpty else { return }
        var all = loadAll()
        guard var perComputer = all[computerID] else { return }
        var changed = false
        let validByKind: [(NewSessionPickerRecencyKind, Set<String>)] = [
            (.project, Set(catalog.projects.map(\.id))),
            (.role, Set(catalog.roles.map(\.id))),
            (.crew, Set(catalog.crews.map(\.id))),
        ]
        for (kind, valid) in validByKind {
            guard let existing = perComputer[kind.rawValue] else { continue }
            let pruned = Self.normalized(existing, validIDs: valid)
            if pruned != existing {
                perComputer[kind.rawValue] = pruned
                changed = true
            }
        }
        if changed {
            all[computerID] = perComputer
            defaults.set(all, forKey: Self.storageKey)
        }
    }

    func resolveFromLocal(directory: LocalComputerDirectory, origin: String) {
        var all = loadAll()
        var grouped: [String: [String]] = [:]
        for key in all.keys where !ComputerFingerprint.isValid(key) {
            if let fingerprint = directory.fingerprint(forRelayHostID: key, origin: origin) {
                grouped[fingerprint, default: []].append(key)
            } else {
                // Defer eager promotion while another legacy key is still unresolved so a cached
                // alias cannot overtake a newer current relay ID before the remote directory arrives.
                return
            }
        }
        guard !grouped.isEmpty else { return }
        for (fingerprint, legacyKeys) in grouped {
            let currentRelayID = directory.relayHostID(for: fingerprint, origin: origin)
            let ordered = Self.sortedLegacyKeys(legacyKeys, preferredID: currentRelayID)
            var merged = all[fingerprint] ?? [:]
            for key in ordered {
                guard let value = all.removeValue(forKey: key) else { continue }
                merged = Self.mergeKinds(existing: merged, incoming: value)
            }
            all[fingerprint] = merged
        }
        defaults.set(all, forKey: Self.storageKey)
    }

    func migrate(relayComputers: [AccountComputer]) {
        var all = loadAll()
        let legacyKeys = all.keys.filter { !ComputerFingerprint.isValid($0) }
        guard !legacyKeys.isEmpty else { return }
        var matchedByFingerprint: [String: (preferredID: String?, keys: [String])] = [:]
        for key in legacyKeys {
            if let host = relayComputers.first(where: { $0.matchesRelayID(key) }) {
                var group = matchedByFingerprint[host.fingerprint] ?? (preferredID: host.relayHostID, keys: [])
                group.keys.append(key)
                matchedByFingerprint[host.fingerprint] = group
            } else {
                all.removeValue(forKey: key)
            }
        }
        for (fingerprint, group) in matchedByFingerprint {
            let ordered = Self.sortedLegacyKeys(group.keys, preferredID: group.preferredID)
            var merged = all[fingerprint] ?? [:]
            for key in ordered {
                guard let value = all.removeValue(forKey: key) else { continue }
                merged = Self.mergeKinds(existing: merged, incoming: value)
            }
            all[fingerprint] = merged
        }
        defaults.set(all, forKey: Self.storageKey)
    }

    private static func sortedLegacyKeys(_ keys: [String], preferredID: String?) -> [String] {
        keys.sorted { lhs, rhs in
            let lhsPreferred = lhs == preferredID
            let rhsPreferred = rhs == preferredID
            if lhsPreferred != rhsPreferred { return lhsPreferred }
            switch (UInt64(lhs), UInt64(rhs)) {
            case (.some(let a), .some(let b)) where a != b: return a > b
            case (.some, .none): return true
            case (.none, .some): return false
            default: return lhs < rhs
            }
        }
    }

    private static func mergeKinds(
        existing: [String: [String]],
        incoming: [String: [String]]
    ) -> [String: [String]] {
        var merged = existing
        for kind in incoming.keys.sorted() {
            let combined = (merged[kind] ?? []) + (incoming[kind] ?? [])
            var seen = Set<String>()
            var deduped: [String] = []
            for raw in combined {
                let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                deduped.append(id)
                if deduped.count == maxEntries { break }
            }
            merged[kind] = deduped
        }
        return merged
    }

    static func showsRecentSection(catalogCount: Int, recentCount: Int, query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && catalogCount >= minimumCatalogCount
            && recentCount > 0
    }

    private func loadAll() -> [String: [String: [String]]] {
        defaults.dictionary(forKey: Self.storageKey) as? [String: [String: [String]]] ?? [:]
    }

    private static func normalized(_ ids: [String], validIDs: Set<String>) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in ids {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, validIDs.contains(id), seen.insert(id).inserted else { continue }
            result.append(id)
            if result.count == maxEntries { break }
        }
        return result
    }
}

enum NewSessionPickerCatalog {
    struct AgentOption: Equatable, Identifiable, Sendable {
        var id: String { name }
        let name: String
        let label: String
        let runtime: Runtime
        let available: Bool
    }

    struct ChoiceOption: Equatable, Identifiable, Sendable {
        var id: String { value }
        let value: String
        let label: String
    }

    struct FolderOption: Equatable, Identifiable, Sendable {
        let path: String
        let projectName: String?
        let projectID: String?

        var id: String {
            if let projectID { return "project:\(projectID)" }
            return "recent:\(path)"
        }
    }

    static func agentOptions(selectedRuntime: String, in catalog: Companion.Catalog) -> [AgentOption] {
        var seen = Set<String>()
        var result: [AgentOption] = []
        for runtime in catalog.runtimes {
            guard !runtime.name.isEmpty, seen.insert(runtime.name).inserted else { continue }
            let label = TeamCatalog.nonEmpty(runtime.label) ?? TeamCatalog.runtimeLabel(runtime.name, in: nil)
            if runtime.available {
                result.append(AgentOption(
                    name: runtime.name,
                    label: label,
                    runtime: Runtime(key: runtime.name),
                    available: true
                ))
            } else if !selectedRuntime.isEmpty, runtime.name == selectedRuntime {
                result.append(AgentOption(
                    name: runtime.name,
                    label: label,
                    runtime: Runtime(key: runtime.name),
                    available: false
                ))
            }
        }
        if !selectedRuntime.isEmpty, !seen.contains(selectedRuntime) {
            result.append(AgentOption(
                name: selectedRuntime,
                label: TeamCatalog.runtimeLabel(selectedRuntime, in: nil),
                runtime: Runtime(key: selectedRuntime),
                available: false
            ))
        }
        return result
    }

    static func selectedAgentLabel(runtime: String, in catalog: Companion.Catalog) -> String {
        guard !runtime.isEmpty else { return AppLocale.string("Choose an agent") }
        return agentOptions(selectedRuntime: runtime, in: catalog).first(where: { $0.name == runtime })?.label
            ?? TeamCatalog.runtimeLabel(runtime, in: nil)
    }

    static func isSelectedAgentAvailable(_ selectedRuntime: String, in catalog: Companion.Catalog) -> Bool {
        guard !selectedRuntime.isEmpty else { return true }
        return catalog.runtimes.first(where: { $0.name == selectedRuntime })?.available == true
    }

    static func modelOptions(runtime: String, in catalog: Companion.Catalog?) -> [ChoiceOption] {
        var options = [ChoiceOption(value: "", label: AppLocale.string("Default"))]
        guard !runtime.isEmpty,
              let activeRuntime = catalog?.runtimes.first(where: { $0.name == runtime })
        else { return options }
        var seen = Set<String>([""])
        for model in activeRuntime.models {
            guard !model.value.isEmpty, seen.insert(model.value).inserted else { continue }
            options.append(ChoiceOption(
                value: model.value,
                label: TeamCatalog.nonEmpty(model.label) ?? model.value
            ))
        }
        return options
    }

    static func selectedModelLabel(runtime: String, model: String, in catalog: Companion.Catalog?) -> String {
        if let option = modelOptions(runtime: runtime, in: catalog).first(where: { $0.value == model }) {
            return option.label
        }
        return TeamCatalog.nonEmpty(model) ?? AppLocale.string("Default")
    }

    static func effortOptions(runtime: String, model: String, in catalog: Companion.Catalog?) -> [ChoiceOption] {
        guard !runtime.isEmpty,
              let activeRuntime = catalog?.runtimes.first(where: { $0.name == runtime })
        else { return [] }
        let effectiveModel = model.isEmpty ? activeRuntime.defaultModel : model
        let modelEntry = effectiveModel.flatMap { value in
            activeRuntime.models.first(where: { $0.value == value })
        }
        if let supported = modelEntry?.supportedEfforts {
            var seen = Set<String>()
            return supported.compactMap { raw -> ChoiceOption? in
                guard let value = TeamCatalog.nonEmpty(raw), seen.insert(value).inserted else { return nil }
                let catalogLabel = activeRuntime.efforts.first(where: { $0.value == value }).flatMap { TeamCatalog.nonEmpty($0.label) }
                let label = catalogLabel ?? TeamCatalog.effortDetailLabel(value, runtime: runtime, in: nil) ?? value
                return ChoiceOption(value: value, label: label)
            }
        }
        var seen = Set<String>()
        return activeRuntime.efforts.compactMap { option -> ChoiceOption? in
            guard let value = TeamCatalog.nonEmpty(option.value), seen.insert(value).inserted else { return nil }
            let label = TeamCatalog.nonEmpty(option.label)
                ?? TeamCatalog.effortDetailLabel(value, runtime: runtime, in: nil)
                ?? value
            return ChoiceOption(value: value, label: label)
        }
    }

    static func effortMenuOptions(runtime: String, model: String, in catalog: Companion.Catalog?) -> [ChoiceOption] {
        let options = effortOptions(runtime: runtime, model: model, in: catalog)
        guard !options.isEmpty else { return [] }
        return [ChoiceOption(value: "", label: AppLocale.string("Default"))] + options
    }

    static func selectedEffortLabel(runtime: String, model: String, effort: String, in catalog: Companion.Catalog?) -> String {
        if let option = effortMenuOptions(runtime: runtime, model: model, in: catalog).first(where: { $0.value == effort }) {
            return option.label
        }
        return TeamCatalog.effortDetailLabel(effort, runtime: runtime, in: nil) ?? AppLocale.string("Default")
    }

    static func speedOptions(runtime: String, in catalog: Companion.Catalog?) -> [ChoiceOption] {
        guard !runtime.isEmpty,
              let activeRuntime = catalog?.runtimes.first(where: { $0.name == runtime })
        else { return [] }
        var seen = Set<String>()
        return activeRuntime.speeds.compactMap { raw -> ChoiceOption? in
            guard let value = TeamCatalog.nonEmpty(raw), seen.insert(value).inserted else { return nil }
            let label = TeamCatalog.speedDetailLabel(value) ?? value
            return ChoiceOption(value: value, label: label)
        }
    }

    static func speedMenuOptions(runtime: String, in catalog: Companion.Catalog?) -> [ChoiceOption] {
        let options = speedOptions(runtime: runtime, in: catalog)
        guard !options.isEmpty else { return [] }
        return [ChoiceOption(value: "", label: AppLocale.string("Default"))] + options
    }

    static func selectedSpeedLabel(runtime: String, speed: String, in catalog: Companion.Catalog?) -> String {
        if let option = speedMenuOptions(runtime: runtime, in: catalog).first(where: { $0.value == speed }) {
            return option.label
        }
        return TeamCatalog.speedDetailLabel(speed) ?? AppLocale.string("Default")
    }

    static func cleanHandle(_ handle: String) -> String {
        handle.hasPrefix("@") ? String(handle.dropFirst()) : handle
    }

    static func projects(in catalog: Companion.Catalog) -> [Companion.CatalogProject] {
        var seen = Set<String>()
        return catalog.projects.filter { seen.insert($0.id).inserted }
    }

    static func recentProjects(from projects: [Companion.CatalogProject], ids: [String]) -> [Companion.CatalogProject] {
        let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    static func filterProjects(_ projects: [Companion.CatalogProject], query: String, home: String?) -> [Companion.CatalogProject] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return projects }
        return projects.filter { project in
            project.name.localizedCaseInsensitiveContains(trimmed)
                || project.path.localizedCaseInsensitiveContains(trimmed)
                || SessionPlace.compact(project.path, home: home).localizedCaseInsensitiveContains(trimmed)
        }
    }

    static func roles(in catalog: Companion.Catalog) -> [Companion.CatalogRole] {
        var seen = Set<String>()
        return catalog.roles.filter { seen.insert($0.id).inserted }
    }

    static func recentRoles(from roles: [Companion.CatalogRole], ids: [String]) -> [Companion.CatalogRole] {
        let byID = Dictionary(roles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    static func roleRuntimeLabel(_ role: Companion.CatalogRole, in catalog: Companion.Catalog) -> String {
        if let runtime = catalog.runtimes.first(where: { $0.name == role.runtime }) {
            return runtime.label
        }
        let parsed = Runtime(key: role.runtime)
        if parsed == .other, !role.runtime.isEmpty {
            return role.runtime
        }
        return parsed.rawValue
    }

    static func roleModelLabel(_ role: Companion.CatalogRole, in catalog: Companion.Catalog) -> String? {
        guard let model = role.model, !model.isEmpty else { return nil }
        if let label = catalog.runtimes.first(where: { $0.name == role.runtime })?.models.first(where: { $0.value == model })?.label {
            return label
        }
        return model
    }

    static func roleSubtitle(_ role: Companion.CatalogRole, in catalog: Companion.Catalog) -> String {
        let handle = "@\(cleanHandle(role.handle))"
        let runtime = roleRuntimeLabel(role, in: catalog)
        let model = roleModelLabel(role, in: catalog)
        return [handle, runtime, model]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " · ")
    }

    static func filterRoles(_ roles: [Companion.CatalogRole], in catalog: Companion.Catalog, query: String) -> [Companion.CatalogRole] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return roles }
        return roles.filter { role in
            let handle = cleanHandle(role.handle)
            let runtimeLabel = roleRuntimeLabel(role, in: catalog)
            let modelLabel = roleModelLabel(role, in: catalog)
            return role.name.localizedCaseInsensitiveContains(trimmed)
                || handle.localizedCaseInsensitiveContains(trimmed)
                || "@\(handle)".localizedCaseInsensitiveContains(trimmed)
                || role.runtime.localizedCaseInsensitiveContains(trimmed)
                || runtimeLabel.localizedCaseInsensitiveContains(trimmed)
                || (role.model?.localizedCaseInsensitiveContains(trimmed) == true)
                || (modelLabel?.localizedCaseInsensitiveContains(trimmed) == true)
        }
    }

    static func folderSections(
        catalog: Companion.Catalog,
        folderAliases: [String: String] = [:]
    ) -> (recent: [FolderOption], projects: [FolderOption]) {
        let choices = ProjectFolderChoices(catalog: catalog, folderAliases: folderAliases)
        let recent = choices.recentFolders.map { FolderOption(path: $0, projectName: nil, projectID: nil) }
        let projects = choices.projects.map { FolderOption(path: $0.path, projectName: $0.name, projectID: $0.id) }
        return (recent, projects)
    }

    static func filterFolders(
        recent: [FolderOption],
        projects: [FolderOption],
        query: String,
        home: String?
    ) -> [FolderOption] {
        let combined = recent + projects
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return combined }
        return combined.filter { option in
            option.path.localizedCaseInsensitiveContains(trimmed)
                || SessionPlace.compact(option.path, home: home).localizedCaseInsensitiveContains(trimmed)
                || (option.projectName?.localizedCaseInsensitiveContains(trimmed) == true)
        }
    }

    static func isDefaultFolderSelected(
        draftFolder: String,
        selectedProject: Companion.CatalogProject?,
        folderAliases: [String: String] = [:]
    ) -> Bool {
        let trimmed = draftFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let selectedProject else { return false }
        return ProjectFolderChoices.normalizedKey(trimmed, aliases: folderAliases)
            == ProjectFolderChoices.normalizedKey(selectedProject.path, aliases: folderAliases)
    }

    static func folderMatchesSelection(
        _ path: String,
        draftFolder: String,
        folderAliases: [String: String] = [:]
    ) -> Bool {
        let trimmed = draftFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return ProjectFolderChoices.normalizedKey(path, aliases: folderAliases)
            == ProjectFolderChoices.normalizedKey(trimmed, aliases: folderAliases)
    }

    static func crews(in catalog: Companion.Catalog) -> [Companion.CatalogCrew] {
        var seen = Set<String>()
        return catalog.crews.filter { seen.insert($0.id).inserted }
    }

    static func recentCrews(from crews: [Companion.CatalogCrew], ids: [String]) -> [Companion.CatalogCrew] {
        let byID = Dictionary(crews.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    static func crewSlotsSummary(_ slots: [Companion.CatalogSlot]) -> String {
        slots.map { slot in
            let handle = cleanHandle(slot.handle)
            return slot.lead ? AppLocale.string("@\(handle) (lead)") : "@\(handle)"
        }.joined(separator: " · ")
    }

    static func filterCrews(_ crews: [Companion.CatalogCrew], query: String) -> [Companion.CatalogCrew] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return crews }
        return crews.filter { crew in
            crew.name.localizedCaseInsensitiveContains(trimmed)
                || crew.slots.contains { slot in
                    let handle = cleanHandle(slot.handle)
                    return handle.localizedCaseInsensitiveContains(trimmed)
                        || "@\(handle)".localizedCaseInsensitiveContains(trimmed)
                }
        }
    }
}
