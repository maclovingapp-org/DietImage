import Foundation
import zlib

/// PNG chunk-level parsing and filtering. Used for analysis, for mapping the
/// metadata policy onto chunk keep-lists passed to the PNG engine, and for the
/// frame-preserving metadata filter applied to animated PNG.
public struct PNGChunks: Sendable {
    public struct Chunk: Sendable, Hashable {
        public var type: String
        public var offset: Int
        public var dataLength: Int
        public var data: Data

        public var isCritical: Bool { type.first?.isUppercase ?? false }
        public var totalLength: Int { dataLength + 12 }
    }

    public static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public var chunks: [Chunk]
    public var isAnimated: Bool { chunks.contains { $0.type == "acTL" } }
    public var isInterlaced: Bool {
        guard let header = chunks.first(where: { $0.type == "IHDR" }), header.data.count >= 13 else { return false }
        return header.data[header.data.startIndex + 12] != 0
    }

    public enum ParseError: Error, Sendable { case notPNG, truncated, badCRC(String) }

    /// Parses in place: the file isn't copied, and chunk payloads (including
    /// large IDAT data) are slices of `data`, so index them from `startIndex`.
    public init(data: Data, verifyCRC: Bool = false) throws {
        self = try data.withUnsafeBytes { raw in
            try PNGChunks(bytes: raw.bindMemory(to: UInt8.self), data: data, verifyCRC: verifyCRC)
        }
    }

    private init(bytes: UnsafeBufferPointer<UInt8>, data: Data, verifyCRC: Bool) throws {
        guard bytes.count >= 8, bytes.prefix(8).elementsEqual(PNGChunks.signature) else { throw ParseError.notPNG }
        var chunks: [Chunk] = []
        var index = 8
        while index + 12 <= bytes.count {
            let length = Int(bytes[index]) << 24 | Int(bytes[index + 1]) << 16 | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 0, length <= 0x7FFF_FFFF, index + 12 + length <= bytes.count else { throw ParseError.truncated }
            let type = String(decoding: bytes[(index + 4)..<(index + 8)], as: UTF8.self)
            let chunkData = data[(data.startIndex + index + 8)..<(data.startIndex + index + 8 + length)]
            if verifyCRC {
                var crc = crc32(0, nil, 0)
                let covered = UnsafeBufferPointer(rebasing: bytes[(index + 4)..<(index + 8 + length)])
                crc = crc32(crc, covered.baseAddress, uInt(covered.count))
                let stored = UInt(bytes[index + 8 + length]) << 24 | UInt(bytes[index + 9 + length]) << 16
                    | UInt(bytes[index + 10 + length]) << 8 | UInt(bytes[index + 11 + length])
                guard crc == stored else { throw ParseError.badCRC(type) }
            }
            chunks.append(Chunk(type: type, offset: index, dataLength: length, data: chunkData))
            index += 12 + length
            if type == "IEND" { break }
        }
        guard chunks.last?.type == "IEND" else { throw ParseError.truncated }
        self.chunks = chunks
    }

    /// Text keyword of a tEXt/zTXt/iTXt chunk.
    public static func textKeyword(_ chunk: Chunk) -> String? {
        guard ["tEXt", "zTXt", "iTXt"].contains(chunk.type) else { return nil }
        let keyword = chunk.data.prefix { $0 != 0 }
        return String(decoding: keyword, as: UTF8.self)
    }

    public static let colorChunks: Set<String> = ["iCCP", "sRGB", "gAMA", "cHRM", "cICP", "mDCv", "cLLi", "sBIT"]
    public static let copyrightKeywords: Set<String> = ["copyright", "author", "artist", "creator", "disclaimer", "legal"]

    /// Ancillary chunk types to keep for a metadata policy. tRNS and animation
    /// control chunks are always kept by callers.
    public static func keepList(for policy: MetadataPolicy) -> [String] {
        var keep: [String] = []
        // Color chunks are always kept here; a redundant sRGB profile is replaced
        // separately (and verified) by `replacingICCWithSRGBChunk`.
        keep += ["iCCP", "sRGB", "gAMA", "cHRM", "cICP", "mDCv", "cLLi", "sBIT"]
        keep.append("pHYs")
        if policy.pngAncillary == .keepAll { keep += ["bKGD", "hIST", "sPLT", "oFFs", "pCAL", "sCAL", "sTER"] }
        if policy.keeps(.commentsAndHistory) && policy.keeps(.copyrightAndAuthorship) {
            keep += ["tEXt", "zTXt", "iTXt"]
        }
        if policy.keeps(.commentsAndHistory) { keep.append("tIME") }
        if policy.keeps(.location) && policy.keeps(.cameraDetails) && policy.keeps(.copyrightAndAuthorship) {
            keep.append("eXIf")
        }
        return keep
    }

