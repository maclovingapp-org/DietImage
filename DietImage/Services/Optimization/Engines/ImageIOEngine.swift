import CoreGraphics
import Foundation
import ImageIO

/// Candidates produced with Apple's ImageIO encoders: HEIC/AVIF lossy
/// re-encoding (carrying gain maps and auxiliary data), lossless TIFF
/// recompression (every page), and explicit format conversion.
enum ImageIOEngine {
    // MARK: HEIC / AVIF

    static func reencodeCandidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        let settings = context.settings
        guard settings.allowsLossy, settings.isEngineEnabled(.imageIOReencode) else { return [] }
        let format = context.analysis.format
        let quality = format == .avif ? settings.avif.quality : settings.heic.quality
        context.report(.optimizing(engine: .imageIOReencode, step: 1, of: 1))
        let started = ContinuousClock.now
        let output = context.candidateURL("\(format.rawValue)-q\(quality)", format: format)
        do {
            try reencode(source: context.workingCopy, output: output, format: format, quality: Double(quality) / 100,
                         context: context)
        } catch {
            return [.failed(CandidateReport(engine: .imageIOReencode, label: "Quality \(quality)", byteCount: nil,
                                            duration: seconds(since: started), verdict: .failed,
                                            detail: error.localizedDescription, lossy: true))]
        }
        let size = try FileSnapshot.size(of: output)
        let detail = context.analysis.auxiliaryDataTypes.isEmpty ? nil : "Auxiliary images carried over"
        return [.produced(OptimizationCandidate(url: output, engine: .imageIOReencode, label: "Quality \(quality)",
                                                outputFormat: format, isLossy: true, duration: seconds(since: started),
                                                byteCount: size, detail: detail))]
    }

    static func reencode(source url: URL, output: URL, format: ImageFormat, quality: Double, context: EngineContext) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, format.imageIOType as CFString, 1, nil)
        else { throw ItemFailure(kind: .engineFailed, message: "ImageIO can't write \(format.displayName) here.") }
        let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var properties = MetadataFilter.propertyOverrides(for: context.policy, sourceProperties: sourceProperties,
                                                          dropOrientation: false)
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        properties[kCGImageDestinationPreserveGainMap] = true
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        for type in context.analysis.auxiliaryDataTypes {
            if type == (kCGImageAuxiliaryDataTypeHDRGainMap as String) || type == (kCGImageAuxiliaryDataTypeISOGainMap as String) {
                continue
            }
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type as CFString) {
                CGImageDestinationAddAuxiliaryDataInfo(destination, type as CFString, info)
            }
        }
        guard CGImageDestinationFinalize(destination) else {
            throw ItemFailure(kind: .engineFailed, message: "The \(format.displayName) encoder failed.")
        }
    }

    // MARK: TIFF

    static let tiffCompressions: [(TIFFCompressionChoice, Int, String)] = [
        (.lzw, 5, "LZW"), (.deflate, 8, "Deflate"), (.packBits, 32773, "PackBits"),
    ]

    static func tiffCandidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        guard context.settings.isEngineEnabled(.tiff) else { return [] }
        let choice = context.settings.tiff.compression
        let options = tiffCompressions.filter { choice == .automatic || $0.0 == choice }
        var attempts: [CandidateAttempt] = []
        for (index, option) in options.enumerated() {
            try Task.checkCancellation()
            context.report(.optimizing(engine: .tiff, step: index + 1, of: options.count))
            let started = ContinuousClock.now
            let output = context.candidateURL("tiff-\(option.2)", format: .tiff)
            do {
                try writeTIFF(source: context.workingCopy, output: output, compression: option.1, context: context)
                let size = try FileSnapshot.size(of: output)
                attempts.append(.produced(OptimizationCandidate(url: output, engine: .tiff, label: option.2,
                                                                outputFormat: .tiff, isLossy: false,
                                                                duration: seconds(since: started), byteCount: size)))
            } catch {
                attempts.append(.failed(CandidateReport(engine: .tiff, label: option.2, byteCount: nil,
                                                        duration: seconds(since: started), verdict: .failed,
                                                        detail: error.localizedDescription, lossy: false)))
            }
        }
        return attempts
    }

    static func writeTIFF(source url: URL, output: URL, compression: Int, context: EngineContext) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw ItemFailure(kind: .corrupt, message: "Couldn't read the TIFF.") }
        let count = CGImageSourceGetCount(source)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.tiff" as CFString, count, nil)
        else { throw ItemFailure(kind: .engineFailed, message: "ImageIO can't write TIFF here.") }
        for index in 0..<count {
            try Task.checkCancellation()
            let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            var properties = MetadataFilter.propertyOverrides(for: context.policy, sourceProperties: sourceProperties,
                                                              dropOrientation: false)
            var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            tiff[kCGImagePropertyTIFFCompression] = compression
            properties[kCGImagePropertyTIFFDictionary] = tiff
            CGImageDestinationAddImageFromSource(destination, source, index, properties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw ItemFailure(kind: .engineFailed, message: "The TIFF encoder failed.")
        }
    }

    // MARK: Conversion

    /// Converts a still image to another format (Save Beside / Export only).
    static func conversionCandidate(_ context: EngineContext, target: ImageFormat) async throws -> CandidateAttempt {
        let started = ContinuousClock.now
        let label = "Convert to \(target.displayName)"
        let lossy = target == .jpeg || target == .heic || target == .avif
            || (target == .webp && context.settings.allowsLossy)
            || (target == .jxl && context.settings.allowsLossy && context.analysis.format != .jpeg)
        func failure(_ message: String) -> CandidateAttempt {
            .failed(CandidateReport(engine: engineFor(target), label: label, byteCount: nil,
                                    duration: seconds(since: started), verdict: .failed, detail: message, lossy: lossy))
        }
        guard context.analysis.frameCount <= 1 else { return failure("Animated images are not converted.") }
        guard let source = CGImageSourceCreateWithURL(context.workingCopy as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return failure("Couldn't decode the image.") }
        context.report(.optimizing(engine: engineFor(target), step: 1, of: 1))
        let output = context.candidateURL("convert-\(target.rawValue)", format: target)
        let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        switch target {
        case .heic, .avif, .png, .jpeg:
            guard let destination = CGImageDestinationCreateWithURL(output as CFURL, target.imageIOType as CFString, 1, nil)
            else { return failure("ImageIO can't write \(target.displayName).") }
            var properties = MetadataFilter.propertyOverrides(for: context.policy, sourceProperties: sourceProperties,
                                                              dropOrientation: false)
            let quality: Int
            switch target {
            case .heic: quality = context.settings.heic.quality
            case .avif: quality = context.settings.avif.quality
            case .jpeg: quality = context.settings.jpeg.quality
            default: quality = 100
            }
            if target != .png { properties[kCGImageDestinationLossyCompressionQuality] = Double(quality) / 100 }
            if let orientation = sourceProperties[kCGImagePropertyOrientation] { properties[kCGImagePropertyOrientation] = orientation }
            CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return failure("The encoder failed.") }
            if target == .png {
                // Squeeze the converted PNG with the lossless engine.
                let squeezed = context.candidateURL("convert-png-opt", format: .png)
                let arguments = ["optimize", "--effort", context.settings.effort.engineArgument, "--json",
                                 output.path, squeezed.path]
                if case .produced(var candidate) = try await context.runEngine(.pngLossless, arguments: arguments,
                                                                                output: squeezed, outputFormat: .png,
                                                                                label: label, isLossy: false) {
                    candidate.duration = seconds(since: started)
                    return .produced(candidate)
                }
            }
        case .webp:
            guard let raw = rgbaData(image) else { return failure("Couldn't read pixels.") }
            let rawURL = context.scratchURL("pixels.rgba")
            try raw.data.write(to: rawURL)
            var arguments = ["encode"]
            arguments += context.settings.allowsLossy ? ["--quality", String(context.settings.webp.quality)]
                : ["--lossless", "--effort", "6", "--exact"]
            arguments += ["--width", String(raw.width), "--height", String(raw.height)]
            if let icc = image.colorSpace?.copyICCData() as Data? {
                let iccURL = context.scratchURL("profile.icc")
                try icc.write(to: iccURL)
                arguments += ["--icc", iccURL.path]
            }
            arguments += ["--json", rawURL.path, output.path]
            return try await context.runEngine(.webp, arguments: arguments, output: output, outputFormat: .webp,
                                               label: label, isLossy: lossy)
        case .jxl:
            return try await JXLEngine.conversionCandidate(context, source: source, label: label)
        default:
            return failure("Conversion to \(target.displayName) isn't supported.")
        }
        let size = try FileSnapshot.size(of: output)
        return .produced(OptimizationCandidate(url: output, engine: engineFor(target), label: label, outputFormat: target,
                                               isLossy: lossy, duration: seconds(since: started), byteCount: size))
    }

    static func engineFor(_ format: ImageFormat) -> EngineID {
        switch format {
        case .webp: .webp
        case .png: .pngLossless
        case .jpeg: .cjpeg
        case .jxl: .jxl
        default: .imageIOReencode
        }
    }

    /// Unpremultiplied RGBA8 pixels in the image's own color space.
    static func rgbaData(_ image: CGImage) -> (data: Data, width: Int, height: Int)? {
        let width = image.width, height = image.height
        let space = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var data = Data(count: width * height * 4)
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            // Un-premultiply for the encoder.
            let pixels = buffer.bindMemory(to: UInt8.self)
            for index in stride(from: 0, to: width * height * 4, by: 4) {
                let alpha = Int(pixels[index + 3])
                guard alpha > 0 && alpha < 255 else { continue }
                for channel in 0..<3 {
                    pixels[index + channel] = UInt8(min(255, (Int(pixels[index + channel]) * 255 + alpha / 2) / alpha))
                }
            }
            return true
        }
        return ok ? (data, width, height) : nil
    }

    static func seconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}

