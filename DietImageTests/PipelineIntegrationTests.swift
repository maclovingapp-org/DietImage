import CoreGraphics
import Foundation
import ImageIO
@testable import DietImageKit
import Testing
import UniformTypeIdentifiers

@Suite("Engines are bundled and valid", .serialized)
struct EngineAvailabilityTests {
    @Test func allExecutableEnginesValidate() async {
        for engine in EngineID.allCases where engine.executableName != nil {
            let status = await TestEnvironment.registry.status(for: engine)
            #expect(status.isUsable, "\(engine.rawValue): \(status.summary)")
        }
        let checker = try? await TestEnvironment.registry.requireHelper(EngineRegistry.jpegVerifierName)
        #expect(checker != nil)
    }
}

@Suite("JPEG pipeline", .serialized)
struct JPEGPipelineTests {
    @Test(arguments: [false, true])
    func losslessKeepsCoefficientsAndRemovesPrivateMetadata(progressive: Bool) async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: progressive ? "progressive.jpg" : "baseline.jpg")
        try FixtureFactory.jpeg(url, width: 900, height: 600, progressive: progressive, metadata: true)
        let reference = directory.appending(path: "reference.jpg")
        try FileManager.default.copyItem(at: url, to: reference)
        let outcome = try await TestEnvironment.run(url)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(outcome.isOptimized, "\(outcome)")
        #expect(!result.wasLossy)
        #expect(result.finalSize < result.originalSize)
        #expect(result.finalSize == (try FileSnapshot.size(of: url)), "Final size must be read from disk")
        let checker = try await TestEnvironment.registry.requireHelper(EngineRegistry.jpegVerifierName)
        let comparison = try await ProcessRunner.run(ProcessRequest(executable: checker, arguments: ["compare", reference.path, url.path]))
        #expect(comparison.succeeded, "DCT coefficients must be identical: \(comparison.stdoutText)")
        let present = MetadataFilter.presentCategories(at: url, format: .jpeg)
        #expect(!present.contains(.location))
        #expect(!present.contains(.cameraDetails))
    }

    @Test func privacyPolicyKeepsCopyrightAndRemovesLocation() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "privacy.jpg")
        try FixtureFactory.jpeg(url, metadata: true)
        let outcome = try await TestEnvironment.run(url, metadata: .privacy)
        #expect(outcome.isOptimized, "\(outcome)")
        let properties = TestEnvironment.properties(url)
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        #expect(tiff[kCGImagePropertyTIFFCopyright] as? String == "© Fixture Author")
        #expect(tiff[kCGImagePropertyTIFFMake] == nil)
    }

    @Test func keepAllMetadataPreservesEverything() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "keep.jpg")
        try FixtureFactory.jpeg(url, metadata: true)
        let before = MetadataFilter.presentCategories(at: url, format: .jpeg)
        _ = try await TestEnvironment.run(url, metadata: .keepAll)
        let after = MetadataFilter.presentCategories(at: url, format: .jpeg)
        #expect(before.isSubset(of: after.union([.embeddedThumbnails])))
        #expect(after.contains(.location))
    }

    @Test func orientationAndWideGamutProfileArePreserved() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "p3-rotated.jpg")
        try FixtureFactory.jpeg(url, width: 640, height: 480, orientation: 6, space: FixtureFactory.displayP3)
        let profile = TestEnvironment.properties(url)[kCGImagePropertyProfileName] as? String
        let outcome = try await TestEnvironment.run(url)
        #expect(outcome.isOptimized, "\(outcome)")
        let after = TestEnvironment.properties(url)
        #expect(after[kCGImagePropertyOrientation] as? Int == 6)
        #expect(after[kCGImagePropertyProfileName] as? String == profile)
    }

    @Test func orientationNormalizationRotatesPixelsLosslessly() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "rotate.jpg")
        try FixtureFactory.jpeg(url, width: 640, height: 480, orientation: 6)
        var policy = MetadataPolicy.standard
        policy.orientation = .normalize
        let outcome = try await TestEnvironment.run(url, metadata: policy)
        #expect(outcome.isOptimized, "\(outcome)")
        let properties = TestEnvironment.properties(url)
        #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 480)
    }

    @Test func lossyIsExplicitMarkedAndMeetsThreshold() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "lossy.jpg")
        try FixtureFactory.jpeg(url, width: 1200, height: 900, quality: 0.98)
        let outcome = try await TestEnvironment.run(url, preset: .balanced)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.wasLossy)
        #expect((result.similarity ?? 0) >= OptimizationPreset.balanced.settings.minimumSimilarity)
        #expect(result.finalSize < result.originalSize / 2)
    }

    @Test func truncatedAndCorruptFilesFailWithoutTouchingThem() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let good = directory.appending(path: "good.jpg")
        try FixtureFactory.jpeg(good)
        let truncated = directory.appending(path: "truncated.jpg")
        try Data(contentsOf: good).prefix(4000).write(to: truncated)
        let hash = try TestEnvironment.sha(truncated)
        let outcome = try await TestEnvironment.run(truncated)
        #expect(outcome.isFailed, "\(outcome)")
        #expect(try TestEnvironment.sha(truncated) == hash)
        let junk = directory.appending(path: "junk.jpg")
        try Data("definitely not a jpeg".utf8).write(to: junk)
        #expect(try await TestEnvironment.run(junk).isSkipped)
    }

    @Test func secondaryImagesAreProtectedByDefault() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "mpf.jpg")
        try FixtureFactory.jpeg(url)
        var data = try Data(contentsOf: url)
        // Append a second JPEG after EOI, like an HDR gain map or MPF image.
        data.append(try Data(contentsOf: url))
        try data.write(to: url)
        let outcome = try await TestEnvironment.run(url)
        guard case .skipped(.secondaryImagesPresent, _) = outcome else {
            Issue.record("Expected secondaryImagesPresent skip, got \(outcome)")
            return
        }
    }

    @Test func wrongExtensionIsSniffedAndSavedWithCorrectExtension() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "actually.png")
        try FixtureFactory.jpeg(url)
        let outcome = try await TestEnvironment.run(url, mode: .saveBeside)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.analysis.format == .jpeg)
        #expect(result.outputURL.lastPathComponent == "actually.min.jpg")
    }
}

