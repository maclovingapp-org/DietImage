import Foundation
import os

/// Unified logging. File paths are logged with `.private` so they never
/// appear in sysdiagnoses unless the user explicitly enables it.
public enum Log {
    public static let subsystem = "com.macloving.dietimage"
    public static let pipeline = Logger(subsystem: subsystem, category: "pipeline")
    public static let engines = Logger(subsystem: subsystem, category: "engines")
    public static let files = Logger(subsystem: subsystem, category: "files")
    public static let queue = Logger(subsystem: subsystem, category: "queue")
    public static let recovery = Logger(subsystem: subsystem, category: "recovery")
    public static let performance = Logger(subsystem: subsystem, category: "performance")
    public static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)
}
