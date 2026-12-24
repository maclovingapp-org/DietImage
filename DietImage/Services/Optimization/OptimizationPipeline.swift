import Foundation

/// One unit of work: optimize a single file according to fully resolved settings.
public struct OptimizationJob: Sendable, Hashable {
    public var itemID: UUID
    public var sourceURL: URL
    public var batchID: UUID
    public var settings: OptimizationSettings
    public var output: OutputPlan
    public var previouslyLossy: Bool
    public var engineTimeout: Duration

    public init(itemID: UUID, sourceURL: URL, batchID: UUID, settings: OptimizationSettings, output: OutputPlan,
                previouslyLossy: Bool = false, engineTimeout: Duration = .seconds(600)) {
        self.itemID = itemID
        self.sourceURL = sourceURL
        self.batchID = batchID
        self.settings = settings
        self.output = output
        self.previouslyLossy = previouslyLossy
        self.engineTimeout = engineTimeout
    }
}

public enum JobEvent: Sendable {
    case stage(ProcessingStage)
    case analyzed(ImageAnalysis)
}

public enum JobOutcome: Sendable {
    case optimized(OptimizationResult)
    case alreadyOptimal(OptimizationResult)
    case skipped(SkipReason, ImageAnalysis?)
    case failed(ItemFailure, ImageAnalysis?)
    case cancelled

    public var itemState: ItemState {
        switch self {
        case .optimized(let result): result.warnings.isEmpty ? .completed(result) : .warning(result)
        case .alreadyOptimal(let result): .alreadyOptimal(result)
        case .skipped(let reason, _): .skipped(reason)
        case .failed(let failure, _): .failed(failure)
        case .cancelled: .cancelled
        }
    }
}

/// The per-file optimization pipeline. The source is never modified until a
/// validated candidate is committed through `AtomicFileCommitter`.
public struct OptimizationPipeline: Sendable {
    public let registry: EngineRegistry
    public let committer: AtomicFileCommitter
    public let cache: ResultCache?
    public let memory: MemoryBudget?

    public init(registry: EngineRegistry = .shared, committer: AtomicFileCommitter = AtomicFileCommitter(),
                cache: ResultCache? = nil, memory: MemoryBudget? = nil) {
        self.registry = registry
        self.committer = committer
        self.cache = cache
        self.memory = memory
    }

