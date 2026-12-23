// Part of Diet Image. Original implementation.
//
// Test helper: cross-checks PNG files with Apple ImageIO.
// Reads lines "<mode> <reference.png> <candidate.png>" from stdin where mode is
//   exact  - both decode, same size, identical pixels after rendering into an
//            8-bit premultiplied sRGB context
//   valid  - candidate decodes and has the reference's size
// Prints "OK <candidate>" or "FAIL <candidate>: reason" per line; exits 1 if
// any line failed.

import CoreGraphics
import Foundation
import ImageIO

func render(_ path: String) -> (Int, Int, [UInt8])? {
    let url = URL(fileURLWithPath: path) as CFURL
    let opts = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let src = CGImageSourceCreateWithURL(url, opts),
          CGImageSourceGetCount(src) >= 1,
          let img = CGImageSourceCreateImageAtIndex(src, 0, opts) else { return nil }
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let ok = buf.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? (w, h, buf) : nil
}

var failures = 0
while let line = readLine() {
    let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
    if parts.count != 3 { continue }
    let mode = parts[0], ref = parts[1], cand = parts[2]
    guard let c = render(cand) else {
        print("FAIL \(cand): ImageIO could not decode")
        failures += 1
        continue
    }
    guard let r = render(ref) else {
        print("FAIL \(cand): ImageIO could not decode reference \(ref)")
        failures += 1
        continue
    }
    if r.0 != c.0 || r.1 != c.1 {
        print("FAIL \(cand): size \(c.0)x\(c.1) != \(r.0)x\(r.1)")
        failures += 1
        continue
    }
    if mode == "exact" {
        var diff = 0
        var maxd = 0
        for i in 0..<r.2.count where r.2[i] != c.2[i] {
            diff += 1
            maxd = max(maxd, abs(Int(r.2[i]) - Int(c.2[i])))
        }
        if diff > 0 {
            print("FAIL \(cand): \(diff) samples differ (max \(maxd))")
            failures += 1
            continue
        }
    }
    print("OK \(cand)")
}
exit(failures == 0 ? 0 : 1)
