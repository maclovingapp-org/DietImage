import CoreImage
import CoreImage.CIFilterBuiltins
import DietImageKit
import SwiftUI

enum ComparisonMode: String, CaseIterable, Identifiable {
    case split, before, after, difference
    var id: String { rawValue }
    var title: String {
        switch self {
        case .split: "Split"
        case .before: "Before"
        case .after: "After"
        case .difference: "Difference"
        }
    }
}

enum ComparisonBackground: String, CaseIterable, Identifiable {
    case checkerboard, white, black, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .checkerboard: "Checkerboard"
        case .white: "White"
        case .black: "Black"
        case .custom: "Custom"
        }
    }
}

/// Loads the "before" file for a result: the recovery-store copy for replaced
/// files, or the untouched original for Save Beside / Export.
struct ComparisonSection: View {
    let item: QueueItem
    let result: OptimizationResult
    @State private var beforeURL: URL?

    var body: some View {
        InspectorSection(title: result.wasLossy ? "Before / After" : "Comparison") {
            if let beforeURL {
                ComparisonView(before: beforeURL, after: result.outputURL, revision: item.revision)
            } else {
                Text("The original isn't available for comparison (it may have expired from the recovery store).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: item.revision) {
            beforeURL = await resolveBefore()
        }
    }

    private func resolveBefore() async -> URL? {
        if let id = result.recoveryRecordID, let record = await RecoveryStore.shared.record(id) {
            let url = await RecoveryStore.shared.storedFileURL(for: record)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return result.outputURL == item.url ? nil : item.url
    }
}

struct ComparisonView: View {
    let before: URL
    let after: URL
    let revision: Int

    @State private var mode: ComparisonMode = .split
    @State private var split: CGFloat = 0.5
    @State private var zoom: CGFloat = 1
    @State private var fit = true
    @State private var background: ComparisonBackground = .checkerboard
    @State private var customColor = Color.gray
    @State private var beforeImage: CGImage?
    @State private var afterImage: CGImage?
    @State private var differenceImage: CGImage?
    @State private var pixelSize = CGSize(width: 1, height: 1)
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: $mode) {
                ForEach(ComparisonMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Comparison mode")

            canvas
                .frame(height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(alignment: .bottomTrailing) { zoomControls.padding(8) }
                .overlay(alignment: .topLeading) {
                    if mode == .split {
                        HStack {
                            Text("Before").comparisonTag()
                            Spacer()
                            Text("After").comparisonTag()
                        }
                        .padding(8)
                    }
                }

            HStack {
                Picker("Background", selection: $background) {
                    ForEach(ComparisonBackground.allCases) { Text($0.title).tag($0) }
                }
                .fixedSize()
                if background == .custom {
                    ColorPicker("Background color", selection: $customColor, supportsOpacity: false)
                        .labelsHidden()
                }
            }
            .controlSize(.small)
            if mode == .difference {
                Text("Differences are amplified 8× so small lossy changes are visible. Black means identical.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: "\(before.path)|\(after.path)|\(revision)|\(fit)") {
            await loadImages()
        }
        .task(id: "\(mode == .difference)|\(before.path)|\(after.path)|\(revision)|\(fit)") {
            await loadDifferenceIfShown()
        }
    }

    private var canvas: some View {
        GeometryReader { proxy in
            ZStack {
                backgroundView
                if fit {
                    content(size: proxy.size)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        content(size: CGSize(width: pixelSize.width / displayScale * zoom,
                                             height: pixelSize.height / displayScale * zoom))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var backgroundView: some View {
        switch background {
        case .checkerboard: CheckerboardView(squareSize: 8)
        case .white: Color.white
        case .black: Color.black
        case .custom: customColor
        }
    }

    @ViewBuilder
    private func content(size: CGSize) -> some View {
        switch mode {
        case .before: imageView(beforeImage, size: size)
        case .after: imageView(afterImage, size: size)
        case .difference: imageView(differenceImage, size: size)
        case .split:
            ZStack {
                imageView(afterImage, size: size)
                imageView(beforeImage, size: size)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: size.width * split)
                    }
                SplitHandle(split: $split, width: size.width)
            }
            .frame(width: size.width, height: size.height)
        }
    }

    @ViewBuilder
    private func imageView(_ image: CGImage?, size: CGSize) -> some View {
        if let image {
            Image(decorative: image, scale: displayScale)
                .resizable()
                .interpolation(fit ? .high : .none)
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height)
        } else {
            ProgressView().frame(width: size.width, height: size.height)
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button { fit = true; zoom = 1 } label: { Text("Fit") }
                .accessibilityLabel("Zoom to fit")
            Button { fit = false; zoom = 1 } label: { Text("100%") }
                .accessibilityLabel("Actual size")
            Button { fit = false; zoom = max(0.25, zoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                .accessibilityLabel("Zoom out")
            Button { fit = false; zoom = min(8, zoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                .accessibilityLabel("Zoom in")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .studioGlass()
    }

    /// Previews are decoded at the size displayed when fitting, and at most
    /// 4096 px when zoomed (the same decode serves every zoom level).
    private func loadImages() async {
        let maxSide = fit ? Int(700 * displayScale) : 4096
        let beforeURL = before, afterURL = after
        let loaded = await Task.detached(priority: .userInitiated) { () -> (CGImage?, CGImage?) in
            let a = ThumbnailPipeline.renderFrame(url: beforeURL, index: 0, maxPixelSize: maxSide)
                ?? ThumbnailPipeline.render(url: beforeURL, maxPixelSize: maxSide)
            let b = ThumbnailPipeline.renderFrame(url: afterURL, index: 0, maxPixelSize: maxSide)
                ?? ThumbnailPipeline.render(url: afterURL, maxPixelSize: maxSide)
            return (a, b)
        }.value
        guard !Task.isCancelled else { return }
        beforeImage = loaded.0
        afterImage = loaded.1
        differenceImage = nil
        if let image = loaded.1 { pixelSize = CGSize(width: image.width, height: image.height) }
        await loadDifferenceIfShown()
    }

    /// The difference image is only computed while Difference mode is shown.
    private func loadDifferenceIfShown() async {
        guard mode == .difference, differenceImage == nil, let a = beforeImage, let b = afterImage else { return }
        let difference = await Task.detached(priority: .userInitiated) { ComparisonView.difference(a, b) }.value
        guard !Task.isCancelled, beforeImage === a, afterImage === b else { return }
        differenceImage = difference
    }

    /// CIContext is thread-safe (Sendable) and expensive to create, so one is shared.
    nonisolated private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    nonisolated static func difference(_ a: CGImage, _ b: CGImage) -> CGImage? {
        let context = ciContext
        let left = CIImage(cgImage: a)
        var right = CIImage(cgImage: b)
        if right.extent.size != left.extent.size {
            right = right.transformed(by: CGAffineTransform(scaleX: left.extent.width / right.extent.width,
                                                            y: left.extent.height / right.extent.height))
        }
        let filter = CIFilter.differenceBlendMode()
        filter.inputImage = left
        filter.backgroundImage = right
        guard let diff = filter.outputImage else { return nil }
        let amplify = CIFilter.colorMatrix()
        amplify.inputImage = diff
        amplify.rVector = CIVector(x: 8, y: 0, z: 0, w: 0)
        amplify.gVector = CIVector(x: 0, y: 8, z: 0, w: 0)
        amplify.bVector = CIVector(x: 0, y: 0, z: 8, w: 0)
        amplify.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        amplify.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let output = amplify.outputImage?.cropped(to: left.extent) else { return nil }
        return context.createCGImage(output, from: left.extent)
    }
}

private struct SplitHandle: View {
    @Binding var split: CGFloat
    let width: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let x = proxy.size.width * split
            Rectangle()
                .fill(.white)
                .frame(width: 2)
                .shadow(color: .black.opacity(0.4), radius: 1)
                .position(x: x, y: proxy.size.height / 2)
                .frame(height: proxy.size.height)
            Circle()
                .fill(.white)
                .frame(width: 22, height: 22)
                .overlay(Image(systemName: "arrow.left.and.right").font(.subheadline.weight(.bold)).foregroundStyle(.black))
                .shadow(radius: 2)
                .position(x: x, y: proxy.size.height / 2)
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    split = min(1, max(0, value.location.x / max(1, proxy.size.width)))
                })
                .accessibilityElement()
                .accessibilityLabel("Comparison divider")
                .accessibilityValue("\(Int(split * 100)) percent before")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: split = min(1, split + 0.1)
                    case .decrement: split = max(0, split - 0.1)
                    @unknown default: break
                    }
                }
        }
    }
}

private extension View {
    func comparisonTag() -> some View {
        font(.subheadline.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .studioGlass()
    }
}
