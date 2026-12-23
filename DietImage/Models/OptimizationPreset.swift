import Foundation

/// How hard the engines work. Higher levels try more candidates and slower
/// compressors; they never change the lossless contract.
public enum EffortLevel: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case fast
    case normal
    case extra
    case maximum

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fast: "Fast"
        case .normal: "Normal"
        case .extra: "Extra"
        case .maximum: "Maximum"
        }
    }

    public var explanation: String {
        switch self {
        case .fast: "Quick passes with zlib-class compressors. Good for large batches."
        case .normal: "Several filter and scan strategies. Recommended."
        case .extra: "Adds Zopfli recompression for PNG. Noticeably slower."
        case .maximum: "Tries every strategy, and goes deeper only where it still makes files smaller. Slowest; large PNGs can take about half a minute."
        }
    }

    /// Argument understood by the Diet Image engines.
    public var engineArgument: String {
        switch self {
        case .fast: "fast"
        case .normal: "normal"
        case .extra: "extra"
        case .maximum: "max"
        }
    }
}

public enum ProgressiveJPEGMode: String, Codable, Sendable, CaseIterable, Hashable {
    case automatic
    case progressive
    case baseline

    public var title: String {
        switch self {
        case .automatic: "Automatic (smallest)"
        case .progressive: "Always progressive"
        case .baseline: "Always baseline"
        }
    }

    public var explanation: String {
        switch self {
        case .automatic: "Tries both and keeps the smaller file."
        case .progressive: "Loads gradually in browsers. Usually smaller above ~10 KB."
        case .baseline: "Most compatible with old hardware decoders and some embedded devices."
        }
    }
}

public enum ChromaSubsampling: String, Codable, Sendable, CaseIterable, Hashable {
    case automatic
    case full444
    case half420

    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .full444: "4:4:4 (sharp color edges)"
        case .half420: "4:2:0 (smaller)"
        }
    }

    public var explanation: String {
        "Chroma subsampling stores color at lower resolution than brightness. 4:2:0 is smaller and "
            + "invisible in photos; 4:4:4 keeps crisp colored text and UI edges. Automatic keeps the source's choice."
    }
}

public enum TIFFCompressionChoice: String, Codable, Sendable, CaseIterable, Hashable {
    case automatic
    case lzw
    case deflate
    case packBits

    public var title: String {
        switch self {
        case .automatic: "Automatic (smallest)"
        case .lzw: "LZW"
        case .deflate: "Deflate (ZIP)"
        case .packBits: "PackBits"
        }
    }
}

public struct JPEGSettings: Codable, Sendable, Hashable {
    /// MozJPEG quality 0–100 used only for lossy re-encoding.
    public var quality: Int
    public var progressive: ProgressiveJPEGMode
    public var chroma: ChromaSubsampling

    public init(quality: Int = 82, progressive: ProgressiveJPEGMode = .automatic, chroma: ChromaSubsampling = .automatic) {
        self.quality = quality
        self.progressive = progressive
        self.chroma = chroma
    }
}

public struct PNGSettings: Codable, Sendable, Hashable {
    /// Quantizer quality range (0–100). The quantizer aims for `qualityMax`
    /// and refuses to go below `qualityMin`.
    public var qualityMin: Int
    public var qualityMax: Int
    /// Error-diffusion strength 0–1.
    public var dithering: Double
    /// Lossless mode may rewrite the color of fully transparent pixels.
    public var cleanTransparentPixels: Bool
    /// Interlacing (Adam7) is removed by default because it makes files larger.
    public var keepInterlacing: Bool

    public init(qualityMin: Int = 75, qualityMax: Int = 90, dithering: Double = 0.5,
                cleanTransparentPixels: Bool = false, keepInterlacing: Bool = false) {
        self.qualityMin = qualityMin
        self.qualityMax = qualityMax
        self.dithering = dithering
        self.cleanTransparentPixels = cleanTransparentPixels
        self.keepInterlacing = keepInterlacing
    }
}

public struct GIFSettings: Codable, Sendable, Hashable {
    /// 0–100; 100 means lossless. Mapped onto the GIF engine's lossy strength.
    public var quality: Int
    public var keepInterlacing: Bool

    public init(quality: Int = 80, keepInterlacing: Bool = false) {
        self.quality = quality
        self.keepInterlacing = keepInterlacing
    }

    /// Engine `--lossy` value (0 = lossless, 100 = strongest).
    public var engineLossyLevel: Int { max(0, min(100, 100 - quality)) }
}

