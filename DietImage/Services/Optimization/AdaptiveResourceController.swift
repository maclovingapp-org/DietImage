import Foundation
import os

/// The current limits applied to the queue and the reason for them.
public struct ResourcePolicy: Sendable, Hashable {
    public enum Mode: String, Sendable, Hashable {
        case normal
        case lowPower
        case thermalReduced
        case thermalPaused
        case memoryReduced
        case background
        case manual
    }

    public var maxConcurrentJobs: Int
    public var memoryBudgetBytes: Int64
    public var mode: Mode
    public var explanation: String
    /// Threads each engine process may use (multi-threaded engines such as the
    /// PNG optimizer), so parallel jobs share the cores instead of oversubscribing.
    public var engineThreads: Int = 1

    public var isPaused: Bool { maxConcurrentJobs == 0 }

    /// A foreground batch without power or thermal limits runs at
    /// user-initiated priority (performance cores); otherwise at utility
    /// (efficiency cores first, gentler on battery and heat).
    public var isInteractive: Bool { mode == .normal || mode == .manual }
}

/// Inputs the policy is derived from. Pure value so it can be unit-tested.
public struct ResourceConditions: Sendable, Hashable {
    public var activeProcessorCount: Int
    public var physicalMemory: UInt64
    public var lowPowerMode: Bool
    public var thermalState: ProcessInfo.ThermalState
    public var memoryPressure: MemoryPressure
    public var isInForeground: Bool
    /// User override from Advanced settings (nil = automatic).
    public var manualJobLimit: Int?
    public var respectLowPowerMode: Bool

    public enum MemoryPressure: Sendable, Hashable { case normal, warning, critical }

    public init(activeProcessorCount: Int, physicalMemory: UInt64, lowPowerMode: Bool,
                thermalState: ProcessInfo.ThermalState, memoryPressure: MemoryPressure, isInForeground: Bool,
                manualJobLimit: Int? = nil, respectLowPowerMode: Bool = true) {
        self.activeProcessorCount = activeProcessorCount
        self.physicalMemory = physicalMemory
        self.lowPowerMode = lowPowerMode
        self.thermalState = thermalState
        self.memoryPressure = memoryPressure
        self.isInForeground = isInForeground
        self.manualJobLimit = manualJobLimit
        self.respectLowPowerMode = respectLowPowerMode
    }

    public static var current: ResourceConditions {
        let info = ProcessInfo.processInfo
        return ResourceConditions(activeProcessorCount: info.activeProcessorCount, physicalMemory: info.physicalMemory,
                                  lowPowerMode: info.isLowPowerModeEnabled, thermalState: info.thermalState,
                                  memoryPressure: .normal, isInForeground: true)
    }
}

public enum ResourcePolicyCalculator {
    /// Hard ceiling on simultaneous file jobs (each job may itself run an engine).
    public static let absoluteMaximumJobs = 16

    /// Choices offered for a manual limit (Settings ▸ Advanced, CLI --jobs).
    public static let manualJobChoices = [1, 2, 3, 4, 6, 8, 12, 16]

    public static func policy(for conditions: ResourceConditions) -> ResourcePolicy {
        // Memory budget for decoded comparison buffers and engines: 15% of RAM,
        // i.e. ~1.2 GB on an 8 GB Mac.
        var budget = Int64(Double(conditions.physicalMemory) * 0.15)
        // Most engines use one core per image, so throughput scales with
        // parallel jobs: all cores but two (left for the UI and the system),
        // bounded by memory so entry-level Macs keep their previous limit.
        let gib = conditions.physicalMemory >> 30
        var jobs = max(1, min(absoluteMaximumJobs, conditions.activeProcessorCount - 2))
        if gib <= 8 { jobs = min(jobs, 4) } else if gib <= 16 { jobs = min(jobs, 8) }
        var mode = ResourcePolicy.Mode.normal
        var explanation = "Using up to \(jobs) parallel jobs."

        if let manual = conditions.manualJobLimit {
            jobs = max(1, min(absoluteMaximumJobs, manual))
            mode = .manual
            explanation = "Limited to \(jobs) parallel jobs in Advanced settings."
        }
        if !conditions.isInForeground && jobs > 1 {
            jobs -= 1
            mode = .background
            explanation = "In the background: \(jobs) parallel jobs."
        }
        if conditions.lowPowerMode && conditions.respectLowPowerMode {
            jobs = max(1, jobs / 2)
            mode = .lowPower
            explanation = "Low Power Mode: \(jobs) parallel job\(jobs == 1 ? "" : "s")."
        }
        switch conditions.memoryPressure {
        case .normal: break
        case .warning:
            jobs = max(1, jobs / 2)
            budget /= 2
            mode = .memoryReduced
            explanation = "Memory is tight: reduced to \(jobs) job\(jobs == 1 ? "" : "s")."
        case .critical:
            jobs = 1
            budget /= 4
            mode = .memoryReduced
            explanation = "Memory pressure is critical: one job at a time."
        }
        switch conditions.thermalState {
        case .fair:
            if jobs > 2 { jobs -= 1 }
            if mode == .normal {
                mode = .thermalReduced
                explanation = "Mac is warm: \(jobs) parallel jobs."
            }
        case .serious:
            jobs = 1
            mode = .thermalReduced
            explanation = "Mac is hot: one job at a time."
        case .critical:
            jobs = 0
            mode = .thermalPaused
            explanation = "Paused until the Mac cools down."
        default:
            break
        }
        let threads = max(1, min(8, conditions.activeProcessorCount / max(1, jobs)))
        return ResourcePolicy(maxConcurrentJobs: jobs, memoryBudgetBytes: max(256 * 1024 * 1024, budget), mode: mode,
                              explanation: explanation, engineThreads: threads)
    }
}

