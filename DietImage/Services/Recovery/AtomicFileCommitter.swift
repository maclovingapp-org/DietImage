import Darwin
import Foundation
import os

/// Commits a validated candidate to its destination. Every path either leaves
/// the previous valid file or the new valid file in place — never a partial one.
public struct AtomicFileCommitter: Sendable {
    public struct Commit: Sendable {
        public var finalURL: URL
        public var finalSize: Int64
        public var recoveryRecordID: UUID?
        public var warnings: [ItemWarning]
        /// Informational notes (e.g. group ownership the user may not set).
        public var notes: [String] = []
    }

    public let recoveryStore: RecoveryStore
    /// Tests simulate a full or failing disk: called with the source and the bytes
    /// written so far; a non-zero errno fails the in-place write there.
    var inPlaceFault: (@Sendable (URL, Int) -> Int32)?
    /// Moves a file to the Trash (replaced in tests).
    var moveToTrash: @Sendable (URL) throws -> URL? = { url in
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return resulting as URL?
    }

    public init(recoveryStore: RecoveryStore = .shared) {
        self.recoveryStore = recoveryStore
    }

    // MARK: Replace Safely

    public func replace(original: URL, snapshot: FileSnapshot, sourceSHA256: String, candidate: URL, plan: OutputPlan,
                        batchID: UUID, policy: MetadataPolicy) async throws -> Commit {
        // The original must still be what we analyzed.
        let current = try FileSnapshot.capture(original, includeAttributes: false)
        guard current.identity == snapshot.identity, current.size == snapshot.size,
              current.modificationDate == snapshot.modificationDate else {
            throw ItemFailure(kind: .writeFailed, message: "The original changed while Diet Image was working.",
                              recovery: "Nothing was replaced. Retry when the file is no longer being edited.")
        }
        if current.isLocked {
            throw ItemFailure(kind: .locked, message: "The file is locked.",
                              recovery: "Unlock it in Finder (File ▸ Get Info ▸ Locked) or use Save Beside.")
        }
        guard access(original.path, W_OK) == 0 else {
            throw ItemFailure(kind: .readOnly, message: "You don't have permission to change this file.",
                              recovery: "Use Save Beside or Export, or change the file's permissions in Finder.")
        }

        // Bookmark first, while access is certain, so an interrupted commit can
        // still be found and restored after a relaunch.
        let preBookmark = try? original.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                                                     relativeTo: nil)
        let record = try await recoveryStore.capture(original: original, batchID: batchID, expectedSHA256: sourceSHA256,
                                                     bookmark: preBookmark)
        var warnings: [ItemWarning] = []
        var startedInPlace = false
        do {
            let inPlace = plan.preservation.hardlinks == .updateAllLinks && snapshot.linkCount > 1
            if inPlace {
                startedInPlace = true
                try writeInPlace(candidate: candidate, destination: original)
            } else {
                do {
                    try swapAtomically(candidate: candidate, destination: original, snapshot: snapshot, plan: plan,
                                       policy: policy, warnings: &warnings)
                } catch let failure as ItemFailure where failure.kind == .accessDenied {
                    // The sandbox grants access to the file but not its folder:
                    // update the same file in place (the original is already in
                    // the recovery store, so this remains recoverable).
                    startedInPlace = true
                    try writeInPlace(candidate: candidate, destination: original)
                }
                if snapshot.linkCount > 1 && !inPlace {
                    warnings.append(ItemWarning(kind: .hardlinkBroken,
                                                message: "Other hard links to this file still have the original data.",
                                                recovery: "Change the hard-link setting in Files & Recovery to update every link."))
                }
            }
        } catch {
            guard startedInPlace else {
                // A swap replaces everything or nothing; drop the capture.
                await recoveryStore.discard(record.id)
                throw error
            }
            // An in-place write can stop part-way (full disk, I/O error). The saved
            // copy is then the only good one: put it back, and drop it only once the
            // original is verified intact.
            guard await putBack(record, to: original, snapshot: snapshot, plan: plan, policy: policy) else {
                throw Self.damagedFailure
            }
            throw error
        }
        let restored = restoreAttributesWithNotes(on: original, snapshot: snapshot, plan: plan, policy: policy)
        warnings += restored.warnings

