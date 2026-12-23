import Foundation

/// Sidebar/status filters for the queue.
public enum QueueFilter: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case all
    case processing
    case completed
    case warnings
    case failed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All Items"
        case .processing: "Processing"
        case .completed: "Completed"
        case .warnings: "Warnings"
        case .failed: "Failed"
        }
    }

    public var symbolName: String {
        switch self {
        case .all: "photo.on.rectangle.angled"
        case .processing: "hourglass"
        case .completed: "checkmark.circle"
        case .warnings: "exclamationmark.triangle"
        case .failed: "xmark.octagon"
        }
    }

    public func matches(_ kind: StateKind) -> Bool {
        switch self {
        case .all: true
        case .processing: kind == .waiting || kind.isActive
        case .completed: kind == .completed || kind == .alreadyOptimal
        case .warnings: kind == .warning || kind == .skipped
        case .failed: kind == .failed || kind == .cancelled
        }
    }
}

public enum QueueSortKey: String, Codable, Sendable, CaseIterable, Hashable {
    case queueOrder
    case name
    case status
    case format
    case originalSize
    case resultSize
    case savings
    case addedTime
}

/// Minimal, Sendable description of a queue row used for sorting, filtering,
/// summaries and reports — independent of any UI type.
public struct QueueRowSnapshot: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var order: Int
    public var fileName: String
    public var path: String
    public var format: ImageFormat?
    public var state: StateKind
    public var originalSize: Int64
    public var resultSize: Int64?
    public var bytesSaved: Int64
    public var fractionSaved: Double
    public var addedAt: Date
    public var wasLossy: Bool
    public var width: Int
    public var height: Int
    public var detail: String?
    public var outputPath: String?

    public init(id: UUID, order: Int, fileName: String, path: String, format: ImageFormat?, state: StateKind,
                originalSize: Int64, resultSize: Int64?, bytesSaved: Int64, fractionSaved: Double, addedAt: Date,
                wasLossy: Bool, width: Int = 0, height: Int = 0, detail: String? = nil, outputPath: String? = nil) {
        self.id = id
        self.order = order
        self.fileName = fileName
        self.path = path
        self.format = format
        self.state = state
        self.originalSize = originalSize
        self.resultSize = resultSize
        self.bytesSaved = bytesSaved
        self.fractionSaved = fractionSaved
        self.addedAt = addedAt
        self.wasLossy = wasLossy
        self.width = width
        self.height = height
        self.detail = detail
        self.outputPath = outputPath
    }
}

public enum QueueLogic {
    public static func filter(_ rows: [QueueRowSnapshot], filter: QueueFilter, search: String) -> [QueueRowSnapshot] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        return rows.filter { row in
            guard filter.matches(row.state) else { return false }
            guard !needle.isEmpty else { return true }
            return row.fileName.localizedCaseInsensitiveContains(needle)
                || (row.format?.displayName.localizedCaseInsensitiveContains(needle) ?? false)
                || row.state.title.localizedCaseInsensitiveContains(needle)
        }
    }

    public static func sort(_ rows: [QueueRowSnapshot], by key: QueueSortKey, ascending: Bool) -> [QueueRowSnapshot] {
        let sorted = rows.sorted { a, b in
            let ordered: Bool
            switch key {
            case .queueOrder: ordered = a.order < b.order
            case .name:
                let comparison = a.fileName.localizedStandardCompare(b.fileName)
                ordered = comparison == .orderedSame ? a.order < b.order : comparison == .orderedAscending
            case .status: ordered = a.state.sortRank == b.state.sortRank ? a.order < b.order : a.state.sortRank < b.state.sortRank
            case .format: ordered = (a.format?.displayName ?? "~") == (b.format?.displayName ?? "~")
                ? a.order < b.order : (a.format?.displayName ?? "~") < (b.format?.displayName ?? "~")
            case .originalSize: ordered = a.originalSize == b.originalSize ? a.order < b.order : a.originalSize < b.originalSize
            case .resultSize: ordered = (a.resultSize ?? .max) == (b.resultSize ?? .max) ? a.order < b.order
                : (a.resultSize ?? .max) < (b.resultSize ?? .max)
            case .savings: ordered = a.fractionSaved == b.fractionSaved ? a.order < b.order : a.fractionSaved < b.fractionSaved
            case .addedTime: ordered = a.addedAt == b.addedAt ? a.order < b.order : a.addedAt < b.addedAt
            }
            return ordered
        }
        return ascending ? sorted : sorted.reversed()
    }

    public struct Summary: Sendable, Hashable {
        public var total: Int = 0
        public var finished: Int = 0
        public var completed: Int = 0
        public var alreadyOptimal: Int = 0
        public var failed: Int = 0
        public var warnings: Int = 0
        public var skipped: Int = 0
        public var cancelled: Int = 0
        public var active: Int = 0
        public var waiting: Int = 0
        /// Sizes are only aggregated for items that finished; bytes are from disk.
        public var originalBytes: Int64 = 0
        public var optimizedBytes: Int64 = 0

        public init() {}

        public var savedBytes: Int64 { max(0, originalBytes - optimizedBytes) }
        public var fractionSaved: Double { originalBytes > 0 ? Double(savedBytes) / Double(originalBytes) : 0 }

        public mutating func add(_ row: QueueRowSnapshot) {
            apply(state: row.state, originalSize: row.originalSize, resultSize: row.resultSize, sign: 1)
        }
        public mutating func remove(_ row: QueueRowSnapshot) {
            apply(state: row.state, originalSize: row.originalSize, resultSize: row.resultSize, sign: -1)
        }

        /// Adds (sign 1) or removes (sign -1) one row. Takes only the fields it
        /// needs so per-event updates don't build a whole row snapshot.
        public mutating func apply(state: StateKind, originalSize: Int64, resultSize: Int64?, sign: Int) {
            total += sign
            var hasSizes = false
            switch state {
            case .waiting: waiting += sign
            case .analyzing, .optimizing, .writing: active += sign
            case .completed: completed += sign; finished += sign; hasSizes = true
            case .alreadyOptimal: alreadyOptimal += sign; finished += sign; hasSizes = true
            case .warning: warnings += sign; finished += sign; hasSizes = true
            case .failed: failed += sign; finished += sign
            case .skipped: skipped += sign; finished += sign
            case .cancelled: cancelled += sign; finished += sign
            }
            if hasSizes, let resultSize {
                originalBytes += Int64(sign) * originalSize
                optimizedBytes += Int64(sign) * resultSize
            }
        }
    }

    public static func summarize(_ rows: [QueueRowSnapshot]) -> Summary {
        var summary = Summary()
        rows.forEach { summary.add($0) }
        return summary
    }
}
