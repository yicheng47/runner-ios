import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PreparedPhoto: Sendable {
    static let maxCount = 8
    static let maxBytes = 10 * 1_048_576
    static let maxTotal = 32 * 1_048_576
    static let maxSide = 16_384
    static let maxPixels = 33_554_432

    let data: Data
    let mediaType: String
    let name: String
    let width: Int
    let height: Int
    let thumbnail: CGImage

    static func limit(width: Int, height: Int, bytes: Int) -> String? {
        if max(width, height) > maxSide { return AppLocale.string("Limit 16,384 pixels per side") }
        if height > 0, width > maxPixels / height { return AppLocale.string("Limit 33,554,432 pixels") }
        if bytes > maxBytes { return AppLocale.string("Limit 10 MiB") }
        return nil
    }

    var limit: String? { Self.limit(width: width, height: height, bytes: data.count) }

    static func size(_ bytes: Int) -> String {
        if bytes < 1024 { return AppLocale.string("\(bytes) bytes") }
        if bytes < 102_400 { return String(format: "%.1f KiB", Double(bytes) / 1024) }
        let rounded = String(format: "%.1f MiB", Double(bytes) / 1_048_576)
        if bytes > maxTotal || bytes > maxBytes && rounded == "10.0 MiB" {
            return AppLocale.string("\(bytes) bytes")
        }
        return rounded
    }

    static func thumbnail(_ source: CGImageSource, side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    static func prepare(_ data: Data, name: String, smaller: Bool = false) -> PreparedPhoto? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeID = CGImageSourceGetType(source) as String?,
              let type = UTType(typeID), [.png, .jpeg, .heic, .heif].contains(type),
              CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int, min(width, height) > 0,
              let thumb = thumbnail(source, side: 200),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let png = type == .png && !smaller
        let base = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
        let stem = base.isEmpty ? "Photo" : base
        let filename = stem + (png ? ".png" : ".jpg")
        let mediaType = png ? "image/png" : "image/jpeg"
        let (orientedWidth, orientedHeight) = (5...8).contains(orientation) ? (height, width) : (width, height)
        if !smaller, limit(width: orientedWidth, height: orientedHeight, bytes: 0) != nil {
            return Self(data: data, mediaType: type.preferredMIMEType ?? mediaType,
                        name: stem + "." + (type.preferredFilenameExtension ?? "jpg"),
                        width: orientedWidth, height: orientedHeight, thumbnail: thumb)
        }
        let longest = max(width, height)
        if smaller || orientation != 1 || (type != .jpeg && type != .png) {
            let side = smaller ? min(2560, max(1, longest * 3 / 4)) : longest
            guard let image = thumbnail(source, side: side) else { return nil }
            let output = NSMutableData()
            let target = png ? UTType.png : UTType.jpeg
            guard let destination = CGImageDestinationCreateWithData(output, target.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: smaller ? 0.82 : 0.94] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return Self(data: output as Data, mediaType: mediaType, name: filename, width: image.width, height: image.height, thumbnail: thumb)
        }
        return Self(data: data, mediaType: mediaType, name: filename, width: width, height: height, thumbnail: thumb)
    }
}
