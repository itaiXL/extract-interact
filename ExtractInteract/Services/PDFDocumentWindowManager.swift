import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "NativeDocumentViewer")

// MARK: - Native Document Window Manager
@MainActor
public final class PDFDocumentWindowManager: NSObject, NSWindowDelegate {
    public static let shared = PDFDocumentWindowManager()

    private var openWindows: [URL: NSWindowController] = [:]

    static let viewerWindowIdentifier = NSUserInterfaceItemIdentifier("ExtractInteractDocumentViewer")
    private static let sharedFrameName = "ExtractInteractViewer"

    /// True for the standalone document viewer windows this manager creates.
    static func isViewerWindow(_ window: NSWindow) -> Bool {
        window.identifier == viewerWindowIdentifier
    }

    // MARK: Viewer sessions (saving on quit and on close)

    struct ViewerSession {
        let window: () -> NSWindow?
        let canClose: () -> Bool
        let flush: () -> Bool
        let saveIfNeeded: () -> Void
        let perform: (ViewerCommand) -> Void
        /// Capture the closing canvas before SwiftUI clears the weak view reference.
        let makeCloseCleanup: () -> (() -> Bool)
    }

    private var sessions: [UUID: ViewerSession] = [:]
    private var idleCleanup: Task<Void, Never>?

    private func scheduleIdleCleanup() {
        guard openWindows.isEmpty, sessions.isEmpty else { return }
        idleCleanup?.cancel()
        idleCleanup = Task { @MainActor [weak self] in
            // A tab change or an immediate reopen must not purge active work.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self, self.openWindows.isEmpty, self.sessions.isEmpty else { return }
            SlideThumbnailCache.shared.releaseIdleResources()
            NativePDFExtractor.shared.discardImagePreviews()
        }
    }
    /// The viewer that was in front most recently, so a command still reaches a viewer when the
    /// key window cannot be matched at that instant.
    private var lastActiveSessionID: UUID?
    private var keyWindowObservers: [NSObjectProtocol] = []
    private var deactivationSaveTask: Task<Void, Never>?

    func registerSession(_ session: ViewerSession, id: UUID) {
        idleCleanup?.cancel()
        sessions[id] = session
        observeKeyWindowIfNeeded()
        DispatchQueue.main.async { self.updateActiveViewer() }
    }

    func unregisterSession(id: UUID) {
        sessions.removeValue(forKey: id)
        if lastActiveSessionID == id { lastActiveSessionID = nil }
        updateActiveViewer()
    }

