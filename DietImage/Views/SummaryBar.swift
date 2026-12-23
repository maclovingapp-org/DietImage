import DietImageKit
import SwiftUI

/// Bottom summary: counts, aggregate sizes from disk, savings, elapsed time,
/// run state and the current resource mode.
struct SummaryBar: View {
    @Environment(AppModel.self) private var model
    @State private var showResources = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(compact: false)
            content(compact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.body)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        // The queue scrolls under this bar; the card's own fill hides the rows.
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Batch summary")
    }

    @ViewBuilder
    private func content(compact: Bool) -> some View {
        let queue = model.queue
        let summary = queue.summary
        HStack(spacing: compact ? 10 : 14) {
            runStateCapsule(queue.runState, active: summary.active)

            Text(compact ? "\(Formatting.count(summary.finished))/\(Formatting.count(summary.total))"
                 : "\(Formatting.count(summary.finished)) of \(Formatting.count(summary.total)) finished")
                .monospacedDigit()
                .accessibilityIdentifier("summary.count")

            if summary.originalBytes > 0 && !compact {
                Divider().frame(height: 14)
                HStack(spacing: 5) {
                    Text(Formatting.bytes(summary.originalBytes)).monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.subheadline).foregroundStyle(.tertiary)
                    Text(Formatting.bytes(summary.optimizedBytes)).monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Original \(Formatting.bytes(summary.originalBytes)), optimized \(Formatting.bytes(summary.optimizedBytes))")
            }
            if summary.originalBytes > 0 {
                Text(compact ? "−\(Formatting.percent(summary.fractionSaved))"
                     : "Saved \(Formatting.bytes(summary.savedBytes)) (\(Formatting.percent(summary.fractionSaved)))")
                    .monospacedDigit()
                    .fontWeight(.semibold)
                    .foregroundStyle(summary.savedBytes > 0 ? Theme.success : .secondary)
                    .accessibilityIdentifier("summary.saved")
            }

            if summary.failed > 0 {
                Label("\(summary.failed) failed", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(Theme.failure)
                    .labelStyle(.titleAndIcon)
                    .fixedSize()
            }

            Spacer(minLength: 8)

            // One click to clear everything that finished successfully (files on
            // disk are untouched; failed items stay so they can be retried).
            if queue.flags.hasSucceeded {
                Button {
                    model.ui.selection.subtract(queue.clearFinished())
                } label: {
                    Label(compact ? "Clear" : "Clear Finished", systemImage: "checkmark.circle.badge.xmark")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .help("Remove finished images from the list (⌥⌘K). Files are not deleted.")
                .accessibilityIdentifier("summary.clearFinished")
            }

            if !queue.scans.isEmpty {
                ScanStatusView(scans: queue.scans)
            }

            ElapsedView(queue: queue)

            Button {
                showResources.toggle()
            } label: {
                Label(resourceLabel(compact: compact), systemImage: resourceSymbol)
                    .monospacedDigit()
            }
            .buttonStyle(.borderless)
            .help(queue.resourcePolicy.explanation)
            .accessibilityLabel("Resource mode: \(queue.resourcePolicy.explanation)")
            .popover(isPresented: $showResources) { ResourcePopover().environment(model) }
        }
    }

    private var resourceSymbol: String {
        switch model.queue.resourcePolicy.mode {
        case .normal, .manual: "cpu"
        case .lowPower: "battery.25"
        case .thermalReduced, .thermalPaused: "thermometer.medium"
        case .memoryReduced: "memorychip"
        case .background: "moon"
        }
    }

    /// "4 at a time" says what the number means; narrow windows use "4×".
    private func resourceLabel(compact: Bool) -> String {
        let policy = model.queue.resourcePolicy
        if policy.isPaused { return "Paused" }
        return compact ? "\(policy.maxConcurrentJobs)×" : "\(policy.maxConcurrentJobs) at a time"
    }

    @ViewBuilder
    private func runStateCapsule(_ state: QueueRunState, active: Int) -> some View {
        let (title, symbol, tint): (String, String, Color) = switch state {
        case .running: (active > 0 ? "Optimizing" : "Running", "bolt.fill", .accentColor)
        case .paused: ("Paused", "pause.fill", Theme.warning)
        case .idle: (model.queue.summary.total > 0 ? "Idle" : "Ready", "circle", .secondary)
        }
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .studioGlass()
            .accessibilityLabel("Queue state: \(title)")
            .accessibilityIdentifier("summary.state")
    }
}

/// Elapsed time; ticks only while the queue is running (no idle timers).
private struct ElapsedView: View {
    let queue: QueueStore

    var body: some View {
        if queue.runState == .running {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                label(queue.elapsed(at: context.date))
            }
        } else if queue.elapsed(at: Date()) >= 1 {
            label(queue.elapsed(at: Date()))
        }
    }

    private func label(_ seconds: TimeInterval) -> some View {
        Label(Formatting.elapsed(seconds), systemImage: "timer")
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .accessibilityLabel("Elapsed \(Formatting.duration(seconds))")
    }
}

private struct ScanStatusView: View {
    let scans: [ScanActivity]

    var body: some View {
        let found = scans.reduce(0) { $0 + $1.filesFound }
        let folders = scans.reduce(0) { $0 + $1.foldersVisited }
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Scanning \(scans.first?.rootName ?? "")\(scans.count > 1 ? " +\(scans.count - 1)" : "") · \(Formatting.count(found)) images in \(Formatting.count(folders)) folders")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scanning folders: \(found) images found so far")
        .accessibilityIdentifier("summary.scanning")
    }
}

private struct ResourcePopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let policy = model.queue.resourcePolicy
        let conditions = model.queue.resources.conditions
        VStack(alignment: .leading, spacing: 10) {
            Text("Resource Mode").font(.headline)
            Text(policy.explanation)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow { Text("Parallel jobs").foregroundStyle(.secondary); Text("\(policy.maxConcurrentJobs)") }
                GridRow { Text("Memory budget").foregroundStyle(.secondary); Text(Formatting.bytes(policy.memoryBudgetBytes)) }
                GridRow { Text("Low Power Mode").foregroundStyle(.secondary); Text(conditions.lowPowerMode ? "On" : "Off") }
                GridRow { Text("Thermal state").foregroundStyle(.secondary); Text(thermalText(conditions.thermalState)) }
                GridRow { Text("Processors").foregroundStyle(.secondary); Text("\(conditions.activeProcessorCount)") }
            }
            .font(.body)
            Text("Diet Image adjusts automatically. Set a fixed limit in Settings ▸ Advanced.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 300)
    }

    private func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Normal"
        case .fair: "Warm"
        case .serious: "Hot"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }
}
