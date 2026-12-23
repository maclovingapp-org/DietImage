import AppKit
import DietImageKit
import SwiftUI

// MARK: - General

struct GeneralSettingsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var store = model.settings
        Form {
            Section("Defaults") {
                Picker("Default preset", selection: $store.settings.selectedPresetID) {
                    ForEach(model.settings.allPresets) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                }
                Text(model.settings.selectedPreset.tagline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Toggle("Start optimizing automatically after adding images", isOn: $store.settings.startAutomatically)
                Picker("Queue", selection: $store.settings.queueBehavior) {
                    ForEach(QueueBehavior.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Remember folders I add (for quick access in the sidebar)", isOn: $store.settings.rememberAddedFolders)
            }
            Section("Dock") {
                Picker("While optimizing", selection: $store.settings.dockAttention) {
                    ForEach(DockAttention.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
            }
            Section("Appearance") {
                Picker("Appearance", selection: $store.settings.appearance) {
                    ForEach(AppearanceChoice.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("Reduce Motion and Reduce Transparency in System Settings ▸ Accessibility are always respected.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Optimization

struct OptimizationSettingsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var store = model.settings
        Form {
            Section("Effort") {
                Picker("Effort", selection: $store.settings.effort) {
                    ForEach(EffortLevel.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(model.settings.settings.effort.explanation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Effort never changes the lossless guarantee, only how hard the engines search for smaller encodings.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Section("Resources") {
                LabeledContent("Current mode", value: model.queue.resourcePolicy.explanation)
                Toggle("Use fewer parallel jobs in Low Power Mode", isOn: $store.settings.respectLowPowerMode)
                    .onChange(of: model.settings.settings.respectLowPowerMode) { _, _ in model.queue.applyResourceSettings() }
                Text("Diet Image runs one image per processor core, leaving two cores free, and fewer when the Mac is warm, low on memory, in Low Power Mode or in the background.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Section("Engines") {
                ForEach(EngineID.allCases, id: \.self) { engine in
                    EngineRow(engine: engine, status: model.engineStatuses.first { $0.engine == engine })
                }
                Button("Validate Engines Again") {
                    Task { await model.refreshEngineStatuses() }
                }
            }
            Section {
                Button("Restore Recommended Defaults") { model.settings.restoreRecommendedOptimizationDefaults() }
            }
        }
        .task { await model.refreshEngineStatuses() }
    }
}

private struct EngineRow: View {
    let engine: EngineID
    let status: EngineStatus?
    @Environment(AppModel.self) private var model

    var body: some View {
        let enabled = Binding(
            get: { !model.settings.settings.disabledEngines.contains(engine.rawValue) },
            set: { isOn in
                if isOn { model.settings.settings.disabledEngines.remove(engine.rawValue) }
                else { model.settings.settings.disabledEngines.insert(engine.rawValue) }
            })
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: enabled) {
                HStack {
                    Text(engine.displayName)
                    Text(engine.formats.map(\.displayName).joined(separator: ", "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Text(engine.explanation).font(.subheadline).foregroundStyle(.secondary)
            if let status {
                Label(status.summary, systemImage: status.isUsable ? "checkmark.seal" : "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(status.isUsable ? Theme.success : Theme.failure)
            } else {
                Text("Validating…").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Quality

struct QualitySettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var presetName = ""
    @State private var showSavePreset = false

    var body: some View {
        @Bindable var store = model.settings
        let custom = $store.settings.customSettings
        Form {
            Section {
                ForEach(FormatCompression.configurableFormats, id: \.self) { format in
                    Picker(format.displayName, selection: Binding(
                        get: { model.settings.effectiveLevel(for: format) },
                        set: { model.settings.setLevel($0, for: format) }
                    )) {
                        ForEach(CompressionLevel.allCases) { level in Text(level.title).tag(level) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityIdentifier("settings.quality.level.\(format.rawValue)")
                }
            } header: {
                Text("Compression by Format")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("**Lossless** keeps every pixel. **Balanced** makes files smaller with no visible change. **Smallest** compresses hardest; some quality loss is possible. **Custom** uses the quality values below.")
                    Text("Every lossy result is checked against a visual-similarity threshold before it replaces anything. HEIC and AVIF have no lossless optimizer, so at Lossless they're left as they are. TIFF and BMP are always lossless.")
                    Text("Choosing a preset in the toolbar sets every format at once; changing a format here switches to Custom.")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }

            Section {
                QualitySlider(title: "JPEG quality", value: custom.jpeg.quality)
                Picker("JPEG encoding", selection: custom.jpeg.progressive) {
                    ForEach(ProgressiveJPEGMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("JPEG chroma subsampling", selection: custom.jpeg.chroma) {
                    ForEach(ChromaSubsampling.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                QualitySlider(title: "PNG minimum quality", value: custom.png.qualityMin)
                QualitySlider(title: "PNG target quality", value: custom.png.qualityMax)
                LabeledContent("PNG dithering") {
                    Slider(value: custom.png.dithering, in: 0...1)
                        .frame(maxWidth: 220)
                }
                QualitySlider(title: "GIF quality", value: custom.gif.quality)
                QualitySlider(title: "WebP quality", value: custom.webp.quality)
                QualitySlider(title: "HEIC quality", value: custom.heic.quality)
                QualitySlider(title: "AVIF quality", value: custom.avif.quality)
                QualitySlider(title: "JPEG XL quality", value: custom.jxlSettings.quality)
                Stepper("SVG coordinate precision: \(store.settings.customSettings.svg.precision) decimals",
                        value: custom.svg.precision, in: 0...8)
            } header: {
                Text("Custom Quality")
            } footer: {
                Text("Used by formats set to Custom. Quality numbers are encoder-specific: JPEG 82 and WebP 82 are not the same visual quality. "
                     + "The PNG quantizer aims for the target and never goes below the minimum; if it can't, the lossless result is used.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Section("Always Lossless") {
                Toggle("Clean color of fully transparent PNG pixels", isOn: custom.png.cleanTransparentPixels)
                Text("Invisible pixels keep their exact alpha; only hidden RGB values change. Rendering is unaffected.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Toggle("Keep GIF interlacing", isOn: custom.gif.keepInterlacing)
                Toggle("Remove SVG XML declaration", isOn: custom.svg.removeXMLDeclaration)
            }

            Section("Safeguards") {
                Toggle("Preserve animation", isOn: custom.preserveAnimation)
                    .disabled(true)
                Text("Animated images always keep every frame, their timing and looping.")
                    .font(.subheadline).foregroundStyle(.secondary)
                LabeledContent("Minimum visual similarity (Custom)") {
                    HStack {
                        Slider(value: custom.minimumSimilarity, in: 0.9...0.999)
                            .frame(maxWidth: 180)
                        Text(String(format: "%.1f%%", store.settings.customSettings.minimumSimilarity * 100)).monospacedDigit()
                    }
                }
                Toggle("Warn before compressing an image lossily more than once", isOn: $store.settings.warnBeforeRepeatedLossy)
            }

            Section("Saved Presets") {
                ForEach(model.settings.settings.savedPresets) { preset in
                    HStack {
                        Label(preset.name, systemImage: preset.symbolName)
                        Spacer()
                        Button("Delete", role: .destructive) { model.settings.deleteSavedPreset(preset.id) }
                            .accessibilityLabel("Delete preset \(preset.name)")
                    }
                }
                Button("Save Current Levels as Preset…") { showSavePreset = true }
            }
        }
        .alert("Save Preset", isPresented: $showSavePreset) {
            TextField("Name", text: $presetName)
            Button("Save") {
                model.settings.saveCurrentCustomAsPreset(named: presetName)
                presetName = ""
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the per-format levels and Custom quality values as a named preset.")
        }
    }
}

private struct QualitySlider: View {
    let title: String
    @Binding var value: Int
    var disabled = false

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }), in: 1...100)
                    .frame(maxWidth: 220)
                Text("\(value)").monospacedDigit().frame(width: 30, alignment: .trailing)
            }
        }
        .disabled(disabled)
        .accessibilityValue("\(value)")
    }
}

// MARK: - Metadata

struct MetadataSettingsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var store = model.settings
        Form {
            Section {
                HStack {
                    Button("Standard") { model.settings.settings.metadata = .standard }
                    Button("Privacy") { model.settings.settings.metadata = .privacy }
                    Button("Keep All") { model.settings.settings.metadata = .keepAll }
                }
                Text(model.settings.settings.metadata.summary).font(.subheadline).foregroundStyle(.secondary)
                Text("Changes apply to the next batch you start; a running batch keeps the policy it started with.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Descriptive metadata") {
                ForEach(MetadataCategory.allCases) { category in
                    let binding = Binding(
                        get: { model.settings.settings.metadata.removes(category) },
                        set: { remove in
                            if remove { model.settings.settings.metadata.removedCategories.insert(category) }
                            else { model.settings.settings.metadata.removedCategories.remove(category) }
                        })
                    Toggle(isOn: binding) {
                        VStack(alignment: .leading) {
                            Label("Remove \(category.title.lowercased())", systemImage: category.symbolName)
                            Text(category.explanation).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("settings.metadata.\(category.rawValue)")
                }
            }
            Section("Appearance-critical data") {
                Picker("Orientation", selection: $store.settings.metadata.orientation) {
                    ForEach(OrientationPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Images always stay visually upright. Pixels are only rotated when it can be done without re-encoding.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Picker("Color profiles", selection: $store.settings.metadata.colorProfile) {
                    ForEach(ColorProfilePolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Wide-gamut and custom profiles are never removed. A standard sRGB profile is only replaced after the rendered colors are verified.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Toggle("Remove HDR gain maps and extra images appended to JPEGs",
                       isOn: $store.settings.metadata.removeSecondaryImages)
                Text("Off by default: removing a gain map changes how HDR photos look on HDR displays.")
                    .font(.subheadline).foregroundStyle(Theme.warning)
            }
            Section("PNG and files") {
                Picker("PNG ancillary chunks", selection: $store.settings.metadata.pngAncillary) {
                    ForEach(PNGAncillaryPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Extended attributes", selection: $store.settings.metadata.extendedAttributes) {
                    ForEach(ExtendedAttributePolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Extended attributes hold Finder tags, labels and download history (“Where from”).")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Files & Recovery

struct FilesSettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var recoveryBytes: Int64 = 0
    @State private var recoveryCount = 0
    @State private var suffixDraft = ""
    @State private var confirmClear = false

    var body: some View {
        @Bindable var store = model.settings
        Form {
            Section("Output") {
                Picker("Originals", selection: $store.settings.outputMode) {
                    ForEach(OutputMode.allCases) { Text($0.title).tag($0) }
                }
                Text(model.settings.settings.outputMode.consequence).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("Filename suffix", text: $suffixDraft)
                    .onSubmit(commitSuffix)
                    .onChange(of: suffixDraft) { _, _ in commitSuffix() }
                Text("Save Beside names copies like photo\(model.settings.settings.suffix).jpg.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Picker("If the output name exists", selection: $store.settings.collision) {
                    ForEach(CollisionPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                LabeledContent("Export folder") {
                    HStack {
                        Text(model.settings.settings.exportFolderPath.map(Formatting.abbreviatePath) ?? "Not chosen")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Button("Choose…") { model.chooseExportFolder() }
                    }
                }
                Picker("Convert format (Save Beside and Export only)", selection: $store.outputFormat) {
                    Text("Keep original format").tag(OutputFormatChoice.original)
                    ForEach([ImageFormat.jpeg, .png, .webp, .jxl, .avif, .heic], id: \.self) { format in
                        Text(OutputFormatChoice.format(format).title).tag(OutputFormatChoice.format(format))
                    }
                    Text("Automatic (best for each image)").tag(OutputFormatChoice.automatic)
                }
                Text("Conversion to AVIF, HEIC and JPG is lossy. Converted files are kept even if larger, because you asked for that format. Automatic compares JPG, WebP and JPEG XL (and PNG for graphics) for each image and keeps the smallest that passes the quality check.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Preserve when replacing") {
                Toggle("Permissions and ownership", isOn: $store.settings.preservation.permissions)
                Toggle("Finder tags and extended attributes", isOn: $store.settings.preservation.finderTagsAndAttributes)
                Toggle("Creation date", isOn: $store.settings.preservation.creationDate)
                Toggle("Modification date", isOn: $store.settings.preservation.modificationDate)
                Picker("Hard links", selection: $store.settings.preservation.hardlinks) {
                    ForEach(HardlinkPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("If a volume can't store something (for example ownership on some network shares), the item is marked with a warning. Diet Image never claims to have kept something it couldn't.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Recovery") {
                Picker("Keep originals in", selection: $store.settings.recoveryLocation) {
                    ForEach(RecoveryLocation.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Keep for", selection: $store.settings.retention.maximumAgeDays) {
                    ForEach(RecoveryRetention.ageChoices, id: \.self) { Text("\($0) day\($0 == 1 ? "" : "s")").tag($0) }
                }
                Picker("Maximum size", selection: $store.settings.retention.maximumBytes) {
                    ForEach(RecoveryRetention.sizeChoices, id: \.self) { Text(Formatting.bytes($0)).tag($0) }
                }
                LabeledContent("In use", value: "\(recoveryCount) originals, \(Formatting.bytes(recoveryBytes))")
                Text("Originals from unfinished or failed batches are never removed automatically.")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Button("Open Recovery Browser…") { model.openWindow(WindowID.recovery) }
                    Button("Remove All Recovery Copies…", role: .destructive) { confirmClear = true }
                }
            }
            Section("Remembered folders") {
                if model.folders.folders.isEmpty {
                    Text("None. Folders are only remembered if you turn this on in General, or choose one here.")
                        .font(.body).foregroundStyle(.secondary)
                }
                ForEach(model.folders.folders) { folder in
                    HStack {
                        Image(systemName: folder.isStale ? "folder.badge.questionmark" : "folder")
                            .foregroundStyle(folder.isStale ? Theme.warning : .secondary)
                        VStack(alignment: .leading) {
                            Text(folder.name)
                            Text(folder.isStale ? "Access expired" : Formatting.abbreviatePath(folder.displayPath))
                                .font(.subheadline).foregroundStyle(folder.isStale ? Theme.warning : .secondary)
                        }
                        Spacer()
                        if folder.isStale {
                            Button("Reauthorize…") { reauthorize(folder) }
                        }
                        Button("Revoke Access", role: .destructive) { model.folders.revoke(folder) }
                    }
                }
                Button("Add Folder…") { addFolder() }
            }
        }
        .task { await refreshRecovery() }
        .onAppear { suffixDraft = model.settings.settings.suffix }
        .confirmationDialog("Remove all saved originals?", isPresented: $confirmClear) {
            Button("Remove", role: .destructive) {
                Task {
                    await RecoveryStore.shared.removeAll(protectedBatches: Set(model.queue.items.compactMap(\.batchID)))
                    await refreshRecovery()
                }
            }
        } message: {
            Text("You won't be able to revert images optimized with Replace Original. Originals of the current batch are kept.")
        }
    }

    private func commitSuffix() {
        if let valid = OutputPathPlanner.sanitizedSuffix(suffixDraft) { model.settings.settings.suffix = valid }
    }

    private func refreshRecovery() async {
        let records = await RecoveryStore.shared.allRecords()
        recoveryCount = records.count
        recoveryBytes = records.reduce(0) { $0 + $1.originalSize }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Remember Folder"
        panel.begin { response in
            if response == .OK, let url = panel.url { model.folders.remember(url) }
        }
    }

    private func reauthorize(_ folder: AuthorizedFolder) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: folder.displayPath)
        panel.prompt = "Reauthorize"
        panel.begin { response in
            if response == .OK, let url = panel.url { model.folders.reauthorize(folder, with: url) }
        }
    }
}
