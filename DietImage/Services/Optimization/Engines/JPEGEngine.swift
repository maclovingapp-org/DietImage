import Foundation
import ImageIO

/// JPEG candidate plan:
/// * lossless — MozJPEG `jpegtran` rewrites entropy coding (optimized Huffman
///   tables, progressive scan optimization) while keeping DCT coefficients;
/// * metadata — categories are removed either by dropping markers and
///   synthesizing a minimal EXIF block, or by ImageIO's lossless metadata copy;
/// * lossy — MozJPEG `cjpeg` re-encodes at the chosen quality (opt-in only).
enum JPEGEngine {
    enum MetadataMode {
        case keepAll
        case minimal
        case selective
    }

    static func metadataMode(for policy: MetadataPolicy) -> MetadataMode {
        if policy.keepsEverything { return .keepAll }
        if policy.removesAllDescriptiveMetadata { return .minimal }
        return .selective
    }

    static let orientationTransforms: [Int: [String]] = [
        2: ["-flip", "horizontal"], 3: ["-rotate", "180"], 4: ["-flip", "vertical"], 5: ["-transpose"],
        6: ["-rotate", "90"], 7: ["-transverse"], 8: ["-rotate", "270"],
    ]

    /// Inverse of each orientation transform, used to verify a rotated file by
    /// rotating it back and comparing DCT coefficients with the source.
    static let inverseOrientationTransforms: [Int: [String]] = [
        2: ["-flip", "horizontal"], 3: ["-rotate", "180"], 4: ["-flip", "vertical"], 5: ["-transpose"],
        6: ["-rotate", "270"], 7: ["-transverse"], 8: ["-rotate", "90"],
    ]

    static func candidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        let settings = context.settings
        let policy = context.policy
        let analysis = context.analysis
        let sourceData = try Data(contentsOf: context.workingCopy, options: .mappedIfSafe)
        let segments = try JPEGSegments(data: sourceData)
        let sourceExif = segments.segments(of: .exif).first.flatMap { ExifSummary(app1Payload: $0.payload) }
        let mode = metadataMode(for: policy)
        // Coefficient checks don't cover color, so the profile itself must be sRGB.
        let isSRGBProfile = iccProfileData(segments).flatMap { CGColorSpace(iccData: $0 as CFData) }
            .map(PixelComparison.rendersLikeSRGB) ?? false
        let dropSRGBProfile = policy.colorProfile == .removeRedundantSRGB && analysis.hasEmbeddedProfile && isSRGBProfile
        let normalize = policy.orientation == .normalize && analysis.orientation != 1
            && orientationTransforms[analysis.orientation] != nil

        var attempts: [CandidateAttempt] = []
        var steps = settings.jpeg.progressive == .automatic ? 2 : 1
        if settings.allowsLossy && settings.isEngineEnabled(.cjpeg) { steps += 1 }
        var step = 0

        // Input for jpegtran: either the working copy or an ImageIO-filtered copy.
        var losslessInput = context.workingCopy
        if mode == .selective {
            context.report(.optimizing(engine: .jpegMetadata, step: 0, of: steps))
            if let filtered = try filteredMetadataCopy(of: context.workingCopy, context: context, dropOrientation: normalize) {
                losslessInput = filtered
            } else {
                attempts.append(.failed(CandidateReport(engine: .jpegMetadata, label: "Selective metadata", byteCount: nil,
                                                        duration: 0, verdict: .failed,
                                                        detail: "ImageIO could not rewrite metadata losslessly.", lossy: false)))
                return attempts
            }
        }

        let copyMode: String
        switch mode {
        case .keepAll, .selective: copyMode = "all"
        case .minimal: copyMode = dropSRGBProfile || !analysis.hasEmbeddedProfile ? "none" : "icc"
        }

        var variants: [(label: String, flags: [String])] = []
        if settings.jpeg.progressive != .baseline { variants.append(("Progressive", [])) }
        if settings.jpeg.progressive != .progressive { variants.append(("Baseline", ["-revert", "-optimize"])) }

