import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// A rendered RGBA bitmap used for comparisons. Always premultiplied, either 8
/// or 16 bits per component, in a caller-chosen color space.
struct RenderedBitmap {
    let width: Int
    let height: Int
    let bitsPerComponent: Int
    let bytesPerRow: Int
    let data: UnsafeMutableRawPointer

    init(width: Int, height: Int, bitsPerComponent: Int, bytesPerRow: Int, data: UnsafeMutableRawPointer) {
        self.width = width
        self.height = height
        self.bitsPerComponent = bitsPerComponent
        self.bytesPerRow = bytesPerRow
        self.data = data
    }

    func release() { data.deallocate() }
}

public struct PixelDifference: Sendable, Hashable {
    /// Largest per-channel difference, scaled to 0–255.
    public var maximum: Double
    /// Mean absolute per-channel difference, scaled to 0–255.
    public var mean: Double
    /// Fraction of pixels with any channel differing by more than 1/255.
    public var fractionChanged: Double

    public static let identical = PixelDifference(maximum: 0, mean: 0, fractionChanged: 0)
}

public enum PixelComparison {
    /// Chooses the comparison color space: the source's own RGB space when it
    /// can be rendered into (no conversion for identical profiles), else sRGB.
    static func workingSpace(for image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb, space.supportsOutput { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    static func render(_ image: CGImage, width: Int, height: Int, space: CGColorSpace, bits: Int) -> RenderedBitmap? {
        let bytesPerPixel = bits == 16 ? 8 : 4
        let bytesPerRow = width * bytesPerPixel
        guard width > 0, height > 0, bytesPerRow / bytesPerPixel == width else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * height, alignment: 16)
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: bytesPerRow * height)
        var info = CGImageAlphaInfo.premultipliedLast.rawValue
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        guard let context = CGContext(data: buffer, width: width, height: height, bitsPerComponent: bits,
                                      bytesPerRow: bytesPerRow, space: space, bitmapInfo: info) else {
            buffer.deallocate()
            return nil
        }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RenderedBitmap(width: width, height: height, bitsPerComponent: bits, bytesPerRow: bytesPerRow, data: buffer)
    }

    /// Compares two images pixel by pixel after rendering both into the same
    /// premultiplied RGBA bitmap format and color space.
    public static func compare(_ a: CGImage, _ b: CGImage, space: CGColorSpace? = nil, preferSixteenBit: Bool) -> PixelDifference? {
        guard a.width == b.width, a.height == b.height else { return nil }
        let working = space ?? workingSpace(for: a)
        let bits = preferSixteenBit ? 16 : 8
        guard let left = render(a, width: a.width, height: a.height, space: working, bits: bits) else { return nil }
        defer { left.release() }
        guard let right = render(b, width: b.width, height: b.height, space: working, bits: bits) else { return nil }
        defer { right.release() }
        return difference(left, right)
    }

