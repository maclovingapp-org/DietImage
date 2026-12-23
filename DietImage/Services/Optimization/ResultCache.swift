import Foundation

/// Remembers only facts Diet Image actually measured: "content X processed
/// with settings S by engines E produced nothing smaller". Keys include the
/// content hash, every setting that affects output, and engine versions, so any
/// change invalidates entries. No image data is stored.
public actor ResultCache {
    public static let shared = ResultCache(file: AppPaths.caches.appending(path: "known-optimal.json"))

    public static let maximumEntries = 5000

    private let file: URL?
    private var entries: [String: Date] = [:]
    private var loaded = false
    private var dirty = false
    public private(set) var hits = 0

    public init(file: URL?) {
        self.file = file
    }

    public static func key(contentSHA256: String, settings: OptimizationSettings, engineFingerprint: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let settingsData = (try? encoder.encode(settings)) ?? Data()
        return Hashing.sha256(Data((contentSHA256 + "|" + Hashing.sha256(settingsData) + "|" + engineFingerprint).utf8))
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let file, let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data) else { return }
        entries = decoded
    }

    public func isKnownOptimal(_ key: String) -> Bool {
        loadIfNeeded()
        if entries[key] != nil {
            entries[key] = Date()
            hits += 1
            return true
        }
        return false
    }

    public func recordOptimal(_ key: String) {
        loadIfNeeded()
        entries[key] = Date()
        if entries.count > Self.maximumEntries {
            let overflow = entries.count - Self.maximumEntries
            for (oldKey, _) in entries.sorted(by: { $0.value < $1.value }).prefix(overflow) { entries[oldKey] = nil }
        }
        dirty = true
        persistSoon()
    }

    public var count: Int {
        loadIfNeeded()
        return entries.count
    }

    public func removeAll() {
        entries.removeAll()
        loaded = true
        dirty = true
        persist()
    }

    private var persistScheduled = false

    private func persistSoon() {
        guard !persistScheduled else { return }
        persistScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            self.persist()
        }
    }

    public func persist() {
        persistScheduled = false
        guard dirty, let file else { return }
        dirty = false
        do {
            try AppPaths.ensureDirectory(file.deletingLastPathComponent())
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
        } catch {
            Log.pipeline.error("Cache persist failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
