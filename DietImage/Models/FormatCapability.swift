import Foundation

/// How well a capability is supported for a format. The same values drive the
/// in-app capability labels and `Docs/FormatCapabilities.md` (a unit test keeps
/// the two in agreement).
public enum CapabilitySupport: Sendable, Hashable {
    case yes
    case limited(String)
    case no(String)
    case notApplicable

    public var symbol: String {
        switch self {
        case .yes: "Yes"
        case .limited: "Limited"
        case .no: "No"
        case .notApplicable: "n/a"
        }
    }

    public var note: String? {
        switch self {
        case .limited(let note), .no(let note): note
        case .yes, .notApplicable: nil
        }
    }

    public var isAvailable: Bool {
        switch self {
        case .yes, .limited: true
        case .no, .notApplicable: false
        }
    }
}

public struct FormatCapability: Sendable, Identifiable {
    public let format: ImageFormat
    public let losslessOptimization: CapabilitySupport
    public let lossyOptimization: CapabilitySupport
    public let preservesAnimation: CapabilitySupport
    public let preservesAlpha: CapabilitySupport
    public let preservesWideGamut: CapabilitySupport
    public let stripsSelectedMetadata: CapabilitySupport
    public let conversionTargets: [ImageFormat]
    public let safeInPlaceReplacement: CapabilitySupport
    public let engines: [String]

    public var id: ImageFormat { format }

    public var canConvert: CapabilitySupport {
        conversionTargets.isEmpty ? .no("Output stays in the original format.") : .yes
    }

    public static func capability(for format: ImageFormat) -> FormatCapability {
        all.first { $0.format == format }!
    }

    public static let all: [FormatCapability] = [
        FormatCapability(
            format: .jpeg,
            losslessOptimization: .yes,
            lossyOptimization: .yes,
            preservesAnimation: .notApplicable,
            preservesAlpha: .notApplicable,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .yes,
            conversionTargets: [.webp, .avif, .heic, .png, .jxl],
            safeInPlaceReplacement: .yes,
            engines: ["MozJPEG jpegtran", "MozJPEG cjpeg", "ImageIO metadata writer"]
        ),
        FormatCapability(
            format: .png,
            losslessOptimization: .yes,
            lossyOptimization: .yes,
            preservesAnimation: .limited("Animated PNG keeps every frame; only ancillary metadata chunks are removed."),
            preservesAlpha: .yes,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .yes,
            conversionTargets: [.webp, .avif, .heic, .jpeg, .jxl],
            safeInPlaceReplacement: .yes,
            engines: ["Diet Image PNG (lodepng + zlib/Zopfli)", "Diet Image palette quantizer"]
        ),
        FormatCapability(
            format: .gif,
            losslessOptimization: .yes,
            lossyOptimization: .yes,
            preservesAnimation: .yes,
            preservesAlpha: .limited("GIF transparency is 1-bit and is kept exactly."),
            preservesWideGamut: .notApplicable,
            stripsSelectedMetadata: .limited("Comments and application extensions (XMP) are removed as a group."),
            conversionTargets: [.png, .webp, .jxl, .jpeg],
            safeInPlaceReplacement: .yes,
            engines: ["Diet Image GIF"]
        ),
        FormatCapability(
            format: .svg,
            losslessOptimization: .yes,
            lossyOptimization: .limited("Coordinate precision reduction; rendered output is compared before acceptance."),
            preservesAnimation: .limited("SMIL and CSS animation markup is kept unchanged."),
            preservesAlpha: .yes,
            preservesWideGamut: .limited("Color values are kept as written; ICC profiles referenced by SVG are not changed."),
            stripsSelectedMetadata: .yes,
            conversionTargets: [],
            safeInPlaceReplacement: .yes,
            engines: ["Diet Image SVG minifier"]
        ),
        FormatCapability(
            format: .webp,
            losslessOptimization: .yes,
            lossyOptimization: .limited("Still images only; animated WebP is never re-encoded."),
            preservesAnimation: .yes,
            preservesAlpha: .yes,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .limited("EXIF and XMP chunks are kept or removed as whole chunks."),
            conversionTargets: [.jpeg, .png, .jxl],
            safeInPlaceReplacement: .yes,
            engines: ["libwebp", "libwebp mux"]
        ),
        FormatCapability(
            format: .avif,
            losslessOptimization: .no("No lossless AVIF recompressor is bundled."),
            lossyOptimization: .limited("Still images via ImageIO re-encoding; image sequences are skipped."),
            preservesAnimation: .no("Animated AVIF sequences are skipped."),
            preservesAlpha: .yes,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .limited("Only while re-encoding lossily."),
            conversionTargets: [.jpeg, .png, .webp, .jxl],
            safeInPlaceReplacement: .yes,
            engines: ["ImageIO AVIF encoder"]
        ),
        FormatCapability(
            format: .heic,
            losslessOptimization: .no("No lossless HEIC recompressor exists in public macOS APIs."),
            lossyOptimization: .limited("Still images via ImageIO re-encoding; HDR gain maps and depth data are carried over when present."),
            preservesAnimation: .no("HEIC image sequences are skipped."),
            preservesAlpha: .yes,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .limited("Only while re-encoding lossily."),
            conversionTargets: [.jpeg, .png, .webp, .jxl],
            safeInPlaceReplacement: .yes,
            engines: ["ImageIO HEIF encoder"]
        ),
        FormatCapability(
            format: .tiff,
            losslessOptimization: .yes,
            lossyOptimization: .no("Diet Image does not apply lossy TIFF compression."),
            preservesAnimation: .limited("Multi-page TIFF keeps every page."),
            preservesAlpha: .yes,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .yes,
            conversionTargets: [.png, .webp, .avif, .heic, .jpeg, .jxl],
            safeInPlaceReplacement: .yes,
            engines: ["ImageIO TIFF (LZW / Deflate / PackBits)"]
        ),
        FormatCapability(
            format: .jxl,
            losslessOptimization: .yes,
            lossyOptimization: .yes,
            preservesAnimation: .no("Animated JPEG XL is skipped."),
            preservesAlpha: .yes,
            preservesWideGamut: .yes,
            stripsSelectedMetadata: .limited("Exif and XMP boxes are kept or removed as a group; metadata inside JPEG reconstruction data is always kept so the original JPEG can be rebuilt."),
            conversionTargets: [.jpeg, .png, .webp],
            safeInPlaceReplacement: .yes,
            engines: ["dietimage-jxl (libjxl 0.13.0)"]
        ),
    ]

    /// Markdown table used by `Docs/FormatCapabilities.md`.
    public static func markdownTable() -> String {
        var lines = [
            "| Format | Lossless | Lossy | Animation | Alpha | Wide gamut | Selective metadata | Convert to | Safe replace |",
            "|---|---|---|---|---|---|---|---|---|",
        ]
        for capability in all {
            let convert = capability.conversionTargets.isEmpty
                ? "No"
                : capability.conversionTargets.map(\.displayName).joined(separator: ", ")
            lines.append(
                "| \(capability.format.displayName) | \(capability.losslessOptimization.symbol) | "
                    + "\(capability.lossyOptimization.symbol) | \(capability.preservesAnimation.symbol) | "
                    + "\(capability.preservesAlpha.symbol) | \(capability.preservesWideGamut.symbol) | "
                    + "\(capability.stripsSelectedMetadata.symbol) | \(convert) | "
                    + "\(capability.safeInPlaceReplacement.symbol) |"
            )
        }
        return lines.joined(separator: "\n")
    }
}
