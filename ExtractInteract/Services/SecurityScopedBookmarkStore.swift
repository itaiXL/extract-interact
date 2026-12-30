import Foundation
import os

private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "SecurityBookmarks")

/// Persists app-scoped security-scoped bookmarks for user-selected PDFs so Open Recent
/// and the Welcome screen can reopen files across launches inside the App Sandbox.
@MainActor
final class SecurityScopedBookmarkStore {
    static let shared = SecurityScopedBookmarkStore()

    private let defaultsKey = "ExtractInteract_RecentSecurityBookmarks"
    private let maxRecentCount = 12
    private var activeAccessCounts: [URL: Int] = [:]
    private var activeScopedURLs: [URL: URL] = [:]

    private init() {}

    /// Stores or refreshes an app-scoped security bookmark for `url` (newest first).
    func saveBookmark(for url: URL) {
        let standard = url.standardizedFileURL
        guard standard.isFileURL,
              let data = try? standard.bookmarkData(
                  options: .withSecurityScope,
                  includingResourceValuesForKeys: nil,
                  relativeTo: nil
              ) else {
            return
        }

        var existing = UserDefaults.standard.array(forKey: defaultsKey) as? [Data] ?? []
        existing.removeAll { candidate in
            var stale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: candidate,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) else {
                return true
            }
            return resolved.standardizedFileURL == standard
        }
        existing.insert(data, at: 0)
        if existing.count > maxRecentCount {
            existing = Array(existing.prefix(maxRecentCount))
        }
        UserDefaults.standard.set(existing, forKey: defaultsKey)
    }

    /// Resolves persisted security-scoped bookmarks into readable recent PDF URLs (newest first).
    func resolvedRecentURLs() -> [URL] {
        let stored = UserDefaults.standard.array(forKey: defaultsKey) as? [Data] ?? []
        var urls: [URL] = []
        var refreshed: [Data] = []
        var changed = false

        for data in stored {
            var isStale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else {
                changed = true
                continue
            }
            let standard = resolved.standardizedFileURL
            guard PDFFileIdentifier.isPDF(standard) else {
                changed = true
                continue
            }
            urls.append(standard)
            if isStale,
               let renewed = try? standard.bookmarkData(
                   options: .withSecurityScope,
                   includingResourceValuesForKeys: nil,
                   relativeTo: nil
               ) {
                refreshed.append(renewed)
                changed = true
            } else {
                refreshed.append(data)
            }
        }

        if changed {
            UserDefaults.standard.set(refreshed, forKey: defaultsKey)
        }
        return urls
    }

    /// Resolves the saved security-scoped URL matching `url`, starts accessing it, and retains the token.
    @discardableResult
    func beginAccessing(_ url: URL) -> URL {
        let standard = url.standardizedFileURL
        if let count = activeAccessCounts[standard], count > 0 {
            activeAccessCounts[standard] = count + 1
            return activeScopedURLs[standard] ?? standard
        }

        let target = resolvedBookmarkURL(matching: standard) ?? standard
        if target.startAccessingSecurityScopedResource() {
            activeAccessCounts[standard] = 1
            activeScopedURLs[standard] = target
            return target
        }
        if standard.startAccessingSecurityScopedResource() {
            activeAccessCounts[standard] = 1
            activeScopedURLs[standard] = standard
            return standard
        }
        return standard
    }

    /// Balances `beginAccessing(_:)` when a viewer window closes.
    func endAccessing(_ url: URL) {
        let standard = url.standardizedFileURL
        guard let count = activeAccessCounts[standard], count > 0 else { return }
        if count == 1 {
            activeAccessCounts.removeValue(forKey: standard)
            if let scoped = activeScopedURLs.removeValue(forKey: standard) {
                scoped.stopAccessingSecurityScopedResource()
            }
        } else {
            activeAccessCounts[standard] = count - 1
        }
    }

    func clearBookmarks() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    func endAllAccesses() {
        for (_, scoped) in activeScopedURLs {
            scoped.stopAccessingSecurityScopedResource()
        }
        activeScopedURLs.removeAll()
        activeAccessCounts.removeAll()
    }

    private func resolvedBookmarkURL(matching url: URL) -> URL? {
        let stored = UserDefaults.standard.array(forKey: defaultsKey) as? [Data] ?? []
        for data in stored {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), resolved.standardizedFileURL == url {
                if isStale {
                    log.debug("Refreshed a stale security bookmark")
                    saveBookmark(for: resolved)
                }
                return resolved
            }
        }
        return nil
    }
}
