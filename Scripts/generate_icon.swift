// Draws the Diet Image app icon in code and writes DietImage/Resources/AppIcon.icon.
//
//   swift Scripts/generate_icon.swift              # rewrite the icon bundle
//   swift Scripts/generate_icon.swift --previews   # also render every size and appearance to Build/Icon
//
// The design is a dial: a glass scale and needle above a round photo (hill and sun). Each shape is a
// separate vector layer; macOS adds the Liquid Glass edges, shadows and the clear and tinted looks.
// Canvas: 1024 x 1024, y down. Angles are in degrees, clockwise from straight up.
import CoreGraphics
import Foundation

// MARK: Layout

let centerX = 512.0
let needleTop = 120.0
let needleWidth = 26.0
let scaleCenter = CGPoint(x: centerX, y: 1088)
let scaleInner = 600.0, scaleOuter = 815.0
let needleTip = scaleCenter.y - scaleInner          // level with the scale's inner edge
let scaleGap = 30.0                                 // between the scale's end and the needle
let tickCount = 5, majorTick = 2                    // the same on both sides of the needle
let tickStart = 8.3, tickStep = 6.5, tickWidth = 31.0
let photoRadius = 154.5
let photoCenter = CGPoint(x: centerX, y: 743.5)
let photoRim = 18.0                                 // white edge around the hill
let sunRadius = 42.0

// MARK: Geometry

func polar(_ radius: Double, _ degrees: Double) -> CGPoint {
    let a = degrees * .pi / 180
    return CGPoint(x: scaleCenter.x + radius * sin(a), y: scaleCenter.y - radius * cos(a))
}

func polygon(_ points: [CGPoint]) -> CGPath {
    let path = CGMutablePath()
    path.addLines(between: points)
    path.closeSubpath()
    return path
}

func disc(_ center: CGPoint, _ radius: Double) -> CGPath {
    CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2),
           transform: nil)
}

