import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@Suite(.serialized)
@MainActor
struct NewChatGlassMenuTests {
    private func richCatalog() -> Companion.Catalog {
        let claude = Companion.CatalogRuntime(
            name: "claude",
            label: "Claude Code",
            available: true,
            nativeFork: true,
            defaultModel: "claude-opus-4-6",
            defaultEffort: "high",
            models: [
                .init(value: "claude-opus-4-6", label: "Opus 4.6", supportedEfforts: ["low", "medium", "high", "max"]),
                .init(value: "claude-sonnet-4-6", label: "Sonnet 4.6", supportedEfforts: ["low", "medium", "high"]),
                .init(value: "claude-haiku-4-5", label: "Haiku 4.5", supportedEfforts: []),
                .init(value: "claude-sonnet-4-5", label: "Sonnet 4.5", supportedEfforts: nil),
                .init(value: "claude-opus-4-5", label: "Opus 4.5", supportedEfforts: ["medium", "xhigh"]),
            ],
            efforts: [
                .init(value: "low", label: "Low", supportedEfforts: nil),
                .init(value: "medium", label: "Medium", supportedEfforts: nil),
                .init(value: "high", label: "High", supportedEfforts: nil),
                .init(value: "max", label: "Max", supportedEfforts: nil),
            ],
            speeds: []
        )
        let codex = Companion.CatalogRuntime(
            name: "codex",
            label: "Codex",
            available: true,
            nativeFork: true,
            defaultModel: "gpt-5.3-codex",
            defaultEffort: "high",
            models: [
                .init(value: "gpt-5.3-codex", label: "GPT-5.3 Codex", supportedEfforts: nil),
                .init(value: "o3", label: "o3", supportedEfforts: ["low", "medium", "high"]),
            ],
            efforts: [
                .init(value: "low", label: "Low", supportedEfforts: nil),
                .init(value: "medium", label: "Medium", supportedEfforts: nil),
                .init(value: "high", label: "High", supportedEfforts: nil),
                .init(value: "xhigh", label: "Extra High", supportedEfforts: nil),
            ],
            speeds: ["standard", "fast"]
        )
        let antigravity = Companion.CatalogRuntime(
            name: "antigravity",
            label: "Antigravity CLI",
            available: true,
            nativeFork: false,
            defaultModel: nil,
            defaultEffort: nil,
            models: [],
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
        let opencode = Companion.CatalogRuntime(
            name: "opencode",
            label: "OpenCode",
            available: true,
            nativeFork: false,
            defaultModel: nil,
            defaultEffort: nil,
            models: [],
            efforts: [],
            speeds: []
        )
        let copilot = Companion.CatalogRuntime(
            name: "copilot",
            label: "GitHub Copilot CLI",
            available: false,
            nativeFork: false,
            defaultModel: nil,
            defaultEffort: nil,
            models: [],
            efforts: [],
            speeds: []
        )
        let trae = Companion.CatalogRuntime(
            name: "trae",
            label: "TRAE CLI",
            available: true,
            nativeFork: false,
            defaultModel: nil,
            defaultEffort: nil,
            models: [],
            efforts: [],
            speeds: []
        )
        let cursor = Companion.CatalogRuntime(
            name: "cursor",
            label: "Cursor",
            available: true,
            nativeFork: false,
            defaultModel: nil,
            defaultEffort: nil,
            models: [],
            efforts: [],
            speeds: []
        )
        let grok = Companion.CatalogRuntime(
            name: "grok",
            label: "Grok",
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
                .init(id: "coder", name: "Coder", handle: "coder", runtime: "claude", model: "claude-opus-4-6", effort: "high", speed: nil),
                .init(id: "reviewer", name: "Reviewer", handle: "reviewer", runtime: "codex", model: "gpt-5.3-codex", effort: "high", speed: "fast"),
            ],
            runtimes: [claude, codex, antigravity, pi, opencode, copilot, trae, cursor, grok],
            accounts: [.init(id: "default", name: "Default")],
            activeAccount: "default",
            crews: [],
            projects: [.init(id: "runner", name: "runner", path: "/Users/demo/repos/runner")],
            recentFolders: []
        )
    }

