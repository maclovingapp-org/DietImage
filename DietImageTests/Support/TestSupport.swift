import CoreGraphics
import Foundation
import ImageIO
@testable import DietImageKit
import Testing
import UniformTypeIdentifiers

final class BundleToken {}

/// Locates build products (engines and the CLI sit next to the test bundle)
/// and creates isolated temporary folders and pipelines for each test.
enum TestEnvironment {
    static let productsDirectory: URL = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent()
    static let registry = EngineRegistry(helpersDirectory: productsDirectory)
    static let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func temporaryDirectory(_ name: String = #function) throws -> URL {
        let safe = name.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory
            .appending(path: "DietImageTests/\(safe)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func recoveryStore() throws -> RecoveryStore {
        RecoveryStore(root: try temporaryDirectory("recovery").appending(path: "Recovery"))
    }

    static func pipeline(recovery: RecoveryStore? = nil, cache: ResultCache? = nil) throws -> OptimizationPipeline {
        OptimizationPipeline(registry: registry, committer: AtomicFileCommitter(recoveryStore: try recovery ?? recoveryStore()),
                             cache: cache, memory: nil)
    }

    static func settings(_ preset: OptimizationPreset = .lossless, metadata: MetadataPolicy = .standard,
                         effort: EffortLevel = .fast, conversion: ImageFormat? = nil, automaticFormat: Bool = false,
                         targetBytes: Int64? = nil) -> OptimizationSettings {
        PresetResolver.resolve(preset, options: GlobalOptimizationOptions(effort: effort, metadata: metadata,
                                                                          conversionTarget: conversion,
                                                                          automaticFormat: automaticFormat,
                                                                          targetBytes: targetBytes))
    }

    static func run(_ url: URL, preset: OptimizationPreset = .lossless, metadata: MetadataPolicy = .standard,
                    mode: OutputMode = .replaceSafely, exportRoot: URL? = nil, relativeDirectory: String = "",
                    preservation: PreservationOptions = PreservationOptions(), conversion: ImageFormat? = nil,
                    automaticFormat: Bool = false, targetBytes: Int64? = nil,
                    pipeline: OptimizationPipeline? = nil, effort: EffortLevel = .fast) async throws -> JobOutcome {
        let job = OptimizationJob(itemID: UUID(), sourceURL: url, batchID: UUID(),
                                  settings: settings(preset, metadata: metadata, effort: effort, conversion: conversion,
                                                     automaticFormat: automaticFormat, targetBytes: targetBytes),
                                  output: OutputPlan(mode: mode, exportRoot: exportRoot, relativeDirectory: relativeDirectory,
                                                     preservation: preservation))
        return await (try pipeline ?? self.pipeline()).run(job)
    }

    static func decode(_ url: URL, index: Int = 0) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, index, nil)
    }

    static func frameCount(_ url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return 0 }
        return CGImageSourceGetCount(source)
    }

    static func properties(_ url: URL) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [:] }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    }

    static func pixelsEqual(_ a: URL, _ b: URL) -> Bool {
        guard let left = decode(a), let right = decode(b),
              let difference = PixelComparison.compare(left, right, preferSixteenBit: true) else { return false }
        return difference.maximum <= CandidateValidator.losslessTolerance
    }

    static func sha(_ url: URL) throws -> String { try Hashing.sha256(of: url) }

    /// Writes a WebP using the bundled engine (ImageIO cannot encode WebP).
    static func makeWebP(_ url: URL, lossless: Bool, width: Int = 320, height: Int = 240) async throws {
        let image = FixtureFactory.photo(width: width, height: height, seed: 21)
        guard let raw = ImageIOEngine.rgbaData(image) else { throw CocoaError(.fileWriteUnknown) }
        let rawURL = url.deletingLastPathComponent().appending(path: "pixels-\(UUID().uuidString).rgba")
        try raw.data.write(to: rawURL)
        defer { try? FileManager.default.removeItem(at: rawURL) }
        let tool = productsDirectory.appending(path: "dietimage-webp")
        var arguments = ["encode"] + (lossless ? ["--lossless", "--effort", "1"] : ["--quality", "95"])
        arguments += ["--width", "\(width)", "--height", "\(height)", rawURL.path, url.path]
        let output = try await ProcessRunner.run(ProcessRequest(executable: tool, arguments: arguments))
        guard output.succeeded else { throw CocoaError(.fileWriteUnknown) }
    }

    static func result(_ outcome: JobOutcome, sourceLocation: SourceLocation = #_sourceLocation) -> OptimizationResult? {
        switch outcome {
        case .optimized(let result), .alreadyOptimal(let result): return result
        default:
            Issue.record("Expected a result, got \(outcome)", sourceLocation: sourceLocation)
            return nil
        }
    }
}

extension JobOutcome: CustomStringConvertible {
    public var description: String {
        switch self {
        case .optimized(let result): "optimized(\(result.originalSize)→\(result.finalSize))"
        case .alreadyOptimal: "alreadyOptimal"
        case .skipped(let reason, _): "skipped(\(reason.message))"
        case .failed(let failure, _): "failed(\(failure.message))"
        case .cancelled: "cancelled"
        }
    }

    var isOptimized: Bool { if case .optimized = self { return true }; return false }
    var isAlreadyOptimal: Bool { if case .alreadyOptimal = self { return true }; return false }
    var isSkipped: Bool { if case .skipped = self { return true }; return false }
    var isFailed: Bool { if case .failed = self { return true }; return false }
    var isCancelled: Bool { if case .cancelled = self { return true }; return false }
}