        if settings.isEngineEnabled(.jpegtran) {
            for variant in variants {
                try Task.checkCancellation()
                step += 1
                context.report(.optimizing(engine: .jpegtran, step: step, of: steps))
                let output = context.candidateURL("jpegtran-\(variant.label)", format: .jpeg)
                var arguments = variant.flags + ["-copy", copyMode, "-maxscans", "1000"]
                if normalize, let transform = orientationTransforms[analysis.orientation] {
                    arguments += transform + ["-perfect"]
                }
                arguments += ["-outfile", output.path, losslessInput.path]
                var attempt = try await context.runEngine(.jpegtran, arguments: arguments, output: output,
                                                          outputFormat: .jpeg, label: "jpegtran \(variant.label.lowercased())",
                                                          isLossy: false, orientationNormalized: normalize)
                if normalize, case .failed = attempt {
                    // Not MCU-aligned: fall back to keeping the orientation flag.
                    let retryOutput = context.candidateURL("jpegtran-\(variant.label)-flag", format: .jpeg)
                    let retry = variant.flags + ["-copy", copyMode, "-maxscans", "1000", "-outfile", retryOutput.path,
                                                 losslessInput.path]
                    attempt = try await context.runEngine(.jpegtran, arguments: retry, output: retryOutput, outputFormat: .jpeg,
                                                          label: "jpegtran \(variant.label.lowercased())", isLossy: false)
                    if case .produced(var candidate) = attempt {
                        candidate.detail = "Orientation flag kept (edges not MCU-aligned)"
                        attempt = .produced(candidate)
                    }
                }
                if case .produced(let candidate) = attempt {
                    attempt = try finalize(candidate, mode: mode, context: context, sourceExif: sourceExif,
                                           replacedProfile: dropSRGBProfile)
                }
                attempts.append(attempt)
            }
        }

