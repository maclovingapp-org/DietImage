import AppKit
import Darwin
import Foundation
import DietImageKit
import os

/// Opt-in measurement support used by `Scripts/measure_performance.sh`.
/// Enabled only when the app is launched with `-DietImageDiagnostics YES`;
/// otherwise nothing here runs (no timers, no sampling).
@MainActor
enum PerformanceDiagnostics {
    static let isEnabled = UserDefaults.standard.bool(forKey: "DietImageDiagnostics")
    private static var didLogLaunch = false
    private static var watchdog: MainThreadWatchdog?

    /// Seconds since the process was created (kernel start time).
    static func secondsSinceProcessStart() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return Date().timeIntervalSince1970 - started
    }

    static func mainWindowAppeared() {
        guard !didLogLaunch else { return }
        didLogLaunch = true
        let seconds = secondsSinceProcessStart()
        Log.performance.notice("metric launch_to_window_ms=\(Int(seconds * 1000), privacy: .public)")
        guard isEnabled else { return }
        let dog = MainThreadWatchdog()
        dog.start()
        watchdog = dog
    }

    static func record(_ name: String, _ value: Double) {
        guard isEnabled else { return }
        Log.performance.notice("metric \(name, privacy: .public)=\(value, privacy: .public)")
    }

    /// Reports and resets the worst main-thread stall seen since the last report.
    static func flushStalls(label: String) {
        guard let watchdog else { return }
        let (maximum, samples, over50) = watchdog.takeStatistics()
        Log.performance.notice("metric main_thread_max_stall_ms[\(label, privacy: .public)]=\(Int(maximum * 1000), privacy: .public) samples=\(samples, privacy: .public) stalls_over_50ms=\(over50, privacy: .public)")
    }
}

/// Measures main-thread responsiveness by timing how long a block posted to
/// the main queue waits before it runs (sampled every 20 ms while enabled).
nonisolated final class MainThreadWatchdog: Sendable {
    private struct Stats {
        var maximum: Double = 0
        var samples = 0
        var over50 = 0
        var lastStallEnd: ContinuousClock.Instant?
    }

    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    private let timer: DispatchSourceTimer

    init() {
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
    }

    func start() {
        let stats = self.stats
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { @Sendable in
            let posted = ContinuousClock.now
            DispatchQueue.main.async { @Sendable in
                let waited = posted.duration(to: .now)
                let seconds = Double(waited.components.seconds) + Double(waited.components.attoseconds) / 1e18
                // One stall queues several probes that all run when it ends; the
                // first to run carries the full wait, so count each stall once.
                let now = ContinuousClock.now
                let newStall = stats.withLock { value -> Bool in
                    value.samples += 1
                    value.maximum = max(value.maximum, seconds)
                    guard seconds > 0.05 else { return false }
                    defer { value.lastStallEnd = now }
                    if let last = value.lastStallEnd, last.duration(to: now) < .milliseconds(15) { return false }
                    value.over50 += 1
                    return true
                }
                if newStall {
                    Log.performance.notice("metric stall_ms=\(Int(seconds * 1000), privacy: .public)")
                }
            }
        }
        timer.resume()
    }

    func takeStatistics() -> (Double, Int, Int) {
        stats.withLock { value in
            defer { value = Stats() }
            return (value.maximum, value.samples, value.over50)
        }
    }
}
