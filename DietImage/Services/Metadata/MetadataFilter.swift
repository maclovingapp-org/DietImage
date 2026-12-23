import Foundation
import ImageIO

/// Produces policy-filtered metadata for ImageIO writers.
public enum MetadataFilter {
    /// A mutable copy of the image's metadata with every tag in a removed
    /// category deleted. Orientation is dropped only when `dropOrientation`.
    public static func filteredMetadata(from source: CGImageSource, index: Int = 0, policy: MetadataPolicy,
                                        dropOrientation: Bool = false) -> CGImageMetadata? {
        guard let original = CGImageSourceCopyMetadataAtIndex(source, index, nil),
              let mutable = CGImageMetadataCreateMutableCopy(original) else { return nil }
        guard let tags = CGImageMetadataCopyTags(original) as? [CGImageMetadataTag] else { return mutable }
        for tag in tags {
            guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?,
                  let name = CGImageMetadataTagCopyName(tag) as String? else { continue }
            let remove: Bool
            switch MetadataClassifier.classify(prefix: prefix, name: name) {
            case .category(let category): remove = policy.removes(category)
            case .orientation: remove = dropOrientation
            case .color, .structural: remove = false
            }
            if remove {
                CGImageMetadataRemoveTagWithPath(mutable, nil, "\(prefix):\(name)" as CFString)
            }
        }
        return mutable
    }

    /// Property overrides for `CGImageDestinationAddImageFromSource`, where a
    /// kCFNull value removes a property.
    public static func propertyOverrides(for policy: MetadataPolicy, sourceProperties: [CFString: Any],
                                         dropOrientation: Bool) -> [CFString: Any] {
        var overrides: [CFString: Any] = [:]
        if policy.removes(.location) {
            overrides[kCGImagePropertyGPSDictionary] = kCFNull
            overrides[kCGImageMetadataShouldExcludeGPS] = true
        }
        if policy.removes(.cameraDetails) {
            overrides[kCGImagePropertyExifAuxDictionary] = kCFNull
            overrides[kCGImagePropertyMakerAppleDictionary] = kCFNull
            if let exif = sourceProperties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                var filtered: [CFString: Any] = [:]
                for key in exif.keys {
                    if [kCGImagePropertyExifColorSpace, kCGImagePropertyExifPixelXDimension,
                        kCGImagePropertyExifPixelYDimension].contains(key) { continue }
                    if key == kCGImagePropertyExifUserComment, policy.keeps(.commentsAndHistory) { continue }
                    filtered[key] = kCFNull
                }
                overrides[kCGImagePropertyExifDictionary] = filtered
            }
        }
        var tiff: [CFString: Any] = [:]
        if policy.removes(.cameraDetails) {
            tiff[kCGImagePropertyTIFFMake] = kCFNull
            tiff[kCGImagePropertyTIFFModel] = kCFNull
            tiff[kCGImagePropertyTIFFDateTime] = kCFNull
        }
        if policy.removes(.copyrightAndAuthorship) {
            tiff[kCGImagePropertyTIFFCopyright] = kCFNull
            tiff[kCGImagePropertyTIFFArtist] = kCFNull
        }
        if policy.removes(.commentsAndHistory) {
            tiff[kCGImagePropertyTIFFSoftware] = kCFNull
            tiff[kCGImagePropertyTIFFImageDescription] = kCFNull
            tiff[kCGImagePropertyTIFFHostComputer] = kCFNull
        }
        if dropOrientation { tiff[kCGImagePropertyTIFFOrientation] = kCFNull }
        if !tiff.isEmpty { overrides[kCGImagePropertyTIFFDictionary] = tiff }
        if policy.removes(.commentsAndHistory) || policy.removes(.copyrightAndAuthorship) || policy.removes(.location) {
            if policy.removes(.commentsAndHistory) && policy.removes(.copyrightAndAuthorship) && policy.removes(.location) {
                overrides[kCGImagePropertyIPTCDictionary] = kCFNull
            }
        }
        if dropOrientation { overrides[kCGImagePropertyOrientation] = 1 }
        return overrides
    }

    /// Categories (and orientation) present in a file on disk, combining
    /// ImageIO properties, XMP and format-specific parsing.
    public static func presentCategories(at url: URL, format: ImageFormat) -> Set<MetadataCategory> {
        guard format.isRaster else { return [] }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return [] }
        var result = Set<MetadataCategory>()
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            result.formUnion(MetadataClassifier.categories(inProperties: properties))
        }
        if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
            result.formUnion(MetadataClassifier.categories(in: metadata).0)
        }
        if let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            switch format {
            case .jpeg:
                if let segments = try? JPEGSegments(data: data) {
                    if !segments.segments(of: .comment).isEmpty { result.insert(.commentsAndHistory) }
                    for exif in segments.segments(of: .exif) {
                        if let summary = ExifSummary(app1Payload: exif.payload), summary.hasThumbnail {
                            result.insert(.embeddedThumbnails)
                        }
                    }
                }
            case .png:
                if let chunks = try? PNGChunks(data: data) { result.formUnion(chunks.presentCategories) }
            case .webp:
                if let container = try? WebPContainer(data: data) {
                    if container.hasEXIF { result.insert(.cameraDetails) }
                    if container.hasXMP { result.insert(.commentsAndHistory) }
                }
            default:
                break
            }
        }
        return result
    }
}

/// Minimal RIFF/WebP container reader for analysis.
public struct WebPContainer: Sendable {
    public var chunkTypes: [String]
    public var isLossless: Bool
    public var isAnimated: Bool
    public var hasAlpha: Bool
    public var hasICC: Bool
    public var hasEXIF: Bool
    public var hasXMP: Bool
    public var frameCount: Int

    public enum ParseError: Error, Sendable { case notWebP, truncated }

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 20, Array(bytes[0..<4]) == Array("RIFF".utf8), Array(bytes[8..<12]) == Array("WEBP".utf8)
        else { throw ParseError.notWebP }
        var types: [String] = []
        var index = 12
        var lossless = false
        var animated = false
        var alpha = false
        var frames = 0
        var flags: UInt8 = 0
        while index + 8 <= bytes.count {
            let type = String(decoding: bytes[index..<index + 4], as: UTF8.self)
            let size = Int(bytes[index + 4]) | Int(bytes[index + 5]) << 8 | Int(bytes[index + 6]) << 16 | Int(bytes[index + 7]) << 24
            guard size >= 0, index + 8 + size <= bytes.count else { throw ParseError.truncated }
            types.append(type)
            switch type {
            case "VP8L":
                lossless = true
                if size >= 5 { alpha = alpha || (bytes[index + 8 + 4] & 0x10) != 0 }
            case "VP8X":
                if size >= 1 { flags = bytes[index + 8] }
            case "ANMF":
                frames += 1
                // Nested frame chunk: detect lossless payloads.
                if size >= 24 {
                    let inner = String(decoding: bytes[(index + 8 + 16)..<(index + 8 + 20)], as: UTF8.self)
                    if inner == "VP8L" { lossless = true }
                }
            case "ALPH":
                alpha = true
            default:
                break
            }
            index += 8 + size + (size & 1)
        }
        if flags & 0x02 != 0 { animated = true }
        if flags & 0x10 != 0 { alpha = true }
        self.chunkTypes = types
        self.isLossless = lossless && !types.contains("VP8 ")
        self.isAnimated = animated || frames > 1
        self.hasAlpha = alpha
        self.hasICC = types.contains("ICCP")
        self.hasEXIF = types.contains("EXIF")
        self.hasXMP = types.contains("XMP ")
        self.frameCount = max(1, frames)
    }
}
