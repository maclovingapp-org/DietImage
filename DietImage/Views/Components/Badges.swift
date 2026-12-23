import DietImageKit
import SwiftUI

/// Status icon + label. Color reinforces but never replaces the text/symbol.
struct StatusLabel: View {
    let item: QueueItem
    var compact = false

    var body: some View {
        let kind = item.kind
        HStack(spacing: 6) {
            if kind.isActive {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: kind.symbolName)
                    .foregroundStyle(.status(Theme.color(for: kind)))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(kind == .failed ? AnyShapeStyle(.status(Theme.failure)) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                if !compact, let detail = item.statusDetail, kind != .completed {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.accessibilityStatus)
        .help(item.statusDetail ?? kind.title)
    }

    private var title: String {
        if case .processing(let stage) = item.state { return stage.title }
        return item.kind.title
    }
}

/// A thin aperture-style bar: full width = original, filled = what remains.
struct SavingsBar: View {
    let fraction: Double
    /// A fixed width (table rows) avoids a GeometryReader layout pass per row;
    /// nil fills the available width (inspector).
    var width: CGFloat?

    var body: some View {
        Group {
            if let width {
                bar(width: width).frame(width: width)
            } else {
                GeometryReader { proxy in bar(width: proxy.size.width) }
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }

    private func bar(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.08))
            Capsule()
                .fill(.status(Theme.success))
                .frame(width: max(2, width * min(1, max(0, fraction))))
        }
    }
}

struct SavingsText: View {
    let item: QueueItem

    var body: some View {
        if let result = item.result, result.committed {
            // Two lines: the percentage over its bar. The byte amount is already
            // implied by the Original and Result columns, so it lives in the
            // tooltip and the VoiceOver label instead of a third line.
            VStack(alignment: .trailing, spacing: 5) {
                Text(Formatting.percent(result.fractionSaved))
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(result.bytesSaved > 0 ? AnyShapeStyle(.status(Theme.success)) : AnyShapeStyle(.secondary))
                SavingsBar(fraction: result.fractionSaved, width: 56)
            }
            .help("Saved \(Formatting.bytes(result.bytesSaved)) of \(Formatting.bytes(result.originalSize))")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Saved \(Formatting.bytes(result.bytesSaved)), \(Formatting.percent(result.fractionSaved))")
        } else if item.kind == .alreadyOptimal {
            Text("0%")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("No savings; already optimal")
        } else {
            Text("–").foregroundStyle(.tertiary).accessibilityLabel("Not yet optimized")
        }
    }
}
