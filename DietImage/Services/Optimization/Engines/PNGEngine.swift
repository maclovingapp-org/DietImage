import Foundation

/// PNG candidate plan: lossless re-encoding by the Diet Image PNG engine
/// (color-type reduction, filter search, zlib/Zopfli), optional palette
/// quantization when lossy mode is on, and a chunk-only filter for APNG.
enum PNGEngine {
    static let qualityTooLowExitCode: Int32 = 4

    static func candidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        let settings = context.settings
        let policy = context.policy
        let keepChunks = PNGChunks.keepList(for: policy)
        let keywords = PNGChunks.keptTextKeywords(for: policy)

        if context.analysis.frameCount > 1 {
            return [try animatedChunkFilter(context, keep: keepChunks, keywords: keywords)]
        }

        var common = ["--effort", settings.effort.engineArgument, "--keep-chunks", keepChunks.joined(separator: ","), "--json"]
        if !keywords.isEmpty { common += ["--keep-text-keywords", keywords.joined(separator: ",")] }

        var attempts: [CandidateAttempt] = []
        let lossy = settings.allowsLossy && settings.isEngineEnabled(.pngQuantize)
        let steps = (settings.isEngineEnabled(.pngLossless) ? 1 : 0) + (lossy ? 1 : 0)
        var step = 0

        if settings.isEngineEnabled(.pngLossless) {
            try Task.checkCancellation()
            step += 1
            context.report(.optimizing(engine: .pngLossless, step: step, of: steps))
            let output = context.candidateURL("png-lossless", format: .png)
            var arguments = ["optimize"] + common
            let clean = settings.png.cleanTransparentPixels && context.analysis.hasAlpha
            if clean { arguments.append("--clean-transparent") }
            arguments += [context.workingCopy.path, output.path]
            let attempt = try await context.runEngine(.pngLossless, arguments: arguments, output: output, outputFormat: .png,
                                                      label: "Lossless (\(settings.effort.title.lowercased()))", isLossy: false,
                                                      allowsInvisibleChanges: clean)
            attempts.append(attempt)
            if case .produced(let candidate) = attempt, let replaced = try srgbVariant(of: candidate, context: context) {
                attempts.append(.produced(replaced))
            }
        }

        if lossy {
            try Task.checkCancellation()
            step += 1
            context.report(.optimizing(engine: .pngQuantize, step: step, of: steps))
            let output = context.candidateURL("png-quantized", format: .png)
            let quality = "\(settings.png.qualityMin)-\(settings.png.qualityMax)"
            let arguments = ["quantize", "--quality", quality, "--dither", String(format: "%.2f", settings.png.dithering)]
                + common + [context.workingCopy.path, output.path]
            let attempt = try await context.runEngine(.pngQuantize, arguments: arguments, output: output, outputFormat: .png,
                                                      label: "Palette quantization \(quality)", isLossy: true,
                                                      qualityExitCode: qualityTooLowExitCode)
            attempts.append(attempt)
        }
        return attempts
    }

    /// When allowed, offers a variant whose sRGB ICC profile is replaced by the
    /// 1-byte sRGB chunk. The validator color-compares it before acceptance.
    static func srgbVariant(of candidate: OptimizationCandidate, context: EngineContext) throws -> OptimizationCandidate? {
        guard context.policy.colorProfile == .removeRedundantSRGB,
              (context.analysis.colorProfileName ?? "").lowercased().contains("srgb") else { return nil }
        let started = ContinuousClock.now
        let data = try Data(contentsOf: candidate.url)
        guard let chunks = try? PNGChunks(data: data), let replaced = chunks.replacingICCWithSRGBChunk(from: data) else {
            return nil
        }
        var variant = try context.makeCandidate(replaced, engine: candidate.engine, label: candidate.label + " + sRGB tag",
                                                format: .png, isLossy: false, started: started,
                                                allowsInvisibleChanges: candidate.allowsInvisibleChanges,
                                                replacedSRGBProfile: true, detail: "Embedded sRGB profile replaced")
        variant.duration += candidate.duration
        return variant
    }

    /// Animated PNG: frames are never re-encoded; only metadata chunks are removed.
    static func animatedChunkFilter(_ context: EngineContext, keep: [String], keywords: [String]) throws -> CandidateAttempt {
        context.report(.optimizing(engine: .pngChunks, step: 1, of: 1))
        let started = ContinuousClock.now
        let data = try Data(contentsOf: context.workingCopy)
        let chunks = try PNGChunks(data: data)
        let filtered = chunks.filtered(keeping: Set(keep), textKeywords: Set(keywords), from: data)
        return .produced(try context.makeCandidate(filtered, engine: .pngChunks, label: "APNG metadata filter", format: .png,
                                                   isLossy: false, started: started,
                                                   detail: "Frames kept byte-for-byte"))
    }
}

