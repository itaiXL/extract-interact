import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionScriptTests: XCTestCase {
    typealias Editor = PDFContentStreamEditor
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ScriptCorpus")
    private let rect = CGRect(x: 56, y: 288, width: 340, height: 36)
    private let ink = CGColor(srgbRed: 0.12, green: 0.24, blue: 0.68, alpha: 1)

    private func sheet(_ text: String, textLast: Bool = false) -> Data {
        let label = PDFFixture.TextRun(text, at: CGPoint(x: 60, y: 300), fontSize: 22, color: ink)
        let controls: [PDFFixture.TextRun] = [
            .init("COLUMN", at: CGPoint(x: 480, y: 300), fontSize: 22),
            .init("Unchanged neighbor", at: CGPoint(x: 60, y: 220), fontSize: 18)
        ]
        var data = PDFFixture.makeData(pages: [.init(text: textLast ? controls + [label] : [label] + controls)])
        // Quartz reserves unused font slots marked in use at byte zero.
        // Mark only those entries free in the synthetic classic xref.
        if let table = data.range(of: Data("\nxref\n".utf8), options: .backwards) {
            let unused = Data("0000000000 00000 n ".utf8)
            while let slot = data.range(of: unused, in: table.upperBound..<data.endIndex) {
                data.replaceSubrange(slot, with: Data("0000000000 00000 f ".utf8))
            }
        }
        return data
    }

    private func open(_ data: Data, _ name: String) throws -> (PDFDocument, PDFPage, PDFImageLayerStore, URL) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name + ".pdf")
        try data.write(to: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        return (doc, try XCTUnwrap(doc.page(at: 0)), store, url)
    }

    private func start(_ doc: PDFDocument, _ page: PDFPage) throws -> (CustomPDFView, PDFOverlayView, InlinePDFTextView) {
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        view.displayMode = .singlePage
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1
        let overlay = PDFOverlayView(frame: view.bounds)
        overlay.pdfView = view
        view.overlayView = overlay
        view.addSubview(overlay)
        view.layoutSubtreeIfNeeded()
        let sel = try XCTUnwrap(page.selection(for: rect))
        overlay.beginInPlaceEditingOfPDFText(rect: sel.bounds(for: page), text: sel.string ?? "", on: page, selection: sel)
        return (view, overlay, try XCTUnwrap(overlay.inlineTextView))
    }

    private func verify(_ url: URL, _ expected: String) throws {
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let line = try XCTUnwrap(Editor.inspectTextLineRuns(onPage: 0, intersectingRect: rect,
            inBaseData: Data(contentsOf: url), cacheHandle: nil))
        let text = line.runs.map(\.text).joined()
        let read = page.selection(for: rect)?.string ?? ""
        print("QL_SCRIPT saved", url.lastPathComponent, read.debugDescription, text.debugDescription, line.lineRect)
        XCTAssertEqual(text, expected)
        XCTAssertEqual(line.lineRect.minX, 60, accuracy: 1)
        XCTAssertEqual(line.lineRect.width, (expected as NSString).size(withAttributes:
            [.font: NSFont(name: "Helvetica", size: 22)!]).width, accuracy: 2)
        XCTAssertEqual(line.anchorBaseline.y, 300, accuracy: 0.5)
        XCTAssertEqual(line.runs.first?.fontSize ?? 0, 22, accuracy: 0.1)
        XCTAssertTrue(page.string?.contains("COLUMN") == true)
        XCTAssertTrue(page.string?.contains("Unchanged neighbor") == true)
        for word in expected.split(separator: " ") where word.allSatisfy({ $0.isLetter || $0.isNumber }) {
            XCTAssertFalse(doc.findString(String(word), withOptions: []).isEmpty, String(word))
        }
        let (view, overlay, tv) = try start(doc, page)
        defer { withExtendedLifetime(view) {} }
        XCTAssertEqual(tv.string, expected)
        overlay.endInlineEditing(commit: false)
    }

    private func change(_ name: String, _ original: String, _ expected: String) throws {
        let data = sheet(original)
        let (doc, page, store, url) = try open(data, name)
        try data.write(to: folder.appendingPathComponent(name + "-source.pdf"))
        // The incremental writer paints replacement text last. PDFKit infers
        // base direction from adjacent text in drawing order.
        let reference = sheet(expected, textLast: true)
        try reference.write(to: folder.appendingPathComponent(name + "-reference.pdf"))
        let (view, overlay, tv) = try start(doc, page)
        defer { withExtendedLifetime(view) {} }
        print("QL_SCRIPT input", name, page.string.debugDescription, tv.string.debugDescription, tv.font?.fontName ?? "-")
        if name == "mixed" {
            // Both strings have the same visible placement. Keep the ordering
            // PDFKit can actually extract from this untagged source.
            try sheet("Test 123 שלום end").write(to: folder.appendingPathComponent("ambiguous.pdf"))
            XCTAssertEqual(tv.string, "Test 123 שלום end")
        } else {
            XCTAssertEqual(tv.string, original)
        }
        print("QL_SCRIPT live", name, overlay.extractStyledTextRunsAndUnscaledAttr(from: tv, on: page).pageBounds)
        XCTAssertEqual(overlay.extractStyledTextRunsAndUnscaledAttr(from: tv, on: page).pageBounds.minX,
                       60, accuracy: 2.1)
        if name == "append" {
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            for letter in expected.dropFirst(original.count) {
                tv.insertText(String(letter), replacementRange: tv.selectedRange())
            }
        } else {
            tv.insertText(expected, replacementRange: NSRange(location: 0, length: tv.string.utf16.count))
        }
        XCTAssertEqual(tv.string, expected)
        let live = overlay.extractStyledTextRunsAndUnscaledAttr(from: tv, on: page)
        print("QL_SCRIPT runs", name, live.runs.map { ($0.text, $0.x, $0.fontName ?? "-", $0.fontSize) }, live.pageBounds)
        XCTAssertEqual(live.runs.map(\.text).joined(), expected)
        XCTAssertEqual(live.pageBounds.minX, 60, accuracy: 2.1)
        overlay.endInlineEditing(commit: true)
        guard store.textItems(onPage: 0).contains(where: \.isCommitted) else {
            return XCTFail(store.lastTextEditRefusal ?? "Missing commit")
        }
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        try verify(url, expected)
        let native = try XCTUnwrap(PDFDocument(data: reference)?.page(at: 0)?.selection(for: rect)?.string)
        let actual = try XCTUnwrap(PDFDocument(url: url)?.page(at: 0)?.selection(for: rect)?.string)
        print("QL_SCRIPT selection", name, native.debugDescription, actual.debugDescription)
        XCTAssertEqual(actual.trimmingCharacters(in: .whitespaces), native.trimmingCharacters(in: .whitespaces))
    }

    func testHebrewDigits() throws { try change("hebrew", "שלום עולם 123", "שלום עולם 456") }
    func testMixed() throws { try change("mixed", "Test שלום 123 end", "Test שלום 456 end") }
    func testArabic() throws { try change("arabic", "مرحبا بالعالم", "مرحبا بالعالم 42") }
    func testLatinToMixed() throws { try change("insert", "Initial label", "Note (שלום) 42 β") }
    func testLatinControl() throws { try change("latin", "Initial label", "Initial label Z") }
    func testAppendAcrossSubsetBoundary() throws { try change("append", "Initial label", "Initial label שלום 25") }
    func testVowelPoints() throws { try change("points", "Initial label", "שָׁלוֹם 27") }
    func testArabicLigature() throws { try change("joining", "Initial label", "سلام 23") }
    func testImportedArabicLigatureAndHebrewPoints() throws {
        for (name, word) in [("arabic-import", "سلام 23"), ("points-import", "שָׁלוֹם 27")] {
            let data = sheet(word)
            let (doc, page, store, url) = try open(data, name)
            let scan = try XCTUnwrap(Editor.inspectTextLineRuns(onPage: 0, intersectingRect: rect,
                                                               inBaseData: data, cacheHandle: nil))
            let selection = page.selection(for: scan.lineRect)
            let text = PDFOverlayView.logicalLine(scan, selection: selection)
            print("QL_SCRIPT imported", name, scan.runs.map(\.text), selection?.string ?? "-", text?.string ?? "-")
            XCTAssertEqual(text?.string, word)
            guard text != nil else { continue }
            let (view, overlay, tv) = try start(doc, page)
            defer { withExtendedLifetime(view) {} }
            XCTAssertEqual(tv.string, word)
            overlay.endInlineEditing(commit: false)
            XCTAssertTrue(store.textItems(onPage: 0).isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testMixedStylesAreNotSilentlyFlattened() throws {
        let data = sheet("שלום עולם 123")
        let (doc, page, store, url) = try open(data, "styles")
        let (view, overlay, tv) = try start(doc, page)
        defer { withExtendedLifetime(view) {} }
        tv.insertText("456", replacementRange: (tv.string as NSString).range(of: "123"))
        tv.textStorage?.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 4))
        var toast: String?
        view.onCustomToast = { toast = $0 }
        overlay.endInlineEditing(commit: true)
        XCTAssertEqual(toast, Editor.TextEditVerdict.bidiStyleExplanation)
        XCTAssertTrue(store.textItems(onPage: 0).isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    private func refuse(_ name: String, _ text: String) throws {
        let data = sheet("Initial label")
        let (doc, page, store, url) = try open(data, name)
        let undo = UndoManager()
        let item = try XCTUnwrap(store.beginTextEdit(forOriginalRect: rect,
            attributedText: NSAttributedString(string: "Initial label"), on: page))
        let run = PDFStyledTextRun(text: text, x: 60, baselineY: 300, fontSize: 22,
                                   isBold: false, isItalic: false, color: .blue, fontName: "Helvetica")
        let outcome = store.commitTextEdit(id: item.id, onPage: 0, attributedText: NSAttributedString(string: text),
            runs: [run], newRect: rect, undoManager: undo)
        print("QL_SCRIPT refusal", name, outcome)
        guard case .refused(let why) = outcome else { return XCTFail("Accepted unsupported glyph") }
        XCTAssertTrue(why.contains("draw"), why)
        store.cancelOrRestoreUnchangedTextEdit(id: item.id, onPage: 0)
        XCTAssertTrue(store.textItems(onPage: 0).isEmpty)
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(try Data(contentsOf: url), data)
        withExtendedLifetime(doc) {}
    }

    func testMissingGlyph() throws { try refuse("absent", "שלום \u{0378} end") }
    func testEmoji() throws { try refuse("emoji", "Test 🙂 tail") }

    func testLastFallbackCannotOverwriteNextColumn() throws {
        let data = sheet("Initial label")
        for count in [2, 11] {
            var plan = Editor.PageEditPlan()
            let text = "Test " + String(repeating: "שלום ", count: count) + "42"
            let run = PDFStyledTextRun(text: text, x: 60, baselineY: 300, fontSize: 22,
                                       isBold: false, isItalic: false, color: .blue, fontName: "Helvetica")
            plan.textEdits = [.init(origRect: rect, replacementRuns: [run])]
            let verdict = try XCTUnwrap(Editor.evaluateTextEdits(onPage: 0, plan: plan,
                againstBaseData: data, cacheHandle: nil))
            print("QL_SCRIPT column", count, verdict)
            if count == 2 { XCTAssertTrue(verdict.isSafe) }
            else { XCTAssertEqual(verdict.explanation, Editor.TextEditVerdict.neighborExplanation) }
        }
    }

    private func pump() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    private func host(_ view: CustomPDFView) -> NSWindow {
        let window = NSWindow(contentRect: view.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        pump()
        window.undoManager?.removeAllActions()
        return window
    }

    func testTypingAndDocumentHistoryAcrossSaves() throws {
        let original = "שלום עולם 123"
        let revised = "שלום עולם 789"
        let source = sheet(original)
        let (doc, page, store, url) = try open(source, "history")
        let originalSelection = try XCTUnwrap(page.selection(for: rect)?.string)
        print("QL_SCRIPT untouched selection", originalSelection.debugDescription)
        XCTAssertEqual(originalSelection.trimmingCharacters(in: .whitespaces), original)
        let (view, overlay, tv) = try start(doc, page)
        let window = host(view)
        defer { window.contentView = nil; window.close() }
        let undo = try XCTUnwrap(window.undoManager)
        let digits = (tv.string as NSString).range(of: "123")
        XCTAssertNotEqual(digits.location, NSNotFound)
        tv.setSelectedRange(digits)
        tv.insertText("789", replacementRange: digits)
        tv.breakUndoCoalescing()
        pump()
        XCTAssertEqual(tv.string, revised)
        tv.undo(nil)
        XCTAssertEqual(tv.string, original)
        tv.redo(nil)
        XCTAssertEqual(tv.string, revised)
        XCTAssertFalse(undo.canUndo)
        overlay.endInlineEditing(commit: true)
        pump()
        XCTAssertEqual(store.textItems(onPage: 0).first?.attributedText.string, revised)
        XCTAssertFalse(tv.typingUndoManager.canUndo)
        func save(_ name: String, _ text: String) throws {
            let before = try Data(contentsOf: url)
            try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
            let saved = try Data(contentsOf: url)
            XCTAssertNotEqual(before, saved)
            try saved.write(to: folder.appendingPathComponent(name + ".pdf"))
            let fresh = try XCTUnwrap(PDFDocument(data: saved))
            XCTAssertEqual(fresh.page(at: 0)?.selection(for: rect)?.string, name == "undo" ? originalSelection : text)
            print("QL_SCRIPT history", name, saved.count, text)
        }
        guard undo.canUndo else { return XCTFail("No document undo") }
        try save("commit", revised)
        undo.undo()
        pump()
        XCTAssertTrue(store.textItems(onPage: 0).isEmpty)
        guard undo.canRedo else { return XCTFail("No document redo") }
        try save("undo", original)
        undo.redo()
        pump()
        try save("redo", revised)
        try verify(url, revised)

        let (fresh, freshPage, _, second) = try open(Data(contentsOf: url), "reedit")
        let (nextView, nextOverlay, next) = try start(fresh, freshPage)
        defer { withExtendedLifetime(nextView) {} }
        XCTAssertEqual(next.string, revised)
        next.insertText("123", replacementRange: digits)
        nextOverlay.endInlineEditing(commit: true)
        try PDFDocumentSaver.write(fresh, to: second, hasPendingNonFigureEdits: false)
        try verify(second, original)
    }

    func testRefusalKeepsDraftAndCancelRestoresSource() throws {
        let data = sheet("Initial label")
        let (doc, page, store, url) = try open(data, "draft")
        let (view, overlay, tv) = try start(doc, page)
        let window = host(view)
        defer { window.contentView = nil; window.close() }
        tv.insertText("שלום 🙂", replacementRange: NSRange(location: 0, length: tv.string.utf16.count))
        overlay.endInlineEditing(commit: true)
        pump()
        XCTAssertTrue(overlay.isPresentingTextRefusalSheet)
        let alert = try XCTUnwrap(window.attachedSheet)
        func buttons(_ view: NSView) -> [String] {
            if let button = view as? NSButton { return [button.title] }
            return view.subviews.flatMap { buttons($0) }
        }
        let labels = buttons(try XCTUnwrap(alert.contentView))
        print("QL_SCRIPT sheet", labels, store.lastTextEditRefusal ?? "-")
        XCTAssertTrue(labels.contains("Keep Editing"))
        XCTAssertTrue(labels.contains("Discard"))
        XCTAssertFalse(labels.contains("Cover & Retype"))
        XCTAssertEqual(store.lastTextEditRefusal, Editor.TextEditVerdict.glyphExplanation)
        window.endSheet(alert, returnCode: .alertFirstButtonReturn)
        pump()
        XCTAssertEqual(overlay.inlineTextView?.string, "שלום 🙂")
        XCTAssertFalse(overlay.isPresentingTextRefusalSheet)
        overlay.endInlineEditing(commit: false)
        XCTAssertTrue(store.textItems(onPage: 0).isEmpty)
        XCTAssertFalse(window.undoManager?.canUndo ?? true)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }
}
