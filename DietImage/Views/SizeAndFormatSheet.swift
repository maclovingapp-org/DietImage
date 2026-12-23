import DietImageKit
import SwiftUI

/// Target file size and output format. Opened from the preset menu.
struct SizeAndFormatSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var target = TargetSizeSetting()
    @State private var format: OutputFormatChoice = .original
    @FocusState private var sizeFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("File Size & Format")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Fit each image under a file size", isOn: $target.isEnabled)
                    .accessibilityIdentifier("sizeAndFormat.enabled")
                HStack(spacing: 8) {
                    TextField("Size", value: $target.value, format: .number.precision(.fractionLength(0...2)))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                        .focused($sizeFieldFocused)
                        .accessibilityLabel("Maximum file size")
                        .accessibilityIdentifier("sizeAndFormat.value")
                    Picker("Unit", selection: $target.unit) {
                        ForEach(TargetSizeSetting.Unit.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("sizeAndFormat.unit")
                }
                .disabled(!target.isEnabled)
                .padding(.leading, 20)
                Text(sizeCaption)
                    .font(.subheadline)
                    .foregroundStyle(target.isEnabled && target.bytes == nil ? Theme.failure : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Picker("Output format", selection: $format) {
                    ForEach(OutputFormatChoice.common) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("sizeAndFormat.format")
                if format != .original && model.settings.settings.outputMode == .replaceSafely {
                    Label("Originals keep their format, so the new file is saved beside each original.",
                          systemImage: "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            recommendation

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Done") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(target.isEnabled && target.bytes == nil)
                    .accessibilityIdentifier("sizeAndFormat.done")
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear {
            target = model.settings.settings.targetSize ?? TargetSizeSetting()
            format = model.settings.outputFormat
        }
        .onChange(of: target.isEnabled) { _, enabled in
            if enabled { sizeFieldFocused = true }
        }
        .accessibilityIdentifier("sizeAndFormatSheet")
    }

    private var sizeCaption: String {
        if target.isEnabled && target.bytes == nil { return "Enter a size of at least 1 KB." }
        return "Quality is lowered only as much as needed. If the lowest quality is still too large, the image is made smaller. Images already under the size are optimized without loss."
    }

    /// Which format to pick. Automatic measures it for each image instead of guessing.
    private var recommendation: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Which format is smallest?", systemImage: "lightbulb")
                .font(.body.weight(.semibold))
            Text("**JPEG XL** and **WebP** usually give the smallest files for the same quality; which one wins depends on the image. **Automatic** encodes each image as JPG, WebP and JPEG XL (and PNG for graphics) and keeps the best: the smallest at the preset's quality, or the highest quality at your file size.")
            Text("For sharing anywhere, use JPG or WebP. JPEG XL opens on Apple devices and in Safari, but support elsewhere is still limited. PNG suits screenshots and graphics with transparency.")
                .foregroundStyle(.secondary)
        }
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }

    private func apply() {
        model.settings.settings.targetSize = target
        model.settings.outputFormat = format
        dismiss()
    }
}
