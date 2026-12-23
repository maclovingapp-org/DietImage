import CoreGraphics
import Foundation
@testable import DietImageKit
import Testing

/// Performance checks with explicit budgets. Timings are printed so they can be
/// recorded in Docs/Performance.md; budgets are generous enough to hold on an
/// entry-level Apple-silicon Mac.
@Suite("Performance", .serialized)
struct PerformanceTests {
    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test func thousandItemQueueOperationsAreFast() {
        let rows = (0..<1000).map { index in
            QueueRowSnapshot(id: UUID(), order: index, fileName: "image-\(index).jpg", path: "/x/image-\(index).jpg",
                             format: index % 2 == 0 ? .jpeg : .png, state: index % 3 == 0 ? .completed : .waiting,
                             originalSize: Int64(1000 + index), resultSize: index % 3 == 0 ? Int64(500 + index) : nil,
                             bytesSaved: index % 3 == 0 ? 500 : 0, fractionSaved: index % 3 == 0 ? 0.4 : 0,
                             addedAt: Date(), wasLossy: false)
        }
        let clock = ContinuousClock()
        let summarize = clock.measure { _ = QueueLogic.summarize(rows) }
        let filter = clock.measure { _ = QueueLogic.filter(rows, filter: .completed, search: "image-9") }
        let sort = clock.measure { _ = QueueLogic.sort(rows, by: .savings, ascending: false) }
        var summary = QueueLogic.summarize(rows)
        let incremental = clock.measure {
            for row in rows.prefix(1000) {
                summary.remove(row)
                summary.add(row)
            }
        }
        print("PERF queue1000 summarize=\(Self.milliseconds(summarize))ms filter=\(Self.milliseconds(filter))ms sort=\(Self.milliseconds(sort))ms 1000-incremental-updates=\(Self.milliseconds(incremental))ms")
        #expect(summarize < .milliseconds(50))
        #expect(filter < .milliseconds(50))
        #expect(sort < .milliseconds(100))
        #expect(incremental < .milliseconds(50))
    }

    @Test func folderScanOfThousandsOfFiles() async throws {
        let root = try TestEnvironment.temporaryDirectory()
        for folder in 0..<20 {
            let directory = root.appending(path: "d\(folder)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for index in 0..<150 {
                try Data([0xFF, 0xD8, 0xFF]).write(to: directory.appending(path: "i\(index).jpg"))
                if index % 10 == 0 { try Data("x".utf8).write(to: directory.appending(path: "n\(index).txt")) }
            }
        }
        let clock = ContinuousClock()
        var count = 0
        var batches = 0
        var largestBatch = 0
        let elapsed = try await clock.measure {
            for try await event in FolderScan(root: root) {
                if case .files(let files, _) = event {
                    count += files.count
                    batches += 1
                    largestBatch = max(largestBatch, files.count)
                }
            }
        }
        print("PERF scan3000 files=\(count) batches=\(batches) elapsed=\(Self.milliseconds(elapsed))ms")
        #expect(count == 3000)
        // Batches flush at folder boundaries once 250 files are pending, so a
        // batch never exceeds 250 + one folder's worth (150 here).
        #expect(largestBatch <= 400, "Scans must deliver bounded batches for backpressure")
        #expect(batches >= 8)
        #expect(elapsed < .seconds(3))
    }