    @Test func draftEffortAndSpeedWireMappingAndStateResets() {
        let catalog = richCatalog()

        // Default empty strings omit effort and speed on the wire.
        let emptyDraft = NewSessionDraft(kind: .chat, runtime: "codex")
        guard case .startChat(let emptyRequest) = emptyDraft.request(id: 1, columns: 80, rows: 24) else {
            Issue.record("Expected startChat")
            return
        }
        #expect(emptyRequest.role == nil)
        #expect(emptyRequest.runtime == "codex")
        #expect(emptyRequest.model == nil)
        #expect(emptyRequest.effort == nil)
        #expect(emptyRequest.speed == nil)

        // Non-empty model, effort, and speed map onto StartChat (both role-less and role-selected).
        var overridden = NewSessionDraft(kind: .chat, runtime: "codex", model: "gpt-5.3-codex", effort: "xhigh", speed: "fast")
        guard case .startChat(let directRequest) = overridden.request(id: 2, columns: 80, rows: 24) else {
            Issue.record("Expected startChat")
            return
        }
        #expect(directRequest.role == nil && directRequest.runtime == "codex")
        #expect(directRequest.model == "gpt-5.3-codex" && directRequest.effort == "xhigh" && directRequest.speed == "fast")

        overridden.role = "reviewer"
        guard case .startChat(let roleOverrideRequest) = overridden.request(id: 3, columns: 80, rows: 24) else {
            Issue.record("Expected startChat")
            return
        }
        #expect(roleOverrideRequest.role == "reviewer" && roleOverrideRequest.runtime == nil)
        #expect(roleOverrideRequest.model == "gpt-5.3-codex" && roleOverrideRequest.effort == "xhigh" && roleOverrideRequest.speed == "fast")

        // selectRuntime resets model, effort, and speed on change, and preserves them on same runtime.
        var draft = NewSessionDraft(kind: .chat, runtime: "codex", model: "gpt-5.3-codex", effort: "high", speed: "fast")
        draft.selectRuntime("codex")
        #expect(draft.model == "gpt-5.3-codex" && draft.effort == "high" && draft.speed == "fast")
        draft.selectRuntime("claude")
        #expect(draft.runtime == "claude" && draft.model.isEmpty && draft.effort.isEmpty && draft.speed.isEmpty)

        // selectRole updates runtime and resets model, effort, and speed (both choosing and clearing a role).
        draft.model = "claude-opus-4-6"
        draft.effort = "max"
        draft.speed = "fast"
        draft.selectRole("reviewer", in: catalog)
        #expect(draft.role == "reviewer" && draft.runtime == "codex" && draft.model.isEmpty && draft.effort.isEmpty && draft.speed.isEmpty)

        draft.model = "o3"
        draft.effort = "high"
        draft.speed = "standard"
        draft.selectRole("reviewer", in: catalog)
        #expect(draft.model == "o3" && draft.effort == "high" && draft.speed == "standard")

        draft.selectRole("", in: catalog)
        #expect(draft.role.isEmpty && draft.runtime == "codex" && draft.model.isEmpty && draft.effort.isEmpty && draft.speed.isEmpty)

        // selectModel preserves compatible effort and clears incompatible or unsupported effort.
        draft.selectRuntime("claude")
        draft.selectModel("claude-opus-4-6", in: catalog)
        draft.effort = "high"
        draft.selectModel("claude-sonnet-4-6", in: catalog)
        #expect(draft.model == "claude-sonnet-4-6" && draft.effort == "high")

        draft.selectModel("claude-opus-4-6", in: catalog)
        draft.effort = "max"
        draft.selectModel("claude-sonnet-4-6", in: catalog)
        #expect(draft.model == "claude-sonnet-4-6" && draft.effort.isEmpty)

        draft.effort = "low"
        draft.selectModel("claude-haiku-4-5", in: catalog)
        #expect(draft.model == "claude-haiku-4-5" && draft.effort.isEmpty)

        // Switching back to Default ("") validates effort against defaultModel's supportedEfforts.
        var defaultHaikuCatalog = catalog
        defaultHaikuCatalog.runtimes[0].defaultModel = "claude-haiku-4-5"
        draft.selectModel("claude-sonnet-4-6", in: defaultHaikuCatalog)
        draft.effort = "medium"
        draft.selectModel("", in: defaultHaikuCatalog)
        #expect(draft.model.isEmpty && draft.effort.isEmpty)

        // applyCatalog clears model, effort, and speed on initialization and missing preselected role.
        var initDraft = NewSessionDraft(kind: .chat, runtime: "codex", model: "o3", effort: "high", speed: "fast")
        #expect(initDraft.applyCatalog(catalog) == .applied)
        #expect(initDraft.runtime == "claude" && initDraft.model.isEmpty && initDraft.effort.isEmpty && initDraft.speed.isEmpty)

        var roleDraft = NewSessionDraft(kind: .chat, runtime: "claude", role: "coder", model: "claude-opus-4-6", effort: "max", speed: "fast")
        #expect(roleDraft.applyCatalog(catalog, initialRole: "reviewer") == .applied)
        #expect(roleDraft.role == "reviewer" && roleDraft.runtime == "codex" && roleDraft.model.isEmpty && roleDraft.effort.isEmpty && roleDraft.speed.isEmpty)

        var missingRoleDraft = NewSessionDraft(kind: .chat, runtime: "codex", model: "o3", effort: "high", speed: "fast")
        #expect(missingRoleDraft.applyCatalog(catalog, initialRole: "gone") == .missingRequestedRole("gone"))
        #expect(missingRoleDraft.role.isEmpty && missingRoleDraft.runtime.isEmpty && missingRoleDraft.model.isEmpty && missingRoleDraft.effort.isEmpty && missingRoleDraft.speed.isEmpty)
    }

