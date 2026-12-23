import Foundation

/// Finds recovery records left `pending` by a process that was terminated
/// between saving an original and confirming the commit, and restores the
/// original byte-for-byte whenever the destination no longer matches it.
public enum InterruptedCommitRecovery {
    public struct Report: Sendable, Equatable {
        public var restored = 0
        public var alreadyIntact = 0
        public var unreachable = 0
        public var failed = 0
    }

    public static func run(store: RecoveryStore, resolveURL: @Sendable (RecoveryRecord) -> URL? = defaultResolve) async -> Report {
        var report = Report()
        let committer = AtomicFileCommitter(recoveryStore: store)
        for record in await store.pendingRecords() {
            guard let url = resolveURL(record) else {
                report.unreachable += 1
                continue
            }
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            if (try? Hashing.sha256(of: url)) == record.sha256 {
                await store.discard(record.id)
                report.alreadyIntact += 1
                continue
            }
            do {
                try await committer.revert(record: record, destination: url)
                report.restored += 1
            } catch {
                report.failed += 1
                Log.recovery.error("Interrupted commit could not be restored: \(error.localizedDescription, privacy: .public)")
            }
        }
        return report
    }

    public static func defaultResolve(_ record: RecoveryRecord) -> URL? {
        if let bookmark = record.bookmark, case .resolved(let url, _) = Bookmarks.resolve(bookmark) { return url }
        let url = URL(fileURLWithPath: record.originalPath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
