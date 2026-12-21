import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct SidebarViewsTests {
    private let mac = MockData.mac
    private let pc = MockData.pc

    private func seeded(_ change: (inout Companion.Overview) -> Void = { _ in }) -> HostStore {
        var overview = MockData.overview(for: mac)
        change(&overview)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: MockConnection(overview: overview)
        )
        host.applyOverview(overview)
        return host
    }

    private func sampleCatalog() -> Companion.Catalog {
        let claude = Companion.CatalogRuntime(
            name: "claude",
            label: "Claude",
            available: true,
            nativeFork: true,
            defaultModel: "claude-opus-4-5",
            defaultEffort: "high",
            models: [
                .init(value: "claude-opus-4-5", label: "Opus 4.5", supportedEfforts: ["low", "medium", "high"]),
                .init(value: "claude-sonnet-4-5", label: "Sonnet 4.5", supportedEfforts: ["low", "medium", "high"]),
            ],
            efforts: [
                .init(value: "low", label: "Low", supportedEfforts: nil),
                .init(value: "medium", label: "Medium", supportedEfforts: nil),
                .init(value: "high", label: "High", supportedEfforts: nil),
            ],
            speeds: []
        )
        let codex = Companion.CatalogRuntime(
            name: "codex",
            label: "Codex",
            available: true,
            nativeFork: true,
            defaultModel: "gpt-5.4",
            defaultEffort: "high",
            models: [
                .init(value: "gpt-5.4", label: "gpt-5.4", supportedEfforts: ["medium", "high", "xhigh"]),
            ],
            efforts: [
                .init(value: "medium", label: "Medium", supportedEfforts: nil),
                .init(value: "high", label: "High", supportedEfforts: nil),
                .init(value: "xhigh", label: "XHigh", supportedEfforts: nil),
            ],
            speeds: ["fast"]
        )
        return Companion.Catalog(
            roles: [
                .init(id: "role-coder", name: "Coder", handle: "coder", runtime: "claude", model: "claude-opus-4-5", effort: "high", speed: nil),
                .init(id: "role-reviewer", name: "Reviewer", handle: "reviewer", runtime: "claude", model: "claude-sonnet-4-5", effort: "medium", speed: nil),
                .init(id: "role-qa", name: "QA", handle: "qa", runtime: "codex", model: "gpt-5.4", effort: "xhigh", speed: "fast"),
            ],
            runtimes: [claude, codex],
            accounts: [.init(id: "default", name: "Default")],
            activeAccount: "default",
            crews: [
                .init(id: "crew-duo", name: "codex duo", slots: [.init(handle: "coder", role: "role-coder", lead: true), .init(handle: "reviewer", role: "role-reviewer", lead: false)]),
                .init(id: "crew-trio", name: "claude trio", slots: [.init(handle: "coder", role: "role-coder", lead: true), .init(handle: "reviewer", role: "role-reviewer", lead: false), .init(handle: "qa", role: "role-qa", lead: false)]),
                .init(id: "crew-solo", name: "solo ops", slots: [.init(handle: "ops", role: "role-qa", lead: true)]),
            ],
            projects: [.init(id: "runner", name: "runner", path: "/Users/demo/repos/runner")],
            recentFolders: ["/Users/demo"]
        )
    }

    @Test func activePinnedShowsStoppedPinnedRowsAndLinkedGroupsWithoutDuplicatingAgentsOrTerminals() {
        let host = seeded { overview in
            // Stop pinned chat "shortcuts" so PINNED holds both live ("562") and stopped dimmed ("shortcuts") items.
            overview.sessions["shortcuts"]?.status = WireValue(.stopped)
            overview.sessions["shortcuts"]?.reason = nil
            overview.sessions["shortcuts"]?.unread = false

            // Pin linked group ("spec" + linked mission "701") and pin a live terminal ("shell").
            let specTab = overview.tabs.firstIndex { $0.id == "spec" }!
            overview.tabs[specTab].pinned = true
            let specNode = overview.sidebar!.firstIndex { $0.id == "spec" }!
            overview.sidebar?[specNode].pinnedPosition = 2

            let shellTab = overview.tabs.firstIndex { $0.id == "shell" }!
            overview.tabs[shellTab].pinned = true
            let shellNode = overview.sidebar!.firstIndex { $0.id == "shell" }!
            overview.sidebar?[shellNode].pinnedPosition = 3
        }

        let active = host.activeSidebar
        #expect(active.pinned.map(\.head.localID) == ["562", "shortcuts", "spec", "shell"])

        // Stopped pinned row stays in PINNED dimmed with StatusSquare (.stopped).
        let stoppedPinned = active.pinned.first { $0.head.localID == "shortcuts" }?.head
        #expect(stoppedPinned?.stopped == true && stoppedPinned?.dimmed == true && stoppedPinned?.glyph == .stopped)

        // Linked mission group stays intact under PINNED and neither head nor linked mission repeats in AGENTS.
        let pinnedGroup = active.pinned.first { $0.head.localID == "spec" }
        #expect(pinnedGroup?.linked.map(\.localID) == ["701"])

        let pinnedRowIDs = Set(active.pinned.flatMap(\.rows).map(\.id))
        let agentRowIDs = Set(active.agents.flatMap(\.rows).map(\.id))
        let terminalRowIDs = Set(active.terminals.flatMap(\.rows).map(\.id))
        #expect(pinnedRowIDs.isDisjoint(with: agentRowIDs))
        #expect(pinnedRowIDs.isDisjoint(with: terminalRowIDs))
        #expect(!agentRowIDs.contains { $0.contains("701") || $0.contains("spec") || $0.contains("562") || $0.contains("shortcuts") })
        #expect(active.terminals.map(\.head.localID) == ["home-shell"])
        #expect(!active.isEmpty)
    }

    @Test func activeEmptyStateTriggersOnlyWhenPinnedAndActiveAreAllEmpty() {
        // Only a stopped pinned item exists: Active view is NOT empty (shows PINNED section).
        let stoppedPinnedOnly = seeded { overview in
            for key in overview.sessions.keys {
                overview.sessions[key]?.status = WireValue(.stopped)
                overview.sessions[key]?.reason = nil
                overview.sessions[key]?.unread = false
            }
            for idx in overview.missions.indices {
                overview.missions[idx].asks = []
            }
        }
        #expect(!stoppedPinnedOnly.activeSidebar.pinned.isEmpty)
        #expect(stoppedPinnedOnly.activeSidebar.agents.isEmpty && stoppedPinnedOnly.activeSidebar.terminals.isEmpty)
        #expect(!stoppedPinnedOnly.activeSidebar.isEmpty)

        // Nothing pinned and nothing active: Active view IS empty.
        let allStoppedUnpinned = seeded { overview in
            for key in overview.sessions.keys {
                overview.sessions[key]?.status = WireValue(.stopped)
                overview.sessions[key]?.reason = nil
                overview.sessions[key]?.unread = false
            }
            for idx in overview.missions.indices {
                overview.missions[idx].pinned = false
                overview.missions[idx].asks = []
            }
            for idx in overview.tabs.indices {
                overview.tabs[idx].pinned = false
            }
            if var nodes = overview.sidebar {
                for idx in nodes.indices { nodes[idx].pinnedPosition = nil }
                overview.sidebar = nodes
            }
        }
        #expect(allStoppedUnpinned.activeSidebar.isEmpty)
    }

    @Test func activePinnedPromotesGroupWhenOnlyLinkedChildIsPinned() {
        // Unpinned chat "spec" with linked mission "701" pinned at pinnedPosition 1
        // alongside pinned "562" (pos 0) and pinned "shortcuts" (pos 2).
        let host = seeded { overview in
            if let midx = overview.missions.firstIndex(where: { $0.id == "701" }) {
                overview.missions[midx].pinned = true
            }
            if var nodes = overview.sidebar {
                if let n562 = nodes.firstIndex(where: { $0.kind.effective == .mission && $0.id == "562" }) {
                    nodes[n562].pinnedPosition = 0
                }
                if let n701 = nodes.firstIndex(where: { $0.kind.effective == .mission && $0.id == "701" }) {
                    nodes[n701].pinnedPosition = 1
                }
                if let nShort = nodes.firstIndex(where: { $0.kind.effective == .tab && $0.id == "shortcuts" }) {
                    nodes[nShort].pinnedPosition = 2
                }
                if let nSpec = nodes.firstIndex(where: { $0.kind.effective == .tab && $0.id == "spec" }) {
                    nodes[nSpec].pinnedPosition = nil
                }
                overview.sidebar = nodes
            }
            if let tidx = overview.tabs.firstIndex(where: { $0.id == "spec" }) {
                overview.tabs[tidx].pinned = false
            }
        }

        let active = host.activeSidebar
        #expect(active.pinned.map(\.head.localID) == ["562", "spec", "shortcuts"])
        let promotedGroup = active.pinned.first { $0.head.localID == "spec" }
        #expect(promotedGroup?.linked.map(\.localID) == ["701"])

        let pinnedIDs = Set(active.pinned.flatMap(\.rows).map(\.id))
        let agentIDs = Set(active.agents.flatMap(\.rows).map(\.id))
        let terminalIDs = Set(active.terminals.flatMap(\.rows).map(\.id))
        #expect(pinnedIDs.isDisjoint(with: agentIDs))
        #expect(pinnedIDs.isDisjoint(with: terminalIDs))
        #expect(!agentIDs.contains { $0.contains("spec") || $0.contains("701") })

        // Even when every session and mission is stopped, a child-only pinned group stays in PINNED and Active is non-empty.
        let stoppedChildPinnedOnly = seeded { overview in
            for key in overview.sessions.keys {
                overview.sessions[key]?.status = WireValue(.stopped)
                overview.sessions[key]?.reason = nil
                overview.sessions[key]?.unread = false
            }
            for idx in overview.missions.indices {
                overview.missions[idx].pinned = overview.missions[idx].id == "701"
                overview.missions[idx].asks = []
            }
            for idx in overview.tabs.indices {
                overview.tabs[idx].pinned = false
            }
            if var nodes = overview.sidebar {
                for idx in nodes.indices {
                    nodes[idx].pinnedPosition = (nodes[idx].kind.effective == .mission && nodes[idx].id == "701") ? 0 : nil
                }
                overview.sidebar = nodes
            }
        }
        let stoppedActive = stoppedChildPinnedOnly.activeSidebar
        #expect(!stoppedActive.isEmpty)
        #expect(stoppedActive.pinned.map(\.head.localID) == ["spec"])
        #expect(stoppedActive.pinned.first?.linked.map(\.localID) == ["701"])
        #expect(stoppedActive.agents.isEmpty && stoppedActive.terminals.isEmpty)
    }

    @Test func hostStoreCachesCatalogAcrossDisconnectsAndLazilyRefreshesWhenMissing() async throws {
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview)
        await connection.setCatalog(sampleCatalog())
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.catalog == nil { try await Task.sleep(for: .milliseconds(5)) }

        #expect(host.catalog?.crews.count == 3 && host.catalog?.roles.count == 3)
        #expect(host.canReadCrew && host.canReadRole)
        let initialCatalogCalls = await connection.messages.filter { $0.requestName == "catalog" }.count
        #expect(initialCatalogCalls == 1)

        // Calling refreshCatalogIfNeeded when already cached sends zero extra requests.
        host.refreshCatalogIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await connection.messages.filter { $0.requestName == "catalog" }.count == 1)

        // Brief disconnect keeps last-known catalog while disabling read capability.
        await connection.state(.reconnecting)
        #expect(host.catalog?.crews.count == 3)
        #expect(!host.canReadCrew && !host.canReadRole)

        await connection.state(.offline)
        #expect(host.catalog?.roles.count == 3)
        #expect(!host.canReadCrew && !host.canReadRole)

        // Forget wipes cached catalog.
        await host.stop()
        host.forget()
        #expect(host.catalog == nil)

        // Transient welcome catalog failure leaves catalog nil; refreshCatalogIfNeeded retries lazily.
        let retryConn = MockConnection(overview: overview)
        await retryConn.setCatalog(sampleCatalog())
        await retryConn.setFailure(ServiceFailure(code: "failed", message: "Temporary error"))
        let retryHost = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: retryConn
        )
        retryHost.start()
        defer { Task { await retryHost.stop() } }
        for _ in 0..<200 where retryHost.catalogError == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(retryHost.catalog == nil)
        #expect(retryHost.catalogError == "Temporary error")

        await retryConn.setFailure(nil)
        retryHost.refreshCatalogIfNeeded()
        for _ in 0..<200 where retryHost.catalog == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(retryHost.catalog?.crews.count == 3)
        #expect(retryHost.catalogError == nil)
    }

    @Test func capabilityGatingAndCrewRoleDetailLoaders() async throws {
        let overview = MockData.overview(for: mac)
        let catalog = sampleCatalog()

        // Legacy host omits "crew" and "role" features: catalog still loads, capability flags stay false, loaders reject cleanly.
        let legacyFeatures = MockConnection.features.filter { $0 != "crew" && $0 != "role" }
        let legacyConn = MockConnection(overview: overview, features: legacyFeatures)
        await legacyConn.setCatalog(catalog)
        let legacyHost = HostStore(
            computer: .init(id: mac.rawValue, name: "Legacy Mac", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: legacyConn
        )
        legacyHost.start()
        defer { Task { await legacyHost.stop() } }
        for _ in 0..<200 where legacyHost.catalog == nil { try await Task.sleep(for: .milliseconds(5)) }

        #expect(legacyHost.catalog?.crews.count == 3)
        #expect(!legacyHost.canReadCrew && !legacyHost.canReadRole)
        await #expect(throws: ServiceFailure.self) { _ = try await legacyHost.loadCrew("crew-trio") }
        await #expect(throws: ServiceFailure.self) { _ = try await legacyHost.loadRole("role-coder") }
        #expect(await legacyConn.messages.filter { $0.requestName == "crew" || $0.requestName == "role" }.isEmpty)

        // Capable host decodes full CrewDetail and RoleDetail and surfaces notFound errors.
        let conn = MockConnection(overview: overview)
        await conn.setCatalog(catalog)
        let customCrew = Companion.CrewDetail(
            id: "crew-trio",
            name: "claude trio",
            conventions: "Review before committing.",
            slots: [
                .init(id: "slot-1", handle: "coder", role: "role-coder", lead: true, runtime: nil, model: nil, effort: nil, speed: nil),
                .init(id: "slot-2", handle: "reviewer", role: "role-reviewer", lead: false, runtime: "codex", model: "gpt-5.4", effort: "high", speed: "fast"),
            ]
        )
        let customRole = Companion.RoleDetail(
            id: "role-coder",
            handle: "coder",
            name: "Coder",
            runtime: "claude",
            command: "claude",
            args: ["--permission-mode", "auto", "--model", "claude-opus-4-5"],
            workingDir: "/Users/demo/repos/runner",
            systemPrompt: "Implement the requested change cleanly.",
            model: "claude-opus-4-5",
            effort: "high",
            speed: nil,
            permissionMode: WireValue(.auto)
        )
        await conn.setCrewDetail(customCrew)
        await conn.setRoleDetail(customRole)

        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: conn
        )
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where !host.canReadCrew || !host.canReadRole { try await Task.sleep(for: .milliseconds(5)) }

        let loadedCrew = try await host.loadCrew("crew-trio")
        #expect(loadedCrew == customCrew)
        let loadedRole = try await host.loadRole("role-coder")
        #expect(loadedRole == customRole)

        do {
            _ = try await host.loadCrew("missing-crew")
            Issue.record("Expected notFound error")
        } catch let failure as ServiceFailure {
            #expect(failure.code == "notFound")
        }
        do {
            _ = try await host.loadRole("missing-role")
            Issue.record("Expected notFound error")
        } catch let failure as ServiceFailure {
            #expect(failure.code == "notFound")
        }
    }

    @Test func slotBaseRoleLoaderRecoversOnCanReadRoleAndSurfacesNotFound() async throws {
        let overview = MockData.overview(for: mac)
        let catalog = sampleCatalog()
        let conn = MockConnection(overview: overview, connects: false)
        await conn.setCatalog(catalog)
        let coderDetail = Companion.RoleDetail(
            id: "role-coder",
            handle: "coder",
            name: "Coder",
            runtime: "claude",
            command: "claude",
            args: ["--permission-mode", "acceptEdits"],
            workingDir: "/Users/demo/repos/runner",
            systemPrompt: "    indented prompt\n",
            model: "claude-opus-4-5",
            effort: "high",
            speed: nil,
            permissionMode: WireValue(.acceptEdits)
        )
        await conn.setRoleDetail(coderDetail)

        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: conn
        )
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where await !conn.hasClient { try await Task.sleep(for: .milliseconds(5)) }

        // Transition 1: Slot opens during outage (offline) -> .connected arrives BEFORE .welcome -> .welcome advertises "role".
        let loader = SlotBaseRoleLoader()
        await loader.load(host: host, roleID: "role-coder")
        #expect(loader.role == nil && loader.error == nil && !loader.notFound)
        #expect(!loader.canOpenRole(on: host))

        await conn.state(.connected)
        #expect(host.state == .connected && !host.canReadRole)
        await loader.load(host: host, roleID: "role-coder")
        #expect(loader.role == nil && loader.error == nil && !loader.notFound)

        await conn.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        #expect(host.canReadRole)
        await loader.load(host: host, roleID: "role-coder")
        #expect(loader.role == coderDetail)
        #expect(loader.error == nil && !loader.notFound)
        #expect(loader.canOpenRole(on: host))

        // Transition 2: Real notFound surfaces missing role and suppresses dead disclosure link.
        let missingLoader = SlotBaseRoleLoader()
        await missingLoader.load(host: host, roleID: "deleted-role")
        #expect(missingLoader.role == nil)
        #expect(missingLoader.notFound)
        #expect(missingLoader.error != nil)
        #expect(!missingLoader.canOpenRole(on: host))
    }

    @Test func teamCatalogFormattingFilteringAndEffectiveSlotConfigurationMerge() {
        let catalog = sampleCatalog()
        let coderRole = catalog.roles[0]
        let reviewerRole = catalog.roles[1]
        let qaRole = catalog.roles[2]

        #expect(TeamCatalog.crewHandlesSummary(catalog.crews[1].slots) == "coder · reviewer · qa")
        #expect(TeamCatalog.crewHandlesSummary([]) == "No slots")
        #expect(TeamCatalog.roleListSubtitle(coderRole, in: catalog) == "Claude · Opus 4.5 · high")
        #expect(TeamCatalog.roleListSubtitle(qaRole, in: catalog) == "Codex · gpt-5.4 · xhigh")
        let bareRole = Companion.CatalogRole(id: "bare", name: "Bare", handle: "@bare", runtime: "pi", model: nil, effort: nil, speed: nil)
        #expect(TeamCatalog.roleListSubtitle(bareRole, in: catalog) == "pi")
        #expect(TeamCatalog.formatCommand(command: "claude", args: ["--permission-mode", "auto", "--prompt", "hello world"]) == "$ claude --permission-mode auto --prompt 'hello world'")
        #expect(TeamCatalog.formatCommand(command: "claude", args: ["--prefix", "", "--tag", #"a"b"#, "--say", "it's", "$HOME", #"a\b"#]) == #"$ claude --prefix '' --tag 'a"b' --say 'it'\''s' '$HOME' 'a\b'"#)
        #expect(TeamCatalog.formatCommand(command: "/My Apps/claude", args: [""]) == "$ '/My Apps/claude' ''")
        #expect(TeamCatalog.formatCommand(command: "claude", args: []) == "$ claude")
        #expect(TeamCatalog.formatCommand(command: "", args: []) == "")
        #expect(TeamCatalog.formatCommand(command: "   ", args: []) == "")

        // Prompt meaningful check preserves host's exact leading indent and trailing newline.
        let exactPrompt = "    func demo() {}\nKeep indentation.\n"
        #expect(TeamCatalog.meaningfulPrompt(exactPrompt) == exactPrompt)
        #expect(TeamCatalog.meaningfulPrompt("   \n\t  ") == nil)
        #expect(TeamCatalog.meaningfulPrompt(nil) == nil)

        // Wire permissionMode: null (unsupported) stays distinct from "default".
        #expect(TeamCatalog.permissionModeLabel(nil) == nil)
        #expect(TeamCatalog.permissionModeLabel(WireValue(.default)) == "Default")
        #expect(TeamCatalog.permissionModeLabel(WireValue(.bypass)) == "Bypass")

        // Filter matching for crews and roles.
        #expect(NewSessionPickerCatalog.filterCrews(catalog.crews, query: "TRIO").map(\.id) == ["crew-trio"])
        #expect(NewSessionPickerCatalog.filterCrews(catalog.crews, query: "OPS").map(\.id) == ["crew-solo"])
        #expect(NewSessionPickerCatalog.filterCrews(catalog.crews, query: "nonexistent").isEmpty)
        #expect(NewSessionPickerCatalog.filterRoles(catalog.roles, in: catalog, query: "opus").map(\.id) == ["role-coder"])
        #expect(NewSessionPickerCatalog.filterRoles(catalog.roles, in: catalog, query: "@qa").map(\.id) == ["role-qa"])
        #expect(NewSessionPickerCatalog.filterRoles(catalog.roles, in: catalog, query: "codex").map(\.id) == ["role-qa"])
        #expect(NewSessionPickerCatalog.filterRoles(catalog.roles, in: catalog, query: "coder-v3").isEmpty)

        // Inherited slot (no overrides): inherits role's runtime/model/effort and permissionMode.
        let inheritedSlot = Companion.CrewSlotDetail(id: "s1", handle: "coder", role: "role-coder", lead: true, runtime: nil, model: nil, effort: nil, speed: nil)
        let baseCoderDetail = Companion.RoleDetail(
            id: "role-coder", handle: "coder", name: "Coder", runtime: "claude",
            command: "claude", args: [], workingDir: nil, systemPrompt: "Write code.",
            model: "claude-opus-4-5", effort: "high", speed: nil, permissionMode: WireValue(.acceptEdits)
        )
        #expect(!TeamCatalog.slotHasOverride(inheritedSlot, baseRole: coderRole))
        #expect(TeamCatalog.slotOverrideSummary(inheritedSlot, baseRole: coderRole, in: catalog) == nil)
        #expect(TeamCatalog.slotRoleSummary(inheritedSlot, baseRole: coderRole, in: catalog) == "Role: Coder · Claude · Opus 4.5 · high")

        let inheritedConfig = EffectiveSlotConfiguration.resolve(slot: inheritedSlot, baseRole: baseCoderDetail, catalogRole: coderRole, catalog: catalog)
        #expect(!inheritedConfig.hasAnyOverride)
        #expect(inheritedConfig.runtimeField == .init(value: "Claude", isOverridden: false))
        #expect(inheritedConfig.modelField == .init(value: "Opus 4.5", isOverridden: false))
        #expect(inheritedConfig.effortField == .init(value: "High", isOverridden: false))
        #expect(inheritedConfig.speedField == nil)
        #expect(inheritedConfig.permissionModeField == .init(value: "Accept edits", isOverridden: false))

        // Full runtime + model + effort + speed override: cross-runtime slot does NOT transfer base role's Bypass permission mode.
        let baseReviewerDetail = Companion.RoleDetail(
            id: "role-reviewer", handle: "reviewer", name: "Reviewer", runtime: "claude",
            command: "claude", args: [], workingDir: nil, systemPrompt: "Review diff.",
            model: "claude-sonnet-4-5", effort: "medium", speed: nil, permissionMode: WireValue(.bypass)
        )
        let overriddenSlot = Companion.CrewSlotDetail(id: "s2", handle: "reviewer", role: "role-reviewer", lead: false, runtime: "codex", model: "gpt-5.4", effort: "high", speed: "fast")
        #expect(TeamCatalog.slotHasOverride(overriddenSlot, baseRole: reviewerRole))
        #expect(TeamCatalog.slotRoleSummary(overriddenSlot, baseRole: reviewerRole, in: catalog) == "Role: Reviewer")
        #expect(TeamCatalog.slotOverrideSummary(overriddenSlot, baseRole: reviewerRole, in: catalog) == "Codex · gpt-5.4 · high · fast")
        #expect(TeamCatalog.baseRoleSubtitle(role: baseReviewerDetail, catalogRole: reviewerRole, in: catalog) == "@reviewer · Claude · Sonnet 4.5 · medium")

        let overriddenConfig = EffectiveSlotConfiguration.resolve(slot: overriddenSlot, baseRole: baseReviewerDetail, catalogRole: reviewerRole, catalog: catalog)
        #expect(overriddenConfig.hasAnyOverride)
        #expect(overriddenConfig.runtime == .codex)
        #expect(overriddenConfig.runtimeField == .init(value: "Codex", isOverridden: true))
        #expect(overriddenConfig.modelField == .init(value: "gpt-5.4", isOverridden: true))
        #expect(overriddenConfig.effortField == .init(value: "High", isOverridden: true))
        #expect(overriddenConfig.speedField == .init(value: "Fast", isOverridden: true))
        #expect(overriddenConfig.permissionModeField == .init(value: "Runtime default", isOverridden: false))

        // Differing runtime override WITHOUT model/effort overrides clears old engine's model/effort/permission to runtime defaults.
        let runtimeOnlySlot = Companion.CrewSlotDetail(id: "s3", handle: "reviewer", role: "role-reviewer", lead: false, runtime: "codex", model: nil, effort: nil, speed: nil)
        let runtimeOnlyConfig = EffectiveSlotConfiguration.resolve(slot: runtimeOnlySlot, baseRole: baseReviewerDetail, catalogRole: reviewerRole, catalog: catalog)
        #expect(runtimeOnlyConfig.runtimeField == .init(value: "Codex", isOverridden: true))
        #expect(runtimeOnlyConfig.modelField == .init(value: "Default", isOverridden: false))
        #expect(runtimeOnlyConfig.effortField == .init(value: "Default", isOverridden: false))
        #expect(runtimeOnlyConfig.speedField == .init(value: "Default", isOverridden: false))
        #expect(runtimeOnlyConfig.permissionModeField == .init(value: "Runtime default", isOverridden: false))

        // Same runtime specified explicitly on slot does not flag runtime as overridden and still inherits base fields.
        let sameRuntimeSlot = Companion.CrewSlotDetail(id: "s4", handle: "coder", role: "role-coder", lead: false, runtime: "claude", model: "claude-sonnet-4-5", effort: nil, speed: nil)
        let sameRuntimeConfig = EffectiveSlotConfiguration.resolve(slot: sameRuntimeSlot, baseRole: baseCoderDetail, catalogRole: coderRole, catalog: catalog)
        #expect(!sameRuntimeConfig.runtimeField.isOverridden)
        #expect(sameRuntimeConfig.modelField == .init(value: "Sonnet 4.5", isOverridden: true))
        #expect(sameRuntimeConfig.effortField == .init(value: "High", isOverridden: false))
        #expect(sameRuntimeConfig.permissionModeField == .init(value: "Accept edits", isOverridden: false))

        // Fresh RoleDetail with explicitly cleared nil model/effort/speed and null permissionMode overrides stale cached CatalogRole.
        let staleCatalogQA = Companion.CatalogRole(id: "role-qa", name: "QA", handle: "qa", runtime: "codex", model: "gpt-5.4", effort: "xhigh", speed: "fast")
        let clearedDetail = Companion.RoleDetail(
            id: "role-qa", handle: "qa", name: "QA", runtime: "codex",
            command: "codex", args: [], workingDir: nil, systemPrompt: nil,
            model: nil, effort: nil, speed: nil, permissionMode: nil
        )
        #expect(TeamCatalog.baseRoleSubtitle(role: clearedDetail, catalogRole: staleCatalogQA, in: catalog) == "@qa · Codex")
        let clearedSlot = Companion.CrewSlotDetail(id: "s5", handle: "qa", role: "role-qa", lead: false, runtime: nil, model: nil, effort: nil, speed: nil)
        let clearedConfig = EffectiveSlotConfiguration.resolve(slot: clearedSlot, baseRole: clearedDetail, catalogRole: staleCatalogQA, catalog: catalog)
        #expect(clearedConfig.modelField == .init(value: "Default", isOverridden: false))
        #expect(clearedConfig.effortField == .init(value: "Default", isOverridden: false))
        #expect(clearedConfig.speedField == .init(value: "Default", isOverridden: false))
        #expect(clearedConfig.permissionModeField == nil)
    }

    @Test func newSessionDraftPreselectionForStartMissionAndStartChat() {
        let catalog = sampleCatalog()

        // Ordinary New menu (no explicit initialCrew/initialRole) keeps default first crew / first available runtime.
        var defaultMission = NewSessionDraft(kind: .mission)
        #expect(defaultMission.applyCatalog(catalog) == .applied)
        #expect(defaultMission.crew == "crew-duo")
        var defaultChat = NewSessionDraft(kind: .chat)
        #expect(defaultChat.applyCatalog(catalog) == .applied)
        #expect(defaultChat.role.isEmpty && defaultChat.runtime == "claude" && defaultChat.canStart)

        // Start mission from Crew detail preserves non-first crew.
        var missionDraft = NewSessionDraft(kind: .mission, crew: "crew-trio", goal: "Ship #106")
        #expect(missionDraft.applyCatalog(catalog, initialCrew: "crew-trio") == .applied)
        #expect(missionDraft.crew == "crew-trio" && missionDraft.canStart)

        // Missing/deleted explicit initialCrew must NOT silently pick another crew; blocks Start until replaced.
        var missingMission = NewSessionDraft(kind: .mission, crew: "deleted-crew", goal: "Ship #106")
        #expect(missingMission.applyCatalog(catalog, initialCrew: "deleted-crew") == .missingRequestedCrew("deleted-crew"))
        #expect(missingMission.crew.isEmpty)
        #expect(!missingMission.canStart)

        // Start chat from Role detail preserves role, sets role's runtime, and leaves model empty (role default).
        var chatDraft = NewSessionDraft(kind: .chat, role: "role-qa")
        #expect(chatDraft.applyCatalog(catalog, initialRole: "role-qa") == .applied)
        #expect(chatDraft.role == "role-qa")
        #expect(chatDraft.runtime == "codex")
        #expect(chatDraft.model.isEmpty && chatDraft.canStart)

        // Missing/deleted explicit initialRole must NOT silently fall back to a role-less runtime; blocks Start until replaced.
        var missingChat = NewSessionDraft(kind: .chat, role: "deleted-role")
        #expect(missingChat.applyCatalog(catalog, initialRole: "deleted-role") == .missingRequestedRole("deleted-role"))
        #expect(missingChat.role.isEmpty && missingChat.runtime.isEmpty)
        #expect(!missingChat.canStart)
        missingChat.selectRole("role-coder", in: catalog)
        #expect(missingChat.role == "role-coder" && missingChat.runtime == "claude" && missingChat.canStart)
    }

    @Test func revealProjectSwitchesToProjectsAndExpandsSectionAndFolder() async throws {
        let suite = "SidebarViewsRevealTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        let store = account.hosts
        defer { account.finish() }

        store.sidebarView = .roles
        if store.isOpen(.projects, on: mac) { store.toggle(.projects, on: mac) }
        if store.isProjectOpen("social", on: mac) { store.toggleProject("social", on: mac) }
        #expect(!store.isOpen(.projects, on: mac) && !store.isProjectOpen("social", on: mac))

        store.revealProject("social", on: mac)
        #expect(store.sidebarView == .projects)
        #expect(store.isOpen(.projects, on: mac))
        #expect(store.isProjectOpen("social", on: mac))
    }

    @Test func switchingBetweenTeamViewsAndActiveReattachesSwipeAndDragBridgesToList() async throws {
        let overview = MockData.overview(for: mac)
        let account = try MockAccount([.init(id: mac, name: "MacBook Pro", overview: overview)])
        try await account.start()
        defer { account.finish() }
        account.hosts.sidebarView = .projects

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: ContentView().environment(account.hosts))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
            previousKey?.makeKey()
        }

        func findSwipeCoordinator(in view: UIView) -> SessionSwipeBridge.Coordinator? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UIPanGestureRecognizer })
                .first(where: { $0.delegate is SessionSwipeBridge.Coordinator }),
               let coordinator = recognizer.delegate as? SessionSwipeBridge.Coordinator {
                return coordinator
            }
            return view.subviews.lazy.compactMap { findSwipeCoordinator(in: $0) }.first
        }

        func findMissionCoordinator(in view: UIView) -> MissionGestureBridge.Coordinator? {
            if let recognizer = view.gestureRecognizers?.compactMap({ $0 as? UILongPressGestureRecognizer })
                .first(where: { $0.delegate is MissionGestureBridge.Coordinator }),
               let coordinator = recognizer.delegate as? MissionGestureBridge.Coordinator {
                return coordinator
            }
            return view.subviews.lazy.compactMap { findMissionCoordinator(in: $0) }.first
        }

        @MainActor func waitUntil(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<60 {
                window.layoutIfNeeded()
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            window.layoutIfNeeded()
            return condition()
        }

        // 1. Projects view attaches both bridges to the List's UICollectionView.
        #expect(await waitUntil {
            findSwipeCoordinator(in: window)?.scrollView is UICollectionView &&
            findMissionCoordinator(in: window)?.scrollView is UICollectionView
        })

        // 2. Switching to Crews detaches both bridges cleanly (never attaching to TeamListView's ScrollView).
        account.hosts.sidebarView = .crews
        #expect(await waitUntil {
            findSwipeCoordinator(in: window) == nil &&
            findMissionCoordinator(in: window) == nil
        })

        // 3. Returning to Active re-attaches both bridges to the fresh List's UICollectionView and resolves a linked mission row.
        account.hosts.sidebarView = .active
        let linkedMissionRowID = "\(mac.rawValue)/mission/701"
        #expect(await waitUntil {
            guard let swipe = findSwipeCoordinator(in: window),
                  let mission = findMissionCoordinator(in: window),
                  swipe.scrollView is UICollectionView,
                  mission.scrollView is UICollectionView,
                  let frame = swipe.controller.callbacks.onRowFrames()[linkedMissionRowID],
                  frame.height > 10
            else { return false }
            let center = CGPoint(x: frame.midX, y: frame.midY)
            return swipe.controller.callbacks.onResolveRow(center)?.rowID == linkedMissionRowID &&
                mission.controller.callbacks.onResolveTouchedMission(center)?.rowID == linkedMissionRowID
        })
    }
}