@Suite("PNG pipeline", .serialized)
struct PNGPipelineTests {
    @Test func alphaImageStaysPixelIdentical() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "alpha.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 300, height: 300, seed: 9, alpha: true), url)
        let reference = directory.appending(path: "reference.png")
        try FileManager.default.copyItem(at: url, to: reference)
        let outcome = try await TestEnvironment.run(url)
        #expect(outcome.isOptimized, "\(outcome)")
        #expect(TestEnvironment.pixelsEqual(reference, url))
    }

    @Test func paletteAnd16BitAndScreenshotAreLossless() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let palette = directory.appending(path: "palette.png")
        try FixtureFactory.png(FixtureFactory.palette(width: 200, height: 100), palette)
        let deep = directory.appending(path: "deep.png")
        try FixtureFactory.png16(deep)
        let screenshot = directory.appending(path: "shot.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 640, height: 400), screenshot)
        for url in [palette, deep, screenshot] {
            let reference = directory.appending(path: "ref-" + url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: reference)
            let outcome = try await TestEnvironment.run(url)
            #expect(outcome.isOptimized, "\(url.lastPathComponent): \(outcome)")
            #expect(TestEnvironment.pixelsEqual(reference, url), "\(url.lastPathComponent) pixels changed")
        }
        #expect((TestEnvironment.properties(deep)[kCGImagePropertyDepth] as? Int) == 16)
    }

    @Test func ancillaryChunksFollowPolicy() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "text.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 320, height: 200), url,
                               textChunks: [("Software", "Editor"), ("Copyright", "© Owner")])
        var copyright = MetadataPolicy.standard
        copyright.removedCategories.remove(.copyrightAndAuthorship)
        _ = try await TestEnvironment.run(url, metadata: copyright)
        let chunks = try PNGChunks(data: try Data(contentsOf: url))
        let keywords = chunks.chunks.compactMap(PNGChunks.textKeyword)
        #expect(keywords == ["Copyright"])
        #expect(!chunks.chunks.contains { $0.type == "tIME" })
    }

    @Test func iccProfileIsKept() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "p3.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 200, height: 150, seed: 3, space: FixtureFactory.displayP3), url)
        let profile = TestEnvironment.properties(url)[kCGImagePropertyProfileName] as? String
        #expect(profile != nil)
        _ = try await TestEnvironment.run(url)
        #expect(TestEnvironment.properties(url)[kCGImagePropertyProfileName] as? String == profile)
    }

    @Test func lossyQuantizationIsMarked() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "quant.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 400, height: 300, seed: 5, alpha: true), url)
        let outcome = try await TestEnvironment.run(url, preset: .balanced)
        let result = try #require(TestEnvironment.result(outcome))
        if result.wasLossy {
            #expect((result.similarity ?? 0) >= OptimizationPreset.balanced.settings.minimumSimilarity)
            #expect(result.candidates.contains { $0.engine == .pngQuantize && $0.verdict == .selected })
        }
        #expect(result.finalSize <= result.originalSize)
    }

    @Test func animatedPNGKeepsEveryFrame() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "anim.png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 4, nil) else {
            Issue.record("APNG writer unavailable")
            return
        }
        for index in 0..<4 {
            let frame = FixtureFactory.photo(width: 64, height: 64, seed: UInt64(index + 1))
            CGImageDestinationAddImage(destination, frame, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        let data = try Data(contentsOf: url)
        var chunks = FixtureFactory.makePNGChunk("tEXt", Data("Comment\0hello".utf8))
        chunks.append(FixtureFactory.makePNGChunk("tIME", Data([0x07, 0xEA, 1, 1, 0, 0, 0])))
        var withText = data
        withText.insert(contentsOf: chunks, at: 33)
        try withText.write(to: url)
        let outcome = try await TestEnvironment.run(url)
        #expect(outcome.isOptimized, "\(outcome)")
        #expect(TestEnvironment.frameCount(url) == 4)
    }
}

