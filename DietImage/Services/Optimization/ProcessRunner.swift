import Foundation
import os

/// A single invocation of a bundled engine. Arguments are passed as a typed
/// array straight to `posix_spawn` via `Process` — never through a shell.
public struct ProcessRequest: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var workingDirectory: URL?
    public var timeout: Duration
    public var maximumCapturedBytes: Int
    /// Added to the minimal environment. Tests use it to give the command-line
    /// tool its own home folder.
    var additionalEnvironment: [String: String] = [:]

    public init(executable: URL, arguments: [String], workingDirectory: URL? = nil, timeout: Duration = .seconds(300),
                maximumCapturedBytes: Int = 64 * 1024) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.maximumCapturedBytes = maximumCapturedBytes
    }
}

public struct ProcessOutput: Sendable {
    public enum Termination: Sendable, Equatable {
        case exited(Int32)
        case signaled(Int32)
        case timedOut
        case cancelled
    }

    public var termination: Termination
    public var standardOutput: Data
    public var standardError: Data
    public var outputTruncated: Bool
    public var duration: TimeInterval

    public var exitCode: Int32? {
        if case .exited(let code) = termination { return code }
        return nil
    }

    public var succeeded: Bool { termination == .exited(0) }
    public var stdoutText: String { String(decoding: standardOutput, as: UTF8.self) }
    public var stderrText: String { String(decoding: standardError, as: UTF8.self) }

    /// Parses the single JSON line Diet Image engines print on success.
    public func jsonObject() -> [String: Any]? {
        guard let line = stdoutText.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }
}

/// Bounded, thread-safe capture of a pipe. Bytes beyond the limit are drained
/// and discarded so a chatty child can never block or exhaust memory.
final class BoundedCapture: Sendable {
    private struct State {
        var data = Data()
        var truncated = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        state.withLock { state in
            let room = limit - state.data.count
            if room <= 0 {
                state.truncated = true
            } else if chunk.count > room {
                state.data.append(chunk.prefix(room))
                state.truncated = true
            } else {
                state.data.append(chunk)
            }
        }
    }

    var snapshot: (Data, Bool) { state.withLock { ($0.data, $0.truncated) } }
}

/// Tracks a launched child by PID only (Sendable), so cancellation and timeouts
/// can signal it from any context without sharing the `Process` object.
final class ChildProcessHandle: Sendable {
    private struct State {
        var pid: pid_t = 0
        var exited = false
        var reason: ProcessOutput.Termination?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func launched(pid: pid_t) { state.withLock { $0.pid = pid } }
    func markExited() { state.withLock { $0.exited = true } }
    var forcedReason: ProcessOutput.Termination? { state.withLock { $0.reason } }

    /// Sends SIGTERM, then SIGKILL after a grace period if still running.
    func terminate(reason: ProcessOutput.Termination) {
        let pid: pid_t? = state.withLock { state in
            guard !state.exited, state.pid > 0 else { return nil }
            if state.reason == nil { state.reason = reason }
            return state.pid
        }
        guard let pid else { return }
        kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let stillRunning = self.state.withLock { !$0.exited }
            if stillRunning { kill(pid, SIGKILL) }
        }
    }
}

public enum ProcessRunner {
    /// Minimal environment: engines get no user environment variables, only a
    /// thread budget (DIETIMAGE_THREADS) set from the resource policy.
    static var environment: [String: String] {
        var environment = ["PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"]
        let threads = engineSettings.withLock { $0.threads }
        if threads > 0 { environment["DIETIMAGE_THREADS"] = String(threads) }
        return environment
    }

    private struct EngineSettings {
        var threads = 0
        var interactive = false
    }

    private static let engineSettings = OSAllocatedUnfairLock(initialState: EngineSettings())

    /// Threads each engine may use and its scheduling class; updated whenever
    /// the resource policy changes.
    public static func apply(_ policy: ResourcePolicy) {
        engineSettings.withLock {
            $0.threads = max(1, policy.engineThreads)
            $0.interactive = policy.isInteractive
        }
    }

    /// Engines doing work the user is waiting for run on performance cores.
    static var engineQoS: QualityOfService {
        engineSettings.withLock { $0.interactive } ? .userInitiated : .utility
    }

    public static func run(_ request: ProcessRequest) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = request.executable
        process.arguments = request.arguments
        process.environment = environment.merging(request.additionalEnvironment) { _, added in added }
        let qos = engineQoS
        process.qualityOfService = qos
        if let directory = request.workingDirectory { process.currentDirectoryURL = directory }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let stdoutCapture = BoundedCapture(limit: request.maximumCapturedBytes)
        let stderrCapture = BoundedCapture(limit: request.maximumCapturedBytes)
        let stdoutReader = stdoutPipe.fileHandleForReading
        let stderrReader = stderrPipe.fileHandleForReading
        // Each pipe is drained to EOF on its own thread (bounded capture keeps
        // memory flat); both must finish before the output is snapshotted.
        let readers = DispatchGroup()
        for (reader, capture) in [(stdoutReader, stdoutCapture), (stderrReader, stderrCapture)] {
            readers.enter()
            DispatchQueue.global(qos: qos == .userInitiated ? .userInitiated : .utility).async {
                while let chunk = try? reader.read(upToCount: 65_536), !chunk.isEmpty {
                    capture.append(chunk)
                }
                readers.leave()
            }
        }

        let handle = ChildProcessHandle()
        let start = ContinuousClock.now
        // Timeout watchdog: only ever signals the child's PID; cancelled as soon
        // as the child finishes so no sleeper outlives the invocation.
        let timeout = request.timeout
        let watchdog = Task.detached(priority: .utility) {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { handle.terminate(reason: .timedOut) }
        }
        defer { watchdog.cancel() }

        let status: (Int32, Process.TerminationReason) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    handle.markExited()
                    continuation.resume(returning: (finished.terminationStatus, finished.terminationReason))
                }
                do {
                    try process.run()
                    handle.launched(pid: process.processIdentifier)
                } catch {
                    process.terminationHandler = nil
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: ItemFailure(
                        kind: .engineUnavailable,
                        message: "Couldn't start \(request.executable.lastPathComponent).",
                        recovery: "Reinstall Diet Image; the bundled engine may be damaged."))
                    return
                }
                if Task.isCancelled { handle.terminate(reason: .cancelled) }
            }
        } onCancel: {
            handle.terminate(reason: .cancelled)
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readers.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        try? stdoutReader.close()
        try? stderrReader.close()

        let (stdoutData, stdoutTruncated) = stdoutCapture.snapshot
        let (stderrData, stderrTruncated) = stderrCapture.snapshot
        let elapsed = start.duration(to: .now)
        let termination: ProcessOutput.Termination
        if let forced = handle.forcedReason {
            termination = forced
        } else if status.1 == .uncaughtSignal {
            termination = .signaled(status.0)
        } else {
            termination = .exited(status.0)
        }
        let output = ProcessOutput(
            termination: termination,
            standardOutput: stdoutData,
            standardError: stderrData,
            outputTruncated: stdoutTruncated || stderrTruncated,
            duration: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        )
        if termination == .cancelled { throw CancellationError() }
        return output
    }
}
