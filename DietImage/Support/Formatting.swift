import Foundation

/// Locale-aware formatting for bytes, percentages, counts and durations.
public enum Formatting {
    public static func bytes(_ count: Int64, locale: Locale = .current) -> String {
        count.formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale))
    }

    public static func signedSavings(_ count: Int64, locale: Locale = .current) -> String {
        count > 0 ? "−" + bytes(count, locale: locale) : bytes(0, locale: locale)
    }

    public static func percent(_ fraction: Double, locale: Locale = .current) -> String {
        fraction.formatted(.percent.precision(.fractionLength(fraction > 0 && fraction < 0.1 ? 1 : 0)).locale(locale))
    }

    public static func count(_ value: Int, locale: Locale = .current) -> String {
        value.formatted(.number.locale(locale))
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let components = Duration.seconds(max(0, seconds))
        if seconds < 60 {
            return components.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated,
                                               maximumUnitCount: seconds < 10 ? 2 : 1))
        }
        return components.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                           maximumUnitCount: 2))
    }

    /// Elapsed clock style (1:05, 12:04:33) for the summary bar.
    public static func elapsed(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds)).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    public static func date(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    /// "~/Pictures/Screenshots" style abbreviation of a parent directory.
    public static func abbreviatedLocation(of url: URL) -> String {
        let parent = url.deletingLastPathComponent().path(percentEncoded: false)
        return abbreviatePath(parent)
    }

    public static func abbreviatePath(_ path: String) -> String {
        var trimmed = path
        if trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        let home = realHomeDirectory()
        if trimmed == home { return "~" }
        if trimmed.hasPrefix(home + "/") { return "~" + trimmed.dropFirst(home.count) }
        return trimmed
    }

    /// The user's real home directory even inside the App Sandbox (where
    /// `NSHomeDirectory()` points at the container).
    public static func realHomeDirectory() -> String { home }

    /// Looked up once: `getpwuid` is called for every queued item and path label.
    private static let home: String = {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }()
}