    @Test func effectiveEffortAndSpeedOptionResolutionMatchesSpec() {
        let catalog = richCatalog()

        // Default model ("") inherits runtime.defaultModel's supportedEfforts when matched in catalog models.
        let claudeDefault = NewSessionPickerCatalog.effortMenuOptions(runtime: "claude", model: "", in: catalog)
        #expect(claudeDefault.map(\.value) == ["", "low", "medium", "high", "max"])
        #expect(claudeDefault.map(\.label) == ["Default", "Low", "Medium", "High", "Max"])

        // Selected model with narrower supportedEfforts filters cleanly.
        let sonnet = NewSessionPickerCatalog.effortMenuOptions(runtime: "claude", model: "claude-sonnet-4-6", in: catalog)
        #expect(sonnet.map(\.value) == ["", "low", "medium", "high"])

        // Selected model with supportedEfforts == [] hides Effort completely.
        #expect(NewSessionPickerCatalog.effortOptions(runtime: "claude", model: "claude-haiku-4-5", in: catalog).isEmpty)
        #expect(NewSessionPickerCatalog.effortMenuOptions(runtime: "claude", model: "claude-haiku-4-5", in: catalog).isEmpty)

        // Selected model with supportedEfforts == nil falls back to all runtime.efforts.
        let sonnet45 = NewSessionPickerCatalog.effortOptions(runtime: "claude", model: "claude-sonnet-4-5", in: catalog)
        #expect(sonnet45.map(\.value) == ["low", "medium", "high", "max"])

        // supportedEfforts value not in runtime.efforts falls back to TeamCatalog.effortDetailLabel.
        let opus45 = NewSessionPickerCatalog.effortOptions(runtime: "claude", model: "claude-opus-4-5", in: catalog)
        #expect(opus45.map(\.value) == ["medium", "xhigh"])
        #expect(opus45.map(\.label) == ["Medium", "XHigh"])

        // Codex uses runtime.efforts custom labels when supportedEfforts is nil, and resolves Default via defaultModel.
        let codexDefault = NewSessionPickerCatalog.effortOptions(runtime: "codex", model: "", in: catalog)
        #expect(codexDefault.map(\.value) == ["low", "medium", "high", "xhigh"])
        #expect(codexDefault.map(\.label) == ["Low", "Medium", "High", "Extra High"])

        // Missing defaultModel falls back to runtime.efforts.
        var unmatchedDefaultCatalog = catalog
        unmatchedDefaultCatalog.runtimes[0].defaultModel = "unknown-model"
        #expect(NewSessionPickerCatalog.effortOptions(runtime: "claude", model: "", in: unmatchedDefaultCatalog).map(\.value) == ["low", "medium", "high", "max"])

        // Runtime with no efforts hides Effort.
        #expect(NewSessionPickerCatalog.effortOptions(runtime: "pi", model: "", in: catalog).isEmpty)

        // Speed hides when runtime.speeds is empty, and shows Default + formatted labels for Codex.
        #expect(NewSessionPickerCatalog.speedOptions(runtime: "claude", in: catalog).isEmpty)
        #expect(NewSessionPickerCatalog.speedMenuOptions(runtime: "claude", in: catalog).isEmpty)
        let codexSpeeds = NewSessionPickerCatalog.speedMenuOptions(runtime: "codex", in: catalog)
        #expect(codexSpeeds.map(\.value) == ["", "standard", "fast"])
        #expect(codexSpeeds.map(\.label) == ["Default", "Standard", "Fast"])

        // Model always starts with Default followed by runtime models.
        let claudeModels = NewSessionPickerCatalog.modelOptions(runtime: "claude", in: catalog)
        #expect(claudeModels.map(\.value) == ["", "claude-opus-4-6", "claude-sonnet-4-6", "claude-haiku-4-5", "claude-sonnet-4-5", "claude-opus-4-5"])
        #expect(claudeModels.first?.label == "Default")
        // Empty or whitespace catalog labels resolve identically for menu rows and closed buttons (never blank).
        var emptyLabelCatalog = catalog
        emptyLabelCatalog.runtimes[0].label = "   "
        emptyLabelCatalog.runtimes[0].models.append(.init(value: "claude-custom-1", label: "", supportedEfforts: ["high", "xhigh"]))
        emptyLabelCatalog.runtimes[0].models.append(.init(value: "claude-custom-2", label: "   ", supportedEfforts: nil))
        emptyLabelCatalog.runtimes[0].efforts = [
            .init(value: "high", label: "", supportedEfforts: nil),
            .init(value: "xhigh", label: "  ", supportedEfforts: nil),
        ]
        #expect(NewSessionPickerCatalog.agentOptions(selectedRuntime: "claude", in: emptyLabelCatalog).first?.label == "Claude Code")
        #expect(NewSessionPickerCatalog.selectedAgentLabel(runtime: "claude", in: emptyLabelCatalog) == "Claude Code")
        let customModelMenu = NewSessionPickerCatalog.modelOptions(runtime: "claude", in: emptyLabelCatalog)
        #expect(customModelMenu.first(where: { $0.value == "claude-custom-1" })?.label == "claude-custom-1")
        #expect(customModelMenu.first(where: { $0.value == "claude-custom-2" })?.label == "claude-custom-2")
        #expect(NewSessionPickerCatalog.selectedModelLabel(runtime: "claude", model: "claude-custom-1", in: emptyLabelCatalog) == "claude-custom-1")
        #expect(NewSessionPickerCatalog.selectedModelLabel(runtime: "claude", model: "claude-custom-2", in: emptyLabelCatalog) == "claude-custom-2")
        #expect(NewSessionPickerCatalog.selectedModelLabel(runtime: "claude", model: "", in: emptyLabelCatalog) == "Default")
        let emptyLabelEfforts = NewSessionPickerCatalog.effortMenuOptions(runtime: "claude", model: "claude-custom-1", in: emptyLabelCatalog)
        #expect(emptyLabelEfforts.map(\.label) == ["Default", "High", "XHigh"])
        #expect(NewSessionPickerCatalog.selectedEffortLabel(runtime: "claude", model: "claude-custom-1", effort: "high", in: emptyLabelCatalog) == "High")
        #expect(NewSessionPickerCatalog.selectedEffortLabel(runtime: "claude", model: "claude-custom-1", effort: "xhigh", in: emptyLabelCatalog) == "XHigh")
        #expect(NewSessionPickerCatalog.selectedEffortLabel(runtime: "claude", model: "claude-custom-1", effort: "", in: emptyLabelCatalog) == "Default")
        #expect(NewSessionPickerCatalog.selectedSpeedLabel(runtime: "codex", speed: "fast", in: catalog) == "Fast")
        #expect(NewSessionPickerCatalog.selectedSpeedLabel(runtime: "codex", speed: "", in: catalog) == "Default")
    }