    /// Re-checks which viewer the Document menu points at.
    ///
    /// Called when a viewer's PDF view first appears. A session registers from `onAppear`, before
    /// the view it identifies itself by exists, so the check that followed registration found no
    /// window and switched the menu off. When the window was already key — which it is for every
    /// document opened into a new window — no further key-window notification ever arrived, and
    /// the whole Document menu stayed greyed out for the life of the window.
    func refreshActiveViewer() {
        updateActiveViewer()
        // A view is handed over before it is placed in a window, so the answer is taken again
        // once the hierarchy has settled rather than left wrong until the next window change.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.updateActiveViewer() }
        }
    }

    private func observeKeyWindowIfNeeded() {
        guard keyWindowObservers.isEmpty else { return }
        // Main-window and app-activation changes count too: a window can be key before its viewer
        // has registered, and coming back to the app is the other moment the answer can change.
        for name in [NSWindow.didBecomeMainNotification, NSApplication.didBecomeActiveNotification] {
            keyWindowObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateActiveViewer() }
            })
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyWindowObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateActiveViewer() }
            })
        }
        keyWindowObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                // Skip when the whole app is deactivating — `didResignActiveNotification` handles all windows once.
                guard NSApp.isActive, let self, let window = note.object as? NSWindow else { return }
                let matchingIDs = self.sessions.compactMap { $0.value.window() === window ? $0.key : nil }
                guard !matchingIDs.isEmpty else { return }
                self.deactivationSaveTask?.cancel()
                self.deactivationSaveTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard !Task.isCancelled, let self else { return }
                    for id in matchingIDs {
                        self.sessions[id]?.saveIfNeeded()
                    }
                }
            }
        })
        keyWindowObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.deactivationSaveTask?.cancel()
                self.deactivationSaveTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard !Task.isCancelled, let self, !NSApp.isActive else { return }
                    self.sessions.values.forEach { $0.saveIfNeeded() }
                }
            }
        })
    }

    /// Points the menu bar's Document menu at the viewer in front, and keeps it enabled while any
    /// document is open.
    ///
    /// It used to be enabled only while the key window could be matched to a session at that exact
    /// moment, and a session registers from `onAppear`, before the view it is recognised by
    /// exists. For a document opened into a new window — every document — the window was already
    /// key, so no later key-window notification arrived to put the answer right and the entire
    /// Document menu stayed greyed out for the life of the window: no Find, no Zoom, no Rotate, no
    /// Bookmark, and every keyboard shortcut in it dead.
    ///
    /// The menu bar can only be reached while the app is active, so "a document is open" is the
    /// precondition a reader expects. Which viewer a command goes to is tracked separately, and
    /// falls back to the one that was in front most recently.
    private func updateActiveViewer() {
        // `keyWindow` is nil while the app is inactive and briefly while focus is being handed
        // over; the main window is the right answer in both cases.
        let focused = NSApp.keyWindow ?? NSApp.mainWindow
        if let focused {
            if focused.isSheet || focused.attachedSheet != nil {
                ViewerCommandCenter.shared.setActiveViewer(nil)
                return
            }
            if let match = sessions.first(where: { $0.value.window() === focused }) {
                lastActiveSessionID = match.key
            } else if !Self.isViewerWindow(focused) && focused.isVisible {
                ViewerCommandCenter.shared.setActiveViewer(nil)
                return
            }
        }
        let visibleSessions = sessions.values.filter {
            guard let w = $0.window() else { return false }
            return w.isVisible && !w.isMiniaturized
        }
        let target: ViewerSession? = {
            if let id = lastActiveSessionID,
               let s = sessions[id],
               let w = s.window(),
               w.isVisible && !w.isMiniaturized {
                return s
            }
            return visibleSessions.first
        }()
        ViewerCommandCenter.shared.setActiveViewer(target?.perform)
    }

    /// Saves every open viewer's pending edits. Called when the app is about to quit.
    @discardableResult
    func flushAllPendingSaves() -> Bool {
        // A save may present a sheet and reenter AppKit. Work on a snapshot.
        var ready = true
        for session in Array(sessions.values) {
            if !session.canClose() || !session.flush() { ready = false }
        }
        return ready
    }

    /// Keeps the open-window registry in step when a viewer window starts showing a different file.
    func viewerWindow(_ window: NSWindow, didSwitchTo newURL: URL) {
        let standardURL = newURL.standardizedFileURL
        guard let entry = openWindows.first(where: { $0.value.window === window }) else { return }
        guard entry.key != standardURL else { return }
        let scoped = SecurityScopedBookmarkStore.shared.beginAccessing(standardURL)
        let scopedStandard = scoped.standardizedFileURL
        if let existing = openWindows[scopedStandard], let existingWindow = existing.window, existingWindow !== window {
            SecurityScopedBookmarkStore.shared.endAccessing(scoped)
            #if DEBUG
            if DebugAutomationHarness.isAutomationMode {
                existingWindow.orderBack(nil)
                return
            }
            #endif
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }
        SecurityScopedBookmarkStore.shared.endAccessing(entry.key)
        openWindows.removeValue(forKey: entry.key)
        openWindows[scopedStandard] = entry.value
        ViewerCommandCenter.shared.noteOpened(scoped)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        for session in Array(sessions.values) where session.window() === sender {
            guard session.canClose(), session.flush() else { return false }
        }
        return true
    }

    /// Saves all open viewer edits cleanly on quit.
    func terminateReply() -> NSApplication.TerminateReply {
        flushAllPendingSaves() ? .terminateNow : .terminateCancel
    }

    public func openViewer(for fileURL: URL, asTabIn existingWindow: NSWindow? = nil) {
        idleCleanup?.cancel()
        let standardURL = fileURL.standardizedFileURL
        guard PDFFileIdentifier.isPDF(standardURL) else {
            log.notice("Ignoring unsupported non-PDF file")
            return
        }

        let scopedURL = SecurityScopedBookmarkStore.shared.beginAccessing(standardURL)
        let scopedStandard = scopedURL.standardizedFileURL

        // If window already exists for this document, bring it front
        if let controller = openWindows[scopedStandard], let window = controller.window {
            SecurityScopedBookmarkStore.shared.endAccessing(scopedURL)
            #if DEBUG
            if DebugAutomationHarness.isAutomationMode {
                window.orderBack(nil)
                return
            }
            #endif
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        guard FileManager.default.fileExists(atPath: scopedURL.path) else {
            SecurityScopedBookmarkStore.shared.endAccessing(scopedURL)
            return
        }

        let window = makeViewerWindow(for: scopedURL)
        if let front = openWindows.values.compactMap(\.window).last(where: { $0.isVisible }) {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: front.frame.minX, y: front.frame.maxY)))
        }

        let controller = NSWindowController(window: window)
        window.delegate = self
        openWindows[scopedStandard] = controller
        ViewerCommandCenter.shared.noteOpened(scopedURL)

        NSApp.setActivationPolicy(.regular)

        AppDelegate.shouldSuppressWelcomeWindow = true
        AppDelegate.hideWelcomeWindows()
        DispatchQueue.main.async { AppDelegate.hideWelcomeWindows() }

        #if DEBUG
        if DebugAutomationHarness.isAutomationMode {
            if let existing = existingWindow {
                existing.addTabbedWindow(window, ordered: .above)
                existing.tabGroup?.selectedWindow = window
            }
            window.orderBack(nil)
            return
        }
        #endif

        if let existing = existingWindow {
            existing.addTabbedWindow(window, ordered: .above)
            existing.tabGroup?.selectedWindow = window
            window.makeKeyAndOrderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Builds a viewer window for a PDF: a standard titled window whose title, subtitle and toolbar
    /// come from the SwiftUI viewer inside it.
    func makeViewerWindow(for standardURL: URL) -> NSWindow {
        let viewerView = NativePDFDocumentViewer(fileURL: standardURL, isEmbedded: false)
        let hostingController = NSHostingController(rootView: viewerView)
        hostingController.sceneBridgingOptions = [.title, .toolbars]

        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.representedURL = standardURL
        window.title = standardURL.lastPathComponent

        NSWindow.allowsAutomaticWindowTabbing = true
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "ExtractInteractViewerTabGroup"

        window.minSize = NSSize(width: 480, height: 360)

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetWidth = min(1200.0, screenFrame.width * 0.85)
        let targetHeight = min(900.0, screenFrame.height * 0.88)
        window.setContentSize(NSSize(width: targetWidth, height: targetHeight))
        window.center()
        window.identifier = Self.viewerWindowIdentifier
        window.setFrameUsingName(Self.sharedFrameName)
        return window
    }

    public func closeViewer(for fileURL: URL) {
        let standardURL = fileURL.standardizedFileURL
        if let controller = openWindows[standardURL], let window = controller.window {
            // Let the delegate veto a failed flush. windowWillClose owns cleanup.
            window.performClose(nil)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        if let closingWindow = notification.object as? NSWindow {
            let closingIDs = sessions.compactMap { $0.value.window() === closingWindow ? $0.key : nil }
            var cleanup: [() -> Bool] = []
            for id in closingIDs {
                if let session = sessions[id], session.canClose(), session.flush() {
                    cleanup.append(session.makeCloseCleanup())
                }
                sessions.removeValue(forKey: id)
                if lastActiveSessionID == id { lastActiveSessionID = nil }
            }
            if Self.isViewerWindow(closingWindow), !closingWindow.styleMask.contains(.fullScreen) {
                closingWindow.saveFrame(usingName: Self.sharedFrameName)
            }
            let closedURLs = openWindows.filter { $0.value.window == closingWindow }.map(\.key)
            openWindows = openWindows.filter { $0.value.window != closingWindow }
            for closedURL in closedURLs {
                SecurityScopedBookmarkStore.shared.endAccessing(closedURL)
            }
            // AppKit may retain the closed window (including its SwiftUI host).
            // Managed viewers are recreated on reopen. Release document content
            // after the close notification and any synchronous flush have finished.
            if !closedURLs.isEmpty, cleanup.count == closingIDs.count {
                // isVisible can remain true during a close animation. Match the exact
                // controller instead, so a replacement viewer or tab is never detached.
                let host = closingWindow.contentViewController
                let undo = closingWindow.undoManager
                DispatchQueue.main.async { [weak closingWindow, cleanup] in
                    if let current = closingWindow?.contentViewController, current !== host { return }
                    for release in cleanup {
                        guard release() else { return }
                    }
                    // Undo closures can hold entire original documents and image
                    // snapshots. Remove them only for this permanently closed window.
                    if !cleanup.isEmpty { undo?.removeAllActions() }
                    closingWindow?.toolbar = nil
                    closingWindow?.contentViewController = nil
                    self.scheduleIdleCleanup()
                }
            }
            updateActiveViewer()
        }
    }
}