    /// Text keywords to keep individually when text chunks are otherwise removed.
    public static func keptTextKeywords(for policy: MetadataPolicy) -> [String] {
        guard !(policy.keeps(.commentsAndHistory) && policy.keeps(.copyrightAndAuthorship)) else { return [] }
        if policy.keeps(.copyrightAndAuthorship) { return ["Copyright", "Author", "Artist", "Creator", "Disclaimer", "Legal"] }
        if policy.keeps(.commentsAndHistory) { return ["Comment", "Description", "Title", "Software", "Source", "Warning"] }
        return []
    }

    /// Rebuilds the file keeping critical chunks, animation chunks, tRNS and
    /// the allowed ancillary chunks. Image and frame data are byte-identical.
    public func filtered(keeping keep: Set<String>, textKeywords: Set<String>, from original: Data) -> Data {
        let animationChunks: Set<String> = ["acTL", "fcTL", "fdAT"]
        let lowerKeywords = Set(textKeywords.map { $0.lowercased() })
        var output = Data(PNGChunks.signature)
        for chunk in chunks {
            var include = chunk.isCritical || chunk.type == "tRNS" || animationChunks.contains(chunk.type)
                || keep.contains(chunk.type)
            if !include, let keyword = Self.textKeyword(chunk), lowerKeywords.contains(keyword.lowercased()) {
                include = true
            }
            if include { output.append(original.subdata(in: chunk.offset..<(chunk.offset + chunk.totalLength))) }
        }
        return output
    }

    /// Replaces an embedded iCCP profile with the 1-byte sRGB chunk (perceptual
    /// intent). Callers must only use this when the profile is sRGB and must
    /// validate rendering afterwards.
    public func replacingICCWithSRGBChunk(from original: Data) -> Data? {
        guard chunks.contains(where: { $0.type == "iCCP" }), !chunks.contains(where: { $0.type == "sRGB" }) else { return nil }
        var output = Data(PNGChunks.signature)
        for chunk in chunks {
            if chunk.type == "iCCP" {
                output.append(Self.makeChunk(type: "sRGB", data: Data([0])))
                continue
            }
            if chunk.type == "gAMA" || chunk.type == "cHRM" { continue }
            output.append(original.subdata(in: chunk.offset..<(chunk.offset + chunk.totalLength)))
        }
        return output
    }

    public static func makeChunk(type: String, data: Data) -> Data {
        var chunk = Data()
        let length = UInt32(data.count)
        chunk.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        var body = Data(type.utf8)
        body.append(data)
        chunk.append(body)
        let crc = body.withUnsafeBytes { buffer in
            crc32(crc32(0, nil, 0), buffer.bindMemory(to: UInt8.self).baseAddress, uInt(buffer.count))
        }
        chunk.append(contentsOf: [UInt8((crc >> 24) & 0xFF), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
        return chunk
    }

    /// Metadata categories present in the chunk list.
    public var presentCategories: Set<MetadataCategory> {
        var result = Set<MetadataCategory>()
        for chunk in chunks {
            switch chunk.type {
            case "eXIf":
                result.insert(.cameraDetails)
                if let summary = ExifSummary(tiff: chunk.data) {
                    if summary.hasGPS { result.insert(.location) }
                    if summary.copyright != nil || summary.artist != nil { result.insert(.copyrightAndAuthorship) }
                }
            case "tIME": result.insert(.commentsAndHistory)
            case "tEXt", "zTXt", "iTXt":
                let keyword = (Self.textKeyword(chunk) ?? "").lowercased()
                if Self.copyrightKeywords.contains(keyword) { result.insert(.copyrightAndAuthorship) }
                else if keyword == "xml:com.adobe.xmp" {
                    let text = String(decoding: chunk.data, as: UTF8.self)
                    if text.contains("GPS") { result.insert(.location) }
                    if text.contains("dc:rights") || text.contains("dc:creator") { result.insert(.copyrightAndAuthorship) }
                    result.insert(.commentsAndHistory)
                } else { result.insert(.commentsAndHistory) }
            default: break
            }
        }
        return result
    }
}
