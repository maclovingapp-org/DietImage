import Foundation

/// A file produced by an engine inside the job's working directory. It is only
/// a *proposal* until `CandidateValidator` accepts it.
public struct OptimizationCandidate: Sendable, Hashable {
    public var url: URL
    public var engine: EngineID
    public var label: String
    public var outputFormat: ImageFormat
    public var isLossy: Bool
    /// Lossless candidates may still rewrite RGB under fully transparent pixels.
    public var allowsInvisibleChanges: Bool
    /// Pixels were rotated upright and the orientation flag removed.
    public var orientationNormalized: Bool
    /// An embedded sRGB profile was replaced by the standard sRGB tag.
    public var replacedSRGBProfile: Bool
    public var duration: TimeInterval
    public var byteCount: Int64
    public var detail: String?
    /// The engine rebuilt the source JPEG from this candidate and matched every
    /// byte (JPEG XL transcoding).
    public var reconstructionVerified = false
    /// Made to fit a target file size: the similarity threshold doesn't apply
    /// (the size is what was asked for), but the result must still decode intact.
    public var fitsTargetSize = false
    /// Set when the image was made smaller to fit the target size.
    public var scaledSize: TargetPixelSize?

    public init(url: URL, engine: EngineID, label: String, outputFormat: ImageFormat, isLossy: Bool,
                allowsInvisibleChanges: Bool = false, orientationNormalized: Bool = false,
                replacedSRGBProfile: Bool = false, duration: TimeInterval, byteCount: Int64, detail: String? = nil) {
        self.url = url
        self.engine = engine
        self.label = label
        self.outputFormat = outputFormat
        self.isLossy = isLossy
        self.allowsInvisibleChanges = allowsInvisibleChanges
        self.orientationNormalized = orientationNormalized
        self.replacedSRGBProfile = replacedSRGBProfile
        self.duration = duration
        self.byteCount = byteCount
        self.detail = detail
    }
}

/// Everything an engine needs to produce candidates for one job. Immutable and
/// Sendable; engines never see the user's original file, only the working copy.
public struct EngineContext: Sendable {
    public let workDirectory: URL
    public let workingCopy: URL
    public let analysis: ImageAnalysis
    public let settings: OptimizationSettings
    public let registry: EngineRegistry
    public let timeout: Duration
    public let report: @Sendable (ProcessingStage) -> Void

    public init(workDirectory: URL, workingCopy: URL, analysis: ImageAnalysis, settings: OptimizationSettings,
                registry: EngineRegistry, timeout: Duration, report: @escaping @Sendable (ProcessingStage) -> Void) {
        self.workDirectory = workDirectory
        self.workingCopy = workingCopy
        self.analysis = analysis
        self.settings = settings
        self.registry = registry
        self.timeout = timeout
        self.report = report
    }

    public func candidateURL(_ label: String, format: ImageFormat) -> URL {
        let safe = label.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "-", options: .regularExpression)
        return workDirectory.appending(path: "candidate-\(safe)-\(UUID().uuidString.prefix(8)).\(format.preferredExtension)")
    }

    public func scratchURL(_ name: String) -> URL {
        workDirectory.appending(path: "scratch-\(UUID().uuidString.prefix(8))-\(name)")
    }

    public var policy: MetadataPolicy { settings.metadata }

    /// The same job with different settings.
    func with(settings: OptimizationSettings) -> EngineContext {
        EngineContext(workDirectory: workDirectory, workingCopy: workingCopy, analysis: analysis, settings: settings,
                      registry: registry, timeout: timeout, report: report)
    }
}

/// Outcome of trying to produce one candidate.
public enum CandidateAttempt: Sendable {
    case produced(OptimizationCandidate)
    case failed(CandidateReport)
}

extension EngineContext {
    /// Runs a bundled engine and converts the result into a candidate or a
    /// failure report. Exit status and JSON output are interpreted uniformly.
    func runEngine(_ engine: EngineID, arguments: [String], output: URL, outputFormat: ImageFormat, label: String,
                   isLossy: Bool, allowsInvisibleChanges: Bool = false, orientationNormalized: Bool = false,
                   qualityExitCode: Int32? = nil) async throws -> CandidateAttempt {
        let executable = try await registry.requireExecutable(engine)
        let started = ContinuousClock.now
        let result = try await ProcessRunner.run(ProcessRequest(executable: executable, arguments: arguments,
                                                                workingDirectory: workDirectory, timeout: timeout))
        let elapsed = started.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        switch result.termination {
        case .exited(0):
            guard let size = try? FileSnapshot.size(of: output), size > 0 else {
                return .failed(CandidateReport(engine: engine, label: label, byteCount: nil, duration: seconds,
                                               verdict: .failed, detail: "Engine reported success but wrote no output.",
                                               lossy: isLossy))
            }
            let json = result.jsonObject()
            var detail: String?
            if let quality = json?["quality"] as? Double, isLossy { detail = "Quality \(Int(quality.rounded()))" }
            if let colors = json?["colors"] as? Int { detail = (detail.map { $0 + ", " } ?? "") + "\(colors) colors" }
            var candidate = OptimizationCandidate(url: output, engine: engine, label: label, outputFormat: outputFormat,
                                                  isLossy: isLossy, allowsInvisibleChanges: allowsInvisibleChanges,
                                                  orientationNormalized: orientationNormalized, duration: seconds,
                                                  byteCount: size, detail: detail)
            if engine == .jxl, json?["verified"] as? Bool == true { candidate.reconstructionVerified = true }
            return .produced(candidate)
        case .exited(let code):
            try? FileManager.default.removeItem(at: output)
            let message = Redaction.redact(result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines))
            let verdict: CandidateReport.Verdict = code == qualityExitCode ? .qualityTooLow : .failed
            return .failed(CandidateReport(engine: engine, label: label, byteCount: nil, duration: seconds, verdict: verdict,
                                           detail: message.isEmpty ? "Exit status \(code)" : String(message.prefix(300)),
                                           lossy: isLossy))
        case .signaled(let signal):
            try? FileManager.default.removeItem(at: output)
            return .failed(CandidateReport(engine: engine, label: label, byteCount: nil, duration: seconds, verdict: .failed,
                                           detail: "Engine crashed (signal \(signal)).", lossy: isLossy))
        case .timedOut:
            try? FileManager.default.removeItem(at: output)
            return .failed(CandidateReport(engine: engine, label: label, byteCount: nil, duration: seconds, verdict: .failed,
                                           detail: "Timed out after \(timeout).", lossy: isLossy))
        case .cancelled:
            throw CancellationError()
        }
    }

    /// Wraps an in-process transformation (Swift code) as a candidate.
    func makeCandidate(_ data: Data, engine: EngineID, label: String, format: ImageFormat, isLossy: Bool,
                       started: ContinuousClock.Instant, allowsInvisibleChanges: Bool = false,
                       orientationNormalized: Bool = false, replacedSRGBProfile: Bool = false,
                       detail: String? = nil) throws -> OptimizationCandidate {
        let url = candidateURL(label, format: format)
        try data.write(to: url)  // scratch file in the job folder; the commit step is atomic
        let elapsed = started.duration(to: .now)
        return OptimizationCandidate(url: url, engine: engine, label: label, outputFormat: format, isLossy: isLossy,
                                     allowsInvisibleChanges: allowsInvisibleChanges,
                                     orientationNormalized: orientationNormalized,
                                     replacedSRGBProfile: replacedSRGBProfile,
                                     duration: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                                     byteCount: Int64(data.count), detail: detail)
    }
}
