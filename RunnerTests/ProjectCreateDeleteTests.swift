import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct ProjectCreateDeleteTests {
    private let mac = MockData.mac

    private func started(
        _ overview: Companion.Overview? = nil,
        features: [String] = MockConnection.features
    ) async throws -> (host: HostStore, connection: MockConnection) {
        let connection = MockConnection(overview: overview ?? MockData.overview(for: mac), features: features)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        for _ in 0..<200 where host.state != .connected || host.overview == nil || host.features != Set(features) {
            try await Task.sleep(for: .milliseconds(5))
        }
        if features.contains("catalog") {
            for _ in 0..<200 where host.projectPaths.isEmpty && !(host.overview?.projects.isEmpty ?? true) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        return (host, connection)
    }

    @Test func projectMessagesEncodeOptionalPathsAndRequestNames() throws {
        let create = Companion.ClientMessage.createProject(.init(id: 7, name: "App", path: "/Users/demo/repos/app"))
        let delete = Companion.ClientMessage.deleteProject(.init(id: 8, project: "app", force: true))
        let homeFolders = Companion.ClientMessage.folders(.init(id: 9, path: nil))
        let subFolders = Companion.ClientMessage.folders(.init(id: 10, path: "/Users/demo/repos"))
        #expect(create.requestName == "createProject")
        #expect(delete.requestName == "deleteProject")
        #expect(homeFolders.requestName == "folders" && subFolders.requestName == "folders")

        #expect(try CompanionFixtures.json(homeFolders) == .object([
            "type": .string("folders"),
            "id": .integer(9),
            "path": .null,
        ]))
        #expect(try CompanionFixtures.json(subFolders) == .object([
            "type": .string("folders"),
            "id": .integer(10),
            "path": .string("/Users/demo/repos"),
        ]))

        let rootPage = try JSONDecoder().decode(
            Companion.FolderPage.self,
            from: Data(#"{"path":"/","parent":null,"folders":["Users","tmp"]}"#.utf8)
        )
        #expect(rootPage == .init(path: "/", parent: nil, folders: ["Users", "tmp"]))
        #expect(try CompanionFixtures.json(rootPage) == .object([
            "path": .string("/"),
            "parent": .null,
            "folders": .array([.string("Users"), .string("tmp")]),
        ]))
    }

    @Test func featureGatingRequiresConnectedHostAndAdvertisedCapabilities() async throws {
        let full = try await started()
        defer { Task { await full.host.stop() } }
        #expect(full.host.canCreateProject && full.host.canDeleteProject)

        let fullMenu = GlassMenuPage.project(full.host, project: "runner")
        #expect(fullMenu.title == "runner")
        #expect(fullMenu.groups.count == 2)
        #expect(fullMenu.groups[0].map(\.title) == ["New chat", "New mission", "New terminal"])
        #expect(fullMenu.groups[1].map(\.id) == ["menu.deleteProject"])
        #expect(fullMenu.groups[1].first?.title == "Delete project…" && fullMenu.groups[1].first?.danger == true)

        var openedNewProject = false
        let newMenuAll = GlassMenuPage.new(full.host, project: nil, newProject: { openedNewProject = true })
        #expect(newMenuAll.title == nil)
        #expect(newMenuAll.groups.count == 3)
        #expect(newMenuAll.groups[0].map(\.title) == ["New chat", "New mission", "New terminal"])
        #expect(newMenuAll.groups[1].map(\.id) == ["sessions.newProject"])
        #expect(newMenuAll.groups[1].first?.title == "New project…")
        #expect(newMenuAll.groups[1].first?.titleColor == nil)
        newMenuAll.groups[1].first?.action()
        #expect(openedNewProject)

        let newMenuProjectBlocked = GlassMenuPage.new(full.host, project: "runner", sessionBlocked: true)
        #expect(newMenuProjectBlocked.title == "In runner")
        #expect(newMenuProjectBlocked.groups.count == 3)
        #expect(newMenuProjectBlocked.groups[0].allSatisfy { !$0.enabled })
        #expect(newMenuProjectBlocked.groups[1].first?.enabled == true)

        await full.connection.state(.reconnecting)
        #expect(!full.host.canCreateProject && !full.host.canDeleteProject)
        let reconnectingMenu = GlassMenuPage.project(full.host, project: "runner", newBlocked: true)
        #expect(reconnectingMenu.groups.count == 1)
        #expect(!reconnectingMenu.groups.flatMap { $0 }.contains { $0.id == "menu.deleteProject" })
        for host in [full.host, nil] {
            var scanned = false
            let menu = GlassMenuPage.new(host, project: nil, scan: { scanned = true })
            let items = menu.groups.flatMap { $0 }
            #expect(items.dropLast().map(\.title) == ["New chat", "New mission", "New terminal", "New project…"])
            #expect(items.dropLast().allSatisfy { !$0.enabled })
            #expect(menu.groupTitles[2] == "COMPUTERS")
            #expect(items.last?.id == "sessions.scan" && items.last?.enabled == true)
            items.last?.action()
            #expect(scanned)
        }

        let missingFolders = try await started(features: MockConnection.features.filter { $0 != "folders" })
        defer { Task { await missingFolders.host.stop() } }
        #expect(!missingFolders.host.canCreateProject && missingFolders.host.canDeleteProject)
        #expect(GlassMenuPage.new(missingFolders.host, project: nil).groups.count == 2)

        let missingCreate = try await started(features: MockConnection.features.filter { $0 != "createProject" })
        defer { Task { await missingCreate.host.stop() } }
        #expect(!missingCreate.host.canCreateProject && missingCreate.host.canDeleteProject)
        #expect(GlassMenuPage.new(missingCreate.host, project: nil).groups.count == 2)

        let missingDelete = try await started(features: MockConnection.features.filter { $0 != "deleteProject" })
        defer { Task { await missingDelete.host.stop() } }
        #expect(missingDelete.host.canCreateProject && !missingDelete.host.canDeleteProject)
        let menuWithoutDelete = GlassMenuPage.project(missingDelete.host, project: "runner")
        #expect(menuWithoutDelete.groups.count == 1)
        #expect(!menuWithoutDelete.groups.flatMap { $0 }.contains { $0.id == "menu.deleteProject" })
        #expect(GlassMenuPage.new(missingDelete.host, project: nil).groups.count == 3)

        let projectOnly = try await started(features: ["overview", "createProject", "folders"])
        defer { Task { await projectOnly.host.stop() } }
        let projectOnlyNewMenu = GlassMenuPage.new(projectOnly.host, project: nil)
        #expect(projectOnlyNewMenu.groups.count == 2)
        #expect(projectOnlyNewMenu.groups[0].map(\.id) == ["sessions.newProject"])
    }

    @Test func draftDefaultsNameFromFolderUntilEdited() {
        var draft = NewProjectDraft()
        #expect(!draft.canCreate)

        draft.selectFolder("/Users/demo/repos/new-app/")
        #expect(draft.folder == "/Users/demo/repos/new-app/")
        #expect(draft.name == "new-app" && !draft.nameEdited && draft.canCreate)

        draft.selectFolder("C:\\Users\\demo\\work\\runner-win")
        #expect(draft.name == "runner-win" && !draft.nameEdited)

        draft.editName("Custom Name")
        #expect(draft.nameEdited && draft.canCreate)

        draft.selectFolder("~/repos/another-folder")
        #expect(draft.name == "Custom Name", "an edited name is preserved when changing folders")

        draft.editName("   ")
        #expect(!draft.canCreate && !draft.nameEdited)

        draft.selectFolder("/tmp/fresh-repo")
        #expect(draft.name == "fresh-repo" && draft.canCreate)
        #expect(NewProjectDraft.defaultName(for: #"\\?\C:\work\runner"#) == "runner")
        #expect(NewProjectDraft.defaultName(for: #"\\?\C:\"#) == #"C:\"#)

        var preEdited = NewProjectDraft()
        preEdited.editName("Typed First")
        preEdited.selectFolder("/Users/demo/repos/ignored-name")
        #expect(preEdited.name == "Typed First" && preEdited.canCreate)
    }

    @Test func folderChoicesSplitRecentFromExistingProjectsAndBrowseDimsProjectsWhileOpeningThem() async throws {
        let (host, connection) = try await started()
        defer { Task { await host.stop() } }

        var customCatalog = try await host.loadCatalog()
        customCatalog.recentFolders = [
            "/Users/demo/repos/runner",
            "/Users/demo/repos/runner/",
            "/Users/demo/work",
            "/Users/demo/work/",
            "/tmp/scratch",
        ]
        await connection.setCatalog(customCatalog)
        let reloaded = try await host.loadCatalog()

        let choices = ProjectFolderChoices(catalog: reloaded)
        #expect(choices.recentFolders == ["/Users/demo/work", "/tmp/scratch"], "existing projects and duplicates are filtered out of Recent folders")
        #expect(choices.projects.map(\.name) == ["runner", "runner-web", "quill", "social"])
        #expect(choices.isProjectFolder("/Users/demo/repos/runner/"))
        #expect(!choices.isProjectFolder("/Users/demo/work"))

        let homePage = try await host.loadFolders(path: nil)
        #expect(homePage.path == "/Users/demo" && homePage.parent == "/Users")
        #expect(host.homeFolder == "/Users/demo")
        #expect(homePage.folders.contains("repos"))

        let reposPath = ProjectFolderChoices.childPath(parent: homePage.path, name: "repos")
        let reposPage = try await host.loadFolders(path: reposPath)
        #expect(reposPage.path == "/Users/demo/repos" && reposPage.parent == "/Users/demo")

        let runnerSubfolder = ProjectFolderChoices.childPath(parent: reposPage.path, name: "runner")
        let newAppSubfolder = ProjectFolderChoices.childPath(parent: reposPage.path, name: "new-app")
        #expect(choices.project(at: runnerSubfolder)?.name == "runner", "already-a-project subfolder is identified for dimming")
        #expect(choices.project(at: newAppSubfolder) == nil)

        let insideExistingProject = try await host.loadFolders(path: runnerSubfolder)
        #expect(insideExistingProject.path == "/Users/demo/repos/runner" && insideExistingProject.folders == ["src"], "dimmed project subfolders still open")

        let upAgain = try await host.loadFolders(path: insideExistingProject.parent)
        #expect(upAgain.path == "/Users/demo/repos")
    }

    @Test func symlinkedBrowseAndCatalogPathsResolveExistingProjectsAndRespectSegmentBoundaries() async throws {
        let symlinkCatalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "",
            crews: [],
            projects: [
                .init(id: "example", name: "example", path: "/Users/demo/repos/example"),
                .init(id: "runner", name: "runner", path: "/Users/demo/repos/example/runner"),
            ],
            recentFolders: [
                "/Volumes/storage/repos/example",
                "/Volumes/storage/repos/new-scratch",
            ]
        )
        let pages: [String: Companion.FolderPage] = [
            "/Users/demo": .init(path: "/Users/demo", parent: "/Users", folders: ["repos"]),
            "/Volumes/storage/repos": .init(path: "/Volumes/storage/repos", parent: "/Volumes/storage", folders: ["new-scratch", "example"]),
            "/Volumes/storage/repos/example": .init(path: "/Volumes/storage/repos/example", parent: "/Volumes/storage/repos", folders: ["runner", "runner_ios"]),
            "/Volumes/storage/repos/example/runner": .init(path: "/Volumes/storage/repos/example/runner", parent: "/Volumes/storage/repos/example", folders: ["crates"]),
        ]

        let (browseHost, browseConnection) = try await started()
        defer { Task { await browseHost.stop() } }
        await browseConnection.setCatalog(symlinkCatalog)
        await browseConnection.setHomeDirectory("/Users/demo", folderPages: pages)
        await browseConnection.setCanonicalFolders(["/Users/demo/repos": "/Volumes/storage/repos"])
        let loadedCatalog = try await browseHost.loadCatalog()

        let homePage = try await browseHost.loadFolders(path: nil)
        let reposPage = try await browseHost.loadFolders(path: ProjectFolderChoices.childPath(parent: homePage.path, name: "repos"))
        #expect(reposPage.path == "/Volumes/storage/repos")
        #expect(browseHost.folderAliases["/Users/demo/repos"] == "/Volumes/storage/repos")

        let browseChoices = ProjectFolderChoices.forHost(browseHost, catalog: loadedCatalog)
        #expect(browseChoices.recentFolders == ["/Volumes/storage/repos/new-scratch"])
        #expect(browseChoices.project(at: ProjectFolderChoices.childPath(parent: reposPage.path, name: "example"))?.id == "example")

        let teamPage = try await browseHost.loadFolders(path: ProjectFolderChoices.childPath(parent: reposPage.path, name: "example"))
        let teamChoices = ProjectFolderChoices.forHost(browseHost, catalog: loadedCatalog)
        #expect(teamChoices.project(at: ProjectFolderChoices.childPath(parent: teamPage.path, name: "runner"))?.id == "runner")
        #expect(teamChoices.project(at: ProjectFolderChoices.childPath(parent: teamPage.path, name: "runner_ios")) == nil)

        // Boundary check: `/Users/demo/repos` alias must never match `/Users/demo/repos-alt/example`.
        #expect(SessionPlace.canonicalComparisonKey("/Users/demo/repos-alt/example", aliases: browseHost.folderAliases) == "/Users/demo/repos-alt/example")

        // Pre-resolution before entering Browse also deduplicates Recent folders and catches navigation via `/Volumes/...`.
        let (prefetchedHost, prefetchedConnection) = try await started()
        await prefetchedConnection.setCatalog(symlinkCatalog)
        await prefetchedConnection.setHomeDirectory("/Users/demo", folderPages: pages)
        await prefetchedConnection.setCanonicalFolders(["/Users/demo/repos": "/Volumes/storage/repos"])
        let prefetchedCatalog = try await prefetchedHost.loadCatalog()

        await prefetchedHost.resolveProjectFolderAliases(for: prefetchedCatalog.projects.map(\.path))
        let resolvedChoices = ProjectFolderChoices.forHost(prefetchedHost, catalog: prefetchedCatalog)
        #expect(resolvedChoices.recentFolders == ["/Volumes/storage/repos/new-scratch"])
        #expect(resolvedChoices.project(at: "/Volumes/storage/repos/example")?.id == "example")
        #expect(resolvedChoices.project(at: "/Volumes/storage/repos/example/runner")?.id == "runner")

        let folderCallsBefore = await prefetchedConnection.messages.filter { $0.requestName == "folders" }.count
        await prefetchedHost.resolveProjectFolderAliases(for: prefetchedCatalog.projects.map(\.path))
        let folderCallsAfter = await prefetchedConnection.messages.filter { $0.requestName == "folders" }.count
        #expect(folderCallsAfter == folderCallsBefore, "already-checked project paths are cached per connection")

        await prefetchedHost.stop()
        #expect(prefetchedHost.folderAliases.isEmpty)
    }

    @Test func windowsVerbatimAndSlashFormsMatchCatalogProjectsWhilePreservingWirePaths() {
        let catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "",
            crews: [],
            projects: [
                .init(id: "win-runner", name: "runner", path: #"C:\work\runner"#),
                .init(id: "win-slash", name: "slash-proj", path: "c:/work/SlashProj/"),
                .init(id: "win-unc", name: "net-proj", path: #"\\server\share\net-proj"#),
            ],
            recentFolders: [
                #"\\?\C:\work\runner"#,
                "C:/work/runner/",
                "//?/C:/work/SlashProj/",
                #"\\?\UNC\Server\Share\Net-Proj"#,
                #"C:\work\new-app"#,
                #"c:\work\new-app\"#,
            ]
        )

        let choices = ProjectFolderChoices(catalog: catalog)
        #expect(choices.recentFolders == [#"C:\work\new-app"#])

        let verbatimChild = ProjectFolderChoices.childPath(parent: #"\\?\C:\work"#, name: "runner")
        #expect(verbatimChild == #"\\?\C:\work\runner"#, "wire path keeps host canonical prefix untouched")
        #expect(choices.project(at: verbatimChild)?.id == "win-runner")
        #expect(choices.project(at: "//?/c:/work/slashproj/")?.id == "win-slash")
        #expect(choices.project(at: #"\\?\UNC\server\share\net-proj"#)?.id == "win-unc")
        #expect(choices.project(at: ProjectFolderChoices.childPath(parent: #"\\?\C:\work"#, name: "new-app")) == nil)

        #expect(SessionPlace.compact(#"\\?\C:\Users\Alice\work"#, home: #"\\?\C:\Users\Alice"#) == #"~\work"#)
        #expect(SessionPlace.expandHome("~/repos/app", home: #"\\?\C:\Users\Alice"#) == #"\\?\C:\Users\Alice\repos\app"#)
    }

    @Test func typedPathSubmitsDirectlyWithoutPrecheckingFoldersAndSurfacesHostRefusal() async throws {
        let (host, connection) = try await started()
        defer { Task { await host.stop() } }
        await connection.setMissingPaths(["/Users/demo/repos/missing-dir", "/tmp/missing-abs"])

        var absDraft = NewProjectDraft()
        absDraft.selectFolder("/tmp/missing-abs")
        await #expect(throws: ServiceFailure.self) {
            _ = try await host.createProject(absDraft)
        }
        #expect(await !connection.messages.contains { $0.requestName == "folders" }, "non-tilde typed paths send zero folders requests")

        _ = try await host.loadHomeFolder()

        var badDraft = NewProjectDraft()
        badDraft.selectFolder("~/repos/missing-dir")
        #expect(badDraft.name == "missing-dir")

        await #expect(throws: ServiceFailure.self) {
            _ = try await host.createProject(badDraft)
        }
        let messagesAfterFailure = await connection.messages
        let folderPathsSent = messagesAfterFailure.compactMap { message -> String?? in
            guard case .folders(let req) = message else { return nil }
            return req.path
        }
        #expect(folderPathsSent == [nil], "typed paths never appear in folders requests")
        if case .createProject(let failedReq)? = messagesAfterFailure.last {
            #expect(failedReq.path == "/Users/demo/repos/missing-dir" && failedReq.name == "missing-dir")
        } else {
            Issue.record("Expected createProject request")
        }

        var goodDraft = badDraft
        goodDraft.selectFolder("~/repos/new-app")
        #expect(goodDraft.name == "new-app")
        let createdID = try await host.createProject(goodDraft)
        #expect(createdID == "new-app")
        #expect(host.overview?.projects.contains { $0.id == "new-app" && $0.name == "new-app" } == true)
        #expect(host.projectPaths["new-app"] == "/Users/demo/repos/new-app")
    }

    @Test func tildeExpansionUsesAuthoritativeHostHomeOnEmptyVolumeAndOtherUserCatalogs() async throws {
        let emptyOverview = MockData.overview(projects: [], missions: [], tabs: [], sessions: [:])
        let (emptyHost, emptyConnection) = try await started(emptyOverview)
        defer { Task { await emptyHost.stop() } }
        await emptyConnection.setHomeDirectory("/var/home/dev")
        await emptyConnection.setCatalog(.init(roles: [], runtimes: [], accounts: [], activeAccount: "", crews: [], projects: [], recentFolders: ["/tmp/scratch", "/Volumes/External/work"]))

        var draft = NewProjectDraft()
        draft.selectFolder("~/repos/app")
        let createdOnEmpty = try await emptyHost.createProject(draft)
        #expect(createdOnEmpty == "app")
        #expect(emptyHost.homeFolder == "/var/home/dev")
        #expect(emptyHost.projectPaths[createdOnEmpty] == "/var/home/dev/repos/app")
        #expect(SessionPlace.compact("/var/home/dev/repos/app", home: emptyHost.homeFolder) == "~/repos/app")
        let emptyFolderRequests = await emptyConnection.messages.compactMap { message -> String?? in
            guard case .folders(let req) = message else { return nil }
            return req.path
        }
        #expect(emptyFolderRequests == [nil], "home is queried with path: nil; typed path is never passed to folders")

        let (otherUserHost, otherUserConnection) = try await started()
        defer { Task { await otherUserHost.stop() } }
        await otherUserConnection.setHomeDirectory("/Users/bob")
        await otherUserConnection.setCatalog(.init(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "",
            crews: [],
            projects: [.init(id: "shared", name: "shared", path: "/Users/alice/repos/shared")],
            recentFolders: ["/home/charlie/work"]
        ))
        _ = try await otherUserHost.loadCatalog()

        var otherDraft = NewProjectDraft()
        otherDraft.selectFolder("~/repos/my-app")
        let createdForBob = try await otherUserHost.createProject(otherDraft)
        #expect(otherUserHost.projectPaths[createdForBob] == "/Users/bob/repos/my-app", "never targets another user's home from catalog paths")
        #expect(SessionPlace.compact("/Users/alice/repos/shared", home: otherUserHost.homeFolder) == "/Users/alice/repos/shared")
    }

    @Test func deleteSummaryCountsOverviewMembersAndChoosesForceForRunningWork() async throws {
        let (host, _) = try await started()
        defer { Task { await host.stop() } }

        // "runner" in MockData.macOverview has:
        // - tabs: shortcuts (chat, needsYou), release (chat, idle), spec (chat, idle), shell (shell, working), old-shell (shell, stopped) -> 3 chats (3 running), 2 terminals (1 running)
        // - missions: 562 (running), 701 (running), 697 (state == .running with all 3 agents stopped) -> 3 missions (3 running)
        let runningSummary = host.projectDeleteSummary("runner")
        #expect(runningSummary.chats == 3 && runningSummary.runningChats == 3)
        #expect(runningSummary.missions == 3 && runningSummary.runningMissions == 3)
        #expect(runningSummary.terminals == 2 && runningSummary.runningTerminals == 1)
        #expect(runningSummary.isRunning && runningSummary.force)
        #expect(runningSummary.button == "Stop and Delete")
        #expect(runningSummary.title == "Delete runner and stop 3 chats, 3 missions, and 1 terminal?")
        #expect(runningSummary.message.contains("Archives 3 chats and 3 missions in runner; restore them from Archived on MacBook Pro."))
        #expect(runningSummary.message.contains("2 terminals are deleted for good."))
        #expect(runningSummary.message.contains("~/repos/runner and its files stay on MacBook Pro."))

        // "quill" has a split tab (2 chats: quill-index working, quill-notes needsYou) + 1 shell (quill-shell idle).
        let quillSummary = host.projectDeleteSummary("quill")
        #expect(quillSummary.chats == 2 && quillSummary.runningChats == 2)
        #expect(quillSummary.missions == 0 && quillSummary.terminals == 1 && quillSummary.runningTerminals == 1)
        #expect(quillSummary.force && quillSummary.button == "Stop and Delete")

        // Stop everything (sessions and missions) in "runner" -> plain Delete Project (force: false).
        var stoppedOverview = try #require(host.overview)
        for id in stoppedOverview.sessions.keys {
            stoppedOverview.sessions[id]?.status = WireValue(.stopped)
        }
        for index in stoppedOverview.missions.indices {
            stoppedOverview.missions[index].state = WireValue(.stopped)
        }
        host.applyOverview(stoppedOverview)
        let idleSummary = host.projectDeleteSummary("runner")
        #expect(idleSummary.chats == 3 && idleSummary.runningChats == 0)
        #expect(idleSummary.missions == 3 && idleSummary.runningMissions == 0)
        #expect(idleSummary.terminals == 2 && idleSummary.runningTerminals == 0)
        #expect(!idleSummary.isRunning && !idleSummary.force)
        #expect(idleSummary.button == "Delete Project")
        #expect(idleSummary.title == "Delete runner?")
        #expect(idleSummary.message.contains("Archives 3 chats and 3 missions in runner; restore them from Archived on MacBook Pro."))
        #expect(idleSummary.message.contains("Its 2 terminals are deleted for good."))
        #expect(idleSummary.message.contains("~/repos/runner and its files stay on MacBook Pro."))
    }

    @Test func deleteSummaryAndHostGuardCheckMissionStateIndependentlyOfStoppedMembers() async throws {
        let runningMissionWithStoppedAgents = MockData.mission("m-running", project: "p-running", title: "Running mission", crew: "trio")
        var stoppedMission = MockData.mission("m-stopped", project: "p-stopped", title: "Stopped mission", crew: "trio")
        stoppedMission.state = WireValue(.stopped)
        let sessions = MockData.agents(of: "m-running", root: "/Users/demo/repos/running", [.stopped, .error, .stopped])
            .merging(MockData.agents(of: "m-stopped", root: "/Users/demo/repos/stopped", [.stopped, .stopped, .stopped])) { first, _ in first }
        let overview = MockData.overview(
            projects: ["p-running", "p-stopped"],
            missions: [runningMissionWithStoppedAgents, stoppedMission],
            tabs: [],
            sessions: sessions
        )
        let (host, _) = try await started(overview)
        defer { Task { await host.stop() } }

        let runningSummary = host.projectDeleteSummary("p-running")
        #expect(runningSummary.missions == 1 && runningSummary.runningMissions == 1)
        #expect(runningSummary.chats == 0 && runningSummary.terminals == 0)
        #expect(runningSummary.force && runningSummary.button == "Stop and Delete")
        #expect(await host.deleteProject("p-running", force: false) == .needsForce)
        guard case .deleted(let forcedResult) = await host.deleteProject("p-running", force: true) else {
            Issue.record("Expected forced delete to stop and delete running mission with stopped members")
            return
        }
        #expect(forcedResult.archivedMissions == ["m-running"])

        let stoppedSummary = host.projectDeleteSummary("p-stopped")
        #expect(stoppedSummary.missions == 1 && stoppedSummary.runningMissions == 0)
        #expect(!stoppedSummary.force && stoppedSummary.button == "Delete Project")
        guard case .deleted(let plainResult) = await host.deleteProject("p-stopped", force: false) else {
            Issue.record("Expected plain delete to succeed for a truly stopped mission")
            return
        }
        #expect(plainResult.archivedMissions == ["m-stopped"])
    }

    @Test func refusedPlainDeleteRefreshesToForcedVariantAndOtherFailuresShowInline() async throws {
        var initial = MockData.overview(for: mac)
        for id in ["draft-email", "web-preview"] {
            initial.sessions[id]?.status = WireValue(.stopped)
        }
        let (host, connection) = try await started(initial)
        defer { Task { await host.stop() } }

        let before = host.projectDeleteSummary("runner-web")
        #expect(!before.force && before.button == "Delete Project" && before.chats == 2 && before.runningChats == 0)

        // Simulate a chat starting on the host after the confirmation opened, right before deleteProject(force: false) lands.
        await connection.beforeNextDelete { overview in
            overview.sessions["draft-email"]?.status = WireValue(.working)
        }

        let firstAttempt = await host.deleteProject("runner-web", force: false)
        #expect(firstAttempt == .needsForce)
        #expect(host.sidebarError == nil, "running refusal re-prompts instead of leaving an inline error")

        let retrySummary = host.projectDeleteSummary("runner-web", forceRetry: true)
        #expect(retrySummary.force && retrySummary.button == "Stop and Delete")
        #expect(retrySummary.runningChats == 1 && retrySummary.title == "Delete runner-web and stop 1 chat?")

        let forcedAttempt = await host.deleteProject("runner-web", force: true)
        guard case .deleted(let result) = forcedAttempt else {
            Issue.record("Expected forced delete to succeed, got \(forcedAttempt)")
            return
        }
        #expect(Set(result.archivedSessions) == ["draft-email", "web-preview"])
        #expect(host.overview?.projects.contains { $0.id == "runner-web" } == false)
        #expect(host.projectPaths["runner-web"] == nil)

        let missingAttempt = await host.deleteProject("nonexistent", force: false)
        #expect(missingAttempt == .failed("The project no longer exists."))
        #expect(host.sidebarError == "The project no longer exists.")
    }

    @Test func refusedPlainDeleteWithFailedOverviewKeepsForceUnofferedAndSetsRetryableError() async throws {
        var initial = MockData.overview(for: mac)
        for id in ["draft-email", "web-preview"] {
            initial.sessions[id]?.status = WireValue(.stopped)
        }
        let (host, connection) = try await started(initial)
        defer { Task { await host.stop() } }

        #expect(!host.projectDeleteSummary("runner-web").force)

        await connection.beforeNextDelete { overview in
            overview.sessions["draft-email"]?.status = WireValue(.working)
        }
        await connection.failNextOverview(.init(code: "timeout", message: "Request timed out"))

        let attempt = await host.deleteProject("runner-web", force: false)
        guard case .refreshFailed(let message) = attempt else {
            Issue.record("Expected .refreshFailed when overview refresh fails after running refusal, got \(attempt)")
            return
        }
        #expect(message.contains("Request timed out"))
        #expect(host.sidebarError == message)
        #expect(!host.projectDeleteSummary("runner-web").force, "force deletion stays unoffered until fresh overview arrives")

        let refreshed = await host.refreshOverviewAfterDeleteFailure()
        #expect(refreshed)
        #expect(host.sidebarError == nil)
        let freshSummary = host.projectDeleteSummary("runner-web")
        #expect(freshSummary.force && freshSummary.runningChats == 1)
        #expect(freshSummary.button == "Stop and Delete")
        #expect(freshSummary.title == "Delete runner-web and stop 1 chat?")
    }

    @Test func creatingRevealsProjectInProjectsViewAndDeletingClearsOpenState() async throws {
        let suite = "ProjectCreateDeleteRevealTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        let store = account.hosts
        defer { account.finish() }

        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        store.sidebarView = .active
        store.toggle(.projects, on: mac)
        #expect(!store.isOpen(.projects, on: mac))

        // Hold the overview push on createProject so we verify reveal state persists before overview includes it.
        await connection.setDeferCreateOverviewPush(true)
        var draft = NewProjectDraft()
        draft.selectFolder("/Users/demo/work")
        let createdID = try await host.createProject(draft)
        store.revealProject(createdID, on: mac)
        #expect(store.sidebarView == .projects)
        #expect(store.isOpen(.projects, on: mac))
        #expect(store.isProjectOpen(createdID, on: mac))

        await connection.update { _ in }
        store.rememberProjects(on: mac)
        #expect(store.isProjectOpen(createdID, on: mac), "rememberProjects keeps the newly created project expanded")

        // Deleting a different project keeps the created project expanded.
        let otherDelete = await host.deleteProject("social", force: false)
        if case .deleted = otherDelete {
            store.didDeleteProject("social", on: mac)
        } else {
            Issue.record("Expected social delete to succeed")
        }
        #expect(store.isProjectOpen(createdID, on: mac))

        // Deleting the created project removes its saved open entry.
        let createdDelete = await host.deleteProject(createdID, force: false)
        if case .deleted = createdDelete {
            store.didDeleteProject(createdID, on: mac)
        } else {
            Issue.record("Expected \(createdID) delete to succeed")
        }
        let persistedOpen = defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]]
        #expect(persistedOpen?[mac.rawValue]?["project:\(createdID)"] == nil)
    }

    @Test func browseLargeDirectoryUsesLazyRowsAndShowsSymlinkProjectDimming() async throws {
        let folders = (0..<700).map { String(format: "dir-%03d", $0) }
        let catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "",
            crews: [],
            projects: [.init(id: "dir-005", name: "dir-005", path: "/tmp/dir-005")],
            recentFolders: []
        )
        let pages: [String: Companion.FolderPage] = [
            "/private/tmp": .init(path: "/private/tmp", parent: "/private", folders: folders),
            "/private/tmp/dir-005": .init(path: "/private/tmp/dir-005", parent: "/private/tmp", folders: []),
        ]

        let (host, connection) = try await started()
        defer { Task { await host.stop() } }
        await connection.setCatalog(catalog)
        await connection.setHomeDirectory("/private/tmp", folderPages: pages)
        await connection.setCanonicalFolders(["/tmp": "/private/tmp"])
        _ = try await host.loadCatalog()
        await host.resolveProjectFolderAliases(for: catalog.projects.map(\.path))

        let resolvedChoices = ProjectFolderChoices.forHost(host, catalog: catalog)
        #expect(resolvedChoices.project(at: "/private/tmp/dir-005")?.id == "dir-005")
        #expect(resolvedChoices.project(at: "/private/tmp/dir-699") == nil)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prevKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack {
                BrowseProjectFoldersView(host: host, catalog: .constant(catalog), onChoose: { _ in })
            }
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            prevKeyWindow?.makeKey()
        }

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        func countViews(in root: UIView) -> Int {
            1 + root.subviews.reduce(0) { $0 + countViews(in: $1) }
        }

        var scrollView: UIScrollView?
        for _ in 0..<80 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            if let found = findScrollView(in: window), found.contentSize.height > 5_000 {
                scrollView = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let measured = try #require(scrollView)
        let initialViews = countViews(in: measured)
        #expect(measured.isScrollEnabled)
        #expect(measured.contentSize.height > 5_000, "expected lazy scroll height > 5000, got \(measured.contentSize.height), homeFolder=\(host.homeFolder ?? "nil")")
        #expect(initialViews > 5 && initialViews < 200, "LazyVStack should materialize only visible/buffered rows out of 700, got \(initialViews) UIViews")

        measured.setContentOffset(CGPoint(x: 0, y: max(0, measured.contentSize.height - measured.bounds.height)), animated: false)
        window.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        let scrolledViews = countViews(in: measured)
        #expect(scrolledViews < 250, "LazyVStack should keep materialized UIViews bounded after scrolling, got \(scrolledViews)")
    }

    @Test func resolveProjectFolderAliasesProcessesAllProjectsBeyond24WithBoundedConcurrency() async throws {
        var projects: [Companion.CatalogProject] = (0..<25).map { index in
            let name = String(format: "proj-%02d", index)
            return .init(id: name, name: name, path: "/Users/demo/\(name)")
        }
        projects.insert(.init(id: "missing", name: "missing", path: "/Users/demo/missing"), at: 2)
        projects.append(.init(id: "app", name: "app", path: "/Users/demo/link/app"))

        let catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [],
            activeAccount: "",
            crews: [],
            projects: projects,
            recentFolders: ["/Volumes/work/app", "/Users/demo/recent-only"]
        )

        var pages: [String: Companion.FolderPage] = [
            "/Users/demo": .init(path: "/Users/demo", parent: "/Users", folders: ["link", "recent-only"]),
            "/Volumes/work": .init(path: "/Volumes/work", parent: "/Volumes", folders: ["app"]),
            "/Volumes/work/app": .init(path: "/Volumes/work/app", parent: "/Volumes/work", folders: []),
        ]
        for index in 0..<25 {
            let name = String(format: "proj-%02d", index)
            pages["/Users/demo/\(name)"] = .init(path: "/Users/demo/\(name)", parent: "/Users/demo", folders: [])
        }

        let (host, connection) = try await started()
        defer { Task { await host.stop() } }
        await connection.setCatalog(catalog)
        await connection.setHomeDirectory("/Users/demo", folderPages: pages)
        await connection.setCanonicalFolders(["/Users/demo/link": "/Volumes/work"])
        await connection.setFolderRequestDelay(.milliseconds(10))
        _ = try await host.loadCatalog()

        // Exactly one pass must resolve projects past index 24 without discarding tail entries.
        await host.resolveProjectFolderAliases(for: catalog.projects.map(\.path))

        let choices = ProjectFolderChoices.forHost(host, catalog: catalog)
        #expect(choices.project(at: "/Volumes/work/app")?.id == "app")
        #expect(choices.isProjectFolder("/Volumes/work/app"))
        #expect(choices.recentFolders == ["/Users/demo/recent-only"])

        let maxConcurrent = await connection.maxConcurrentFolderRequests
        #expect(maxConcurrent >= 2 && maxConcurrent <= 8)
    }
}