/// GIF candidate plan: Diet Image GIF engine, lossless or with lossy LZW.
enum GIFEngine {
    static func candidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        let settings = context.settings
        guard settings.isEngineEnabled(.gif) else { return [] }
        var base = ["optimize", "--effort", settings.effort.engineArgument, "--json"]
        if context.policy.keeps(.commentsAndHistory) { base.append("--keep-comments") }
        if context.policy.keeps(.commentsAndHistory) && context.policy.keeps(.copyrightAndAuthorship) {
            base.append("--keep-app-extensions")
        }
        if settings.gif.keepInterlacing { base.append("--keep-interlace") }

        var attempts: [CandidateAttempt] = []
        let lossyLevel = settings.allowsLossy ? settings.gif.engineLossyLevel : 0
        let steps = lossyLevel > 0 ? 2 : 1
        context.report(.optimizing(engine: .gif, step: 1, of: steps))
        let output = context.candidateURL("gif-lossless", format: .gif)
        attempts.append(try await context.runEngine(.gif, arguments: base + [context.workingCopy.path, output.path],
                                                    output: output, outputFormat: .gif, label: "Lossless", isLossy: false))
        if lossyLevel > 0 {
            try Task.checkCancellation()
            context.report(.optimizing(engine: .gif, step: 2, of: steps))
            let lossyOutput = context.candidateURL("gif-lossy", format: .gif)
            let arguments = base + ["--lossy", String(lossyLevel), context.workingCopy.path, lossyOutput.path]
            attempts.append(try await context.runEngine(.gif, arguments: arguments, output: lossyOutput, outputFormat: .gif,
                                                        label: "Lossy LZW (quality \(settings.gif.quality))", isLossy: true))
        }
        return attempts
    }
}

/// WebP candidate plan: lossless container rewrite (metadata), lossless
/// recompression of lossless stills, optional lossy recompression of stills.
enum WebPEngine {
    static func keepArgument(_ policy: MetadataPolicy) -> String {
        var keep: [String] = []
        keep.append("icc")
        if policy.keeps(.location) && policy.keeps(.cameraDetails) && policy.keeps(.copyrightAndAuthorship) {
            keep.append("exif")
        }
        if policy.keeps(.commentsAndHistory) && policy.keeps(.copyrightAndAuthorship) && policy.keeps(.location) {
            keep.append("xmp")
        }
        return keep.joined(separator: ",")
    }

    static func candidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        let settings = context.settings
        guard settings.isEngineEnabled(.webp) else { return [] }
        let keep = keepArgument(context.policy)
        let analysis = context.analysis
        let isStill = analysis.frameCount <= 1
        let lossless = analysis.isLosslessEncoding ?? false
        var plan: [(label: String, arguments: [String], lossy: Bool)] = []
        plan.append(("Metadata rewrite", ["strip", "--keep", keep], false))
        if isStill && lossless {
            let effort: Int
            switch settings.effort {
            case .fast: effort = 3
            case .normal: effort = 6
            case .extra: effort = 8
            case .maximum: effort = 9
            }
            plan.append(("Lossless recompression", ["recode", "--lossless", "--effort", String(effort), "--exact",
                                                    "--keep", keep], false))
        }
        if isStill && settings.allowsLossy {
            plan.append(("Lossy quality \(settings.webp.quality)", ["recode", "--quality", String(settings.webp.quality),
                                                                   "--keep", keep], true))
        }
        var attempts: [CandidateAttempt] = []
        for (index, entry) in plan.enumerated() {
            try Task.checkCancellation()
            context.report(.optimizing(engine: .webp, step: index + 1, of: plan.count))
            let output = context.candidateURL("webp-\(index)", format: .webp)
            let arguments = entry.arguments + ["--json", context.workingCopy.path, output.path]
            attempts.append(try await context.runEngine(.webp, arguments: arguments, output: output, outputFormat: .webp,
                                                        label: entry.label, isLossy: entry.lossy))
        }
        return attempts
    }
}