/// Watches power, thermal and memory-pressure notifications (no polling) and
/// publishes an updated `ResourcePolicy` whenever conditions change.
public final class AdaptiveResourceController: Sendable {
    private struct State {
        var conditions: ResourceConditions
        var policy: ResourcePolicy
        var observers: [UUID: @Sendable (ResourcePolicy) -> Void] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>
    private let memorySource: DispatchSourceMemoryPressure
    private let watchers: OSAllocatedUnfairLock<[Task<Void, Never>]>

    public init(conditions: ResourceConditions = .current) {
        let initial = State(conditions: conditions, policy: ResourcePolicyCalculator.policy(for: conditions))
        state = OSAllocatedUnfairLock(initialState: initial)
        ProcessRunner.apply(initial.policy)
        watchers = OSAllocatedUnfairLock(initialState: [])
        memorySource = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                               queue: .global(qos: .utility))
        memorySource.setEventHandler { [weak self] in
            guard let self else { return }
            let event = self.memorySource.data
            let pressure: ResourceConditions.MemoryPressure = event.contains(.critical) ? .critical
                : event.contains(.warning) ? .warning : .normal
            self.update { $0.memoryPressure = pressure }
        }
        memorySource.activate()
        // Event-driven observation of power and thermal changes (no polling).
        let power = Task.detached(priority: .utility) { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .NSProcessInfoPowerStateDidChange) {
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                self?.update { $0.lowPowerMode = lowPower }
            }
        }
        let thermal = Task.detached(priority: .utility) { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: ProcessInfo.thermalStateDidChangeNotification) {
                let thermalState = ProcessInfo.processInfo.thermalState
                self?.update { $0.thermalState = thermalState }
            }
        }
        watchers.withLock { $0 = [power, thermal] }
    }

    deinit {
        memorySource.cancel()
        watchers.withLock { $0.forEach { $0.cancel() } }
    }

    public var policy: ResourcePolicy { state.withLock { $0.policy } }
    public var conditions: ResourceConditions { state.withLock { $0.conditions } }

    public func update(_ change: @Sendable (inout ResourceConditions) -> Void) {
        let (changed, policy, observers) = state.withLock { state -> (Bool, ResourcePolicy, [@Sendable (ResourcePolicy) -> Void]) in
            change(&state.conditions)
            let next = ResourcePolicyCalculator.policy(for: state.conditions)
            let changed = next != state.policy
            state.policy = next
            return (changed, next, Array(state.observers.values))
        }
        if changed {
            ProcessRunner.apply(policy)
            Log.performance.info("Resource policy: \(policy.explanation, privacy: .public)")
            observers.forEach { $0(policy) }
        }
    }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable (ResourcePolicy) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = handler }
        return id
    }

    public func removeObserver(_ id: UUID) { state.withLock { $0.observers[id] = nil } }
}

/// Backpressure for memory-heavy work: a job reserves its estimated peak
/// usage before decoding; if the budget is exhausted it waits. One job is
/// always admitted so huge images still make progress.
public actor MemoryBudget {
    public struct Reservation: Sendable, Hashable { let id: UUID; let bytes: Int64 }

    private var limit: Int64
    private var used: Int64 = 0
    private var active: Set<UUID> = []
    private var waiters: [(bytes: Int64, continuation: CheckedContinuation<Reservation, Never>)] = []

    public init(limit: Int64) { self.limit = limit }

    public func setLimit(_ bytes: Int64) {
        limit = bytes
        resumeWaiters()
    }

    public var usedBytes: Int64 { used }
    public var waitingCount: Int { waiters.count }

    public func reserve(bytes: Int64) async -> Reservation {
        let request = min(bytes, limit)
        if active.isEmpty || used + request <= limit { return admit(request) }
        return await withCheckedContinuation { continuation in waiters.append((request, continuation)) }
    }

    public func release(_ reservation: Reservation) {
        guard active.remove(reservation.id) != nil else { return }
        used -= reservation.bytes
        resumeWaiters()
    }

    private func admit(_ bytes: Int64) -> Reservation {
        let reservation = Reservation(id: UUID(), bytes: bytes)
        used += bytes
        active.insert(reservation.id)
        return reservation
    }

    /// Admits waiters in FIFO order while they fit (reservations are accounted
    /// before resuming, so concurrent admissions can never exceed the limit).
    private func resumeWaiters() {
        while let first = waiters.first, active.isEmpty || used + first.bytes <= limit {
            waiters.removeFirst()
            first.continuation.resume(returning: admit(first.bytes))
        }
    }

    /// Estimated peak bytes: two decoded frames at 8 bytes/pixel for comparison
    /// plus engine working memory.
    public static func estimate(for analysis: ImageAnalysis) -> Int64 {
        // SVGs are only ever rendered at up to 1024 pixels a side.
        let pixels = analysis.format == .svg ? 1024 * 1024 : Double(max(1, analysis.pixelWidth)) * Double(max(1, analysis.pixelHeight))
        let perPixel: Double = analysis.hasAlpha || analysis.bitsPerComponent > 8 ? 8 : 4
        // Header dimensions can be any 32-bit numbers, so stay clear of overflow.
        return Int64(min(pixels * perPixel * 3 + 16 * 1024 * 1024, 1e18))
    }
}