    @Test func thumbnailCacheMemoryIsBounded() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let pipeline = ThumbnailPipeline(capacityBytes: 2 * 1024 * 1024)
        for index in 0..<40 {
            let url = directory.appending(path: "t\(index).png")
            try FixtureFactory.png(FixtureFactory.photo(width: 1200, height: 900, seed: UInt64(index)), url)
            let image = await pipeline.thumbnail(for: url, maxPixelSize: 96)
            #expect(image.map { max($0.width, $0.height) } ?? 0 <= 96, "Thumbnails must be downsampled")
        }
        let bytes = await pipeline.cachedBytes
        print("PERF thumbnails cached=\(await pipeline.cachedCount) bytes=\(bytes)")
        #expect(bytes <= 2 * 1024 * 1024)
    }

    @Test func mixedBatchThroughput() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        var jobs: [OptimizationJob] = []
        for index in 0..<24 {
            let url: URL
            switch index % 4 {
            case 0:
                url = directory.appending(path: "p\(index).jpg")
                try FixtureFactory.jpeg(url, width: 1024, height: 768, seed: UInt64(index))
            case 1:
                url = directory.appending(path: "s\(index).png")
                try FixtureFactory.png(FixtureFactory.screenshot(width: 1024, height: 640), url)
            case 2:
                url = directory.appending(path: "a\(index).gif")
                try FixtureFactory.animatedGIF(url, frames: 6)
            default:
                url = directory.appending(path: "i\(index).svg")
                try FixtureFactory.svgIcon.write(to: url, atomically: true, encoding: .utf8)
            }
            jobs.append(OptimizationJob(itemID: UUID(), sourceURL: url, batchID: UUID(), settings: TestEnvironment.settings(effort: .normal),
                                        output: OutputPlan(mode: .replaceSafely)))
        }
        let bytesBefore = try jobs.reduce(Int64(0)) { $0 + (try FileSnapshot.size(of: $1.sourceURL)) }
        let coordinator = OptimizationCoordinator(pipeline: try TestEnvironment.pipeline(), resources: AdaptiveResourceController())
        let outcomes = LockedBox<[JobOutcome]>([])
        let clock = ContinuousClock()
        let batch = jobs
        let elapsed = await clock.measure {
            await BatchRunner(coordinator: coordinator).run(batch) { _, outcome in outcomes.mutate { $0.append(outcome) } }
        }
        let bytesAfter = try jobs.reduce(Int64(0)) { $0 + (try FileSnapshot.size(of: $1.sourceURL)) }
        let failures = outcomes.value.filter(\.isFailed).count
        print("PERF mixed24 elapsed=\(Self.milliseconds(elapsed))ms before=\(bytesBefore) after=\(bytesAfter) images/s=\(Double(jobs.count) / (Self.milliseconds(elapsed) / 1000))")
        #expect(outcomes.value.count == jobs.count)
        #expect(failures == 0)
        #expect(bytesAfter < bytesBefore)
        #expect(elapsed < .seconds(60))
    }

    @Test func cacheReuseSkipsWork() async throws {
        let url = try TestEnvironment.temporaryDirectory().appending(path: "optimal.png")
        try FixtureFactory.png(FixtureFactory.screenshot(width: 1200, height: 800), url)
        let cache = ResultCache(file: nil)
        let pipeline = try TestEnvironment.pipeline(cache: cache)
        _ = try await TestEnvironment.run(url, pipeline: pipeline, effort: .normal) // optimizes
        let clock = ContinuousClock()
        var second: JobOutcome = .cancelled
        let measured = try await clock.measure { second = try await TestEnvironment.run(url, pipeline: pipeline, effort: .normal) }
        var third: JobOutcome = .cancelled
        let cached = try await clock.measure { third = try await TestEnvironment.run(url, pipeline: pipeline, effort: .normal) }
        print("PERF cache second-run=\(Self.milliseconds(measured))ms cached-run=\(Self.milliseconds(cached))ms hits=\(await cache.hits)")
        if second.isAlreadyOptimal {
            #expect(third.isAlreadyOptimal)
            #expect(await cache.hits == 1)
            #expect(cached < measured)
        }
    }

    @Test func queuedCancellationResponseIsImmediate() async throws {
        let directory = try TestEnvironment.temporaryDirectory()
        let url = directory.appending(path: "slow.png")
        try FixtureFactory.png(FixtureFactory.photo(width: 3000, height: 2000, seed: 3), url)
        let pipeline = try TestEnvironment.pipeline()
        let job = OptimizationJob(itemID: UUID(), sourceURL: url, batchID: UUID(), settings: TestEnvironment.settings(effort: .maximum),
                                  output: OutputPlan(mode: .replaceSafely))
        let task = Task { await pipeline.run(job) }
        try await Task.sleep(for: .milliseconds(700))
        let clock = ContinuousClock()
        let start = clock.now
        task.cancel()
        let outcome = await task.value
        let elapsed = start.duration(to: clock.now)
        print("PERF cancel-during-engine elapsed=\(Self.milliseconds(elapsed))ms outcome=\(outcome)")
        #expect(elapsed < .milliseconds(250))
    }
}
