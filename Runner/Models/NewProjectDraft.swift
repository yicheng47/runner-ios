import Foundation

struct NewProjectDraft: Equatable, Sendable {
    var folder = ""
    var name = ""
    private(set) var nameEdited = false

    var trimmedFolder: String { folder.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canCreate: Bool { !trimmedFolder.isEmpty && !trimmedName.isEmpty }
    var needsHomeExpansion: Bool {
        trimmedFolder == "~" || trimmedFolder.hasPrefix("~/") || trimmedFolder.hasPrefix("~\\")
    }

    mutating func selectFolder(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        folder = trimmed
        if !nameEdited {
            name = Self.defaultName(for: trimmed)
        }
    }

    mutating func editName(_ value: String) {
        guard value != name else { return }
        name = value
        nameEdited = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func resolvedPath(home: String?) -> String {
        SessionPlace.expandHome(trimmedFolder, home: home)
    }

    func request(id: UInt64, home: String?) -> Companion.ClientMessage {
        .createProject(.init(id: id, name: trimmedName, path: resolvedPath(home: home)))
    }

    static func defaultName(for path: String) -> String {
        let trimmed = SessionPlace.stripDisplayVerbatim(path)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split { $0 == "/" || $0 == "\\" }
        if let last = parts.last(where: { !$0.isEmpty && !$0.hasSuffix(":") }) {
            return String(last)
        }
        return trimmed
    }
}

struct ProjectFolderChoices: Equatable, Sendable {
    let recentFolders: [String]
    let projects: [Companion.CatalogProject]
    let folderAliases: [String: String]

    init(
        catalog: Companion.Catalog?,
        overviewProjects: [Companion.Project] = [],
        projectPaths: [String: String] = [:],
        folderAliases: [String: String] = [:]
    ) {
        self.folderAliases = folderAliases
        let resolvedProjects: [Companion.CatalogProject]
        if let catalog {
            var seenIDs = Set<String>()
            resolvedProjects = catalog.projects.filter { seenIDs.insert($0.id).inserted }
        } else {
            resolvedProjects = overviewProjects.compactMap { project in
                guard let path = projectPaths[project.id], !path.isEmpty else { return nil }
                return Companion.CatalogProject(id: project.id, name: project.name, path: path)
            }
        }
        projects = resolvedProjects

        let projectKeys = Set(resolvedProjects.map { Self.normalizedKey($0.path, aliases: folderAliases) })
        var seenRecent = Set<String>()
        recentFolders = (catalog?.recentFolders ?? []).compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = Self.normalizedKey(trimmed, aliases: folderAliases)
            guard !projectKeys.contains(key), seenRecent.insert(key).inserted else { return nil }
            return trimmed
        }
    }

    func project(at path: String) -> Companion.CatalogProject? {
        let key = Self.normalizedKey(path, aliases: folderAliases)
        return projects.first { Self.normalizedKey($0.path, aliases: folderAliases) == key }
    }

    func isProjectFolder(_ path: String) -> Bool {
        project(at: path) != nil
    }

    static func childPath(parent: String, name: String) -> String {
        let trimmedParent = parent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedParent.isEmpty else { return name }
        let separator: Character = trimmedParent.contains("\\") || (SessionPlace.isWindowsPath(trimmedParent) && !trimmedParent.contains("/")) ? "\\" : "/"
        if trimmedParent.last == "/" || trimmedParent.last == "\\" {
            return "\(trimmedParent)\(name)"
        }
        return "\(trimmedParent)\(separator)\(name)"
    }

    static func normalizedKey(_ path: String, aliases: [String: String] = [:]) -> String {
        SessionPlace.canonicalComparisonKey(path, aliases: aliases)
    }
}

struct ProjectDeleteSummary: Equatable, Sendable {
    let projectID: String
    let projectName: String
    let computerName: String
    let folderPath: String?
    let chats: Int
    let runningChats: Int
    let missions: Int
    let runningMissions: Int
    let terminals: Int
    let runningTerminals: Int
    let force: Bool

    var isRunning: Bool {
        runningChats > 0 || runningMissions > 0 || runningTerminals > 0
    }

    var title: String {
        guard force else { return AppLocale.string("Delete \(projectName)?") }
        let running = Self.joinedCounts(chats: runningChats, missions: runningMissions, terminals: runningTerminals)
        return running.isEmpty
            ? AppLocale.string("Delete \(projectName) and stop running work?")
            : AppLocale.string("Delete \(projectName) and stop \(running)?")
    }

    var button: String {
        force ? AppLocale.string("Stop and Delete") : AppLocale.string("Delete Project")
    }