/// SVG candidates: exact structural minification, plus optional precision
/// rounding in lossy mode.
enum SVGEngine {
    static func candidates(_ context: EngineContext) async throws -> [CandidateAttempt] {
        guard context.settings.isEngineEnabled(.svg) else { return [] }
        let data = try Data(contentsOf: context.workingCopy)
        let policy = context.policy
        var variants: [(String, Int?, Bool)] = [("Structural minify", nil, false)]
        if context.settings.allowsLossy {
            variants.append(("Precision \(context.settings.svg.precision)", context.settings.svg.precision, true))
        }
        var attempts: [CandidateAttempt] = []
        for (index, variant) in variants.enumerated() {
            try Task.checkCancellation()
            context.report(.optimizing(engine: .svg, step: index + 1, of: variants.count))
            let started = ContinuousClock.now
            let options = SVGMinifier.Options(
                removeComments: policy.removes(.commentsAndHistory),
                removeMetadataElement: policy.removes(.commentsAndHistory) || policy.removes(.copyrightAndAuthorship),
                removeEditorData: policy.removes(.commentsAndHistory),
                removeXMLDeclaration: context.settings.svg.removeXMLDeclaration,
                precision: variant.1)
            do {
                let minified = try SVGMinifier.minify(data, options: options,
                                                      keepCopyright: policy.keeps(.copyrightAndAuthorship))
                attempts.append(.produced(try context.makeCandidate(minified, engine: .svg, label: variant.0, format: .svg,
                                                                    isLossy: variant.2, started: started)))
            } catch SVGMinifier.MinifyError.externalReferences {
                throw SkipSignal(reason: .externalReferences)
            } catch {
                attempts.append(.failed(CandidateReport(engine: .svg, label: variant.0, byteCount: nil,
                                                        duration: ImageIOEngine.seconds(since: started), verdict: .failed,
                                                        detail: String(describing: error), lossy: variant.2)))
            }
        }
        return attempts
    }
}

/// Thrown by engines to skip an item without it being a failure.
struct SkipSignal: Error, Sendable {
    let reason: SkipReason
}