func outline(_ path: CGPath, _ radius: Double) -> CGPath {
    path.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

func grown(_ path: CGPath, _ radius: Double) -> CGPath { path.union(outline(path, radius)) }
func shrunk(_ path: CGPath, _ radius: Double) -> CGPath { path.subtracting(outline(path, radius)) }
func rounded(_ path: CGPath, _ radius: Double) -> CGPath { grown(shrunk(path, radius), radius) }

func merged(_ paths: [CGPath]) -> CGPath {
    let all = CGMutablePath()
    paths.forEach { all.addPath($0) }
    return all
}

func tick(_ index: Int, side: Double) -> CGPath {
    let middle = (scaleInner + scaleOuter) / 2
    let half = index == majorTick ? 58.0 : 40.0
    let angle = side * (tickStart + tickStep * Double(index))
    let line = CGMutablePath()
    line.move(to: polar(middle - half, angle))
    line.addLine(to: polar(middle + half, angle))
    return line.copy(strokingWithWidth: tickWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

func scaleBand() -> CGPath {
    let angles = Array(stride(from: -75.0, through: 0, by: 0.5))
    let ring = polygon(angles.map { polar(scaleOuter, $0) } + angles.reversed().map { polar(scaleInner, $0) })
    let end = centerX - needleWidth / 2 - scaleGap   // cut parallel to the needle
    let keep = CGPath(rect: CGRect(x: -400, y: 0, width: end + 400, height: 1400), transform: nil)
    return rounded(ring.intersection(keep), 34)
}

func needle() -> CGPath {
    let headHalf = 62.0, headHeight = 84.0, half = needleWidth / 2
    let shape = polygon([
        CGPoint(x: centerX - headHalf, y: needleTop), CGPoint(x: centerX + headHalf, y: needleTop),
        CGPoint(x: centerX + half, y: needleTop + headHeight), CGPoint(x: centerX + half, y: needleTip),
        CGPoint(x: centerX - half, y: needleTip), CGPoint(x: centerX - half, y: needleTop + headHeight),
    ])
    return rounded(shape, 7)
}

func hill() -> CGPath {
    let ridge = stride(from: 300.0, through: 740, by: 4).map { x in
        CGPoint(x: x, y: photoCenter.y + 38 - 34 * cos((x - (centerX + 134)) / 768 * 2 * .pi))
    }
    let ground = polygon(ridge + [CGPoint(x: 740, y: 1300), CGPoint(x: 300, y: 1300)])
    return rounded(disc(photoCenter, photoRadius - photoRim).intersection(ground), 11)
}

// MARK: Layers

struct Layer {
    let name: String, path: CGPath, top: String, bottom: String
    var alpha = 1.0, glass = true
}

struct Group {
    let layers: [Layer]
    var translucency = 0.0, shadow = 0.0
}

let background = (top: "35D9A2", bottom: "00705A")
let white = "FFFFFF", ice = "D6FFF0", ink = "04483B"
let ticks = 0..<tickCount
let sunCenter = CGPoint(x: centerX - photoRadius * 0.30, y: photoCenter.y - photoRadius * 0.34)

// Front to back. The asset compiler allows at most four groups.
let groups = [
    Group(layers: [
        Layer(name: "sun", path: disc(sunCenter, sunRadius), top: "FFE27A", bottom: "FFB21E", glass: false),
        Layer(name: "hill", path: hill(), top: "1FB586", bottom: "00664F"),
        Layer(name: "scale-marks", path: merged(ticks.map { tick($0, side: -1) }), top: ink, bottom: ink, glass: false),
    ], shadow: 0.2),
    Group(layers: [
        Layer(name: "photo", path: disc(photoCenter, photoRadius), top: white, bottom: ice, alpha: 0.97),
        Layer(name: "needle", path: needle(), top: white, bottom: ice),
    ], translucency: 0.1, shadow: 0.6),
    Group(layers: [Layer(name: "scale", path: scaleBand(), top: white, bottom: "8FF5D2", alpha: 0.9)],
          translucency: 0.5, shadow: 0.6),
    Group(layers: [
        Layer(name: "major-tick", path: tick(majorTick, side: 1), top: white, bottom: white),
        Layer(name: "minor-ticks", path: merged(ticks.filter { $0 != majorTick }.map { tick($0, side: 1) }),
              top: white, bottom: white, alpha: 0.55),
    ], translucency: 0.2, shadow: 0.2),
]

// MARK: Output

func svg(_ path: CGPath) -> String {
    var d = ""
    func p(_ q: CGPoint) -> String { String(format: "%.2f %.2f", q.x, q.y) }
    path.applyWithBlock { pointer in
        let e = pointer.pointee
        switch e.type {
        case .moveToPoint: d += "M" + p(e.points[0])
        case .addLineToPoint: d += "L" + p(e.points[0])
        case .addQuadCurveToPoint: d += "Q" + p(e.points[0]) + " " + p(e.points[1])
        case .addCurveToPoint: d += "C" + p(e.points[0]) + " " + p(e.points[1]) + " " + p(e.points[2])
        case .closeSubpath: d += "Z"
        @unknown default: break
        }
    }
    return "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1024\" height=\"1024\" viewBox=\"0 0 1024 1024\">"
        + "<path fill=\"#000\" d=\"\(d)\"/></svg>\n"
}

func gradient(_ top: String, _ bottom: String, _ alpha: Double = 1) -> [String: Any] {
    func color(_ hex: String) -> String {
        let v = Int(hex, radix: 16)!
        let rgb = [16, 8, 0].map { String(format: "%.5f", Double((v >> $0) & 255) / 255) }
        return "extended-srgb:" + (rgb + [String(format: "%.5f", alpha)]).joined(separator: ",")
    }
    return ["linear-gradient": [color(top), color(bottom)],
            "orientation": ["start": ["x": 0.5, "y": 0], "stop": ["x": 0.5, "y": 1]]]
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let icon = root.appending(path: "DietImage/Resources/AppIcon.icon")
let assets = icon.appending(path: "Assets")
let files = FileManager.default
try? files.removeItem(at: assets)
try files.createDirectory(at: assets, withIntermediateDirectories: true)

var groupList: [[String: Any]] = []
for group in groups {
    var layers: [[String: Any]] = []
    for layer in group.layers {
        let file = layer.name + ".svg"
        try svg(layer.path).write(to: assets.appending(path: file), atomically: true, encoding: .utf8)
        let fill = gradient(layer.top, layer.bottom, layer.alpha)
        // The same colours in dark: macOS would otherwise turn the white photo green.
        layers.append(["name": layer.name, "image-name": file, "glass": layer.glass,
                       "fill-specializations": [["value": fill], ["appearance": "dark", "value": fill]]])
    }
    groupList.append([
        "layers": layers, "specular": true,
        "shadow": ["kind": "neutral", "opacity": group.shadow],
        "translucency": ["enabled": group.translucency > 0, "value": group.translucency],
    ])
}
let document: [String: Any] = [
    "fill": gradient(background.top, background.bottom), "groups": groupList,
    "supported-platforms": ["squares": ["macOS"]],
]
try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
    .write(to: icon.appending(path: "icon.json"))
print("Wrote \(icon.path)")

if CommandLine.arguments.contains("--previews") {
    let output = root.appending(path: "Build/Icon")
    try files.createDirectory(at: output, withIntermediateDirectories: true)
    let find = Process(), pipe = Pipe()
    find.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    find.arguments = ["-p"]
    find.standardOutput = pipe
    try find.run()
    find.waitUntilExit()
    let developer = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let tool = URL(fileURLWithPath: developer).deletingLastPathComponent()
        .appending(path: "Applications/Icon Composer.app/Contents/Executables/ictool")
    let sizes = [16, 32, 64, 128, 256, 512, 1024].map { ("Default", $0) }
    let looks = ["Dark", "ClearLight", "ClearDark", "TintedLight", "TintedDark"].map { ($0, 1024) }
    for (look, size) in sizes + looks {
        let render = Process()
        render.executableURL = tool
        render.arguments = [icon.path, "--export-image",
                            "--output-file", output.appending(path: "\(look)-\(size).png").path,
                            "--platform", "macOS", "--rendition", look,
                            "--width", "\(size)", "--height", "\(size)", "--scale", "1"]
        render.standardOutput = FileHandle.nullDevice
        try render.run()
        render.waitUntilExit()
        guard render.terminationStatus == 0 else { fatalError("ictool failed for \(look) at \(size) px") }
    }
    print("Rendered previews to \(output.path)")
}
