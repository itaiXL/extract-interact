import SwiftUI
import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shouldSuppressWelcomeWindow: Bool = false
    static var isHidingLaunchWindow: Bool = false

    private static let launchWelcomeWindows = NSHashTable<NSWindow>.weakObjects()

    static func prepareWelcomeWindowForLaunch(_ window: NSWindow) {
        guard isHidingLaunchWindow, !(window is NSPanel),
              !PDFDocumentWindowManager.isViewerWindow(window) else { return }
        window.animationBehavior = .none
        window.alphaValue = 0
        launchWelcomeWindows.add(window)
    }

    static func releaseLaunchWelcomeWindows() {
        launchWelcomeWindows.removeAllObjects()
    }

    static func beginLaunchWindowHiding() {
        guard !isHidingLaunchWindow else { return }
        isHidingLaunchWindow = true
        for window in NSApp.windows {
            prepareWelcomeWindowForLaunch(window)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            endLaunchWindowHiding()
        }
    }

    static func endLaunchWindowHiding() {
        guard isHidingLaunchWindow else { return }
        isHidingLaunchWindow = false
        if shouldSuppressWelcomeWindow {
            hideWelcomeWindows()
        }
        for window in NSApp.windows where window.alphaValue == 0 {
            window.alphaValue = 1
        }
    }

    static func hideWelcomeWindows() {
        for window in NSApp.windows where !(window is NSPanel) && !PDFDocumentWindowManager.isViewerWindow(window) {
            if launchWelcomeWindows.contains(window) || shouldSuppressWelcomeWindow {
                window.orderOut(nil)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if DebugAutomationHarness.shared.runCLIIfRequested(arguments: ProcessInfo.processInfo.arguments) {
            AppDelegate.shouldSuppressWelcomeWindow = true
            AppDelegate.hideWelcomeWindows()
            return
        }
        #endif
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let wasStartedByUser = launchEvent?.eventClass == AEEventClass(kCoreEventClass)
            && launchEvent?.eventID == AEEventID(kAEOpenApplication)
        if !wasStartedByUser {
            AppDelegate.beginLaunchWindowHiding()
        }

        AppHousekeeping.runAtLaunch()
    }

    /// Whether this file is a PDF.
    ///
    /// The extension settles it for almost every file, and the declared type covers the rest: a
    /// PDF saved without an extension used to be turned away as though it were the wrong kind.
    static func isPDF(_ url: URL) -> Bool {
        PDFFileIdentifier.isPDF(url)
    }

    /// Says so when a file cannot be opened, instead of leaving an empty window and no reason.
    static func reportUnopenable(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = urls.count == 1
            ? "“\(first.lastPathComponent)” isn’t a PDF"
            : "Those \(urls.count) files aren’t PDFs"
        alert.informativeText = """
            Extract & Interact opens PDF files. For a Keynote or PowerPoint deck, export it to \
            PDF and open that.
            """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let (openable, rejected) = urls.partitioned(by: { AppDelegate.isPDF($0) })
        for url in openable {
            AppDelegate.shouldSuppressWelcomeWindow = true
            SecurityScopedBookmarkStore.shared.saveBookmark(for: url)
            PDFDocumentWindowManager.shared.openViewer(for: url)
            DispatchQueue.main.async {
                AppDelegate.hideWelcomeWindows()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                AppDelegate.hideWelcomeWindows()
            }
        }
        if !rejected.isEmpty {
            // After any that did open, so a mixed drop still opens what it can.
            DispatchQueue.main.async { AppDelegate.reportUnopenable(rejected) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        PDFDocumentWindowManager.shared.terminateReply()
    }

    func applicationWillTerminate(_ notification: Notification) {
        NativePDFExtractor.shared.flushClipboardBeforeTermination()
        SecurityScopedBookmarkStore.shared.endAllAccesses()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppDelegate.endLaunchWindowHiding()
        AppDelegate.releaseLaunchWelcomeWindows()
        AppDelegate.shouldSuppressWelcomeWindow = false
        NSApp.setActivationPolicy(.regular)
        if !flag {
            for window in sender.windows where !(window is NSPanel) && !PDFDocumentWindowManager.isViewerWindow(window) {
                window.alphaValue = 1
                window.makeKeyAndOrderFront(self)
                return false
            }
        }
        return true
    }
}

@main
struct ExtractInteractApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var viewerCommands = ViewerCommandCenter.shared
    @AppStorage(HotspotCopyFormatter.includeSourceDefaultsKey) private var copyTextWithSource = false

    var body: some Scene {
        WindowGroup(id: "welcome") {
            WelcomeDropView()
                .background(WelcomeWindowLaunchGuard())
                .onOpenURL { url in
                    guard AppDelegate.isPDF(url) else {
                        AppDelegate.reportUnopenable([url])
                        return
                    }
                    AppDelegate.shouldSuppressWelcomeWindow = true
                    SecurityScopedBookmarkStore.shared.saveBookmark(for: url)
                    PDFDocumentWindowManager.shared.openViewer(for: url)
                    AppDelegate.hideWelcomeWindows()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        AppDelegate.hideWelcomeWindows()
                    }
                }
                .onAppear {
                    if AppDelegate.shouldSuppressWelcomeWindow {
                        AppDelegate.hideWelcomeWindows()
                    }
                }
        }
        .windowResizability(.contentSize)
        .commands {
            SidebarCommands()

            CommandGroup(replacing: .newItem) {
                Button("Open PDF…") {
                    viewerCommands.presentOpenPanel()
                }
                .keyboardShortcut("o", modifiers: .command)

                Menu("Open Recent") {
                    ForEach(viewerCommands.recentDocuments, id: \.self) { url in
                        Button(url.lastPathComponent) {
                            viewerCommands.open(url)
                        }
                    }
                    if !viewerCommands.recentDocuments.isEmpty {
                        Divider()
                    }
                    Button("Clear Menu") {
                        viewerCommands.clearRecentDocuments()
                    }
                    .disabled(viewerCommands.recentDocuments.isEmpty)
                }
            }

            CommandMenu("Document") {
                Group {
                    Group {
                        Button("Save") { viewerCommands.perform(.save) }
                            .keyboardShortcut("s", modifiers: .command)
                        Button("Save Copy As…") { viewerCommands.perform(.saveCopy) }
                            .keyboardShortcut("s", modifiers: [.command, .shift])
                        Button("Open in Preview") { viewerCommands.perform(.openInPreview) }
                            .keyboardShortcut("p", modifiers: [.command, .option])
                        Button("Revert to Earlier Version…") { viewerCommands.perform(.revertToEarlierVersion) }
                        Button("Share…") { viewerCommands.perform(.share) }
                        Button("Print…") { viewerCommands.perform(.printDocument) }
                            .keyboardShortcut("p", modifiers: .command)
                        Divider()
                        Button("Find…") { viewerCommands.perform(.find) }
                            .keyboardShortcut("f", modifiers: .command)
                        Button("Bookmark This Page") { viewerCommands.perform(.toggleBookmark) }
                        Divider()
                    }
                    Menu("View") {
                        Button("Show or Hide Sidebar") { viewerCommands.perform(.toggleSidebar) }
                        Button("Show or Hide Markup Toolbar") { viewerCommands.perform(.toggleMarkupToolbar) }
                        Button("Continuous Scroll") { viewerCommands.perform(.toggleContinuousScroll) }
                        Divider()
                        Button("Zoom In") { viewerCommands.perform(.zoomIn) }
                        Button("Zoom Out") { viewerCommands.perform(.zoomOut) }
                        Button("Smart Fit") { viewerCommands.perform(.smartFit) }
                        Button("Fit to Width") { viewerCommands.perform(.fitToWidth) }
                        Divider()
                        Button("Show or Hide Figure Boxes (F)") { viewerCommands.perform(.toggleFigureBoxes) }
                        Button("Show or Hide Text Blocks (T)") { viewerCommands.perform(.toggleTextBlocks) }
                        Button("Loupe (`)") { viewerCommands.perform(.toggleLoupe) }
                    }
                    Menu("Go") {
                        Button("Back") { viewerCommands.perform(.goBack) }
                            .keyboardShortcut("[", modifiers: .command)
                        Button("Forward") { viewerCommands.perform(.goForward) }
                            .keyboardShortcut("]", modifiers: .command)
                        Divider()
                        Button("Previous Page") { viewerCommands.perform(.previousPage) }
                        Button("Next Page") { viewerCommands.perform(.nextPage) }
                    }
                    Menu("Markup") {
                        Button("Highlight (H)") { viewerCommands.perform(.highlight) }
                        Button("Underline (U)") { viewerCommands.perform(.underline) }
                        Button("Sticky Note (N)") { viewerCommands.perform(.stickyNote) }
                        Button("Text Box (A)") { viewerCommands.perform(.textBox) }
                    }
                    Menu("Page") {
                        Button("Copy Page as Image") { viewerCommands.perform(.copyPageImage) }
                        Button("Copy Page Text") { viewerCommands.perform(.copyPageText) }
                        Toggle("Add Source Line When Copying Text Blocks", isOn: $copyTextWithSource)
                        Button("Snip a Region (S)") { viewerCommands.perform(.snip) }
                        Divider()
                        Button("Rotate Left") { viewerCommands.perform(.rotateLeft) }
                        Button("Rotate Right") { viewerCommands.perform(.rotateRight) }
                    }
                }
                .disabled(!viewerCommands.hasActiveViewer)
            }

            CommandGroup(after: .windowArrangement) {
                Button("Merge All Windows into Tabs") {
                    NSApp.keyWindow?.mergeAllWindows(nil)
                }

                Button("Move Tab to New Window") {
                    NSApp.keyWindow?.moveTabToNewWindow(nil)
                }

                Divider()

                Button("Show Next Tab") {
                    NSApp.keyWindow?.selectNextTab(nil)
                }
                .keyboardShortcut("]", modifiers: [.command, .shift])

                Button("Show Previous Tab") {
                    NSApp.keyWindow?.selectPreviousTab(nil)
                }
                .keyboardShortcut("[", modifiers: [.command, .shift])

                Button("Toggle Tab Bar") {
                    NSApp.keyWindow?.toggleTabBar(nil)
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
            }
        }
    }
}

private struct WelcomeWindowLaunchGuard: NSViewRepresentable {
    final class GuardView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window = window {
                AppDelegate.prepareWelcomeWindowForLaunch(window)
            }
        }
    }

    func makeNSView(context: Context) -> GuardView { GuardView() }
    func updateNSView(_ nsView: GuardView, context: Context) {}
}

private extension Array {
    /// Splits into the elements that satisfy `predicate` and those that do not.
    func partitioned(by predicate: (Element) -> Bool) -> (matching: [Element], rest: [Element]) {
        var matching: [Element] = [], rest: [Element] = []
        for element in self { predicate(element) ? matching.append(element) : rest.append(element) }
        return (matching, rest)
    }
}
