import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@Suite(.serialized)
@MainActor
struct NewSessionPickersTests {
    private let mac = MockData.mac

    private func sampleCatalog() -> Companion.Catalog {
        let claude = Companion.CatalogRuntime(
            name: "claude",
            label: "Claude Code",
            available: true,
            nativeFork: true,
            defaultModel: nil,
            defaultEffort: nil,
            models: [
                .init(value: "claude-opus-4-6", label: "Opus", supportedEfforts: nil),
                .init(value: "claude-sonnet-4-6", label: "Sonnet", supportedEfforts: nil),
            ],
            efforts: [],
            speeds: []
        )
        let codex = Companion.CatalogRuntime(
            name: "codex",
            label: "Codex",
            available: true,
            nativeFork: true,
            defaultModel: nil,
            defaultEffort: nil,
            models: [
                .init(value: "o3", label: "o3", supportedEfforts: nil),
                .init(value: "gpt-5", label: "GPT-5", supportedEfforts: nil),
            ],
            efforts: [],
            speeds: []
        )
        let pi = Companion.CatalogRuntime(
            name: "pi",
            label: "pi",
            available: true,
            nativeFork: false,
            defaultModel: nil,
            defaultEffort: nil,
            models: [],
            efforts: [],
            speeds: []
        )
        return Companion.Catalog(
            roles: [
                .init(id: "architect", name: "Architect", handle: "architect", runtime: "claude", model: "claude-opus-4-6", effort: nil, speed: nil),
                .init(id: "reviewer", name: "Code Reviewer", handle: "reviewer", runtime: "codex", model: "o3", effort: nil, speed: nil),
                .init(id: "coder", name: "Coder", handle: "coder", runtime: "claude", model: "claude-opus-4-6", effort: nil, speed: nil),
                .init(id: "design", name: "Design Reviewer", handle: "design", runtime: "claude", model: "claude-sonnet-4-6", effort: nil, speed: nil),
                .init(id: "docs", name: "Docs Writer", handle: "docs", runtime: "codex", model: "gpt-5", effort: nil, speed: nil),
                .init(id: "qa", name: "iOS QA", handle: "qa", runtime: "pi", model: nil, effort: nil, speed: nil),
                .init(id: "review-lead", name: "PR Review Lead", handle: "@review-lead", runtime: "claude", model: "claude-opus-4-6", effort: nil, speed: nil),
            ],
            runtimes: [claude, codex, pi],
            accounts: [.init(id: "default", name: "Default")],
            activeAccount: "default",
            crews: [
                .init(id: "claude-pair", name: "claude pair", slots: [.init(handle: "coder", role: "coder", lead: true), .init(handle: "reviewer", role: "reviewer", lead: false)]),
                .init(id: "claude-trio", name: "claude trio", slots: [.init(handle: "coder", role: "coder", lead: true), .init(handle: "reviewer", role: "reviewer", lead: false), .init(handle: "qa", role: "qa", lead: false)]),
                .init(id: "codex-trio", name: "codex trio", slots: [.init(handle: "coder", role: "coder", lead: true), .init(handle: "reviewer", role: "reviewer", lead: false), .init(handle: "qa", role: "qa", lead: false)]),
                .init(id: "docs-review", name: "docs review", slots: [.init(handle: "writer", role: "docs", lead: true), .init(handle: "editor", role: "reviewer", lead: false)]),
                .init(id: "ios-release", name: "ios release", slots: [.init(handle: "coder", role: "coder", lead: true), .init(handle: "qa", role: "qa", lead: false), .init(handle: "docs", role: "docs", lead: false)]),
                .init(id: "research", name: "research crew", slots: [.init(handle: "lead", role: "architect", lead: true), .init(handle: "analyst", role: "docs", lead: false)]),
            ],
            projects: [
                .init(id: "docs-site", name: "docs-site", path: "/Users/demo/repos/team/docs-site"),
                .init(id: "manual", name: "manual", path: "/Users/demo/repos/example/manual"),
                .init(id: "quill", name: "quill", path: "/Users/demo/repos/example/quill"),
                .init(id: "runner", name: "runner", path: "/Users/demo/repos/example/runner"),
                .init(id: "runner-ios", name: "runner-ios", path: "/Users/demo/repos/example/runner-ios"),
                .init(id: "sample-api", name: "sample-api", path: "/Users/demo/repos/team/sample-api"),
            ],
            recentFolders: [
                "/Users/demo/repos/example/runner",
                "/Users/demo/repos/example/runner/",
                "/Users/demo/repos/runner/.worktrees/90-pill",
                "/Users/demo/Downloads/talk-slides",
                "/Users/demo/Downloads/talk-slides/",
                "/tmp/scratch",
            ]
        )
    }