        let finalSize = try FileSnapshot.size(of: original)
        let candidateHash = try Hashing.sha256(of: candidate)
        let committedHash = try Hashing.sha256(of: original)
        guard candidateHash == committedHash else {
            // Should never happen; restore the original immediately.
            guard await putBack(record, to: original, snapshot: snapshot, plan: plan, policy: policy) else {
                throw Self.damagedFailure
            }
            throw ItemFailure(kind: .writeFailed, message: "The written file didn't match the verified output.",
                              recovery: "The original was restored. Check the disk for errors.")
        }
        var trashed: URL?
        if plan.recovery == .trashAndRecoveryStore {
            do { trashed = try await trashCopy(of: record) } catch {
                warnings.append(ItemWarning(kind: .trashCopyFailed, message: "Couldn't place a copy of the original in the Trash.",
                                            recovery: "The original is still available in Diet Image's recovery store."))
            }
        }
        let bookmark = try? original.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                                                  relativeTo: nil)
        await recoveryStore.markCommitted(record.id, optimizedSize: finalSize, bookmark: bookmark, trashedCopy: trashed)
        return Commit(finalURL: original, finalSize: finalSize, recoveryRecordID: record.id, warnings: warnings,
                      notes: restored.notes)
    }

    static let damagedFailure = ItemFailure(
        kind: .writeFailed, message: "The file couldn't be written completely.",
        recovery: "The original is safe in Diet Image's recovery store and is put back the next time Diet Image opens.")

    /// Makes sure the destination holds the original again after a failed commit.
    /// Returns false, keeping the record pending for the next launch, if it can't.
    func putBack(_ record: RecoveryRecord, to original: URL, snapshot: FileSnapshot, plan: OutputPlan,
                 policy: MetadataPolicy) async -> Bool {
        func isIntact() -> Bool { (try? Hashing.sha256(of: original)) == record.sha256 }
        if !isIntact() {
            // In place first, so other hard links to the file are repaired too.
            try? writeInPlace(candidate: recoveryStoreURL(record), destination: original)
            if !isIntact() { try? restore(record: record, to: original) }
            guard isIntact() else { return false }
            _ = restoreAttributes(on: original, snapshot: snapshot, plan: plan, policy: .keepAll)
        }
        await recoveryStore.discard(record.id)
        return true
    }

    /// Writes into a temporary item on the same volume, then swaps it into place
    /// with a single rename-style replacement.
    func swapAtomically(candidate: URL, destination: URL, snapshot: FileSnapshot, plan: OutputPlan, policy: MetadataPolicy,
                        warnings: inout [ItemWarning]) throws {
        let manager = FileManager.default
        let temporaryDirectory: URL
        do {
            temporaryDirectory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: destination, create: true)
        } catch {
            throw ItemFailure(kind: .accessDenied, message: "No replacement directory available.")
        }
        defer { try? manager.removeItem(at: temporaryDirectory) }
        let staged = temporaryDirectory.appending(path: destination.lastPathComponent)
        try cloneOrCopy(from: candidate, to: staged)
        chmod(staged.path, snapshot.mode)
        do {
            _ = try manager.replaceItemAt(destination, withItemAt: staged, backupItemName: nil, options: [.usingNewMetadataOnly])
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain,
               [NSFileWriteNoPermissionError, NSFileReadNoPermissionError, NSFileWriteUnknownError].contains(nsError.code) {
                throw ItemFailure(kind: .accessDenied, message: "macOS blocked replacing the file.")
            }
            if let posix = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain,
               posix.code == Int(EPERM) || posix.code == Int(EACCES) {
                throw ItemFailure(kind: .accessDenied, message: "macOS blocked replacing the file.")
            }
            throw ItemFailure(kind: .writeFailed, message: "Couldn't replace the file: \(Redaction.redact(nsError.localizedDescription))",
                              recovery: "The original is unchanged.")
        }
    }

    /// Overwrites the destination's contents while keeping its inode (so all hard
    /// links and the sandbox's file-level permission stay valid).
    func writeInPlace(candidate: URL, destination: URL) throws {
        let data = try Data(contentsOf: candidate, options: .mappedIfSafe)
        let descriptor = open(destination.path, O_WRONLY)
        guard descriptor >= 0 else { throw FileSnapshot.posixFailure(errno, url: destination) }
        defer { close(descriptor) }
        var written = 0
        let status: Int32 = data.withUnsafeBytes { buffer in
            while written < buffer.count {
                if let fault = inPlaceFault?(candidate, written), fault != 0 { return fault }
                let result = pwrite(descriptor, buffer.baseAddress! + written,
                                    min(buffer.count - written, 1 << 24), off_t(written))
                if result < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                written += result
            }
            return 0
        }
        guard status == 0 else { throw FileSnapshot.posixFailure(status, url: destination) }
        guard ftruncate(descriptor, off_t(data.count)) == 0, fcntl(descriptor, F_FULLFSYNC) != -1 || fsync(descriptor) == 0
        else { throw FileSnapshot.posixFailure(errno, url: destination) }
    }

    /// Clones the file on APFS (instant, no extra disk space) and falls back to a
    /// data copy elsewhere. The destination must not exist.
    func cloneOrCopy(from source: URL, to destination: URL) throws {
        let status = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                copyfile(from, to, nil, copyfile_flags_t(COPYFILE_CLONE))
            }
        }
        guard status == 0 else { throw FileSnapshot.posixFailure(errno, url: destination) }
        // A clone carries the source's flags and mode (e.g. Locked, read-only);
        // the copy is ours to modify and delete.
        _ = destination.withUnsafeFileSystemRepresentation { path in path.map { chflags($0, 0) } }
        chmod(destination.path, 0o600)
    }

    func copyData(from source: URL, to destination: URL) throws {
        let status = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                copyfile(from, to, nil, copyfile_flags_t(COPYFILE_DATA))
            }
        }
        guard status == 0 else { throw FileSnapshot.posixFailure(errno, url: destination) }
    }

    /// Restores permissions, ownership (when permitted), extended attributes and
    /// dates. Returns warnings for anything the file system refused.
    func restoreAttributes(on url: URL, snapshot: FileSnapshot, plan: OutputPlan, policy: MetadataPolicy) -> [ItemWarning] {
        restoreAttributesWithNotes(on: url, snapshot: snapshot, plan: plan, policy: policy).warnings
    }

    func restoreAttributesWithNotes(on url: URL, snapshot: FileSnapshot, plan: OutputPlan,
                                    policy: MetadataPolicy) -> (warnings: [ItemWarning], notes: [String]) {
        var warnings: [ItemWarning] = []
        var ownershipNote: String?
        let preservation = plan.preservation
        if preservation.permissions {
            if chmod(url.path, snapshot.mode) != 0 {
                warnings.append(ItemWarning(kind: .attributesNotPreserved, message: "Permissions couldn't be restored."))
            }
            if chown(url.path, snapshot.ownerID, snapshot.groupID) != 0 {
                var info = stat()
                if stat(url.path, &info) == 0, info.st_uid != snapshot.ownerID {
                    warnings.append(ItemWarning(kind: .attributesNotPreserved,
                                                message: "File ownership couldn't be preserved (the volume or permissions don't allow it)."))
                } else if info.st_gid != snapshot.groupID {
                    // Setting a group the user doesn't belong to needs admin rights;
                    // this is expected and reported as a note, not a warning.
                    ownershipNote = "Group ownership changed: macOS only lets you assign groups you belong to."
                }
            }
        }
        let attributes: [String: Data]
        if preservation.finderTagsAndAttributes {
            attributes = ExtendedAttributes.filtered(snapshot.extendedAttributes, policy: policy.extendedAttributes)
        } else {
            attributes = [:]
        }
        let existing = (try? ExtendedAttributes.read(url)) ?? [:]
        let stale = existing.keys.filter { attributes[$0] == nil && !ExtendedAttributes.systemManaged.contains($0) }
        if !stale.isEmpty {
            url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return }
                for name in stale { removexattr(path, name, XATTR_NOFOLLOW) }
            }
        }
        let failed = ExtendedAttributes.write(attributes, to: url)
        if !failed.isEmpty {
            warnings.append(ItemWarning(kind: .attributesNotPreserved,
                                        message: "Some extended attributes couldn't be preserved (\(failed.count)).",
                                        recovery: "The volume may not support extended attributes."))
        }
        var dates: [FileAttributeKey: Any] = [:]
        if preservation.modificationDate { dates[.modificationDate] = snapshot.modificationDate }
        if preservation.creationDate, let created = snapshot.creationDate { dates[.creationDate] = created }
        if !dates.isEmpty {
            do { try FileManager.default.setAttributes(dates, ofItemAtPath: url.path) } catch {
                warnings.append(ItemWarning(kind: .attributesNotPreserved, message: "File dates couldn't be preserved."))
            }
        }
        return (warnings, ownershipNote.map { [$0] } ?? [])
    }

    // MARK: Save Beside / Export

    /// Moves a file unless something exists at `to`. Returns 0 or an errno (EEXIST).
    /// ExFAT, FAT and some network volumes have no exclusive rename; there an empty
    /// file created with O_EXCL claims the name, and the rename then replaces it.
    static func moveWithoutReplacing(_ from: UnsafePointer<CChar>, _ to: UnsafePointer<CChar>,
                                     hasExclusiveRename: Bool = true) -> Int32 {
        if hasExclusiveRename {
            if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
            guard errno == ENOTSUP || errno == EINVAL else { return errno }
        }
        let descriptor = open(to, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { return errno }
        close(descriptor)
        if rename(from, to) == 0 { return 0 }
        let code = errno
        unlink(to)
        return code
    }

    /// Planning the name and moving the file into place happen under one lock, so
    /// images finishing at the same moment can't be given the same name.
    private static let namingLock = OSAllocatedUnfairLock()

    /// - Parameters:
    ///   - directory: the folder `destination` is in.
    ///   - tag: identifies the batch and source in the output marker.
    ///   - destination: picks the final name; `replacesPrevious` allows replacing
    ///     an earlier output there. Any other existing file is never replaced.
    func writeNew(candidate: URL, directory: URL, tag: String, snapshot: FileSnapshot, plan: OutputPlan,
                  policy: MetadataPolicy,
                  destination plannedDestination: () throws -> (url: URL, replacesPrevious: Bool)) throws -> Commit {
        let manager = FileManager.default
        if plan.mode == .exportToFolder {
            do { try manager.createDirectory(at: directory, withIntermediateDirectories: true) } catch {
                throw ItemFailure(kind: .accessDenied, message: "Couldn't create the export folder.",
                                  recovery: "Choose the export folder again in the toolbar's output menu.")
            }
        }
        // Stage next to the destination, then move into place with an exclusive
        // rename so an existing file is never clobbered by accident.
        let staged = directory.appending(path: ".dietimage-\(UUID().uuidString)")
        do {
            try copyData(from: candidate, to: staged)
        } catch let failure as ItemFailure {
            try? manager.removeItem(at: staged)
            if failure.kind == .accessDenied {
                throw ItemFailure(kind: .accessDenied, message: "macOS blocked writing next to the original.",
                                  recovery: "Grant Diet Image access to the folder, or choose Export to Folder.")
            }
            throw failure
        }
        var warnings: [ItemWarning] = []
        OutputPathPlanner.markAsOutput(staged, tag: tag)
        let destination: URL
        let code: Int32
        do {
            (destination, code) = try Self.namingLock.withLockUnchecked {
                let (url, replaces) = try plannedDestination()
                let status: Int32 = staged.withUnsafeFileSystemRepresentation { from in
                    url.withUnsafeFileSystemRepresentation { to in
                        guard let from, let to else { return EINVAL }
                        if replaces { return rename(from, to) == 0 ? 0 : errno }
                        return Self.moveWithoutReplacing(from, to)
                    }
                }
                return (url, status)
            }
        } catch {
            try? manager.removeItem(at: staged)
            throw error
        }
        guard code == 0 else {
            try? manager.removeItem(at: staged)
            if code == EEXIST {
                throw ItemFailure(kind: .writeFailed, message: "A file with the output name appeared meanwhile.",
                                  recovery: "Retry; Diet Image will pick a new name.")
            }
            throw FileSnapshot.posixFailure(code, url: destination)
        }
        if plan.preservation.permissions { chmod(destination.path, snapshot.mode & ~mode_t(S_ISUID | S_ISGID)) }
        if plan.preservation.finderTagsAndAttributes {
            var filtered = ExtendedAttributes.filtered(snapshot.extendedAttributes, policy: policy.extendedAttributes)
            filtered[OutputPathPlanner.outputMarkerAttribute] = nil
            if !ExtendedAttributes.write(filtered, to: destination).isEmpty {
                warnings.append(ItemWarning(kind: .attributesNotPreserved, message: "Some extended attributes weren't copied."))
            }
        }
        let size = try FileSnapshot.size(of: destination)
        return Commit(finalURL: destination, finalSize: size, recoveryRecordID: nil, warnings: warnings)
    }

    // MARK: Revert

    /// Restores the recorded original byte-for-byte to `destination`. If the file
    /// was edited after Diet Image optimized it, that newer version goes to the
    /// Trash first.
    public func revert(record: RecoveryRecord, destination: URL) async throws {
        if record.status == .committed, let optimizedSize = record.optimizedSize,
           let size = try? FileSnapshot.size(of: destination), size != optimizedSize,
           (try? Hashing.sha256(of: destination)) != record.sha256 {
            do { _ = try trashCopy(of: destination, named: destination.lastPathComponent) } catch {
                throw ItemFailure(kind: .writeFailed, message: "The file was changed after it was optimized, and the newer version couldn't be moved to the Trash.",
                                  recovery: "Nothing was reverted. Save a copy of the newer version, then revert again.")
            }
        }
        try restore(record: record, to: destination)
        let restoredHash = try Hashing.sha256(of: destination)
        guard restoredHash == record.sha256 else {
            throw ItemFailure(kind: .writeFailed, message: "The restored file didn't match the saved original.",
                              recovery: "The saved original is still in the recovery store.")
        }
        await recoveryStore.markReverted(record.id)
    }

    func restore(record: RecoveryRecord, to destination: URL) throws {
        let stored = recoveryStoreURL(record)
        guard FileManager.default.fileExists(atPath: stored.path) else {
            throw ItemFailure(kind: .fileMissing, message: "The saved original is no longer in the recovery store.",
                              recovery: "It may have expired under the retention policy.")
        }
        var ignored: [ItemWarning] = []
        let snapshot = try FileSnapshot.capture(destination)
        do {
            try swapAtomically(candidate: stored, destination: destination, snapshot: snapshot,
                               plan: OutputPlan(mode: .replaceSafely), policy: .keepAll, warnings: &ignored)
        } catch let failure as ItemFailure where failure.kind == .accessDenied {
            try writeInPlace(candidate: stored, destination: destination)
        }
        _ = restoreAttributes(on: destination, snapshot: snapshot, plan: OutputPlan(mode: .replaceSafely), policy: .keepAll)
    }

    func recoveryStoreURL(_ record: RecoveryRecord) -> URL {
        recoveryStore.root.appending(path: record.batchID.uuidString).appending(path: record.id.uuidString)
            .appending(path: record.storedFileName)
    }

    func trashCopy(of record: RecoveryRecord) async throws -> URL? {
        try trashCopy(of: recoveryStoreURL(record), named: record.fileName)
    }

    func trashCopy(of file: URL, named name: String) throws -> URL? {
        let staging = AppPaths.workRoot.appending(path: "trash-\(UUID().uuidString)")
        try AppPaths.ensureDirectory(staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        let copy = staging.appending(path: name)
        try copyData(from: file, to: copy)
        return try moveToTrash(copy)
    }
}