@Suite("GIF pipeline", .serialized)
struct GIFPipelineTests {
    @Test func animationFramesTimingAndLoopArePreserved() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "anim.gif")
        try FixtureFactory.animatedGIF(url, frames: 10, loopCount: 3, delay: 0.07)
        let reference = directory.appending(path: "reference.gif")
        try FileManager.default.copyItem(at: url, to: reference)
        let outcome = try await TestEnvironment.run(url)
        #expect(outcome.isOptimized || outcome.isAlreadyOptimal, "\(outcome)")
        let source = CGImageSourceCreateWithURL(reference as CFURL, nil)!
        let output = CGImageSourceCreateWithURL(url as CFURL, nil)!
        #expect(CGImageSourceGetCount(output) == 10)
        #expect(ImageInspector.frameDelays(source: source, format: .gif) == ImageInspector.frameDelays(source: output, format: .gif))
        #expect(ImageInspector.loopCount(source: source, format: .gif) == ImageInspector.loopCount(source: output, format: .gif))
        for index in 0..<10 {
            let a = CGImageSourceCreateImageAtIndex(source, index, nil)!
            let b = CGImageSourceCreateImageAtIndex(output, index, nil)!
            #expect(PixelComparison.compare(a, b, preferSixteenBit: true)?.maximum == 0, "frame \(index)")
        }
    }

    @Test func staticGIFAlreadyOptimalLeavesFileUntouched() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "static.gif")
        try FixtureFactory.animatedGIF(url, frames: 1, width: 8, height: 8)
        let hash = try TestEnvironment.sha(url)
        let outcome = try await TestEnvironment.run(url)
        if outcome.isAlreadyOptimal { #expect(try TestEnvironment.sha(url) == hash) }
        #expect(!outcome.isFailed)
    }
}

@Suite("SVG pipeline", .serialized)
struct SVGPipelineTests {
    @Test func minifiesAndRendersIdentically() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "icon.svg")
        try FixtureFactory.svgIcon.write(to: url, atomically: true, encoding: .utf8)
        let original = try Data(contentsOf: url)
        let outcome = try await TestEnvironment.run(url)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(outcome.isOptimized)
        let minified = try String(contentsOf: url, encoding: .utf8)
        #expect(!minified.contains("inkscape"))
        #expect(!minified.contains("sodipodi"))
        #expect(!minified.contains("<!--"))
        #expect(!minified.contains("<metadata"))
        #expect(minified.contains("<text"))
        #expect(minified.contains("mask=\"url(#m1)\""))
        #expect(result.finalSize < Int64(original.count))
        let before = try #require(PixelComparison.renderSVG(original))
        let after = try #require(PixelComparison.renderSVG(try Data(contentsOf: url)))
        #expect((PixelComparison.compare(before, after, space: FixtureFactory.sRGB, preferSixteenBit: false)?.maximum ?? 99)
                <= CandidateValidator.svgLosslessMaximumDifference)
    }

    @Test func externalReferencesAreSkippedAndMalformedFails() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let external = directory.appending(path: "external.svg")
        try FixtureFactory.svgExternal.write(to: external, atomically: true, encoding: .utf8)
        guard case .skipped(.externalReferences, _) = try await TestEnvironment.run(external) else {
            Issue.record("external references must be skipped")
            return
        }
        let malformed = directory.appending(path: "malformed.svg")
        try FixtureFactory.svgMalformed.write(to: malformed, atomically: true, encoding: .utf8)
        #expect(try await TestEnvironment.run(malformed).isFailed)
    }

    @Test func entityDeclarationsAreRefused() {
        let bomb = "<?xml version=\"1.0\"?><!DOCTYPE svg [<!ENTITY a \"aaaa\">]><svg xmlns=\"http://www.w3.org/2000/svg\">&a;</svg>"
        #expect(throws: SVGMinifier.MinifyError.entityDeclarations) { try SVGMinifier.parse(Data(bomb.utf8)) }
    }

    @Test func numberAndColorMinificationIsExact() {
        #expect(SVGMinifier.trimNumber("0.500") == ".5")
        #expect(SVGMinifier.trimNumber("-0.50") == "-.5")
        #expect(SVGMinifier.trimNumber("+10.0") == "10")
        #expect(SVGMinifier.trimNumber("1e-3") == "1e-3")
        #expect(SVGMinifier.shortenColor("#FFFFFF") == "#fff")
        #expect(SVGMinifier.shortenColor("rgb(255, 0, 0)") == "red")
        #expect(SVGMinifier.minifyPathData("M 10.00 20.50 L -5 .5 Z", precision: nil) == "M10 20.5L-5 .5Z")
        #expect(SVGMinifier.minifyPathData("M0 0 A 1 1 0 00 1 1", precision: nil) == "M0 0 A 1 1 0 00 1 1")
        #expect(SVGMinifier.minifyPathData("M 1.23456 2", precision: 2) == "M1.23 2")
    }
}

