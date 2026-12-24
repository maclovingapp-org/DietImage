import AppKit
import DietImageKit
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    private var serviceProvider: ServiceProvider?

    override init() {
        UITestSupport.forgetWindowFrames()
        model = AppModel()
        super.init()
        ScriptingSupport.model = model
    }
    private let launchStart = ContinuousClock.now

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Files may arrive through Apple Events before the window exists.
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": true])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        QAOverrides.applyAppearance()
        #endif
        serviceProvider = ServiceProvider(model: model)
        NSApp.servicesProvider = serviceProvider
        NSUpdateDynamicServices()
        // Housekeeping off the main thread: leftover work folders can be large,
        // and the history folder is from builds that kept a batch history.
        Task.detached(priority: .utility) {
            AppPaths.cleanStaleWorkDirectories()
            try? FileManager.default.removeItem(at: AppPaths.history)
        }
        Task { await model.refreshEngineStatuses() }
        Task { await recoverInterruptedCommits() }
        UITestSupport.addFixturesIfRequested(to: model.queue)
        UITestSupport.resizeMainWindowIfRequested()
        UITestSupport.inspectFirstItemIfRequested(model: model)
        let elapsed = launchStart.duration(to: .now)
        Log.performance.info("Launch to didFinishLaunching: \(elapsed.description, privacy: .public)")
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.queue.add(urls)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        model.settings.saveNow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { model.openWindow(WindowID.main) }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.queue.setForeground(true) }
    func applicationDidResignActive(_ notification: Notification) { model.queue.setForeground(false) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.queue.liveSummary.active > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Diet Image is still optimizing \(model.queue.liveSummary.active) image(s)."
        alert.informativeText = "Quitting stops them. Files that were already written stay optimized; "
            + "everything else is left exactly as it was."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        model.queue.stopAll()
        Task {
            await model.queue.coordinator.cancelAll()
            // Give in-flight commits a moment to finish atomically.
            for _ in 0..<50 {
                if await model.queue.coordinator.unfinishedCount == 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            await model.folders.endAllAccess()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Crash recovery

    /// A record still marked `pending` means Diet Image was terminated between
    /// saving the original and confirming the commit. If the destination no
    /// longer matches the original, the original is restored byte-for-byte.
    private func recoverInterruptedCommits() async {
        let report = await InterruptedCommitRecovery.run(store: .shared)
        if report.restored > 0 {
            model.ui.alert = AppAlert(title: "Restored \(report.restored) original\(report.restored == 1 ? "" : "s")",
                                      message: "Diet Image was interrupted while replacing files. The affected originals were restored exactly as they were.")
        }
    }

    // MARK: AppleScript

    func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
        ["queueStatus", "totalCount", "finishedCount", "savedBytes", "isOptimizing"].contains(key)
    }

    @objc var queueStatus: String { ScriptingSupport.statusText(model.queue) }
    @objc var totalCount: Int { model.queue.liveSummary.total }
    @objc var finishedCount: Int { model.queue.liveSummary.finished }
    @objc var savedBytes: Int { Int(model.queue.liveSummary.savedBytes) }
    @objc var isOptimizing: Bool { model.queue.isProcessing }
}
