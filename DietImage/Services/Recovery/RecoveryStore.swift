import Darwin
import Foundation

/// Keeps byte-exact copies of originals replaced by "Replace Safely", with a
/// bounded, user-configurable retention policy. Records are small JSON files;
/// no image data is ever stored in a database.
public actor RecoveryStore {
    public static let shared = RecoveryStore(root: AppPaths.recoveryStore)

    public nonisolated let root: URL
    private var records: [UUID: RecoveryRecord] = [:]
    private var loaded = false

    public init(root: URL) {
        self.root = root
    }

    /// One small JSON file per record: every capture/commit is an O(1),
    /// atomic write, so large batches never rewrite a growing index.
    private var recordsDirectory: URL { root.appending(path: "records", directoryHint: .isDirectory) }
    private func recordURL(_ id: UUID) -> URL { recordsDirectory.appending(path: "\(id.uuidString).json") }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let decoder = JSONDecoder.recovery
        // Legacy single-file index (earlier builds).
        let legacy = root.appending(path: "records.json")
        if let data = try? Data(contentsOf: legacy), let decoded = try? decoder.decode([RecoveryRecord].self, from: data) {
            for record in decoded { records[record.id] = record; write(record) }
            try? FileManager.default.removeItem(at: legacy)
        }
        guard let files = try? FileManager.default.contentsOfDirectory(at: recordsDirectory, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let record = try? decoder.decode(RecoveryRecord.self, from: data) {
                records[record.id] = record
            }
        }
    }

    private func persist(_ record: RecoveryRecord) throws {
        try AppPaths.ensureDirectory(recordsDirectory)
        try JSONEncoder.recovery.encode(record).write(to: recordURL(record.id), options: .atomic)
    }

    private func write(_ record: RecoveryRecord) {
        do { try persist(record) } catch {
            Log.recovery.error("Failed to persist recovery record: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func deleteRecordFile(_ id: UUID) {
        try? FileManager.default.removeItem(at: recordURL(id))
    }

    public func allRecords() -> [RecoveryRecord] {
        loadIfNeeded()
        return records.values.sorted { $0.createdAt > $1.createdAt }
    }

    public func record(_ id: UUID) -> RecoveryRecord? {
        loadIfNeeded()
        return records[id]
    }

    public func storedFileURL(for record: RecoveryRecord) -> URL {
        root.appending(path: record.batchID.uuidString).appending(path: record.id.uuidString).appending(path: record.storedFileName)
    }

    /// Copies the original into the store (APFS clone when possible) and
    /// verifies the stored bytes by hash before anything is replaced. The copy
    /// and hash run outside the actor, so one large file doesn't hold up other
    /// jobs' captures, commits or a revert; only registering the record is isolated.
    public nonisolated func capture(original: URL, batchID: UUID, expectedSHA256: String,
                                    bookmark: Data? = nil) async throws -> RecoveryRecord {
        let id = UUID()
        let directory = root.appending(path: batchID.uuidString).appending(path: id.uuidString)
        try AppPaths.ensureDirectory(directory)
        let storedName = original.lastPathComponent
        let destination = directory.appending(path: storedName)
        let status = original.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                copyfile(source, target, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA | COPYFILE_STAT | COPYFILE_XATTR))
            }
        }
        guard status == 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw ItemFailure(kind: .writeFailed, message: "Couldn't save a recovery copy of the original.",
                              recovery: "Free up disk space or switch to Save Beside. The original was not changed.")
        }
        let hash = try Hashing.sha256(of: destination)
        guard hash == expectedSHA256 else {
            try? FileManager.default.removeItem(at: directory)
            throw ItemFailure(kind: .writeFailed, message: "The original changed while Diet Image was working.",
                              recovery: "Retry once the file is no longer being edited.")
        }
        let size = (try? FileSnapshot.size(of: destination)) ?? 0
        let record = RecoveryRecord(id: id, batchID: batchID, originalPath: original.path(percentEncoded: false),
                                    fileName: original.lastPathComponent, storedFileName: storedName,
                                    originalSize: size, sha256: hash, bookmark: bookmark)
        do { try await register(record) } catch {
            // Without its record, an interrupted commit couldn't be undone.
            try? FileManager.default.removeItem(at: directory)
            throw ItemFailure(kind: .writeFailed, message: "Couldn't save a recovery record for the original.",
                              recovery: "Free up disk space or switch to Save Beside. The original was not changed.")
        }
        return record
    }

    private func register(_ record: RecoveryRecord) throws {
        loadIfNeeded()
        try persist(record)
        records[record.id] = record
    }

    public func markCommitted(_ id: UUID, optimizedSize: Int64, bookmark: Data?, trashedCopy: URL?) {
        loadIfNeeded()
        guard var record = records[id] else { return }
        record.status = .committed
        record.optimizedSize = optimizedSize
        if let bookmark { record.bookmark = bookmark }
        record.trashedCopyURL = trashedCopy
        records[id] = record
        write(record)
    }

    public func markReverted(_ id: UUID) {
        loadIfNeeded()
        guard var record = records[id] else { return }
        record.status = .reverted
        records[id] = record
        write(record)
    }

    /// Removes a capture that was never committed (the original is untouched).
    public func discard(_ id: UUID) {
        loadIfNeeded()
        guard let record = records.removeValue(forKey: id) else { return }
        try? FileManager.default.removeItem(at: storedFileURL(for: record).deletingLastPathComponent())
        deleteRecordFile(id)
    }

    /// Records still `pending` belong to a commit interrupted by a crash or
    /// forced quit. They are never purged automatically.
    public func pendingRecords() -> [RecoveryRecord] {
        loadIfNeeded()
        return records.values.filter { $0.status == .pending }
    }

    /// Applies the retention policy. Records of active batches and pending
    /// records are never removed. Returns the number of records purged.
    @discardableResult
    public func applyRetention(_ retention: RecoveryRetention, protectedBatches: Set<UUID>, now: Date = Date()) -> Int {
        loadIfNeeded()
        let cutoff = now.addingTimeInterval(-Double(retention.maximumAgeDays) * 86_400)
        var removable = records.values
            .filter { $0.status != .pending && !protectedBatches.contains($0.batchID) }
            .sorted { $0.createdAt < $1.createdAt }
        var purged = 0
        var total = records.values.reduce(Int64(0)) { $0 + $1.originalSize }
        for record in removable where record.createdAt < cutoff {
            remove(record)
            total -= record.originalSize
            purged += 1
        }
        removable.removeAll { $0.createdAt < cutoff }
        for record in removable where total > retention.maximumBytes {
            remove(record)
            total -= record.originalSize
            purged += 1
        }
        return purged
    }

    private func remove(_ record: RecoveryRecord) {
        records[record.id] = nil
        deleteRecordFile(record.id)
        let directory = storedFileURL(for: record).deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
        // rmdir(2) only succeeds on an empty directory, so this is O(1) per record.
        // Listing the batch folder here made pruning thousands of records
        // quadratic and held the actor (and new captures) for minutes.
        _ = directory.deletingLastPathComponent().withUnsafeFileSystemRepresentation { path in
            path.map { rmdir($0) }
        }
    }

    public func removeAll(protectedBatches: Set<UUID>) {
        loadIfNeeded()
        for record in records.values where record.status != .pending && !protectedBatches.contains(record.batchID) {
            remove(record)
        }
    }
}

extension JSONEncoder {
    static let recovery: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let recovery: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
