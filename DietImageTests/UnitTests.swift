import Foundation
@testable import DietImageKit
import Testing

// MARK: - State and presets

@Suite("Item state machine")
struct StateTests {
    let sample = OptimizationResult(originalSize: 100, finalSize: 60, outputURL: URL(fileURLWithPath: "/tmp/x.png"),
                                    outputFormat: .png, analysis: ImageAnalysis(format: .png), wasLossy: false,
                                    candidates: [], metadata: MetadataReport(), warnings: [], similarity: nil,
                                    recoveryRecordID: nil, duration: 0.1, outputMode: .replaceSafely, committed: true)

    @Test func kindsAreExplicitAndTerminalStatesCarryEvidence() {
        #expect(ItemState.waiting.kind == .waiting)
        #expect(ItemState.processing(.analyzing).kind == .analyzing)
        #expect(ItemState.processing(.optimizing(engine: .gif, step: 1, of: 2)).kind == .optimizing)
        #expect(ItemState.processing(.validating).kind == .optimizing)
        #expect(ItemState.processing(.writing).kind == .writing)
        #expect(ItemState.completed(sample).kind == .completed)
        #expect(ItemState.completed(sample).result?.bytesSaved == 40)
        #expect(ItemState.failed(ItemFailure(kind: .corrupt, message: "x")).kind == .failed)
        #expect(!ItemState.waiting.isTerminal)
        #expect(!ItemState.processing(.writing).isTerminal)
        #expect(ItemState.cancelled.isTerminal)
    }

    @Test func retryAndSuccessRules() {
        #expect(ItemState.failed(ItemFailure(kind: .corrupt, message: "x")).canRetry)
        #expect(ItemState.cancelled.canRetry)
        #expect(ItemState.skipped(.notAFile).canRetry)
        #expect(!ItemState.completed(sample).canRetry)
        #expect(ItemState.completed(sample).succeeded)
        #expect(ItemState.alreadyOptimal(sample).succeeded)
        #expect(ItemState.warning(sample).succeeded)
        #expect(!ItemState.failed(ItemFailure(kind: .corrupt, message: "x")).succeeded)
    }

    @Test func outcomeMapsWarningsToWarningState() {
        var withWarning = sample
        withWarning.warnings = [ItemWarning(kind: .other, message: "w")]
        #expect(JobOutcome.optimized(sample).itemState.kind == .completed)
        #expect(JobOutcome.optimized(withWarning).itemState.kind == .warning)
        #expect(JobOutcome.cancelled.itemState == .cancelled)
    }

    @Test func savingsNeverNegativeAndOnlyForCommittedResults() {
        var larger = sample
        larger.finalSize = 150
        #expect(larger.bytesSaved == 0)
        var uncommitted = sample
        uncommitted.committed = false
        #expect(uncommitted.bytesSaved == 0)
        #expect(uncommitted.fractionSaved == 0)
        #expect(abs(sample.fractionSaved - 0.4) < 0.0001)
    }
}

@Suite("Preset resolution")
struct PresetTests {
    @Test func losslessIsDefaultAndNeverLossy() {
        #expect(!OptimizationPreset.lossless.isLossy)
        let resolved = PresetResolver.resolve(.lossless, options: GlobalOptimizationOptions())
        #expect(!resolved.allowsLossy)
        #expect(resolved.minimumSimilarity == 1.0)
    }

    @Test func globalOptionsNeverEnableLossy() {
        let resolved = PresetResolver.resolve(.lossless, options: GlobalOptimizationOptions(effort: .maximum, metadata: .keepAll))
        #expect(!resolved.allowsLossy)
        #expect(resolved.effort == .maximum)
        #expect(resolved.metadata == .keepAll)
    }

    @Test func lossyPresetsAreMarked() {
        #expect(OptimizationPreset.balanced.isLossy)
        #expect(OptimizationPreset.smallest.isLossy)
        #expect(OptimizationPreset.smallest.settings.jpeg.quality < OptimizationPreset.balanced.settings.jpeg.quality)
    }

    @Test func customDefaultsMatchSpecification() {
        let custom = OptimizationPreset.customDefaults.settings
        #expect(custom.jpeg.quality == 82)
        #expect(custom.png.qualityMin == 75 && custom.png.qualityMax == 90)
        #expect(custom.gif.quality == 80)
        #expect(custom.preserveAnimation)
        #expect(custom.preserveColorAppearance)
        #expect(!custom.allowsLossy)
    }

    @Test func perFormatLevelsApplyOnlyToTheirFormat() {
        var levels = FormatCompression(all: .balanced)
        levels.png = .lossless
        levels.jpeg = .smallest
        var preset = OptimizationPreset.customDefaults
        preset.settings.perFormat = levels
        #expect(preset.isLossy)
        let resolved = PresetResolver.resolve(preset, options: GlobalOptimizationOptions(effort: .extra))

        let jpeg = resolved.resolved(for: .jpeg)
        #expect(jpeg.allowsLossy)
        #expect(jpeg.jpeg.quality == OptimizationPreset.smallest.settings.jpeg.quality)
        #expect(jpeg.minimumSimilarity == OptimizationPreset.smallest.settings.minimumSimilarity)
        #expect(jpeg.effort == .extra, "Global options survive per-format resolution")
        #expect(jpeg.perFormat == nil)

        let png = resolved.resolved(for: .png)
        #expect(!png.allowsLossy)
        #expect(png.minimumSimilarity == 1.0)

        let webp = resolved.resolved(for: .webp)
        #expect(webp.allowsLossy && webp.webp == OptimizationPreset.balanced.settings.webp)

        let tiff = resolved.resolved(for: .tiff)
        #expect(!tiff.allowsLossy, "Formats without a level stay lossless")
    }