@Suite("WebP, HEIC, AVIF and TIFF pipelines", .serialized)
struct ModernFormatTests {
    @Test func losslessWebPIsRecompressedExactly() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "lossless.webp")
        try await TestEnvironment.makeWebP(url, lossless: true)
        let reference = directory.appending(path: "reference.webp")
        try FileManager.default.copyItem(at: url, to: reference)
        let outcome = try await TestEnvironment.run(url, effort: .normal)
        #expect(outcome.isOptimized || outcome.isAlreadyOptimal, "\(outcome)")
        #expect(TestEnvironment.pixelsEqual(reference, url))
    }

    @Test func lossyWebPIsOnlyReencodedWhenLossyAllowed() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "lossy.webp")
        try await TestEnvironment.makeWebP(url, lossless: false)
        let lossless = try await TestEnvironment.run(url)
        if let result = TestEnvironment.result(lossless) { #expect(!result.wasLossy) }
        let balanced = try await TestEnvironment.run(url, preset: .balanced)
        #expect(!balanced.isFailed, "\(balanced)")
    }

    @Test func heicAndAVIFNeedLossyAndReencodeWhenAllowed() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let heic = directory.appending(path: "photo.heic")
        try FixtureFactory.heic(heic, quality: 0.98)
        guard case .skipped(.noLosslessOptimizer(.heic), _) = try await TestEnvironment.run(heic) else {
            Issue.record("HEIC must be skipped under Lossless")
            return
        }
        let outcome = try await TestEnvironment.run(heic, preset: .balanced)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(outcome.isOptimized, "\(outcome)")
        #expect(result.wasLossy)
        #expect(TestEnvironment.properties(heic)[kCGImagePropertyProfileName] as? String != nil)

        let avif = directory.appending(path: "photo.avif")
        try FixtureFactory.avif(avif, quality: 0.98)
        let avifOutcome = try await TestEnvironment.run(avif, preset: .balanced)
        #expect(!avifOutcome.isFailed, "\(avifOutcome)")
    }

    @Test func multiPageTIFFIsLosslessAndKeepsPages() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "scan.tiff")
        try FixtureFactory.tiff(url, pages: 3)
        let reference = directory.appending(path: "reference.tiff")
        try FileManager.default.copyItem(at: url, to: reference)
        let outcome = try await TestEnvironment.run(url)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.finalSize < result.originalSize / 4)
        #expect(TestEnvironment.frameCount(url) == 3)
        let a = CGImageSourceCreateWithURL(reference as CFURL, nil)!, b = CGImageSourceCreateWithURL(url as CFURL, nil)!
        for page in 0..<3 {
            #expect(PixelComparison.compare(CGImageSourceCreateImageAtIndex(a, page, nil)!, CGImageSourceCreateImageAtIndex(b, page, nil)!,
                                            preferSixteenBit: true)?.maximum == 0)
        }
    }

    @Test func conversionToWebPOnlyInSaveBeside() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "shot.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 400, height: 300), url)
        guard case .skipped(.conversionNotAllowedInReplaceMode, _) = try await TestEnvironment.run(url, conversion: .webp) else {
            Issue.record("Conversion must not replace originals")
            return
        }
        let outcome = try await TestEnvironment.run(url, mode: .saveBeside, conversion: .webp)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.outputFormat == .webp)
        #expect(result.outputURL.pathExtension == "webp")
        #expect(FormatSniffer.sniff(url: result.outputURL) == .format(.webp))
        #expect(TestEnvironment.pixelsEqual(url, result.outputURL))
    }
}

@Suite("JPEG XL pipeline", .serialized)
struct JXLPipelineTests {
    @Test func jpegConvertsToJXLWithVerifiedReconstruction() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "photo.jpg")
        try FixtureFactory.jpeg(url, width: 900, height: 600, metadata: true)
        let outcome = try await TestEnvironment.run(url, mode: .saveBeside, conversion: .jxl)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(!result.wasLossy)
        #expect(result.outputFormat == .jxl, "\(result.candidates.map { "\($0.label): \($0.verdict) \($0.detail ?? "")" })")
        #expect(result.outputURL.pathExtension == "jxl")
        #expect(FormatSniffer.sniff(url: result.outputURL) == .format(.jxl))
        #expect(result.finalSize < result.originalSize)
        #expect(TestEnvironment.properties(result.outputURL)[kCGImagePropertyGPSDictionary] == nil, "Location must follow the policy")

        let keep = try TestEnvironment.temporaryDirectory("jxl-keep").appending(path: "photo.jpg")
        try FileManager.default.copyItem(at: url, to: keep)
        let kept = try #require(TestEnvironment.result(try await TestEnvironment.run(keep, metadata: .keepAll, mode: .saveBeside,
                                                                                      conversion: .jxl)))
        #expect(TestEnvironment.properties(kept.outputURL)[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func pngConvertsLosslesslyAndJXLRecompressesExactly() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let png = directory.appending(path: "shot.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 400, height: 300), png)
        let converted = try #require(TestEnvironment.result(try await TestEnvironment.run(png, mode: .saveBeside, conversion: .jxl)))
        #expect(converted.outputFormat == .jxl)
        #expect(TestEnvironment.pixelsEqual(png, converted.outputURL))

        let jxl = directory.appending(path: "copy.jxl")
        try FileManager.default.copyItem(at: converted.outputURL, to: jxl)
        let outcome = try await TestEnvironment.run(jxl, effort: .extra)
        #expect(!outcome.isFailed, "\(outcome)")
        if let result = TestEnvironment.result(outcome) { #expect(!result.wasLossy) }
        #expect(TestEnvironment.pixelsEqual(png, jxl))
    }

    @Test func lossyJXLOnlyWhenLossyAllowed() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let jpeg = directory.appending(path: "photo.jpg")
        try FixtureFactory.jpeg(jpeg, width: 900, height: 600, quality: 0.98)
        let converted = try #require(TestEnvironment.result(try await TestEnvironment.run(jpeg, mode: .saveBeside, conversion: .jxl)))
        let jxl = directory.appending(path: "photo-copy.jxl")
        try FileManager.default.copyItem(at: converted.outputURL, to: jxl)
        let lossless = try await TestEnvironment.run(jxl)
        if let result = TestEnvironment.result(lossless) { #expect(!result.wasLossy) }
        let outcome = try await TestEnvironment.run(jxl, preset: .balanced)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(outcome.isOptimized, "\(outcome)")
        #expect(result.wasLossy)
        #expect(FormatSniffer.sniff(url: jxl) == .format(.jxl))
    }
}

