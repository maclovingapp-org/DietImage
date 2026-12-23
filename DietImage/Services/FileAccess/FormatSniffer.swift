import Foundation

/// Detects image formats from file content. Extensions are only a hint used to
/// report mismatches ("photo.png is actually a JPEG").
public enum FormatSniffer {
    public enum Outcome: Sendable, Hashable {
        case format(ImageFormat)
        case unsupported(String)
    }

    public static let headerLength = 4096

    public static func sniff(url: URL) -> Outcome {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unsupported("unreadable") }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: headerLength)) ?? Data()
        return sniff(data: data)
    }

    public static func sniff(data: Data) -> Outcome {
        let bytes = [UInt8](data.prefix(headerLength))
        guard bytes.count >= 4 else { return .unsupported("empty or truncated file") }

        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return .format(.jpeg) }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .format(.png) }
        if bytes.count >= 6, bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) {
            return .format(.gif)
        }
        if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return .format(.webp)
        }
        if bytes.starts(with: [0x49, 0x49, 0x2A, 0x00]) || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return .format(.tiff)
        }
        if bytes.starts(with: [0x49, 0x49, 0x2B, 0x00]) || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2B]) {
            return .unsupported("BigTIFF")
        }
        // JPEG XL: a bare codestream (FF 0A) or the ISO BMFF container ("JXL " box).
        if bytes.starts(with: [0xFF, 0x0A]) { return .format(.jxl) }
        if bytes.count >= 12, bytes.starts(with: [0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A]) {
            return .format(.jxl)
        }
        if let isobmff = sniffISOBMFF(bytes) { return isobmff }
        if bytes.starts(with: [0x1F, 0x8B]) { return .unsupported("compressed (gzip/SVGZ) data") }
        if looksLikeSVG(bytes) { return .format(.svg) }
        return .unsupported("unrecognized content")
    }

    /// AVIF / HEIC detection from the `ftyp` box's major and compatible brands.
    static func sniffISOBMFF(_ bytes: [UInt8]) -> Outcome? {
        guard bytes.count >= 16, Array(bytes[4..<8]) == Array("ftyp".utf8) else { return nil }
        let boxSize = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
        let end = min(bytes.count, max(16, boxSize))
        var brands: [String] = []
        brands.append(String(decoding: bytes[8..<12], as: UTF8.self))
        var offset = 16
        while offset + 4 <= end {
            brands.append(String(decoding: bytes[offset..<offset + 4], as: UTF8.self))
            offset += 4
        }
        let avif: Set<String> = ["avif", "avis"]
        let heic: Set<String> = ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs"]
        if brands.contains(where: avif.contains) { return .format(.avif) }
        if brands.contains(where: heic.contains) { return .format(.heic) }
        if brands.contains("mif1") || brands.contains("msf1") { return .format(.heic) }
        return .unsupported("ISO media file that is not AVIF or HEIF")
    }

    static func looksLikeSVG(_ bytes: [UInt8]) -> Bool {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lowered = text.lowercased()
        guard let svgRange = lowered.range(of: "<svg") else { return false }
        // Everything before <svg must be prolog: whitespace, XML declaration,
        // comments, processing instructions or a DOCTYPE.
        let prolog = lowered[..<svgRange.lowerBound]
        var remainder = Substring(prolog)
        while true {
            remainder = remainder.drop(while: { $0.isWhitespace })
            if remainder.isEmpty { return true }
            if remainder.hasPrefix("<?") {
                guard let end = remainder.range(of: "?>") else { return false }
                remainder = remainder[end.upperBound...]
            } else if remainder.hasPrefix("<!--") {
                guard let end = remainder.range(of: "-->") else { return false }
                remainder = remainder[end.upperBound...]
            } else if remainder.hasPrefix("<!doctype") {
                guard let end = remainder.range(of: ">") else { return false }
                remainder = remainder[end.upperBound...]
            } else {
                return false
            }
        }
    }

    /// True when the extension disagrees with the detected content.
    public static func extensionMismatch(url: URL, detected: ImageFormat) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        return !detected.knownExtensions.contains(ext)
    }
}