    public func run(_ job: OptimizationJob, events: @escaping @Sendable (JobEvent) -> Void = { _ in }) async -> JobOutcome {
        let signpost = Log.signposter.beginInterval("optimize", id: Log.signposter.makeSignpostID())
        defer { Log.signposter.endInterval("optimize", signpost) }
        let started = ContinuousClock.now
        var analysis: ImageAnalysis?
        do {
            events(.stage(.analyzing))
            let snapshot = try FileSnapshot.capture(job.sourceURL)
            guard snapshot.isRegularFile else { return .skipped(.notAFile, nil) }
            let format: ImageFormat
            switch FormatSniffer.sniff(url: job.sourceURL) {
            case .format(let detected): format = detected
            case .unsupported(let detail): return .skipped(.unsupportedFormat(detail), nil)
            }
            // Apply this format's compression level before anything reads the settings.
            var job = job
            job.settings = job.settings.resolved(for: format)
            let inspected = try ImageInspector.analyze(url: job.sourceURL, format: format, fileSize: snapshot.size)
            analysis = inspected
            events(.analyzed(inspected))
            try Task.checkCancellation()

            // A few bytes can declare billions of pixels; decoding those would
            // exhaust the Mac's memory.
            guard MemoryBudget.estimate(for: inspected) <= Int64(clamping: ProcessInfo.processInfo.physicalMemory) else {
                throw ItemFailure(kind: .engineFailed,
                                  message: "The image is too large for this Mac's memory (\(inspected.dimensionsDescription) pixels).",
                                  recovery: "Resize or split it in an image editor first.")
            }

            if let reason = skipReason(for: inspected, job: job) { return .skipped(reason, inspected) }

            // Private working directory; engines only ever see this copy. It is an
            // APFS clone where possible (no data copied) and is hashed once; that
            // hash identifies the content for the cache and the recovery store.
            // Changes to the original after this point are caught before commit
            // (identity, size and modification date are re-checked).
            let workDirectory = AppPaths.workRoot.appending(path: "\(getpid())-\(UUID().uuidString)", directoryHint: .isDirectory)
            try AppPaths.ensureDirectory(workDirectory)
            defer { try? FileManager.default.removeItem(at: workDirectory) }
            let workingCopy = workDirectory.appending(path: "source.\(format.preferredExtension)")
            try committer.cloneOrCopy(from: job.sourceURL, to: workingCopy)
            let sourceHash = try Hashing.sha256(of: workingCopy)
            let engineFingerprint = await registry.fingerprint()
            let cacheKey = ResultCache.key(contentSHA256: sourceHash, settings: job.settings,
                                           engineFingerprint: engineFingerprint)
            if let cache, await cache.isKnownOptimal(cacheKey) {
                return .alreadyOptimal(result(job: job, analysis: inspected, snapshot: snapshot, finalURL: job.sourceURL,
                                              finalSize: snapshot.size, candidates: [], lossy: false, similarity: nil,
                                              recovery: nil, warnings: [], started: started, committed: false,
                                              notes: ["Previously verified as optimal with these settings (cached)."]))
            }

            let reservation = await memory?.reserve(bytes: MemoryBudget.estimate(for: inspected))
            defer { if let reservation { Task { await memory?.release(reservation) } } }
            try Task.checkCancellation()

            let context = EngineContext(workDirectory: workDirectory, workingCopy: workingCopy, analysis: inspected,
                                        settings: job.settings, registry: registry, timeout: job.engineTimeout,
                                        report: { events(.stage($0)) })
            let attempts = try await produceCandidates(format: format, context: context, job: job)
            try Task.checkCancellation()

            events(.stage(.validating))
            // Converting, or fitting a size: the profile may be re-embedded and the
            // result may be larger than a lossless rewrite would be.
            let relaxed = job.settings.changesFormat || job.settings.targetBytes != nil
            let expectations = CandidateValidator.Expectations(
                sourceURL: workingCopy, analysis: inspected, policy: job.settings.metadata,
                minimumSimilarity: job.settings.minimumSimilarity, isConversion: relaxed)
            let selection = try await select(from: attempts, originalSize: snapshot.size, expectations: expectations,
                                             isConversion: job.settings.changesFormat,
                                             targetBytes: job.settings.targetBytes)
            try Task.checkCancellation()

            guard let chosen = selection.chosen else {
                if selection.producedAny {
                    if let cache { await cache.recordOptimal(cacheKey) }
                    return .alreadyOptimal(result(job: job, analysis: inspected, snapshot: snapshot, finalURL: job.sourceURL,
                                                  finalSize: snapshot.size, candidates: selection.reports, lossy: false,
                                                  similarity: nil, recovery: nil, warnings: [], started: started,
                                                  committed: false, notes: []))
                }
                let detail = selection.reports.compactMap(\.detail).first ?? "No optimizer could process this file."
                throw ItemFailure(kind: .engineFailed, message: detail,
                                  recovery: "The file may be damaged or use features the engines don't support.")
            }

            events(.stage(.writing))
            var warnings: [ItemWarning] = []
            if job.previouslyLossy && chosen.candidate.isLossy {
                warnings.append(ItemWarning(kind: .repeatedLossyCompression,
                                            message: "This image was already compressed lossily in this batch; quality loss accumulates.",
                                            recovery: "Revert to the original before trying a different lossy setting."))
            }
            if job.settings.metadata.orientation == .normalize, inspected.orientation != 1, !chosen.candidate.orientationNormalized {
                warnings.append(ItemWarning(kind: .orientationKept,
                                            message: "Orientation flag kept: the image can't be rotated losslessly.",
                                            recovery: "Rotation needs dimensions that are multiples of the JPEG block size."))
            }
            let commit: AtomicFileCommitter.Commit
            switch job.output.mode {
            case .replaceSafely:
                commit = try await committer.replace(original: job.sourceURL, snapshot: snapshot, sourceSHA256: sourceHash,
                                                     candidate: chosen.candidate.url, plan: job.output, batchID: job.batchID,
                                                     policy: job.settings.metadata)
            case .saveBeside, .exportToFolder:
                let tag = OutputPathPlanner.outputTag(batchID: job.batchID, source: job.sourceURL)
                func planned() throws -> URL {
                    try plannedDestination(job: job, format: chosen.candidate.outputFormat, tag: tag)
                }
                commit = try committer.writeNew(
                    candidate: chosen.candidate.url, directory: try planned().deletingLastPathComponent(), tag: tag,
                    snapshot: snapshot, plan: job.output, policy: job.settings.metadata) {
                        let url = try planned()
                        return (url, OutputPathPlanner.isReplaceableOutput(url, tag: tag))
                    }
            }
            warnings += commit.warnings
            return .optimized(result(job: job, analysis: inspected, snapshot: snapshot, finalURL: commit.finalURL,
                                     finalSize: commit.finalSize, candidates: selection.reports,
                                     lossy: chosen.candidate.isLossy, similarity: chosen.similarity,
                                     recovery: commit.recoveryRecordID, warnings: warnings, started: started,
                                     committed: true, notes: commit.notes, outputFormat: chosen.candidate.outputFormat,
                                     candidate: chosen.candidate))
        } catch is CancellationError {
            return .cancelled
        } catch let skip as SkipSignal {
            return .skipped(skip.reason, analysis)
        } catch let failure as ItemFailure {
            if Task.isCancelled { return .cancelled }
            return .failed(failure, analysis)
        } catch OutputPathPlanner.PlanError.collision(let name) {
            return .skipped(.collision(name), analysis)
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(ItemFailure(kind: .internalError, message: Redaction.redact(String(describing: error))), analysis)
        }
    }

