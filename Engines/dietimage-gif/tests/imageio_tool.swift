// Part of Diet Image. Original implementation.
//
// imageio_tool.swift - Apple ImageIO helper for the dietimage-gif tests.
//
//   imageio_tool info <gif>                  frame count, loop count, delays, frame sizes
//   imageio_tool raw <gif> <out.rgba>        composited frames (RGBA8, transparent = 0,0,0,0)
//   imageio_tool compare <a> <b> [tol2] [allow-missing-loop]
//                                            exit 0 if frame count, delays (clamped and
//                                            unclamped), loop count and all composited frames
//                                            match (opaque pixels within squared RGB
//                                            distance tol2, alpha exact)
//   imageio_tool gen <dir>                   writes ImageIO-encoded GIF fixtures (io_*.gif)

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Decoded {
    var width = 0
    var height = 0
    var count = 0
    var loop: Int? = nil
    var hasGIFDict = false
    var delays: [Double?] = []
    var unclamped: [Double?] = []
    var frameSizes: [(Int, Int)] = []
}

func fail(_ msg: String, _ code: Int32 = 2) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(code)
}

func openSource(_ path: String) -> CGImageSource {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
        fail("imageio_tool: cannot open \(path)")
    }
    return src
}

func readMeta(_ src: CGImageSource) -> Decoded {
    var d = Decoded()
    d.count = CGImageSourceGetCount(src)
    if let props = CGImageSourceCopyProperties(src, nil) as? [CFString: Any],
       let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
        d.hasGIFDict = true
        d.loop = (gif[kCGImagePropertyGIFLoopCount] as? NSNumber)?.intValue
        if let w = gif[kCGImagePropertyGIFCanvasPixelWidth] as? NSNumber { d.width = w.intValue }
        if let h = gif[kCGImagePropertyGIFCanvasPixelHeight] as? NSNumber { d.height = h.intValue }
    }
    for i in 0..<d.count {
        let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
        let g = p?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        d.delays.append((g?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue)
        d.unclamped.append((g?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue)
        let w = (p?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (p?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        d.frameSizes.append((w, h))
    }
    if d.width == 0, let first = d.frameSizes.first { d.width = first.0; d.height = first.1 }
    return d
}

/// Renders frame i into a width x height RGBA8 buffer without colour conversion.
func frameRGBA(_ src: CGImageSource, _ i: Int, _ width: Int, _ height: Int) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: width * height * 4)
    guard let img = CGImageSourceCreateImageAtIndex(src, i, nil) else {
        fail("imageio_tool: cannot decode frame \(i)")
    }
    var space = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    if space.model != .rgb { space = CGColorSpace(name: CGColorSpace.sRGB)! }
    buf.withUnsafeMutableBytes { raw in
        let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setBlendMode(.copy)
        // ImageIO returns canvas-sized composited frames; anchor at the top-left.
        ctx.draw(img, in: CGRect(x: 0, y: height - img.height, width: img.width, height: img.height))
    }
    var p = 0
    while p < buf.count {
        if buf[p + 3] == 0 { buf[p] = 0; buf[p + 1] = 0; buf[p + 2] = 0 }
        p += 4
    }
    return buf
}

func fmt(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "nil" }

let args = CommandLine.arguments
if args.count < 3 { fail("usage: imageio_tool info|raw|compare|gen ...") }

switch args[1] {
case "info":
    let src = openSource(args[2])
    let d = readMeta(src)
    let sizes = d.frameSizes.map { "\($0.0)x\($0.1)" }.joined(separator: ",")
    print("frames=\(d.count) canvas=\(d.width)x\(d.height) loop=\(d.loop.map(String.init) ?? "nil") " +
          "delays=\(d.delays.map(fmt).joined(separator: ",")) " +
          "unclamped=\(d.unclamped.map(fmt).joined(separator: ",")) frameSizes=\(sizes)")

case "raw":
    guard args.count >= 4 else { fail("raw needs output path") }
    let src = openSource(args[2])
    let d = readMeta(src)
    var out = Data()
    for i in 0..<d.count { out.append(contentsOf: frameRGBA(src, i, d.width, d.height)) }
    do { try out.write(to: URL(fileURLWithPath: args[3])) } catch { fail("cannot write \(args[3])") }
    let odd = d.frameSizes.filter { $0.0 != d.width || $0.1 != d.height }.count
    print("\(d.count) \(d.width) \(d.height) nonCanvasSizedFrames=\(odd)")

case "compare":
    guard args.count >= 4 else { fail("compare needs two paths") }
    let tol2 = args.count >= 5 ? Int(args[4]) ?? 0 : 0
    // ImageIO reports no loop count for a file without a trailer; the optimized
    // output has one, so this quirk can be waived explicitly.
    let allowMissingLoop = args.contains("allow-missing-loop")
    let sa = openSource(args[2]), sb = openSource(args[3])
    let a = readMeta(sa), b = readMeta(sb)
    var problems: [String] = []
    if a.count != b.count { problems.append("frame count \(a.count) vs \(b.count)") }
    if a.width != b.width || a.height != b.height { problems.append("canvas differs") }
    if a.loop != b.loop && !(allowMissingLoop && a.loop == nil) { problems.append("loop \(String(describing: a.loop)) vs \(String(describing: b.loop))") }
    if a.count == b.count {
        for i in 0..<a.count {
            if a.delays[i] != b.delays[i] { problems.append("delay[\(i)] \(fmt(a.delays[i])) vs \(fmt(b.delays[i]))") }
            if a.unclamped[i] != b.unclamped[i] {
                problems.append("unclamped[\(i)] \(fmt(a.unclamped[i])) vs \(fmt(b.unclamped[i]))")
            }
        }
    }
    var maxd2 = 0
    var diffs = 0
    if problems.isEmpty {
        for i in 0..<a.count {
            let fa = frameRGBA(sa, i, a.width, a.height)
            let fb = frameRGBA(sb, i, b.width, b.height)
            var p = 0
            while p < fa.count {
                if fa[p + 3] != fb[p + 3] {
                    if diffs < 5 { problems.append("frame \(i) px \(p / 4) alpha \(fa[p + 3]) vs \(fb[p + 3])") }
                    diffs += 1
                } else if fa[p + 3] != 0 {
                    let dr = Int(fa[p]) - Int(fb[p]), dg = Int(fa[p + 1]) - Int(fb[p + 1]), db = Int(fa[p + 2]) - Int(fb[p + 2])
                    let d2 = dr * dr + dg * dg + db * db
                    if d2 > maxd2 { maxd2 = d2 }
                    if d2 > tol2 {
                        if diffs < 5 { problems.append("frame \(i) px \(p / 4) d2=\(d2)") }
                        diffs += 1
                    }
                }
                p += 4
            }
        }
    }
    if problems.isEmpty {
        print("frames=\(a.count) maxd2=\(maxd2) IDENTICAL")
        exit(0)
    }
    print("DIFFERENT (\(diffs) pixel diffs): " + problems.prefix(8).joined(separator: "; "))
    exit(1)

case "gen":
    let dir = args[2]
    func makeFrame(_ w: Int, _ h: Int, _ k: Int, _ draw: (CGContext, Int) -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(ctx, k)
        return ctx.makeImage()!
    }
    func write(_ name: String, _ frames: [CGImage], delay: Double, loop: Int?) {
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else {
            fail("cannot create \(name)")
        }
        if let loop = loop {
            CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loop]] as CFDictionary)
        }
        for f in frames {
            let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay,
                                                         kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary
            CGImageDestinationAddImage(dest, f, props)
        }
        if !CGImageDestinationFinalize(dest) { fail("finalize failed for \(name)") }
    }
    // Flat-colour UI-like animation (few colours, mostly static background).
    func ui(_ ctx: CGContext, _ k: Int) {
        ctx.setFillColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1); ctx.fill(CGRect(x: 10, y: 90, width: 140, height: 20))
        ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: 10 + k * 6, y: 30 + Int(15 * sin(Double(k) * 0.5)), width: 24, height: 24))
        ctx.setFillColor(red: 0.1, green: 0.6, blue: 0.3, alpha: 1); ctx.fill(CGRect(x: 10, y: 10, width: 7 * k, height: 8))
    }
    write("io_ui_loop0.gif", (0..<20).map { makeFrame(160, 120, $0, ui) }, delay: 0.05, loop: 0)
    write("io_ui_loop3.gif", (0..<10).map { makeFrame(160, 120, $0, ui) }, delay: 0.1, loop: 3)
    // Transparent sprite animation.
    write("io_sprite_alpha.gif", (0..<12).map { k in
        makeFrame(96, 96, k) { ctx, k in
            ctx.clear(CGRect(x: 0, y: 0, width: 96, height: 96))
            ctx.setFillColor(red: 0.8, green: 0.2, blue: 0.6, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: 8 + k * 5, y: 30, width: 30, height: 30))
        }
    }, delay: 0.08, loop: 0)
    // Gradient photo-like animation (many colours, per-frame palettes).
    func grad(_ ctx: CGContext, _ k: Int) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let g = CGGradient(colorsSpace: cs, colors: [CGColor(red: 1, green: 0.5, blue: 0, alpha: 1),
                                                     CGColor(red: 0, green: 0.3, blue: 0.9, alpha: 1)] as CFArray,
                           locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 400, y: 300), options: [])
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: 20 + k * 6, y: 100 + Int(60 * sin(Double(k) * 0.3)), width: 60, height: 60))
    }
    write("io_large_400x300x60.gif", (0..<60).map { makeFrame(400, 300, $0, grad) }, delay: 0.04, loop: 0)
    // Static image, no loop.
    write("io_static.gif", [makeFrame(200, 150, 3, ui)], delay: 0.0, loop: nil)
    print("ok")

default:
    fail("unknown command")
}
