import CoreGraphics
import Foundation
import UniformTypeIdentifiers

// Generates deterministic performance datasets.
//   ordinary <dir> <count>  — mixed JPEG/PNG/GIF around 0.5 MP each
//   large <dir> <count>     — 12 MP JPEGs and PNGs (multi-gigabyte folders)
let args = CommandLine.arguments
guard args.count == 4, let count = Int(args[3]) else {
    print("usage: perf_dataset ordinary|large <dir> <count>"); exit(2)
}
let root = URL(fileURLWithPath: args[2])
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
for index in 0..<count {
    autoreleasepool {
        let sub = root.appending(path: "set-\(index / 100)")
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        do {
            if args[1] == "ordinary" {
                switch index % 4 {
                case 0, 1: try FixtureFactory.jpeg(sub.appending(path: "photo-\(index).jpg"), width: 800, height: 600, seed: UInt64(index + 1))
                case 2: try FixtureFactory.png(FixtureFactory.screenshot(width: 640, height: 400), sub.appending(path: "shot-\(index).png"))
                default: try FixtureFactory.png(FixtureFactory.palette(width: 320, height: 160), sub.appending(path: "icon-\(index).png"))
                }
            } else {
                if index % 5 == 4 {
                    try FixtureFactory.png(FixtureFactory.photo(width: 4000, height: 3000, seed: UInt64(index + 1)), sub.appending(path: "large-\(index).png"))
                } else {
                    try FixtureFactory.jpeg(sub.appending(path: "large-\(index).jpg"), width: 4000, height: 3000, quality: 0.95, seed: UInt64(index + 1))
                }
            }
        } catch {
            print("failed \(index): \(error)")
        }
    }
}
print("generated \(count) files in \(root.path)")