    func skipReason(for analysis: ImageAnalysis, job: OptimizationJob) -> SkipReason? {
        let settings = job.settings
        if settings.changesFormat && job.output.mode == .replaceSafely { return .conversionNotAllowedInReplaceMode }
        if settings.targetBytes != nil {
            if analysis.frameCount > 1 { return .animatedNotSupported(analysis.format) }
            if !settings.changesFormat && !TargetSizeEngine.fittableFormats.contains(analysis.format)
                && analysis.fileSize > settings.targetBytes ?? 0 {
                return .targetSizeUnsupported(analysis.format)
            }
        }
        switch analysis.format {
        case .jpeg:
            if analysis.hasSecondaryImages && !settings.metadata.removeSecondaryImages { return .secondaryImagesPresent }
        case .heic, .avif:
            if analysis.frameCount > 1 { return .animatedNotSupported(analysis.format) }
            if !settings.allowsLossy && !settings.changesFormat && settings.targetBytes == nil {
                return .noLosslessOptimizer(analysis.format)
            }
        case .svg:
            if analysis.hasExternalReferences { return .externalReferences }
        default:
            break
        }
        return nil
    }

    func produceCandidates(format: ImageFormat, context: EngineContext, job: OptimizationJob) async throws -> [CandidateAttempt] {
        let settings = job.settings
        let automatic = settings.automaticFormat == true
        if let budget = settings.targetBytes {
            let allowed = FormatCapability.capability(for: format).conversionTargets + [format]
            let formats = (automatic ? TargetSizeEngine.automaticFormats(for: context.analysis)
                : [settings.conversionTarget ?? format]).filter { allowed.contains($0) }
            guard !formats.isEmpty else {
                throw ItemFailure(kind: .engineUnavailable,
                                  message: "\(format.displayName) can't be converted to \((settings.conversionTarget ?? format).displayName).")
            }
            if formats == [format] && context.analysis.fileSize <= budget {
                // Already small enough: only lossless optimization, so no quality is lost.
                var lossless = settings
                lossless.allowsLossy = false
                lossless.minimumSimilarity = 1.0
                return try await sourceCandidates(format: format, context: context.with(settings: lossless))
            }
            return try await TargetSizeEngine.candidates(context, budget: budget, formats: formats)
        }
        if automatic {
            // Every format that can hold this image; the smallest valid one wins.
            var attempts: [CandidateAttempt] = []
            let allowed = FormatCapability.capability(for: format).conversionTargets
            for target in TargetSizeEngine.automaticFormats(for: context.analysis) {
                try Task.checkCancellation()
                if target == format {
                    attempts += try await sourceCandidates(format: format, context: context)
                } else if allowed.contains(target) {
                    attempts.append(try await ImageIOEngine.conversionCandidate(context, target: target))
                }
            }
            return attempts
        }
        if let target = settings.conversionTarget, target != format {
            guard FormatCapability.capability(for: format).conversionTargets.contains(target) else {
                throw ItemFailure(kind: .engineUnavailable,
                                  message: "\(format.displayName) can't be converted to \(target.displayName).")
            }
            return [try await ImageIOEngine.conversionCandidate(context, target: target)]
        }
        return try await sourceCandidates(format: format, context: context)
    }