    @Test func customLevelUsesCustomValuesWithALossyThreshold() {
        var preset = OptimizationPreset.customDefaults
        preset.settings.jpeg.quality = 64
        preset.settings.perFormat = FormatCompression(all: .custom)
        let jpeg = PresetResolver.resolve(preset, options: GlobalOptimizationOptions()).resolved(for: .jpeg)
        #expect(jpeg.allowsLossy)
        #expect(jpeg.jpeg.quality == 64)
        #expect(jpeg.minimumSimilarity < 1.0)
    }

    @Test func allLosslessLevelsAreNotLossy() {
        var preset = OptimizationPreset.customDefaults
        preset.settings.perFormat = FormatCompression(all: .lossless)
        #expect(!preset.isLossy)
        #expect(FormatCompression(all: .smallest).uniformLevel == .smallest)
        var mixed = FormatCompression(all: .balanced)
        mixed.svg = .lossless
        #expect(mixed.uniformLevel == nil)
    }

    @Test func resolverClampsOutOfRangeValues() {
        var preset = OptimizationPreset.customDefaults
        preset.settings.jpeg.quality = 400
        preset.settings.png.qualityMin = 95
        preset.settings.png.qualityMax = 20
        preset.settings.svg.precision = 40
        let resolved = PresetResolver.resolve(preset, options: GlobalOptimizationOptions())
        #expect(resolved.jpeg.quality == 100)
        #expect(resolved.png.qualityMax >= resolved.png.qualityMin)
        #expect(resolved.svg.precision == 8)
    }

    @Test func gifQualityMapsToEngineLossyLevel() {
        #expect(GIFSettings(quality: 100).engineLossyLevel == 0)
        #expect(GIFSettings(quality: 80).engineLossyLevel == 20)
        #expect(GIFSettings(quality: 0).engineLossyLevel == 100)
    }

    @Test func effortArguments() {
        #expect(EffortLevel.allCases.map(\.engineArgument) == ["fast", "normal", "extra", "max"])
    }
}

// MARK: - Metadata policy

@Suite("Metadata policy")
struct MetadataPolicyTests {
    @Test func standardRemovesDescriptiveButKeepsAppearance() {
        let policy = MetadataPolicy.standard
        #expect(policy.removesAllDescriptiveMetadata)
        #expect(policy.orientation == .keep)
        #expect(policy.colorProfile == .keep)
        #expect(policy.removes(.copyrightAndAuthorship))
    }

    @Test func privacyPresetKeepsAuthorship() {
        let policy = MetadataPolicy.privacy
        #expect(policy.removes(.location))
        #expect(policy.removes(.cameraDetails))
        #expect(policy.keeps(.copyrightAndAuthorship))
        #expect(policy.keeps(.commentsAndHistory))
        #expect(!policy.removesAllDescriptiveMetadata)
    }

    @Test func pngKeepListFollowsCategories() {
        let standard = PNGChunks.keepList(for: .standard)
        #expect(standard.contains("iCCP") && standard.contains("sRGB") && standard.contains("cICP"))
        #expect(!standard.contains("tEXt") && !standard.contains("eXIf") && !standard.contains("tIME"))
        let keepAll = PNGChunks.keepList(for: .keepAll)
        #expect(keepAll.contains("tEXt") && keepAll.contains("eXIf") && keepAll.contains("bKGD"))
        #expect(PNGChunks.keptTextKeywords(for: .privacy).isEmpty)
        var copyrightOnly = MetadataPolicy.standard
        copyrightOnly.removedCategories.remove(.copyrightAndAuthorship)
        #expect(PNGChunks.keptTextKeywords(for: copyrightOnly).contains("Copyright"))
    }

    @Test func webpKeepArgument() {
        #expect(WebPEngine.keepArgument(.standard) == "icc")
        #expect(WebPEngine.keepArgument(.keepAll) == "icc,exif,xmp")
    }

    @Test func classifierMapsTagsToCategories() {
        #expect(MetadataClassifier.classify(prefix: "exif", name: "GPSLatitude") == .category(.location))
        #expect(MetadataClassifier.classify(prefix: "exif", name: "FNumber") == .category(.cameraDetails))
        #expect(MetadataClassifier.classify(prefix: "exif", name: "ColorSpace") == .structural)
        #expect(MetadataClassifier.classify(prefix: "tiff", name: "Orientation") == .orientation)
        #expect(MetadataClassifier.classify(prefix: "tiff", name: "Copyright") == .category(.copyrightAndAuthorship))
        #expect(MetadataClassifier.classify(prefix: "tiff", name: "TileWidth") == .structural)
        #expect(MetadataClassifier.classify(prefix: "dc", name: "rights") == .category(.copyrightAndAuthorship))
        #expect(MetadataClassifier.classify(prefix: "xmpMM", name: "History") == .category(.commentsAndHistory))
        #expect(MetadataClassifier.classify(prefix: "photoshop", name: "City") == .category(.location))
    }

