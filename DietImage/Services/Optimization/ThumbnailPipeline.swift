import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Downsampled thumbnails and previews. ImageIO decodes directly at the
/// requested pixel size, so full-resolution images are never held for rows.
/// A bounded LRU cache is keyed by file identity, modification date and size.
public actor ThumbnailPipeline {
    public static let shared = ThumbnailPipeline(capacityBytes: 48 * 1024 * 1024)

    public struct Key: Hashable, Sendable {
        public var path: String
        public var modification: Date
        public var fileSize: Int64
        public var maxPixelSize: Int
    }

    private struct Entry {
        var image: CGImage
        var cost: Int
        var lastUse: UInt64
    }

    private struct Flight {
        var task: Task<CGImage?, Never>
        /// Callers still waiting. When rows scroll away their tasks are
        /// cancelled; a decode nobody waits for any more is skipped.
        var waiters: Int
    }

    private var entries: [Key: Entry] = [:]
    private var totalCost = 0
    private var clock: UInt64 = 0
    private let capacityBytes: Int
    private var inFlight: [Key: Flight] = [:]
    /// Decodes run a few at a time; the newest request goes first, so the rows
    /// on screen decode before ones that were scrolled past.
    private let maxConcurrentDecodes = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    private var activeDecodes = 0
    private var decodeQueue: [CheckedContinuation<Void, Never>] = []

    public init(capacityBytes: Int) {
        self.capacityBytes = capacityBytes
    }

    public var cachedBytes: Int { totalCost }
    public var cachedCount: Int { entries.count }

    public nonisolated static func key(for url: URL, maxPixelSize: Int) -> Key? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        return Key(path: url.standardizedFileURL.path, modification: values.contentModificationDate ?? .distantPast,
                   fileSize: Int64(values.fileSize ?? 0), maxPixelSize: maxPixelSize)
    }

    /// The key is read from disk before entering the actor, so cache hits never
    /// queue behind file-system calls.
    public nonisolated func thumbnail(for url: URL, maxPixelSize: Int) async -> CGImage? {
        guard let key = Self.key(for: url, maxPixelSize: maxPixelSize) else { return nil }
        return await withTaskCancellationHandler {
            await image(for: key, url: url)
        } onCancel: {
            Task { await self.abandon(key) }
        }
    }

    private func image(for key: Key, url: URL) async -> CGImage? {
        clock += 1
        if var entry = entries[key] {
            entry.lastUse = clock
            entries[key] = entry
            return entry.image
        }
        if var flight = inFlight[key] {
            flight.waiters += 1
            inFlight[key] = flight
            return await flight.task.value
        }
        let task = Task.detached(priority: .utility) { [weak self] () -> CGImage? in
            guard let self, await self.beginDecode(for: key) else { return nil }
            let image = ThumbnailPipeline.render(url: url, maxPixelSize: key.maxPixelSize)
            await self.endDecode()
            return image
        }
        inFlight[key] = Flight(task: task, waiters: 1)
        let image = await task.value
        if inFlight[key]?.task == task { inFlight[key] = nil }
        if let image { insert(image, for: key) }
        return image
    }

    private func abandon(_ key: Key) {
        guard var flight = inFlight[key] else { return }
        flight.waiters -= 1
        inFlight[key] = flight
    }

    /// Waits for a decode slot; false if nobody wants this image any more.
    private func beginDecode(for key: Key) async -> Bool {
        if activeDecodes >= maxConcurrentDecodes {
            await withCheckedContinuation { decodeQueue.append($0) }
        }
        guard (inFlight[key]?.waiters ?? 0) > 0 else {
            resumeNextDecode()
            return false
        }
        activeDecodes += 1
        return true
    }

    private func endDecode() {
        activeDecodes -= 1
        resumeNextDecode()
    }

    private func resumeNextDecode() {
        if activeDecodes < maxConcurrentDecodes, let next = decodeQueue.popLast() { next.resume() }
    }

    private func insert(_ image: CGImage, for key: Key) {
        let cost = image.bytesPerRow * image.height
        clock += 1
        entries[key] = Entry(image: image, cost: cost, lastUse: clock)
        totalCost += cost
        while totalCost > capacityBytes, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            totalCost -= oldest.value.cost
            entries[oldest.key] = nil
        }
    }

    public func removeAll() {
        entries.removeAll()
        totalCost = 0
    }

    /// Renders a thumbnail synchronously (callers are off the main actor).
    public nonisolated static func render(url: URL, maxPixelSize: Int) -> CGImage? {
        autoreleasepool {
            if case .format(.svg) = FormatSniffer.sniff(url: url) {
                guard let data = try? Data(contentsOf: url) else { return nil }
                return PixelComparison.renderSVG(data, maximumSide: maxPixelSize)
            }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            // Small row thumbnails can use a file's embedded thumbnail (common in
            // JPEG and HEIC) instead of decoding the full image.
            let options: [CFString: Any] = [
                maxPixelSize <= 128 ? kCGImageSourceCreateThumbnailFromImageIfAbsent
                    : kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }

    /// A preview frame for animated images (index clamped).
    public nonisolated static func renderFrame(url: URL, index: Int, maxPixelSize: Int) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            let count = CGImageSourceGetCount(source)
            guard count > 0 else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, min(max(0, index), count - 1), options as CFDictionary)
        }
    }
}