@Suite("Target file size and output format", .serialized)
struct TargetSizeTests {
    @Test func photoFitsUnderTheSizeAtFullResolution() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "photo.jpg")
        try FixtureFactory.jpeg(url, width: 1600, height: 1200, quality: 0.95, metadata: true)
        let budget: Int64 = 150_000
        let outcome = try await TestEnvironment.run(url, targetBytes: budget)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(outcome.isOptimized, "\(outcome)")
        #expect(result.finalSize <= budget)
        #expect(result.finalSize > budget * 7 / 10, "Should use most of the budget for quality")
        #expect(result.outputFormat == .jpeg)
        #expect(TestEnvironment.properties(url)[kCGImagePropertyPixelWidth] as? Int == 1600)
        #expect(TestEnvironment.properties(url)[kCGImagePropertyGPSDictionary] == nil, "Metadata policy still applies")
    }

    @Test func tinyBudgetShrinksDimensions() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "big.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 1200, height: 900), url)
        let budget: Int64 = 2_000
        let outcome = try await TestEnvironment.run(url, mode: .saveBeside, conversion: .webp, targetBytes: budget)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.finalSize <= budget)
        #expect(result.outputFormat == .webp)
        let width = try #require(TestEnvironment.properties(result.outputURL)[kCGImagePropertyPixelWidth] as? Int)
        #expect(width < 1200, "\(result.candidates.map { $0.detail ?? "" })")
        let height = try #require(TestEnvironment.properties(result.outputURL)[kCGImagePropertyPixelHeight] as? Int)
        #expect(abs(Double(width) / Double(height) - 4.0 / 3.0) < 0.02, "Aspect ratio is kept")
    }

    @Test func rotatedPhotoIsWrittenUpright() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "rotated.jpg")
        try FixtureFactory.jpeg(url, width: 800, height: 600, quality: 0.95, orientation: 6)
        let outcome = try await TestEnvironment.run(url, mode: .saveBeside, conversion: .webp, targetBytes: 40_000)
        let result = try #require(TestEnvironment.result(outcome))
        let properties = TestEnvironment.properties(result.outputURL)
        // Orientation 6 displays 600 wide and 800 tall; WebP stores it upright.
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 600)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 800)
        #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    @Test func fileAlreadyUnderTheSizeIsOnlyOptimizedLosslessly() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "small.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        let outcome = try await TestEnvironment.run(url, preset: .smallest, targetBytes: 5_000_000)
        #expect(!outcome.isFailed, "\(outcome)")
        if let result = TestEnvironment.result(outcome) { #expect(!result.wasLossy) }
    }

    @Test func automaticFormatKeepsTheBestAndAnimatedIsSkipped() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "photo.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 800, height: 600), url)
        let outcome = try await TestEnvironment.run(url, mode: .saveBeside, automaticFormat: true, targetBytes: 60_000)
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.finalSize <= 60_000)
        #expect([ImageFormat.jpeg, .webp, .jxl, .png].contains(result.outputFormat))
        #expect(result.candidates.filter { $0.verdict == .selected }.count == 1)
        #expect(result.candidates.contains { $0.verdict == .lowerQuality })

        let gif = directory.appending(path: "anim.gif")
        try FixtureFactory.animatedGIF(gif)
        guard case .skipped(.animatedNotSupported, _) = try await TestEnvironment.run(gif, targetBytes: 1_000) else {
            Issue.record("Animated images can't be fitted to a size")
            return
        }
    }

    @Test func formatChangeIsNotAppliedWhenReplacing() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "shot.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        guard case .skipped(.conversionNotAllowedInReplaceMode, _) = try await TestEnvironment.run(url, automaticFormat: true) else {
            Issue.record("Automatic format must not replace originals")
            return
        }
    }
}