    @Test func agentFilteringStaleUnavailableRoleLockWidthsIdentifiersAndPlacement() {
        let catalog = richCatalog()

        // Installed runtimes only in catalog order; unavailable copilot excluded when unselected.
        let installed = NewSessionPickerCatalog.agentOptions(selectedRuntime: "claude", in: catalog)
        #expect(installed.map(\.name) == ["claude", "codex", "antigravity", "pi", "opencode", "trae", "cursor", "grok"])
        #expect(installed.allSatisfy { $0.available })
        #expect(NewSessionPickerCatalog.isSelectedAgentAvailable("claude", in: catalog))

        // Stale unavailable selection (present in catalog with available == false) stays visible with .off tint and warning detail.
        let staleDraft = NewSessionDraft(kind: .chat, runtime: "copilot")
        #expect(!NewSessionPickerCatalog.isSelectedAgentAvailable("copilot", in: catalog))
        let staleOptions = NewSessionPickerCatalog.agentOptions(selectedRuntime: "copilot", in: catalog)
        let staleCopilot = staleOptions.first { $0.name == "copilot" }
        #expect(staleCopilot != nil && staleCopilot?.available == false)

        let staleAgentPage = NewSessionSheet.chatMenuPage(for: .agent, draft: staleDraft, catalog: catalog, computerName: "MacBook Pro")
        #expect(staleAgentPage.width == 280)
        #expect(staleAgentPage.scrollableGroups == [0: 208])
        #expect(staleAgentPage.scrollSelectedIntoView)
        let staleItem = staleAgentPage.groups[0].first { $0.id == "new.agent.option.copilot" }
        #expect(staleItem?.leading == .mark(.copilot, tint: .off))
        #expect(staleItem?.height == 50)
        #expect(staleItem?.highlightSelected == true)
        #expect(staleItem?.trailing == .check)
        #expect(staleItem?.titleWeight == .semibold)
        let darkTraits = UITraitCollection(userInterfaceStyle: .dark)
        #expect(staleItem?.titleColor.map { UIColor($0).resolvedColor(with: darkTraits) } == UIColor(Palette.muted).resolvedColor(with: darkTraits))
        #expect(staleItem?.detail != nil)
        #expect(staleItem?.detailColor.map { UIColor($0).resolvedColor(with: darkTraits) } == UIColor(Palette.warning).resolvedColor(with: darkTraits))

        // Installed items preserve brand tints and 44 pt height.
        let claudeItem = staleAgentPage.groups[0].first { $0.id == "new.agent.option.claude" }
        #expect(claudeItem?.leading == .mark(.claude, tint: .claude))
        #expect(claudeItem?.height == 44 && claudeItem?.detail == nil && claudeItem?.titleColor == nil)
        let traeItem = staleAgentPage.groups[0].first { $0.id == "new.agent.option.trae" }
        #expect(traeItem?.leading == .mark(.trae, tint: .trae))
        let codexItem = staleAgentPage.groups[0].first { $0.id == "new.agent.option.codex" }
        #expect(codexItem?.leading == .mark(.codex, tint: .text))

        // Missing-from-catalog selected runtime is also preserved as unavailable.
        let missingOptions = NewSessionPickerCatalog.agentOptions(selectedRuntime: "custom-cli", in: catalog)
        #expect(missingOptions.last == .init(name: "custom-cli", label: "custom-cli", runtime: .other, available: false))
        #expect(!NewSessionPickerCatalog.isSelectedAgentAvailable("custom-cli", in: catalog))

        // Role-locked draft blocks Agent menu while keeping Model, Effort, and Speed editable.
        let roleLockedDraft = NewSessionDraft(kind: .chat, runtime: "codex", role: "reviewer", model: "", effort: "high", speed: "standard")
        #expect(NewSessionSheet.chatMenuPage(for: .agent, draft: roleLockedDraft, catalog: catalog, computerName: "MacBook Pro").isEmpty)

        var selectedModel: String?
        var selectedEffort: String?
        var selectedSpeed: String?
        let modelPage = NewSessionSheet.chatMenuPage(for: .model, draft: roleLockedDraft, catalog: catalog, computerName: "MacBook Pro", onSelectModel: { selectedModel = $0 })
        let effortPage = NewSessionSheet.chatMenuPage(for: .effort, draft: roleLockedDraft, catalog: catalog, computerName: "MacBook Pro", onSelectEffort: { selectedEffort = $0 })
        let speedPage = NewSessionSheet.chatMenuPage(for: .speed, draft: roleLockedDraft, catalog: catalog, computerName: "MacBook Pro", onSelectSpeed: { selectedSpeed = $0 })

        #expect(modelPage.width == 248 && modelPage.scrollableGroups.isEmpty)
        #expect(modelPage.groups[0].allSatisfy { $0.leading == .none && $0.height == 44 })
        #expect(modelPage.groups[0].map(\.id) == ["new.model.option.default", "new.model.option.gpt-5.3-codex", "new.model.option.o3"])
        #expect(modelPage.groups[0][0].selected && modelPage.groups[0][0].highlightSelected)
        modelPage.groups[0][2].action()
        #expect(selectedModel == "o3")

        #expect(effortPage.width == 220 && effortPage.scrollableGroups == [0: 208])
        #expect(effortPage.groups[0].allSatisfy { $0.leading == .none && $0.height == 44 })
        #expect(effortPage.groups[0].map(\.id) == ["new.effort.option.default", "new.effort.option.low", "new.effort.option.medium", "new.effort.option.high", "new.effort.option.xhigh"])
        #expect(effortPage.initialFocusID == "new.effort.option.high")
        effortPage.groups[0][4].action()
        #expect(selectedEffort == "xhigh")

        #expect(speedPage.width == 220 && speedPage.scrollableGroups.isEmpty)
        #expect(speedPage.groups[0].allSatisfy { $0.leading == .none && $0.height == 44 })
        #expect(speedPage.groups[0].map(\.id) == ["new.speed.option.default", "new.speed.option.standard", "new.speed.option.fast"])
        #expect(speedPage.initialFocusID == "new.speed.option.standard")
        speedPage.groups[0][2].action()
        #expect(selectedSpeed == "fast")

        // Model page with > 4 items (Claude: Default + 5 models = 6) caps at 208 pt.
        let claudeDraft = NewSessionDraft(kind: .chat, runtime: "claude", model: "claude-opus-4-6")
        let claudeModelPage = NewSessionSheet.chatMenuPage(for: .model, draft: claudeDraft, catalog: catalog, computerName: "MacBook Pro")
        #expect(claudeModelPage.width == 248 && claudeModelPage.scrollableGroups == [0: 208])
        #expect(claudeModelPage.estimatedHeight == 224)

        // Field accessibility identifiers follow spec contract.
        #expect(NewSessionSheet.ChatMenuField.agent.rowIdentifier == "new.agent")
        #expect(NewSessionSheet.ChatMenuField.agent.labelIdentifier == "new.label.agent")
        #expect(NewSessionSheet.ChatMenuField.agent.menuIdentifier == "new.agent.menu")
        #expect(NewSessionSheet.ChatMenuField.model.rowIdentifier == "new.model")
        #expect(NewSessionSheet.ChatMenuField.model.labelIdentifier == "new.label.model")
        #expect(NewSessionSheet.ChatMenuField.model.menuIdentifier == "new.model.menu")
        #expect(NewSessionSheet.ChatMenuField.effort.rowIdentifier == "new.effort")
        #expect(NewSessionSheet.ChatMenuField.effort.labelIdentifier == "new.label.effort")
        #expect(NewSessionSheet.ChatMenuField.effort.menuIdentifier == "new.effort.menu")
        #expect(NewSessionSheet.ChatMenuField.speed.rowIdentifier == "new.speed")
        #expect(NewSessionSheet.ChatMenuField.speed.labelIdentifier == "new.label.speed")
        #expect(NewSessionSheet.ChatMenuField.speed.menuIdentifier == "new.speed.menu")

        // Smart vertical placement: opens below when room fits, flips upward clamped below nav bar when tight.
        let belowAgent = NewSessionSheet.ChatMenuPlacement.resolve(
            anchorRect: CGRect(x: 16, y: 16, width: 370, height: 48),
            containerHeight: 400,
            menuHeight: 224
        )
        #expect(!belowAgent.opensUpward && belowAgent.alignment == .topTrailing && belowAgent.anchor == .topTrailing)
        #expect(belowAgent.topInset == 68 && belowAgent.bottomInset == 12)

        let aboveEffort = NewSessionSheet.ChatMenuPlacement.resolve(
            anchorRect: CGRect(x: 16, y: 160, width: 370, height: 48),
            containerHeight: 380,
            menuHeight: 224
        )
        #expect(aboveEffort.opensUpward && aboveEffort.alignment == .bottomTrailing && aboveEffort.anchor == .bottomTrailing)
        #expect(aboveEffort.topInset == 8)
        #expect(380 - aboveEffort.bottomInset - 224 >= 8)

        // Scale-aware compact height: spacing only between rows; Large preset height flips a short menu that fits nominal but not scaled below.
        #expect(speedPage.estimatedHeight == 152)
        let largeRowMinHeight = 44 * UITextSizePreset.large.scaleFactor
        let scaledSpeedHeight = speedPage.estimatedHeight(rowMinHeight: largeRowMinHeight)
        #expect(scaledSpeedHeight > 166 && scaledSpeedHeight < 170)
        // Overflowing groups keep the 208 pt cap (+ 16 pt outer padding = 224 pt) even when scaled.
        #expect(claudeModelPage.estimatedHeight(rowMinHeight: largeRowMinHeight) == 224)

        // With 158 pt below the trigger row (between 152 nominal and ~168 scaled) and 220 pt above:
        let tightAnchor = CGRect(x: 16, y: 232, width: 370, height: 48)
        let nominalFitsBelow = NewSessionSheet.ChatMenuPlacement.resolve(
            anchorRect: tightAnchor,
            containerHeight: 454,
            menuHeight: speedPage.estimatedHeight
        )
        #expect(!nominalFitsBelow.opensUpward)
        let scaledFlipsAbove = NewSessionSheet.ChatMenuPlacement.resolve(
            anchorRect: tightAnchor,
            containerHeight: 454,
            menuHeight: scaledSpeedHeight
        )
        #expect(scaledFlipsAbove.opensUpward && scaledFlipsAbove.alignment == .bottomTrailing)
        #expect(scaledFlipsAbove.topInset == 8 && scaledFlipsAbove.bottomInset == 226)

        let aboveSpeed = NewSessionSheet.ChatMenuPlacement.resolve(
            anchorRect: CGRect(x: 16, y: 208, width: 370, height: 48),
            containerHeight: 350,
            menuHeight: speedPage.estimatedHeight
        )
        #expect(aboveSpeed.opensUpward && aboveSpeed.alignment == .bottomTrailing)
        #expect(aboveSpeed.topInset == 8 && aboveSpeed.bottomInset == 146)
    }

