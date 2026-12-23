import Foundation
import UniformTypeIdentifiers

/// Image container formats Diet Image understands. Detection is always based on
/// file content (see `FormatSniffer`), never on the file extension alone.
public enum ImageFormat: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case jpeg
    case png
    case gif
    case svg
    case webp
    case avif
    case heic
    case tiff
    case jxl

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .gif: "GIF"
        case .svg: "SVG"
        case .webp: "WebP"
        case .avif: "AVIF"
        case .heic: "HEIC"
        case .tiff: "TIFF"
        case .jxl: "JPEG XL"
        }
    }

    /// Extension used when Diet Image has to create a new file name.
    public var preferredExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .gif: "gif"
        case .svg: "svg"
        case .webp: "webp"
        case .avif: "avif"
        case .heic: "heic"
        case .tiff: "tiff"
        case .jxl: "jxl"
        }
    }

    public var knownExtensions: Set<String> {
        switch self {
        case .jpeg: ["jpg", "jpeg", "jpe", "jfif"]
        case .png: ["png", "apng"]
        case .gif: ["gif"]
        case .svg: ["svg"]
        case .webp: ["webp"]
        case .avif: ["avif"]
        case .heic: ["heic", "heif", "hif"]
        case .tiff: ["tif", "tiff"]
        case .jxl: ["jxl"]
        }
    }

    public var utType: UTType {
        switch self {
        case .jpeg: .jpeg
        case .png: .png
        case .gif: .gif
        case .svg: .svg
        case .webp: .webP
        case .avif: UTType("public.avif") ?? .image
        case .heic: .heic
        case .tiff: .tiff
        case .jxl: UTType("public.jpeg-xl") ?? .image
        }
    }

    /// Uniform type identifier string passed to ImageIO.
    public var imageIOType: String {
        switch self {
        case .jpeg: "public.jpeg"
        case .png: "public.png"
        case .gif: "com.compuserve.gif"
        case .svg: "public.svg-image"
        case .webp: "org.webmproject.webp"
        case .avif: "public.avif"
        case .heic: "public.heic"
        case .tiff: "public.tiff"
        case .jxl: "public.jpeg-xl"
        }
    }

    public var isRaster: Bool { self != .svg }

    /// The formats a user sees listed as supported in the empty state and docs.
    public static var supportedSummary: String {
        allCases.map(\.displayName).joined(separator: ", ")
    }

    /// Extensions used to pre-filter directory scans before content sniffing.
    public static let scanExtensions: Set<String> = {
        var result = Set<String>()
        for format in ImageFormat.allCases { result.formUnion(format.knownExtensions) }
        return result
    }()

    public static func guess(fromExtension ext: String) -> ImageFormat? {
        byExtension[ext.lowercased()]
    }

    /// Built once; `guess` runs for every queued item and table row.
    private static let byExtension: [String: ImageFormat] = {
        var result: [String: ImageFormat] = [:]
        for format in allCases {
            for ext in format.knownExtensions where result[ext] == nil { result[ext] = format }
        }
        return result
    }()
}