@Suite("File safety", .serialized)
struct FileSafetyTests {
    @Test func replaceSafelyKeepsRecoverableOriginalAndRevertIsByteExact() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "photo.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 500, height: 300), url)
        let originalHash = try TestEnvironment.sha(url)
        let store = try TestEnvironment.recoveryStore()
        let outcome = try await TestEnvironment.run(url, pipeline: try TestEnvironment.pipeline(recovery: store))
        let result = try #require(TestEnvironment.result(outcome))
        let recordID = try #require(result.recoveryRecordID)
        let record = try #require(await store.record(recordID))
        #expect(record.status == .committed)
        #expect(try TestEnvironment.sha(url) != originalHash)
        try await AtomicFileCommitter(recoveryStore: store).revert(record: record, destination: url)
        #expect(try TestEnvironment.sha(url) == originalHash)
    }

    @Test func preservesPermissionsDatesAndTags() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "tagged.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        chmod(url.path, 0o640)
        let old = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: old, .creationDate: old], ofItemAtPath: url.path)
        var tagged = url
        var values = URLResourceValues()
        values.tagNames = ["Blue"]
        try tagged.setResourceValues(values)
        let outcome = try await TestEnvironment.run(url)
        #expect(outcome.isOptimized, "\(outcome)")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o640)
        #expect((attributes[.modificationDate] as? Date) == old)
        #expect((attributes[.creationDate] as? Date) == old)
        #expect(try url.resourceValues(forKeys: [.tagNamesKey]).tagNames == ["Blue"])
    }

    @Test func readOnlyAndLockedFilesAreRefusedUntouched() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let readOnly = directory.appending(path: "readonly.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), readOnly)
        chmod(readOnly.path, 0o444)
        let hash = try TestEnvironment.sha(readOnly)
        guard case .failed(let failure, _) = try await TestEnvironment.run(readOnly) else {
            Issue.record("read-only file must fail")
            return
        }
        #expect(failure.kind == .readOnly)
        #expect(try TestEnvironment.sha(readOnly) == hash)

        let locked = directory.appending(path: "locked.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), locked)
        chflags(locked.path, UInt32(UF_IMMUTABLE))
        defer { chflags(locked.path, 0) }
        guard case .failed(let lockedFailure, _) = try await TestEnvironment.run(locked) else {
            Issue.record("locked file must fail")
            return
        }
        #expect(lockedFailure.kind == .locked)
        // Save Beside still works for a read-only original.
        chmod(readOnly.path, 0o644)
        chmod(readOnly.path, 0o444)
        #expect(try await TestEnvironment.run(readOnly, mode: .saveBeside).isOptimized)
    }

    @Test(arguments: [HardlinkPolicy.updateAllLinks, .breakLink])
    func hardlinkSemantics(policy: HardlinkPolicy) async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "a.png")
        let link = directory.appending(path: "b.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        try FileManager.default.linkItem(at: url, to: link)
        let outcome = try await TestEnvironment.run(url, preservation: PreservationOptions(hardlinks: policy))
        let result = try #require(TestEnvironment.result(outcome))
        if policy == .updateAllLinks {
            #expect(try TestEnvironment.sha(url) == TestEnvironment.sha(link))
            #expect(FileSnapshot.identity(of: url) == FileSnapshot.identity(of: link))
        } else {
            #expect(try TestEnvironment.sha(url) != TestEnvironment.sha(link))
            #expect(result.warnings.contains { $0.kind == .hardlinkBroken })
        }
    }

    @Test func unicodeAndLongNamesAndExportMirroring() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let source = directory.appending(path: "in/Café ☕️ 日本/deep", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let long = source.appending(path: String(repeating: "long-name-", count: 20) + ".jpg")
        try FixtureFactory.jpeg(long, width: 200, height: 150)
        let exportRoot = directory.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        let outcome = try await TestEnvironment.run(long, mode: .exportToFolder, exportRoot: exportRoot,
                                                    relativeDirectory: "Café ☕️ 日本/deep")
        let result = try #require(TestEnvironment.result(outcome))
        #expect(result.outputURL.path.hasPrefix(exportRoot.path + "/Café ☕️ 日本/deep/"))
        #expect(FileManager.default.fileExists(atPath: long.path))
    }

    @Test func noCandidateLargerThanSourceIsAccepted() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "tiny.png")
        try FixtureFactory.png(FixtureFactory.palette(width: 8, height: 8), url)
        _ = try await TestEnvironment.run(url) // First pass optimizes.
        let hash = try TestEnvironment.sha(url)
        let size = try FileSnapshot.size(of: url)
        let second = try await TestEnvironment.run(url)
        if let result = TestEnvironment.result(second) {
            #expect(result.finalSize <= size)
            if second.isAlreadyOptimal { #expect(try TestEnvironment.sha(url) == hash) }
            for candidate in result.candidates where candidate.verdict == .selected {
                #expect((candidate.byteCount ?? 0) < size)
            }
        }
    }

    @Test func cacheSkipsKnownOptimalContent() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "cached.png")
        try FixtureFactory.png(FixtureFactory.palette(width: 8, height: 8), url)
        let cache = ResultCache(file: nil)
        let pipeline = try TestEnvironment.pipeline(cache: cache)
        _ = try await TestEnvironment.run(url, pipeline: pipeline)
        let second = try await TestEnvironment.run(url, pipeline: pipeline)
        guard second.isAlreadyOptimal else { return } // Only meaningful if the file was already optimal.
        let third = try await TestEnvironment.run(url, pipeline: pipeline)
        #expect(third.isAlreadyOptimal)
        #expect(await cache.hits >= 1)
    }

    @Test func interruptedCommitIsRestoredOnNextLaunch() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "crash.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 200, height: 100), url)
        let hash = try TestEnvironment.sha(url)
        let store = try TestEnvironment.recoveryStore()
        _ = try await store.capture(original: url, batchID: UUID(), expectedSHA256: hash)
        // Simulate a process killed mid-write: the destination is partial garbage.
        try Data(repeating: 0xAB, count: 50).write(to: url)
        let report = await InterruptedCommitRecovery.run(store: store) { _ in url }
        #expect(report.restored == 1)
        #expect(try TestEnvironment.sha(url) == hash)
        // A second run finds nothing to do.
        #expect(await InterruptedCommitRecovery.run(store: store) { _ in url } == InterruptedCommitRecovery.Report())
    }
}

