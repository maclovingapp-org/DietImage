import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fits an image under a byte budget while keeping as much quality as possible.
///
/// For each output format the search is:
/// 1. lossless, where that can win (PNG, and WebP or JPEG XL from graphics);
/// 2. the highest quality that fits, found by binary search between the
///    format's floor and ceiling (about seven encodes);
/// 3. only when even the floor is too large: smaller dimensions, sized so that
///    a moderate quality fits, then step 2 again at that size.
/// Pixels are rendered upright (EXIF orientation applied), because WebP and
/// JPEG XL outputs written from pixels don't carry the orientation flag.
enum TargetSizeEngine {
    /// Output formats that can be fitted to a size.
    static let fittableFormats: Set<ImageFormat> = [.jpeg, .png, .webp, .jxl, .heic, .avif]

    /// Formats compared when the output format is Automatic. JPEG can't hold
    /// transparency; PNG only wins for graphics (screenshots, flat colors).
    static func automaticFormats(for analysis: ImageAnalysis) -> [ImageFormat] {
        var formats: [ImageFormat] = []
        if !analysis.hasAlpha { formats.append(.jpeg) }
        formats += [.webp, .jxl]
        if [.png, .gif, .tiff].contains(analysis.format) { formats.append(.png) }
        return formats
    }

    static let minimumSide = 16