    /// Optimizations that keep the source format.
    func sourceCandidates(format: ImageFormat, context: EngineContext) async throws -> [CandidateAttempt] {
        switch format {
        case .jpeg: return try await JPEGEngine.candidates(context)
        case .png: return try await PNGEngine.candidates(context)
        case .gif: return try await GIFEngine.candidates(context)
        case .svg: return try await SVGEngine.candidates(context)
        case .webp: return try await WebPEngine.candidates(context)
        case .heic, .avif: return try await ImageIOEngine.reencodeCandidates(context)
        case .tiff: return try await ImageIOEngine.tiffCandidates(context)
        case .jxl: return try await JXLEngine.candidates(context)
        }
    }

    struct Selection {
        var chosen: (candidate: OptimizationCandidate, similarity: Double?)?
        var reports: [CandidateReport]
        var producedAny: Bool
    }

    /// Validates candidates smallest-first and picks the first that passes.
    func select(from attempts: [CandidateAttempt], originalSize: Int64, expectations: CandidateValidator.Expectations,
                isConversion: Bool, targetBytes: Int64? = nil) async throws -> Selection {
        if let targetBytes, attempts.contains(where: { if case .produced(let c) = $0 { c.fitsTargetSize } else { false } }) {
            return try await selectBestQuality(from: attempts, budget: targetBytes, expectations: expectations)
        }
        var reports: [CandidateReport] = []
        var produced: [OptimizationCandidate] = []
        for attempt in attempts {
            switch attempt {
            case .produced(let candidate): produced.append(candidate)
            case .failed(let report): reports.append(report)
            }
        }
        produced.sort { $0.byteCount < $1.byteCount }
        var chosen: (OptimizationCandidate, Double?)?
        for candidate in produced {
            try Task.checkCancellation()
            func report(_ verdict: CandidateReport.Verdict, _ detail: String? = nil, similarity: Double? = nil) {
                reports.append(CandidateReport(engine: candidate.engine, label: candidate.label, byteCount: candidate.byteCount,
                                               duration: candidate.duration, verdict: verdict,
                                               detail: detail ?? candidate.detail, similarity: similarity,
                                               lossy: candidate.isLossy))
            }
            if chosen != nil {
                report(.notSmallest)
                continue
            }
            if candidate.byteCount >= originalSize && !isConversion {
                report(.larger)
                continue
            }
            let verified: Bool
            switch try await verifyCoefficients(candidate, expectations: expectations) {
            case .success(let value): verified = value
            case .failure(let problem):
                report(.invalid, problem.message)
                continue
            }
            switch CandidateValidator.validate(candidate, expectations: expectations, coefficientsVerified: verified) {
            case .accepted(let similarity):
                chosen = (candidate, similarity)
                report(.selected, similarity: similarity)
            case .rejected(let reason):
                report(.invalid, reason)
            case .qualityTooLow(let similarity):
                report(.qualityTooLow, String(format: "Similarity %.1f%% below threshold", similarity * 100),
                       similarity: similarity)
            }
        }
        return Selection(chosen: chosen.map { (candidate: $0.0, similarity: $0.1) }, reports: reports,
                         producedAny: !produced.isEmpty)
    }

    struct VerificationProblem: Error { var message: String }

