import AppKit
import Foundation
import DietImageKit
import Observation
import os
import SwiftUI

enum QueueRunState: Equatable {
    case idle
    case running
    case paused
}

/// Snapshot of what a batch was started with; items added later join it.
struct BatchContext: Equatable {
    let id: UUID
    let startedAt: Date
    let preset: OptimizationPreset
    let settings: OptimizationSettings
    let outputMode: OutputMode
}

struct ScanActivity: Identifiable, Equatable {
    let id = UUID()
    let rootName: String
    var foldersVisited = 0
    var filesFound = 0
    var skipped = 0
    var isWaitingForConfirmation = false
}

struct AddSummary: Equatable {
    /// Each add is distinct, so repeating the same counts still notifies.
    let id = UUID()
    var added = 0
    var duplicates = 0
    var unsupported = 0
    var unreadable = 0

    var message: String {
        var parts: [String] = []
        if added > 0 { parts.append("Added \(Formatting.count(added)) image\(added == 1 ? "" : "s")") }
        if duplicates > 0 { parts.append("\(Formatting.count(duplicates)) already in the queue") }
        if unsupported > 0 { parts.append("\(Formatting.count(unsupported)) not supported") }
        if unreadable > 0 { parts.append("\(Formatting.count(unreadable)) couldn't be opened") }
        return parts.isEmpty ? "Nothing to add" : parts.joined(separator: " · ")
    }

    /// Worth telling the user: something was skipped (successful adds are
    /// visible in the table already).
    var hasSkips: Bool { duplicates + unsupported + unreadable > 0 }
}

/// A macOS permission problem with a specific, narrow remedy.
struct PermissionIssue: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Save Beside needs to create files in the original's folder.
        case folderWriteAccess
        /// The file or folder could not be read (e.g. access expired).
        case readAccess
        /// The export folder bookmark is missing or stale.
        case exportFolder
    }

    let id = UUID()
    var kind: Kind
    var location: URL
    var itemIDs: [UUID]
}

struct LargeFolderPrompt: Identifiable, Equatable {
    let id = UUID()
    let folderName: String
    let count: Int
}

/// Queue-level facts the menus and toolbar need. Equatable so it is only
/// published when one of them actually changes.
struct QueueFlags: Equatable {
    var isRunning = false
    var canStart = false
    var hasWork = false
    var hasSucceeded = false
    var hasRetryable = false
    var isActive = false
    var isEmpty = true
}

struct LossyRepeatPrompt: Identifiable, Equatable {
    let id = UUID()
    let itemIDs: [UUID]
}

@MainActor
@Observable
final class QueueStore {
    private(set) var items: [QueueItem] = []
    private var byID: [UUID: QueueItem] = [:]
    private var identities: [FileIdentity: UUID] = [:]
    /// Totals shown in the UI. Published at most ~6× per second so a fast batch
    /// never re-renders the summary bar, sidebar and menus for every event.
    private(set) var summary = QueueLogic.Summary()
    /// Exact live totals used for all decisions (not observed by views).
    @ObservationIgnored private(set) var counts = QueueLogic.Summary()
    @ObservationIgnored private var publishPending = false
    /// Bumped when rows are added, removed or reordered.
    private(set) var structureRevision = 0
    /// Bumped with the throttled summary after any row changed state. Views that
    /// filter or sort by state refresh on this instead of observing every row.
    private(set) var stateRevision = 0
    @ObservationIgnored private var stateChangedSincePublish = false
    /// Index of the first row that may still be waiting, so scheduling the next
    /// job doesn't rescan the finished part of the queue (O(n²) per batch).
    @ObservationIgnored private var waitingCursor = 0
    /// Small derived flags for menus and the toolbar; assigned only when they change.
    private(set) var flags = QueueFlags()

    private(set) var runState: QueueRunState = .idle {
        didSet {
            updateFlags()
            updateProcessingActivity()
        }
    }
    /// Held while a batch runs. Without it, every burst of UI updates between
    /// idle moments makes the run loop re-acquire an App Nap assertion with a
    /// synchronous RunningBoard call; under system load those took seconds on
    /// the main thread (which also schedules jobs). It also keeps App Nap from
    /// throttling a batch while the window is in the background.
    @ObservationIgnored private var processingActivity: NSObjectProtocol?
    private(set) var batch: BatchContext?
    private(set) var elapsedBeforeCurrentRun: TimeInterval = 0
    private(set) var runStartedAt: Date?
    var scans: [ScanActivity] = []
    var lastAddSummary: AddSummary?
    var permissionIssue: PermissionIssue?
    var largeFolderPrompt: LargeFolderPrompt?
    var lossyRepeatPrompt: LossyRepeatPrompt?
    var needsExportFolder = false
    private(set) var resourcePolicy: ResourcePolicy