@Suite("Cancellation", .serialized)
struct CancellationTests {
    @Test(arguments: [0, 20, 80, 200])
    func cancellingAtAnyStageLeavesOriginalIntact(delayMilliseconds: Int) async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "big.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 1600, height: 1200, seed: 17), url)
        let hash = try TestEnvironment.sha(url)
        let pipeline = try TestEnvironment.pipeline()
        let job = OptimizationJob(itemID: UUID(), sourceURL: url, batchID: UUID(),
                                  settings: TestEnvironment.settings(effort: .extra), output: OutputPlan(mode: .replaceSafely))
        let task = Task { await pipeline.run(job) }
        try await Task.sleep(for: .milliseconds(delayMilliseconds))
        task.cancel()
        let outcome = await task.value
        if outcome.isCancelled {
            #expect(try TestEnvironment.sha(url) == hash)
        } else {
            // It finished before cancellation; the result must be a valid image.
            #expect(TestEnvironment.decode(url) != nil)
        }
        // No partial files may be left beside the original.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != "big.png" }
        #expect(leftovers.isEmpty, "Unexpected files: \(leftovers)")
    }

    @Test func batchRunnerStopsQuickly() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        var jobs: [OptimizationJob] = []
        for index in 0..<6 {
            let url = directory.appending(path: "p\(index).png")
            try FixtureFactory.png(FixtureFactory.photo(width: 900, height: 700, seed: UInt64(index)), url)
            jobs.append(OptimizationJob(itemID: UUID(), sourceURL: url, batchID: UUID(), settings: TestEnvironment.settings(effort: .maximum),
                                        output: OutputPlan(mode: .saveBeside)))
        }
        let coordinator = OptimizationCoordinator(pipeline: try TestEnvironment.pipeline(),
                                                  resources: AdaptiveResourceController())
        let outcomes = LockedBox<[JobOutcome]>([])
        let batch = jobs
        let task = Task {
            await BatchRunner(coordinator: coordinator).run(batch) { _, outcome in outcomes.mutate { $0.append(outcome) } }
        }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        task.cancel()
        await task.value
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .seconds(3), "Batch cancellation took \(elapsed)")
        try await Task.sleep(for: .milliseconds(100))
        #expect(outcomes.value.count == jobs.count)
        #expect(await coordinator.activeCount == 0)
    }
}

@Suite("Folder scanning", .serialized)
struct FolderScanTests {
    func collect(_ root: URL, options: ScanOptions = ScanOptions()) async throws -> [ScannedFile] {
        var files: [ScannedFile] = []
        for try await event in FolderScan(root: root, options: options) {
            if case .files(let batch, _) = event { files.append(contentsOf: batch) }
        }
        return files
    }

    @Test func scansNestedFoldersWithRelativePaths() async throws {
        let root = try TestEnvironment.temporaryDirectory()
        try FileManager.default.createDirectory(at: root.appending(path: "a/b"), withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF]).write(to: root.appending(path: "top.jpg"))
        try Data([0xFF, 0xD8, 0xFF]).write(to: root.appending(path: "a/b/deep.jpg"))
        try Data("x".utf8).write(to: root.appending(path: "a/readme.txt"))
        try Data([0xFF, 0xD8, 0xFF]).write(to: root.appending(path: ".hidden.jpg"))
        let files = try await collect(root)
        #expect(Set(files.map(\.url.lastPathComponent)) == ["top.jpg", "deep.jpg"])
        #expect(files.first { $0.url.lastPathComponent == "deep.jpg" }?.relativeDirectory == "a/b")
        let withHidden = try await collect(root, options: ScanOptions(includeHiddenFiles: true))
        #expect(withHidden.count == 3)
        let shallow = try await collect(root, options: ScanOptions(maximumDepth: 0))
        #expect(shallow.map(\.url.lastPathComponent) == ["top.jpg"])
    }

    @Test func symlinkCyclesTerminate() async throws {
        let root = try TestEnvironment.temporaryDirectory()
        try FileManager.default.createDirectory(at: root.appending(path: "a"), withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF]).write(to: root.appending(path: "a/img.jpg"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "a/loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "alias.jpg"), withDestinationURL: root.appending(path: "a/img.jpg"))
        let followed = try await collect(root, options: ScanOptions(followSymbolicLinks: true))
        #expect(followed.count <= 2)
        let identities = Set(followed.map(\.identity))
        #expect(identities.count == 1, "symlinked duplicate must share identity")
        let unfollowed = try await collect(root)
        #expect(unfollowed.map(\.url.lastPathComponent) == ["img.jpg"])
    }

    @Test func packagesAreNotEnteredByDefault() async throws {
        let root = try TestEnvironment.temporaryDirectory()
        try FileManager.default.createDirectory(at: root.appending(path: "Thing.app/Contents"), withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF]).write(to: root.appending(path: "Thing.app/Contents/icon.png"))
        #expect(try await collect(root).isEmpty)
        #expect(try await collect(root, options: ScanOptions(descendIntoPackages: true)).count == 1)
    }

    @Test func duplicateDetectionUsesFileIdentity() throws {
        let root = try TestEnvironment.temporaryDirectory()
        let a = root.appending(path: "a.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: a)
        let hard = root.appending(path: "hard.jpg")
        try FileManager.default.linkItem(at: a, to: hard)
        let copy = root.appending(path: "copy.jpg")
        try FileManager.default.copyItem(at: a, to: copy)
        #expect(FileSnapshot.identity(of: a) == FileSnapshot.identity(of: hard))
        #expect(FileSnapshot.identity(of: a) == FileSnapshot.identity(of: URL(fileURLWithPath: root.path + "/./a.jpg")))
        #expect(FileSnapshot.identity(of: a) != FileSnapshot.identity(of: copy))
    }
}

