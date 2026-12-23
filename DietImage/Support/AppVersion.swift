import Foundation

/// Version information read from the bundle's Info.plist, which is generated
/// from `Config/Version.xcconfig` for every target.
public struct AppVersion: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ string: String) {
        let parts = string.split(separator: ".").map { Int($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        major = parts[0]!
        minor = parts.count > 1 ? parts[1]! : 0
        patch = parts.count > 2 ? parts[2]! : 0
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public enum Bump: String, Sendable { case major, minor, patch }

    public func bumped(_ bump: Bump) -> AppVersion {
        switch bump {
        case .major: AppVersion(major: major + 1, minor: 0, patch: 0)
        case .minor: AppVersion(major: major, minor: minor + 1, patch: 0)
        case .patch: AppVersion(major: major, minor: minor, patch: patch + 1)
        }
    }
}

public struct BuildInfo: Sendable, Hashable {
    public var marketingVersion: String
    public var buildNumber: String
    public var channel: String
    public var buildDate: String

    public static func from(_ bundle: Bundle) -> BuildInfo {
        let info = bundle.infoDictionary ?? [:]
        func string(_ key: String) -> String? {
            guard let value = info[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.hasPrefix("$(") ? nil : trimmed
        }
        return BuildInfo(
            marketingVersion: string("CFBundleShortVersionString") ?? "0.0.0",
            buildNumber: string("CFBundleVersion") ?? "0",
            channel: string("DietImageUpdateChannel") ?? "stable",
            buildDate: string("DietImageBuildDate") ?? ""
        )
    }

    public static var current: BuildInfo { from(.main) }

    /// The version people see (About, Settings, `dietimage --version`, reports). Never the build number.
    public var displayVersion: String { marketingVersion }

    /// Version and build number, for diagnostics only.
    public var diagnosticVersion: String { "\(marketingVersion) (\(buildNumber))" }
}
