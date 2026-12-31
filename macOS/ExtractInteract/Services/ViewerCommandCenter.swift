import AppKit
import Observation
import UniformTypeIdentifiers

/// Everything the Document menu can ask a viewer to do.
enum ViewerCommand {
    case save, saveCopy, openInPreview
    case find
    case toggleSidebar, toggleContinuousScroll, toggleMarkupToolbar
    case zoomIn, zoomOut, smartFit, fitToWidth
    case previousPage, nextPage, goBack, goForward
    case printDocument, share, revertToEarlierVersion
    case rotateLeft, rotateRight
    case toggleBookmark
    case highlight, underline, stickyNote, textBox
    case snip, toggleLoupe, toggleFigureBoxes, toggleTextBlocks
    case copyPageImage, copyPageText
}

@Observable
@MainActor
final class ViewerCommandCenter {
    static let shared = ViewerCommandCenter()

    /// True while the key window contains a document viewer; the Document menu is enabled only then.
    private(set) var hasActiveViewer = false

    /// Most recent first. Backed by app-scoped security bookmarks so reopening works across launches.
    private(set) var recentDocuments: [URL] = []

    private var performInActiveViewer: ((ViewerCommand) -> Void)?

    private init() {
        var combined: [URL] = []
        var seen: Set<URL> = []
        for url in SecurityScopedBookmarkStore.shared.resolvedRecentURLs() + NSDocumentController.shared.recentDocumentURLs {
            let std = url.standardizedFileURL
            guard PDFFileIdentifier.isPDF(std), seen.insert(std).inserted else { continue }
            combined.append(std)
        }
        recentDocuments = Array(combined.prefix(12))
    }

    /// Called by the window manager whenever the key window or the set of viewers changes.
    func setActiveViewer(_ perform: ((ViewerCommand) -> Void)?) {
        performInActiveViewer = perform
        let isActive = (perform != nil)
        if hasActiveViewer != isActive {
            hasActiveViewer = isActive
        }
    }

    func perform(_ command: ViewerCommand) {
        performInActiveViewer?(command)
    }

    // MARK: - Opening documents

    /// Records a document the user opened, for File ▸ Open Recent, Welcome recents, and security bookmarks.
    func noteOpened(_ url: URL) {
        let standard = url.standardizedFileURL
        SecurityScopedBookmarkStore.shared.saveBookmark(for: standard)
        NSDocumentController.shared.noteNewRecentDocumentURL(standard)
        var updated = recentDocuments.filter { $0.standardizedFileURL != standard }
        updated.insert(standard, at: 0)
        recentDocuments = Array(updated.prefix(12))
    }

    func clearRecentDocuments() {
        SecurityScopedBookmarkStore.shared.clearBookmarks()
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentDocuments = []
    }

    func open(_ url: URL) {
        let scopedURL = SecurityScopedBookmarkStore.shared.beginAccessing(url)
        defer { SecurityScopedBookmarkStore.shared.endAccessing(url) }
        guard FileManager.default.fileExists(atPath: scopedURL.path) else {
            recentDocuments.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
            NSSound.beep()
            return
        }
        PDFDocumentWindowManager.shared.openViewer(for: scopedURL)
    }

    /// File ▸ Open PDF…: opens one or more user-selected PDF files via Powerbox.
    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.pdf]
        panel.prompt = "Open"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            SecurityScopedBookmarkStore.shared.saveBookmark(for: url)
            PDFDocumentWindowManager.shared.openViewer(for: url)
        }
    }
}
