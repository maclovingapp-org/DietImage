import Foundation

/// Readable CSV / JSON batch reports built from queue snapshots. Sizes come
/// from the filesystem-derived results; nothing is estimated.
public enum ReportExporter {
    public enum Format: String, Sendable, CaseIterable {
        case csv
        case json
    }

    public struct Options: Sendable {
        public var includeFullPaths: Bool
        public var presetName: String
        public var outputMode: OutputMode
        public var generatedAt: Date

        public init(includeFullPaths: Bool = false, presetName: String, outputMode: OutputMode, generatedAt: Date = Date()) {
            self.includeFullPaths = includeFullPaths
            self.presetName = presetName
            self.outputMode = outputMode
            self.generatedAt = generatedAt
        }
    }

    public static func csv(_ rows: [QueueRowSnapshot], options: Options) -> String {
        var lines = ["File,Location,Format,Width,Height,Status,Original Bytes,Result Bytes,Saved Bytes,Saved Percent,Lossy,Detail"]
        for row in rows {
            let location = options.includeFullPaths ? row.path : Formatting.abbreviatePath((row.path as NSString).deletingLastPathComponent)
            let fields: [String] = [
                row.fileName, location, row.format?.displayName ?? "", row.width > 0 ? String(row.width) : "",
                row.height > 0 ? String(row.height) : "", row.state.title, String(row.originalSize),
                row.resultSize.map(String.init) ?? "", String(row.bytesSaved),
                String(format: "%.2f", row.fractionSaved * 100), row.wasLossy ? "yes" : "no", row.detail ?? "",
            ]
            lines.append(fields.map(escapeCSV).joined(separator: ","))
        }
        let summary = QueueLogic.summarize(rows)
        lines.append("")
        lines.append("Total,,,,,\(summary.finished) of \(summary.total) finished,\(summary.originalBytes),"
            + "\(summary.optimizedBytes),\(summary.savedBytes),\(String(format: "%.2f", summary.fractionSaved * 100)),,")
        return lines.joined(separator: "\n") + "\n"
    }

    static func escapeCSV(_ field: String) -> String {
        var value = field
        // Neutralize spreadsheet formula injection.
        if let first = value.first, "=+-@".contains(first) { value = "'" + value }
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    public struct JSONReport: Codable, Sendable {
        public struct Item: Codable, Sendable {
            public var file: String
            public var location: String
            public var format: String?
            public var width: Int?
            public var height: Int?
            public var status: String
            public var originalBytes: Int64
            public var resultBytes: Int64?
            public var savedBytes: Int64
            public var savedPercent: Double
            public var lossy: Bool
            public var detail: String?
            public var output: String?
        }

        public var generator: String
        public var generatedAt: Date
        public var preset: String
        public var outputMode: String
        public var totalItems: Int
        public var finishedItems: Int
        public var originalBytes: Int64
        public var optimizedBytes: Int64
        public var savedBytes: Int64
        public var items: [Item]
    }

    public static func jsonReport(_ rows: [QueueRowSnapshot], options: Options, version: String) -> JSONReport {
        let summary = QueueLogic.summarize(rows)
        let items = rows.map { row in
            JSONReport.Item(
                file: row.fileName,
                location: options.includeFullPaths ? row.path : Formatting.abbreviatePath((row.path as NSString).deletingLastPathComponent),
                format: row.format?.displayName, width: row.width > 0 ? row.width : nil,
                height: row.height > 0 ? row.height : nil, status: row.state.rawValue, originalBytes: row.originalSize,
                resultBytes: row.resultSize, savedBytes: row.bytesSaved,
                savedPercent: (row.fractionSaved * 10000).rounded() / 100, lossy: row.wasLossy, detail: row.detail,
                output: options.includeFullPaths ? row.outputPath : row.outputPath.map { ($0 as NSString).lastPathComponent })
        }
        return JSONReport(generator: "Diet Image \(version)", generatedAt: options.generatedAt, preset: options.presetName,
                          outputMode: options.outputMode.rawValue, totalItems: summary.total,
                          finishedItems: summary.finished, originalBytes: summary.originalBytes,
                          optimizedBytes: summary.optimizedBytes, savedBytes: summary.savedBytes, items: items)
    }

    public static func json(_ rows: [QueueRowSnapshot], options: Options, version: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(jsonReport(rows, options: options, version: version))
    }
}
