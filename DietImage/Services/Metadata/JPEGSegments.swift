import Foundation

/// Minimal, bounds-checked JPEG marker parser. It never decodes pixels; it is
/// used to classify metadata segments, detect data appended after the image
/// (HDR gain maps, MPF secondary images), compare entropy-coded data between
/// files, and insert small synthesized segments.
public struct JPEGSegments: Sendable {
    public struct Segment: Sendable, Hashable {
        public var marker: UInt8
        /// Offset of the 0xFF marker byte.
        public var offset: Int
        /// Total length including marker and length bytes.
        public var length: Int
        /// Payload (after the 2 length bytes). Empty for standalone markers.
        public var payload: Data

        public var kind: Kind { Kind(marker: marker, payload: payload) }
    }

    public enum Kind: Sendable, Hashable {
        case jfif, exif, xmp, extendedXMP, iccProfile, mpf, photoshopIRB, adobe, comment
        case otherApplication(UInt8)
        case structural

        init(marker: UInt8, payload: Data) {
            func hasPrefix(_ text: String) -> Bool { payload.starts(with: Array(text.utf8)) }
            switch marker {
            case 0xE0: self = hasPrefix("JFIF\0") || hasPrefix("JFXX\0") ? .jfif : .otherApplication(marker)
            case 0xE1:
                if hasPrefix("Exif\0") { self = .exif }
                else if hasPrefix("http://ns.adobe.com/xap/1.0/\0") { self = .xmp }
                else if hasPrefix("http://ns.adobe.com/xmp/extension/\0") { self = .extendedXMP }
                else { self = .otherApplication(marker) }
            case 0xE2:
                if hasPrefix("ICC_PROFILE\0") { self = .iccProfile }
                else if hasPrefix("MPF\0") { self = .mpf }
                else { self = .otherApplication(marker) }
            case 0xED: self = hasPrefix("Photoshop 3.0\0") ? .photoshopIRB : .otherApplication(marker)
            case 0xEE: self = hasPrefix("Adobe") ? .adobe : .otherApplication(marker)
            case 0xFE: self = .comment
            case 0xE3...0xEF: self = .otherApplication(marker)
            default: self = .structural
            }
        }
    }

    public var segments: [Segment]
    /// Offset of the first SOS marker.
    public var scanOffset: Int
    /// Offset just past the EOI marker of the primary image.
    public var endOfImage: Int
    public var totalLength: Int
    public var isProgressive: Bool
    public var componentCount: Int

    public var hasTrailingData: Bool { endOfImage < totalLength && trailingBytesAreMeaningful }
    private var trailingBytesAreMeaningful = false

    public var hasMultiPictureFormat: Bool { segments.contains { $0.kind == .mpf } }

    public enum ParseError: Error, Sendable { case notJPEG, truncated, malformed }

    /// Parses in place: the (often memory-mapped) file isn't copied; only the
    /// small marker-segment payloads are.
    public init(data: Data) throws {
        self = try data.withUnsafeBytes { raw in try JPEGSegments(bytes: raw.bindMemory(to: UInt8.self)) }
    }

