import Foundation

/// Identifies an optimizer engine. Raw values are stable and used in settings,
/// cache keys and reports.
public enum EngineID: String, Codable, Sendable, CaseIterable, Hashable {
    case jpegtran = "mozjpeg-jpegtran"
    case cjpeg = "mozjpeg-cjpeg"
    case jpegMetadata = "imageio-jpeg-metadata"
    case pngLossless = "dietimage-png"
    case pngQuantize = "dietimage-png-quantize"
    case pngChunks = "png-chunk-filter"
    case gif = "dietimage-gif"
    case svg = "svg-minifier"
    case webp = "dietimage-webp"
    case imageIOReencode = "imageio-reencode"
    case tiff = "imageio-tiff"
    case jxl = "dietimage-jxl"

    public var displayName: String {
        switch self {
        case .jpegtran: "MozJPEG jpegtran"
        case .cjpeg: "MozJPEG cjpeg"
        case .jpegMetadata: "ImageIO metadata"
        case .pngLossless: "PNG optimizer"
        case .pngQuantize: "PNG quantizer"
        case .pngChunks: "PNG chunk filter"
        case .gif: "GIF optimizer"
        case .svg: "SVG minifier"
        case .webp: "libwebp"
        case .imageIOReencode: "ImageIO encoder"
        case .tiff: "ImageIO TIFF"
        case .jxl: "libjxl"
        }
    }

    public var formats: [ImageFormat] {
        switch self {
        case .jpegtran, .cjpeg, .jpegMetadata: [.jpeg]
        case .pngLossless, .pngQuantize, .pngChunks: [.png]
        case .gif: [.gif]
        case .svg: [.svg]
        case .webp: [.webp]
        case .imageIOReencode: [.heic, .avif]
        case .tiff: [.tiff]
        case .jxl: [.jxl]
        }
    }

    public var explanation: String {
        switch self {
        case .jpegtran: "Rewrites JPEG entropy coding (Huffman tables, progressive scans) without touching pixels."
        case .cjpeg: "Re-encodes JPEG pixels with trellis quantization. Lossy; only used when lossy mode is on."
        case .jpegMetadata: "Removes selected JPEG metadata categories without recompressing the image."
        case .pngLossless: "Reduces color type and bit depth, tries filter strategies, and recompresses with zlib or Zopfli."
        case .pngQuantize: "Converts to an optimized palette of up to 256 colors. Lossy; only used when lossy mode is on."
        case .pngChunks: "Removes metadata chunks from animated PNG without touching frames."
        case .gif: "Shrinks color tables, re-encodes LZW data and crops unchanged animation regions."
        case .svg: "Removes editor data, comments and redundant markup; optionally rounds coordinates."
        case .webp: "Removes WebP metadata chunks and recompresses still images with libwebp."
        case .imageIOReencode: "Re-encodes HEIC and AVIF with Apple's encoders. Lossy."
        case .tiff: "Recompresses TIFF pages with lossless LZW, Deflate or PackBits."
        case .jxl: "Recompresses JPEG XL and converts JPEG to JPEG XL losslessly (the original JPEG can be rebuilt byte for byte)."
        }
    }

    /// Engines implemented as bundled executables (validated at startup).
    public var executableName: String? {
        switch self {
        case .jpegtran: "mozjpeg-jpegtran"
        case .cjpeg: "mozjpeg-cjpeg"
        case .pngLossless, .pngQuantize: "dietimage-png"
        case .gif: "dietimage-gif"
        case .webp: "dietimage-webp"
        case .jxl: "dietimage-jxl"
        case .jpegMetadata, .pngChunks, .svg, .imageIOReencode, .tiff: nil
        }
    }

    public var isLossyOnly: Bool {
        switch self {
        case .cjpeg, .pngQuantize, .imageIOReencode: true
        default: false
        }
    }
}

/// Stage of an item that is actively being worked on.
public enum ProcessingStage: Sendable, Hashable, Codable {
    case analyzing
    case optimizing(engine: EngineID, step: Int, of: Int)
    case validating
    case writing

    public var title: String {
        switch self {
        case .analyzing: "Analyzing"
        case .optimizing(let engine, _, _): engine.displayName
        case .validating: "Validating"
        case .writing: "Writing"
        }
    }
}

/// Why an item was skipped without an error.
public enum SkipReason: Sendable, Hashable, Codable {
    case unsupportedFormat(String)
    case noLosslessOptimizer(ImageFormat)
    case animatedNotSupported(ImageFormat)
    case secondaryImagesPresent
    case externalReferences
    case collision(String)
    case conversionNotAllowedInReplaceMode
    case targetSizeUnsupported(ImageFormat)
    case notAFile
    case duplicate
    case reverted