    let settingsStore: SettingsStore
    let coordinator: OptimizationCoordinator
    let resources: AdaptiveResourceController
    let memory: MemoryBudget
    /// Folders waiting for an answer; the first one is shown. Several folders can
    /// be scanned at once.
    private var largeFolderQuestions: [(prompt: LargeFolderPrompt, answer: CheckedContinuation<Bool, Never>)] = []
    private var isPumping = false
    private var needsAnotherPump = false
    private var nextOrder = 0
    private var scanTasks: [UUID: Task<Void, Never>] = [:]
    private var scanLimiter: AsyncLimiter
    private var scanLimit: Int
    private var exportScopeURL: URL?

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
        var conditions = ResourceConditions.current
        conditions.manualJobLimit = settingsStore.settings.manualJobLimit
        conditions.respectLowPowerMode = settingsStore.settings.respectLowPowerMode
        let resources = AdaptiveResourceController(conditions: conditions)
        self.resources = resources
        let memory = MemoryBudget(limit: resources.policy.memoryBudgetBytes)
        self.memory = memory
        self.resourcePolicy = resources.policy
        let pipeline = OptimizationPipeline(registry: .shared, committer: AtomicFileCommitter(recoveryStore: .shared),
                                            cache: .shared, memory: memory)
        self.coordinator = OptimizationCoordinator(pipeline: pipeline, resources: resources)
        self.scanLimit = max(1, settingsStore.settings.concurrentScans)
        self.scanLimiter = AsyncLimiter(limit: max(1, settingsStore.settings.concurrentScans))
        resources.observe { [weak self] policy in
            Task { @MainActor in self?.policyChanged(policy) }
        }
    }

    // MARK: Derived state

    var isEmpty: Bool { items.isEmpty && scans.isEmpty }
    /// O(1) checks for menu validation (never scan all items).
    var hasSucceededItems: Bool { flags.hasSucceeded }
    var hasRetryableItems: Bool { flags.hasRetryable }
    var hasWork: Bool { flags.hasWork }
    /// Live (unthrottled) state for logic and AppleScript.
    var liveSummary: QueueLogic.Summary { counts }
    private var liveHasWork: Bool { counts.waiting > 0 || counts.active > 0 }
    var isProcessing: Bool { runState == .running && hasWork }

    func item(_ id: UUID) -> QueueItem? { byID[id] }

    func elapsed(at date: Date) -> TimeInterval {
        elapsedBeforeCurrentRun + (runStartedAt.map { date.timeIntervalSince($0) } ?? 0)
    }

    /// Rows for the table. Call it outside a view body (see QueueTableView): it
    /// reads every row's state, which would otherwise make the body observe all rows.
    func visibleItems(filter: QueueFilter, search: String, sort: QueueSortKey, ascending: Bool) -> [QueueItem] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        var result = items
        if filter != .all || !needle.isEmpty {
            result = result.filter { item in
                guard filter.matches(item.kind) else { return false }
                guard !needle.isEmpty else { return true }
                return item.fileName.localizedCaseInsensitiveContains(needle)
                    || (item.format?.displayName.localizedCaseInsensitiveContains(needle) ?? false)
                    || item.kind.title.localizedCaseInsensitiveContains(needle)
            }
        }
        guard sort != .queueOrder || !ascending else { return result }
        return QueueLogic.sort(result.map(\.snapshot), by: sort, ascending: ascending).compactMap { byID[$0.id] }
    }

    func count(for filter: QueueFilter) -> Int {
        switch filter {
        case .all: summary.total
        case .processing: summary.waiting + summary.active
        case .completed: summary.completed + summary.alreadyOptimal
        case .warnings: summary.warnings + summary.skipped
        case .failed: summary.failed + summary.cancelled
        }
    }

    // MARK: Adding

    /// Adds files and folders. Folders are scanned in the background with
    /// backpressure; files are inserted in small chunks so the main thread
    /// stays responsive even for thousands of items.
    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if settingsStore.settings.queueBehavior == .clearFinishedOnAdd && !hasWork { clearFinished() }
        var files: [URL] = []
        var folders: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                folders.append(url)
            } else {
                files.append(url)
            }
        }
        // Open Recent only shows the latest few; noting thousands of dropped files is wasted work.
        for url in urls.suffix(10) { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        if !files.isEmpty {
            Task { await insertFiles(files) }
        }
        for folder in folders { startScan(folder) }
    }

    private func insertFiles(_ urls: [URL]) async {
        let started = ContinuousClock.now
        defer {
            let elapsed = started.duration(to: .now)
            PerformanceDiagnostics.record("insert_files_ms[\(urls.count)]",
                                          Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        var summary = AddSummary()
        // File system work (stat, content sniffing) runs off the main actor in
        // chunks; only deduplication and row creation happen here.
        for start in stride(from: 0, to: urls.count, by: 250) {
            let chunk = Array(urls[start..<min(start + 250, urls.count)])
            let inspected = await Task.detached(priority: .userInitiated) { chunk.map(Self.inspectFile) }.value
            var batch: [QueueItem] = []
            for file in inspected {
                switch file {
                case .unreadable: summary.unreadable += 1
                case .unsupported: summary.unsupported += 1
                case .image(let url, let identity, let size):
                    if identities[identity] != nil {
                        summary.duplicates += 1
                        continue
                    }
                    let item = QueueItem(url: url, identity: identity, size: size, relativeDirectory: "", rootURL: nil,
                                         order: nextOrder)
                    nextOrder += 1
                    identities[identity] = item.id
                    batch.append(item)
                    summary.added += 1
                }
            }
            append(batch)
        }
        lastAddSummary = summary
        if summary.added > 0 { autoStartIfNeeded() }
    }

    private enum InspectedFile: Sendable {
        case image(URL, FileIdentity, Int64)
        case unreadable
        case unsupported
    }

    nonisolated private static func inspectFile(_ url: URL) -> InspectedFile {
        guard let identity = FileSnapshot.identity(of: url) else { return .unreadable }
        if !ImageFormat.scanExtensions.contains(url.pathExtension.lowercased()) {
            // Unknown extension: accept only if the content sniffs as an image.
            if case .unsupported = FormatSniffer.sniff(url: url) { return .unsupported }
        }
        return .image(url, identity, (try? FileSnapshot.size(of: url)) ?? 0)
    }

    private static let insertChunk = 100

    private func append(_ newItems: [QueueItem]) {
        guard !newItems.isEmpty else { return }
        items.append(contentsOf: newItems)
        for item in newItems {
            byID[item.id] = item
            if let batch, runState != .idle { item.batchID = batch.id }
            count(item, sign: 1)
        }
        structureRevision &+= 1
        publishSummarySoon()
    }

    private func startScan(_ folder: URL) {
        let activity = ScanActivity(rootName: folder.lastPathComponent)
        scans.append(activity)
        let options = settingsStore.settings.scanOptions
        let wanted = max(1, settingsStore.settings.concurrentScans)
        if wanted != scanLimit {
            // New scans use the new limit; scans already running keep theirs.
            scanLimit = wanted
            scanLimiter = AsyncLimiter(limit: wanted)
        }
        let limiter = scanLimiter
        let task = Task { [weak self] in
            await limiter.run { [weak self] in
                await self?.runScan(folder: folder, activityID: activity.id, options: options)
            }
        }
        scanTasks[activity.id] = task
    }

    private func runScan(folder: URL, activityID: UUID, options: ScanOptions) async {
        // Separates launch/idle stalls from those caused by the scan itself.
        PerformanceDiagnostics.flushStalls(label: "before-scan")
        let started = ContinuousClock.now
        defer {
            let elapsed = started.duration(to: .now)
            PerformanceDiagnostics.record("scan_and_insert_ms", Double(elapsed.components.seconds) * 1000
                + Double(elapsed.components.attoseconds) / 1e15)
            PerformanceDiagnostics.record("queue_items", Double(items.count))
            PerformanceDiagnostics.flushStalls(label: "scan")
        }
        var summary = AddSummary()
        var confirmedLarge = false
        let scan = FolderScan(root: folder, options: options)
        do {
            scanLoop: for try await event in scan {
                switch event {
                case .progress(let progress):
                    updateScan(activityID, progress: progress)
                case .files(let files, let progress):
                    updateScan(activityID, progress: progress)
                    if !confirmedLarge && progress.filesFound >= options.largeFolderThreshold {
                        guard await confirmLargeFolder(name: folder.lastPathComponent, count: progress.filesFound,
                                                       activityID: activityID) else {
                            break scanLoop
                        }
                        confirmedLarge = true
                    }
                    var newItems: [QueueItem] = []
                    newItems.reserveCapacity(files.count)
                    for file in files {
                        if identities[file.identity] != nil {
                            summary.duplicates += 1
                            continue
                        }
                        let item = QueueItem(url: file.url, identity: file.identity, size: file.size,
                                             relativeDirectory: file.relativeDirectory, rootURL: file.rootURL,
                                             order: nextOrder)
                        nextOrder += 1
                        identities[file.identity] = item.id
                        newItems.append(item)
                    }
                    summary.added += newItems.count
                    // Hand rows to the table in small chunks with a short pause between
                    // them, so each render pass diffs at most `insertChunk` new rows
                    // instead of one scan batch of up to several hundred.
                    for start in stride(from: 0, to: newItems.count, by: Self.insertChunk) {
                        append(Array(newItems[start..<min(start + Self.insertChunk, newItems.count)]))
                        if start == 0 { autoStartIfNeeded() }
                        try? await Task.sleep(for: .milliseconds(8))
                    }
                }
                if Task.isCancelled { break scanLoop }
            }
        } catch {
            summary.unreadable += 1
        }
        scans.removeAll { $0.id == activityID }
        scanTasks[activityID] = nil
        lastAddSummary = summary
    }

    private func updateScan(_ id: UUID, progress: ScanProgress) {
        guard let index = scans.firstIndex(where: { $0.id == id }) else { return }
        scans[index].foldersVisited = progress.foldersVisited
        scans[index].filesFound = progress.filesFound
        scans[index].skipped = progress.skippedSymlinks + progress.skippedDepth + progress.skippedUnreadable
    }

    private func confirmLargeFolder(name: String, count: Int, activityID: UUID) async -> Bool {
        if let index = scans.firstIndex(where: { $0.id == activityID }) { scans[index].isWaitingForConfirmation = true }
        let prompt = LargeFolderPrompt(folderName: name, count: count)
        let answer = await withCheckedContinuation { continuation in
            largeFolderQuestions.append((prompt, continuation))
            if largeFolderQuestions.count == 1 { largeFolderPrompt = prompt }
        }
        if let index = scans.firstIndex(where: { $0.id == activityID }) { scans[index].isWaitingForConfirmation = false }
        return answer
    }

    func answerLargeFolderPrompt(continueScanning: Bool) {
        // The alert also calls this when it closes, after the button's own call.
        guard largeFolderPrompt != nil, !largeFolderQuestions.isEmpty else { return }
        largeFolderPrompt = nil
        largeFolderQuestions.removeFirst().answer.resume(returning: continueScanning)
        guard !largeFolderQuestions.isEmpty else { return }
        Task {
            // Let the first alert close before the next one appears.
            try? await Task.sleep(for: .milliseconds(400))
            if largeFolderPrompt == nil { largeFolderPrompt = largeFolderQuestions.first?.prompt }
        }
    }

    func cancelScans() {
        scanTasks.values.forEach { $0.cancel() }
        largeFolderPrompt = nil
        largeFolderQuestions.forEach { $0.answer.resume(returning: false) }
        largeFolderQuestions.removeAll()
    }

    // MARK: Running

    private func autoStartIfNeeded() {
        if runState == .running {
            pump()
        } else if settingsStore.settings.startAutomatically && runState == .idle {
            start()
        }
    }

    func start() {
        guard liveHasWork else {
            runState = .idle
            return
        }
        if settingsStore.settings.outputMode == .exportToFolder && !prepareExportFolder() {
            needsExportFolder = true
            return
        }
        if batch == nil || runState == .idle && counts.active == 0 {
            let preset = settingsStore.selectedPreset
            batch = BatchContext(id: UUID(), startedAt: Date(), preset: preset,
                                 settings: settingsStore.resolvedSettings(for: preset),
                                 outputMode: settingsStore.settings.outputMode)
            elapsedBeforeCurrentRun = 0
        }
        let batchID = batch?.id
        for item in items where item.kind == .waiting { item.batchID = batchID }
        runState = .running
        runStartedAt = Date()
        updateDockTile()
        pump()
    }

    func pause() {
        guard runState == .running else { return }
        runState = .paused
        if let started = runStartedAt { elapsedBeforeCurrentRun += Date().timeIntervalSince(started) }
        runStartedAt = nil
    }

    func togglePause() {
        switch runState {
        case .running: pause()
        case .paused, .idle: start()
        }
    }

    /// Stops everything: running jobs are cancelled (child processes are
    /// terminated asynchronously) and waiting items become cancelled.
    func stopAll() {
        let active = items.filter { $0.state.isProcessing || $0.kind == .waiting }
        for item in active { setState(item, .cancelled) }
        Task { await coordinator.cancelAll() }
        finishRunIfDone(force: true)
    }

    func stop(_ ids: Set<UUID>) {
        for id in ids {
            guard let item = byID[id] else { continue }
            if item.state.isProcessing {
                setState(item, .cancelled)
                Task { await coordinator.cancel(id) }
            } else if item.kind == .waiting {
                setState(item, .cancelled)
            }
        }
        finishRunIfDone()
    }

    private func pump() {
        guard runState == .running else { return }
        if isPumping {
            needsAnotherPump = true
            return
        }
        isPumping = true
        Task {
            repeat {
                needsAnotherPump = false
                while runState == .running, await coordinator.availableSlots() > 0,
                      let item = nextWaitingItem(), let batch {
                    let job = makeJob(for: item, batch: batch)
                    setState(item, .processing(.analyzing))
                    let launched = await coordinator.launch(job, events: eventHandler(for: item.id),
                                                            completion: completionHandler(for: item.id))
                    if !launched {
                        if item.state.isProcessing { setState(item, .waiting) }
                        break
                    }
                }
            } while needsAnotherPump && runState == .running
            isPumping = false
            finishRunIfDone()
        }
    }

    private func eventHandler(for id: UUID) -> @Sendable (JobEvent) -> Void {
        { [weak self] event in Task { @MainActor in self?.apply(event, to: id) } }
    }

    private func completionHandler(for id: UUID) -> @Sendable (JobOutcome) -> Void {
        { [weak self] outcome in Task { @MainActor in self?.finish(id, outcome: outcome) } }
    }

    private func nextWaitingItem() -> QueueItem? {
        while waitingCursor < items.count {
            let item = items[waitingCursor]
            if item.kind == .waiting { return item }
            waitingCursor += 1
        }
        return nil
    }

    private func makeJob(for item: QueueItem, batch: BatchContext) -> OptimizationJob {
        let settings = settingsStore.settings
        let plan = OutputPlan(mode: batch.outputMode, suffix: settings.suffix, collision: settings.collision,
                              exportRoot: exportScopeURL, relativeDirectory: item.relativeDirectory,
                              preservation: settings.preservation, recovery: settings.recoveryLocation)
        return OptimizationJob(itemID: item.id, sourceURL: item.url, batchID: batch.id, settings: batch.settings,
                               output: plan, previouslyLossy: item.lossyAppliedInBatch)
    }

    private func apply(_ event: JobEvent, to id: UUID) {
        guard let item = byID[id], item.state.isProcessing else { return }
        switch event {
        case .stage(let stage):
            if item.state != .processing(stage) { setState(item, .processing(stage)) }
        case .analyzed(let analysis):
            item.analysis = analysis
        }
    }

    private func finish(_ id: UUID, outcome: JobOutcome) {
        defer {
            pump()
            finishRunIfDone()
        }
        guard let item = byID[id] else { return }
        switch outcome {
        case .cancelled:
            if item.state.isProcessing { setState(item, .cancelled) }
            return
        case .optimized(let result), .alreadyOptimal(let result):
            // A commit is real even if the user pressed Stop at the last moment.
            item.analysis = result.analysis
            if result.committed, result.wasLossy { item.lossyAppliedInBatch = true }
            if result.committed { item.revision += 1 }
        case .skipped(_, let analysis), .failed(_, let analysis):
            if let analysis { item.analysis = analysis }
            if item.kind == .cancelled { return }
        }
        setState(item, outcome.itemState)
        if case .failed(let failure, _) = outcome { handlePermissionFailure(failure, item: item) }
        if settingsStore.settings.detailedEngineLogs { logEngineReport(item: item, outcome: outcome) }
    }

    private func setState(_ item: QueueItem, _ state: ItemState) {
        count(item, sign: -1)
        item.state = state
        count(item, sign: 1)
        // A row became schedulable again: let the cursor find it.
        if case .waiting = state { waitingCursor = 0 }
        stateChangedSincePublish = true
        publishSummarySoon()
    }

    private func count(_ item: QueueItem, sign: Int) {
        counts.apply(state: item.kind, originalSize: item.summaryOriginalSize, resultSize: item.resultSize, sign: sign)
    }

    private func updateProcessingActivity() {
        if runState == .running {
            guard processingActivity == nil else { return }
            processingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "Optimizing images")
        } else if let activity = processingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            processingActivity = nil
        }
    }

    private func updateFlags() {
        let summary = self.summary
        let next = QueueFlags(isRunning: runState == .running,
                              canStart: runState == .running || summary.waiting > 0,
                              hasWork: summary.waiting > 0 || summary.active > 0,
                              hasSucceeded: summary.completed + summary.alreadyOptimal + summary.warnings > 0,
                              hasRetryable: summary.failed + summary.cancelled + summary.skipped > 0,
                              isActive: summary.active > 0,
                              isEmpty: summary.total == 0)
        if next != flags { flags = next }
    }

    private func finishRunIfDone(force: Bool = false) {
        guard runState != .idle else { return }
        guard force || (counts.waiting == 0 && counts.active == 0) else { return }
        if runState == .running || runState == .paused, counts.active > 0 && !force { return }
        publishSummaryNow()
        if let started = runStartedAt { elapsedBeforeCurrentRun += Date().timeIntervalSince(started) }
        runStartedAt = nil
        runState = .idle
        if let batch {
            PerformanceDiagnostics.record("batch_seconds", Date().timeIntervalSince(batch.startedAt))
            PerformanceDiagnostics.record("batch_items", Double(counts.total))
            PerformanceDiagnostics.record("batch_original_bytes", Double(counts.originalBytes))
            PerformanceDiagnostics.record("batch_saved_bytes", Double(counts.savedBytes))
            PerformanceDiagnostics.flushStalls(label: "batch")
        }
        batch = nil
        attractAttentionIfNeeded()
        announceCompletion()
        updateDockTile()
        let protected = Set(items.compactMap { $0.state.isProcessing ? $0.batchID : nil })
        let retention = settingsStore.settings.retention
        Task.detached(priority: .background) {
            await RecoveryStore.shared.applyRetention(retention, protectedBatches: protected)
        }
    }

    private func publishSummarySoon() {
        guard !publishPending else { return }
        publishPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            self?.publishSummaryNow()
        }
    }

    private func publishSummaryNow() {
        publishPending = false
        if summary != counts { summary = counts }
        if stateChangedSincePublish {
            stateChangedSincePublish = false
            stateRevision &+= 1
        }
        updateFlags()
        updateDockTile()
    }

    private func policyChanged(_ policy: ResourcePolicy) {
        resourcePolicy = policy
        Task { await memory.setLimit(policy.memoryBudgetBytes) }
        pump()
    }

    func applyResourceSettings() {
        let settings = settingsStore.settings
        resources.update { conditions in
            conditions.manualJobLimit = settings.manualJobLimit
            conditions.respectLowPowerMode = settings.respectLowPowerMode
        }
    }

    func setForeground(_ foreground: Bool) {
        resources.update { $0.isInForeground = foreground }
    }

    /// Settings ▸ Advanced ▸ Detailed engine logs: one line per candidate in the
    /// unified log (category "engines"). File names are redacted unless the
    /// user turned redaction off.
    private func logEngineReport(item: QueueItem, outcome: JobOutcome) {
        let redact = settingsStore.settings.redactPathsInLogs
        let name = redact ? "•••." + item.url.pathExtension : item.fileName
        switch outcome {
        case .optimized(let result), .alreadyOptimal(let result):
            for candidate in result.candidates {
                let size = candidate.byteCount.map(String.init) ?? "-"
                let detail = candidate.detail.map { redact ? Redaction.redact($0) : $0 } ?? ""
                Log.engines.notice("\(name, privacy: .public) \(candidate.engine.rawValue, privacy: .public) [\(candidate.label, privacy: .public)] bytes=\(size, privacy: .public) \(candidate.verdictDescription, privacy: .public) \(String(format: "%.3fs", candidate.duration), privacy: .public) \(detail, privacy: .public)")
            }
        case .failed(let failure, _):
            Log.engines.notice("\(name, privacy: .public) failed: \(redact ? Redaction.redact(failure.message) : failure.message, privacy: .public)")
        case .skipped(let reason, _):
            Log.engines.notice("\(name, privacy: .public) skipped: \(reason.message, privacy: .public)")
        case .cancelled:
            Log.engines.notice("\(name, privacy: .public) cancelled")
        }
    }

    // MARK: Retry / again

    func retry(_ ids: Set<UUID>) {
        requeue(items.filter { ids.contains($0.id) && $0.state.canRetry })
    }

    func retryAllFailed() {
        requeue(items.filter { $0.state.canRetry })
    }

    func optimizeAgain(_ ids: Set<UUID>) {
        let targets = items.filter { ids.contains($0.id) && $0.state.isTerminal }
        guard !targets.isEmpty else { return }
        if settingsStore.isLossySelected && settingsStore.settings.warnBeforeRepeatedLossy,
           targets.contains(where: \.lossyAppliedInBatch) {
            lossyRepeatPrompt = LossyRepeatPrompt(itemIDs: targets.map(\.id))
            return
        }
        requeue(targets)
    }

    func optimizeSuccessfulAgain() {
        optimizeAgain(Set(items.filter { $0.state.succeeded }.map(\.id)))
    }

    func confirmLossyRepeat(_ prompt: LossyRepeatPrompt, proceed: Bool) {
        lossyRepeatPrompt = nil
        guard proceed else { return }
        let ids = Set(prompt.itemIDs)
        requeue(items.filter { ids.contains($0.id) })
    }

    private func requeue(_ targets: [QueueItem]) {
        guard !targets.isEmpty else { return }
        for item in targets {
            if let size = try? FileSnapshot.size(of: item.url) { item.originalSize = size }
            setState(item, .waiting)
            if runState != .idle { item.batchID = batch?.id }
        }
        if runState == .running { pump() } else { start() }
    }

    // MARK: Removal and ordering

    /// Removes rows (never files). Running items are cancelled first.
    func remove(_ ids: Set<UUID>) {
        stop(Set(ids.filter { byID[$0]?.state.isProcessing == true }))
        let removing = items.filter { ids.contains($0.id) }
        for item in removing {
            count(item, sign: -1)
            byID[item.id] = nil
            identities[item.identity] = nil
        }
        items.removeAll { ids.contains($0.id) }
        structureRevision &+= 1
        waitingCursor = 0
        publishSummaryNow()
        finishRunIfDone()
    }

    func removeFinished(in ids: Set<UUID>) {
        remove(Set(items.filter { ids.contains($0.id) && $0.state.succeeded }.map(\.id)))
    }

    /// Removes rows that finished successfully; returns their IDs.
    @discardableResult
    func clearFinished() -> Set<UUID> {
        let ids = Set(items.filter { $0.state.succeeded }.map(\.id))
        remove(ids)
        return ids
    }

    func clearAll() {
        remove(Set(items.map(\.id)))
    }

    enum MoveDirection { case top, up, down, bottom }

    /// Reorders waiting items (queue order drives processing order).
    func move(_ ids: Set<UUID>, _ direction: MoveDirection) {
        let moving = items.filter { ids.contains($0.id) }
        guard !moving.isEmpty else { return }
        var remaining = items.filter { !ids.contains($0.id) }
        let firstIndex = items.firstIndex { ids.contains($0.id) } ?? 0
        let lastIndex = items.lastIndex { ids.contains($0.id) } ?? 0
        let insertAt: Int
        switch direction {
        case .top: insertAt = 0
        case .bottom: insertAt = remaining.count
        case .up: insertAt = max(0, firstIndex - 1)
        case .down: insertAt = min(remaining.count, lastIndex - moving.count + 2)
        }
        remaining.insert(contentsOf: moving, at: min(insertAt, remaining.count))
        items = remaining
        renumber()
    }

    func move(_ ids: [UUID], before target: UUID?) {
        let idSet = Set(ids)
        let moving = items.filter { idSet.contains($0.id) }
        var remaining = items.filter { !idSet.contains($0.id) }
        let index = target.flatMap { id in remaining.firstIndex { $0.id == id } } ?? remaining.count
        remaining.insert(contentsOf: moving, at: index)
        items = remaining
        renumber()
    }

    private func renumber() {
        for (index, item) in items.enumerated() where item.order != index { item.order = index }
        nextOrder = items.count
        structureRevision &+= 1
        waitingCursor = 0
    }

    // MARK: Output folder and permissions

    private func prepareExportFolder() -> Bool {
        if let exportScopeURL { return FileManager.default.fileExists(atPath: exportScopeURL.path) }
        guard let bookmark = settingsStore.settings.exportFolderBookmark else { return false }
        switch Bookmarks.resolve(bookmark) {
        case .resolved(let url, let stale):
            _ = url.startAccessingSecurityScopedResource()
            exportScopeURL = url
            if stale, let fresh = try? Bookmarks.make(for: url) { settingsStore.settings.exportFolderBookmark = fresh }
            return true
        case .unavailable:
            return false
        }
    }

    func setExportFolder(_ url: URL) {
        exportScopeURL?.stopAccessingSecurityScopedResource()
        exportScopeURL = nil
        settingsStore.settings.exportFolderBookmark = try? Bookmarks.make(for: url)
        settingsStore.settings.exportFolderPath = url.path(percentEncoded: false)
        _ = prepareExportFolder()
        if exportScopeURL == nil { exportScopeURL = url }
        needsExportFolder = false
    }

    private func handlePermissionFailure(_ failure: ItemFailure, item: QueueItem) {
        guard failure.kind == .accessDenied else { return }
        let folder = item.url.deletingLastPathComponent()
        let kind: PermissionIssue.Kind
        switch batch?.outputMode ?? settingsStore.settings.outputMode {
        case .saveBeside: kind = .folderWriteAccess
        case .exportToFolder: kind = .exportFolder
        case .replaceSafely: kind = .readAccess
        }
        if var issue = permissionIssue, issue.location == folder, issue.kind == kind {
            issue.itemIDs.append(item.id)
            permissionIssue = issue
        } else if permissionIssue == nil {
            permissionIssue = PermissionIssue(kind: kind, location: kind == .readAccess ? item.url : folder,
                                              itemIDs: [item.id])
        }
    }

    /// Called after the user re-selected a folder or file in the recovery sheet.
    func resolvePermission(_ issue: PermissionIssue, grantedURL: URL) {
        permissionIssue = nil
        _ = grantedURL.startAccessingSecurityScopedResource()
        if issue.kind == .exportFolder { setExportFolder(grantedURL) }
        retry(Set(issue.itemIDs))
    }

    // MARK: Revert

    func revert(_ ids: Set<UUID>) async -> [String] {
        var errors: [String] = []
        for id in ids {
            guard let item = byID[id], let result = item.result, let recordID = result.recoveryRecordID,
                  let record = await RecoveryStore.shared.record(recordID) else { continue }
            do {
                try await AtomicFileCommitter(recoveryStore: .shared).revert(record: record, destination: item.url)
                if let size = try? FileSnapshot.size(of: item.url) { item.originalSize = size }
                item.lossyAppliedInBatch = false
                item.revision += 1
                setState(item, .skipped(.reverted))
            } catch let failure as ItemFailure {
                errors.append("\(item.fileName): \(failure.message)")
            } catch {
                errors.append("\(item.fileName): \(error.localizedDescription)")
            }
        }
        return errors
    }

    func canRevert(_ ids: Set<UUID>) -> Bool {
        ids.contains { byID[$0]?.result?.recoveryRecordID != nil && byID[$0]?.result?.committed == true }
    }

    // MARK: History, Dock

    /// Live status for VoiceOver users (no color, no visual-only cue).
    private func announceCompletion() {
        let message = "Finished \(counts.finished) of \(counts.total) images. Saved \(Formatting.bytes(counts.savedBytes))"
            + (counts.failed > 0 ? ". \(counts.failed) failed." : ".")
        AccessibilityNotification.Announcement(message).post()
    }

    private func attractAttentionIfNeeded() {
        guard settingsStore.settings.dockAttention == .badgeAndBounce, !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// Setting the badge is a synchronous call to the Dock, so it is only set
    /// when the text changes.
    func updateDockTile() {
        let remaining = counts.waiting + counts.active
        let showBadge = settingsStore.settings.dockAttention != .none && remaining > 0 && runState == .running
        let label = showBadge ? Formatting.count(remaining) : nil
        guard label != dockBadge else { return }
        dockBadge = label
        NSApp.dockTile.badgeLabel = label
    }
    @ObservationIgnored private var dockBadge: String?

    // MARK: Snapshots for reports and intents

    func snapshots(for ids: Set<UUID>? = nil) -> [QueueRowSnapshot] {
        items.filter { ids == nil || ids!.contains($0.id) }.map(\.snapshot)
    }
}

/// Limits concurrent directory scans (Advanced ▸ Concurrent directory scans).
actor AsyncLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func run(_ body: @Sendable () async -> Void) async {
        if running >= limit {
            await withCheckedContinuation { waiters.append($0) }
        }
        running += 1
        await body()
        running -= 1
        if !waiters.isEmpty { waiters.removeFirst().resume() }
    }
}
