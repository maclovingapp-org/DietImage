import Foundation

/// Parsed arguments for the `dietimage` command-line companion. Parsing is
/// pure (no I/O) so it is fully unit-tested; arguments are never passed
/// through a shell.
public struct CommandLineOptions: Sendable, Equatable {
    public enum Command: String, Sendable, Equatable {
        case optimize
        case open
        case formats
        case help
        case version
    }

    public var command: Command = .optimize
    public var paths: [String] = []
    public var preset: String = "lossless"
    public var outputMode: OutputMode = .replaceSafely
    public var outputDirectory: String?
    public var suffix: String = ".min"
    public var recursive = false
    public var json = false
    public var quiet = false
    public var verbose = false
    public var effort: EffortLevel = .normal
    public var metadata: String = "standard"
    public var jobs: Int?
    /// Largest allowed output in bytes (`--max-size`).
    public var maxBytes: Int64?
    /// Output format: nil keeps the source format; `automatic` compares formats.
    public var format: ImageFormat?
    public var automaticFormat = false

    public init() {}

    /// Parses sizes such as `500KB`, `1.5 MB`, `800k` or `250000` (bytes).
    /// KB and MB are decimal (1,000 and 1,000,000 bytes), as Finder shows them.
    public static func parseByteSize(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        let units: [(String, Double)] = [("mb", 1_000_000), ("m", 1_000_000), ("kb", 1_000), ("k", 1_000), ("b", 1), ("", 1)]
        for (suffix, scale) in units where trimmed.hasSuffix(suffix) {
            let number = trimmed.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            guard let value = Double(number), value > 0, value.isFinite else { continue }
            let bytes = value * scale
            return bytes >= 1_000 && bytes < 1e12 ? Int64(bytes.rounded()) : nil
        }
        return nil
    }

    /// Exit codes documented in `--help` and Docs.
    public enum ExitCode: Int32, Sendable {
        case success = 0
        case partialSuccess = 1
        case failure = 2
        case invalidInput = 64
        case cancelled = 130
    }

    public struct ParseError: Error, Equatable, Sendable, CustomStringConvertible {
        public var message: String
        public var description: String { message }
    }

    public static func parse(_ arguments: [String]) throws -> CommandLineOptions {
        var options = CommandLineOptions()
        var remaining = arguments[...]
        if let first = remaining.first, !first.hasPrefix("-") {
            switch first {
            case "optimize": options.command = .optimize; remaining = remaining.dropFirst()
            case "open": options.command = .open; remaining = remaining.dropFirst()
            case "formats": options.command = .formats; remaining = remaining.dropFirst()
            case "help": options.command = .help; remaining = remaining.dropFirst()
            default: break
            }
        }
        var onlyPaths = false
        while let argument = remaining.popFirst() {
            if onlyPaths || !argument.hasPrefix("-") || argument == "-" {
                options.paths.append(argument)
                continue
            }
            func value() throws -> String {
                guard let next = remaining.popFirst(), !next.isEmpty else {
                    throw ParseError(message: "\(argument) needs a value.")
                }
                return next
            }
            switch argument {
            case "--":
                onlyPaths = true
            case "--help", "-h":
                options.command = .help
            case "--version", "-V":
                options.command = .version
            case "--preset", "-p":
                let preset = try value().lowercased()
                guard ["lossless", "balanced", "smallest"].contains(preset) else {
                    throw ParseError(message: "Unknown preset “\(preset)”. Use lossless, balanced or smallest.")
                }
                options.preset = preset
            case "--output-mode", "-m":
                switch try value().lowercased() {
                case "replace", "replace-safely": options.outputMode = .replaceSafely
                case "beside", "save-beside": options.outputMode = .saveBeside
                case "export", "export-to-folder": options.outputMode = .exportToFolder
                case let other: throw ParseError(message: "Unknown output mode “\(other)”. Use replace, beside or export.")
                }
            case "--output", "-o":
                options.outputDirectory = try value()
            case "--suffix":
                let suffix = try value()
                guard OutputPathPlanner.sanitizedSuffix(suffix) != nil else {
                    throw ParseError(message: "Invalid suffix “\(suffix)”.")
                }
                options.suffix = suffix
            case "--recursive", "-r":
                options.recursive = true
            case "--json":
                options.json = true
            case "--quiet", "-q":
                options.quiet = true
            case "--verbose", "-v":
                options.verbose = true
            case "--effort":
                let text = try value().lowercased()
                guard let effort = EffortLevel.allCases.first(where: { $0.rawValue == text || $0.engineArgument == text }) else {
                    throw ParseError(message: "Unknown effort “\(text)”. Use fast, normal, extra or max.")
                }
                options.effort = effort
            case "--metadata":
                let text = try value().lowercased()
                guard ["standard", "privacy", "keep"].contains(text) else {
                    throw ParseError(message: "Unknown metadata policy “\(text)”. Use standard, privacy or keep.")
                }
                options.metadata = text
            case "--max-size", "-s":
                let text = try value()
                guard let bytes = parseByteSize(text) else {
                    throw ParseError(message: "Invalid size “\(text)”. Use a value such as 500KB or 1.5MB (at least 1KB).")
                }
                options.maxBytes = bytes
            case "--format", "-f":
                switch try value().lowercased() {
                case "original", "same": options.format = nil; options.automaticFormat = false
                case "auto", "automatic", "best": options.automaticFormat = true
                case "jpeg", "jpg": options.format = .jpeg
                case "png": options.format = .png
                case "webp": options.format = .webp
                case "jxl", "jpeg-xl", "jpegxl": options.format = .jxl
                case let other:
                    throw ParseError(message: "Unknown format “\(other)”. Use original, jpeg, png, webp, jxl or auto.")
                }
            case "--jobs", "-j":
                guard let jobs = Int(try value()), (1...ResourcePolicyCalculator.absoluteMaximumJobs).contains(jobs) else {
                    throw ParseError(message: "--jobs must be between 1 and \(ResourcePolicyCalculator.absoluteMaximumJobs).")
                }
                options.jobs = jobs
            default:
                throw ParseError(message: "Unknown option \(argument). Run dietimage --help.")
            }
        }
        if options.command == .optimize || options.command == .open {
            guard !options.paths.isEmpty else { throw ParseError(message: "No files or folders given.") }
        }
        if options.command == .optimize && options.outputMode == .exportToFolder && options.outputDirectory == nil {
            throw ParseError(message: "--output-mode export needs --output <folder>.")
        }
        if options.outputDirectory != nil && options.outputMode != .exportToFolder {
            options.outputMode = .exportToFolder
        }
        if options.command == .optimize && (options.format != nil || options.automaticFormat)
            && options.outputMode == .replaceSafely {
            throw ParseError(message: "--format needs --output-mode beside or export, so originals keep their format.")
        }
        return options
    }

