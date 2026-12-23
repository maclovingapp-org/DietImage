import AppKit
import DietImageKit
import MaclovingOnboarding
import SwiftUI

/// Menu bar commands. Every item validates against the current selection and
/// queue state, and all have keyboard shortcuts where macOS conventions allow.
struct DietImageCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var queue: QueueStore { model.queue }
    private var selection: Set<UUID> { model.ui.selection }
    /// Validation reads small derived values (queue flags, selection status), never
    /// item collections, so the menu bar isn't rebuilt for every item event.
    private var flags: QueueFlags { model.queue.flags }
    private var allows: SelectionStatus { model.selectionStatus }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Images…") { model.presentOpenPanel(folders: false) }
                .keyboardShortcut("o")
            Button("Add Folder…") { model.presentOpenPanel(folders: true) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            RecentItemsMenu(model: model)
            Divider()
            Button("Export Report…") { model.exportReport() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(flags.isEmpty)
        }

        // The search field is plain text in the top bar, so ⌘F is wired up here.
        CommandGroup(after: .textEditing) {
            Button("Find") { model.ui.searchFocusRequests += 1 }
                .keyboardShortcut("f")
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy File Path") { model.copyPaths() }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(selection.isEmpty)
            Button("Copy Optimized Image") { model.copyOptimizedImage() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(selection.count != 1)
            Button("Copy as Data URL") { model.copyDataURL() }
                .disabled(selection.count != 1)
        }

        // Replacing this group removes Hide Sidebar: the sidebar is always visible.
        CommandGroup(replacing: .sidebar) {
            Button(model.ui.showInspector ? "Hide Inspector" : "Show Inspector") { model.ui.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Divider()
            ForEach(QueueFilter.allCases) { filter in
                Button(filter.title) { model.ui.sidebarSelection = .filter(filter) }
                    .keyboardShortcut(KeyEquivalent(Character(String(QueueFilter.allCases.firstIndex(of: filter)! + 1))),
                                      modifiers: .command)
            }
        }

        CommandMenu("Queue") {
            Button(flags.isRunning ? "Pause" : "Start Optimizing") { queue.togglePause() }
                .keyboardShortcut("r")
                .disabled(!flags.canStart)
            Button("Stop All") { queue.stopAll() }
                .keyboardShortcut(".")
                .disabled(!flags.hasWork)
            Button("Stop Selected") { queue.stop(selection) }
                .disabled(!allows.stop)
            Divider()
            Button("Retry") { queue.retry(selection) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!allows.retry)
            Button("Retry All Failed") { queue.retryAllFailed() }
                .disabled(!flags.hasRetryable)
            Button("Optimize Again") { queue.optimizeAgain(selection) }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!allows.optimizeAgain)
            Button("Optimize Successful Items Again") { queue.optimizeSuccessfulAgain() }
                .disabled(!flags.hasSucceeded)
            Divider()
            Menu("Move") {
                Button("To Top") { queue.move(selection, .top) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option, .shift])
                Button("Up") { queue.move(selection, .up) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Down") { queue.move(selection, .down) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("To Bottom") { queue.move(selection, .bottom) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option, .shift])
            }
            .disabled(selection.isEmpty)
            Divider()
            Button("Remove from Queue") { removeSelection() }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(selection.isEmpty)
            Button("Remove Finished Selected") { queue.removeFinished(in: selection) }
                .keyboardShortcut(.delete, modifiers: [.command, .option])
                .disabled(!allows.removeFinished)
            Button("Clear Finished") { model.ui.selection.subtract(queue.clearFinished()) }
                .keyboardShortcut("k", modifiers: [.command, .option])
                .disabled(!flags.hasSucceeded)
            Button("Clear Queue") { queue.clearAll() }
                .keyboardShortcut("k", modifiers: [.command, .option, .shift])
                .disabled(flags.isEmpty)
            Divider()
            Picker("Preset", selection: Binding(get: { model.settings.settings.selectedPresetID },
                                                set: { model.settings.settings.selectedPresetID = $0 })) {
                ForEach(Array(model.settings.allPresets.enumerated()), id: \.element.id) { index, preset in
                    if index < 9 {
                        Text(preset.name).tag(preset.id)
                            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .control])
                    } else {
                        Text(preset.name).tag(preset.id)
                    }
                }
            }
            Picker("Originals", selection: Binding(get: { model.settings.settings.outputMode },
                                                   set: { model.settings.settings.outputMode = $0 })) {
                ForEach(OutputMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .disabled(flags.isActive)
            Menu("Metadata") {
                metadataToggle("Standard", .standard)
                metadataToggle("Privacy (No Location or Camera)", .privacy)
                metadataToggle("Keep All Metadata", .keepAll)
                Divider()
                Text("Applies to the next batch you start")
            }
        }

        CommandMenu("Image") {
            Button("Reveal in Finder") { model.reveal() }
                .keyboardShortcut("r", modifiers: [.command, .control])
                .disabled(selection.isEmpty)
            Button("Quick Look") { model.quickLook() }
                .keyboardShortcut("y")
                .disabled(selection.isEmpty)
            Divider()
            Button("Revert to Original") { model.revertSelected() }
                .disabled(!allows.revert)
            Button("Recovery Store…") { openWindow(id: WindowID.recovery) }
        }

        CommandGroup(replacing: .help) {
            Button("Diet Image Help") { openWindow(id: WindowID.help) }
                .keyboardShortcut("?", modifiers: [.command])
            // Help ▸ Welcome to Diet Image reopens the onboarding.
            Button(MaclovingOnboarding.welcomeTitle) { DietImageOnboarding.show(model: model) }
            Divider()
            Button("Acknowledgements") { openWindow(id: WindowID.acknowledgements) }
        }
    }

    /// A checkmarked menu item, so the menu shows which policy is active.
    private func metadataToggle(_ title: String, _ policy: MetadataPolicy) -> some View {
        Toggle(title, isOn: Binding(get: { model.settings.settings.metadata == policy },
                                    set: { if $0 { model.settings.settings.metadata = policy } }))
    }

    private func removeSelection() {
        let ids = selection
        model.ui.selection = []
        queue.remove(ids)
    }
}

struct RecentItemsMenu: View {
    let model: AppModel

    var body: some View {
        Menu("Add Recent") {
            let urls = NSDocumentController.shared.recentDocumentURLs
            if urls.isEmpty {
                Text("No Recent Items")
            } else {
                ForEach(urls, id: \.self) { url in
                    Button(url.lastPathComponent) { model.queue.add([url]) }
                }
                Divider()
                Button("Clear Menu") { NSDocumentController.shared.clearRecentDocuments(nil) }
            }
        }
    }
}
