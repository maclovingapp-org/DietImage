import Foundation
import ImageIO
import UniformTypeIdentifiers

/// JPEG XL through the bundled `dietimage-jxl` engine (libjxl 0.12.0).
enum JXLEngine {
    static func effortArgument(_ effort: EffortLevel) -> String {
        switch effort {
        case .fast: "3"
        case .normal: "7"
        case .extra: "8"
        case .maximum: "9"
        }
    }

    /// Exif and XMP boxes can only be kept or removed together.
    static func keepsMetadata(_ policy: MetadataPolicy) -> Bool {
        MetadataCategory.allCases.allSatisfy { policy.keeps($0) }
    }

    /// Optimizing an existing JPEG XL file.
    static func candidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        let settings = context.settings
        guard settings.isEngineEnabled(.jxl), context.analysis.frameCount <= 1 else { return [] }
        let effort = effortArgument(settings.effort)
        var shared = ["--effort", effort]
        if keepsMetadata(context.policy) { shared.append("--keep-metadata") }
        var plan: [(label: String, arguments: [String], lossy: Bool)] = [
            ("Lossless recompression", ["--lossless"], false),
        ]
        if settings.allowsLossy {
            let quality = settings.jxlSettings
            plan.append(("Quality \(quality.quality)", ["--distance", String(format: "%.3f", quality.distance)], true))
        }
        var attempts: [CandidateAttempt] = []
        for (index, entry) in plan.enumerated() {
            try Task.checkCancellation()
            context.report(.optimizing(engine: .jxl, step: index + 1, of: plan.count))
            let output = context.candidateURL("jxl-\(index)", format: .jxl)
            let arguments = ["recompress"] + shared + entry.arguments + [context.workingCopy.path, output.path]
            attempts.append(try await context.runEngine(.jxl, arguments: arguments, output: output, outputFormat: .jxl,
                                                        label: entry.label, isLossy: entry.lossy))
        }
        return attempts
    }

    /// Converting another format to JPEG XL (Save Beside / Export only).
    /// JPEG is transcoded losslessly (the original JPEG stays rebuildable byte for
    /// byte); other formats go through a lossless 16-bit PNG intermediate.
    static func conversionCandidate(_ context: EngineContext, source: CGImageSource, label: String) async throws -> CandidateAttempt {
        let settings = context.settings
        let effort = effortArgument(settings.effort)
        let output = context.candidateURL("convert-jxl", format: .jxl)
        if context.analysis.format == .jpeg {
            // The JPEG's metadata travels inside the reconstruction data, so filter
            // it first (scan data is verified unchanged by the copy).
            guard let input = try JPEGEngine.policyFilteredCopy(of: context.workingCopy, context: context) else {
                return .failed(CandidateReport(engine: .jxl, label: label, byteCount: nil, duration: 0, verdict: .failed,
                                               detail: "ImageIO could not rewrite metadata losslessly.", lossy: false))
            }
            return try await context.runEngine(.jxl, arguments: ["transcode", "--effort", effort, input.path, output.path],
                                               output: output, outputFormat: .jxl, label: label, isLossy: false)
        }
        let intermediate = context.scratchURL("jxl-source.png")
        guard let destination = CGImageDestinationCreateWithURL(intermediate as CFURL, UTType.png.identifier as CFString, 1, nil)
        else {
            return .failed(CandidateReport(engine: .jxl, label: label, byteCount: nil, duration: 0, verdict: .failed,
                                           detail: "Couldn't prepare the image for JPEG XL.", lossy: settings.allowsLossy))
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        guard CGImageDestinationFinalize(destination) else {
            return .failed(CandidateReport(engine: .jxl, label: label, byteCount: nil, duration: 0, verdict: .failed,
                                           detail: "Couldn't prepare the image for JPEG XL.", lossy: settings.allowsLossy))
        }
        // The PNG keeps the stored (unrotated) pixels, so pass the orientation on.
        var arguments = ["encode", "--effort", effort, "--orientation", String(max(1, min(8, context.analysis.orientation)))]
        arguments += settings.allowsLossy ? ["--distance", String(format: "%.3f", settings.jxlSettings.distance)] : ["--lossless"]
        arguments += [intermediate.path, output.path]
        return try await context.runEngine(.jxl, arguments: arguments, output: output, outputFormat: .jxl, label: label,
                                           isLossy: settings.allowsLossy)
    }
}