public struct WebPSettings: Codable, Sendable, Hashable {
    public var quality: Int
    public init(quality: Int = 80) { self.quality = quality }
}

public struct AVIFSettings: Codable, Sendable, Hashable {
    public var quality: Int
    public init(quality: Int = 70) { self.quality = quality }
}

public struct HEICSettings: Codable, Sendable, Hashable {
    public var quality: Int
    public init(quality: Int = 75) { self.quality = quality }
}

public struct SVGSettings: Codable, Sendable, Hashable {
    /// Significant decimal places kept when lossy precision reduction is allowed.
    public var precision: Int
    public var removeXMLDeclaration: Bool

    public init(precision: Int = 3, removeXMLDeclaration: Bool = true) {
        self.precision = precision
        self.removeXMLDeclaration = removeXMLDeclaration
    }
}

public struct JXLSettings: Codable, Sendable, Hashable {
    /// 1–100 on the same scale as the other formats (90 is visually lossless).
    public var quality: Int
    public init(quality: Int = 85) { self.quality = quality }

    /// libjxl's Butteraugli distance for this quality, using cjxl's mapping
    /// (quality 90 → distance 1.0, 75 → 2.35).
    public var distance: Double {
        let q = Double(max(1, min(100, quality)))
        if q >= 100 { return 0.05 }
        if q >= 30 { return max(0.05, 0.1 + (100 - q) * 0.09) }
        return min(25, 53.0 / 3000.0 * q * q - 23.0 / 20.0 * q + 25)
    }
}

public struct TIFFSettings: Codable, Sendable, Hashable {
    public var compression: TIFFCompressionChoice
    public init(compression: TIFFCompressionChoice = .automatic) { self.compression = compression }
}

/// Every knob that influences the bytes Diet Image produces. Cache keys are
/// derived from this value, so any new field automatically invalidates caches.
public struct OptimizationSettings: Codable, Sendable, Hashable {
    public var allowsLossy: Bool
    public var effort: EffortLevel
    public var jpeg: JPEGSettings
    public var png: PNGSettings
    public var gif: GIFSettings
    public var webp: WebPSettings
    public var avif: AVIFSettings
    public var heic: HEICSettings
    public var svg: SVGSettings
    public var tiff: TIFFSettings
    public var preserveAnimation: Bool
    public var preserveColorAppearance: Bool
    public var metadata: MetadataPolicy
    /// Minimum visual similarity (0–1, SSIM on luminance) a lossy candidate must reach.
    public var minimumSimilarity: Double
    /// Optional format conversion (never applied when replacing originals).
    public var conversionTarget: ImageFormat?
    /// Per-format engine switches keyed by `EngineID.rawValue`.
    public var disabledEngines: Set<String>
    /// When set, each image format uses its own compression level; the pipeline
    /// applies it with `resolved(for:)` once the file's format is known.
    public var perFormat: FormatCompression?
    /// JPEG XL quality. Optional so settings saved before JPEG XL support still decode.
    public var jxl: JXLSettings?
    /// Largest allowed output in bytes. When set, quality (and, only if needed,
    /// dimensions) are chosen to fit, keeping as much quality as possible.
    public var targetBytes: Int64?
    /// Compare the output formats for each image and keep the best one
    /// (smallest that passes, or the highest quality at the target size).
    public var automaticFormat: Bool?

    /// True when the output may be in a different format than the source.
    public var changesFormat: Bool { conversionTarget != nil || automaticFormat == true }

    /// JPEG XL quality with its default (for bindings and engines).
    public var jxlSettings: JXLSettings {
        get { jxl ?? JXLSettings() }
        set { jxl = newValue }
    }

