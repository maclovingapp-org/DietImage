import Foundation

/// Balances `startAccessingSecurityScopedResource()` /
/// `stopAccessingSecurityScopedResource()` across concurrent users of the same
/// URL. The system call is made only on the first start and the last stop.
public actor SecurityScopeLedger {
    public static let shared = SecurityScopeLedger()

    public protocol Accessor: Sendable {
        func start(_ url: URL) -> Bool
        func stop(_ url: URL)
    }

    public struct SystemAccessor: Accessor {
        public init() {}
        public func start(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }
        public func stop(_ url: URL) { url.stopAccessingSecurityScopedResource() }
    }

    private struct Entry {
        var count: Int
        var started: Bool
    }

    private var entries: [String: Entry] = [:]
    private let accessor: any Accessor

    public init(accessor: any Accessor = SystemAccessor()) {
        self.accessor = accessor
    }

    /// Begins access. Returns a token that must be passed to `end`.
    public func begin(_ url: URL) -> AccessToken {
        let key = url.standardizedFileURL.path
        if var entry = entries[key] {
            entry.count += 1
            entries[key] = entry
        } else {
            let started = accessor.start(url)
            entries[key] = Entry(count: 1, started: started)
        }
        return AccessToken(key: key, url: url)
    }

    public func end(_ token: AccessToken) {
        guard var entry = entries[token.key] else { return }
        entry.count -= 1
        if entry.count <= 0 {
            if entry.started { accessor.stop(token.url) }
            entries[token.key] = nil
        } else {
            entries[token.key] = entry
        }
    }

    public func activeCount(for url: URL) -> Int { entries[url.standardizedFileURL.path]?.count ?? 0 }
    public var totalActive: Int { entries.values.reduce(0) { $0 + $1.count } }

    /// Runs `body` with balanced access to `url`.
    public func withAccess<T: Sendable>(to url: URL, _ body: @Sendable () async throws -> T) async rethrows -> T {
        let token = begin(url)
        defer { end(token) }
        return try await body()
    }
}

public struct AccessToken: Sendable, Hashable {
    let key: String
    let url: URL
}

/// A remembered folder the user explicitly authorized.
public struct AuthorizedFolder: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var displayPath: String
    public var bookmark: Data
    public var addedAt: Date
    public var isStale: Bool

    public init(id: UUID = UUID(), displayPath: String, bookmark: Data, addedAt: Date = Date(), isStale: Bool = false) {
        self.id = id
        self.displayPath = displayPath
        self.bookmark = bookmark
        self.addedAt = addedAt
        self.isStale = isStale
    }

    public var name: String { (displayPath as NSString).lastPathComponent }
}

public enum BookmarkResolution: Sendable {
    case resolved(URL, isStale: Bool)
    case unavailable(String)
}

public enum Bookmarks {
    public static func make(for url: URL) throws -> Data {
        try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public static func resolve(_ data: Data) -> BookmarkResolution {
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            return .resolved(url, isStale: stale)
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }
}