    @Test func minimalExifRoundTrips() throws {
        let tiff = try #require(ExifSummary.minimalTIFF(orientation: 6, copyright: "© Someone", artist: "Someone"))
        let parsed = try #require(ExifSummary(tiff: tiff))
        #expect(parsed.orientation == 6)
        #expect(parsed.copyright == "© Someone")
        #expect(parsed.artist == "Someone")
        #expect(!parsed.hasGPS && !parsed.hasThumbnail)
        #expect(ExifSummary.minimalTIFF(orientation: 1, copyright: nil, artist: nil) == nil)
    }
}

// MARK: - Format capability consistency

@Suite("Format capabilities")
struct CapabilityTests {
    @Test func documentationMatchesInAppLabels() throws {
        let doc = try String(contentsOf: TestEnvironment.repositoryRoot.appending(path: "Docs/FormatCapabilities.md"), encoding: .utf8)
        #expect(doc.contains(FormatCapability.markdownTable()), "Docs/FormatCapabilities.md must embed FormatCapability.markdownTable()")
    }

    @Test func everyFormatHasACapabilityAndOptimizer() {
        for format in ImageFormat.allCases {
            let capability = FormatCapability.capability(for: format)
            #expect(capability.losslessOptimization.isAvailable || capability.lossyOptimization.isAvailable)
            #expect(!capability.engines.isEmpty)
        }
    }

    @Test func conversionTargetsNeverIncludeSource() {
        for capability in FormatCapability.all {
            #expect(!capability.conversionTargets.contains(capability.format))
        }
    }
}

// MARK: - Sniffing and paths

@Suite("File type sniffing")
struct SniffingTests {
    @Test func isoBrands() {
        func ftyp(_ major: String, _ compatible: [String]) -> Data {
            var data = Data([0, 0, 0, UInt8(16 + compatible.count * 4)])
            data.append(Data("ftyp".utf8)); data.append(Data(major.utf8)); data.append(Data([0, 0, 0, 0]))
            compatible.forEach { data.append(Data($0.utf8)) }
            return data
        }
        #expect(FormatSniffer.sniff(data: ftyp("avif", ["mif1", "avif"])) == .format(.avif))
        #expect(FormatSniffer.sniff(data: ftyp("heic", ["mif1", "heic"])) == .format(.heic))
        #expect(FormatSniffer.sniff(data: ftyp("mif1", ["mif1", "avif"])) == .format(.avif))
        if case .unsupported = FormatSniffer.sniff(data: ftyp("isom", ["mp41"])) {} else { Issue.record("MP4 must be unsupported") }
    }

    @Test func rejectsNonImagesAndCompressedSVG() {
        if case .unsupported = FormatSniffer.sniff(data: Data("hello world, not an image".utf8)) {} else { Issue.record("text") }
        if case .unsupported = FormatSniffer.sniff(data: Data([0x1F, 0x8B, 8, 0, 0, 0])) {} else { Issue.record("gzip") }
        if case .unsupported = FormatSniffer.sniff(data: Data([0xFF])) {} else { Issue.record("tiny") }
        if case .unsupported = FormatSniffer.sniff(data: Data("<html><svg></svg></html>".utf8)) {} else { Issue.record("html") }
    }

    @Test func svgWithDoctypeAndComments() {
        let text = "\u{FEFF}<?xml version=\"1.0\"?><!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\" \"x.dtd\"><!-- hi --><svg/>"
        #expect(FormatSniffer.sniff(data: Data(text.utf8)) == .format(.svg))
    }

    @Test func extensionMismatchDetected() {
        #expect(FormatSniffer.extensionMismatch(url: URL(fileURLWithPath: "/a/photo.png"), detected: .jpeg))
        #expect(!FormatSniffer.extensionMismatch(url: URL(fileURLWithPath: "/a/photo.JPEG"), detected: .jpeg))
    }
}

@Suite("Output paths")
struct OutputPathTests {
    @Test func besideNameUsesSuffixAndCorrectExtension() throws {
        let source = URL(fileURLWithPath: "/x/photo.JPG")
        let url = try OutputPathPlanner.besideURL(for: source, suffix: ".min", outputFormat: .jpeg, collision: .keepBothWithNumber,
                                                  fileExists: { _ in false }, isPreviousOutput: { _ in false })
        #expect(url.lastPathComponent == "photo.min.JPG")
        let wrong = try OutputPathPlanner.besideURL(for: URL(fileURLWithPath: "/x/fake.png"), suffix: ".min", outputFormat: .jpeg,
                                                    collision: .keepBothWithNumber, fileExists: { _ in false }, isPreviousOutput: { _ in false })
        #expect(wrong.lastPathComponent == "fake.min.jpg")
    }

