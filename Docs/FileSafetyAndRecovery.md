# File Safety and Recovery

Diet Image's rule: a failed, cancelled or interrupted operation leaves either
the old valid file or the new valid file — never a partial one — and an
original is never permanently deleted as part of optimization.

## Before anything is written

1. The source is re-checked with `lstat` (must be a regular file), sniffed by
   content, inspected with ImageIO, and hashed (SHA-256).
2. The source is copied (APFS clone when possible) into a private working
   folder (`tmp/DietImage-Work/<pid>-<uuid>`); the copy's hash must match.
   Engines only ever see this copy.
3. Candidates are validated (see `OptimizationPipeline.md`). Only a candidate
   that passes, and is smaller than the source (unless the user asked for a
   format conversion), is committed.
4. Cancellation is checked between every stage and right before the commit.
   Once a commit starts it runs to completion (it takes milliseconds), so a
   commit is never abandoned halfway. If a commit completed just as the user
   pressed Stop, the queue shows the real result.

## Replace Safely

`AtomicFileCommitter.replace`:

1. Re-captures the original and refuses if identity, size or modification date
   changed since analysis ("The original changed while Diet Image was working").
2. Refuses locked files (Finder "Locked" / `uchg`) and files the user cannot write,
   with specific recovery instructions. Nothing is changed.
3. Creates a security-scoped bookmark of the original, then copies the original
   into the **recovery store** (`RecoveryStore.capture`, APFS clone when on the
   same volume) and verifies the stored copy's SHA-256 against the analysed
   hash. The record is written with status `pending`.
4. Commits:
   * **Normal files:** the candidate is staged in the system's item-replacement
     directory on the same volume and swapped into place with
     `FileManager.replaceItemAt` — a single atomic replacement.
   * **Sandbox file-only access:** if macOS refuses the swap because the app only
     has access to the file (not its folder), the file's contents are rewritten
     in place (`pwrite` + `F_FULLFSYNC`). The original is already in the recovery
     store, so this path is recoverable rather than atomic; see crash recovery.
     If the write stops part-way (full disk, I/O error), the original is put
     back from the recovery store at once. The stored copy is deleted only after
     the file is verified intact; otherwise it stays `pending` for the next launch.
   * **Hard links:** with the default "Update every hard link", a file with more
     than one link is rewritten in place so every link sees the optimized data.
     "Replace only this path" swaps atomically and reports that other links keep
     the old data.
5. Restores permissions, ownership (when the OS permits — group changes that
   need admin rights are reported as a note), extended attributes (Finder tags,
   labels; system-managed attributes such as `com.apple.provenance` and
   `com.apple.quarantine` are left to macOS), and creation/modification dates
   according to Settings ▸ Files & Recovery. Anything the file system refuses
   becomes a visible warning; nothing is silently claimed.
6. Re-reads the committed file: its SHA-256 must equal the validated candidate's,
   otherwise the original is restored immediately. The final size shown in the UI
   is read from disk.
7. Marks the recovery record `committed` with a fresh bookmark. With "Recovery
   store and a copy in the Trash", a copy of the original is additionally moved
   to the Trash via `FileManager.trashItem`.

## Save Beside and Export to Folder

* Names are planned by `OutputPathPlanner`: `photo.min.jpg` (suffix validated —
  it can never be empty or contain path separators), collisions resolved by
  numbering (`photo.min 2.jpg`), skipping, or replacing a previous Diet Image
  output. Only files carrying Diet Image's output marker attribute can be
  replaced, so an original is never overwritten by a collision. The marker names
  the batch and source, so images of one batch that map to the same name
  (`photo.png` and `photo.jpg` to WebP) keep separate outputs.
* Export mirrors the relative folder structure of the folder the user added.
  Relative paths are normalized and any `..` or absolute component is rejected
  (path traversal is impossible).
* Outputs are staged as hidden files in the destination folder and moved into
  place with `renamex_np(RENAME_EXCL)`, so an existing file is never clobbered
  by accident and no partial output is ever visible under the final name.
  Volumes without exclusive renames (ExFAT, FAT, some network shares) use an
  empty placeholder created with `O_EXCL` to claim the name first.

## Recovery store

* Location: the app container's `Application Support/DietImage/Recovery`
  (the command-line tool uses `~/Library/Application Support/DietImage/Recovery`).
* Browse it with **Image ▸ Recovery Store…**; revert individual items from the
  queue with **Image ▸ Revert to Original** or from the inspector.
* **Revert** restores the stored bytes through the same atomic path and then
  verifies the restored file's SHA-256 equals the recorded original hash
  (byte-for-byte restoration; unit-tested). If the file was edited after it was
  optimized, that newer version is moved to the Trash first.
* **Retention:** records older than the configured age (1–30 days, default 7)
  are removed first; then the oldest are removed until the store fits the size
  limit (512 MB–10 GB, default 2 GB). Records that are `pending` and records of
  batches that are still running are never removed. Retention runs after each
  batch finishes. Settings ▸ Files & Recovery shows usage and can remove all
  copies (again excluding the current batch).

## Crash and termination recovery

If Diet Image is terminated between capturing an original and confirming the
commit, the record stays `pending`. On the next launch
`InterruptedCommitRecovery` resolves each pending record's bookmark and:

* if the file still hashes to the original, the record is discarded;
* otherwise the original is restored byte-for-byte and the user is told.

This is covered by `FileSafetyTests.interruptedCommitIsRestoredOnNextLaunch`.
Stale working folders from dead processes are deleted at launch.

## Special locations

| Situation | Behavior |
|---|---|
| Read-only file | Replace refuses with "You don't have permission to change this file"; Save Beside/Export still work. |
| Locked file | Replace refuses with unlock instructions. |
| Read-only volume | Refused with a suggestion to Export elsewhere. |
| File disappears or changes mid-run | Refused before commit; nothing written. |
| Folder access missing (sandbox) | Permission-recovery sheet; affected items retried after access is granted. |
| External / network / cloud-backed volumes | Same code paths; APFS clones fall back to copies, and attributes the volume cannot store are reported as warnings. Only APFS was available for automated tests; other volumes use the identical fallback logic. |
| Packages | Not entered during folder scans unless enabled in Settings ▸ Advanced. |
| Symbolic links | Not followed by default; when followed, every directory is visited once by device/inode, so cycles terminate. |