    static func difference(_ left: RenderedBitmap, _ right: RenderedBitmap) -> PixelDifference {
        var maximum = 0
        var total = 0.0
        var changed = 0
        let pixelCount = left.width * left.height
        if left.bitsPerComponent == 16 {
            let threshold = 257
            for row in 0..<left.height {
                let l = (left.data + row * left.bytesPerRow).assumingMemoryBound(to: UInt16.self)
                let r = (right.data + row * right.bytesPerRow).assumingMemoryBound(to: UInt16.self)
                if memcmp(l, r, left.width * 8) == 0 { continue }
                var rowTotal = 0
                for x in 0..<left.width {
                    var pixelChanged = false
                    for c in 0..<4 {
                        let d = abs(Int(l[x * 4 + c]) - Int(r[x * 4 + c]))
                        rowTotal += d
                        if d > maximum { maximum = d }
                        if d > threshold { pixelChanged = true }
                    }
                    if pixelChanged { changed += 1 }
                }
                total += Double(rowTotal)
            }
            return PixelDifference(maximum: Double(maximum) / 257, mean: total / Double(pixelCount * 4) / 257,
                                   fractionChanged: Double(changed) / Double(max(1, pixelCount)))
        }
        for row in 0..<left.height {
            let l = (left.data + row * left.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            let r = (right.data + row * right.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            if memcmp(l, r, left.width * 4) == 0 { continue }
            var rowTotal = 0
            for x in 0..<left.width {
                var pixelChanged = false
                for c in 0..<4 {
                    let d = abs(Int(l[x * 4 + c]) - Int(r[x * 4 + c]))
                    rowTotal += d
                    if d > maximum { maximum = d }
                    if d > 1 { pixelChanged = true }
                }
                if pixelChanged { changed += 1 }
            }
            total += Double(rowTotal)
        }
        return PixelDifference(maximum: Double(maximum), mean: total / Double(pixelCount * 4),
                               fractionChanged: Double(changed) / Double(max(1, pixelCount)))
    }

    /// True when colors tagged with `space` look the same tagged as sRGB. Names
    /// can't be trusted: "Linear sRGB" profiles have a different tone curve.
    static func rendersLikeSRGB(_ space: CGColorSpace) -> Bool {
        guard space.model == .rgb, let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let levels: [CGFloat] = [0, 0.1, 0.25, 0.5, 0.75, 1]
        var samples = levels.map { [$0, $0, $0] }
        for level in [0.5, 1] as [CGFloat] { samples += [[level, 0, 0], [0, level, 0], [0, 0, level]] }
        return samples.allSatisfy { sample in
            guard let color = CGColor(colorSpace: space, components: sample + [1]),
                  let converted = color.converted(to: sRGB, intent: .relativeColorimetric, options: nil)?.components
            else { return false }
            return zip(sample, converted).allSatisfy { abs($0 - $1) <= 3.0 / 255 }
        }
    }

    // MARK: - Structural similarity

    /// Mean SSIM of luminance, computed on 8×8 blocks at a viewing-like scale:
    /// images larger than 512 px are compared at half size (like viewing at
    /// 50%), and the long side is capped at `maximumSide`. Returns 0...1.
    public static func structuralSimilarity(_ a: CGImage, _ b: CGImage, maximumSide: Int = 1024) -> Double? {
        guard a.width == b.width, a.height == b.height else { return nil }
        let longSide = max(a.width, a.height)
        let viewingSide = longSide > 512 ? max(512, longSide / 2) : longSide
        let scale = min(1.0, Double(min(maximumSide, viewingSide)) / Double(longSide))
        let width = max(8, Int((Double(a.width) * scale).rounded()))
        let height = max(8, Int((Double(a.height) * scale).rounded()))
        guard let left = luminance(a, width: width, height: height),
              let right = luminance(b, width: width, height: height) else { return nil }
        let c1: Double = (0.01 * 255) * (0.01 * 255)
        let c2: Double = (0.03 * 255) * (0.03 * 255)
        var total = 0.0
        var blocks = 0
        let block = 8
        var y = 0
        while y + block <= height {
            var x = 0
            while x + block <= width {
                var sumA = 0.0, sumB = 0.0, sumAA = 0.0, sumBB = 0.0, sumAB = 0.0
                for dy in 0..<block {
                    let base = (y + dy) * width + x
                    for dx in 0..<block {
                        let va = Double(left[base + dx])
                        let vb = Double(right[base + dx])
                        sumA += va; sumB += vb
                        sumAA += va * va; sumBB += vb * vb; sumAB += va * vb
                    }
                }
                let n = Double(block * block)
                let meanA = sumA / n, meanB = sumB / n
                let varA = sumAA / n - meanA * meanA
                let varB = sumBB / n - meanB * meanB
                let cov = sumAB / n - meanA * meanB
                let ssim = ((2 * meanA * meanB + c1) * (2 * cov + c2)) / ((meanA * meanA + meanB * meanB + c1) * (varA + varB + c2))
                total += ssim
                blocks += 1
                x += block
            }
            y += block
        }
        guard blocks > 0 else { return 1 }
        return max(0, min(1, total / Double(blocks)))
    }

    /// Luminance (composited over mid-gray so alpha differences count).
    static func luminance(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        let space = CGColorSpace(name: CGColorSpace.linearGray) ?? CGColorSpaceCreateDeviceGray()
        var pixels = [UInt8](repeating: 0, count: width * height)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? space,
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? pixels : nil
    }

    /// Mean absolute alpha difference (0–255) between two images at a reduced size.
    public static func alphaDifference(_ a: CGImage, _ b: CGImage) -> Double? {
        guard a.width == b.width, a.height == b.height else { return nil }
        let scale = min(1.0, 1024.0 / Double(max(a.width, a.height)))
        let width = max(1, Int(Double(a.width) * scale)), height = max(1, Int(Double(a.height) * scale))
        func alpha(_ image: CGImage) -> [UInt8]? {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard ok else { return nil }
            return stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
        }
        guard let left = alpha(a), let right = alpha(b) else { return nil }
        var total = 0
        for index in 0..<left.count { total += abs(Int(left[index]) - Int(right[index])) }
        return Double(total) / Double(max(1, left.count))
    }

    // MARK: - SVG rendering

    /// Rasterizes SVG data with AppKit's SVG renderer at a bounded size.
    public static func renderSVG(_ data: Data, maximumSide: Int = 1024) -> CGImage? {
        guard !SVGMinifier.isNestedTooDeeply(data), let image = NSImage(data: data) else { return nil }
        var size = image.size
        if !(size.width > 0 && size.height > 0 && size.width.isFinite && size.height.isFinite) { size = CGSize(width: 300, height: 150) }
        let scale = min(Double(maximumSide) / max(size.width, size.height), 4.0)
        let width = max(16, Int((size.width * scale).rounded()))
        let height = max(16, Int((size.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