    @Test func collisionsAreNumberedOrSkipped() throws {
        let source = URL(fileURLWithPath: "/x/photo.png")
        let taken: Set<String> = ["/x/photo.min.png", "/x/photo.min 2.png"]
        let url = try OutputPathPlanner.besideURL(for: source, suffix: ".min", outputFormat: .png, collision: .keepBothWithNumber,
                                                  fileExists: { taken.contains($0.path) }, isPreviousOutput: { _ in false })
        #expect(url.lastPathComponent == "photo.min 3.png")
        #expect(throws: OutputPathPlanner.PlanError.collision("photo.min.png")) {
            try OutputPathPlanner.besideURL(for: source, suffix: ".min", outputFormat: .png, collision: .skip,
                                            fileExists: { taken.contains($0.path) }, isPreviousOutput: { _ in false })
        }
        // Replace-previous only when the existing file is marked as Diet Image output.
        let replaced = try OutputPathPlanner.besideURL(for: source, suffix: ".min", outputFormat: .png,
                                                       collision: .overwritePreviousOutput,
                                                       fileExists: { taken.contains($0.path) }, isPreviousOutput: { _ in true })
        #expect(replaced.lastPathComponent == "photo.min.png")
    }

    @Test func emptySuffixCanNeverOverwriteTheOriginal() {
        #expect(OutputPathPlanner.sanitizedSuffix("") == nil)
        #expect(OutputPathPlanner.sanitizedSuffix("..") == nil)
        #expect(OutputPathPlanner.sanitizedSuffix("a/b") == nil)
        #expect(OutputPathPlanner.sanitizedSuffix("-small") == "-small")
    }

    @Test func exportPathsMirrorAndRejectTraversal() throws {
        let root = URL(fileURLWithPath: "/export")
        let url = try OutputPathPlanner.exportURL(for: URL(fileURLWithPath: "/in/a/b/p.gif"), root: root, relativeDirectory: "a/b",
                                                  outputFormat: .gif, collision: .keepBothWithNumber, fileExists: { _ in false },
                                                  isPreviousOutput: { _ in false })
        #expect(url.path == "/export/a/b/p.gif")
        #expect(OutputPathPlanner.sanitizedRelativeDirectory("../../etc") == nil)
        #expect(OutputPathPlanner.sanitizedRelativeDirectory("/abs") == nil)
        #expect(OutputPathPlanner.sanitizedRelativeDirectory("a/./b//c") == "a/b/c")
        #expect(throws: OutputPathPlanner.PlanError.invalidRelativePath) {
            try OutputPathPlanner.exportURL(for: URL(fileURLWithPath: "/in/p.gif"), root: root, relativeDirectory: "a/../../x",
                                            outputFormat: .gif, collision: .keepBothWithNumber)
        }
    }
}

// MARK: - Queue logic

@Suite("Queue logic")
struct QueueLogicTests {
    func row(_ index: Int, _ state: StateKind, size: Int64 = 100, result: Int64? = nil) -> QueueRowSnapshot {
        let saved = result.map { max(0, size - $0) } ?? 0
        return QueueRowSnapshot(id: UUID(), order: index, fileName: "file-\(index).png", path: "/x/file-\(index).png",
                                format: .png, state: state, originalSize: size, resultSize: result, bytesSaved: saved,
                                fractionSaved: size > 0 ? Double(saved) / Double(size) : 0,
                                addedAt: Date(timeIntervalSince1970: Double(index)), wasLossy: false)
    }

    @Test func filtersBySidebarAndSearch() {
        let rows = [row(0, .completed, result: 50), row(1, .failed), row(2, .waiting), row(3, .warning, result: 90), row(4, .optimizing)]
        #expect(QueueLogic.filter(rows, filter: .completed, search: "").count == 1)
        #expect(QueueLogic.filter(rows, filter: .failed, search: "").count == 1)
        #expect(QueueLogic.filter(rows, filter: .processing, search: "").count == 2)
        #expect(QueueLogic.filter(rows, filter: .warnings, search: "").count == 1)
        #expect(QueueLogic.filter(rows, filter: .all, search: "file-3").count == 1)
        #expect(QueueLogic.filter(rows, filter: .all, search: "Failed").count == 1)
    }

    @Test func sortsByEveryKey() {
        let rows = [row(0, .completed, size: 300, result: 100), row(1, .failed, size: 100), row(2, .completed, size: 200, result: 190)]
        #expect(QueueLogic.sort(rows, by: .originalSize, ascending: true).map(\.order) == [1, 2, 0])
        #expect(QueueLogic.sort(rows, by: .savings, ascending: false).first?.order == 0)
        #expect(QueueLogic.sort(rows, by: .status, ascending: true).first?.order == 1)
        #expect(QueueLogic.sort(rows, by: .resultSize, ascending: true).map(\.order) == [0, 2, 1])
        #expect(QueueLogic.sort(rows, by: .name, ascending: false).first?.order == 2)
        #expect(QueueLogic.sort(rows, by: .addedTime, ascending: true).map(\.order) == [0, 1, 2])
        #expect(QueueLogic.sort(rows, by: .format, ascending: true).count == 3)
    }

    @Test func incrementalSummaryMatchesFullRecomputation() {
        var rows = (0..<50).map { row($0, $0 % 3 == 0 ? .completed : .waiting, size: 1000, result: $0 % 3 == 0 ? 600 : nil) }
        var summary = QueueLogic.summarize(rows)
        // Transition one row the way the store does: remove old, add new.
        summary.remove(rows[1])
        rows[1] = row(1, .completed, size: 1000, result: 250)
        summary.add(rows[1])
        #expect(summary == QueueLogic.summarize(rows))
        #expect(summary.savedBytes == summary.originalBytes - summary.optimizedBytes)
        #expect(summary.waiting + summary.finished + summary.active == summary.total)
    }

