import Foundation
import Security

/// Status of one bundled engine executable, validated on first use.
public struct EngineStatus: Sendable, Hashable, Identifiable {
    public enum Health: Sendable, Hashable {
        case available(version: String)
        case builtIn
        case missing
        case invalidSignature(String)
        case failedSelfTest(String)
    }

    public var id: EngineID { engine }
    public var engine: EngineID
    public var health: Health
    public var path: String?

    public var isUsable: Bool {
        switch health {
        case .available, .builtIn: true
        default: false
        }
    }

    public var summary: String {
        switch health {
        case .available(let version): version
        case .builtIn: "Built in"
        case .missing: "Missing from the app bundle"
        case .invalidSignature(let detail): "Code signature invalid: \(detail)"
        case .failedSelfTest(let detail): "Self-test failed: \(detail)"
        }
    }
}

/// Locates and validates bundled engines. Engines live at a stable path —
/// `Diet Image.app/Contents/Helpers/` — next to the command-line tool.
public actor EngineRegistry {
    public static let shared = EngineRegistry()

    private var helpersDirectory: URL?
    private var cache: [EngineID: EngineStatus] = [:]

    public init(helpersDirectory: URL? = nil) {
        self.helpersDirectory = helpersDirectory ?? EngineRegistry.defaultHelpersDirectory()
    }

    /// Overrides the helpers directory (tests, command-line tool).
    public func setHelpersDirectory(_ url: URL) {
        helpersDirectory = url
        cache.removeAll()
    }


    public static func defaultHelpersDirectory() -> URL? {
        let manager = FileManager.default
        var candidates: [URL] = []
        // App (or any code loaded in it): Contents/Helpers.
        candidates.append(Bundle.main.bundleURL.appending(path: "Contents/Helpers", directoryHint: .isDirectory))
        // App extension: <app>/Contents/PlugIns/X.appex → <app>/Contents/Helpers.
        if Bundle.main.bundleURL.pathExtension == "appex" {
            candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Helpers", directoryHint: .isDirectory))
        }
        // Command-line tool: its own directory.
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            candidates.append(executable.deletingLastPathComponent())
        }
        return candidates.first { manager.isExecutableFile(atPath: $0.appending(path: "dietimage-png").path) }
    }

    /// Validation helpers that are not optimizer engines (never user-toggleable).
    public static let jpegVerifierName = "dietimage-jpegcheck"
    private var helperCache: [String: URL] = [:]

    /// Validates (once) and returns a bundled helper that is not an engine.
    public func requireHelper(_ name: String) async throws -> URL {
        if let cached = helperCache[name] { return cached }
        guard let directory = helpersDirectory else {
            throw ItemFailure(kind: .engineUnavailable, message: "\(name) is missing from the app bundle.")
        }
        let url = directory.appending(path: name).resolvingSymlinksInPath()
        guard FileManager.default.isExecutableFile(atPath: url.path), Self.codeSignatureProblem(at: url) == nil else {
            throw ItemFailure(kind: .engineUnavailable, message: "\(name) is missing or damaged.",
                              recovery: "Reinstall Diet Image from a fresh copy.")
        }
        let output = try await ProcessRunner.run(ProcessRequest(executable: url, arguments: ["--version"],
                                                                timeout: .seconds(10), maximumCapturedBytes: 4096))
        guard output.succeeded else {
            throw ItemFailure(kind: .engineUnavailable, message: "\(name) failed its self-test.")
        }
        helperCache[name] = url
        return url
    }

    public func executableURL(for engine: EngineID) -> URL? {
        guard let name = engine.executableName, let directory = helpersDirectory else { return nil }
        return directory.appending(path: name)
    }

    /// Validates (once) and returns the executable for an engine.
    public func requireExecutable(_ engine: EngineID) async throws -> URL {
        let status = await status(for: engine)
        guard status.isUsable, let path = status.path else {
            throw ItemFailure(kind: .engineUnavailable,
                              message: "\(engine.displayName) is unavailable: \(status.summary).",
                              recovery: "Reinstall Diet Image from a fresh copy.")
        }
        return URL(fileURLWithPath: path)
    }

    public func status(for engine: EngineID) async -> EngineStatus {
        if let cached = cache[engine] { return cached }
        let status = await validate(engine)
        cache[engine] = status
        return status
    }

    public func allStatuses() async -> [EngineStatus] {
        var result: [EngineStatus] = []
        for engine in EngineID.allCases { result.append(await status(for: engine)) }
        return result
    }

    private func validate(_ engine: EngineID) async -> EngineStatus {
        guard engine.executableName != nil else { return EngineStatus(engine: engine, health: .builtIn, path: nil) }
        guard let url = executableURL(for: engine),
              FileManager.default.isExecutableFile(atPath: url.path) else {
            return EngineStatus(engine: engine, health: .missing, path: nil)
        }
        // The resolved path must stay inside the helpers directory (no symlink escape).
        let resolved = url.resolvingSymlinksInPath()
        if let directory = helpersDirectory?.resolvingSymlinksInPath(),
           !resolved.path.hasPrefix(directory.path + "/") {
            return EngineStatus(engine: engine, health: .invalidSignature("resolves outside the app bundle"), path: nil)
        }
        if let problem = Self.codeSignatureProblem(at: resolved) {
            return EngineStatus(engine: engine, health: .invalidSignature(problem), path: nil)
        }
        let versionArgument = engine == .jpegtran || engine == .cjpeg ? "-version" : "--version"
        do {
            let output = try await ProcessRunner.run(ProcessRequest(executable: resolved, arguments: [versionArgument],
                                                                    timeout: .seconds(10), maximumCapturedBytes: 4096))
            let text = (output.stdoutText + output.stderrText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard output.succeeded, !text.isEmpty else {
                return EngineStatus(engine: engine, health: .failedSelfTest("unexpected version output"), path: nil)
            }
            let firstLine = text.split(separator: "\n").first.map(String.init) ?? text
            return EngineStatus(engine: engine, health: .available(version: firstLine), path: resolved.path)
        } catch {
            return EngineStatus(engine: engine, health: .failedSelfTest(error.localizedDescription), path: nil)
        }
    }

    /// Returns nil when the executable carries a valid code signature.
    static func codeSignatureProblem(at url: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            return "unreadable signature"
        }
        let status = SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        if status == errSecSuccess { return nil }
        if status == errSecCSUnsigned { return "not signed" }
        return SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
    }

    /// A fingerprint of engine versions, part of every cache key.
    public func fingerprint() async -> String {
        var parts: [String] = []
        for engine in EngineID.allCases {
            let status = await status(for: engine)
            parts.append("\(engine.rawValue)=\(status.summary)")
        }
        return Hashing.sha256(Data(parts.joined(separator: ";").utf8))
    }
}