    public init(
        allowsLossy: Bool,
        effort: EffortLevel = .normal,
        jpeg: JPEGSettings = JPEGSettings(),
        png: PNGSettings = PNGSettings(),
        gif: GIFSettings = GIFSettings(),
        webp: WebPSettings = WebPSettings(),
        avif: AVIFSettings = AVIFSettings(),
        heic: HEICSettings = HEICSettings(),
        svg: SVGSettings = SVGSettings(),
        tiff: TIFFSettings = TIFFSettings(),
        preserveAnimation: Bool = true,
        preserveColorAppearance: Bool = true,
        metadata: MetadataPolicy = .standard,
        minimumSimilarity: Double = 0.97,
        conversionTarget: ImageFormat? = nil,
        disabledEngines: Set<String> = [],
        perFormat: FormatCompression? = nil,
        jxl: JXLSettings? = nil,
        targetBytes: Int64? = nil,
        automaticFormat: Bool? = nil
    ) {
        self.allowsLossy = allowsLossy
        self.effort = effort
        self.jpeg = jpeg
        self.png = png
        self.gif = gif
        self.webp = webp
        self.avif = avif
        self.heic = heic
        self.svg = svg
        self.tiff = tiff
        self.preserveAnimation = preserveAnimation
        self.preserveColorAppearance = preserveColorAppearance
        self.metadata = metadata
        self.minimumSimilarity = minimumSimilarity
        self.conversionTarget = conversionTarget
        self.disabledEngines = disabledEngines
        self.perFormat = perFormat
        self.jxl = jxl
        self.targetBytes = targetBytes
        self.automaticFormat = automaticFormat
    }

    public func isEngineEnabled(_ engine: EngineID) -> Bool { !disabledEngines.contains(engine.rawValue) }
}

/// How much a format is compressed. Lossless, Balanced and Smallest use the
/// tested values of the built-in presets; Custom uses the quality values set in
/// Settings ▸ Quality.
public enum CompressionLevel: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case lossless
    case balanced
    case smallest
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lossless: "Lossless"
        case .balanced: "Balanced"
        case .smallest: "Smallest"
        case .custom: "Custom"
        }
    }

    /// Settings of the built-in preset for this level (nil for Custom).
    var builtInSettings: OptimizationSettings? {
        switch self {
        case .lossless: OptimizationPreset.lossless.settings
        case .balanced: OptimizationPreset.balanced.settings
        case .smallest: OptimizationPreset.smallest.settings
        case .custom: nil
        }
    }
}

/// A compression level for each format that has a choice. TIFF, BMP and other
/// formats without a lossy encoder are always optimized losslessly.
public struct FormatCompression: Codable, Sendable, Hashable {
    public var jpeg: CompressionLevel
    public var png: CompressionLevel
    public var gif: CompressionLevel
    public var webp: CompressionLevel
    public var heic: CompressionLevel
    public var avif: CompressionLevel
    public var svg: CompressionLevel
    /// Optional so levels saved before JPEG XL support still decode (Balanced).
    public var jxl: CompressionLevel?

    public init(all level: CompressionLevel = .balanced) {
        jpeg = level; png = level; gif = level; webp = level; heic = level; avif = level; svg = level; jxl = level
    }

    /// Formats that offer a level, in the order Settings lists them.
    public static let configurableFormats: [ImageFormat] = [.jpeg, .png, .gif, .webp, .heic, .avif, .jxl, .svg]

    public subscript(format: ImageFormat) -> CompressionLevel? {
        get {
            switch format {
            case .jpeg: jpeg
            case .png: png
            case .gif: gif
            case .webp: webp
            case .heic: heic
            case .avif: avif
            case .svg: svg
            case .jxl: jxl ?? .balanced
            default: nil
            }
        }
        set {
            guard let newValue else { return }
            switch format {
            case .jpeg: jpeg = newValue
            case .png: png = newValue
            case .gif: gif = newValue
            case .webp: webp = newValue
            case .heic: heic = newValue
            case .avif: avif = newValue
            case .svg: svg = newValue
            case .jxl: jxl = newValue
            default: break
            }
        }
    }

    /// The single level shared by every format, if there is one.
    public var uniformLevel: CompressionLevel? {
        let levels = Set(Self.configurableFormats.compactMap { self[$0] })
        return levels.count == 1 ? levels.first : nil
    }
}

extension OptimizationSettings {
    /// Settings for one file: applies that format's compression level. Only the
    /// lossy switch, similarity threshold and the file's own format section
    /// change; effort, metadata and engine switches are kept.
    public func resolved(for format: ImageFormat) -> OptimizationSettings {
        guard let perFormat else { return self }
        var result = self
        result.perFormat = nil
        guard let level = perFormat[format] else {
            // Formats without a lossy encoder (TIFF, BMP) stay lossless.
            result.allowsLossy = false
            result.minimumSimilarity = 1.0
            return result
        }
        guard let base = level.builtInSettings else {
            // Custom: this settings value already holds the Custom quality values.
            result.allowsLossy = true
            if result.minimumSimilarity >= 1 {
                result.minimumSimilarity = OptimizationPreset.customDefaults.settings.minimumSimilarity
            }
            return result
        }
        result.allowsLossy = base.allowsLossy
        result.minimumSimilarity = base.allowsLossy ? base.minimumSimilarity : 1.0
        switch format {
        case .jpeg: result.jpeg.quality = base.jpeg.quality; result.jpeg.chroma = base.jpeg.chroma
        case .png:
            result.png.qualityMin = base.png.qualityMin
            result.png.qualityMax = base.png.qualityMax
            result.png.dithering = base.png.dithering
        case .gif: result.gif.quality = base.gif.quality
        case .webp: result.webp = base.webp
        case .heic: result.heic = base.heic
        case .avif: result.avif = base.avif
        case .svg: result.svg.precision = base.svg.precision
        case .jxl: result.jxl = base.jxl
        default: break
        }
        return result
    }
}