    @Test func savingsOnlyCountFinishedResults() {
        let summary = QueueLogic.summarize([row(0, .failed, size: 500), row(1, .completed, size: 400, result: 100)])
        #expect(summary.originalBytes == 400)
        #expect(summary.optimizedBytes == 100)
        #expect(abs(summary.fractionSaved - 0.75) < 0.0001)
    }
}

// MARK: - Cache

@Suite("Result cache")
struct CacheTests {
    @Test func keysChangeWithContentSettingsAndEngines() {
        let base = ResultCache.key(contentSHA256: "aa", settings: TestEnvironment.settings(), engineFingerprint: "e1")
        #expect(base == ResultCache.key(contentSHA256: "aa", settings: TestEnvironment.settings(), engineFingerprint: "e1"))
        #expect(base != ResultCache.key(contentSHA256: "ab", settings: TestEnvironment.settings(), engineFingerprint: "e1"))
        #expect(base != ResultCache.key(contentSHA256: "aa", settings: TestEnvironment.settings(.balanced), engineFingerprint: "e1"))
        #expect(base != ResultCache.key(contentSHA256: "aa", settings: TestEnvironment.settings(metadata: .keepAll), engineFingerprint: "e1"))
        #expect(base != ResultCache.key(contentSHA256: "aa", settings: TestEnvironment.settings(effort: .maximum), engineFingerprint: "e1"))
        #expect(base != ResultCache.key(contentSHA256: "aa", settings: TestEnvironment.settings(), engineFingerprint: "e2"))
    }

    @Test func recordsOnlyWhatWasMeasuredAndPersists() async throws {
        let file = try TestEnvironment.temporaryDirectory().appending(path: "cache.json")
        let cache = ResultCache(file: file)
        #expect(await !cache.isKnownOptimal("k1"))
        await cache.recordOptimal("k1")
        #expect(await cache.isKnownOptimal("k1"))
        await cache.persist()
        let reloaded = ResultCache(file: file)
        #expect(await reloaded.isKnownOptimal("k1"))
        await reloaded.removeAll()
        #expect(await !reloaded.isKnownOptimal("k1"))
    }

    @Test func evictsOldestBeyondCapacity() async {
        let cache = ResultCache(file: nil)
        for index in 0..<(ResultCache.maximumEntries + 10) { await cache.recordOptimal("k\(index)") }
        #expect(await cache.count == ResultCache.maximumEntries)
    }
}

// MARK: - Versioning

@Suite("Versioning")
struct VersionTests {
    @Test func semanticVersionParsingAndBumping() throws {
        let version = try #require(AppVersion("1.4.2"))
        #expect(version.bumped(.patch).description == "1.4.3")
        #expect(version.bumped(.minor).description == "1.5.0")
        #expect(version.bumped(.major).description == "2.0.0")
        #expect(AppVersion("1.10.0")! > AppVersion("1.9.9")!)
        #expect(AppVersion("1.x") == nil)
        #expect(AppVersion("-1.0.0") == nil)
    }