    /// Checks DCT coefficients for lossless JPEG rewrites (and trusts the
    /// engine's byte-exact rebuild for JPEG to JPEG XL transcoding).
    func verifyCoefficients(_ candidate: OptimizationCandidate,
                            expectations: CandidateValidator.Expectations) async throws -> Result<Bool, VerificationProblem> {
        var coefficientsVerified = false
        // JPEG to JPEG XL transcoding: the engine rebuilt the JPEG from the
        // result and matched every byte, which is stronger than a pixel
        // comparison (Apple's JPEG and JPEG XL decoders round differently).
        if candidate.reconstructionVerified, candidate.engine == .jxl, !candidate.isLossy,
           expectations.analysis.format == .jpeg {
            coefficientsVerified = true
        }
        if candidate.outputFormat == .jpeg, expectations.analysis.format == .jpeg, !candidate.isLossy,
           candidate.engine == .jpegtran || candidate.engine == .jpegMetadata {
            var comparable = candidate.url
            if candidate.orientationNormalized {
                guard let restored = try await undoOrientation(candidate.url, orientation: expectations.analysis.orientation,
                                                               workDirectory: expectations.sourceURL.deletingLastPathComponent())
                else {
                    return .failure(VerificationProblem(message: "Couldn't verify the lossless rotation."))
                }
                comparable = restored
            }
            switch try await jpegCoefficientsMatch(expectations.sourceURL, comparable) {
            case .identical: coefficientsVerified = true
            case .different(let reason):
                return .failure(VerificationProblem(message: "DCT data changed: \(reason)"))
            }
        }
        return .success(coefficientsVerified)
    }

    /// Target size: every candidate fits, so keep the one with the most quality
    /// (full size first, then the highest similarity, then the smallest).
    func selectBestQuality(from attempts: [CandidateAttempt], budget: Int64,
                           expectations: CandidateValidator.Expectations) async throws -> Selection {
        var reports: [CandidateReport] = []
        var accepted: [(candidate: OptimizationCandidate, similarity: Double?)] = []
        var produced = 0
        for attempt in attempts {
            try Task.checkCancellation()
            guard case .produced(let candidate) = attempt else {
                if case .failed(let report) = attempt { reports.append(report) }
                continue
            }
            produced += 1
            func report(_ verdict: CandidateReport.Verdict, _ detail: String? = nil, similarity: Double? = nil) {
                reports.append(CandidateReport(engine: candidate.engine, label: candidate.label, byteCount: candidate.byteCount,
                                               duration: candidate.duration, verdict: verdict,
                                               detail: detail ?? candidate.detail, similarity: similarity,
                                               lossy: candidate.isLossy))
            }
            guard candidate.byteCount <= budget else {
                report(.invalid, "Larger than the target size.")
                continue
            }
            let verified: Bool
            switch try await verifyCoefficients(candidate, expectations: expectations) {
            case .success(let value): verified = value
            case .failure(let problem):
                report(.invalid, problem.message)
                continue
            }
            switch CandidateValidator.validate(candidate, expectations: expectations, coefficientsVerified: verified) {
            case .accepted(let similarity): accepted.append((candidate, similarity))
            case .rejected(let reason): report(.invalid, reason)
            case .qualityTooLow(let similarity): report(.qualityTooLow, similarity: similarity)
            }
        }
        // Full size beats resized; then the highest similarity (lossless counts as
        // perfect); then the smaller file.
        func rank(_ entry: (candidate: OptimizationCandidate, similarity: Double?)) -> (Int, Double, Int64) {
            let similarity = entry.candidate.isLossy ? entry.similarity ?? 0 : 1
            return (entry.candidate.scaledSize == nil ? 0 : 1, -similarity, entry.candidate.byteCount)
        }
        let ordered = accepted.sorted { rank($0) < rank($1) }
        for (index, entry) in ordered.enumerated() {
            reports.append(CandidateReport(engine: entry.candidate.engine, label: entry.candidate.label,
                                           byteCount: entry.candidate.byteCount, duration: entry.candidate.duration,
                                           verdict: index == 0 ? .selected : .lowerQuality, detail: entry.candidate.detail,
                                           similarity: entry.similarity, lossy: entry.candidate.isLossy))
        }
        // Nothing valid is a failure here, not "already optimal": the size was asked for.
        return Selection(chosen: ordered.first.map { (candidate: $0.candidate, similarity: $0.similarity) },
                         reports: reports, producedAny: produced > 0 && !ordered.isEmpty)
    }

    enum CoefficientComparison { case identical, different(String) }

