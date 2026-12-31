import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class LiveSearchAfterEditTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testLiveExactAndFuzzySearchAfterEditingAndDeletingTextAndAnnotations() async throws {
        let url = folder.appendingPathComponent("search_edits.pdf")
        let data = PDFFixture.makeData(pages: [
            PDFFixture.Page(text: [
                .init("Alpha original term", at: CGPoint(x: 60, y: 340), fontSize: 16),
                .init("Gamma deleted phrase", at: CGPoint(x: 60, y: 280), fontSize: 16),
                .init("Delta untouched line", at: CGPoint(x: 60, y: 220), fontSize: 16)
            ]),
            PDFFixture.Page(text: [
                .init("Second page anchor", at: CGPoint(x: 60, y: 300), fontSize: 16)
            ])
        ])
        try data.write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page0 = try XCTUnwrap(doc.page(at: 0))

        // 1. Edit line 1 to contain multiple occurrences + newline break.
        let page0NS = (page0.string ?? "") as NSString
        let alphaRange = page0NS.range(of: "Alpha original term")
        let alphaRect = try XCTUnwrap(page0.selection(for: alphaRange)).bounds(for: page0)
        let editItem = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: alphaRect,
            attributedText: NSAttributedString(string: "Alpha original term"),
            on: page0
        ))
        let newText = "Beta repeated and Beta again\nsecond line"
        let run1 = PDFStyledTextRun(
            text: "Beta repeated and Beta again",
            x: alphaRect.minX,
            baselineY: alphaRect.minY + 3,
            fontSize: 16,
            isBold: false,
            isItalic: false,
            color: .black
        )
        let run2 = PDFStyledTextRun(
            text: "second line",
            x: alphaRect.minX,
            baselineY: alphaRect.minY - 17,
            fontSize: 16,
            isBold: false,
            isItalic: false,
            color: .black
        )
        XCTAssertEqual(
            store.commitTextEdit(
                id: editItem.id,
                onPage: 0,
                attributedText: NSAttributedString(string: newText),
                runs: [run1, run2],
                newRect: alphaRect,
                undoManager: nil
            ),
            .committed
        )

        // 2. Delete line 2 ("Gamma deleted phrase").
        let gammaRange = page0NS.range(of: "Gamma deleted phrase")
        let gammaRect = try XCTUnwrap(page0.selection(for: gammaRange)).bounds(for: page0)
        let delItem = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: gammaRect,
            attributedText: NSAttributedString(string: "Gamma deleted phrase"),
            on: page0
        ))
        store.deleteTextItem(id: delItem.id, onPage: 0, undoManager: nil)

        // 3. Add a FreeText annotation containing "Epsilon note text".
        PDFAnnotationEngine.shared.addFreeTextBox(
            to: page0,
            pageIndex: 0,
            at: CGPoint(x: 360, y: 200),
            text: "Epsilon note text"
        )

        let rewritten = PDFSearchEngine.rewrittenLines(in: doc)
        let background = PDFBackgroundDocument(url: url)

        // Old and deleted wording must return 0 matches (exact & fuzzy).
        let oldExact = await background.search(query: "Alpha original", pageHotspots: [:], isFuzzy: false, rewritten: rewritten)
        XCTAssertTrue(oldExact.isEmpty, "Edited-away wording must not match")
        let deletedExact = await background.search(query: "Gamma deleted", pageHotspots: [:], isFuzzy: false, rewritten: rewritten)
        XCTAssertTrue(deletedExact.isEmpty, "Deleted wording must not match in exact search")
        let deletedFuzzy = await background.search(query: "Gamma deleted", pageHotspots: [:], isFuzzy: true, rewritten: rewritten)
        XCTAssertTrue(deletedFuzzy.isEmpty, "Deleted wording must not match in fuzzy search")

        // Unedited line on the same edited page must still match!
        let untouched = await background.search(query: "Delta untouched", pageHotspots: [:], isFuzzy: false, rewritten: rewritten)
        XCTAssertFalse(untouched.isEmpty, "Unedited lines on an edited page must still match")

        // All occurrences in the rewritten item + non-nil matchRect.
        let repeated = await background.search(query: "Beta", pageHotspots: [:], isFuzzy: false, rewritten: rewritten)
        XCTAssertEqual(repeated.count, 2, "Must match both occurrences of Beta inside edited block")
        XCTAssertTrue(repeated.allSatisfy { $0.matchRect != nil })

        // Cross-newline query inside edited item.
        let multiLine = await background.search(query: "again second", pageHotspots: [:], isFuzzy: false, rewritten: rewritten)
        XCTAssertFalse(multiLine.isEmpty, "Newline-normalized multi-line query must match edited text")

        // FreeText annotation exact & fuzzy search.
        let noteExact = PDFSearchEngine.shared.searchNow(
            query: "Epsilon note", document: doc, pageHotspots: [:], isFuzzy: false, rewritten: rewritten
        )
        XCTAssertFalse(noteExact.isEmpty)
        let noteFuzzy = PDFSearchEngine.shared.searchNow(
            query: "Epsiln", document: doc, pageHotspots: [:], isFuzzy: true, rewritten: rewritten
        )
        XCTAssertFalse(noteFuzzy.isEmpty)
    }
}