    @Test func versionConfigIsSingleSourceOfTruth() throws {
        let config = try String(contentsOf: TestEnvironment.repositoryRoot.appending(path: "Config/Version.xcconfig"), encoding: .utf8)
        func value(_ key: String) -> String? {
            config.split(separator: "\n").first { $0.hasPrefix(key + " =") }.map {
                String($0.split(separator: "=", maxSplits: 1)[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        let marketing = try #require(value("MARKETING_VERSION"))
        #expect(AppVersion(marketing) != nil)
        let build = try #require(value("CURRENT_PROJECT_VERSION"))
        #expect(Int(build) != nil && Int(build)! > 0)
        // Every Info.plist must reference the shared variables rather than literals.
        for plist in ["DietImage/Resources/Info.plist", "DietImageCLI/Info.plist",
                      "DietImageFinderExtension/Info.plist", "DietImageShareExtension/Info.plist"] {
            let text = try String(contentsOf: TestEnvironment.repositoryRoot.appending(path: plist), encoding: .utf8)
            #expect(text.contains("$(MARKETING_VERSION)"), "\(plist) must use MARKETING_VERSION")
            #expect(text.contains("$(CURRENT_PROJECT_VERSION)"), "\(plist) must use CURRENT_PROJECT_VERSION")
        }
    }
}

// MARK: - Command line

@Suite("Command-line parsing")
struct CommandLineTests {
    @Test func parsesOptionsAndDefaults() throws {
        let options = try CommandLineOptions.parse(["optimize", "--preset", "balanced", "-m", "beside", "-r", "--json", "a.png"])
        #expect(options.command == .optimize)
        #expect(options.resolvedPreset == .balanced)
        #expect(options.outputMode == .saveBeside)
        #expect(options.recursive && options.json)
        #expect(options.paths == ["a.png"])
        let implicit = try CommandLineOptions.parse(["x.jpg", "y.gif"])
        #expect(implicit.command == .optimize && implicit.resolvedPreset == .lossless && implicit.outputMode == .replaceSafely)
        let export = try CommandLineOptions.parse(["-o", "out", "x.jpg"])
        #expect(export.outputMode == .exportToFolder)
        #expect(try CommandLineOptions.parse(["--version"]).command == .version)
        #expect(try CommandLineOptions.parse(["open", "a.png"]).command == .open)
        #expect(try CommandLineOptions.parse(["--", "--weird-name.png"]).paths == ["--weird-name.png"])
    }

    @Test func rejectsInvalidInput() {
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse([]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--preset", "ultra", "a.png"]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["-m", "export", "a.png"]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--jobs", "17", "a.png"]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--bogus", "a.png"]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--suffix", "", "a.png"]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--max-size", "12", "a.png"]) }
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--format", "bmp", "-m", "beside", "a.png"]) }
        // A new format can't replace the original.
        #expect(throws: CommandLineOptions.ParseError.self) { try CommandLineOptions.parse(["--format", "webp", "a.png"]) }
    }

    @Test func sizeAndFormatOptions() throws {
        #expect(CommandLineOptions.parseByteSize("500KB") == 500_000)
        #expect(CommandLineOptions.parseByteSize("1.5 MB") == 1_500_000)
        #expect(CommandLineOptions.parseByteSize("800k") == 800_000)
        #expect(CommandLineOptions.parseByteSize("2m") == 2_000_000)
        #expect(CommandLineOptions.parseByteSize("250000") == 250_000)
        #expect(CommandLineOptions.parseByteSize("999") == nil)
        #expect(CommandLineOptions.parseByteSize("big") == nil)
        let options = try CommandLineOptions.parse(["-s", "300KB", "-f", "jxl", "-m", "beside", "a.jpg"])
        #expect(options.maxBytes == 300_000 && options.format == .jxl && !options.automaticFormat)
        #expect(try CommandLineOptions.parse(["-f", "auto", "-o", "out", "a.jpg"]).automaticFormat)
        #expect(try CommandLineOptions.parse(["-s", "1MB", "a.jpg"]).outputMode == .replaceSafely)
    }

    @Test func exitCodes() {
        #expect(CommandLineOptions.exitCode(succeeded: 3, failed: 0, cancelled: false) == .success)
        #expect(CommandLineOptions.exitCode(succeeded: 3, failed: 1, cancelled: false) == .partialSuccess)
        #expect(CommandLineOptions.exitCode(succeeded: 0, failed: 2, cancelled: false) == .failure)
        #expect(CommandLineOptions.exitCode(succeeded: 3, failed: 0, cancelled: true) == .cancelled)
    }
}

// MARK: - Redaction and formatting

@Suite("Redaction")
struct RedactionTests {
    @Test func removesUserPathsAndFileNames() {
        let text = Redaction.redact("failed at /Users/alice/Pictures/secret-trip.jpg and /Volumes/Backup/x/y.png",
                                    homeDirectory: "/Users/alice")
        #expect(!text.contains("alice"))
        #expect(!text.contains("secret-trip"))
        #expect(!text.contains("Backup"))
        #expect(text.contains(".jpg"))
    }

    @Test func csvEscapingNeutralizesFormulas() {
        #expect(ReportExporter.escapeCSV("=HYPERLINK(1)") == "'=HYPERLINK(1)")
        #expect(ReportExporter.escapeCSV("a,b") == "\"a,b\"")
        #expect(ReportExporter.escapeCSV("say \"hi\"") == "\"say \"\"hi\"\"\"")
    }

    @Test func byteFormattingIsLocaleAware() {
        #expect(Formatting.bytes(1_500_000, locale: Locale(identifier: "en_US")).contains("1.5"))
        #expect(Formatting.bytes(1_500_000, locale: Locale(identifier: "de_DE")).contains("1,5"))
        #expect(Formatting.percent(0.256, locale: Locale(identifier: "en_US")) == "26%")
    }
}

// MARK: - Security-scoped access

@Suite("Security-scoped access balancing")
struct SecurityScopeTests {
    final class CountingAccessor: SecurityScopeLedger.Accessor, @unchecked Sendable {
        // Test double: only mutated inside the ledger actor.
        var starts = 0
        var stops = 0
        func start(_ url: URL) -> Bool { starts += 1; return true }
        func stop(_ url: URL) { stops += 1 }
    }

    @Test func startsOnceAndStopsOnceForNestedUse() async {
        let accessor = CountingAccessor()
        let ledger = SecurityScopeLedger(accessor: accessor)
        let url = URL(fileURLWithPath: "/tmp/folder")
        let a = await ledger.begin(url)
        let b = await ledger.begin(URL(fileURLWithPath: "/tmp/folder/../folder"))
        #expect(await ledger.activeCount(for: url) == 2)
        await ledger.end(a)
        #expect(accessor.stops == 0)
        await ledger.end(b)
        #expect(accessor.starts == 1)
        #expect(accessor.stops == 1)
        #expect(await ledger.totalActive == 0)
        await ledger.end(b) // Unbalanced extra end must be harmless.
        #expect(accessor.stops == 1)
    }

    @Test func withAccessBalancesOnThrow() async {
        let accessor = CountingAccessor()
        let ledger = SecurityScopeLedger(accessor: accessor)
        struct Boom: Error {}
        _ = try? await ledger.withAccess(to: URL(fileURLWithPath: "/tmp/x")) { throw Boom() }
        #expect(accessor.starts == 1 && accessor.stops == 1)
    }
}

// MARK: - Recovery retention

@Suite("Recovery retention")
struct RetentionTests {
    @Test func purgesByAgeAndSizeButNeverPendingOrProtected() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let store = RecoveryStore(root: directory.appending(path: "Recovery"))
        var records: [RecoveryRecord] = []
        for index in 0..<4 {
            let file = directory.appending(path: "f\(index).bin")
            try Data(repeating: UInt8(index), count: 1000).write(to: file)
            let record = try await store.capture(original: file, batchID: index == 3 ? UUID() : UUID(),
                                                 expectedSHA256: try Hashing.sha256(of: file))
            if index != 2 { await store.markCommitted(record.id, optimizedSize: 10, bookmark: nil, trashedCopy: nil) }
            records.append(record)
        }
        // Record 2 is pending (unfinished), record 3's batch is active.
        let protected: Set<UUID> = [records[3].batchID]
        let future = Date().addingTimeInterval(30 * 86_400)
        let purged = await store.applyRetention(RecoveryRetention(maximumAgeDays: 7, maximumBytes: 1 << 30),
                                                protectedBatches: protected, now: future)
        #expect(purged == 2)
        let remaining = Set(await store.allRecords().map(\.id))
        #expect(remaining == [records[2].id, records[3].id])
        #expect(FileManager.default.fileExists(atPath: await store.storedFileURL(for: records[2]).path))
    }

    @Test func sizeLimitRemovesOldestFirst() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let store = RecoveryStore(root: directory.appending(path: "Recovery"))
        var ids: [UUID] = []
        for index in 0..<3 {
            let file = directory.appending(path: "g\(index).bin")
            try Data(repeating: 7, count: 1000).write(to: file)
            let record = try await store.capture(original: file, batchID: UUID(), expectedSHA256: try Hashing.sha256(of: file))
            await store.markCommitted(record.id, optimizedSize: 1, bookmark: nil, trashedCopy: nil)
            ids.append(record.id)
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.applyRetention(RecoveryRetention(maximumAgeDays: 30, maximumBytes: 1500), protectedBatches: [])
        let remaining = await store.allRecords().map(\.id)
        #expect(remaining == [ids[2]])
    }

    @Test func pruningThousandsOfRecordsIsLinearAndRemovesEmptyBatchFolders() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let store = RecoveryStore(root: directory.appending(path: "Recovery"))
        let file = directory.appending(path: "p.bin")
        try Data(repeating: 1, count: 64).write(to: file)
        let hash = try Hashing.sha256(of: file)
        let batches = [UUID(), UUID()]
        for index in 0..<2000 {
            let record = try await store.capture(original: file, batchID: batches[index % 2], expectedSHA256: hash)
            await store.markCommitted(record.id, optimizedSize: 1, bookmark: nil, trashedCopy: nil)
        }
        let clock = ContinuousClock()
        var purged = 0
        let elapsed = await clock.measure {
            purged = await store.applyRetention(RecoveryRetention(maximumAgeDays: 7, maximumBytes: 1 << 30),
                                                protectedBatches: [], now: Date().addingTimeInterval(30 * 86_400))
        }
        print("PERF recovery-prune2000 elapsed=\(PerformanceTests.milliseconds(elapsed))ms")
        #expect(purged == 2000)
        #expect(elapsed < .seconds(5))
        for batch in batches {
            #expect(!FileManager.default.fileExists(atPath: store.root.appending(path: batch.uuidString).path))
        }
    }

    @Test func captureRejectsChangedOriginal() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let store = RecoveryStore(root: directory.appending(path: "Recovery"))
        let file = directory.appending(path: "h.bin")
        try Data("abc".utf8).write(to: file)
        await #expect(throws: ItemFailure.self) {
            _ = try await store.capture(original: file, batchID: UUID(), expectedSHA256: "not-the-hash")
        }
        #expect(await store.allRecords().isEmpty)
    }
}