public enum PresetKind: String, Codable, Sendable, CaseIterable, Hashable {
    case lossless
    case balanced
    case smallest
    case custom
}

/// A named bundle of optimization settings. Built-in presets have stable IDs;
/// saved custom presets use generated IDs. The metadata policy and effort level
/// are global settings applied on top of a preset by `PresetResolver`, so the
/// values stored here for those two fields are only defaults.
public struct OptimizationPreset: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var kind: PresetKind
    public var settings: OptimizationSettings

    public init(id: String, name: String, kind: PresetKind, settings: OptimizationSettings) {
        self.id = id
        self.name = name
        self.kind = kind
        self.settings = settings
    }

    /// True when any format may be compressed lossily.
    public var isLossy: Bool {
        if let perFormat = settings.perFormat {
            return FormatCompression.configurableFormats.contains { perFormat[$0] != .lossless }
        }
        return settings.allowsLossy
    }
    public var isBuiltIn: Bool { Self.builtIns.contains { $0.id == id } }

    public var symbolName: String {
        switch kind {
        case .lossless: "equal.square"
        case .balanced: "circle.lefthalf.filled"
        case .smallest: "arrow.down.right.and.arrow.up.left"
        case .custom: "slider.horizontal.3"
        }
    }

    public var tagline: String {
        switch kind {
        case .lossless: "Pixel-identical output. Metadata policy applies separately."
        case .balanced: "Visually conservative lossy compression with meaningful savings."
        case .smallest: "Strong lossy compression. Visible quality loss is possible."
        case .custom: "Format-specific settings you choose."
        }
    }

    public static let lossless = OptimizationPreset(
        id: "lossless", name: "Lossless", kind: .lossless,
        settings: OptimizationSettings(allowsLossy: false, minimumSimilarity: 1.0)
    )

    public static let balanced = OptimizationPreset(
        id: "balanced", name: "Balanced", kind: .balanced,
        settings: OptimizationSettings(
            allowsLossy: true,
            jpeg: JPEGSettings(quality: 85),
            png: PNGSettings(qualityMin: 80, qualityMax: 95, dithering: 0.5, cleanTransparentPixels: true),
            gif: GIFSettings(quality: 90),
            webp: WebPSettings(quality: 85),
            avif: AVIFSettings(quality: 85),
            heic: HEICSettings(quality: 80),
            svg: SVGSettings(precision: 4),
            minimumSimilarity: 0.98,
            jxl: JXLSettings(quality: 90)
        )
    )

    public static let smallest = OptimizationPreset(
        id: "smallest", name: "Smallest", kind: .smallest,
        settings: OptimizationSettings(
            allowsLossy: true,
            jpeg: JPEGSettings(quality: 72),
            png: PNGSettings(qualityMin: 60, qualityMax: 80, dithering: 0.75, cleanTransparentPixels: true),
            gif: GIFSettings(quality: 70),
            webp: WebPSettings(quality: 72),
            avif: AVIFSettings(quality: 60),
            heic: HEICSettings(quality: 65),
            svg: SVGSettings(precision: 2),
            minimumSimilarity: 0.95,
            jxl: JXLSettings(quality: 75)
        )
    )

    /// Starting point for Custom: the suggested per-format defaults.
    public static let customDefaults = OptimizationPreset(
        id: "custom", name: "Custom", kind: .custom,
        settings: OptimizationSettings(
            allowsLossy: false,
            jpeg: JPEGSettings(quality: 82),
            png: PNGSettings(qualityMin: 75, qualityMax: 90),
            gif: GIFSettings(quality: 80),
            minimumSimilarity: 0.96,
            jxl: JXLSettings(quality: 85)
        )
    )

    public static let builtIns: [OptimizationPreset] = [.lossless, .balanced, .smallest]
}