    @Test func glassMenuCapsOverflowAutoScrollsSelectionFitsCompactAndRendersIconlessRows() async throws {
        @MainActor func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
        }

        @MainActor func hasVisibleIndicator(in scrollView: UIScrollView) -> Bool {
            func check(_ view: UIView) -> Bool {
                let typeName = String(describing: type(of: view))
                let presentationAlpha = view.layer.presentation()?.opacity ?? view.layer.opacity
                if typeName.contains("_UIScrollViewScrollIndicator"),
                   !view.isHidden, max(view.alpha, CGFloat(presentationAlpha)) > 0.01, view.bounds.height > 10 {
                    return true
                }
                return view.subviews.contains(where: check)
            }
            return check(scrollView)
        }

        let catalog = richCatalog()

        // 1. Overflowing (> 4) Agent menu caps ScrollableMenuGroup at 208 pt, flashes indicator, and reveals offscreen last row (Grok) fully inside viewport.
        let deepDraft = NewSessionDraft(kind: .chat, runtime: "grok")
        let agentPage = NewSessionSheet.chatMenuPage(for: .agent, draft: deepDraft, catalog: catalog, computerName: "MacBook Pro")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
        }

        window.rootViewController = UIHostingController(
            rootView: HostedGlassMenuPage(page: agentPage, identifier: "new.agent.menu")
        )
        window.makeKeyAndVisible()

        var scrollView: UIScrollView?
        var sawFlashedIndicator = false
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if let found = findScrollView(in: window), found.bounds.height > 1 {
                scrollView = found
                if hasVisibleIndicator(in: found) {
                    sawFlashedIndicator = true
                }
            }
            if let sv = scrollView, sv.contentOffset.y + sv.bounds.height >= sv.contentSize.height - 2, sawFlashedIndicator {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let overflowSV = try #require(scrollView)
        #expect(abs(overflowSV.bounds.height - 208) <= 1)
        #expect(overflowSV.contentSize.height > 350)
        #expect(overflowSV.isScrollEnabled && overflowSV.showsVerticalScrollIndicator)
        let grokMaxY = overflowSV.contentSize.height
        let grokMinY = grokMaxY - 44
        #expect(overflowSV.contentOffset.y <= grokMinY + 1 && overflowSV.contentOffset.y + overflowSV.bounds.height >= grokMaxY - 1,
                "Offscreen last item (Grok) should be fully visible inside the 208 pt viewport; offset=\(overflowSV.contentOffset.y), contentHeight=\(overflowSV.contentSize.height)")
        #expect(sawFlashedIndicator)

        // 1b. Already-visible row 4 (High in 5-item Effort menu, A3) leaves initial scroll offset at 0 so Default stays intact and Max peeks.
        let a3Draft = NewSessionDraft(kind: .chat, runtime: "claude", model: "claude-opus-4-6", effort: "high")
        let effortPage = NewSessionSheet.chatMenuPage(for: .effort, draft: a3Draft, catalog: catalog, computerName: "MacBook Pro")
        window.rootViewController = UIHostingController(
            rootView: HostedGlassMenuPage(page: effortPage, identifier: "new.effort.menu")
        )
        window.layoutIfNeeded()
        var effortSV: UIScrollView?
        for _ in 0..<30 {
            window.layoutIfNeeded()
            if let found = findScrollView(in: window), found.bounds.height > 1 {
                effortSV = found
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let a3ScrollView = try #require(effortSV)
        #expect(abs(a3ScrollView.bounds.height - 208) <= 1)
        #expect(a3ScrollView.contentSize.height > 220)
        #expect(abs(a3ScrollView.contentOffset.y) <= 1,
                "Already-visible 4th row (High) should not scroll the menu down; got offset=\(a3ScrollView.contentOffset.y)")

        // 2. Compact (<= 4) Speed menu omits ScrollableMenuGroup so no inner UIScrollView overflows.
        let codexDraft = NewSessionDraft(kind: .chat, runtime: "codex", speed: "standard")
        let speedPage = NewSessionSheet.chatMenuPage(for: .speed, draft: codexDraft, catalog: catalog, computerName: "MacBook Pro")
        window.rootViewController = UIHostingController(
            rootView: HostedGlassMenuPage(page: speedPage, identifier: "new.speed.menu")
        )
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        window.layoutIfNeeded()
        #expect(findScrollView(in: window) == nil, "Compact <= 4 menu should fit exact content height without a scroll view")

        // 2b. Compact Speed menu at Large UI text preset with 158 pt below and room above flips upward so ViewThatFits never forces scrolling.
        let largeContainer = UIViewController()
        let largeHost = UIHostingController(
            rootView: HostedLargeOverlay(page: speedPage, anchorRect: CGRect(x: 16, y: 232, width: 370, height: 48))
                .frame(width: 402, height: 454)
                .environment(\.uiTextSize, .large)
        )
        largeHost.safeAreaRegions = []
        largeContainer.addChild(largeHost)
        largeContainer.view.addSubview(largeHost.view)
        largeHost.didMove(toParent: largeContainer)
        window.rootViewController = largeContainer
        largeContainer.view.frame = window.bounds
        largeHost.view.frame = CGRect(x: 0, y: 0, width: 402, height: 454)
        largeContainer.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        largeContainer.view.layoutIfNeeded()
        #expect(findScrollView(in: largeHost.view) == nil,
                "Short menu at Large text size with 158 pt below and room above must flip upward instead of falling back to ViewThatFits ScrollView")

        // 3. Leading.none renders text from 12 pt left padding without a 30 pt icon gutter; stale unavailable row renders amber detail.
        let iconlessItem = GlassMenuItem(id: "new.model.option.default", leading: .none, title: "Default", trailing: .check, height: 44, titleWeight: .semibold, highlightSelected: true)
        let markedItem = GlassMenuItem(id: "new.agent.option.claude", leading: .mark(.claude, tint: .claude), title: "Claude Code", trailing: .check, height: 44, titleWeight: .semibold, highlightSelected: true)
        let staleItem = GlassMenuItem(
            id: "new.agent.option.copilot",
            leading: .mark(.copilot, tint: .off),
            title: "GitHub Copilot CLI",
            detail: Text("Unavailable on MacBook Pro").foregroundStyle(Palette.warning),
            detailColor: Palette.warning,
            trailing: .check,
            height: 50,
            titleWeight: .semibold,
            titleColor: Palette.muted,
            highlightSelected: true
        )

        let previousTheme = Palette.activeTheme
        Palette.apply(.runner)
        defer { Palette.apply(previousTheme) }

        let iconlessImage = try renderHostedImage(HostedGlassMenuRow(item: iconlessItem).frame(width: 232, height: 44), size: CGSize(width: 232, height: 44), scale: 2, in: window)
        let markedImage = try renderHostedImage(HostedGlassMenuRow(item: markedItem).frame(width: 272, height: 44), size: CGSize(width: 272, height: 44), scale: 2, in: window)
        let staleImage = try renderHostedImage(HostedGlassMenuRow(item: staleItem).frame(width: 272, height: 50), size: CGSize(width: 272, height: 50), scale: 2, in: window)

        let iconlessTextMinX = try firstBrightTextX(in: iconlessImage, scale: 2)
        let markedTextMinX = try firstBrightTextX(in: markedImage, startingAtX: 42, scale: 2)
        #expect(iconlessTextMinX >= 10 && iconlessTextMinX < 24, "Leading.none text should start near 12 pt padding without an icon gutter, got x=\(iconlessTextMinX)")
        #expect(markedTextMinX >= 48 && markedTextMinX < 64, "Leading.mark text should start past the 30 pt tile + 12 pt gap, got x=\(markedTextMinX)")

        let stalePixels = try rgbaPixels(staleImage)
        let hasAmberDetail = stalePixels.contains { p in
            guard p.3 > 120 else { return false }
            let a = Double(p.3) / 255.0
            let r = Double(p.0) / a, g = Double(p.1) / a, b = Double(p.2) / a
            return r > 200 && g > 130 && g < 210 && b < 80
        }
        #expect(hasAmberDetail, "Stale unavailable row should render amber warning detail")
    }

    @Test func presentedSheetScopesScrollPrecedenceToOpenMenuAndRestoresOnClose() async throws {
        let catalog = richCatalog()
        let connection = MockConnection(overview: MockData.overview(for: MockData.mac), features: MockConnection.features)
        await connection.setCatalog(catalog)
        let host = HostStore(
            computer: .init(id: MockData.mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.state != .connected || host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        defer {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            window.layoutIfNeeded()
        }

        // 1. Real NewSessionSheet with no open menu preserves default sheet scroll-expansion policy across chat, mission, and terminal.
        for kind in NewSessionKind.allCases {
            let presenter = UIHostingController(rootView: PresentedNewSessionSheetHost(host: host, kind: kind))
            window.rootViewController = presenter
            window.makeKeyAndVisible()
            presenter.view.frame = window.bounds
            presenter.view.layoutIfNeeded()

            var sheetController: UISheetPresentationController?
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if let presented = presenter.presentedViewController, let sheet = presented.sheetPresentationController {
                    sheetController = sheet
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let sheet = try #require(sheetController, "Expected presented \(kind.rawValue) sheet")
            #expect(sheet.prefersScrollingExpandsWhenScrolledToEdge, "Closed \(kind.rawValue) sheet must retain default scroll-expansion behavior")
            #expect(presenter.presentedViewController?.isModalInPresentation == false)

            presenter.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(50))
        }

        // 2. Closed -> Open -> Closed transition scopes prefersScrollingExpandsWhenScrolledToEdge and interactiveDismissDisabled strictly to activeMenu != nil, and places a priority Escape responder ahead of .cancellationAction while open.
        let modelPage = NewSessionSheet.chatMenuPage(
            for: .model,
            draft: NewSessionDraft(kind: .chat, runtime: "claude"),
            catalog: catalog,
            computerName: "MacBook Pro"
        )
        let menuState = HostedSheetMenuState()
        let sheetHost = UIHostingController(rootView: PresentedChatMenuSheetHost(page: modelPage, state: menuState))
        window.rootViewController = sheetHost
        window.makeKeyAndVisible()
        sheetHost.view.frame = window.bounds
        sheetHost.view.layoutIfNeeded()

        func findEscapeView(in root: UIView) -> ChatMenuOverlayBridge.EscapeCatcherView? {
            if let view = root as? ChatMenuOverlayBridge.EscapeCatcherView { return view }
            for sub in root.subviews {
                if let found = findEscapeView(in: sub) { return found }
            }
            return nil
        }

        var presentedVC: UIViewController?
        for _ in 0..<40 {
            window.layoutIfNeeded()
            if let vc = sheetHost.presentedViewController, vc.sheetPresentationController != nil {
                presentedVC = vc
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let activeSheetVC = try #require(presentedVC, "Expected presented sheet")
        let activeSheet = try #require(activeSheetVC.sheetPresentationController)

        // Closed initially: default sheet expansion & interactive dismiss intact, no Escape catcher mounted.
        #expect(activeSheet.prefersScrollingExpandsWhenScrolledToEdge, "Closed sheet must allow default scroll expansion")
        #expect(!activeSheetVC.isModalInPresentation)
        #expect(findEscapeView(in: activeSheetVC.view) == nil)

        // Open menu: scroll priority flips to .scrolls (prefersScrollingExpandsWhenScrolledToEdge == false), interactive dismiss disables, and Escape catcher claims first responder.
        menuState.menuOpen = true
        var escapeView: ChatMenuOverlayBridge.EscapeCatcherView?
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if let found = findEscapeView(in: activeSheetVC.view),
               found.isFirstResponder,
               !activeSheet.prefersScrollingExpandsWhenScrolledToEdge,
               activeSheetVC.isModalInPresentation {
                escapeView = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let catcher = try #require(escapeView, "Expected EscapeCatcherView to claim first responder while open")
        #expect(!(catcher is UIKeyInput), "Escape catcher must not conform to UIKeyInput so software keyboard never opens")
        #expect(!activeSheet.prefersScrollingExpandsWhenScrolledToEdge, "Open menu must give scrolling precedence over sheet expansion")
        #expect(activeSheetVC.isModalInPresentation, "Open menu must disable interactive sheet dismissal")

        // Responder-chain Escape command has wantsPriorityOverSystemBehavior and dispatches to the catcher via nil-target sendAction without dismissing the sheet.
        let escapeCommand = try #require(catcher.keyCommands?.first { $0.input == UIKeyCommand.inputEscape && $0.modifierFlags.isEmpty })
        #expect(escapeCommand.wantsPriorityOverSystemBehavior)
        let action = try #require(escapeCommand.action)
        #expect(catcher.target(forAction: action, withSender: escapeCommand) as AnyObject === catcher)
        let dispatched = UIApplication.shared.sendAction(action, to: nil, from: escapeCommand, for: nil)
        #expect(dispatched)

        // Closed after Escape: menu closes, sheet stays open, and default sheet scroll-expansion & dismiss policies restore.
        for _ in 0..<40 where menuState.menuOpen || catcher.isFirstResponder || activeSheetVC.isModalInPresentation || !activeSheet.prefersScrollingExpandsWhenScrolledToEdge {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!menuState.menuOpen, "Escape must close the open GlassMenu")
        #expect(menuState.closeCount == 1)
        #expect(!menuState.sheetDismissed, "Escape must keep New chat sheet and draft open")
        #expect(sheetHost.presentedViewController != nil)
        #expect(!catcher.isFirstResponder, "Closing the menu must resign Escape catcher first responder")
        #expect(!activeSheetVC.isModalInPresentation, "Closing the menu must restore interactive sheet dismissal")
        #expect(activeSheet.prefersScrollingExpandsWhenScrolledToEdge, "Closing the menu must restore default sheet scroll-expansion behavior")
    }

    private func renderHostedImage<V: View>(_ view: V, size: CGSize, scale: CGFloat, in window: UIWindow) throws -> CGImage {
        let container = UIViewController()
        container.overrideUserInterfaceStyle = .dark
        container.view.backgroundColor = .clear
        let host = UIHostingController(rootView: view.environment(\.colorScheme, .dark))
        host.overrideUserInterfaceStyle = .dark
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        window.rootViewController = container
        window.makeKeyAndVisible()
        container.view.frame = window.bounds
        host.view.frame = CGRect(x: 0, y: 120, width: size.width, height: size.height)
        container.view.setNeedsLayout()
        container.view.layoutIfNeeded()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        return try #require(rendered.cgImage)
    }

    private func rgbaPixels(_ image: CGImage) throws -> [(UInt8, UInt8, UInt8, UInt8)] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 0, to: bytes.count, by: 4).map { (bytes[$0], bytes[$0 + 1], bytes[$0 + 2], bytes[$0 + 3]) }
    }

    private func firstBrightTextX(in image: CGImage, startingAtX minPointX: Int = 0, scale: Int = 1) throws -> Int {
        let pixels = try rgbaPixels(image)
        let startPixelX = minPointX * scale
        for x in startPixelX..<image.width {
            for y in 0..<image.height {
                let p = pixels[y * image.width + x]
                if p.3 > 180, p.0 > 160, p.1 > 160, p.2 > 160 {
                    return x / scale
                }
            }
        }
        return image.width / scale
    }
}

private struct HostedGlassMenuPage: View {
    let page: GlassMenuPage
    let identifier: String
    @AccessibilityFocusState private var focus: String?

    var body: some View {
        GlassMenuOverlay(alignment: .topTrailing, top: 68, bottom: 12, width: page.width, anchor: .topTrailing, identifier: identifier, close: {}) {
            GlassMenuPresenterRows(page: page, focus: $focus, close: {})
        }
    }
}

private struct HostedLargeOverlay: View {
    let page: GlassMenuPage
    let anchorRect: CGRect
    @AccessibilityFocusState private var focus: String?

    var body: some View {
        ChatMenuOverlayHost(
            field: .speed,
            menuPage: page,
            anchorFrame: anchorRect,
            focus: $focus,
            close: {}
        )
        .uiTextCappedAtLarge()
    }
}

private struct HostedGlassMenuRow: View {
    let item: GlassMenuItem
    @AccessibilityFocusState private var focus: String?

    var body: some View {
        GlassMenuRow(item: item, focus: $focus, tap: {})
    }
}

private struct PresentedNewSessionSheetHost: View {
    let host: HostStore
    let kind: NewSessionKind
    @State private var presented = true

    var body: some View {
        Color.clear
            .sheet(isPresented: $presented) {
                NewSessionSheet(
                    host: host,
                    kind: kind,
                    project: nil,
                    grid: TerminalGrid(columns: 80, rows: 24),
                    started: { _ in }
                )
            }
    }
}

@MainActor
@Observable
private final class HostedSheetMenuState {
    var menuOpen = false
    var closeCount = 0
    var sheetDismissed = false
}

private struct PresentedChatMenuSheetHost: View {
    let page: GlassMenuPage
    let state: HostedSheetMenuState
    @State private var presented = true
    @AccessibilityFocusState private var focus: String?

    var body: some View {
        Color.clear
            .sheet(isPresented: $presented, onDismiss: { state.sheetDismissed = true }) {
                NavigationStack {
                    ZStack {
                        Color.black
                        if state.menuOpen {
                            ChatMenuOverlayHost(
                                field: .model,
                                menuPage: page,
                                anchorFrame: CGRect(x: 16, y: 112, width: 370, height: 48),
                                focus: $focus,
                                close: {
                                    state.closeCount += 1
                                    state.menuOpen = false
                                }
                            )
                            .uiTextCappedAtLarge()
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { presented = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
                .interactiveDismissDisabled(state.menuOpen)
            }
    }
}