// MARK: - Resources

@Suite("Adaptive resource policy")
struct ResourcePolicyTests {
    func conditions(cpus: Int = 8, memoryGB: UInt64 = 8, lowPower: Bool = false, thermal: ProcessInfo.ThermalState = .nominal,
                    pressure: ResourceConditions.MemoryPressure = .normal, foreground: Bool = true,
                    manual: Int? = nil) -> ResourceConditions {
        ResourceConditions(activeProcessorCount: cpus, physicalMemory: memoryGB << 30, lowPowerMode: lowPower,
                           thermalState: thermal, memoryPressure: pressure, isInForeground: foreground, manualJobLimit: manual)
    }

    @Test func jobsScaleWithCoresWithinMemoryLimits() {
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 24, memoryGB: 128)).maxConcurrentJobs == 16)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 18, memoryGB: 48)).maxConcurrentJobs == 16)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 12, memoryGB: 16)).maxConcurrentJobs == 8)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 10, memoryGB: 8)).maxConcurrentJobs == 4)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 8)).maxConcurrentJobs == 4)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 2)).maxConcurrentJobs == 1)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 24, memoryGB: 128, manual: 64)).maxConcurrentJobs == 16)
    }

    @Test func enginesShareTheCores() {
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 18, memoryGB: 48)).engineThreads == 1)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 8)).engineThreads == 2)
        #expect(ResourcePolicyCalculator.policy(for: conditions(cpus: 8, manual: 1)).engineThreads == 8)
    }

    @Test func entryLevelMacBudget() {
        let policy = ResourcePolicyCalculator.policy(for: conditions(memoryGB: 8))
        #expect(policy.memoryBudgetBytes < 1_400_000_000)
        #expect(policy.memoryBudgetBytes > 1_000_000_000)
    }

    @Test func lowPowerThermalAndMemoryReduceWork() {
        #expect(ResourcePolicyCalculator.policy(for: conditions(lowPower: true)).maxConcurrentJobs == 2)
        #expect(ResourcePolicyCalculator.policy(for: conditions(thermal: .serious)).maxConcurrentJobs == 1)
        #expect(ResourcePolicyCalculator.policy(for: conditions(thermal: .critical)).isPaused)
        #expect(ResourcePolicyCalculator.policy(for: conditions(pressure: .critical)).maxConcurrentJobs == 1)
        #expect(ResourcePolicyCalculator.policy(for: conditions(pressure: .warning)).maxConcurrentJobs == 2)
        #expect(ResourcePolicyCalculator.policy(for: conditions(foreground: false)).maxConcurrentJobs == 3)
        #expect(ResourcePolicyCalculator.policy(for: conditions(manual: 1)).maxConcurrentJobs == 1)
    }

    @Test func controllerNotifiesObserversOnChange() async {
        let controller = AdaptiveResourceController(conditions: conditions())
        let received = LockedBox<[Int]>([])
        controller.observe { policy in received.mutate { $0.append(policy.maxConcurrentJobs) } }
        controller.update { $0.thermalState = .serious }
        controller.update { $0.thermalState = .serious }
        #expect(received.value == [1])
    }

    @Test func memoryBudgetAdmitsOneOversizedJobAndQueuesOthers() async {
        let budget = MemoryBudget(limit: 100)
        let first = await budget.reserve(bytes: 500)
        #expect(await budget.usedBytes == 100)
        let waiter = Task { await budget.reserve(bytes: 60) }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await budget.waitingCount == 1)
        await budget.release(first)
        let second = await waiter.value
        #expect(await budget.usedBytes == 60)
        await budget.release(second)
        #expect(await budget.usedBytes == 0)
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&stored) } }
}