    private init(bytes: UnsafeBufferPointer<UInt8>) throws {
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { throw ParseError.notJPEG }
        var segments: [Segment] = []
        var index = 2
        var scanOffset = -1
        var progressive = false
        var components = 0
        while index < bytes.count {
            guard bytes[index] == 0xFF else { throw ParseError.malformed }
            // Skip fill bytes.
            var markerIndex = index + 1
            while markerIndex < bytes.count, bytes[markerIndex] == 0xFF { markerIndex += 1 }
            guard markerIndex < bytes.count else { throw ParseError.truncated }
            let marker = bytes[markerIndex]
            let start = markerIndex - 1
            if marker == 0xD8 || (0xD0...0xD7).contains(marker) || marker == 0x01 {
                segments.append(Segment(marker: marker, offset: start, length: 2, payload: Data()))
                index = markerIndex + 1
                continue
            }
            if marker == 0xD9 {
                throw ParseError.malformed
            }
            guard markerIndex + 2 < bytes.count else { throw ParseError.truncated }
            let length = Int(bytes[markerIndex + 1]) << 8 | Int(bytes[markerIndex + 2])
            guard length >= 2, markerIndex + 1 + length <= bytes.count else { throw ParseError.truncated }
            let payload = Data(bytes[(markerIndex + 3)..<(markerIndex + 1 + length)])
            segments.append(Segment(marker: marker, offset: start, length: 2 + length, payload: payload))
            if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
                if [0xC2, 0xC6, 0xCA, 0xCE].contains(marker) { progressive = true }
                if payload.count >= 6 { components = Int(payload[payload.startIndex + 5]) }
            }
            index = markerIndex + 1 + length
            if marker == 0xDA {
                scanOffset = start
                break
            }
        }
        guard scanOffset >= 0 else { throw ParseError.truncated }
        // Find the EOI of the primary image by walking entropy-coded data.
        var cursor = index
        var eoi = -1
        while cursor + 1 < bytes.count {
            if bytes[cursor] == 0xFF {
                let next = bytes[cursor + 1]
                if next == 0x00 || (0xD0...0xD7).contains(next) || next == 0xFF {
                    cursor += next == 0xFF ? 1 : 2
                    continue
                }
                if next == 0xD9 {
                    eoi = cursor + 2
                    break
                }
                // Another marker between scans (progressive: DHT, SOS, DRI...).
                guard cursor + 3 < bytes.count else { throw ParseError.truncated }
                let length = Int(bytes[cursor + 2]) << 8 | Int(bytes[cursor + 3])
                guard length >= 2 else { throw ParseError.malformed }
                cursor += 2 + length
                continue
            }
            cursor += 1
        }
        guard eoi > 0 else { throw ParseError.truncated }
        self.segments = segments
        self.scanOffset = scanOffset
        self.endOfImage = eoi
        self.totalLength = bytes.count
        self.isProgressive = progressive
        self.componentCount = components
        // Trailing padding (zeros / 0xFF) is not meaningful data.
        let trailing = bytes[eoi...]
        self.trailingBytesAreMeaningful = trailing.contains { $0 != 0x00 && $0 != 0xFF }
    }

    public func segments(of kind: Kind) -> [Segment] { segments.filter { $0.kind == kind } }

    /// Entropy-coded data plus scan headers: everything from the first SOS to
    /// EOI. Two files with equal scan data encode identical pixels.
    public static func scanData(of data: Data) throws -> Data {
        let parsed = try JPEGSegments(data: data)
        return data.subdata(in: parsed.scanOffset..<parsed.endOfImage)
    }

    /// Returns `data` with `newSegments` inserted after SOI and any JFIF APP0,
    /// and with segments whose kind is in `removing` dropped.
    public static func rewrite(_ data: Data, inserting newSegments: [Data], removing: Set<Kind>) throws -> Data {
        let parsed = try JPEGSegments(data: data)
        var output = Data()
        output.reserveCapacity(data.count + newSegments.reduce(0) { $0 + $1.count })
        output.append(contentsOf: [0xFF, 0xD8])
        var inserted = false
        for segment in parsed.segments where segment.marker != 0xD8 {
            if segment.marker == 0xDA { break }
            if !inserted && segment.kind != .jfif {
                newSegments.forEach { output.append($0) }
                inserted = true
            }
            if removing.contains(segment.kind) { continue }
            output.append(data.subdata(in: segment.offset..<(segment.offset + segment.length)))
        }
        if !inserted { newSegments.forEach { output.append($0) } }
        output.append(data.subdata(in: parsed.scanOffset..<parsed.endOfImage))
        return output
    }

    /// Builds an APPn segment (marker + length + payload).
    public static func makeSegment(marker: UInt8, payload: Data) -> Data? {
        guard payload.count + 2 <= 0xFFFF else { return nil }
        var segment = Data([0xFF, marker])
        let length = payload.count + 2
        segment.append(UInt8(length >> 8))
        segment.append(UInt8(length & 0xFF))
        segment.append(payload)
        return segment
    }
}
