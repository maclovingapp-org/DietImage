import AppKit
import Foundation
import DietImageKit

// dietimage — command-line companion for Diet Image.
// Headless mode runs the same validated pipeline as the app; `open` hands files
// to the visible app and returns immediately.

func writeError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func writeOutput(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

struct CLIItemReport: Encodable {
    var file: String
    var status: String
    var originalBytes: Int64?
    var resultBytes: Int64?
    var savedBytes: Int64
    var lossy: Bool
    var output: String?
    var message: String?
}

struct CLIReport: Encodable {
    var version: String
    var preset: String
    var outputMode: String
    var totalItems: Int
    var succeeded: Int
    var failed: Int
    var skipped: Int
    var originalBytes: Int64
    var resultBytes: Int64
    var savedBytes: Int64
    var cancelled: Bool
    var items: [CLIItemReport]
}

actor ReportCollector {
    var items: [CLIItemReport] = []
    var succeeded = 0
    var failed = 0
    var skipped = 0
    var original: Int64 = 0
    var result: Int64 = 0

    func add(job: OptimizationJob, outcome: JobOutcome, quiet: Bool, verbose: Bool) {
        let name = job.sourceURL.path(percentEncoded: false)
        var report = CLIItemReport(file: name, status: "", savedBytes: 0, lossy: false)
        var line: String
        switch outcome {
        case .optimized(let value):
            succeeded += 1
            original += value.originalSize
            result += value.finalSize
            report.status = value.warnings.isEmpty ? "optimized" : "optimized-with-warnings"
            report.originalBytes = value.originalSize
            report.resultBytes = value.finalSize
            report.savedBytes = value.bytesSaved
            report.lossy = value.wasLossy
            report.output = value.outputURL.path(percentEncoded: false)
            report.message = value.warnings.first?.message
            line = "✓ \(job.sourceURL.lastPathComponent)  \(Formatting.bytes(value.originalSize)) → \(Formatting.bytes(value.finalSize))  (−\(Formatting.percent(value.fractionSaved)))\(value.wasLossy ? " lossy" : "")"
        case .alreadyOptimal(let value):
            succeeded += 1
            original += value.originalSize
            result += value.originalSize
            report.status = "already-optimal"
            report.originalBytes = value.originalSize
            report.resultBytes = value.originalSize
            line = "= \(job.sourceURL.lastPathComponent)  already optimal"
        case .skipped(let reason, _):
            skipped += 1
            report.status = "skipped"
            report.message = reason.message
            line = "- \(job.sourceURL.lastPathComponent)  skipped: \(reason.message)"
        case .failed(let failure, _):
            failed += 1
            report.status = "failed"
            report.message = failure.message
            line = "✗ \(job.sourceURL.lastPathComponent)  \(failure.message)"
        case .cancelled:
            report.status = "cancelled"
            line = "! \(job.sourceURL.lastPathComponent)  cancelled"
        }
        items.append(report)
        if !quiet { writeError(line) }
        if verbose {
            let candidates: [CandidateReport]
            switch outcome {
            case .optimized(let value), .alreadyOptimal(let value): candidates = value.candidates
            default: candidates = []
            }
            for candidate in candidates {
                let size = candidate.byteCount.map { Formatting.bytes($0) } ?? "-"
                let similarity = candidate.similarity.map { String(format: " ssim=%.4f", $0) } ?? ""
                writeError("    · \(candidate.engine.displayName) [\(candidate.label)] \(size) \(candidate.verdictDescription)\(similarity)\(candidate.detail.map { ": " + $0 } ?? "")")
            }
        }
    }
}

@main
struct DietImageCommand {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let options: CommandLineOptions
        do {
            options = try CommandLineOptions.parse(arguments)
        } catch {
            writeError("dietimage: \(error)")
            exit(CommandLineOptions.ExitCode.invalidInput.rawValue)
        }
        let info = BuildInfo.current
        switch options.command {
        case .help:
            writeOutput(CommandLineOptions.helpText)
            exit(0)
        case .version:
            writeOutput("dietimage \(info.displayVersion) (\(info.channel))")
            exit(0)
        case .formats:
            writeOutput(FormatCapability.markdownTable())
            exit(0)
        case .open:
            exit(await openInApp(options))
        case .optimize:
            exit(await optimize(options, version: info.displayVersion))
        }
    }

    static func openInApp(_ options: CommandLineOptions) async -> Int32 {
        let urls = options.paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }
        guard missing.isEmpty else {
            writeError("dietimage: not found: \(missing.map(\.path).joined(separator: ", "))")
            return CommandLineOptions.ExitCode.invalidInput.rawValue
        }
        var appURL: URL?
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let candidate = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if candidate.pathExtension == "app" { appURL = candidate }
        }
        if appURL == nil {
            appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.macloving.dietimage")
        }
        guard let appURL else {
            writeError("dietimage: Diet Image.app could not be found.")
            return CommandLineOptions.ExitCode.failure.rawValue
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration)
            if !options.quiet { writeError("Added \(urls.count) item(s) to Diet Image.") }
            return 0
        } catch {
            writeError("dietimage: \(error.localizedDescription)")
            return CommandLineOptions.ExitCode.failure.rawValue
        }
    }

    static func optimize(_ options: CommandLineOptions, version: String) async -> Int32 {
        // Collect inputs.
        var files: [(url: URL, relative: String)] = []
        var seen = Set<FileIdentity>()
        for path in options.paths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                writeError("dietimage: not found: \(path)")
                return CommandLineOptions.ExitCode.invalidInput.rawValue
            }
            if isDirectory.boolValue {
                let scanOptions = ScanOptions(maximumDepth: options.recursive ? 32 : 0)
                do {
                    for try await event in FolderScan(root: url, options: scanOptions) {
                        if case .files(let found, _) = event {
                            for file in found where seen.insert(file.identity).inserted {
                                files.append((file.url, file.relativeDirectory))
                            }
                        }
                    }
                } catch {
                    writeError("dietimage: couldn't scan \(path): \(error.localizedDescription)")
                }
            } else if let identity = FileSnapshot.identity(of: url), seen.insert(identity).inserted {
                files.append((url, ""))
            }
        }
        guard !files.isEmpty else {
            writeError("dietimage: no supported images found.")
            return CommandLineOptions.ExitCode.invalidInput.rawValue
        }

        let globals = GlobalOptimizationOptions(effort: options.effort, metadata: options.resolvedMetadata,
                                                conversionTarget: options.format, automaticFormat: options.automaticFormat,
                                                targetBytes: options.maxBytes)
        let settings = PresetResolver.resolve(options.resolvedPreset, options: globals)
        let exportRoot = options.outputDirectory.map { URL(fileURLWithPath: $0).standardizedFileURL }
        if let exportRoot {
            try? FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        }
        let batchID = UUID()
        let jobs = files.map { file in
            OptimizationJob(itemID: UUID(), sourceURL: file.url, batchID: batchID, settings: settings,
                            output: OutputPlan(mode: options.outputMode, suffix: options.suffix, exportRoot: exportRoot,
                                               relativeDirectory: file.relative))
        }
        if !options.quiet {
            writeError("Optimizing \(jobs.count) image(s) with the \(options.resolvedPreset.name) preset"
                + (settings.allowsLossy ? " (lossy)" : "") + "…")
        }

        var conditions = ResourceConditions.current
        conditions.manualJobLimit = options.jobs
        let resources = AdaptiveResourceController(conditions: conditions)
        let pipeline = OptimizationPipeline(registry: .shared, committer: AtomicFileCommitter(recoveryStore: .shared),
                                            cache: .shared, memory: MemoryBudget(limit: resources.policy.memoryBudgetBytes))
        let coordinator = OptimizationCoordinator(pipeline: pipeline, resources: resources)
        let collector = ReportCollector()
        let quiet = options.quiet
        let verbose = options.verbose

        // Ctrl-C cancels cooperatively: running engines are terminated and
        // nothing partial is ever written.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let work = Task {
            await BatchRunner(coordinator: coordinator).run(jobs) { job, outcome in
                Task { await collector.add(job: job, outcome: outcome, quiet: quiet, verbose: verbose) }
            }
        }
        interrupt.setEventHandler {
            writeError("\ndietimage: cancelling…")
            work.cancel()
        }
        interrupt.resume()
        await work.value
        let cancelled = work.isCancelled
        // Let the last collector updates land.
        while await collector.items.count < jobs.count && !cancelled {
            await Task.yield()
        }
        await ResultCache.shared.persist()

        let items = await collector.items
        let succeeded = await collector.succeeded
        let failed = await collector.failed
        let skipped = await collector.skipped
        let original = await collector.original
        let result = await collector.result
        if options.json {
            let report = CLIReport(version: version, preset: options.resolvedPreset.name,
                                   outputMode: options.outputMode.rawValue, totalItems: jobs.count, succeeded: succeeded,
                                   failed: failed, skipped: skipped, originalBytes: original, resultBytes: result,
                                   savedBytes: max(0, original - result), cancelled: cancelled, items: items)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report) { writeOutput(String(decoding: data, as: UTF8.self)) }
        }
        if !quiet {
            let saved = max(0, original - result)
            let fraction = original > 0 ? Double(saved) / Double(original) : 0
            writeError("Done: \(succeeded) succeeded, \(failed) failed, \(skipped) skipped. Saved \(Formatting.bytes(saved)) (\(Formatting.percent(fraction))).")
        }
        return CommandLineOptions.exitCode(succeeded: succeeded, failed: failed, cancelled: cancelled).rawValue
    }
}
