import DietImageKit
import SwiftUI

/// The main window's top bar, inside the container card. It has the same
/// actions the system toolbar had. A narrower window first drops the title, then
/// the menus' text.
struct MainTopBar: View {
    @Environment(AppModel.self) private var model
    @FocusState private var isSearchFocused: Bool
    @FocusState private var probeFocus: Bool
    @State private var fit = Fit.full

    private enum Fit {
        case full, noTitle, compact
        var showsTitle: Bool { self == .full }
        var showsMenuTitles: Bool { self != .compact }
    }

    var body: some View {
        @Bindable var ui = model.ui
        // One real bar, so the search field keeps its identity (and focus) when
        // the window narrows. Hidden copies measure which variant fits.
        bar(fit, focus: $isSearchFocused)
            .background {
                ViewThatFits(in: .horizontal) {
                    probe(.full)
                    probe(.noTitle)
                    probe(.compact)
                }
            }
            // Edit ▸ Find (⌘F) asks for the field; the system's came with .searchable.
            .onChange(of: ui.searchFocusRequests) { _, _ in isSearchFocused = true }
    }

    /// An invisible copy of the bar; the one ViewThatFits keeps sets the variant.
    private func probe(_ variant: Fit) -> some View {
        bar(variant, focus: $probeFocus)
            .hidden()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear { fit = variant }
    }

    private func bar(_ variant: Fit, focus: FocusState<Bool>.Binding) -> some View {
        @Bindable var ui = model.ui
        let showsTitle = variant.showsTitle, showsMenuTitles = variant.showsMenuTitles
        return TopBar {
            if showsTitle { BarTitle() }

            BarGroup {
                BarIconButton(title: "Add Images", symbol: "plus", help: "Add images (⌘O)") {
                    model.presentOpenPanel(folders: false)
                }
                .accessibilityIdentifier("toolbar.addImages")
                BarIconButton(title: "Add Folder", symbol: "folder.badge.plus", help: "Add a folder and its subfolders (⇧⌘O)") {
                    model.presentOpenPanel(folders: true)
                }
                .accessibilityIdentifier("toolbar.addFolder")
            }

            StartButton(queue: model.queue)

            BarGroup {
                BarIconButton(title: "Stop", symbol: "stop.fill", help: "Stop all running and waiting images (⌘.)") {
                    model.queue.stopAll()
                }
                .disabled(!model.queue.flags.hasWork)
                .accessibilityIdentifier("toolbar.stop")
            }

            Spacer(minLength: 0)

            BarSearchField(text: $ui.search, prompt: "Filter by name, format or status", focus: focus)

            BarGroup {
                OutputModeMenu(model: model, showsTitle: showsMenuTitles)
                PresetMenu(model: model, showsTitle: showsMenuTitles)
            }

            BarGroup {
                BarIconButton(title: "Inspector", symbol: "sidebar.trailing", help: "Show or hide the inspector (⌥⌘I)") {
                    model.ui.showInspector.toggle()
                }
                .accessibilityIdentifier("toolbar.inspector")
            }
        }
    }
}

/// The window's title and what it's set to. Its own view so per-item changes
/// only invalidate this text, never the bar.
private struct BarTitle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Diet Image")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .lineLimit(1)
        .fixedSize()
        // Text sits 16 pt in from the card, like the queue rows and the summary bar.
        .padding(.leading, 2)
    }

    private var subtitle: String {
        let total = model.queue.items.count
        if total == 0 { return model.settings.selectedPreset.name }
        return "\(model.settings.selectedPreset.name) · \(Formatting.count(total)) items"
    }
}

/// The main action, in the window profile's prominent glass capsule. Its label
/// sets the height so the capsule matches the bar's other 36 pt controls.
private struct StartButton: View {
    let queue: QueueStore

    var body: some View {
        Button {
            queue.togglePause()
        } label: {
            Label(queue.flags.isRunning ? "Pause" : "Start", systemImage: queue.flags.isRunning ? "pause.fill" : "play.fill")
                .font(.body.weight(.medium))
                .frame(minHeight: Metrics.prominentLabelHeight)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .fixedSize()
        .help(queue.flags.isRunning ? "Pause after the current images (⌘R)" : "Start optimizing waiting images (⌘R)")
        .disabled(!queue.flags.canStart)
        .accessibilityIdentifier("toolbar.startPause")
    }
}

private struct OutputModeMenu: View {
    let model: AppModel
    let showsTitle: Bool

    var body: some View {
        let mode = model.settings.settings.outputMode
        // Just the three choices. The full explanation is in the tooltip;
        // the export folder is chosen when Export to Folder is picked.
        BarMenu(title: mode.shortTitle, symbol: mode.symbolName, help: "\(mode.title): \(mode.consequence)", showsTitle: showsTitle) {
            Picker("Originals", selection: Binding(get: { model.settings.settings.outputMode }, set: choose)) {
                ForEach(OutputMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbolName).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .accessibilityIdentifier("toolbar.outputMode")
        .disabled(model.queue.flags.isActive)
    }

    private func choose(_ mode: OutputMode) {
        model.settings.settings.outputMode = mode
        if mode == .exportToFolder, model.settings.settings.exportFolderBookmark == nil {
            model.chooseExportFolder()
        }
    }
}

private struct PresetMenu: View {
    let model: AppModel
    let showsTitle: Bool

    var body: some View {
        @Bindable var settings = model.settings
        let summary = model.settings.sizeAndFormatSummary
        BarMenu(title: summary ?? model.settings.selectedPreset.name,
                symbol: summary == nil ? model.settings.selectedPreset.symbolName : "arrow.down.right.and.arrow.up.left",
                help: helpText, showsTitle: showsTitle) {
            Picker("Preset", selection: $settings.settings.selectedPresetID) {
                ForEach(model.settings.allPresets) { preset in
                    Label(preset.name, systemImage: preset.symbolName).tag(preset.id)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button {
                model.ui.showSizeAndFormat = true
            } label: {
                Label(summary.map { "\($0)…" } ?? "File Size & Format…",
                      systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .accessibilityIdentifier("toolbar.sizeAndFormat")
            Divider()
            Text(model.settings.targetBytes == nil ? model.settings.selectedPreset.menuCaption : "Fits each image to the size")
            SettingsLink {
                Text("Quality Settings…")
            }
        }
        .accessibilityIdentifier("toolbar.preset")
    }
}

extension PresetMenu {
    var helpText: String {
        let store = model.settings
        if let summary = store.sizeAndFormatSummary {
            return store.targetBytes != nil
                ? "\(summary). Each image is made to fit, keeping as much quality as possible."
                : "\(summary). Saved beside the original or exported in this format."
        }
        return "Optimization preset: \(store.selectedPreset.name). \(store.selectedPreset.tagline)"
    }
}

/// One-line caption for the preset menu, short enough that the menu stays as
/// wide as its items.
private extension OptimizationPreset {
    var menuCaption: String {
        switch kind {
        case .lossless: "Pixel-identical output"
        case .balanced: "Smaller, visually unchanged"
        case .smallest: "Smallest, some quality loss"
        case .custom: "Your per-format levels"
        }
    }
}