        // Lossy re-encode (explicit opt-in only; never for CMYK).
        if settings.allowsLossy, settings.isEngineEnabled(.cjpeg), analysis.colorModel != "CMYK",
           analysis.bitsPerComponent <= 8 {
            try Task.checkCancellation()
            step += 1
            context.report(.optimizing(engine: .cjpeg, step: step, of: steps))
            let output = context.candidateURL("cjpeg", format: .jpeg)
            var arguments = ["-quality", String(settings.jpeg.quality)]
            if let sampling = samplingArgument(settings.jpeg.chroma, source: segments) { arguments += ["-sample", sampling] }
            if settings.jpeg.progressive == .baseline { arguments.append("-baseline") }
            if let icc = iccProfileData(segments), !dropSRGBProfile {
                let iccURL = context.scratchURL("profile.icc")
                try icc.write(to: iccURL)
                arguments += ["-icc", iccURL.path]
            }
            arguments += ["-outfile", output.path, context.workingCopy.path]
            var attempt = try await context.runEngine(.cjpeg, arguments: arguments, output: output, outputFormat: .jpeg,
                                                      label: "cjpeg quality \(settings.jpeg.quality)", isLossy: true)
            if case .produced(let candidate) = attempt {
                if mode == .minimal {
                    attempt = try finalize(candidate, mode: .minimal, context: context, sourceExif: sourceExif,
                                           replacedProfile: dropSRGBProfile)
                } else {
                    attempt = try transplantMetadata(onto: candidate, context: context)
                }
            }
            attempts.append(attempt)
        }
        return attempts
    }

    /// Applies the minimal-metadata policy (synthesized EXIF) and removes any
    /// multi-picture index whose referenced images are no longer present.
    static func finalize(_ candidate: OptimizationCandidate, mode: MetadataMode, context: EngineContext,
                         sourceExif: ExifSummary?, replacedProfile: Bool) throws -> CandidateAttempt {
        let data = try Data(contentsOf: candidate.url)
        var inserted: [Data] = []
        if mode == .minimal {
            let policy = context.policy
            let orientation = candidate.orientationNormalized ? nil : context.analysis.orientation
            let keepCopyright = policy.keeps(.copyrightAndAuthorship)
            if let segment = ExifSummary.minimalJPEGSegment(orientation: orientation,
                                                            copyright: keepCopyright ? sourceExif?.copyright : nil,
                                                            artist: keepCopyright ? sourceExif?.artist : nil) {
                inserted.append(segment)
            }
        }
        var removing: Set<JPEGSegments.Kind> = [.mpf]
        if mode == .minimal { removing.formUnion([.exif, .xmp, .extendedXMP, .photoshopIRB, .comment]) }
        let rewritten = try JPEGSegments.rewrite(data, inserting: inserted, removing: removing)
        guard rewritten != data else {
            var updated = candidate
            updated.replacedSRGBProfile = replacedProfile
            return .produced(updated)
        }
        try rewritten.write(to: candidate.url)
        var updated = candidate
        updated.byteCount = Int64(rewritten.count)
        updated.replacedSRGBProfile = replacedProfile
        return .produced(updated)
    }

    /// A copy of the JPEG with metadata filtered by the policy and the entropy-coded
    /// data untouched. Used before transcoding to JPEG XL, whose reconstruction
    /// data carries every marker of the JPEG.
    static func policyFilteredCopy(of url: URL, context: EngineContext) throws -> URL? {
        switch metadataMode(for: context.policy) {
        case .keepAll:
            return url
        case .selective:
            return try filteredMetadataCopy(of: url, context: context, dropOrientation: false)
        case .minimal:
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let sourceExif = try JPEGSegments(data: data).segments(of: .exif).first.flatMap { ExifSummary(app1Payload: $0.payload) }
            let keepCopyright = context.policy.keeps(.copyrightAndAuthorship)
            var inserted: [Data] = []
            if let segment = ExifSummary.minimalJPEGSegment(orientation: context.analysis.orientation,
                                                            copyright: keepCopyright ? sourceExif?.copyright : nil,
                                                            artist: keepCopyright ? sourceExif?.artist : nil) {
                inserted.append(segment)
            }
            let rewritten = try JPEGSegments.rewrite(data, inserting: inserted,
                                                     removing: [.exif, .xmp, .extendedXMP, .photoshopIRB, .comment])
            let output = context.scratchURL("metadata.jpg")
            try rewritten.write(to: output)
            return output
        }
    }

    /// Writes a copy of the JPEG with filtered metadata using ImageIO's lossless
    /// metadata path, and verifies the entropy-coded data is untouched.
    static func filteredMetadataCopy(of url: URL, context: EngineContext, dropOrientation: Bool) throws -> URL? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let metadata = MetadataFilter.filteredMetadata(from: source, policy: context.policy,
                                                             dropOrientation: dropOrientation) else { return nil }
        let output = context.scratchURL("metadata.jpg")
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        var options: [CFString: Any] = [kCGImageDestinationMetadata: metadata, kCGImageDestinationMergeMetadata: false]
        if context.policy.removes(.location) { options[kCGImageMetadataShouldExcludeGPS] = true }
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil) else { return nil }
        let originalScan = try JPEGSegments.scanData(of: Data(contentsOf: url, options: .mappedIfSafe))
        let rewrittenScan = try JPEGSegments.scanData(of: Data(contentsOf: output, options: .mappedIfSafe))
        guard originalScan == rewrittenScan else { return nil }
        return output
    }

    /// Carries policy-filtered metadata from the original onto a re-encoded JPEG
    /// without touching its compressed image data.
    static func transplantMetadata(onto candidate: OptimizationCandidate, context: EngineContext) throws -> CandidateAttempt {
        guard let original = CGImageSourceCreateWithURL(context.workingCopy as CFURL, nil),
              let encoded = CGImageSourceCreateWithURL(candidate.url as CFURL, nil),
              let metadata = MetadataFilter.filteredMetadata(from: original, policy: context.policy) else {
            return .produced(candidate)
        }
        let output = context.candidateURL("cjpeg-meta", format: .jpeg)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return .produced(candidate)
        }
        var options: [CFString: Any] = [kCGImageDestinationMetadata: metadata, kCGImageDestinationMergeMetadata: false]
        if context.policy.removes(.location) { options[kCGImageMetadataShouldExcludeGPS] = true }
        guard CGImageDestinationCopyImageSource(destination, encoded, options as CFDictionary, nil),
              let size = try? FileSnapshot.size(of: output) else {
            return .failed(CandidateReport(engine: .jpegMetadata, label: candidate.label, byteCount: nil,
                                           duration: candidate.duration, verdict: .failed,
                                           detail: "Couldn't carry metadata onto the re-encoded image.", lossy: true))
        }
        let originalScan = try JPEGSegments.scanData(of: Data(contentsOf: candidate.url))
        let newScan = try JPEGSegments.scanData(of: Data(contentsOf: output))
        guard originalScan == newScan else {
            return .failed(CandidateReport(engine: .jpegMetadata, label: candidate.label, byteCount: nil,
                                           duration: candidate.duration, verdict: .invalid,
                                           detail: "Metadata copy changed image data.", lossy: true))
        }
        try? FileManager.default.removeItem(at: candidate.url)
        var updated = candidate
        updated.url = output
        updated.byteCount = size
        return .produced(updated)
    }

    /// Reassembles an ICC profile from APP2 chunks.
    static func iccProfileData(_ segments: JPEGSegments) -> Data? {
        let chunks = segments.segments(of: .iccProfile).compactMap { segment -> (Int, Data)? in
            let payload = segment.payload
            guard payload.count > 14 else { return nil }
            let sequence = Int(payload[payload.startIndex + 12])
            return (sequence, payload.dropFirst(14))
        }
        guard !chunks.isEmpty else { return nil }
        var profile = Data()
        for chunk in chunks.sorted(by: { $0.0 < $1.0 }) { profile.append(chunk.1) }
        return profile
    }

    /// cjpeg `-sample` argument honoring the chroma setting.
    static func samplingArgument(_ choice: ChromaSubsampling, source: JPEGSegments) -> String? {
        switch choice {
        case .full444: return "1x1"
        case .half420: return "2x2"
        case .automatic:
            guard let frame = source.segments.first(where: { (0xC0...0xC2).contains($0.marker) }),
                  frame.payload.count >= 9 else { return nil }
            let factors = frame.payload[frame.payload.startIndex + 7]
            let horizontal = Int(factors >> 4), vertical = Int(factors & 0x0F)
            guard (1...4).contains(horizontal), (1...4).contains(vertical) else { return nil }
            return "\(horizontal)x\(vertical)"
        }
    }
}
