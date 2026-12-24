import CoreGraphics
@testable import DietImageKit
import Foundation
import ImageIO
import os
import Testing

/// Failure paths that could lose data or crash on odd input.
@Suite("Safety regressions", .serialized)
struct SafetyRegressionTests {
    // MARK: Writing

    private func pipeline(_ store: RecoveryStore, _ configure: (inout AtomicFileCommitter) -> Void = { _ in }) -> OptimizationPipeline {
        var committer = AtomicFileCommitter(recoveryStore: store)
        configure(&committer)
        return OptimizationPipeline(registry: TestEnvironment.registry, committer: committer, cache: nil, memory: nil)
    }

    /// Overwrites the start of the file, as a write that stops part-way does.
    private static func damage(_ url: URL) {
        let descriptor = open(url.path, O_WRONLY)
        defer { close(descriptor) }
        let garbage = [UInt8](repeating: 0xAB, count: 200)
        pwrite(descriptor, garbage, garbage.count, 0)
    }

    @Test func interruptedInPlaceWritePutsTheOriginalBack() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "a.png"), link = directory.appending(path: "b.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        try FileManager.default.linkItem(at: url, to: link)
        let hash = try TestEnvironment.sha(url)
        let store = try TestEnvironment.recoveryStore()
        let pipeline = pipeline(store) {
            $0.inPlaceFault = { source, _ in
                guard source.lastPathComponent.hasPrefix("candidate") else { return 0 }
                Self.damage(url)
                return ENOSPC
            }
        }
        let outcome = try await TestEnvironment.run(url, preservation: PreservationOptions(hardlinks: .updateAllLinks),
                                                    pipeline: pipeline)
        guard case .failed(let failure, _) = outcome else { Issue.record("expected a failure, got \(outcome)"); return }
        #expect(failure.kind == .outOfSpace)
        #expect(try TestEnvironment.sha(url) == hash)
        #expect(try TestEnvironment.sha(link) == hash)
        #expect(await store.allRecords().isEmpty)
    }

    @Test func savedOriginalIsKeptWhenItCannotBePutBack() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "a.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        let hash = try TestEnvironment.sha(url)
        let store = try TestEnvironment.recoveryStore()
        let pipeline = pipeline(store) { $0.inPlaceFault = { _, _ in Self.damage(url); return EIO } }
        // No new files in the folder: the commit has to write in place.
        chmod(directory.path, 0o555)
        let outcome = try await TestEnvironment.run(url, pipeline: pipeline)
        chmod(directory.path, 0o755)
        #expect(outcome.isFailed, "\(outcome)")
        #expect(try TestEnvironment.sha(url) != hash, "the simulated fault damages the file")
        #expect(await store.pendingRecords().count == 1)
        let report = await InterruptedCommitRecovery.run(store: store) { _ in url }
        #expect(report.restored == 1)
        #expect(try TestEnvironment.sha(url) == hash)
    }

    @Test func nothingIsReplacedWithoutARecoveryRecord() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "a.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        let hash = try TestEnvironment.sha(url)
        let store = try TestEnvironment.recoveryStore()
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        try Data().write(to: store.root.appending(path: "records")) // a file where the folder should be
        let outcome = try await TestEnvironment.run(url, pipeline: pipeline(store))
        #expect(outcome.isFailed, "\(outcome)")
        #expect(try TestEnvironment.sha(url) == hash)
    }

    @Test func revertMovesANewerEditToTheTrash() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "a.png"), trash = directory.appending(path: "trashed.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 300, height: 200), url)
        let hash = try TestEnvironment.sha(url)
        let store = try TestEnvironment.recoveryStore()
        let result = try #require(TestEnvironment.result(try await TestEnvironment.run(url, pipeline: pipeline(store))))
        let recordID = try #require(result.recoveryRecordID)
        let record = try #require(await store.record(recordID))
        let edited = Data("edited in another app".utf8)
        try edited.write(to: url)
        var committer = AtomicFileCommitter(recoveryStore: store)
        committer.moveToTrash = { try FileManager.default.moveItem(at: $0, to: trash); return trash }
        try await committer.revert(record: record, destination: url)
        #expect(try TestEnvironment.sha(url) == hash)
        #expect(try Data(contentsOf: trash) == edited)
    }

    /// photo.png, photo.jpg… converted to one format all want the same name.
    @Test(arguments: [CollisionPolicy.keepBothWithNumber, .overwritePreviousOutput])
    func imagesWithTheSameNameKeepTheirOwnOutput(collision: CollisionPolicy) async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let output = directory.appending(path: "out", directoryHint: .isDirectory)
        var sources: [URL] = []
        for index in 0..<8 {
            let folder = directory.appending(path: "in\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            sources.append(folder.appending(path: "photo.png"))
            try FixtureFactory.png(FixtureFactory.screenshot(width: 200 + index, height: 120), sources[index])
        }
        let pipeline = pipeline(try TestEnvironment.recoveryStore())
        func batch() async throws -> Set<URL> {
            let id = UUID()
            return await withTaskGroup(of: URL?.self) { group in
                for source in sources {
                    let job = OptimizationJob(itemID: UUID(), sourceURL: source, batchID: id, settings: TestEnvironment.settings(),
                                              output: OutputPlan(mode: .exportToFolder, collision: collision, exportRoot: output))
                    group.addTask {
                        guard case .optimized(let result) = await pipeline.run(job) else { return nil }
                        return result.outputURL
                    }
                }
                return await group.reduce(into: []) { if let url = $1 { $0.insert(url) } }
            }
        }
        let first = try await batch()
        #expect(first.count == sources.count)
        #expect(Set(first.compactMap { TestEnvironment.decode($0)?.width }).count == sources.count)
        let second = try await batch()
        #expect(second.count == sources.count)
        let files = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        #expect(files.count == (collision == .overwritePreviousOutput ? sources.count : 2 * sources.count))
    }

    /// ExFAT and FAT drives have no exclusive rename; saving there used to fail.
    @Test(arguments: [true, false])
    func movingNeverReplacesAnExistingFile(hasExclusiveRename: Bool) throws {
        let directory = try TestEnvironment.temporaryDirectory("move")
        let source = directory.appending(path: "new"), taken = directory.appending(path: "taken"), free = directory.appending(path: "free")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: taken)
        #expect(AtomicFileCommitter.moveWithoutReplacing(source.path, taken.path, hasExclusiveRename: hasExclusiveRename) == EEXIST)
        #expect(try Data(contentsOf: taken) == Data("old".utf8))
        #expect(AtomicFileCommitter.moveWithoutReplacing(source.path, free.path, hasExclusiveRename: hasExclusiveRename) == 0)
        #expect(try Data(contentsOf: free) == Data("new".utf8))
        #expect(AtomicFileCommitter.moveWithoutReplacing(source.path, source.path + "-2", hasExclusiveRename: hasExclusiveRename) == ENOENT)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["free", "taken"])
    }

    // MARK: Odd input

    @Test(arguments: ["width=\"99999999999999999999\" height=\"99999999999999999999\"", "viewBox=\"0 0 1e300 1e300\"",
                      "viewBox=\"0 0 inf inf\"", "width=\"nan\" height=\"5\"", "width=\"0\" height=\"-3\""])
    func svgWithAbsurdDimensionsDoesNotCrash(attributes: String) async throws {
        let url = try TestEnvironment.temporaryDirectory("svg").appending(path: "a.svg")
        let text = "<svg xmlns=\"http://www.w3.org/2000/svg\" \(attributes)><!-- c --><rect width=\"10\" height=\"10\"/></svg>"
        try Data(text.utf8).write(to: url)
        let outcome = try await TestEnvironment.run(url)
        #expect(!outcome.isCancelled)
        _ = PixelComparison.renderSVG(Data(text.utf8))
    }

    @Test func deeplyNestedSVGDoesNotCrash() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "deep.svg")
        let depth = 200_000
        try Data(("<svg xmlns=\"http://www.w3.org/2000/svg\">" + String(repeating: "<g>", count: depth)
            + String(repeating: "</g>", count: depth) + "</svg>").utf8).write(to: url)
        #expect((try await TestEnvironment.run(url)).isFailed)
        #expect(ThumbnailPipeline.render(url: url, maxPixelSize: 96) == nil)

        // Ordinary nesting, comments, CDATA and ">" in attributes don't trip the check.
        let levels = SVGMinifier.maximumDepth - 2 // plus <svg> and <style>
        let fine = "<?xml version=\"1.0\"?><svg xmlns=\"http://www.w3.org/2000/svg\">" + String(repeating: "<g id=\"a>b\"><!-- <g> -->", count: levels)
            + "<style><![CDATA[ g > g {} <g> ]]></style>" + String(repeating: "</g>", count: levels) + String(repeating: "<g/>", count: 5000) + "</svg>"
        #expect(!SVGMinifier.isNestedTooDeeply(Data(fine.utf8)))
        #expect(throws: Never.self) { try SVGMinifier.minify(Data(fine.utf8), options: SVGMinifier.Options()) }
    }

    @Test func spacesInsideForeignObjectAreKept() throws {
        let text = "<svg xmlns=\"http://www.w3.org/2000/svg\"><foreignObject width=\"9\" height=\"9\">"
            + "<p xmlns=\"http://www.w3.org/1999/xhtml\">one <b>two</b> <i>three</i></p></foreignObject></svg>"
        let minified = try SVGMinifier.minify(Data(text.utf8), options: SVGMinifier.Options())
        #expect(String(decoding: minified, as: UTF8.self).contains("</b> <i>"))
    }

    @Test func enormousDeclaredSizeIsRefused() async throws {
        var analysis = ImageAnalysis(format: .png, fileSize: 100)
        analysis.pixelWidth = Int(UInt32.max)
        analysis.pixelHeight = Int(UInt32.max)
        analysis.hasAlpha = true
        #expect(MemoryBudget.estimate(for: analysis) > Int64(1) << 50)
        #expect(analysis.pixelCount > 0)

        // A GIF of a few bytes that declares 65535 × 65535 pixels, and a PNG with the largest legal size.
        let directory = try TestEnvironment.temporaryDirectory()
        let gif = directory.appending(path: "bomb.gif")
        try Data(Array("GIF89a".utf8) + [0xFF, 0xFF, 0xFF, 0xFF, 0x80, 0, 0, 0, 0, 0, 255, 255, 255,
                                         0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x44, 1, 0, 0x3B]).write(to: gif)
        #expect(!(try await TestEnvironment.run(gif)).isOptimized)
        let png = directory.appending(path: "bomb.png")
        let header = Data([0x7F, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF, 8, 6, 0, 0, 0])
        try (Data(PNGChunks.signature) + PNGChunks.makeChunk(type: "IHDR", data: header)
            + PNGChunks.makeChunk(type: "IDAT", data: Data([0x78, 0x9C, 3, 0, 0, 0, 0, 1]))
            + PNGChunks.makeChunk(type: "IEND", data: Data())).write(to: png)
        #expect(!(try await TestEnvironment.run(png)).isOptimized)
    }

    /// "Linear sRGB" contains "sRGB" but renders much darker without its profile.
    @Test func onlyRealSRGBProfilesAreRemoved() async throws {
        #expect(PixelComparison.rendersLikeSRGB(try #require(CGColorSpace(name: CGColorSpace.sRGB))))
        #expect(!PixelComparison.rendersLikeSRGB(try #require(CGColorSpace(name: CGColorSpace.displayP3))))
        let linear = try #require(CGColorSpace(name: CGColorSpace.linearSRGB))
        #expect(!PixelComparison.rendersLikeSRGB(linear))

        let url = try TestEnvironment.temporaryDirectory().appending(path: "linear.jpg")
        try FixtureFactory.write(FixtureFactory.photo(width: 320, height: 240, space: linear), to: url, type: .jpeg)
        let before = TestEnvironment.properties(url)[kCGImagePropertyProfileName] as? String
        #expect(before?.lowercased().contains("srgb") == true, "\(before ?? "no profile")")
        var policy = MetadataPolicy.standard
        policy.colorProfile = .removeRedundantSRGB
        #expect(try await TestEnvironment.run(url, metadata: policy).isOptimized)
        #expect(TestEnvironment.properties(url)[kCGImagePropertyProfileName] as? String == before)
    }

    // MARK: Scheduling

    @Test func anItemIsNotRestartedWhileItsCancelledRunIsStopping() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "slow.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 2000, height: 1500, seed: 3), url)
        let coordinator = OptimizationCoordinator(pipeline: pipeline(try TestEnvironment.recoveryStore()),
                                                  resources: AdaptiveResourceController())
        let job = OptimizationJob(itemID: UUID(), sourceURL: url, batchID: UUID(),
                                  settings: TestEnvironment.settings(effort: .maximum), output: OutputPlan(mode: .replaceSafely))
        #expect(await coordinator.launch(job, events: { _ in }, completion: { _ in }))
        try await Task.sleep(for: .milliseconds(300))
        await coordinator.cancelAll()
        #expect(await coordinator.activeCount == 0)
        if await coordinator.unfinishedCount > 0 {
            #expect(await coordinator.launch(job, events: { _ in }, completion: { _ in }) == false)
        }
        for _ in 0..<100 where await coordinator.unfinishedCount > 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await coordinator.unfinishedCount == 0)
        #expect(await coordinator.launch(job, events: { _ in }, completion: { _ in }))
        await coordinator.cancelAll()
    }

    // MARK: Stress

    /// Random damage to every format: nothing crashes, and a file that isn't
    /// optimized keeps its bytes.
    @Test func damagedFilesNeverCrashOrChange() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        var fixtures: [URL] = []
        func add(_ name: String, _ make: (URL) throws -> Void) throws {
            fixtures.append(directory.appending(path: name))
            try make(fixtures.last!)
        }
        try add("a.png") { try FixtureFactory.png(FixtureFactory.screenshot(width: 160, height: 100), $0) }
        try add("a.jpg") { try FixtureFactory.jpeg($0, width: 160, height: 120) }
        try add("a.gif") { try FixtureFactory.animatedGIF($0, frames: 4, width: 60, height: 40) }
        try add("a.tiff") { try FixtureFactory.tiff($0, pages: 2, width: 60, height: 40) }
        let webp = directory.appending(path: "a.webp")
        try await TestEnvironment.makeWebP(webp, lossless: true, width: 80, height: 60)
        fixtures.append(webp)
        let converted = try await TestEnvironment.run(directory.appending(path: "a.jpg"), mode: .saveBeside, conversion: .jxl)
        fixtures.append(try #require(TestEnvironment.result(converted)).outputURL)

        let pipeline = pipeline(try TestEnvironment.recoveryStore())
        var random = SystemRandomNumberGenerator()
        let deadline = ContinuousClock.now + .seconds(15)
        var runs = 0
        while ContinuousClock.now < deadline, runs < 300 {
            let source = fixtures[runs % fixtures.count]
            var data = try Data(contentsOf: source)
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                data[Int.random(in: 0..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
            }
            if runs % 5 == 0 { data = data.prefix(Int.random(in: 0..<data.count, using: &random)) }
            let url = directory.appending(path: "damaged-\(runs).\(source.pathExtension)")
            try data.write(to: url)
            let outcome = try await TestEnvironment.run(url, pipeline: pipeline)
            if !outcome.isOptimized { #expect(try Data(contentsOf: url) == data) }
            try FileManager.default.removeItem(at: url)
            runs += 1
        }
        print("PERF damaged-file runs=\(runs)")
        #expect(runs >= 10)
    }

    @Test func comparisonOfIdenticalPixelsIsFast() throws {
        let image = FixtureFactory.photo(width: 4000, height: 3000, seed: 5)
        let left = try #require(PixelComparison.render(image, width: 4000, height: 3000, space: FixtureFactory.sRGB, bits: 16))
        let right = try #require(PixelComparison.render(image, width: 4000, height: 3000, space: FixtureFactory.sRGB, bits: 16))
        defer { left.release(); right.release() }
        var difference = PixelDifference.identical
        let started = clock()
        difference = PixelComparison.difference(left, right)
        print("PERF compare-12MP-16bit cpu=\(Double(clock() - started) / Double(CLOCKS_PER_SEC) * 1000)ms")
        #expect(difference == .identical)
        right.data.storeBytes(of: 0xFF, toByteOffset: 8 * 4000 * 1500 + 1, as: UInt8.self)
        #expect(PixelComparison.difference(left, right).maximum > 0)
    }

    @Test func longAnimationIsValidatedInReasonableTime() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "long.gif")
        try FixtureFactory.animatedGIF(url, frames: 240, width: 320, height: 240)
        let started = ContinuousClock.now
        let outcome = try await TestEnvironment.run(url)
        print("PERF gif-240-frames=\(PerformanceTests.milliseconds(started.duration(to: .now)))ms \(outcome)")
        #expect(!outcome.isFailed, "\(outcome)")
    }
}
