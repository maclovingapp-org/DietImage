import AppKit
import DietImageKit
import SwiftUI

/// Downsampled thumbnail loaded lazily when the row appears; the load is
/// cancelled automatically if the row scrolls away first.
struct ThumbnailView: View {
    let url: URL
    let revision: Int
    var side: CGFloat = 36
    @State private var image: CGImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            CheckerboardView(squareSize: 4)
                .opacity(image == nil ? 0 : 0.5)
            if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: side * 0.4))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: side, height: side)
        .background(Theme.neutralCanvas)
        .clipShape(RoundedRectangle(cornerRadius: side > 60 ? 10 : 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: side > 60 ? 10 : 6, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .task(id: "\(url.path)#\(revision)#\(Int(side))") {
            image = await ThumbnailPipeline.shared.thumbnail(for: url, maxPixelSize: Int(side * displayScale))
        }
        .accessibilityHidden(true)
    }
}

/// Transparency checkerboard drawn with Canvas (cheap, resolution independent).
struct CheckerboardView: View {
    var squareSize: CGFloat = 8
    var light = Color(white: 0.92)
    var dark = Color(white: 0.78)

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(light))
            let columns = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            var path = Path()
            for row in 0..<rows {
                for column in 0..<columns where (row + column) % 2 == 1 {
                    path.addRect(CGRect(x: CGFloat(column) * squareSize, y: CGFloat(row) * squareSize,
                                        width: squareSize, height: squareSize))
                }
            }
            context.fill(path, with: .color(dark))
        }
        .accessibilityHidden(true)
    }
}

/// Plays animated GIF / APNG / WebP previews using ImageIO's animation API.
struct AnimatedImageView: NSViewRepresentable {
    let url: URL
    var isPlaying = true

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.url != url || coordinator.isPlaying != isPlaying else { return }
        if coordinator.url != url { coordinator.frameIndex = 0 }
        coordinator.url = url
        coordinator.isPlaying = isPlaying
        // Each animation runs until a newer one starts (or the view goes away);
        // pausing keeps the last frame on screen.
        coordinator.generation += 1
        guard isPlaying else { return }
        let generation = coordinator.generation
        let options = [kCGImageAnimationStartIndex: coordinator.frameIndex] as CFDictionary
        CGAnimateImageAtURLWithBlock(url as CFURL, options) { [weak view] index, image, stop in
            MainActor.assumeIsolated {
                guard coordinator.generation == generation, let view else {
                    stop.pointee = true
                    return
                }
                coordinator.frameIndex = index
                view.image = NSImage(cgImage: image, size: .zero)
            }
        }
    }

    static func dismantleNSView(_ view: NSImageView, coordinator: Coordinator) {
        coordinator.generation += 1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var url: URL?
        var isPlaying = false
        var generation = 0
        /// Resume where a paused animation stopped.
        var frameIndex = 0
    }
}
