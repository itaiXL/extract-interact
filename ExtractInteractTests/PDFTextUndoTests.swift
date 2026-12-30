import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Undoing a text edit after the editor has gone away.
///
/// `NSTextView` registers its typing undo with *itself* as the target, and `NSUndoManager` does
/// not retain targets. Let those actions reach the document's undo manager and the next `⌘Z`
/// after an edit finishes sends `_undoRedoTextOperation:` to a freed view — `EXC_BAD_ACCESS`,
/// not a glitch. These tests drive the real editing path and then undo, so a regression crashes
/// the suite rather than hiding.
@MainActor
final class PDFTextUndoTests: XCTestCase {

    private func hostedViewer() throws -> (CustomPDFView, NSWindow, PDFDocument, PDFPage) {
        let document = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Heading to edit", at: CGPoint(x: 60, y: 340), fontSize: 16),
            .init("Body text beneath it", at: CGPoint(x: 60, y: 260), fontSize: 12)
        ])])
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let window = NSWindow(
            contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePage
        view.autoScales = false
        view.document = document
        view.scaleFactor = 1.0
        window.orderBack(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        return (view, window, document, try XCTUnwrap(document.page(at: 0)))
    }

    private func overlayView(in view: NSView) -> PDFOverlayView? {
        if let found = view as? PDFOverlayView { return found }
        for subview in view.subviews {
            if let found = overlayView(in: subview) { return found }
        }
        return nil
    }

    private func pump(_ seconds: TimeInterval = 0.15) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - One ⌘Z across paragraphs

    /// In Edit Mode clicking the next paragraph commits the last one and opens a new editor at
    /// once. ⌘Z there used to reach only the new editor's empty stack, so the edit just made was
    /// out of reach. Now it closes the new editor and undoes the commit.
    func testUndoReachesTheLastCommitWhileTheNextParagraphIsOpen() throws {
        let (view, window, document, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }
        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.removeAllActions()
        let overlay = try XCTUnwrap(overlayView(in: view))

        let heading = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: heading.bounds(for: page), text: heading.string ?? "", on: page, selection: heading
        )
        let first = try XCTUnwrap(overlay.inlineTextView)
        first.setSelectedRange(NSRange(location: 0, length: 0))
        first.insertText("Revised ", replacementRange: NSRange(location: 0, length: 0))
        pump()
        overlay.endInlineEditing(commit: true)
        pump()

        let store = try XCTUnwrap(PDFImageLayerStore.store(for: document))
        XCTAssertEqual(store.textItems(onPage: 0).filter(\.isCommitted).count, 1)

        let body = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 260)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: body.bounds(for: page), text: body.string ?? "", on: page, selection: body
        )
        let next = try XCTUnwrap(overlay.inlineTextView)
        let undoItem = NSMenuItem(title: "Undo", action: #selector(InlinePDFTextView.undo(_:)), keyEquivalent: "z")
        XCTAssertTrue(next.validateUserInterfaceItem(undoItem), "Edit ▸ Undo must be enabled")

        next.undo(nil)
        pump()

        XCTAssertNil(overlay.inlineTextView, "The open editor closes")
        XCTAssertTrue(store.textItems(onPage: 0).filter(\.isCommitted).isEmpty, "The heading edit is undone")
        XCTAssertTrue(undoManager.canRedo, "And can be redone")
    }

    /// Typing in the open editor is undone first; only then does ⌘Z reach the document.
    func testUndoTakesBackTypingBeforeReachingTheDocument() throws {
        let (view, window, _, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }
        let overlay = try XCTUnwrap(overlayView(in: view))
        var reachedDocument = false

        let heading = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: heading.bounds(for: page), text: heading.string ?? "", on: page, selection: heading
        )
        let textView = try XCTUnwrap(overlay.inlineTextView)
        textView.undoPastSession = { reachedDocument = true; return true }
        let before = textView.string
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.insertText("New ", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        pump()

        textView.undo(nil)
        XCTAssertEqual(textView.string, before, "Typing is undone first")
        XCTAssertFalse(reachedDocument)

        textView.undo(nil)
        XCTAssertTrue(reachedDocument, "With typing exhausted, ⌘Z goes on to the document")
        overlay.endInlineEditing(commit: false)
    }

    /// Clicking into text and leaving it writes nothing and leaves nothing to undo.
    func testClickingInAndOutChangesNothing() throws {
        let (view, window, document, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }
        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.removeAllActions()
        let overlay = try XCTUnwrap(overlayView(in: view))

        let heading = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: heading.bounds(for: page), text: heading.string ?? "", on: page, selection: heading
        )
        XCTAssertNotNil(overlay.inlineTextView)
        overlay.endInlineEditing(commit: true)
        pump()

        let store = try XCTUnwrap(PDFImageLayerStore.store(for: document))
        XCTAssertTrue(store.textItems(onPage: 0).isEmpty, "Nothing was committed")
        XCTAssertFalse(undoManager.canUndo, "And nothing waits on the undo stack")
    }

    // MARK: - Isolation

    /// The whole fix in one assertion: the editor's typing undo is its own, never the document's.
    func testTheInlineEditorsUndoManagerIsNotTheWindows() throws {
        let (view, window, _, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }

        let overlay = try XCTUnwrap(overlayView(in: view))
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page),
            text: selection.string ?? "",
            on: page,
            selection: selection
        )
        let textView = try XCTUnwrap(overlay.inlineTextView)

        XCTAssertTrue(
            textView.undoManager === textView.typingUndoManager,
            "The editor must answer with its own manager, not the responder chain's"
        )
        XCTAssertFalse(
            textView.undoManager === window.undoManager,
            "Typing undo must never land on the document's stack"
        )
        XCTAssertTrue(
            overlay.undoManager(for: textView) === textView.typingUndoManager,
            "The delegate hook must agree with the override"
        )

        overlay.endInlineEditing(commit: false)
    }

    /// Keystrokes go on the editor's own stack. The document's stays empty until a commit, which
    /// is what makes one `⌘Z` undo a whole session instead of one character of it.
    func testKeystrokesDoNotReachTheDocumentUndoStack() throws {
        let (view, window, _, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }

        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.removeAllActions()

        let overlay = try XCTUnwrap(overlayView(in: view))
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page),
            text: selection.string ?? "",
            on: page,
            selection: selection
        )
        let textView = try XCTUnwrap(overlay.inlineTextView)

        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.insertText("Revised ", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        textView.insertText("again ", replacementRange: NSRange(location: 8, length: 0))
        textView.breakUndoCoalescing()
        pump()

        XCTAssertTrue(
            textView.typingUndoManager.canUndo,
            "The editor's own stack is where typing belongs"
        )
        XCTAssertFalse(
            undoManager.canUndo,
            "Nothing is on the document's stack until the session commits"
        )

        overlay.endInlineEditing(commit: false)
    }

    // MARK: - The crash

    /// The regression itself. Edit, commit, let the editor deallocate, then undo and redo on the
    /// document's manager. Before the fix this sent `_undoRedoTextOperation:` to freed memory.
    func testUndoAfterAnEditSessionTargetsTheStoreAndRevertsThePage() throws {
        let (view, window, document, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }

        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.removeAllActions()

        let overlay = try XCTUnwrap(overlayView(in: view))
        let store = PDFImageLayerStore.configureDocument(document)
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        let originalText = try XCTUnwrap(selection.string)

        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page),
            text: originalText,
            on: page,
            selection: selection
        )

        // Held on purpose. AppKit keeps text views alive in-process — a plain `NSTextView` does
        // the same — so deallocation cannot be forced from a test. What *can* be proved, and
        // deterministically, is the invariant the crash needed to be false: that no action on the
        // document's undo stack targets this view. That is checked below by target, which does
        // not depend on when the view happens to be freed.
        let textView = try XCTUnwrap(overlay.inlineTextView)
        textView.setSelectedRange(NSRange(location: 0, length: textView.string.count))
        textView.insertText(
            "Revised heading",
            replacementRange: NSRange(location: 0, length: textView.string.count)
        )
        textView.breakUndoCoalescing()
        pump()

        overlay.endInlineEditing(commit: true)
        pump()

        XCTAssertNil(overlay.inlineTextView, "The session is over")
        XCTAssertFalse(
            textView.typingUndoManager.canUndo,
            "The editor's own stack is emptied on teardown, so nothing outlives it there either"
        )

        let committed = store.textItems(onPage: 0).first
        XCTAssertEqual(
            committed?.attributedText.string, "Revised heading",
            "The edit must have committed to the page"
        )

        // The proof. If any action on the document's stack targeted the editor, removing every
        // action with that target would take it away; the commit's step survives because it
        // belongs to the store, which lives as long as the document.
        XCTAssertTrue(undoManager.canUndo, "The commit must be undoable")
        undoManager.removeAllActions(withTarget: textView)
        XCTAssertTrue(
            undoManager.canUndo,
            "The document's undo step must not belong to the editor — that was the dangling target"
        )

        // And the crash was here.
        undoManager.undo()
        pump()

        XCTAssertTrue(
            store.textItems(onPage: 0).filter { !$0.isDeleted }.isEmpty,
            "Undo must take the edited text item back off the page"
        )

        XCTAssertTrue(undoManager.canRedo, "And the undo must be redoable")
        undoManager.redo()
        pump()

        XCTAssertEqual(
            store.textItems(onPage: 0).first?.attributedText.string, "Revised heading",
            "Redo must put the edit back"
        )
    }

    /// Several keystrokes, one session, one `⌘Z` — driven through the real editor rather than by
    /// calling the store directly, so the undo grouping is exercised as the app uses it.
    func testAWholeTypingSessionUndoesInOneStep() throws {
        let (view, window, document, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }

        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.removeAllActions()

        let overlay = try XCTUnwrap(overlayView(in: view))
        let store = PDFImageLayerStore.configureDocument(document)
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))

        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page),
            text: selection.string ?? "",
            on: page,
            selection: selection
        )

        do {
            let textView = try XCTUnwrap(overlay.inlineTextView)
            textView.setSelectedRange(NSRange(location: 0, length: textView.string.count))
            textView.insertText("A", replacementRange: NSRange(location: 0, length: textView.string.count))
            for (index, character) in "BCDE".enumerated() {
                textView.breakUndoCoalescing()
                textView.insertText(
                    String(character),
                    replacementRange: NSRange(location: index + 1, length: 0)
                )
            }
            textView.breakUndoCoalescing()
            pump()
            XCTAssertEqual(textView.string, "ABCDE")
        }

        overlay.endInlineEditing(commit: true)
        pump()
        XCTAssertEqual(store.textItems(onPage: 0).first?.attributedText.string, "ABCDE")

        undoManager.undo()
        pump()
        XCTAssertTrue(
            store.textItems(onPage: 0).filter { !$0.isDeleted }.isEmpty,
            "One undo must take back the whole session, not one keystroke of it"
        )
        XCTAssertFalse(
            undoManager.canUndo,
            "The session was a single undoable action"
        )
    }

    /// Escaping out of an edit leaves nothing behind either: no commit, nothing on the document's
    /// stack, and no action pointing at the view that just went away.
    func testEscapingAnEditLeavesTheUndoStackEmpty() throws {
        let (view, window, _, page) = try hostedViewer()
        defer { window.contentView = nil; window.close() }

        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.removeAllActions()

        let overlay = try XCTUnwrap(overlayView(in: view))
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 340)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page),
            text: selection.string ?? "",
            on: page,
            selection: selection
        )

        let textView = try XCTUnwrap(overlay.inlineTextView)
        textView.insertText("stray", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        pump()

        overlay.endInlineEditing(commit: false)
        pump()

        XCTAssertNil(overlay.inlineTextView, "Escape tears the editor down")
        XCTAssertFalse(
            undoManager.canUndo,
            "An abandoned edit must not leave an undo step behind — not even an empty group"
        )
        XCTAssertFalse(
            textView.typingUndoManager.canUndo,
            "And the typing it threw away is gone with it"
        )
    }
}
