import Foundation

/// Reads the few EXIF facts Diet Image needs directly from TIFF structures
/// (orientation, thumbnail presence, copyright, artist) and writes a minimal
/// EXIF block containing only the values the metadata policy keeps.
public struct ExifSummary: Sendable, Hashable {
    public var orientation: Int?
    public var copyright: String?
    public var artist: String?
    public var hasThumbnail: Bool
    public var hasGPS: Bool
    public var hasCameraFields: Bool

    public init(orientation: Int? = nil, copyright: String? = nil, artist: String? = nil, hasThumbnail: Bool = false,
                hasGPS: Bool = false, hasCameraFields: Bool = false) {
        self.orientation = orientation
        self.copyright = copyright
        self.artist = artist
        self.hasThumbnail = hasThumbnail
        self.hasGPS = hasGPS
        self.hasCameraFields = hasCameraFields
    }

    /// Parses a TIFF-structured EXIF block (starting at the byte-order mark).
    public init?(tiff data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return nil }
        let little: Bool
        if bytes[0] == 0x49 && bytes[1] == 0x49 { little = true }
        else if bytes[0] == 0x4D && bytes[1] == 0x4D { little = false }
        else { return nil }

        func u16(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            return little ? Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
                : Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
        }
        func u32(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            let b = bytes[offset..<offset + 4].map(Int.init)
            return little ? b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24 : b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]
        }
        func ascii(count: Int, valueOffset: Int, entryOffset: Int) -> String? {
            let start = count <= 4 ? entryOffset + 8 : (u32(entryOffset + 8) ?? -1)
            guard start >= 0, count > 0, start + count <= bytes.count else { return nil }
            let raw = bytes[start..<start + count].prefix { $0 != 0 }
            let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }

        guard let ifd0 = u32(4), let count0 = u16(ifd0), count0 < 1000 else { return nil }
        var summary = ExifSummary()
        let cameraTags: Set<Int> = [0x010F, 0x0110, 0xA430, 0xA431, 0xA432, 0xA433, 0xA434, 0xA435]
        for index in 0..<count0 {
            let entry = ifd0 + 2 + index * 12
            guard let tag = u16(entry), let count = u32(entry + 4) else { break }
            switch tag {
            case 0x0112: summary.orientation = u16(entry + 8)
            case 0x8298: summary.copyright = ascii(count: count, valueOffset: 0, entryOffset: entry)
            case 0x013B: summary.artist = ascii(count: count, valueOffset: 0, entryOffset: entry)
            case 0x8825: summary.hasGPS = true
            case 0x8769: summary.hasCameraFields = true
            default: if cameraTags.contains(tag) { summary.hasCameraFields = true }
            }
        }
        if let next = u32(ifd0 + 2 + count0 * 12), next != 0 { summary.hasThumbnail = true }
        self = summary
    }

    /// Parses the payload of a JPEG APP1 Exif segment ("Exif\0\0" + TIFF).
    public init?(app1Payload payload: Data) {
        guard payload.count > 6, payload.starts(with: Array("Exif\0\0".utf8)) else { return nil }
        self.init(tiff: payload.dropFirst(6))
    }

    /// Builds a big-endian TIFF/EXIF block with only Orientation, Copyright and
    /// Artist (each optional). Returns nil when there is nothing to write.
    public static func minimalTIFF(orientation: Int?, copyright: String?, artist: String?) -> Data? {
        var entries: [(tag: UInt16, type: UInt16, count: UInt32, value: Data)] = []
        if let orientation, (1...8).contains(orientation), orientation != 1 {
            entries.append((0x0112, 3, 1, Data([UInt8(orientation >> 8), UInt8(orientation & 0xFF), 0, 0])))
        }
        if let artist, !artist.isEmpty {
            var value = Data(artist.utf8); value.append(0)
            entries.append((0x013B, 2, UInt32(value.count), value))
        }
        if let copyright, !copyright.isEmpty {
            var value = Data(copyright.utf8); value.append(0)
            entries.append((0x8298, 2, UInt32(value.count), value))
        }
        guard !entries.isEmpty else { return nil }
        entries.sort { $0.tag < $1.tag }

        func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

        var out = Data([0x4D, 0x4D, 0x00, 0x2A])
        out.append(contentsOf: be32(8))
        let ifdSize = 2 + entries.count * 12 + 4
        var dataOffset = UInt32(8 + ifdSize)
        var overflow = Data()
        out.append(contentsOf: be16(UInt16(entries.count)))
        for entry in entries {
            out.append(contentsOf: be16(entry.tag))
            out.append(contentsOf: be16(entry.type))
            out.append(contentsOf: be32(entry.count))
            if entry.value.count <= 4 {
                var padded = entry.value
                while padded.count < 4 { padded.append(0) }
                out.append(padded)
            } else {
                out.append(contentsOf: be32(dataOffset))
                overflow.append(entry.value)
                if entry.value.count % 2 == 1 { overflow.append(0) }
                dataOffset = UInt32(8 + ifdSize + overflow.count)
            }
        }
        out.append(contentsOf: be32(0))
        out.append(overflow)
        return out
    }

    /// Complete APP1 segment for a JPEG.
    public static func minimalJPEGSegment(orientation: Int?, copyright: String?, artist: String?) -> Data? {
        guard let tiff = minimalTIFF(orientation: orientation, copyright: copyright, artist: artist) else { return nil }
        var payload = Data("Exif\0\0".utf8)
        payload.append(tiff)
        return JPEGSegments.makeSegment(marker: 0xE1, payload: payload)
    }
}