    static func candidates(_ context: EngineContext, budget: Int64, formats: [ImageFormat]) async throws -> [CandidateAttempt] {
        guard let source = CGImageSourceCreateWithURL(context.workingCopy as CFURL,
                                                      [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ItemFailure(kind: .engineFailed, message: "Couldn't decode the image.")
        }
        var attempts: [CandidateAttempt] = []
        for (index, format) in formats.enumerated() {
            try Task.checkCancellation()
            context.report(.optimizing(engine: ImageIOEngine.engineFor(format), step: index + 1, of: formats.count))
            attempts.append(try await fit(context, source: source, format: format, budget: budget))
        }
        return attempts
    }

    /// Renders the image upright with its longest side at most `maxSide`. The
    /// validator renders the original the same way to compare resized results.
    static func render(_ source: CGImageSource, maxSide: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    struct Encoded {
        var url: URL
        var size: Int64
        var quality: Int?
    }

    static func fit(_ context: EngineContext, source: CGImageSource, format: ImageFormat, budget: Int64) async throws -> CandidateAttempt {
        let started = ContinuousClock.now
        let analysis = context.analysis
        let label = "\(ByteCountFormatter.string(fromByteCount: budget, countStyle: .file)) as \(format.displayName)"
        let engine = ImageIOEngine.engineFor(format)
        func failure(_ message: String) -> CandidateAttempt {
            .failed(CandidateReport(engine: engine, label: label, byteCount: nil, duration: ImageIOEngine.seconds(since: started),
                                    verdict: .failed, detail: message, lossy: true))
        }

        // A JPEG converts to JPEG XL without any loss; use that when it fits.
        if format == .jxl, analysis.format == .jpeg,
           case .produced(var transcoded) = try await JXLEngine.conversionCandidate(context, source: source, label: label),
           transcoded.byteCount <= budget {
            transcoded.fitsTargetSize = true
            transcoded.detail = "Lossless transcode"
            return .produced(transcoded)
        }

        let fullSide = max(analysis.pixelWidth, analysis.pixelHeight)
        guard fullSide > 0 else { return failure("Couldn't read the image dimensions.") }

        func produce(_ encoded: Encoded, lossless: Bool, image: CGImage) -> CandidateAttempt {
            let scaled = max(image.width, image.height) < fullSide
            var detail = encoded.quality.map { format == .png ? "\($0) colors" : "Quality \($0)" } ?? "Lossless"
            if scaled { detail += ", resized to \(image.width)×\(image.height)" }
            var candidate = OptimizationCandidate(url: encoded.url, engine: engine, label: label, outputFormat: format,
                                                  isLossy: !lossless || scaled,
                                                  orientationNormalized: analysis.orientation != 1,
                                                  duration: ImageIOEngine.seconds(since: started),
                                                  byteCount: encoded.size, detail: detail)
            candidate.fitsTargetSize = true
            if scaled { candidate.scaledSize = TargetPixelSize(width: image.width, height: image.height) }
            return .produced(candidate)
        }
        func encoder(side: Int) throws -> Encoder? {
            guard let image = render(source, maxSide: side) else { return nil }
            let encoder = try Encoder(context: context, format: format, image: image)
            encoder.budgetHint = budget
            return encoder
        }

        // 1. Full size: lossless where it can win, then the best quality that fits.
        guard let full = try encoder(side: fullSide) else { return failure("Couldn't decode the image.") }
        if full.losslessCanWin, let lossless = try await full.encode(quality: nil) {
            if lossless.size <= budget { return produce(lossless, lossless: true, image: full.image) }
            try? FileManager.default.removeItem(at: lossless.url)
        }
        switch try await full.bestQuality(within: budget) {
        case .fits(let encoded): return produce(encoded, lossless: false, image: full.image)
        case .failed(let message): return failure(message)
        case .tooLarge: break
        }

        // 2. Too large even at the lowest quality: find the largest dimensions at
        // which a moderate quality fits (file size grows roughly with the pixel
        // count, so start from that estimate and narrow it down).
        func fitsAtModerateQuality(_ side: Int) async throws -> Int64? {
            try Task.checkCancellation()
            guard let encoder = try encoder(side: side),
                  let encoded = try await encoder.encode(quality: encoder.resizeQuality) else { return nil }
            try? FileManager.default.removeItem(at: encoded.url)
            return encoded.size
        }
        guard let fullAnchor = try await fitsAtModerateQuality(fullSide) else { return failure(full.lastError) }
        var tooLarge = fullSide
        var fits: Int?
        var guess = Int(Double(fullSide) * (Double(budget) / Double(max(fullAnchor, 1))).squareRoot() * 0.97)
        while fits == nil {
            guess = max(minimumSide, min(tooLarge - 1, guess))
            guard let size = try await fitsAtModerateQuality(guess) else { return failure(full.lastError) }
            if size <= budget {
                fits = guess
            } else if guess <= minimumSide {
                return failure("Couldn't get under \(ByteCountFormatter.string(fromByteCount: budget, countStyle: .file)) even at \(minimumSide) pixels.")
            } else {
                tooLarge = guess
                guess = Int(Double(guess) * (Double(budget) / Double(size)).squareRoot() * 0.9)
            }
        }
        var low = fits!
        for _ in 0..<5 where Double(tooLarge) / Double(low) > 1.04 {
            let middle = Int((Double(low) * Double(tooLarge)).squareRoot())
            guard middle > low, middle < tooLarge, let size = try await fitsAtModerateQuality(middle) else { break }
            if size <= budget { low = middle } else { tooLarge = middle }
        }

        // 3. At that size, the best quality that fits.
        guard let resized = try encoder(side: low) else { return failure("Couldn't resize the image.") }
        switch try await resized.bestQuality(within: budget) {
        case .fits(let encoded): return produce(encoded, lossless: false, image: resized.image)
        case .failed(let message): return failure(message)
        case .tooLarge:
            return failure("Couldn't get under \(ByteCountFormatter.string(fromByteCount: budget, countStyle: .file)).")
        }
    }

    /// Writes the rendered pixels once in the form the format's encoder reads,
    /// then encodes at any quality.
    final class Encoder {
        let context: EngineContext
        let format: ImageFormat
        let image: CGImage
        private var input: URL?
        private var rgba: (data: Data, width: Int, height: Int)?
        private var icc: URL?
        var lastError = "The encoder failed."

        init(context: EngineContext, format: ImageFormat, image: CGImage) throws {
            self.context = context
            self.format = format
            self.image = image
            // sRGB is what every decoder assumes without a profile; embedding it
            // would cost about 3 KB, which matters for small sizes.
            let analysis = context.analysis
            let isSRGB = analysis.colorProfileName.map { $0.lowercased().contains("srgb") } ?? true
            if analysis.hasEmbeddedProfile && !isSRGB, let data = image.colorSpace?.copyICCData() as Data? {
                let url = context.scratchURL("profile.icc")
                try data.write(to: url)
                icc = url
            }
            switch format {
            case .jpeg:
                input = try Self.writePPM(image, to: context.scratchURL("pixels.ppm"))
            case .webp:
                rgba = ImageIOEngine.rgbaData(image)
                if let rgba {
                    let url = context.scratchURL("pixels.rgba")
                    try rgba.data.write(to: url)
                    input = url
                }
            case .png, .jxl:
                input = try Self.writePNG(image, to: context.scratchURL("pixels.png"))
            default:
                break
            }
        }

        /// Quality bounds of the search (PNG: palette colors). Below the floor,
        /// smaller dimensions look better than fewer colors or heavier compression.
        var qualityRange: ClosedRange<Int> { format == .png ? 32...256 : 30...95 }
        /// Quality aimed for when the image has to be made smaller.
        var resizeQuality: Int { format == .png ? 128 : 75 }

        /// Lossless output is tried first only where it can be the smallest, and
        /// only when it has a chance (lossless rewrites rarely save over 2/3).
        var losslessCanWin: Bool {
            guard context.analysis.fileSize <= budgetHint * 3 else { return false }
            switch format {
            case .png: return true
            case .webp, .jxl: return [.png, .gif, .tiff].contains(context.analysis.format)
            default: return false
            }
        }
        var budgetHint: Int64 = .max

        enum Search {
            case fits(Encoded)
            case tooLarge
            case failed(String)
        }

        /// The highest quality whose output fits (binary search, about seven encodes).
        func bestQuality(within budget: Int64) async throws -> Search {
            let range = qualityRange
            guard let ceiling = try await encode(quality: range.upperBound) else { return .failed(lastError) }
            if ceiling.size <= budget { return .fits(ceiling) }
            try? FileManager.default.removeItem(at: ceiling.url)
            guard let floor = try await encode(quality: range.lowerBound) else { return .failed(lastError) }
            guard floor.size <= budget else {
                try? FileManager.default.removeItem(at: floor.url)
                return .tooLarge
            }
            var best = floor
            var low = range.lowerBound, high = range.upperBound
            while high - low > 1 {
                try Task.checkCancellation()
                let middle = (low + high) / 2
                guard let attempt = try await encode(quality: middle) else { break }
                if attempt.size <= budget {
                    try? FileManager.default.removeItem(at: best.url)
                    best = attempt
                    low = middle
                } else {
                    try? FileManager.default.removeItem(at: attempt.url)
                    high = middle
                }
            }
            return .fits(best)
        }

        /// - Parameter quality: nil for lossless.
        func encode(quality: Int?) async throws -> Encoded? {
            let output = context.candidateURL("fit-\(format.rawValue)-\(quality.map(String.init) ?? "lossless")", format: format)
            let settings = context.settings
            let attempt: CandidateAttempt
            switch format {
            case .jpeg:
                guard let input, let quality else { return nil }
                var arguments = ["-quality", String(quality)]
                if let icc { arguments += ["-icc", icc.path] }
                arguments += ["-outfile", output.path, input.path]
                attempt = try await context.runEngine(.cjpeg, arguments: arguments, output: output, outputFormat: .jpeg,
                                                      label: "fit", isLossy: true)
                if case .produced = attempt, let size = try transplantMetadata(onto: output) {
                    return Encoded(url: output, size: size, quality: quality)
                }
            case .webp:
                guard let input, let rgba else { return nil }
                var arguments = ["encode"]
                arguments += quality.map { ["--quality", String($0)] } ?? ["--lossless", "--effort", "6", "--exact"]
                arguments += ["--width", String(rgba.width), "--height", String(rgba.height)]
                if let icc { arguments += ["--icc", icc.path] }
                arguments += ["--json", input.path, output.path]
                attempt = try await context.runEngine(.webp, arguments: arguments, output: output, outputFormat: .webp,
                                                      label: "fit", isLossy: quality != nil)
            case .jxl:
                guard let input else { return nil }
                var arguments = ["encode", "--effort", JXLEngine.effortArgument(settings.effort)]
                arguments += quality.map { ["--distance", String(format: "%.3f", JXLSettings(quality: $0).distance)] } ?? ["--lossless"]
                arguments += [input.path, output.path]
                attempt = try await context.runEngine(.jxl, arguments: arguments, output: output, outputFormat: .jxl,
                                                      label: "fit", isLossy: quality != nil)
            case .png:
                guard let input else { return nil }
                var arguments = quality.map { ["quantize", "--quality", "0-100", "--max-colors", String($0)] } ?? ["optimize"]
                // The search runs many encodes; fast effort keeps it quick.
                let effort = quality == nil ? settings.effort : .fast
                arguments += ["--effort", effort.engineArgument, "--json", input.path, output.path]
                attempt = try await context.runEngine(quality == nil ? .pngLossless : .pngQuantize, arguments: arguments,
                                                      output: output, outputFormat: .png, label: "fit",
                                                      isLossy: quality != nil)
            case .heic, .avif:
                guard let quality,
                      let destination = CGImageDestinationCreateWithURL(output as CFURL, format.imageIOType as CFString, 1, nil)
                else { return nil }
                CGImageDestinationAddImage(destination, image,
                                           [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100] as CFDictionary)
                guard CGImageDestinationFinalize(destination), let size = try? FileSnapshot.size(of: output) else {
                    lastError = "ImageIO couldn't write \(format.displayName)."
                    return nil
                }
                return Encoded(url: output, size: size, quality: quality)
            default:
                return nil
            }
            switch attempt {
            case .produced(let candidate):
                return Encoded(url: candidate.url, size: candidate.byteCount, quality: quality)
            case .failed(let report):
                lastError = report.detail ?? lastError
                return nil
            }
        }

        /// Carries the metadata the policy keeps onto a JPEG (the encoder wrote
        /// none). Pixels are upright, so the orientation flag is dropped.
        private func transplantMetadata(onto url: URL) throws -> Int64? {
            if JPEGEngine.metadataMode(for: context.policy) == .minimal {
                // Same as the JPEG optimizer: at most a minimal EXIF block with the
                // copyright and artist, when those are kept.
                guard context.policy.keeps(.copyrightAndAuthorship), context.analysis.format == .jpeg,
                      let source = try? JPEGSegments(data: Data(contentsOf: context.workingCopy, options: .mappedIfSafe)),
                      let exif = source.segments(of: .exif).first.flatMap({ ExifSummary(app1Payload: $0.payload) }),
                      let segment = ExifSummary.minimalJPEGSegment(orientation: nil, copyright: exif.copyright, artist: exif.artist)
                else { return try FileSnapshot.size(of: url) }
                try JPEGSegments.rewrite(Data(contentsOf: url), inserting: [segment], removing: []).write(to: url)
                return try FileSnapshot.size(of: url)
            }
            guard let original = CGImageSourceCreateWithURL(context.workingCopy as CFURL, nil),
                  let metadata = MetadataFilter.filteredMetadata(from: original, policy: context.policy, dropOrientation: true),
                  let mutable = CGImageMetadataCreateMutableCopy(metadata),
                  let encoded = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return try FileSnapshot.size(of: url)
            }
            for tag in ["exif:PixelXDimension", "exif:PixelYDimension", "tiff:ImageWidth", "tiff:ImageLength"] {
                CGImageMetadataRemoveTagWithPath(mutable, nil, tag as CFString)
            }
            let output = context.scratchURL("fit-metadata.jpg")
            guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { return try FileSnapshot.size(of: url) }
            var options: [CFString: Any] = [kCGImageDestinationMetadata: mutable, kCGImageDestinationMergeMetadata: false]
            if context.policy.removes(.location) { options[kCGImageMetadataShouldExcludeGPS] = true }
            guard CGImageDestinationCopyImageSource(destination, encoded, options as CFDictionary, nil) else {
                return try FileSnapshot.size(of: url)
            }
            // Keep the metadata copy only if the compressed image data is untouched.
            let before = try JPEGSegments.scanData(of: Data(contentsOf: url))
            let after = try JPEGSegments.scanData(of: Data(contentsOf: output))
            guard before == after else { return try FileSnapshot.size(of: url) }
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: output, to: url)
            return try FileSnapshot.size(of: url)
        }

        /// Binary PPM (RGB, 8-bit) for cjpeg. Transparency is flattened onto white.
        static func writePPM(_ image: CGImage, to url: URL) throws -> URL? {
            let width = image.width, height = image.height
            let space = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let pixels = context.data else { return nil }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var data = Data("P6\n\(width) \(height)\n255\n".utf8)
            data.reserveCapacity(data.count + width * height * 3)
            let source = pixels.bindMemory(to: UInt8.self, capacity: width * height * 4)
            var row = [UInt8](repeating: 0, count: width * 3)
            for y in 0..<height {
                let base = y * width * 4
                for x in 0..<width {
                    row[x * 3] = source[base + x * 4]
                    row[x * 3 + 1] = source[base + x * 4 + 1]
                    row[x * 3 + 2] = source[base + x * 4 + 2]
                }
                data.append(contentsOf: row)
            }
            try data.write(to: url)
            return url
        }

        static func writePNG(_ image: CGImage, to url: URL) throws -> URL? {
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? url : nil
        }
    }
}

/// Pixel size of a result that was made smaller to fit a target size.
public struct TargetPixelSize: Sendable, Hashable {
    public var width: Int
    public var height: Int
}