// MARK: - Process runner

@Suite("Process runner")
struct ProcessRunnerTests {
    @Test func capturesOutputAndExitStatus() async throws {
        let output = try await ProcessRunner.run(ProcessRequest(executable: URL(fileURLWithPath: "/bin/sh"),
                                                                arguments: ["-c", "echo hello; echo oops >&2; exit 3"]))
        #expect(output.exitCode == 3)
        #expect(output.stdoutText == "hello\n")
        #expect(output.stderrText == "oops\n")
    }

    @Test func argumentsAreNotShellInterpreted() async throws {
        let output = try await ProcessRunner.run(ProcessRequest(executable: URL(fileURLWithPath: "/bin/echo"),
                                                                arguments: ["$(whoami)", "; rm -rf /", "`id`"]))
        #expect(output.stdoutText == "$(whoami) ; rm -rf / `id`\n")
    }

    @Test func boundsCapturedOutput() async throws {
        let output = try await ProcessRunner.run(ProcessRequest(executable: URL(fileURLWithPath: "/bin/sh"),
                                                                arguments: ["-c", "head -c 5000000 /dev/zero"],
                                                                maximumCapturedBytes: 1024))
        #expect(output.standardOutput.count == 1024)
        #expect(output.outputTruncated)
        #expect(output.succeeded)
    }

    @Test func timesOutAndTerminates() async throws {
        let start = ContinuousClock.now
        let output = try await ProcessRunner.run(ProcessRequest(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                                arguments: ["30"], timeout: .milliseconds(300)))
        #expect(output.termination == .timedOut)
        #expect(start.duration(to: .now) < .seconds(5))
    }

    @Test func cancellationTerminatesQuickly() async throws {
        let task = Task {
            try await ProcessRunner.run(ProcessRequest(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"]))
        }
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        task.cancel()
        let result = await task.result
        let elapsed = start.duration(to: .now)
        if case .success = result { Issue.record("Expected cancellation") }
        #expect(elapsed < .milliseconds(250), "Cancellation took \(elapsed)")
    }
}

// MARK: - Update feed fixture

@Suite("Update feed fixture")
struct AppcastFixtureTests {
    @Test func testAppcastIsWellFormedSparkleFeed() throws {
        let url = TestEnvironment.repositoryRoot.appending(path: "Docs/Updates/test-appcast.xml")
        let document = try XMLDocument(contentsOf: url, options: [.nodeLoadExternalEntitiesNever])
        let items = try document.nodes(forXPath: "/rss/channel/item")
        #expect(items.count == 2)
        var builds: [Int] = []
        var channels: [String] = []
        for case let item as XMLElement in items {
            let build = item.elements(forName: "sparkle:version").first?.stringValue.flatMap(Int.init)
            #expect(build != nil)
            builds.append(build ?? 0)
            #expect(AppVersion(item.elements(forName: "sparkle:shortVersionString").first?.stringValue ?? "") != nil)
            let enclosure = try #require(item.elements(forName: "enclosure").first)
            #expect(enclosure.attribute(forName: "sparkle:edSignature") != nil, "Every item must carry an EdDSA signature")
            #expect(enclosure.attribute(forName: "url")?.stringValue?.hasPrefix("https://") == true)
            if let channel = item.elements(forName: "sparkle:channel").first?.stringValue { channels.append(channel) }
        }
        #expect(builds == builds.sorted())
        #expect(channels == ["preview"])
    }
}
