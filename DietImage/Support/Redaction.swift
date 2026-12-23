import Foundation

/// Removes user-identifying paths from diagnostics. Logs and exported
/// diagnostics are redacted by default; the user can opt into full paths.
public enum Redaction {
    // Compiled once (NSRegularExpression is immutable and thread-safe); redaction
    // runs for every logged failure and engine line.
    private static let otherUsers = try? NSRegularExpression(pattern: #"/Users/[^/\s"']+"#)
    private static let volumes = try? NSRegularExpression(pattern: #"/Volumes/[^/\s"']+"#)
    private static let fileNames = try? NSRegularExpression(pattern: #"([~…]/(?:[^/\s"']+/)*)([^/\s"']+)(\.[A-Za-z0-9]{1,5})\b"#)

    public static func redact(_ text: String, homeDirectory: String = Formatting.realHomeDirectory()) -> String {
        var result = text
        if !homeDirectory.isEmpty {
            result = result.replacingOccurrences(of: homeDirectory, with: "~")
        }
        // /Users/<name>/ that is not ours (e.g. inside messages from engines).
        result = replace(otherUsers, in: result, with: "/Users/…")
        // /Volumes/<name>/ can reveal disk names.
        result = replace(volumes, in: result, with: "/Volumes/…")
        // File names: keep only the extension.
        return replace(fileNames, in: result, with: "$1•••$3")
    }

    private static func replace(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
