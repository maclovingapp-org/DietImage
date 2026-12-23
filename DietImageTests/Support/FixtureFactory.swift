import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Deterministic, repository-owned test images. Everything is generated from
/// code (seeded noise, gradients, shapes) so no third-party images are needed.
/// Shared by the unit/integration tests and `Scripts/generate_fixtures.sh`.
enum FixtureFactory {
    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        mutating func unit() -> Double { Double(next() % 1_000_000) / 1_000_000 }
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// A photo-like image: gradients, soft shapes and seeded noise.
    static func photo(width: Int, height: Int, seed: UInt64 = 1, space: CGColorSpace = sRGB, alpha: Bool = false) -> CGImage {
        var rng = Rng(state: seed)
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: info)!
        if alpha { context.clear(CGRect(x: 0, y: 0, width: width, height: height)) }
        let colors = [CGColor(srgbRed: 0.2, green: 0.45, blue: 0.7, alpha: 1), CGColor(srgbRed: 0.95, green: 0.8, blue: 0.55, alpha: 1)]
        let gradient = CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: [0, 1])!
        if alpha {
            context.addEllipse(in: CGRect(x: width / 10, y: height / 10, width: width * 8 / 10, height: height * 8 / 10))
            context.clip()
        }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        for _ in 0..<24 {
            let w = CGFloat(rng.unit()) * CGFloat(width) * 0.4 + 8
            let h = CGFloat(rng.unit()) * CGFloat(height) * 0.4 + 8
            let rect = CGRect(x: CGFloat(rng.unit()) * CGFloat(width), y: CGFloat(rng.unit()) * CGFloat(height), width: w, height: h)
            context.setFillColor(CGColor(srgbRed: rng.unit(), green: rng.unit(), blue: rng.unit(), alpha: 0.35))
            context.fillEllipse(in: rect)
        }
        // Seeded per-pixel noise (sensor-like texture).
        if let data = context.data {
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            let bytesPerRow = context.bytesPerRow
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * bytesPerRow + x * 4
                    if alpha && bytes[offset + 3] == 0 { continue }
                    let n = Int(rng.next() % 9) - 4
                    for c in 0..<3 {
                        let limit = alpha ? Int(bytes[offset + 3]) : 255
                        bytes[offset + c] = UInt8(max(0, min(limit, Int(bytes[offset + c]) + n)))
                    }
                }
            }
        }
        return context.makeImage()!
    }

    /// A screenshot-like image: flat regions, text-like strokes, sharp edges.
    static func screenshot(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.97, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: height - 40, width: width, height: 40))
        context.setFillColor(CGColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1))
        context.fill(CGRect(x: 20, y: height - 120, width: 160, height: 32))
        var rng = Rng(state: 7)
        context.setFillColor(CGColor(gray: 0.2, alpha: 1))
        for line in 0..<max(1, (height - 160) / 22) {
            var x = 20
            let y = height - 160 - line * 22
            while x < width - 60 {
                let word = Int(rng.next() % 50) + 10
                context.fill(CGRect(x: x, y: y, width: word, height: 9))
                x += word + 8
            }
        }
        return context.makeImage()!
    }

    /// Few-color image (palette candidate).
    static func palette(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colors: [CGColor] = [CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), CGColor(srgbRed: 0, green: 0.6, blue: 0.2, alpha: 1),
                                 CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), CGColor(gray: 1, alpha: 1)]
        for (index, color) in colors.enumerated() {
            context.setFillColor(color)
            context.fill(CGRect(x: index * width / 4, y: 0, width: width / 4, height: height))
        }
        context.clear(CGRect(x: 0, y: 0, width: width / 8, height: height / 8))
        return context.makeImage()!
    }

    // MARK: Writers

    static func write(_ image: CGImage, to url: URL, type: UTType, properties: [CFString: Any] = [:]) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    static var gpsAndCamera: [CFString: Any] { [
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.33, kCGImagePropertyGPSLatitudeRef: "N",
                                        kCGImagePropertyGPSLongitude: 122.01, kCGImagePropertyGPSLongitudeRef: "W"],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "FixtureCam", kCGImagePropertyTIFFModel: "Model 1",
                                         kCGImagePropertyTIFFCopyright: "© Fixture Author", kCGImagePropertyTIFFArtist: "Fixture Author",
                                         kCGImagePropertyTIFFSoftware: "FixtureFactory"],
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.01, kCGImagePropertyExifFNumber: 2.8,
                                         kCGImagePropertyExifLensModel: "Fixture Lens 50mm",
                                         kCGImagePropertyExifUserComment: "A test comment"],
    ] }

    static func jpeg(_ url: URL, width: Int = 640, height: Int = 480, progressive: Bool = false, quality: Double = 0.92,
                     metadata: Bool = false, orientation: Int? = nil, space: CGColorSpace = sRGB, seed: UInt64 = 1) throws {
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if progressive { properties[kCGImagePropertyJFIFDictionary] = [kCGImagePropertyJFIFIsProgressive: true] }
        if metadata { properties.merge(gpsAndCamera) { $1 } }
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        try write(photo(width: width, height: height, seed: seed, space: space), to: url, type: .jpeg, properties: properties)
    }

    static func png(_ image: CGImage, _ url: URL, textChunks: [(String, String)] = []) throws {
        try write(image, to: url, type: .png)
        guard !textChunks.isEmpty else { return }
        var data = try Data(contentsOf: url)
        // Insert tEXt chunks right after IHDR (8-byte signature + 25-byte IHDR chunk).
        var chunks = Data()
        for (keyword, text) in textChunks {
            var body = Data(keyword.utf8); body.append(0); body.append(Data(text.utf8))
            chunks.append(makePNGChunk("tEXt", body))
        }
        chunks.append(makePNGChunk("tIME", Data([0x07, 0xEA, 9, 27, 10, 0, 0])))
        data.insert(contentsOf: chunks, at: 33)
        try data.write(to: url)
    }

    static func makePNGChunk(_ type: String, _ body: Data) -> Data {
        var chunk = Data()
        let length = UInt32(body.count)
        chunk.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        var typed = Data(type.utf8); typed.append(body)
        chunk.append(typed)
        let crc = crc32(typed)
        chunk.append(contentsOf: [UInt8(crc >> 24), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc & 0xFF)])
        return chunk
    }

    static func crc32(_ data: Data) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
            table[i] = c
        }
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFFFFFF
    }

    /// 16-bit per channel PNG with a smooth gradient.
    static func png16(_ url: URL, width: Int = 256, height: Int = 128) throws {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: 0, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
        let gradient = CGGradient(colorsSpace: sRGB, colors: [CGColor(srgbRed: 0, green: 0.1, blue: 0.3, alpha: 1),
                                                              CGColor(srgbRed: 0.9, green: 0.7, blue: 0.2, alpha: 1)] as CFArray,
                                  locations: [0, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: 0), options: [])
        try write(context.makeImage()!, to: url, type: .png)
    }

    /// Animated GIF with per-frame delays and a loop count.
    static func animatedGIF(_ url: URL, frames: Int = 8, width: Int = 120, height: Int = 90, loopCount: Int = 0,
                            delay: Double = 0.08) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loopCount]] as CFDictionary)
        for index in 0..<frames {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.6, blue: 0.4, alpha: 1))
            context.fill(CGRect(x: 10 + index * 8, y: 30, width: 24, height: 24))
            context.setFillColor(CGColor(srgbRed: 0.9, green: 0.3, blue: 0.2, alpha: 1))
            context.fill(CGRect(x: 4, y: 4, width: 16, height: 16))
            CGImageDestinationAddImage(destination, context.makeImage()!,
                                       [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func tiff(_ url: URL, pages: Int = 2, width: Int = 320, height: Int = 240) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, pages, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for page in 0..<pages {
            CGImageDestinationAddImage(destination, screenshot(width: width, height: height + page * 10),
                                       [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func heic(_ url: URL, width: Int = 640, height: Int = 480, quality: Double = 0.95) throws {
        try write(photo(width: width, height: height, seed: 11, space: displayP3), to: url, type: .heic,
                  properties: [kCGImageDestinationLossyCompressionQuality: quality])
    }

    static func avif(_ url: URL, width: Int = 480, height: Int = 360, quality: Double = 0.95) throws {
        try write(photo(width: width, height: height, seed: 13), to: url, type: UTType("public.avif")!,
                  properties: [kCGImageDestinationLossyCompressionQuality: quality])
    }

    static let svgIcon = """
    <?xml version="1.0" encoding="UTF-8" standalone="no"?>
    <!-- Generator: Fixture Editor 1.0 -->
    <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
         xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"
         xmlns:sodipodi="http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd"
         width="200" height="200" viewBox="0 0 200.000 200.000" inkscape:version="1.0">
      <sodipodi:namedview id="base" pagecolor="#ffffff"/>
      <metadata>
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description>Fixture</rdf:Description></rdf:RDF>
      </metadata>
      <defs>
        <linearGradient id="g1" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0.000" stop-color="#FF0000"/>
          <stop offset="1.000" stop-color="rgb(0, 0, 255)"/>
        </linearGradient>
        <mask id="m1">
          <rect x="0" y="0" width="200" height="200" fill="#ffffff"/>
          <circle cx="100.000" cy="100.000" r="40.000" fill="#000000"/>
        </mask>
      </defs>
      <g>
        <!-- background -->
        <rect x="10.000" y="10.000" width="180.000" height="180.000" rx="20.00" fill="url(#g1)" mask="url(#m1)"/>
      </g>
      <g></g>
      <path d="M 20.000 180.000 L 60.500 120.250 L 100.000 170.000 Z" fill="#00ff00" stroke="#000000" stroke-width="2.000"/>
      <text x="100" y="30" font-family="Helvetica" font-size="18" text-anchor="middle" fill="#333333">Fixture</text>
    </svg>
    """

    static let svgExternal = """
    <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="100" height="100">
      <image xlink:href="https://example.com/remote.png" width="100" height="100"/>
    </svg>
    """

    static let svgMalformed = """
    <svg xmlns="http://www.w3.org/2000/svg" width="100" height="100"><rect x="0" y="0" width="10" height="10"></svg>
    """
}
