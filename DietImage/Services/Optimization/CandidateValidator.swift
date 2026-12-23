import CoreGraphics
import Foundation
import ImageIO

/// Decides whether a candidate may replace (or sit beside) the original. The
/// validator decodes the candidate independently of the engine that produced it
/// and checks every invariant the preset promises.
public enum CandidateValidator {
    public enum Verdict: Sendable, Hashable {
        case accepted(similarity: Double?)
        case rejected(String)
        case qualityTooLow(Double)
    }

    public struct Expectations: Sendable {
        public var sourceURL: URL
        public var analysis: ImageAnalysis
        public var policy: MetadataPolicy
        public var minimumSimilarity: Double
        public var isConversion: Bool

        public init(sourceURL: URL, analysis: ImageAnalysis, policy: MetadataPolicy, minimumSimilarity: Double,
                    isConversion: Bool) {
            self.sourceURL = sourceURL
            self.analysis = analysis
            self.policy = policy
            self.minimumSimilarity = minimumSimilarity
            self.isConversion = isConversion
        }
    }

    /// Lossless raster tolerance (0–255 scale) when color spaces differ only in
    /// representation (e.g. gray vs. palette of the same values).
    public static let losslessTolerance = 1.0
    /// SVG thresholds: structural changes must render identically within
    /// anti-aliasing noise; lossy precision changes must keep SSIM high.
    public static let svgLosslessMaximumDifference = 2.0
    public static let svgLossyMeanDifference = 1.5

    /// - Parameter coefficientsVerified: the candidate's JPEG DCT coefficients and
    ///   quantization tables were verified bit-identical to the source, which is
    ///   the lossless contract for entropy-only JPEG rewrites. Pixel comparison
    ///   is then skipped because decoders legitimately differ in IDCT/upsampling
    ///   between baseline and progressive files with identical data.
    public static func validate(_ candidate: OptimizationCandidate, expectations: Expectations,
                                coefficientsVerified: Bool = false) -> Verdict {
        autoreleasepool {
            // 1. Content must be the promised format.
            guard case .format(let detected) = FormatSniffer.sniff(url: candidate.url), detected == candidate.outputFormat else {
                return .rejected("Output isn't a valid \(candidate.outputFormat.displayName) file.")
            }
            if candidate.outputFormat == .svg { return validateSVG(candidate, expectations: expectations) }
            return validateRaster(candidate, expectations: expectations, coefficientsVerified: coefficientsVerified)
        }
    }

    // MARK: Raster

    static func validateRaster(_ candidate: OptimizationCandidate, expectations: Expectations,
                               coefficientsVerified: Bool) -> Verdict {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(expectations.sourceURL as CFURL, options),
              let output = CGImageSourceCreateWithURL(candidate.url as CFURL, options) else {
            return .rejected("Couldn't open the output for verification.")
        }
        guard CGImageSourceGetStatus(output) == .statusComplete else { return .rejected("Output is incomplete.") }
        if candidate.outputFormat == .jpeg {
            guard let data = try? Data(contentsOf: candidate.url, options: .mappedIfSafe), (try? JPEGSegments(data: data)) != nil
            else { return .rejected("Output JPEG structure is damaged.") }
        }
        if candidate.outputFormat == .png {
            guard let data = try? Data(contentsOf: candidate.url, options: .mappedIfSafe),
                  (try? PNGChunks(data: data, verifyCRC: true)) != nil
            else { return .rejected("Output PNG structure is damaged.") }
        }

        let analysis = expectations.analysis
        let sourceCount = CGImageSourceGetCount(source)
        let outputCount = CGImageSourceGetCount(output)
        let animated = sourceCount > 1
        if animated {
            guard outputCount == sourceCount else {
                return .rejected("Frame count changed (\(sourceCount) → \(outputCount)).")
            }
            let sourceDelays = ImageInspector.frameDelays(source: source, format: analysis.format)
            let outputDelays = ImageInspector.frameDelays(source: output, format: candidate.outputFormat)
            guard zip(sourceDelays, outputDelays).allSatisfy({ abs($0 - $1) < 0.0015 }) else {
                return .rejected("Frame timing changed.")
            }
            let sourceLoop = ImageInspector.loopCount(source: source, format: analysis.format) ?? 1
            let outputLoop = ImageInspector.loopCount(source: output, format: candidate.outputFormat) ?? 1
            guard sourceLoop == outputLoop else { return .rejected("Looping behavior changed.") }
        }

        // Metadata promises.
        if let problem = metadataProblem(candidate, expectations: expectations, output: output) { return .rejected(problem) }

        // Pixel promises, frame by frame.
        let frames = animated ? sourceCount : 1
        var worstSimilarity: Double?
        for index in 0..<frames {
            let verdict: Verdict = autoreleasepool {
                let reference: CGImage? = if let scaled = candidate.scaledSize {
                    // Resized to fit a target size: compare with the original scaled the same way.
                    TargetSizeEngine.render(source, maxSide: max(scaled.width, scaled.height))
                } else {
                    decodeFrame(source, index: index, applyOrientation: candidate.orientationNormalized && !coefficientsVerified,
                                orientation: analysis.orientation)
                }
                guard let original = reference,
                      let optimized = CGImageSourceCreateImageAtIndex(output, index, options) else {
                    return .rejected("Couldn't decode frame \(index + 1).")
                }
                if coefficientsVerified { return .accepted(similarity: nil) }
                guard original.width == optimized.width, original.height == optimized.height else {
                    return .rejected("Dimensions changed (\(original.width)×\(original.height) → \(optimized.width)×\(optimized.height)).")
                }
                if candidate.isLossy || candidate.fitsTargetSize {
                    guard let similarity = PixelComparison.structuralSimilarity(original, optimized, maximumSide: 1024) else {
                        return .rejected("Couldn't measure visual similarity.")
                    }
                    // JPEG has no transparency; choosing it as the output flattens it.
                    if analysis.hasAlpha, candidate.outputFormat != .jpeg || !candidate.fitsTargetSize,
                       let alpha = PixelComparison.alphaDifference(original, optimized), alpha > 4 {
                        return .rejected("Transparency changed noticeably.")
                    }
                    // A requested file size takes priority over the similarity threshold.
                    if candidate.fitsTargetSize { return .accepted(similarity: similarity) }
                    if similarity < expectations.minimumSimilarity { return .qualityTooLow(similarity) }
                    return .accepted(similarity: similarity)
                }
                if coefficientsVerified { return .accepted(similarity: nil) }
                let sixteen = analysis.hasAlpha || analysis.bitsPerComponent > 8
                guard let difference = PixelComparison.compare(original, optimized, preferSixteenBit: sixteen) else {
                    return .rejected("Couldn't compare pixels.")
                }
                let sameSpace = spacesEqual(original.colorSpace, optimized.colorSpace)
                let tolerance = sameSpace && !candidate.replacedSRGBProfile ? 0 : losslessTolerance
                if difference.maximum > tolerance {
                    return .rejected(String(format: "Pixels changed (max difference %.1f/255).", difference.maximum))
                }
                return .accepted(similarity: nil)
            }
            switch verdict {
            case .accepted(let similarity):
                if let similarity { worstSimilarity = min(worstSimilarity ?? 1, similarity) }
            default:
                return verdict
            }
        }
        return .accepted(similarity: worstSimilarity)
    }