    public var resolvedPreset: OptimizationPreset {
        switch preset {
        case "balanced": .balanced
        case "smallest": .smallest
        default: .lossless
        }
    }

    public var resolvedMetadata: MetadataPolicy {
        switch metadata {
        case "privacy": .privacy
        case "keep": .keepAll
        default: .standard
        }
    }

    /// Maps per-item outcomes onto the documented exit codes.
    public static func exitCode(succeeded: Int, failed: Int, cancelled: Bool) -> ExitCode {
        if cancelled { return .cancelled }
        if failed == 0 { return .success }
        return succeeded > 0 ? .partialSuccess : .failure
    }

    public static let helpText = """
    dietimage: optimize images locally with Diet Image's engines.

    USAGE
      dietimage [optimize] [options] <file-or-folder>...   Optimize now and wait (headless)
      dietimage open <file-or-folder>...                    Add to the Diet Image app's queue and return
      dietimage formats                                     Show supported formats and capabilities
      dietimage --version | --help

    OPTIONS
      -p, --preset lossless|balanced|smallest   Default: lossless (never changes pixels)
      -m, --output-mode replace|beside|export   Default: replace (original kept in the recovery store)
      -o, --output <folder>                     Export folder (implies --output-mode export)
          --suffix <text>                       Suffix for beside mode. Default: .min
      -r, --recursive                           Include subfolders
          --effort fast|normal|extra|max        Default: normal
          --metadata standard|privacy|keep      Default: standard
      -s, --max-size <size>                     Fit each image under a size such as 500KB or 1.5MB, keeping as
                                                much quality as possible (smaller dimensions only if needed)
      -f, --format original|jpeg|png|webp|jxl|auto
                                                Output format (beside or export only). auto compares formats per
                                                image and keeps the smallest, or the best quality at --max-size
      -j, --jobs <1-16>                         Parallel jobs. Default: automatic
          --json                                Print a JSON report to standard output
      -q, --quiet                               No progress messages
      -v, --verbose                             Show every engine candidate and why it was kept or rejected

    EXIT STATUS
      0 success (optimized, already optimal or skipped) · 1 partial success · 2 failure
      64 invalid input · 130 cancelled (Ctrl-C)

    Images are processed entirely on this Mac.
    """
}
