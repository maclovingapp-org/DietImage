import Foundation

/// What Diet Image learned about an image before optimizing it. Produced from
/// ImageIO properties and container parsing — never from full decodes.
public struct ImageAnalysis: Sendable, Hashable, Codable {
    public var format: ImageFormat
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var frameCount: Int
    public var hasAlpha: Bool
    public var bitsPerComponent: Int
    public var colorModel: String
    public var colorProfileName: String?
    public var hasEmbeddedProfile: Bool
    public var orientation: Int
    public var isProgressiveOrInterlaced: Bool
    public var isLosslessEncoding: Bool?
    public var loopCount: Int?
    public var totalDuration: Double?
    public var hasSecondaryImages: Bool
    public var auxiliaryDataTypes: [String]
    public var presentMetadata: Set<MetadataCategory>
    public var hasOrientationTag: Bool
    public var hasExternalReferences: Bool
    public var fileSize: Int64

    public init(format: ImageFormat, pixelWidth: Int = 0, pixelHeight: Int = 0, frameCount: Int = 1,
                hasAlpha: Bool = false, bitsPerComponent: Int = 8, colorModel: String = "RGB",
                colorProfileName: String? = nil, hasEmbeddedProfile: Bool = false, orientation: Int = 1,
                isProgressiveOrInterlaced: Bool = false, isLosslessEncoding: Bool? = nil, loopCount: Int? = nil,
                totalDuration: Double? = nil, hasSecondaryImages: Bool = false, auxiliaryDataTypes: [String] = [],
                presentMetadata: Set<MetadataCategory> = [], hasOrientationTag: Bool = false,
                hasExternalReferences: Bool = false, fileSize: Int64 = 0) {
        self.format = format
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.frameCount = frameCount
        self.hasAlpha = hasAlpha
        self.bitsPerComponent = bitsPerComponent
        self.colorModel = colorModel
        self.colorProfileName = colorProfileName
        self.hasEmbeddedProfile = hasEmbeddedProfile
        self.orientation = orientation
        self.isProgressiveOrInterlaced = isProgressiveOrInterlaced
        self.isLosslessEncoding = isLosslessEncoding
        self.loopCount = loopCount
        self.totalDuration = totalDuration
        self.hasSecondaryImages = hasSecondaryImages
        self.auxiliaryDataTypes = auxiliaryDataTypes
        self.presentMetadata = presentMetadata
        self.hasOrientationTag = hasOrientationTag
        self.hasExternalReferences = hasExternalReferences
        self.fileSize = fileSize
    }

    public var isAnimated: Bool { frameCount > 1 && (format == .gif || format == .png || format == .webp || format == .avif || format == .heic) }
    public var pixelCount: Int {
        let (count, overflow) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        return overflow ? .max : count
    }
    public var dimensionsDescription: String { pixelWidth > 0 ? "\(pixelWidth) × \(pixelHeight)" : "–" }
}

/// Outcome of one candidate attempt, shown in the inspector's engine report.
public struct CandidateReport: Sendable, Hashable, Codable, Identifiable {
    public enum Verdict: String, Sendable, Hashable, Codable {
        case selected
        case larger
        case invalid
        case qualityTooLow
        case failed
        case notSmallest
        case lowerQuality
        case cancelled
    }

    public var id: String { label }
    public var engine: EngineID
    public var label: String
    public var byteCount: Int64?
    public var duration: TimeInterval
    public var verdict: Verdict
    public var detail: String?
    public var similarity: Double?
    public var lossy: Bool

    public init(engine: EngineID, label: String, byteCount: Int64?, duration: TimeInterval, verdict: Verdict,
                detail: String? = nil, similarity: Double? = nil, lossy: Bool) {
        self.engine = engine
        self.label = label
        self.byteCount = byteCount
        self.duration = duration
        self.verdict = verdict
        self.detail = detail
        self.similarity = similarity
        self.lossy = lossy
    }

    public var verdictDescription: String {
        switch verdict {
        case .selected: "Selected"
        case .larger: "Not smaller than the original"
        case .invalid: "Rejected by validation"
        case .qualityTooLow: "Below the quality threshold"
        case .failed: "Engine failed"
        case .notSmallest: "Another candidate was smaller"
        case .lowerQuality: "Another format kept more quality at this size"
        case .cancelled: "Cancelled"
        }
    }
}

public struct MetadataReport: Sendable, Hashable, Codable {
    public var removed: [MetadataCategory]
    public var preserved: [MetadataCategory]
    public var colorProfile: String
    public var orientation: String
    public var notes: [String]

    public init(removed: [MetadataCategory] = [], preserved: [MetadataCategory] = [], colorProfile: String = "Unchanged",
                orientation: String = "Unchanged", notes: [String] = []) {
        self.removed = removed
        self.preserved = preserved
        self.colorProfile = colorProfile
        self.orientation = orientation
        self.notes = notes
    }
}

/// Final, filesystem-derived outcome for an item. Sizes are always read back
/// from disk after commit — never estimated.
public struct OptimizationResult: Sendable, Hashable, Codable {
    public var originalSize: Int64
    public var finalSize: Int64
    public var outputURL: URL
    public var outputFormat: ImageFormat
    public var analysis: ImageAnalysis
    public var wasLossy: Bool
    public var candidates: [CandidateReport]
    public var metadata: MetadataReport
    public var warnings: [ItemWarning]
    public var similarity: Double?
    public var recoveryRecordID: UUID?
    public var duration: TimeInterval
    public var outputMode: OutputMode
    public var committed: Bool

    public init(originalSize: Int64, finalSize: Int64, outputURL: URL, outputFormat: ImageFormat,
                analysis: ImageAnalysis, wasLossy: Bool, candidates: [CandidateReport], metadata: MetadataReport,
                warnings: [ItemWarning], similarity: Double?, recoveryRecordID: UUID?, duration: TimeInterval,
                outputMode: OutputMode, committed: Bool) {
        self.originalSize = originalSize
        self.finalSize = finalSize
        self.outputURL = outputURL
        self.outputFormat = outputFormat
        self.analysis = analysis
        self.wasLossy = wasLossy
        self.candidates = candidates
        self.metadata = metadata
        self.warnings = warnings
        self.similarity = similarity
        self.recoveryRecordID = recoveryRecordID
        self.duration = duration
        self.outputMode = outputMode
        self.committed = committed
    }

    public var bytesSaved: Int64 { committed ? max(0, originalSize - finalSize) : 0 }

    public var fractionSaved: Double {
        guard committed, originalSize > 0 else { return 0 }
        return Double(bytesSaved) / Double(originalSize)
    }

    public var selectedCandidate: CandidateReport? { candidates.first { $0.verdict == .selected } }
}