    public var message: String {
        switch self {
        case .unsupportedFormat(let detail): "Not a supported image (\(detail))."
        case .noLosslessOptimizer(let format):
            "\(format.displayName) has no lossless optimizer. Choose Balanced or Smallest to recompress it."
        case .animatedNotSupported(let format): "Animated \(format.displayName) can't be optimized without losing frames."
        case .secondaryImagesPresent:
            "Contains an HDR gain map or additional embedded images that would be lost. "
                + "Allow removing secondary images in Metadata & Privacy settings to optimize it anyway."
        case .externalReferences:
            "References external files or URLs, so its rendering can't be verified safely."
        case .collision(let name): "An output named “\(name)” already exists."
        case .conversionNotAllowedInReplaceMode:
            "Format conversion only works with Save Beside or Export, so originals keep their format."
        case .targetSizeUnsupported(let format):
            "\(format.displayName) can't be fitted to a file size. Choose JPEG, PNG, WebP or JPEG XL as the output format."
        case .notAFile: "Not a regular file."
        case .duplicate: "Already in the queue."
        case .reverted: "Reverted to the original."
        }
    }
}

/// A non-fatal problem attached to a result.
public struct ItemWarning: Sendable, Hashable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable, Hashable {
        case metadataNotPreserved
        case attributesNotPreserved
        case repeatedLossyCompression
        case orientationKept
        case colorProfileKept
        case recoveryUnavailable
        case trashCopyFailed
        case hardlinkBroken
        case other
    }

    public var id: String { kind.rawValue + message }
    public var kind: Kind
    public var message: String
    public var recovery: String?

    public init(kind: Kind, message: String, recovery: String? = nil) {
        self.kind = kind
        self.message = message
        self.recovery = recovery
    }
}

/// A failure with user-facing explanation and recovery hint. Paths are redacted
/// before failures are logged or exported.
public struct ItemFailure: Error, Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable, Hashable {
        case accessDenied
        case fileMissing
        case readOnly
        case locked
        case corrupt
        case engineUnavailable
        case engineFailed
        case validationFailed
        case writeFailed
        case timedOut
        case outOfSpace
        case internalError
    }

    public var kind: Kind
    public var message: String
    public var recovery: String?

    public init(kind: Kind, message: String, recovery: String? = nil) {
        self.kind = kind
        self.message = message
        self.recovery = recovery
    }

    public var localizedDescription: String { message }
}

/// Explicit per-item state. Terminal states carry their evidence so impossible
/// combinations (e.g. "running and failed") cannot be represented.
public enum ItemState: Sendable, Hashable {
    case waiting
    case processing(ProcessingStage)
    case completed(OptimizationResult)
    case alreadyOptimal(OptimizationResult)
    case skipped(SkipReason)
    case cancelled
    case warning(OptimizationResult)
    case failed(ItemFailure)

    public var kind: StateKind {
        switch self {
        case .waiting: .waiting
        case .processing(.analyzing): .analyzing
        case .processing(.optimizing), .processing(.validating): .optimizing
        case .processing(.writing): .writing
        case .completed: .completed
        case .alreadyOptimal: .alreadyOptimal
        case .skipped: .skipped
        case .cancelled: .cancelled
        case .warning: .warning
        case .failed: .failed
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .waiting, .processing: false
        default: true
        }
    }

    public var isProcessing: Bool {
        if case .processing = self { return true }
        return false
    }

    public var result: OptimizationResult? {
        switch self {
        case .completed(let result), .alreadyOptimal(let result), .warning(let result): result
        default: nil
        }
    }

    /// Items whose last run succeeded (used by "Optimize Successful Items Again").
    public var succeeded: Bool {
        switch self {
        case .completed, .alreadyOptimal, .warning: true
        default: false
        }
    }

    public var canRetry: Bool {
        switch self {
        case .failed, .cancelled, .skipped: true
        default: false
        }
    }
}

/// Flattened state used for filtering, sorting, accessibility and reports.
public enum StateKind: String, Sendable, Codable, CaseIterable, Hashable {
    case waiting
    case analyzing
    case optimizing
    case writing
    case completed
    case alreadyOptimal
    case skipped
    case cancelled
    case warning
    case failed

    public var title: String {
        switch self {
        case .waiting: "Waiting"
        case .analyzing: "Analyzing"
        case .optimizing: "Optimizing"
        case .writing: "Writing"
        case .completed: "Completed"
        case .alreadyOptimal: "Already optimal"
        case .skipped: "Skipped"
        case .cancelled: "Cancelled"
        case .warning: "Completed with warning"
        case .failed: "Failed"
        }
    }

    public var symbolName: String {
        switch self {
        case .waiting: "clock"
        case .analyzing: "magnifyingglass"
        case .optimizing: "gearshape.2"
        case .writing: "square.and.arrow.down"
        case .completed: "checkmark.circle.fill"
        case .alreadyOptimal: "checkmark.seal"
        case .skipped: "arrow.uturn.forward.circle"
        case .cancelled: "xmark.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    public var isActive: Bool { self == .analyzing || self == .optimizing || self == .writing }

    /// Sort rank so "status" sorting groups sensibly.
    public var sortRank: Int {
        switch self {
        case .failed: 0
        case .warning: 1
        case .optimizing, .writing, .analyzing: 2
        case .waiting: 3
        case .cancelled: 4
        case .skipped: 5
        case .completed: 6
        case .alreadyOptimal: 7
        }
    }
}
