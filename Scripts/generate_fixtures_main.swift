import CoreGraphics
import Foundation
import UniformTypeIdentifiers

// Writes the deterministic fixture set to Fixtures/Generated (used for manual QA
// and CLI smoke tests). Unit tests generate their own copies in temp folders.
let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Fixtures/Generated")
let fm = FileManager.default
try? fm.removeItem(at: root)
try fm.createDirectory(at: root.appending(path: "nested/deeper"), withIntermediateDirectories: true)
func u(_ name: String) -> URL { root.appending(path: name) }

try FixtureFactory.jpeg(u("photo-baseline.jpg"), width: 1600, height: 1200, metadata: true)
try FixtureFactory.jpeg(u("photo-progressive.jpg"), width: 1200, height: 900, progressive: true, seed: 2)
try FixtureFactory.jpeg(u("photo-p3-rotated.jpg"), width: 1024, height: 768, metadata: true, orientation: 6, space: FixtureFactory.displayP3, seed: 3)
try FixtureFactory.png(FixtureFactory.screenshot(width: 1280, height: 800), u("screenshot.png"), textChunks: [("Software", "FixtureFactory"), ("Copyright", "© Fixture")])
try FixtureFactory.png(FixtureFactory.photo(width: 600, height: 600, seed: 4, alpha: true), u("alpha-photo.png"))
try FixtureFactory.png(FixtureFactory.palette(width: 400, height: 200), u("palette.png"))
try FixtureFactory.png16(u("gradient-16bit.png"))
try FixtureFactory.animatedGIF(u("animation.gif"), frames: 12)
try FixtureFactory.animatedGIF(u("nested/static.gif"), frames: 1)
try FixtureFactory.tiff(u("scan-uncompressed.tiff"))
try FixtureFactory.heic(u("photo.heic"))
try FixtureFactory.avif(u("photo.avif"))
try FixtureFactory.svgIcon.write(to: u("icon.svg"), atomically: true, encoding: .utf8)
try FixtureFactory.svgExternal.write(to: u("external-reference.svg"), atomically: true, encoding: .utf8)
try FixtureFactory.svgMalformed.write(to: u("malformed.svg"), atomically: true, encoding: .utf8)
try FixtureFactory.jpeg(u("nested/deeper/Café ☕️ 日本 — ünïcode.jpg"), width: 400, height: 300, seed: 5)
try FixtureFactory.jpeg(u("nested/" + String(repeating: "very-long-name-", count: 14) + "end.jpg"), width: 320, height: 240, seed: 6)
// A JPEG wearing a .png extension.
try FixtureFactory.jpeg(u("actually-a-jpeg.png"), width: 300, height: 200, seed: 7)
// Truncated JPEG.
let full = try Data(contentsOf: u("photo-progressive.jpg"))
try full.prefix(full.count / 2).write(to: u("truncated.jpg"))
try Data("not an image at all".utf8).write(to: u("notes.jpg"))
print("Fixtures written to \(root.path)")
