import Foundation

extension Companion {
    struct UploadStartRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var name: String
        var size: UInt64
        var mediaType: String?
        var terminalSession: String?
    }
    struct UploadStartResult: Codable, Equatable, Sendable {
        var uploadId: String
        var chunkSize: UInt32
    }
    struct UploadChunkRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var uploadId: String
        var offset: UInt64
        var data: TerminalBytes
    }
    struct UploadCancelRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var uploadId: String
    }
    struct TerminalPasteUploadsRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var session: String
        var uploads: [String]
    }
    struct TerminalPasteUploadsResult: Codable, Equatable, Sendable {
        var count: UInt32
    }
    enum AttachmentVariant: String, Codable, Sendable { case thumbnail, original }
    struct AttachmentFetchRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var mission: String
        var eventId: String
        var index: UInt32
        var variant: AttachmentVariant
        var offset: UInt64
        var maxBytes: UInt32? = 65_536
    }
    struct AttachmentFetchResult: Codable, Equatable, Sendable {
        var totalBytes: UInt64
        var offset: UInt64
        var data: TerminalBytes
        var eof: Bool
        var mediaType: String?
    }
    enum AttachmentKind: String, WireFallback {
        case image, file, unknown
        static let fallback = Self.unknown
    }
    struct FeedAttachment: Codable, Equatable, Hashable, Sendable {
        var index: UInt32
        var kind: WireValue<AttachmentKind>
        var name: String?
        var bytes: UInt64?
        var mediaType: String?
        var width: UInt32?
        var height: UInt32?
        var missing: Bool?
    }
}

extension Set<String> {
    var canPastePhotos: Bool { isSuperset(of: ["upload", "terminalPasteUploads"]) }
    var canPostPhotos: Bool { isSuperset(of: ["post", "upload", "postAttachments"]) }
    var canReadPhotos: Bool { contains("postAttachments") }
}
