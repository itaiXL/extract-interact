import Foundation
import os

private nonisolated let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "Housekeeping")

nonisolated enum AppHousekeeping {

    /// Runs once per launch, off the main thread.
    static func runAtLaunch() {
        DispatchQueue.global(qos: .utility).async {
            let fileManager = FileManager.default
            let day: TimeInterval = 24 * 60 * 60

            if let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
                // Figure-scan results for files not opened in a month.
                removeItems(
                    in: caches.appendingPathComponent("ExtractInteract/FigureScans", isDirectory: true),
                    olderThan: Date().addingTimeInterval(-30 * day)
                )
                // Retired text indexes from older file revisions.
                removeItems(
                    in: caches.appendingPathComponent("ExtractInteract/TextIndex", isDirectory: true),
                    olderThan: Date().addingTimeInterval(-30 * day)
                )
                // Stale staged clipboard figures left from an earlier session.
                removeItems(
                    in: caches.appendingPathComponent("ExtractInteract/Clipboard", isDirectory: true),
                    olderThan: Date().addingTimeInterval(-day)
                )
            }

            // Shelf folders from viewers that did not close cleanly.
            removeItems(
                in: fileManager.temporaryDirectory,
                olderThan: Date().addingTimeInterval(-day),
                where: { $0.lastPathComponent.hasPrefix("ExtractInteractShelf-") }
            )
        }
    }

    /// Deletes the direct children of `folder` that were last modified before `cutoff` and pass `filter`.
    @discardableResult
    static func removeItems(in folder: URL, olderThan cutoff: Date, where filter: (URL) -> Bool = { _ in true }) -> [URL] {
        let fileManager = FileManager.default
        guard let children = try? fileManager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: []
        ) else { return [] }

        var removed: [URL] = []
        for child in children where filter(child) {
            guard let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified < cutoff else { continue }
            do {
                try fileManager.removeItem(at: child)
                removed.append(child)
            } catch {
                log.warning("Could not remove an expired cache item")
            }
        }
        return removed
    }
}
