import AppKit
import DietImageKit
import SwiftUI

/// First impression: a generous drop target that states exactly what will
/// happen to the originals before anything is added.
struct EmptyStateView: View {
    @Environment(AppModel.self) private var model
    @State private var showOptions = false

    var body: some View {
        VStack(spacing: 22) {
            // The app's real, current icon from its own bundle.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 112, height: 112)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text("Drop images or folders to begin.")
                    .font(.title.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(model.settings.outputSummary)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("empty.outputSummary")
            }
            .multilineTextAlignment(.center)

            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button {
                        model.presentOpenPanel(folders: false)
                    } label: {
                        Label("Choose Images", systemImage: "photo.badge.plus")
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("empty.chooseImages")

                    Button {
                        model.presentOpenPanel(folders: true)
                    } label: {
                        Label("Choose Folder", systemImage: "folder.badge.plus")
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .accessibilityIdentifier("empty.chooseFolder")
                }
            }

            VStack(spacing: 6) {
                Label("Processed entirely on this Mac.", systemImage: "lock.shield")
                    .font(.body)
                    .foregroundStyle(.secondary)
                Text("Supports \(ImageFormat.supportedSummary)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Change preset or output behavior…") { showOptions = true }
                    .buttonStyle(.link)
                    .font(.subheadline)
                    .popover(isPresented: $showOptions, arrowEdge: .bottom) {
                        QuickOptionsPopover()
                            .environment(model)
                    }
                    .accessibilityIdentifier("empty.changeOptions")
            }
        }
        .padding(40)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                // The top bar already leaves 10 pt below its controls, so the drop
                // area sits the same distance from the bar as from the card's edges.
                .padding(EdgeInsets(top: 18, leading: 28, bottom: 28, trailing: 28))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Empty queue. Drop images or folders here, or choose them with the buttons.")
    }
}

/// Preset and output choices reachable straight from the empty state.
struct QuickOptionsPopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Picker("Preset", selection: $settings.settings.selectedPresetID) {
                ForEach(model.settings.allPresets) { preset in
                    Text(preset.name).tag(preset.id)
                }
            }
            Text(model.settings.selectedPreset.tagline)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Picker("Originals", selection: $settings.settings.outputMode) {
                ForEach(OutputMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            Text(model.settings.settings.outputMode.consequence)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.grouped)
        // A grouped form scrolls at a guessed height; size the popover to the
        // form's content so the last section isn't cut off.
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 380)
    }
}