    var message: String {
        var sentences: [String] = []
        if force {
            let running = Self.joinedCounts(chats: runningChats, missions: runningMissions, terminals: runningTerminals)
            let runningTotal = runningChats + runningMissions + runningTerminals
            if !running.isEmpty {
                if runningTotal == 1 {
                    sentences.append(AppLocale.string("\(running) is still working. Deleting stops it."))
                } else {
                    sentences.append(AppLocale.string("\(running) are still working. Deleting stops them."))
                }
            } else {
                sentences.append(AppLocale.string("Work started in \(projectName) meanwhile. Deleting stops it."))
            }
        }
        let archived = Self.joinedCounts(chats: chats, missions: missions, terminals: 0)
        let archivedTotal = chats + missions
        if !archived.isEmpty {
            if archivedTotal == 1 {
                sentences.append(AppLocale.string("Archives \(archived) in \(projectName); restore it from Archived on \(computerName)."))
            } else {
                sentences.append(AppLocale.string("Archives \(archived) in \(projectName); restore them from Archived on \(computerName)."))
            }
        } else if !force && terminals == 0 {
            sentences.append(AppLocale.string("Removes \(projectName) from Sessions."))
        }
        if terminals > 0 {
            if force {
                sentences.append(AppLocale.string("\(terminals) terminals are deleted for good."))
            } else {
                sentences.append(AppLocale.string("Its \(terminals) terminals are deleted for good."))
            }
        }
        if let folderPath, !folderPath.isEmpty {
            sentences.append(AppLocale.string("\(folderPath) and its files stay on \(computerName)."))
        } else {
            sentences.append(AppLocale.string("Its folder and files stay on \(computerName)."))
        }
        return sentences.reduce(nil) { partial, next in
            guard let partial else { return next }
            return AppLocale.string(LocalizedStringResource("sentence.join", defaultValue: "\(partial) \(next)", comment: "Joins two sentences in a confirmation message"))
        } ?? ""
    }

    private static func joinedCounts(chats: Int, missions: Int, terminals: Int) -> String {
        var parts: [String] = []
        if chats > 0 { parts.append(AppLocale.string("\(chats) chats")) }
        if missions > 0 { parts.append(AppLocale.string("\(missions) missions")) }
        if terminals > 0 { parts.append(AppLocale.string("\(terminals) terminals")) }
        guard !parts.isEmpty else { return "" }
        return AppLocale.formatList(parts)
    }
}

@MainActor extension HostStore {
    var canCreateProject: Bool {
        state == .connected && features.contains("createProject") && features.contains("folders")
    }

    var canDeleteProject: Bool {
        state == .connected && features.contains("deleteProject")
    }

    func projectDeleteSummary(_ projectID: String, forceRetry: Bool = false) -> ProjectDeleteSummary {
        let projectName = overview?.projects.first { $0.id == projectID }?.name ?? projectID
        let folderPath = projectPaths[projectID].map { SessionPlace.compact($0, home: homeFolder) }
        let nodes = sidebarNodes
        let tabParents = Dictionary(nodes.filter { $0.kind.rawValue == "tab" }.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })
        let missionParents = Dictionary(nodes.filter { $0.kind.rawValue == "mission" }.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })

        let projectTabs = (overview?.tabs ?? []).filter { (tabParents[$0.id] ?? $0.project) == projectID }
        let projectMissions = (overview?.missions ?? []).filter { (missionParents[$0.id] ?? $0.project) == projectID }
        let missionMemberIDs = Set((overview?.missions ?? []).flatMap { $0.members.map(\.session) })

        var seenSessions = Set<String>()
        var chats = 0, runningChats = 0
        var terminals = 0, runningTerminals = 0

        for tab in projectTabs {
            for sessionID in tab.panes.sessionIDs + tab.shells where seenSessions.insert(sessionID).inserted {
                guard let session = overview?.sessions[sessionID],
                      session.kind.effective != .agent,
                      !missionMemberIDs.contains(sessionID)
                else { continue }
                let running = !sessionStopped(sessionID)
                if session.kind.effective == .shell {
                    terminals += 1
                    if running { runningTerminals += 1 }
                } else {
                    chats += 1
                    if running { runningChats += 1 }
                }
            }
        }

        for mission in projectMissions {
            for shellID in mission.shells where seenSessions.insert(shellID).inserted {
                guard let session = overview?.sessions[shellID], session.kind.effective == .shell else { continue }
                terminals += 1
                if !sessionStopped(shellID) { runningTerminals += 1 }
            }
        }

        let missions = projectMissions.count
        let runningMissions = projectMissions.filter { $0.state.effective == .running }.count

        let running = runningChats > 0 || runningMissions > 0 || runningTerminals > 0
        return ProjectDeleteSummary(
            projectID: projectID,
            projectName: projectName,
            computerName: computer.name,
            folderPath: folderPath,
            chats: chats,
            runningChats: runningChats,
            missions: missions,
            runningMissions: runningMissions,
            terminals: terminals,
            runningTerminals: runningTerminals,
            force: forceRetry || running
        )
    }
}

@MainActor extension ProjectFolderChoices {
    static func forHost(_ host: HostStore, catalog: Companion.Catalog?) -> Self {
        ProjectFolderChoices(
            catalog: catalog,
            overviewProjects: host.orderedProjects,
            projectPaths: host.projectPaths,
            folderAliases: host.folderAliases
        )
    }
}
