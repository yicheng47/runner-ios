import Foundation

extension Companion {
    struct Catalog: Codable, Equatable, Sendable {
        var roles: [CatalogRole]
        var runtimes: [CatalogRuntime]
        var accounts: [CatalogName]
        var activeAccount: String
        var crews: [CatalogCrew]
        var projects: [CatalogProject]
        var recentFolders: [String]
    }
    struct CatalogName: Codable, Equatable, Sendable { var id: String; var name: String }
    struct CatalogRole: Codable, Equatable, Sendable, Identifiable {
        var id: String; var name: String; var handle: String; var runtime: String
        @WireOptional var model: String?
        @WireOptional var effort: String?
        @WireOptional var speed: String?
    }
    struct CatalogRuntime: Codable, Equatable, Sendable, Identifiable {
        var id: String { name }
        var name: String; var label: String; var available: Bool; var nativeFork: Bool
        @WireOptional var defaultModel: String?
        @WireOptional var defaultEffort: String?
        var models: [CatalogOption]; var efforts: [CatalogOption]; var speeds: [String]
    }
    struct CatalogOption: Codable, Equatable, Sendable, Identifiable {
        var id: String { value }
        var value: String; var label: String
        @WireOptional var supportedEfforts: [String]?
    }
    struct CatalogCrew: Codable, Equatable, Sendable, Identifiable { var id: String; var name: String; var slots: [CatalogSlot] }
    struct CatalogSlot: Codable, Equatable, Sendable { var handle: String; var role: String; var lead: Bool }
    struct CatalogProject: Codable, Equatable, Sendable, Identifiable { var id: String; var name: String; var path: String }
    struct CrewDetail: Codable, Equatable, Hashable, Sendable, Identifiable {
        var id: String
        var name: String
        @WireOptional var conventions: String?
        var slots: [CrewSlotDetail]
    }
    struct CrewSlotDetail: Codable, Equatable, Hashable, Sendable, Identifiable {
        var id: String
        var handle: String
        var role: String
        var lead: Bool
        @WireOptional var runtime: String?
        @WireOptional var model: String?
        @WireOptional var effort: String?
        @WireOptional var speed: String?
    }
    struct RoleDetail: Codable, Equatable, Hashable, Sendable, Identifiable {
        var id: String
        var handle: String
        var name: String
        var runtime: String
        var command: String
        var args: [String]
        @WireOptional var workingDir: String?
        @WireOptional var systemPrompt: String?
        @WireOptional var model: String?
        @WireOptional var effort: String?
        @WireOptional var speed: String?
        @WireOptional var permissionMode: WireValue<RolePermissionMode>?
    }
}