@Suite("Command-line tool", .serialized)
struct CLITests {
    var tool: URL { TestEnvironment.productsDirectory.appending(path: "dietimage") }
    static let home = FileManager.default.temporaryDirectory
        .appending(path: "DietImageTests/cli-home-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)

    func run(_ arguments: [String]) async throws -> ProcessOutput {
        var request = ProcessRequest(executable: tool, arguments: arguments, timeout: .seconds(120),
                                     maximumCapturedBytes: 1 << 20)
        // The tool isn't sandboxed: without its own home it would add test files
        // to the recovery store and cache in the user's Library.
        request.additionalEnvironment = ["CFFIXED_USER_HOME": Self.home.path]
        return try await ProcessRunner.run(request)
    }

    @Test func versionHelpAndInvalidInput() async throws {
        let version = try await run(["--version"])
        #expect(version.succeeded)
        #expect(version.stdoutText.hasPrefix("dietimage "))
        #expect(try await run(["--help"]).stdoutText.contains("EXIT STATUS"))
        #expect(try await run(["--bogus"]).exitCode == 64)
        #expect(try await run(["/definitely/not/here.png"]).exitCode == 64)
    }

    @Test func headlessOptimizeWithJSONAndExitCodes() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), directory.appending(path: "a.png"))
        try FileManager.default.createDirectory(at: directory.appending(path: "sub"), withIntermediateDirectories: true)
        try FixtureFactory.jpeg(directory.appending(path: "sub/b.jpg"), width: 300, height: 200)
        let output = try await run(["optimize", "-r", "--json", "-q", "-m", "beside", directory.path])
        #expect(output.exitCode == 0, "\(output.stderrText)")
        let report = try #require(try JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any])
        #expect(report["totalItems"] as? Int == 2)
        #expect(report["succeeded"] as? Int == 2)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "a.min.png").path))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "sub/b.min.jpg").path))

        try Data("broken".utf8).write(to: directory.appending(path: "broken.png"))
        let truncated = directory.appending(path: "truncated.jpg")
        try Data(contentsOf: directory.appending(path: "sub/b.jpg")).prefix(500).write(to: truncated)
        let partial = try await run(["optimize", "-q", truncated.path, directory.appending(path: "a.png").path])
        #expect(partial.exitCode == 1)
        let failure = try await run(["optimize", "-q", truncated.path])
        #expect(failure.exitCode == 2)
    }

    @Test func exportModeMirrorsFolders() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let input = directory.appending(path: "in/x", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        try FixtureFactory.png(FixtureFactory.palette(width: 64, height: 32), input.appending(path: "p.png"))
        let output = directory.appending(path: "out")
        let result = try await run(["-r", "-q", "-o", output.path, directory.appending(path: "in").path])
        #expect(result.exitCode == 0, "\(result.stderrText)")
        #expect(FileManager.default.fileExists(atPath: output.appending(path: "x/p.png").path))
    }
}

@Suite("Per-format compression levels", .serialized)
struct PerFormatPipelineTests {
    @Test func eachFileUsesItsFormatsLevel() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        var levels = FormatCompression(all: .balanced)
        levels.png = .lossless
        levels.jpeg = .smallest
        var preset = OptimizationPreset.customDefaults
        preset.settings.perFormat = levels

        let png = directory.appending(path: "screen.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 800, height: 500), png)
        let pngOutcome = try await TestEnvironment.run(png, preset: preset)
        let pngResult = try #require(TestEnvironment.result(pngOutcome))
        #expect(!pngResult.wasLossy, "PNG is set to Lossless")

        let jpeg = directory.appending(path: "photo.jpg")
        try FixtureFactory.jpeg(jpeg, width: 1200, height: 800, quality: 0.95)
        let jpegOutcome = try await TestEnvironment.run(jpeg, preset: preset)
        let jpegResult = try #require(TestEnvironment.result(jpegOutcome))
        #expect(jpegResult.wasLossy, "JPEG is set to Smallest: \(jpegOutcome)")
    }
}
