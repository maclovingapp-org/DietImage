import Foundation
import DietImageKit
import Observation

/// One row in the queue. Observable per item, so a state change re-renders
/// only that row — never the whole table.
@MainActor
@Observable
final class QueueItem: Identifiable {
    let id = UUID()
    let url: URL
    let fileName: String
    let parentDisplay: String
    let addedAt: Date
    let identity: FileIdentity
    let relativeDirectory: String
    let rootURL: URL?
    var originalSize: Int64
    var order: Int
    var analysis: ImageAnalysis?
    var state: ItemState = .waiting
    var batchID: UUID?
    /// True once a lossy result was committed in the current batch.
    var lossyAppliedInBatch = false
    /// Incremented when the item's files change so previews reload.
    var revision = 0

    init(url: URL, identity: FileIdentity, size: Int64, relativeDirectory: String, rootURL: URL?, order: Int) {
        self.url = url
        self.fileName = url.lastPathComponent
        self.parentDisplay = Formatting.abbreviatedLocation(of: url)
        self.addedAt = Date()
        self.identity = identity
        self.relativeDirectory = relativeDirectory
        self.rootURL = rootURL
        self.originalSize = size
        self.order = order
    }

    var format: ImageFormat? { analysis?.format ?? ImageFormat.guess(fromExtension: url.pathExtension) }
    var result: OptimizationResult? { state.result }
    var kind: StateKind { state.kind }

    /// The file a user most likely means when revealing, copying or dragging:
    /// the optimized output if one was written, else the original.
    var primaryURL: URL {
        if let result, result.committed { return result.outputURL }
        return url
    }

    var resultSize: Int64? {
        guard let result else { return nil }
        return result.committed ? result.finalSize : result.originalSize
    }

    var bytesSaved: Int64 { result?.bytesSaved ?? 0 }
    var fractionSaved: Double { result?.fractionSaved ?? 0 }
    var wasLossy: Bool { result?.wasLossy ?? false }

    var statusDetail: String? {
        switch state {
        case .waiting:
            return nil
        case .processing(let stage):
            if case .optimizing(_, let step, let total) = stage, total > 1 { return "\(stage.title) · step \(step) of \(total)" }
            return stage.title
        case .completed(let result):
            return result.selectedCandidate?.label
        case .alreadyOptimal:
            return "No smaller valid version found"
        case .skipped(let reason):
            return reason.message
        case .cancelled:
            return "Stopped before completion"
        case .warning(let result):
            return result.warnings.first?.message
        case .failed(let failure):
            return failure.message
        }
    }

    /// Accessible, color-independent status description.
    var accessibilityStatus: String {
        var parts = [kind.title]
        if let detail = statusDetail { parts.append(detail) }
        if let result, result.committed, result.bytesSaved > 0 {
            parts.append("saved \(Formatting.bytes(result.bytesSaved)), \(Formatting.percent(result.fractionSaved))")
        }
        return parts.joined(separator: ", ")
    }

    /// Size counted in the queue totals (the result's view of the original once finished).
    var summaryOriginalSize: Int64 { result?.originalSize ?? originalSize }

    var snapshot: QueueRowSnapshot {
        QueueRowSnapshot(id: id, order: order, fileName: fileName, path: url.path(percentEncoded: false), format: format,
                         state: kind, originalSize: result?.originalSize ?? originalSize, resultSize: resultSize,
                         bytesSaved: bytesSaved, fractionSaved: fractionSaved, addedAt: addedAt, wasLossy: wasLossy,
                         width: analysis?.pixelWidth ?? 0, height: analysis?.pixelHeight ?? 0, detail: statusDetail,
                         outputPath: result?.committed == true ? result?.outputURL.path(percentEncoded: false) : nil)
    }
}
