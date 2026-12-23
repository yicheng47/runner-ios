import Foundation

enum TeamCatalog {
    static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func meaningfulPrompt(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    static func cleanHandle(_ handle: String) -> String {
        NewSessionPickerCatalog.cleanHandle(handle.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func crewHandlesSummary(_ slots: [Companion.CatalogSlot]) -> String {
        let handles = slots.map { cleanHandle($0.handle) }.filter { !$0.isEmpty }
        return handles.isEmpty ? AppLocale.string("No slots") : handles.joined(separator: " · ")
    }

    static func runtimeLabel(_ key: String, in catalog: Companion.Catalog?) -> String {
        if let runtime = catalog?.runtimes.first(where: { $0.name == key }) {
            return runtime.label
        }
        let parsed = Runtime(key: key)
        if parsed == .other, !key.isEmpty {
            return key
        }
        return parsed.rawValue
    }

    static func modelLabel(_ value: String?, runtime: String, in catalog: Companion.Catalog?) -> String? {
        guard let value = nonEmpty(value) else { return nil }
        if let label = catalog?.runtimes.first(where: { $0.name == runtime })?.models.first(where: { $0.value == value })?.label {
            return label
        }
        return value
    }

    static func effortListLabel(_ value: String?) -> String? {
        nonEmpty(value)
    }

    static func effortDetailLabel(_ value: String?, runtime: String, in catalog: Companion.Catalog?) -> String? {
        guard let value = nonEmpty(value) else { return nil }
        if let label = nonEmpty(catalog?.runtimes.first(where: { $0.name == runtime })?.efforts.first(where: { $0.value == value })?.label) {
            return label
        }
        switch value.lowercased() {
        case "xhigh": return AppLocale.string(LocalizedStringResource("effort.xhigh", defaultValue: "XHigh", comment: "Extra high reasoning effort"))
        case "low": return AppLocale.string(LocalizedStringResource("effort.low", defaultValue: "Low", comment: "Low reasoning effort"))
        case "medium": return AppLocale.string(LocalizedStringResource("effort.medium", defaultValue: "Medium", comment: "Medium reasoning effort"))
        case "high": return AppLocale.string(LocalizedStringResource("effort.high", defaultValue: "High", comment: "High reasoning effort"))
        case "max": return AppLocale.string(LocalizedStringResource("effort.max", defaultValue: "Max", comment: "Max reasoning effort"))
        case "ultra": return AppLocale.string(LocalizedStringResource("effort.ultra", defaultValue: "Ultra", comment: "Ultra reasoning effort"))
        case "minimal": return AppLocale.string(LocalizedStringResource("effort.minimal", defaultValue: "Minimal", comment: "Minimal reasoning effort"))
        case "none": return AppLocale.string(LocalizedStringResource("effort.none", defaultValue: "None", comment: "No reasoning effort"))
        default:
            return value.prefix(1).uppercased() + value.dropFirst()
        }
    }

    static func speedDetailLabel(_ value: String?) -> String? {
        guard let value = nonEmpty(value) else { return nil }
        switch value.lowercased() {
        case "fast": return AppLocale.string(LocalizedStringResource("speed.fast", defaultValue: "Fast", comment: "Fast agent speed"))
        case "standard": return AppLocale.string(LocalizedStringResource("speed.standard", defaultValue: "Standard", comment: "Standard agent speed"))
        default: return value.prefix(1).uppercased() + value.dropFirst()
        }
    }

    static func permissionModeLabel(_ value: WireValue<Companion.RolePermissionMode>?) -> String? {
        guard let value else { return nil }
        guard let known = Companion.RolePermissionMode(rawValue: value.rawValue) else {
            return value.rawValue
        }
        switch known {
        case .default: return AppLocale.string("Default")
        case .acceptEdits: return AppLocale.string("Accept edits")
        case .auto: return AppLocale.string("Auto")
        case .bypass: return AppLocale.string(LocalizedStringResource("permission.bypass", defaultValue: "Bypass", comment: "Bypass permission mode"))
        }
    }

    static func roleListSubtitle(_ role: Companion.CatalogRole, in catalog: Companion.Catalog?) -> String {
        [
            runtimeLabel(role.runtime, in: catalog),
            modelLabel(role.model, runtime: role.runtime, in: catalog),
            effortListLabel(role.effort),
        ]
        .compactMap { $0?.isEmpty == false ? $0 : nil }
        .joined(separator: " · ")
    }

    static func baseRoleSubtitle(
        role: Companion.RoleDetail?,
        catalogRole: Companion.CatalogRole?,
        in catalog: Companion.Catalog?
    ) -> String {
        let handle: String?
        let runtime: String
        let model: String?
        let effort: String?
        if let role {
            handle = nonEmpty(role.handle)
            runtime = nonEmpty(role.runtime) ?? ""
            model = nonEmpty(role.model)
            effort = nonEmpty(role.effort)
        } else {
            handle = nonEmpty(catalogRole?.handle)
            runtime = nonEmpty(catalogRole?.runtime) ?? ""
            model = nonEmpty(catalogRole?.model)
            effort = nonEmpty(catalogRole?.effort)
        }
        return [
            handle.map { "@\(cleanHandle($0))" },
            runtime.isEmpty ? nil : runtimeLabel(runtime, in: catalog),
            runtime.isEmpty ? nonEmpty(model) : modelLabel(model, runtime: runtime, in: catalog),
            effortListLabel(effort),
        ]
        .compactMap { $0?.isEmpty == false ? $0 : nil }
        .joined(separator: " · ")
    }

    static func slotRuntimeOverride(_ slot: Companion.CrewSlotDetail, baseRuntime: String?) -> String? {
        guard let raw = nonEmpty(slot.runtime) else { return nil }
        if let base = nonEmpty(baseRuntime), raw == base { return nil }
        return raw
    }

    static func slotHasOverride(_ slot: Companion.CrewSlotDetail, baseRole: Companion.CatalogRole?) -> Bool {
        slotRuntimeOverride(slot, baseRuntime: baseRole?.runtime) != nil
            || nonEmpty(slot.model) != nil
            || nonEmpty(slot.effort) != nil
            || nonEmpty(slot.speed) != nil
    }

    static func slotOverrideSummary(
        _ slot: Companion.CrewSlotDetail,
        baseRole: Companion.CatalogRole?,
        in catalog: Companion.Catalog?
    ) -> String? {
        let runtimeOverride = slotRuntimeOverride(slot, baseRuntime: baseRole?.runtime)
        let effectiveRuntime = runtimeOverride ?? baseRole?.runtime ?? ""
        let parts: [String] = [
            runtimeOverride.map { runtimeLabel($0, in: catalog) },
            nonEmpty(slot.model).flatMap { effectiveRuntime.isEmpty ? $0 : modelLabel($0, runtime: effectiveRuntime, in: catalog) },
            effortListLabel(slot.effort),
            nonEmpty(slot.speed),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func slotRoleSummary(
        _ slot: Companion.CrewSlotDetail,
        baseRole: Companion.CatalogRole?,
        in catalog: Companion.Catalog?
    ) -> String {
        let roleName = baseRole?.name ?? slot.role
        if slotHasOverride(slot, baseRole: baseRole) {
            return AppLocale.string("Role: \(roleName)")
        }
        guard let baseRole else { return AppLocale.string("Role: \(roleName)") }
        let details = roleListSubtitle(baseRole, in: catalog)
        return details.isEmpty ? AppLocale.string("Role: \(roleName)") : AppLocale.string("Role: \(roleName) · \(details)")
    }

    static func formatCommand(command: String, args: [String]) -> String {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !args.isEmpty else { return "" }
        var rawParts: [String] = []
        if !command.isEmpty {
            rawParts.append(command)
        }
        rawParts.append(contentsOf: args)
        let formatted = rawParts.map(shellQuoteArg)
        return "$ " + formatted.joined(separator: " ")
    }

    private static func shellQuoteArg(_ value: String) -> String {
        if value.isEmpty {
            return "''"
        }
        let isSafe = value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, // 0-9, A-Z, a-z
                 0x2B, 0x2D, 0x2E, 0x2F, 0x3A, 0x3D, 0x40, 0x5F, 0x25: // + - . / : = @ _ %
                return true
            default:
                return false
            }
        }
        if isSafe {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func runtimeSupportsSpeed(_ runtimeKey: String, in catalog: Companion.Catalog?) -> Bool {
        catalog?.runtimes.first(where: { $0.name == runtimeKey })?.speeds.isEmpty == false
    }
}

struct EffectiveSlotConfiguration: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let value: String
        let isOverridden: Bool
    }

    let runtimeKey: String
    let runtime: Runtime
    let runtimeField: Field
    let modelField: Field
    let effortField: Field
    let speedField: Field?
    let permissionModeField: Field?
    let hasAnyOverride: Bool

    static func resolve(
        slot: Companion.CrewSlotDetail,
        baseRole: Companion.RoleDetail?,
        catalogRole: Companion.CatalogRole?,
        catalog: Companion.Catalog?
    ) -> EffectiveSlotConfiguration {
        let baseRuntime: String
        let rawBaseModel: String?
        let rawBaseEffort: String?
        let rawBaseSpeed: String?
        if let baseRole {
            baseRuntime = TeamCatalog.nonEmpty(baseRole.runtime) ?? ""
            rawBaseModel = TeamCatalog.nonEmpty(baseRole.model)
            rawBaseEffort = TeamCatalog.nonEmpty(baseRole.effort)
            rawBaseSpeed = TeamCatalog.nonEmpty(baseRole.speed)
        } else {
            baseRuntime = TeamCatalog.nonEmpty(catalogRole?.runtime) ?? ""
            rawBaseModel = TeamCatalog.nonEmpty(catalogRole?.model)
            rawBaseEffort = TeamCatalog.nonEmpty(catalogRole?.effort)
            rawBaseSpeed = TeamCatalog.nonEmpty(catalogRole?.speed)
        }
        let runtimeOverride = TeamCatalog.slotRuntimeOverride(slot, baseRuntime: baseRuntime)
        let runtimeOverridden = runtimeOverride != nil
        let effectiveRuntimeKey = runtimeOverride ?? baseRuntime

        // Matching runner-daemon's resolve_runtime_override: a differing runtime starts from its own defaults
        // rather than inheriting the base role's model/effort/speed or permission flags from the original engine.
        let slotModel = TeamCatalog.nonEmpty(slot.model)
        let baseModel = runtimeOverridden ? nil : rawBaseModel
        let modelOverridden = slotModel != nil
        let effectiveModel = slotModel ?? baseModel

        let slotEffort = TeamCatalog.nonEmpty(slot.effort)
        let baseEffort = runtimeOverridden ? nil : rawBaseEffort
        let effortOverridden = slotEffort != nil
        let effectiveEffort = slotEffort ?? baseEffort

        let slotSpeed = TeamCatalog.nonEmpty(slot.speed)
        let baseSpeed = runtimeOverridden ? nil : rawBaseSpeed
        let speedOverridden = slotSpeed != nil
        let effectiveSpeed = slotSpeed ?? baseSpeed

        let runtimeValue = effectiveRuntimeKey.isEmpty ? AppLocale.string("Default") : TeamCatalog.runtimeLabel(effectiveRuntimeKey, in: catalog)
        let modelValue = TeamCatalog.modelLabel(effectiveModel, runtime: effectiveRuntimeKey, in: catalog) ?? AppLocale.string("Default")
        let effortValue = TeamCatalog.effortDetailLabel(effectiveEffort, runtime: effectiveRuntimeKey, in: catalog) ?? AppLocale.string("Default")

        let speedField: Field?
        if let formattedSpeed = TeamCatalog.speedDetailLabel(effectiveSpeed) {
            speedField = Field(value: formattedSpeed, isOverridden: speedOverridden)
        } else if TeamCatalog.runtimeSupportsSpeed(effectiveRuntimeKey, in: catalog) {
            speedField = Field(value: AppLocale.string("Default"), isOverridden: false)
        } else {
            speedField = nil
        }

        let permissionModeField: Field?
        if runtimeOverridden {
            permissionModeField = Field(value: AppLocale.string("Runtime default"), isOverridden: false)
        } else if let baseRole, let label = TeamCatalog.permissionModeLabel(baseRole.permissionMode) {
            permissionModeField = Field(value: label, isOverridden: false)
        } else {
            permissionModeField = nil
        }

        return EffectiveSlotConfiguration(
            runtimeKey: effectiveRuntimeKey,
            runtime: Runtime(key: effectiveRuntimeKey),
            runtimeField: Field(value: runtimeValue, isOverridden: runtimeOverridden),
            modelField: Field(value: modelValue, isOverridden: modelOverridden),
            effortField: Field(value: effortValue, isOverridden: effortOverridden),
            speedField: speedField,
            permissionModeField: permissionModeField,
            hasAnyOverride: runtimeOverridden || modelOverridden || effortOverridden || speedOverridden
        )
    }
}