    static func spacesEqual(_ a: CGColorSpace?, _ b: CGColorSpace?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        if a == b { return true }
        if let ia = a.copyICCData() as Data?, let ib = b.copyICCData() as Data? { return ia == ib }
        return a.name != nil && a.name == b.name
    }

    static func decodeFrame(_ source: CGImageSource, index: Int, applyOrientation: Bool, orientation: Int) -> CGImage? {
        guard applyOrientation, orientation != 1 else {
            return CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    static func metadataProblem(_ candidate: OptimizationCandidate, expectations: Expectations,
                                output: CGImageSource) -> String? {
        let analysis = expectations.analysis
        let policy = expectations.policy
        let present = MetadataFilter.presentCategories(at: candidate.url, format: candidate.outputFormat)
        let mustBeGone = policy.removedCategories.intersection(analysis.presentMetadata)
        if let leaked = mustBeGone.intersection(present).first {
            return "\(leaked.title) metadata was not removed."
        }
        // Color appearance: a kept profile must still be embedded.
        if analysis.hasEmbeddedProfile && !candidate.replacedSRGBProfile && !expectations.isConversion {
            let outputProperties = CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any] ?? [:]
            let outputProfile = outputProperties[kCGImagePropertyProfileName] as? String
            if outputProfile == nil || outputProfile != analysis.colorProfileName {
                return "The embedded color profile was not preserved."
            }
        }
        // Orientation must be kept unless pixels were rotated upright.
        if !candidate.orientationNormalized && analysis.orientation != 1 {
            let outputProperties = CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any] ?? [:]
            let orientation = outputProperties[kCGImagePropertyOrientation] as? Int ?? 1
            if orientation != analysis.orientation { return "Orientation would change." }
        }
        if candidate.orientationNormalized {
            let outputProperties = CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any] ?? [:]
            let orientation = outputProperties[kCGImagePropertyOrientation] as? Int ?? 1
            if orientation != 1 { return "Orientation flag remained after rotating pixels." }
        }
        return nil
    }

    // MARK: SVG

    static func validateSVG(_ candidate: OptimizationCandidate, expectations: Expectations) -> Verdict {
        guard let data = try? Data(contentsOf: candidate.url), let original = try? Data(contentsOf: expectations.sourceURL)
        else { return .rejected("Couldn't read the SVG output.") }
        guard (try? SVGMinifier.parse(data)) != nil else { return .rejected("Output isn't well-formed SVG.") }
        guard let before = PixelComparison.renderSVG(original), let after = PixelComparison.renderSVG(data) else {
            return .rejected("Couldn't render the SVG for comparison.")
        }
        guard before.width == after.width, before.height == after.height else {
            return .rejected("Rendered size changed.")
        }
        guard let difference = PixelComparison.compare(before, after, space: CGColorSpace(name: CGColorSpace.sRGB),
                                                       preferSixteenBit: false) else {
            return .rejected("Couldn't compare renderings.")
        }
        if candidate.isLossy {
            let similarity = PixelComparison.structuralSimilarity(before, after) ?? 0
            if difference.mean > svgLossyMeanDifference || similarity < expectations.minimumSimilarity {
                return .qualityTooLow(similarity)
            }
            return .accepted(similarity: similarity)
        }
        if difference.maximum > svgLosslessMaximumDifference {
            return .rejected(String(format: "Rendering changed (max difference %.1f/255).", difference.maximum))
        }
        return .accepted(similarity: nil)
    }
}
