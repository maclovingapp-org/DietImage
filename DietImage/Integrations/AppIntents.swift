import AppIntents
import Foundation
import DietImageKit
import UniformTypeIdentifiers

enum PresetChoice: String, AppEnum {
    case lossless
    case balanced
    case smallest

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    static let caseDisplayRepresentations: [PresetChoice: DisplayRepresentation] = [
        .lossless: DisplayRepresentation(title: "Lossless", subtitle: "Pixel-identical output"),
        .balanced: DisplayRepresentation(title: "Balanced", subtitle: "Conservative lossy compression"),
        .smallest: DisplayRepresentation(title: "Smallest", subtitle: "Strong lossy compression"),
    ]

    var preset: OptimizationPreset {
        switch self {
        case .lossless: .lossless
        case .balanced: .balanced
        case .smallest: .smallest
        }
    }
}

/// Optimizes the given images on this Mac and returns optimized copies.
/// Inputs are never modified; results are written to a private temporary
/// folder and handed back to Shortcuts.
struct OptimizeImagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Optimize Images"
    static let description = IntentDescription(
        "Optimizes images with Diet Image entirely on this Mac and returns the optimized copies. The originals are not changed.")

    @Parameter(title: "Images", supportedContentTypes: [.image, .svg])
    var images: [IntentFile]

    @Parameter(title: "Preset", default: .lossless)
    var preset: PresetChoice

    static var parameterSummary: some ParameterSummary {
        Summary("Optimize \(\.$images) using \(\.$preset)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let work = FileManager.default.temporaryDirectory.appending(path: "DietImage-Intent-\(UUID().uuidString)")
        let inputs = work.appending(path: "in")
        let outputs = work.appending(path: "out")
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        var jobs: [OptimizationJob] = []
        let batchID = UUID()
        let settings = PresetResolver.resolve(preset.preset, options: GlobalOptimizationOptions())
        for (index, file) in images.enumerated() {
            let name = file.filename.isEmpty ? "image-\(index + 1)" : file.filename
            let inputDirectory = inputs.appending(path: String(index))
            try FileManager.default.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
            let input = inputDirectory.appending(path: (name as NSString).lastPathComponent)
            try file.data.write(to: input)
            let plan = OutputPlan(mode: .exportToFolder, exportRoot: outputs, relativeDirectory: String(index))
            jobs.append(OptimizationJob(itemID: UUID(), sourceURL: input, batchID: batchID, settings: settings, output: plan))
        }
        let resources = AdaptiveResourceController()
        let pipeline = OptimizationPipeline(registry: .shared, committer: AtomicFileCommitter(recoveryStore: .shared),
                                            cache: nil, memory: MemoryBudget(limit: resources.policy.memoryBudgetBytes))
        let runner = BatchRunner(coordinator: OptimizationCoordinator(pipeline: pipeline, resources: resources))
        let collector = IntentResultCollector()
        await runner.run(jobs) { job, outcome in
            Task { await collector.record(job: job, outcome: outcome) }
        }
        let results = await collector.waitFor(count: jobs.count)
        var files: [IntentFile] = []
        var original: Int64 = 0
        var optimized: Int64 = 0
        for (job, outcome) in results {
            switch outcome {
            case .optimized(let result):
                original += result.originalSize
                optimized += result.finalSize
                files.append(IntentFile(fileURL: result.outputURL, filename: result.outputURL.lastPathComponent,
                                        type: result.outputFormat.utType))
            default:
                let size = (try? FileSnapshot.size(of: job.sourceURL)) ?? 0
                original += size
                optimized += size
                files.append(IntentFile(fileURL: job.sourceURL, filename: job.sourceURL.lastPathComponent))
            }
        }
        let saved = max(0, original - optimized)
        let percent = original > 0 ? Formatting.percent(Double(saved) / Double(original)) : Formatting.percent(0)
        return .result(value: files, dialog: "Optimized \(files.count) image\(files.count == 1 ? "" : "s"), saving \(Formatting.bytes(saved)) (\(percent)).")
    }
}

actor IntentResultCollector {
    private var results: [(OptimizationJob, JobOutcome)] = []
    private var waiter: (count: Int, continuation: CheckedContinuation<[(OptimizationJob, JobOutcome)], Never>)?

    func record(job: OptimizationJob, outcome: JobOutcome) {
        results.append((job, outcome))
        if let waiter, results.count >= waiter.count {
            self.waiter = nil
            waiter.continuation.resume(returning: results)
        }
    }

    func waitFor(count: Int) async -> [(OptimizationJob, JobOutcome)] {
        if results.count >= count { return results }
        return await withCheckedContinuation { waiter = (count, $0) }
    }
}

/// Adds files to the visible queue (same as dropping them on the window).
struct AddToQueueIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Images to Diet Image"
    static let description = IntentDescription("Adds images or folders to Diet Image's queue using your current preset and output behavior.")
    static let openAppWhenRun = true

    @Parameter(title: "Images or Folders", supportedContentTypes: [.image, .svg, .folder])
    var files: [IntentFile]

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let urls = files.compactMap(\.fileURL)
        guard let model = ScriptingSupport.model else { return .result(dialog: "Diet Image isn't ready yet.") }
        model.queue.add(urls)
        return .result(dialog: "Added \(urls.count) item\(urls.count == 1 ? "" : "s") to Diet Image.")
    }
}

/// Reports the queue's state.
struct QueueStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Diet Image Queue Status"
    static let description = IntentDescription("Returns how many items are queued, finished and how many bytes were saved.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = ScriptingSupport.model else {
            return .result(value: "Diet Image isn't running.", dialog: "Diet Image isn't running.")
        }
        let text = ScriptingSupport.statusText(model.queue)
        return .result(value: text, dialog: "\(text)")
    }
}

struct DietImageShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OptimizeImagesIntent(), phrases: ["Optimize images with \(.applicationName)"],
                    shortTitle: "Optimize Images", systemImageName: "arrow.down.right.and.arrow.up.left")
        AppShortcut(intent: QueueStatusIntent(), phrases: ["Get \(.applicationName) queue status"],
                    shortTitle: "Queue Status", systemImageName: "list.bullet.rectangle")
    }
}
