import DietImageKit
import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selection = model.ui.selection
        Group {
            if selection.count == 1, let id = selection.first, let item = model.queue.item(id) {
                ItemInspector(item: item)
                    .id(item.id)
            } else if selection.count > 1 {
                // Totals come from AppModel's throttled selection refresh, so a large
                // selection isn't re-summarized on every item event.
                MultiSelectionInspector(count: selection.count, summary: model.selectionSummary)
            } else {
                ContentUnavailableView("No Selection", systemImage: "sidebar.trailing",
                                       description: Text("Select an image to see its details, comparison and engine report."))
            }
        }
        // .contain keeps descendants' own identifiers; otherwise the container's
        // identifier replaces theirs (every button reported this one).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector")
    }
}

private struct ItemInspector: View {
    let item: QueueItem
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let result = item.result, result.committed {
                    ComparisonSection(item: item, result: result)
                } else {
                    PreviewSection(item: item)
                }
                if let result = item.result {
                    SizesSection(result: result)
                }
                if let analysis = item.result?.analysis ?? item.analysis {
                    ImageDetailsSection(analysis: analysis, result: item.result)
                }
                if let result = item.result {
                    MetadataSection(report: result.metadata)
                    EngineReportSection(result: result)
                    OutputSection(item: item, result: result)
                }
                StateDetailSection(item: item)
                actions
            }
            .padding(16)
        }
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            ThumbnailView(url: item.primaryURL, revision: item.revision, side: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.fileName)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Text(item.parentDisplay)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                StatusLabel(item: item, compact: true)
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Reveal in Finder") { model.reveal([item.id]) }
                Button("Quick Look") {
                    model.ui.selection = [item.id]
                    model.quickLook()
                }
            }
            HStack {
                if item.state.isTerminal {
                    Button("Optimize Again") { model.queue.optimizeAgain([item.id]) }
                }
                if item.state.canRetry {
                    Button("Retry") { model.queue.retry([item.id]) }
                }
                if model.queue.canRevert([item.id]) {
                    Button("Revert to Original…") {
                        model.ui.selection = [item.id]
                        model.revertSelected()
                    }
                    .help("Restores the original bytes from the recovery store.")
                }
            }
        }
        .controlSize(.small)
    }
}

// MARK: - Sections

struct InspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DetailRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.body)
        .accessibilityElement(children: .combine)
    }
}

private struct PreviewSection: View {
    let item: QueueItem
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        InspectorSection(title: "Preview") {
            ZStack {
                CheckerboardView(squareSize: 8)
                if (item.analysis?.frameCount ?? 1) > 1 {
                    // Plays only while the window is active, to save CPU and battery.
                    AnimatedImageView(url: item.url, isPlaying: controlActiveState != .inactive)
                } else {
                    PreviewImage(url: item.url, revision: item.revision)
                }
            }
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

private struct PreviewImage: View {
    let url: URL
    let revision: Int
    @State private var image: CGImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: displayScale).resizable().aspectRatio(contentMode: .fit)
            } else {
                ProgressView()
            }
        }
        .task(id: "\(url.path)#\(revision)") {
            let size = Int(640 * displayScale)
            image = await ThumbnailPipeline.shared.thumbnail(for: url, maxPixelSize: size)
        }
    }
}

private struct SizesSection: View {
    let result: OptimizationResult

    private var losslessNote: String {
        switch result.analysis.format {
        case .svg: "Rendering verified identical."
        case .jpeg: "Identical image data: JPEG DCT coefficients verified bit-for-bit."
        default: "Pixel-identical output (verified)."
        }
    }