    /// Applies the inverse lossless transform so a rotated candidate can be
    /// compared coefficient-for-coefficient with the source.
    func undoOrientation(_ url: URL, orientation: Int, workDirectory: URL) async throws -> URL? {
        guard let inverse = JPEGEngine.inverseOrientationTransforms[orientation] else { return nil }
        let executable = try await registry.requireExecutable(.jpegtran)
        let output = workDirectory.appending(path: "verify-\(UUID().uuidString.prefix(8)).jpg")
        let result = try await ProcessRunner.run(ProcessRequest(
            executable: executable,
            arguments: inverse + ["-perfect", "-copy", "none", "-revert", "-optimize", "-outfile", output.path, url.path],
            timeout: .seconds(120)))
        return result.succeeded ? output : nil
    }

    /// Compares quantized DCT coefficients with the bundled libjpeg-based checker.
    func jpegCoefficientsMatch(_ a: URL, _ b: URL) async throws -> CoefficientComparison {
        let checker = try await registry.requireHelper(EngineRegistry.jpegVerifierName)
        let output = try await ProcessRunner.run(ProcessRequest(executable: checker, arguments: ["compare", a.path, b.path],
                                                                timeout: .seconds(120)))
        if output.succeeded { return .identical }
        let reason = (output.jsonObject()?["reason"] as? String) ?? output.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        return .different(reason.isEmpty ? "exit \(output.exitCode ?? -1)" : reason)
    }

    func plannedDestination(job: OptimizationJob, format: ImageFormat, tag: String) throws -> URL {
        let isPreviousOutput = { OutputPathPlanner.isReplaceableOutput($0, tag: tag) }
        switch job.output.mode {
        case .saveBeside:
            return try OutputPathPlanner.besideURL(for: job.sourceURL, suffix: job.output.suffix, outputFormat: format,
                                                   collision: job.output.collision, isPreviousOutput: isPreviousOutput)
        case .exportToFolder:
            guard let root = job.output.exportRoot else {
                throw ItemFailure(kind: .accessDenied, message: "No export folder is selected.",
                                  recovery: "Choose an export folder from the output menu in the toolbar.")
            }
            return try OutputPathPlanner.exportURL(for: job.sourceURL, root: root,
                                                   relativeDirectory: job.output.relativeDirectory, outputFormat: format,
                                                   collision: job.output.collision, isPreviousOutput: isPreviousOutput)
        case .replaceSafely:
            return job.sourceURL
        }
    }

    func result(job: OptimizationJob, analysis: ImageAnalysis, snapshot: FileSnapshot, finalURL: URL, finalSize: Int64,
                candidates: [CandidateReport], lossy: Bool, similarity: Double?, recovery: UUID?, warnings: [ItemWarning],
                started: ContinuousClock.Instant, committed: Bool, notes: [String], outputFormat: ImageFormat? = nil,
                candidate: OptimizationCandidate? = nil) -> OptimizationResult {
        let elapsed = started.duration(to: .now)
        let policy = job.settings.metadata
        let removed = committed ? MetadataCategory.allCases.filter { policy.removes($0) && analysis.presentMetadata.contains($0) } : []
        let preserved = MetadataCategory.allCases.filter { policy.keeps($0) && analysis.presentMetadata.contains($0) }
        var colorNote = analysis.hasEmbeddedProfile ? "Embedded profile kept" : "No embedded profile"
        if candidate?.replacedSRGBProfile == true { colorNote = "sRGB profile replaced by standard tag (verified)" }
        var orientationNote = analysis.orientation == 1 ? "Upright" : "Orientation flag kept"
        if candidate?.orientationNormalized == true { orientationNote = "Pixels rotated upright" }
        let metadata = MetadataReport(removed: removed, preserved: preserved, colorProfile: colorNote,
                                      orientation: orientationNote, notes: notes)
        return OptimizationResult(originalSize: snapshot.size, finalSize: finalSize, outputURL: finalURL,
                                  outputFormat: outputFormat ?? analysis.format, analysis: analysis, wasLossy: lossy,
                                  candidates: candidates, metadata: metadata, warnings: warnings, similarity: similarity,
                                  recoveryRecordID: recovery,
                                  duration: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                                  outputMode: job.output.mode, committed: committed)
    }
}