    private func started(
        catalog: Companion.Catalog? = nil,
        features: [String] = MockConnection.features
    ) async throws -> (host: HostStore, connection: MockConnection) {
        let connection = MockConnection(overview: MockData.overview(for: mac), features: features)
        if let catalog {
            await connection.setCatalog(catalog)
        }
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        for _ in 0..<200 where host.state != .connected || host.overview == nil || host.features != Set(features) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return (host, connection)
    }

    @Test func projectRoleFolderAndCrewSearchFiltersCaseInsensitivelyAcrossMetadata() {
        let catalog = sampleCatalog()
        let home = "/Users/demo"

        // Projects match name, raw path, and compacted ~ path.
        let projects = NewSessionPickerCatalog.projects(in: catalog)
        #expect(NewSessionPickerCatalog.filterProjects(projects, query: "  ", home: home).count == 6)
        #expect(NewSessionPickerCatalog.filterProjects(projects, query: "QUILL", home: home).map(\.id) == ["quill"])
        #expect(NewSessionPickerCatalog.filterProjects(projects, query: "/Users/demo/repos/team", home: home).map(\.id) == ["docs-site", "sample-api"])
        #expect(NewSessionPickerCatalog.filterProjects(projects, query: "~/repos/example/runner-i", home: home).map(\.id) == ["runner-ios"])
        #expect(NewSessionPickerCatalog.filterProjects(projects, query: "nonexistent", home: home).isEmpty)

        // Roles match name, handle (with or without @), runtime name/label, and model value/label.
        let roles = NewSessionPickerCatalog.roles(in: catalog)
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "REV").map(\.id) == ["reviewer", "design", "review-lead"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "@CODER").map(\.id) == ["coder"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "@review-lead").map(\.id) == ["review-lead"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "Claude Code").map(\.id) == ["architect", "coder", "design", "review-lead"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "codex").map(\.id) == ["reviewer", "docs"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "sonnet").map(\.id) == ["design"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "GPT-5").map(\.id) == ["docs"])
        #expect(NewSessionPickerCatalog.filterRoles(roles, in: catalog, query: "terraform").isEmpty)

        // Role subtitle formats @handle · Runtime [· Model] without doubling @.
        #expect(NewSessionPickerCatalog.roleSubtitle(roles[2], in: catalog) == "@coder · Claude Code · Opus")
        #expect(NewSessionPickerCatalog.roleSubtitle(roles[5], in: catalog) == "@qa · pi")
        #expect(NewSessionPickerCatalog.roleSubtitle(roles[6], in: catalog) == "@review-lead · Claude Code · Opus")

        // Folders deduplicate recentFolders against project paths and search raw path, compacted path, and project name.
        let sections = NewSessionPickerCatalog.folderSections(catalog: catalog)
        #expect(sections.recent.map(\.path) == [
            "/Users/demo/repos/runner/.worktrees/90-pill",
            "/Users/demo/Downloads/talk-slides",
            "/tmp/scratch",
        ])
        #expect(sections.projects.count == 6)
        #expect(NewSessionPickerCatalog.filterFolders(recent: sections.recent, projects: sections.projects, query: "talk-slides", home: home).map(\.path) == ["/Users/demo/Downloads/talk-slides"])
        #expect(NewSessionPickerCatalog.filterFolders(recent: sections.recent, projects: sections.projects, query: "~/repos/team", home: home).map(\.projectID) == ["docs-site", "sample-api"])
        #expect(NewSessionPickerCatalog.filterFolders(recent: sections.recent, projects: sections.projects, query: "QUILL", home: home).map(\.projectID) == ["quill"])
        #expect(NewSessionPickerCatalog.filterFolders(recent: sections.recent, projects: sections.projects, query: "/Users/demo/Downloads", home: home).map(\.path) == ["/Users/demo/Downloads/talk-slides"])
        #expect(NewSessionPickerCatalog.filterFolders(recent: sections.recent, projects: sections.projects, query: "missing-dir", home: home).isEmpty)

        // Crews match crew name and slot handles with or without @, and format inline slot summaries.
        let crews = NewSessionPickerCatalog.crews(in: catalog)
        #expect(NewSessionPickerCatalog.crewSlotsSummary(crews[2].slots) == "@coder (lead) · @reviewer · @qa")
        #expect(NewSessionPickerCatalog.filterCrews(crews, query: "TRIO").map(\.id) == ["claude-trio", "codex-trio"])
        #expect(NewSessionPickerCatalog.filterCrews(crews, query: "@analyst").map(\.id) == ["research"])
        #expect(NewSessionPickerCatalog.filterCrews(crews, query: "editor").map(\.id) == ["docs-review"])
        #expect(NewSessionPickerCatalog.filterCrews(crews, query: "terraform").isEmpty)
    }

    @Test func recencyTracksPerComputerLRUCappedAtThreePrunesRemovedIDsAndGatesOnSixPlusItems() {
        let suite = "NewSessionPickerRecencyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let recency = NewSessionPickerRecency(defaults: defaults)
        let catalog = sampleCatalog()
        let projectIDs = Set(catalog.projects.map(\.id))
        let roleIDs = Set(catalog.roles.map(\.id))
        let crewIDs = Set(catalog.crews.map(\.id))

        // Empty sentinels are ignored.
        recency.record(id: "", computerID: "mac", kind: .project)
        recency.record(id: "   ", computerID: "mac", kind: .role)
        #expect(recency.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs).isEmpty)
        #expect(recency.recentIDs(computerID: "mac", kind: .role, validIDs: roleIDs).isEmpty)

        // LRU ordering, promotion without duplicates, and cap at 3.
        recency.record(id: "quill", computerID: "mac", kind: .project)
        recency.record(id: "manual", computerID: "mac", kind: .project)
        recency.record(id: "runner", computerID: "mac", kind: .project)
        recency.record(id: "manual", computerID: "mac", kind: .project)
        #expect(recency.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["manual", "runner", "quill"])

        recency.record(id: "runner-ios", computerID: "mac", kind: .project)
        #expect(recency.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["runner-ios", "manual", "runner"])

        // Isolated per computer and persists across instances.
        recency.record(id: "docs-site", computerID: "studio", kind: .project)
        let reloaded = NewSessionPickerRecency(defaults: defaults)
        #expect(reloaded.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["runner-ios", "manual", "runner"])
        #expect(reloaded.recentIDs(computerID: "studio", kind: .project, validIDs: projectIDs) == ["docs-site"])

        // recordStart captures kind-appropriate fields and ignores empty sentinels.
        let chatDraft = NewSessionDraft(kind: .chat, runtime: "claude", role: "coder", project: "runner")
        reloaded.recordStart(draft: chatDraft, computerID: "mac")
        #expect(reloaded.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["runner", "runner-ios", "manual"])
        #expect(reloaded.recentIDs(computerID: "mac", kind: .role, validIDs: roleIDs) == ["coder"])

        let missionDraft = NewSessionDraft(kind: .mission, crew: "codex-trio", goal: "Ship it", project: "")
        reloaded.recordStart(draft: missionDraft, computerID: "mac")
        #expect(reloaded.recentIDs(computerID: "mac", kind: .crew, validIDs: crewIDs) == ["codex-trio"])
        #expect(reloaded.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["runner", "runner-ios", "manual"])

        let terminalDraft = NewSessionDraft(kind: .terminal, role: "ignored", crew: "ignored", project: "quill")
        reloaded.recordStart(draft: terminalDraft, computerID: "mac")
        #expect(reloaded.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["quill", "runner", "runner-ios"])
        #expect(reloaded.recentIDs(computerID: "mac", kind: .role, validIDs: roleIDs) == ["coder"])
        #expect(reloaded.recentIDs(computerID: "mac", kind: .crew, validIDs: crewIDs) == ["codex-trio"])

        // Pruning drops catalog IDs that no longer exist.
        var shrunk = catalog
        shrunk.projects.removeAll { $0.id == "runner" }
        #expect(reloaded.recentIDs(computerID: "mac", kind: .project, validIDs: Set(shrunk.projects.map(\.id))) == ["quill", "runner-ios"])
        reloaded.prune(computerID: "mac", catalog: shrunk)
        #expect(reloaded.recentIDs(computerID: "mac", kind: .project, validIDs: projectIDs) == ["quill", "runner-ios"])

        // RECENT section gating: count > 5, >= 1 valid recent, and empty trimmed query.
        #expect(!NewSessionPickerRecency.showsRecentSection(catalogCount: 5, recentCount: 2, query: ""))
        #expect(!NewSessionPickerRecency.showsRecentSection(catalogCount: 6, recentCount: 0, query: ""))
        #expect(!NewSessionPickerRecency.showsRecentSection(catalogCount: 6, recentCount: 2, query: "run"))
        #expect(NewSessionPickerRecency.showsRecentSection(catalogCount: 6, recentCount: 1, query: ""))
        #expect(NewSessionPickerRecency.showsRecentSection(catalogCount: 6, recentCount: 1, query: "   "))
    }

    @Test func draftSideEffectsAndDetentMappingsMatchSpec() {
        let catalog = sampleCatalog()

        // Project selection updates folder to project path (and clears on No project); re-selecting same keeps custom folder.
        var draft = NewSessionDraft(kind: .chat, runtime: "claude")
        draft.selectProject("runner", in: catalog)
        #expect(draft.project == "runner" && draft.folder == "/Users/demo/repos/example/runner")
        draft.folder = "/tmp/custom"
        draft.selectProject("runner", in: catalog)
        #expect(draft.folder == "/tmp/custom")
        draft.selectProject("", in: catalog)
        #expect(draft.project.isEmpty && draft.folder.isEmpty)

        // Role selection sets runtime and resets model/effort/speed; clearing role resets model/effort/speed and keeps runtime.
        draft.model = "claude-sonnet-4-6"
        draft.effort = "high"
        draft.speed = "fast"
        draft.selectRole("reviewer", in: catalog)
        #expect(draft.role == "reviewer" && draft.runtime == "codex" && draft.model.isEmpty && draft.effort.isEmpty && draft.speed.isEmpty)
        draft.model = "o3"
        draft.effort = "medium"
        draft.speed = "standard"
        draft.selectRole("", in: catalog)
        #expect(draft.role.isEmpty && draft.runtime == "codex" && draft.model.isEmpty && draft.effort.isEmpty && draft.speed.isEmpty)

        // Runtime change resets model, effort, and speed.
        draft.model = "o3"
        draft.effort = "high"
        draft.speed = "fast"
        draft.selectRuntime("claude")
        #expect(draft.runtime == "claude" && draft.model.isEmpty && draft.effort.isEmpty && draft.speed.isEmpty)

        // Detents expand to .large on push, stay .large on nested push/pop, and restore starting detent on pop to root.
        #expect(NewSessionSheet.startingDetent(for: .chat) == .medium)
        #expect(NewSessionSheet.startingDetent(for: .mission) == .fraction(0.75))
        #expect(NewSessionSheet.startingDetent(for: .terminal) == .fraction(0.3))
        for kind in NewSessionKind.allCases {
            let start = NewSessionSheet.startingDetent(for: kind)
            let pushed = NewSessionSheet.nextDetent(for: kind, current: start, oldPathCount: 0, newPathCount: 1)
            #expect(pushed == .large)
            let nested = NewSessionSheet.nextDetent(for: kind, current: pushed, oldPathCount: 1, newPathCount: 2)
            #expect(nested == .large)
            let poppedToFirst = NewSessionSheet.nextDetent(for: kind, current: nested, oldPathCount: 2, newPathCount: 1)
            #expect(poppedToFirst == .large)
            let poppedToRoot = NewSessionSheet.nextDetent(for: kind, current: poppedToFirst, oldPathCount: 1, newPathCount: 0)
            #expect(poppedToRoot == start)
        }

        // Default folder selection detects empty string, project path match, and symlink alias match.
        let runner = catalog.projects.first { $0.id == "runner" }
        #expect(NewSessionPickerCatalog.isDefaultFolderSelected(draftFolder: "", selectedProject: runner))
        #expect(NewSessionPickerCatalog.isDefaultFolderSelected(draftFolder: "/Users/demo/repos/example/runner/", selectedProject: runner))
        #expect(NewSessionPickerCatalog.isDefaultFolderSelected(
            draftFolder: "/Volumes/storage/repos/example/runner",
            selectedProject: runner,
            folderAliases: ["/Users/demo/repos": "/Volumes/storage/repos"]
        ))
        #expect(!NewSessionPickerCatalog.isDefaultFolderSelected(draftFolder: "/tmp/scratch", selectedProject: runner))
        #expect(!NewSessionPickerCatalog.isDefaultFolderSelected(draftFolder: "/tmp/scratch", selectedProject: nil))
    }

    @Test func hostedPickersAndNewSessionSheetVerifyRecencyBrowseSplitPaneReadOnlyAndHomeLoad() async throws {
        let suite = "HostedNewSessionPickersTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = sampleCatalog()
        let (host, connection) = try await started(catalog: catalog)
        defer { Task { await host.stop() } }
        let recency = NewSessionPickerRecency(defaults: defaults)
        recency.record(id: "runner", computerID: host.computer.id, kind: .project)
        recency.record(id: "coder", computerID: host.computer.id, kind: .role)
        recency.record(id: "codex-trio", computerID: host.computer.id, kind: .crew)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.windowLevel = .normal - 1
        defer { window.isHidden = true; window.rootViewController = nil }

        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func findElements(in root: UIView) -> [String: NSObject] {
            var found: [String: NSObject] = [:]
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                if let element = node as? NSObject {
                    if element.responds(to: idSelector),
                       let id = element.value(forKey: "accessibilityIdentifier") as? String, !id.isEmpty {
                        found[id] = element
                    }
                    if let children = element.accessibilityElements {
                        for child in children { walk(child) }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews { walk(sub) }
                }
            }
            walk(root)
            return found
        }
        func mount<V: View>(_ view: V, waitMs: Int = 80) async throws -> [String: NSObject] {
            let controller = UIHostingController(rootView: view)
            window.rootViewController = controller
            window.isHidden = false
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(waitMs))
            controller.view.layoutIfNeeded()
            return findElements(in: controller.view)
        }

        // 1. Standalone New chat loads catalog + homeFolder, compacts folder path, and exposes push buttons.
        let chatElements = try await mount(
            NewSessionSheet(
                host: host,
                kind: .chat,
                project: "runner",
                grid: TerminalGrid(columns: 80, rows: 24),
                recency: recency,
                started: { _ in }
            ),
            waitMs: 160
        )
        #expect(host.homeFolder == "/Users/demo")
        #expect(chatElements["new.project"]?.accessibilityTraits.contains(.button) == true)
        #expect(chatElements["new.role"]?.accessibilityTraits.contains(.button) == true)
        #expect(chatElements["new.folder"]?.accessibilityTraits.contains(.button) == true)
        #expect(chatElements["new.folder"]?.accessibilityValue == "~/repos/example/runner")

        // 2. Split-pane New chat keeps Project read-only (non-button) while Role and Folder remain interactive buttons.
        let splitTab = try #require(host.overview?.tabs.first { $0.id == "quill-index" })
        let splitElements = try await mount(
            NewSessionSheet(
                host: host,
                kind: .chat,
                project: "quill",
                initialFolder: "/Users/demo/repos/example/quill",
                grid: TerminalGrid(columns: 80, rows: 24),
                splitTarget: SplitSessionTarget(tab: splitTab, beside: "quill-index"),
                recency: recency,
                started: { _ in }
            ),
            waitMs: 160
        )
        let splitProject = try #require(splitElements["new.project"])
        #expect(!splitProject.accessibilityTraits.contains(.button), "Split-pane Project row must stay read-only")
        #expect(splitProject.accessibilityValue == "quill")
        #expect(splitElements["new.role"]?.accessibilityTraits.contains(.button) == true)
        #expect(splitElements["new.folder"]?.accessibilityTraits.contains(.button) == true)

        // 3. Pushed Project picker shows No project, RECENT (>5 gate), ALL PROJECTS, and selected checkmark in both sections.
        let projectElements = try await mount(NavigationStack {
            NewSessionProjectPickerView(
                host: host,
                catalog: catalog,
                selectedProjectID: "runner",
                recency: recency,
                onSelect: { _ in }
            )
        })
        #expect(projectElements["new.picker.project.search"] != nil)
        #expect(projectElements["new.picker.project.none"] != nil)
        #expect(projectElements["new.picker.project.recent.runner"]?.accessibilityValue == "Selected")
        #expect(projectElements["new.picker.project.row.runner"]?.accessibilityValue == "Selected")

        // Pinned sentinels stay outside the results UIScrollView so scrolling long lists cannot hide them.
        func findScrollViews(in root: UIView) -> [UIScrollView] {
            var result: [UIScrollView] = []
            if let sv = root as? UIScrollView { result.append(sv) }
            for sub in root.subviews { result.append(contentsOf: findScrollViews(in: sub)) }
            return result
        }
        func scrollViewElementIDs(in root: UIView) -> Set<String> {
            var ids = Set<String>()
            for sv in findScrollViews(in: root) {
                ids.formUnion(findElements(in: sv).keys)
            }
            return ids
        }
        let pinnedProjectVC = UIHostingController(rootView: NavigationStack {
            NewSessionProjectPickerView(host: host, catalog: catalog, selectedProjectID: "runner", recency: recency, onSelect: { _ in })
        })
        window.rootViewController = pinnedProjectVC
        window.isHidden = false
        pinnedProjectVC.view.frame = window.bounds
        pinnedProjectVC.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        pinnedProjectVC.view.layoutIfNeeded()
        #expect(findElements(in: pinnedProjectVC.view)["new.picker.project.none"] != nil)
        #expect(!scrollViewElementIDs(in: pinnedProjectVC.view).contains("new.picker.project.none"))
        #expect(scrollViewElementIDs(in: pinnedProjectVC.view).contains("new.picker.project.row.runner"))

        let pinnedRoleVC = UIHostingController(rootView: NavigationStack {
            NewSessionRolePickerView(host: host, catalog: catalog, selectedRoleID: "coder", recency: recency, onSelect: { _ in })
        })
        window.rootViewController = pinnedRoleVC
        pinnedRoleVC.view.frame = window.bounds
        pinnedRoleVC.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        pinnedRoleVC.view.layoutIfNeeded()
        #expect(findElements(in: pinnedRoleVC.view)["new.picker.role.none"] != nil)
        #expect(!scrollViewElementIDs(in: pinnedRoleVC.view).contains("new.picker.role.none"))

        let pinnedFolderVC = UIHostingController(rootView: NavigationStack {
            NewSessionFolderPickerView(host: host, catalog: catalog, selectedProjectID: "runner", selectedFolder: "/Users/demo/repos/example/runner", onSelect: { _ in }, onBrowse: {})
        })
        window.rootViewController = pinnedFolderVC
        pinnedFolderVC.view.frame = window.bounds
        pinnedFolderVC.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        pinnedFolderVC.view.layoutIfNeeded()
        #expect(findElements(in: pinnedFolderVC.view)["new.picker.folder.default"] != nil)
        #expect(!scrollViewElementIDs(in: pinnedFolderVC.view).contains("new.picker.folder.default"))

        // Short catalog (<= 5 items) suppresses RECENT even when recency has stored IDs.
        var shortCatalog = catalog
        shortCatalog.projects = Array(catalog.projects.prefix(5))
        let shortProjectElements = try await mount(NavigationStack {
            NewSessionProjectPickerView(
                host: host,
                catalog: shortCatalog,
                selectedProjectID: "runner",
                recency: recency,
                onSelect: { _ in }
            )
        })
        #expect(shortProjectElements["new.picker.project.recent.runner"] == nil)
        #expect(shortProjectElements["new.picker.project.row.runner"]?.accessibilityValue == "Selected")

        // New mission and New terminal expose searchable push rows too.
        let missionElements = try await mount(
            NewSessionSheet(
                host: host,
                kind: .mission,
                project: "runner",
                grid: TerminalGrid(columns: 80, rows: 24),
                recency: recency,
                started: { _ in }
            ),
            waitMs: 160
        )
        #expect(missionElements["new.crew"]?.accessibilityTraits.contains(.button) == true)
        #expect(missionElements["new.project"]?.accessibilityTraits.contains(.button) == true)
        #expect(missionElements["new.folder"]?.accessibilityTraits.contains(.button) == true)

        let terminalElements = try await mount(
            NewSessionSheet(
                host: host,
                kind: .terminal,
                project: "runner",
                grid: TerminalGrid(columns: 80, rows: 24),
                recency: recency,
                started: { _ in }
            ),
            waitMs: 160
        )
        #expect(terminalElements["new.project"]?.accessibilityTraits.contains(.button) == true)
        #expect(terminalElements["new.folder"]?.accessibilityTraits.contains(.button) == true)

        // 4. Pushed Role picker shows None, RECENT + ALL ROLES (>5 gate), and selected state in both.
        let roleElements = try await mount(NavigationStack {
            NewSessionRolePickerView(
                host: host,
                catalog: catalog,
                selectedRoleID: "coder",
                recency: recency,
                onSelect: { _ in }
            )
        })
        #expect(roleElements["new.picker.role.search"] != nil)
        #expect(roleElements["new.picker.role.none"] != nil)
        #expect(roleElements["new.picker.role.recent.coder"]?.accessibilityValue == "Selected")
        #expect(roleElements["new.picker.role.row.coder"]?.accessibilityValue == "Selected")

        // 5. Pushed Crew picker has no None card, shows RECENT + ALL CREWS (>5 gate), and selected state in both.
        let crewElements = try await mount(NavigationStack {
            NewSessionCrewPickerView(
                host: host,
                catalog: catalog,
                selectedCrewID: "codex-trio",
                recency: recency,
                onSelect: { _ in }
            )
        })
        #expect(crewElements["new.picker.crew.search"] != nil)
        #expect(crewElements["new.picker.crew.none"] == nil)
        #expect(crewElements["new.picker.crew.recent.codex-trio"]?.accessibilityValue == "Selected")
        #expect(crewElements["new.picker.crew.row.codex-trio"]?.accessibilityValue == "Selected")

        // 6. Pushed Folder picker shows Default folder, deduplicated recent/project folders, and Browse when connected.
        let folderElements = try await mount(NavigationStack {
            NewSessionFolderPickerView(
                host: host,
                catalog: catalog,
                selectedProjectID: "runner",
                selectedFolder: "/Users/demo/repos/example/runner",
                onSelect: { _ in },
                onBrowse: {}
            )
        })
        #expect(folderElements["new.picker.folder.search"] != nil)
        #expect(folderElements["new.picker.folder.default"]?.accessibilityValue == "Selected")
        #expect(folderElements["new.picker.folder.recent.~/repos/example/runner"] == nil, "Project path must be deduplicated from Recent folders")
        #expect(folderElements["new.picker.folder.recent.~/Downloads/talk-slides"] != nil)
        #expect(folderElements["new.picker.folder.project.runner"]?.accessibilityValue != "Selected")
        #expect(folderElements["new.picker.folder.browse"] != nil)

        // When host disconnects, Browse hides.
        await connection.state(.reconnecting)
        let offlineFolderElements = try await mount(NavigationStack {
            NewSessionFolderPickerView(
                host: host,
                catalog: catalog,
                selectedProjectID: "runner",
                selectedFolder: "/Users/demo/repos/example/runner",
                onSelect: { _ in },
                onBrowse: {}
            )
        })
        #expect(offlineFolderElements["new.picker.folder.browse"] == nil)
    }

    @Test func submitStartRecordsRecencyOnConfirmedStartAndPlacementFailureWithoutRepromotingOnRetry() async throws {
        let suite = "NewSessionSubmitRecencyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = sampleCatalog()
        let (host, connection) = try await started(catalog: catalog)
        defer { Task { await host.stop() } }
        let recency = NewSessionPickerRecency(defaults: defaults)
        let projectIDs = Set(catalog.projects.map(\.id))
        let roleIDs = Set(catalog.roles.map(\.id))
        let grid = TerminalGrid(columns: 80, rows: 24)

        // 1. Genuine start failure writes nothing to recency.
        let failedDraft = NewSessionDraft(kind: .chat, runtime: "claude", role: "architect", project: "quill")
        await connection.setFailure(ServiceFailure(code: "failed", message: "Start refused"))
        var recordedFailed = false
        let failedResult = await NewSessionSheet.submitStart(
            draft: failedDraft,
            host: host,
            grid: grid,
            splitTarget: nil,
            pendingPlacement: nil,
            recency: recency,
            recordedRecency: &recordedFailed
        )
        guard case .failed("Start refused") = failedResult else {
            Issue.record("Expected genuine start failure, got \(failedResult)")
            return
        }
        #expect(!recordedFailed)
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .project, validIDs: projectIDs).isEmpty)
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .role, validIDs: roleIDs).isEmpty)
        await connection.setFailure(nil)

        // 2. Confirmed start + failed placement records recency immediately so dismissing keeps it in RECENT.
        let partialDraft = NewSessionDraft(kind: .chat, runtime: "claude", role: "coder", project: "quill")
        await connection.failNextLayout()
        var recordedPartial = false
        let partialResult = await NewSessionSheet.submitStart(
            draft: partialDraft,
            host: host,
            grid: grid,
            splitTarget: nil,
            pendingPlacement: nil,
            recency: recency,
            recordedRecency: &recordedPartial
        )
        guard case .needsPlacementRetry(let placement, _) = partialResult else {
            Issue.record("Expected placement retry after failed layout, got \(partialResult)")
            return
        }
        #expect(recordedPartial)
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .project, validIDs: projectIDs) == ["quill"])
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .role, validIDs: roleIDs) == ["coder"])

        // 3. Another start promotes ahead of it; retrying placement must NOT re-promote the earlier start.
        recency.record(id: "manual", computerID: host.computer.id, kind: .project)
        recency.record(id: "reviewer", computerID: host.computer.id, kind: .role)
        let retryResult = await NewSessionSheet.submitStart(
            draft: partialDraft,
            host: host,
            grid: grid,
            splitTarget: nil,
            pendingPlacement: placement,
            recency: recency,
            recordedRecency: &recordedPartial
        )
        guard case .completed = retryResult else {
            Issue.record("Expected placement retry to complete, got \(retryResult)")
            return
        }
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .project, validIDs: projectIDs) == ["manual", "quill"])
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .role, validIDs: roleIDs) == ["reviewer", "coder"])

        // 4. Split-pane start with failed placement also records recency once.
        let splitTab = try #require(host.overview?.tabs.first { $0.id == "shortcuts" })
        let splitDraft = NewSessionDraft(kind: .chat, runtime: "codex", role: "docs", project: "runner")
        await connection.failNextLayout()
        var recordedSplit = false
        let splitPartial = await NewSessionSheet.submitStart(
            draft: splitDraft,
            host: host,
            grid: grid,
            splitTarget: SplitSessionTarget(tab: splitTab, beside: "shortcuts"),
            pendingPlacement: nil,
            recency: recency,
            recordedRecency: &recordedSplit
        )
        guard case .needsPlacementRetry = splitPartial else {
            Issue.record("Expected split placement retry, got \(splitPartial)")
            return
        }
        #expect(recordedSplit)
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .project, validIDs: projectIDs) == ["runner", "manual", "quill"])
        #expect(recency.recentIDs(computerID: host.computer.id, kind: .role, validIDs: roleIDs) == ["docs", "reviewer", "coder"])
    }

    @Test func heldFoldersRequestDoesNotBlockCatalogLoadingOrStartButton() async throws {
        let catalog = sampleCatalog()
        let (host, connection) = try await started(catalog: catalog)
        defer { Task { await host.stop() } }

        await connection.hold("folders")

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.windowLevel = .normal - 1
        defer { window.isHidden = true; window.rootViewController = nil }

        let controller = UIHostingController(rootView: NewSessionSheet(
            host: host,
            kind: .chat,
            project: "runner",
            grid: TerminalGrid(columns: 80, rows: 24),
            started: { _ in }
        ))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func findElement(_ targetID: String, in root: UIView) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let element = node as? NSObject {
                    if element.responds(to: idSelector),
                       let id = element.value(forKey: "accessibilityIdentifier") as? String,
                       id == targetID {
                        return element
                    }
                    if let children = element.accessibilityElements {
                        for child in children {
                            if let found = walk(child) { return found }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews {
                        if let found = walk(sub) { return found }
                    }
                }
                return nil
            }
            return walk(root)
        }

        // Wait until the folders RPC is held AND catalog UI is published while folders is still in flight.
        for _ in 0..<80 where await connection.held == nil || findElement("new.folder", in: controller.view) == nil {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await connection.held != nil, "folders request should still be held")
        #expect(host.homeFolder == nil)
        #expect(findElement("new.folder", in: controller.view) != nil, "Catalog must publish while folders is still held")
        let startButton = try #require(findElement("new.start", in: controller.view))
        #expect(!startButton.accessibilityTraits.contains(.notEnabled), "Start must be enabled as soon as catalog returns")

        // Releasing folders updates observable host.homeFolder asynchronously.
        await connection.release()
        for _ in 0..<80 where host.homeFolder == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(host.homeFolder == "/Users/demo")
    }

    @Test func pushedPickersRenderAccentBackButtonAndPreserveSwipeBackWithoutTouchingSharedDelegate() async throws {
        let catalog = sampleCatalog()
        let (host, _) = try await started(catalog: catalog)
        defer { Task { await host.stop() } }

        let outerNav = UINavigationController(rootViewController: UIViewController())
        SwipeBackDelegate.shared.attach(to: outerNav)
        defer {
            if let pop = outerNav.interactivePopGestureRecognizer, pop.delegate === SwipeBackDelegate.shared {
                pop.delegate = nil
            }
            SwipeBackDelegate.shared.navigation = nil
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.windowLevel = .normal - 1
        defer { window.isHidden = true; window.rootViewController = nil }

        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func findButton(_ targetID: String, in root: UIView) -> UIView? {
            if root.accessibilityIdentifier == targetID { return root }
            for sub in root.subviews {
                if let found = findButton(targetID, in: sub) { return found }
            }
            return nil
        }
        func findElement(_ targetID: String, in root: UIView) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let element = node as? NSObject {
                    if element.responds(to: idSelector),
                       let id = element.value(forKey: "accessibilityIdentifier") as? String,
                       id == targetID {
                        return element
                    }
                    if let children = element.accessibilityElements {
                        for child in children {
                            if let found = walk(child) { return found }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews {
                        if let found = walk(sub) { return found }
                    }
                }
                return nil
            }
            return walk(root)
        }

        let pickers: [(kindID: String, view: AnyView)] = [
            ("project", AnyView(NewSessionProjectPickerView(host: host, catalog: catalog, selectedProjectID: "runner", recency: NewSessionPickerRecency()) { _ in })),
            ("role", AnyView(NewSessionRolePickerView(host: host, catalog: catalog, selectedRoleID: "coder", recency: NewSessionPickerRecency()) { _ in })),
            ("folder", AnyView(NewSessionFolderPickerView(host: host, catalog: catalog, selectedProjectID: "runner", selectedFolder: "", onSelect: { _ in }, onBrowse: {}))),
            ("crew", AnyView(NewSessionCrewPickerView(host: host, catalog: catalog, selectedCrewID: "claude-trio", recency: NewSessionPickerRecency()) { _ in })),
        ]

        for picker in pickers {
            let rootVC = UIViewController()
            let pushedVC = UIHostingController(rootView: picker.view)
            let sheetNav = UINavigationController(rootViewController: rootVC)
            sheetNav.pushViewController(pushedVC, animated: false)
            window.rootViewController = sheetNav
            window.isHidden = false
            sheetNav.view.frame = window.bounds
            sheetNav.view.setNeedsLayout()
            sheetNav.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            sheetNav.view.layoutIfNeeded()

            // System back button is hidden in favor of the custom accent "‹ Back" button.
            #expect(pushedVC.navigationItem.hidesBackButton, "Expected hidesBackButton for \(picker.kindID)")
            let backID = "new.picker.\(picker.kindID).back"
            let backElement = try #require(
                findElement(backID, in: sheetNav.view) ?? findButton(backID, in: sheetNav.view),
                "Expected custom Back button \(backID)"
            )
            #expect(backElement.accessibilityLabel == "Back")

            // Interactive pop gesture is enabled on the sheet's navigation controller without overwriting SwipeBackDelegate.shared.
            let pop = try #require(sheetNav.interactivePopGestureRecognizer)
            #expect(pop.isEnabled)
            #expect(pop.delegate !== SwipeBackDelegate.shared)
            #expect(SwipeBackDelegate.shared.navigation === outerNav)

            // Detaching restores the delegate cleanly.
            window.rootViewController = nil
            try await Task.sleep(for: .milliseconds(20))
            #expect(SwipeBackDelegate.shared.navigation === outerNav)
        }
    }
}
