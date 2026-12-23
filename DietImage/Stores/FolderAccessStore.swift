import AppKit
import Foundation
import DietImageKit
import Observation

/// Remembered folders the user explicitly authorized. Each is stored as a
/// security-scoped bookmark; access is started only while in use and always
/// balanced through `SecurityScopeLedger`.
@MainActor
@Observable
final class FolderAccessStore {
    private(set) var folders: [AuthorizedFolder] = []
    private var tokens: [UUID: AccessToken] = [:]
    private let defaultsKey = "DietImage.AuthorizedFolders.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([AuthorizedFolder].self, from: data) {
            folders = decoded
        }
        if !folders.isEmpty { Task { await refreshStaleness() } }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(folders) { UserDefaults.standard.set(data, forKey: defaultsKey) }
    }

    /// Resolving bookmarks can block on unmounted or network volumes, so it
    /// runs off the main thread after launch; only changes are saved.
    func refreshStaleness() async {
        let current = folders
        let refreshed = await Task.detached(priority: .utility) {
            current.map { folder -> AuthorizedFolder in
                var folder = folder
                switch Bookmarks.resolve(folder.bookmark) {
                case .resolved(let url, let stale):
                    folder.isStale = stale
                    if stale, let fresh = try? Bookmarks.make(for: url) {
                        folder.bookmark = fresh
                        folder.isStale = false
                    }
                case .unavailable:
                    folder.isStale = true
                }
                return folder
            }
        }.value
        var changed = false
        for folder in refreshed {
            guard let index = folders.firstIndex(where: { $0.id == folder.id }), folders[index] != folder else { continue }
            folders[index] = folder
            changed = true
        }
        if changed { save() }
    }

    func remember(_ url: URL) {
        guard !folders.contains(where: { $0.displayPath == url.path(percentEncoded: false) }),
              let bookmark = try? Bookmarks.make(for: url) else { return }
        folders.append(AuthorizedFolder(displayPath: url.path(percentEncoded: false), bookmark: bookmark))
        save()
    }

    /// Resolves and starts access; the caller must call `endAccess` later.
    func beginAccess(_ folder: AuthorizedFolder) async -> URL? {
        guard case .resolved(let url, _) = Bookmarks.resolve(folder.bookmark) else {
            markStale(folder.id)
            return nil
        }
        let token = await SecurityScopeLedger.shared.begin(url)
        if let previous = tokens[folder.id] { await SecurityScopeLedger.shared.end(previous) }
        tokens[folder.id] = token
        return url
    }

    func endAccess(_ folder: AuthorizedFolder) async {
        if let token = tokens.removeValue(forKey: folder.id) { await SecurityScopeLedger.shared.end(token) }
    }

    func revoke(_ folder: AuthorizedFolder) {
        Task { await endAccess(folder) }
        folders.removeAll { $0.id == folder.id }
        save()
    }

    func reauthorize(_ folder: AuthorizedFolder, with url: URL) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              let bookmark = try? Bookmarks.make(for: url) else { return }
        folders[index].bookmark = bookmark
        folders[index].displayPath = url.path(percentEncoded: false)
        folders[index].isStale = false
        save()
    }

    private func markStale(_ id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].isStale = true
        save()
    }

    func endAllAccess() async {
        for token in tokens.values { await SecurityScopeLedger.shared.end(token) }
        tokens.removeAll()
    }
}
