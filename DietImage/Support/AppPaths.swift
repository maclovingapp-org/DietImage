import Foundation

/// Locations Diet Image owns. Inside the App Sandbox these resolve into the
/// app's container; the command-line tool (not sandboxed) uses the equivalent
/// folders in the user's Library.
public enum AppPaths {
    /// UI tests (`-DietImageUITesting YES`) get their own data folders, so
    /// their batches and recovery copies never mix with the user's.
    public static var folderName: String {
        UserDefaults.standard.bool(forKey: "DietImageUITesting") ? "DietImage-UITests" : "DietImage"
    }

    public static var applicationSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appending(path: folderName, directoryHint: .isDirectory)
    }

    public static var recoveryStore: URL { applicationSupport.appending(path: "Recovery", directoryHint: .isDirectory) }
    /// Batch history written by earlier builds; removed at launch.
    public static var history: URL { applicationSupport.appending(path: "History", directoryHint: .isDirectory) }
    public static var caches: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appending(path: folderName, directoryHint: .isDirectory)
    }

    /// Root for per-job working directories. Everything below is disposable.
    public static var workRoot: URL {
        FileManager.default.temporaryDirectory.appending(path: "DietImage-Work", directoryHint: .isDirectory)
    }

    @discardableResult
    public static func ensureDirectory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Removes working directories left behind by a previous process that was
    /// terminated mid-job. Directories are named `<pid>-<uuid>`; only those whose
    /// process is gone are removed.
    public static func cleanStaleWorkDirectories() {
        let manager = FileManager.default
        // Copies handed to Shortcuts by "Optimize Images"; a day is ample for the
        // shortcut to have used them.
        let temporary = (try? manager.contentsOfDirectory(at: manager.temporaryDirectory,
                                                          includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in temporary where entry.lastPathComponent.hasPrefix("DietImage-Intent-") {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < Date().addingTimeInterval(-86_400) { try? manager.removeItem(at: entry) }
        }
        guard let entries = try? manager.contentsOfDirectory(at: workRoot, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard let pidText = name.split(separator: "-").first, let pid = Int32(pidText) else {
                try? manager.removeItem(at: entry)
                continue
            }
            if pid == getpid() { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                try? manager.removeItem(at: entry)
            }
        }
    }
}
