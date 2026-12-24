import Foundation

/// Global options that apply on top of any preset.
public struct GlobalOptimizationOptions: Codable, Sendable, Hashable {
    public var effort: EffortLevel
    public var metadata: MetadataPolicy
    public var disabledEngines: Set<String>
    public var conversionTarget: ImageFormat?
    public var automaticFormat: Bool
    public var targetBytes: Int64?

    public init(effort: EffortLevel = .normal, metadata: MetadataPolicy = .standard, disabledEngines: Set<String> = [],
                conversionTarget: ImageFormat? = nil, automaticFormat: Bool = false, targetBytes: Int64? = nil) {
        self.effort = effort
        self.metadata = metadata
        self.disabledEngines = disabledEngines
        self.conversionTarget = conversionTarget
        self.automaticFormat = automaticFormat
        self.targetBytes = targetBytes
    }
}

public enum PresetResolver {
    /// Combines a preset with the global effort, metadata policy and engine
    /// switches. The lossy flag always comes from the preset alone, so lossy
    /// compression can never be enabled implicitly.
    public static func resolve(_ preset: OptimizationPreset, options: GlobalOptimizationOptions) -> OptimizationSettings {
        var settings = preset.settings
        settings.effort = options.effort
        settings.metadata = options.metadata
        settings.disabledEngines = options.disabledEngines
        settings.conversionTarget = options.automaticFormat ? nil : options.conversionTarget
        settings.automaticFormat = options.automaticFormat ? true : nil
        settings.targetBytes = options.targetBytes.map { max(1_000, $0) }
        // With per-format levels, each file's threshold is set by its level.
        if !settings.allowsLossy && settings.perFormat == nil { settings.minimumSimilarity = 1.0 }
        settings.png.qualityMin = max(0, min(100, settings.png.qualityMin))
        settings.png.qualityMax = max(settings.png.qualityMin, min(100, settings.png.qualityMax))
        settings.jpeg.quality = max(1, min(100, settings.jpeg.quality))
        settings.gif.quality = max(1, min(100, settings.gif.quality))
        settings.webp.quality = max(1, min(100, settings.webp.quality))
        settings.avif.quality = max(1, min(100, settings.avif.quality))
        settings.heic.quality = max(1, min(100, settings.heic.quality))
        if let quality = settings.jxl?.quality { settings.jxl?.quality = max(1, min(100, quality)) }
        settings.svg.precision = max(0, min(8, settings.svg.precision))
        return settings
    }
}

/// Executes jobs with a bounded number of concurrent slots. Ordering is owned
/// by the caller (the queue store or the command-line runner), which asks for
/// free capacity and launches the next job in its own order.
public actor OptimizationCoordinator {
    private var running: [UUID: Task<Void, Never>] = [:]
    /// Cancelled jobs whose task hasn't returned yet (an engine is being stopped,
    /// or a commit is being completed).
    private var stopping: [UUID: Task<Void, Never>] = [:]
    private let pipeline: OptimizationPipeline
    public nonisolated let resources: AdaptiveResourceController

    public init(pipeline: OptimizationPipeline, resources: AdaptiveResourceController) {
        self.pipeline = pipeline
        self.resources = resources
    }

    public var activeCount: Int { running.count }
    /// Jobs that may still touch files, including cancelled ones.
    public var unfinishedCount: Int { running.count + stopping.count }

    public func availableSlots() -> Int {
        max(0, resources.policy.maxConcurrentJobs - running.count)
    }

    /// Starts a job if a slot is free. Returns false when at capacity, or while an
    /// earlier, cancelled run of the same item is still winding down.
    @discardableResult
    public func launch(_ job: OptimizationJob, events: @escaping @Sendable (JobEvent) -> Void,
                       completion: @escaping @Sendable (JobOutcome) -> Void) -> Bool {
        guard running[job.itemID] == nil, stopping[job.itemID] == nil, availableSlots() > 0 else { return false }
        let pipeline = self.pipeline
        // Hashing, decoding and validation follow the same priority as the engines.
        let priority: TaskPriority = resources.policy.isInteractive ? .userInitiated : .utility
        let task = Task.detached(priority: priority) { [weak self] in
            let outcome = await pipeline.run(job, events: events)
            await self?.finished(job.itemID)
            completion(outcome)
        }
        running[job.itemID] = task
        return true
    }

    private func finished(_ id: UUID) {
        running[id] = nil
        stopping[id] = nil
    }

    /// Cancels one running job. The slot is released immediately; the child
    /// process is terminated asynchronously.
    public func cancel(_ id: UUID) {
        guard let task = running.removeValue(forKey: id) else { return }
        stopping[id] = task
        task.cancel()
    }

    public func cancelAll() {
        for id in Array(running.keys) { cancel(id) }
    }
}

/// Runs a list of jobs in order with the coordinator's concurrency limits.
/// Used by the command-line tool and App Intents.
public struct BatchRunner: Sendable {
    public let coordinator: OptimizationCoordinator

    public init(coordinator: OptimizationCoordinator) {
        self.coordinator = coordinator
    }

    public func run(_ jobs: [OptimizationJob],
                    progress: @escaping @Sendable (UUID, JobEvent) -> Void = { _, _ in },
                    finished: @escaping @Sendable (OptimizationJob, JobOutcome) -> Void) async {
        let state = BatchState(jobs: jobs)
        let coordinator = self.coordinator
        // Resume launching whenever limits change (e.g. after a thermal pause).
        let observer = coordinator.resources.observe { _ in
            Task { await BatchRunner.pump(state: state, coordinator: coordinator, progress: progress, finished: finished) }
        }
        defer { coordinator.resources.removeObserver(observer) }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                Task {
                    await state.setContinuation(continuation)
                    await BatchRunner.pump(state: state, coordinator: coordinator, progress: progress, finished: finished)
                }
            }
        } onCancel: {
            Task {
                for job in await state.cancelPending() { finished(job, .cancelled) }
                await coordinator.cancelAll()
            }
        }
    }

    static func pump(state: BatchState, coordinator: OptimizationCoordinator,
                     progress: @escaping @Sendable (UUID, JobEvent) -> Void,
                     finished: @escaping @Sendable (OptimizationJob, JobOutcome) -> Void) async {
        while await coordinator.availableSlots() > 0, let job = await state.popNext() {
            let launched = await coordinator.launch(job, events: { progress(job.itemID, $0) }, completion: { outcome in
                finished(job, outcome)
                Task {
                    await state.completeOne()
                    await pump(state: state, coordinator: coordinator, progress: progress, finished: finished)
                }
            })
            if !launched {
                await state.pushBack(job)
                return
            }
        }
    }
}

actor BatchState {
    /// Stored in reverse so the next job is popped from the end in O(1).
    private var pending: [OptimizationJob]
    private var outstanding: Int
    private var continuation: CheckedContinuation<Void, Never>?

    init(jobs: [OptimizationJob]) {
        pending = jobs.reversed()
        outstanding = jobs.count
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
        resumeIfDone()
    }

    func popNext() -> OptimizationJob? { pending.popLast() }
    func pushBack(_ job: OptimizationJob) { pending.append(job) }

    func cancelPending() -> [OptimizationJob] {
        let cancelled = Array(pending.reversed())
        pending.removeAll()
        outstanding -= cancelled.count
        resumeIfDone()
        return cancelled
    }

    func completeOne() {
        outstanding -= 1
        resumeIfDone()
    }

    private func resumeIfDone() {
        if outstanding <= 0, let continuation {
            self.continuation = nil
            continuation.resume()
        }
    }
}