    var body: some View {
        InspectorSection(title: "Size") {
            DetailRow(label: "Original", value: Formatting.bytes(result.originalSize))
            if result.committed {
                DetailRow(label: "Optimized", value: Formatting.bytes(result.finalSize))
                DetailRow(label: "Saved", value: "\(Formatting.bytes(result.bytesSaved)) (\(Formatting.percent(result.fractionSaved)))",
                          valueColor: result.bytesSaved > 0 ? Theme.success : .secondary)
                SavingsBar(fraction: result.fractionSaved)
            } else {
                DetailRow(label: "Result", value: "Already optimal. The original was left untouched.")
            }
            if let similarity = result.similarity {
                DetailRow(label: "Visual similarity", value: String(format: "%.2f%% (SSIM)", similarity * 100))
            }
            HStack(spacing: 6) {
                if result.wasLossy {
                    Text("Pixels changed within your quality threshold.").font(.subheadline).foregroundStyle(.secondary)
                } else if result.committed {
                    Image(systemName: "equal.circle").foregroundStyle(Theme.success)
                    Text(losslessNote)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ImageDetailsSection: View {
    let analysis: ImageAnalysis
    let result: OptimizationResult?

    var body: some View {
        InspectorSection(title: "Image") {
            DetailRow(label: "Format", value: formatText)
            DetailRow(label: "Dimensions", value: analysis.dimensionsDescription + " px")
            DetailRow(label: "Color", value: "\(analysis.colorModel), \(analysis.bitsPerComponent)-bit")
            DetailRow(label: "Color profile", value: analysis.colorProfileName ?? (analysis.format == .svg ? "sRGB (CSS)" : "Untagged"))
            DetailRow(label: "Transparency", value: analysis.hasAlpha ? "Yes" : "No")
            if analysis.frameCount > 1 {
                DetailRow(label: "Animation", value: animationText)
            }
            if analysis.orientation != 1 {
                DetailRow(label: "Orientation", value: "Flag \(analysis.orientation)")
            }
            if analysis.isProgressiveOrInterlaced {
                DetailRow(label: "Encoding", value: analysis.format == .jpeg ? "Progressive" : "Interlaced")
            }
            if !analysis.presentMetadata.isEmpty {
                DetailRow(label: "Metadata found",
                          value: MetadataCategory.allCases.filter { analysis.presentMetadata.contains($0) }.map(\.title)
                            .joined(separator: ", "))
            }
            if !analysis.auxiliaryDataTypes.isEmpty {
                DetailRow(label: "Auxiliary images", value: "\(analysis.auxiliaryDataTypes.count)")
            }
        }
    }

    private var formatText: String {
        var text = analysis.format.displayName
        if let lossless = analysis.isLosslessEncoding, analysis.format == .webp { text += lossless ? " (lossless)" : " (lossy)" }
        if let result, result.outputFormat != analysis.format { text += " → \(result.outputFormat.displayName)" }
        return text
    }

    private var animationText: String {
        var text = "\(analysis.frameCount) frames"
        if let duration = analysis.totalDuration, duration > 0 { text += ", \(Formatting.duration(duration))" }
        if let loops = analysis.loopCount { text += loops == 0 ? ", loops forever" : ", \(loops) loop\(loops == 1 ? "" : "s")" }
        return text
    }
}

private struct MetadataSection: View {
    let report: MetadataReport

    var body: some View {
        InspectorSection(title: "Metadata") {
            if report.removed.isEmpty && report.preserved.isEmpty {
                Text("No descriptive metadata was present.").font(.body).foregroundStyle(.secondary)
            }
            ForEach(report.removed) { category in
                Label("Removed \(category.title.lowercased())", systemImage: "minus.circle")
                    .font(.body)
            }
            ForEach(report.preserved) { category in
                Label("Kept \(category.title.lowercased())", systemImage: "checkmark.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            DetailRow(label: "Color profile", value: report.colorProfile)
            DetailRow(label: "Orientation", value: report.orientation)
            ForEach(report.notes, id: \.self) { note in
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

private struct EngineReportSection: View {
    let result: OptimizationResult

    var body: some View {
        InspectorSection(title: "Engines") {
            if result.candidates.isEmpty {
                Text("No engines ran.").font(.body).foregroundStyle(.secondary)
            }
            ForEach(result.candidates) { candidate in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Image(systemName: candidate.verdict == .selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(candidate.verdict == .selected ? Theme.success : .secondary)
                            .accessibilityHidden(true)
                        Text("\(candidate.engine.displayName) · \(candidate.label)")
                            .font(.body.weight(candidate.verdict == .selected ? .semibold : .regular))
                        Spacer()
                        if let bytes = candidate.byteCount {
                            Text(Formatting.bytes(bytes)).font(.body.monospacedDigit())
                        }
                    }
                    Text("\(candidate.verdictDescription) · \(Formatting.duration(candidate.duration))"
                         + (candidate.detail.map { " · \($0)" } ?? ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            DetailRow(label: "Total time", value: Formatting.duration(result.duration))
        }
    }
}

private struct OutputSection: View {
    let item: QueueItem
    let result: OptimizationResult

    var body: some View {
        InspectorSection(title: "Output") {
            DetailRow(label: "Mode", value: result.outputMode.title)
            DetailRow(label: "Location", value: result.committed ? Formatting.abbreviatePath(result.outputURL.path(percentEncoded: false))
                      : "Original unchanged")
            if result.recoveryRecordID != nil {
                Label("Original saved in the recovery store", systemImage: "arrow.uturn.backward.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct StateDetailSection: View {
    let item: QueueItem

    var body: some View {
        switch item.state {
        case .warning(let result):
            InspectorSection(title: "Warnings") {
                ForEach(result.warnings) { warning in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.warning)
                        if let recovery = warning.recovery {
                            Text(recovery).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .font(.body)
                }
            }
        case .failed(let failure):
            InspectorSection(title: "Problem") {
                Label(failure.message, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(Theme.failure)
                    .font(.body)
                if let recovery = failure.recovery {
                    Text(recovery).font(.body).foregroundStyle(.secondary)
                }
            }
        case .skipped(let reason):
            InspectorSection(title: "Skipped") {
                Text(reason.message).font(.body)
            }
        default:
            EmptyView()
        }
    }
}

private struct MultiSelectionInspector: View {
    let count: Int
    let summary: QueueLogic.Summary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(Formatting.count(count)) images selected").font(.headline)
                InspectorSection(title: "Totals") {
                    DetailRow(label: "Finished", value: "\(summary.finished) of \(summary.total)")
                    DetailRow(label: "Original", value: Formatting.bytes(summary.originalBytes))
                    DetailRow(label: "Optimized", value: Formatting.bytes(summary.optimizedBytes))
                    DetailRow(label: "Saved", value: "\(Formatting.bytes(summary.savedBytes)) (\(Formatting.percent(summary.fractionSaved)))",
                              valueColor: Theme.success)
                    if summary.failed > 0 { DetailRow(label: "Failed", value: "\(summary.failed)", valueColor: Theme.failure) }
                }
            }
            .padding(16)
        }
    }
}
