import PDFKit
import XCTest
@testable import ExtractInteract

/// Page operations, the bookkeeping that follows them, earlier versions of a file, and small UI rules.
@MainActor
final class PageEditingAndVersionsTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeDocument(_ titles: [String]) -> PDFDocument {
        PDFFixture.makeDocument(pages: titles.map { .init(text: [.init($0, at: CGPoint(x: 60, y: 300))]) })
    }

    private func titles(of document: PDFDocument) -> [String] {
        (0..<document.pageCount).map {
            document.page(at: $0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    // MARK: - Page list

    func testMovingAPageReordersTheDocumentAndSurvivesSaving() throws {
        let document = makeDocument(["Alpha", "Beta", "Gamma", "Delta"])

        XCTAssertTrue(PDFPageEditing.movePage(from: 0, to: 2, in: document))
        XCTAssertEqual(titles(of: document), ["Beta", "Gamma", "Alpha", "Delta"])

        let url = folder.appendingPathComponent("moved.pdf")
        try PDFDocumentSaver.write(document, to: url)
        XCTAssertEqual(titles(of: try XCTUnwrap(PDFDocument(url: url))), ["Beta", "Gamma", "Alpha", "Delta"])
    }

    func testDeletingAPageRemovesItButNeverTheLastOne() {
        let document = makeDocument(["Alpha", "Beta"])

        XCTAssertTrue(PDFPageEditing.deletePage(at: 0, in: document))
        XCTAssertEqual(titles(of: document), ["Beta"])
        XCTAssertFalse(PDFPageEditing.deletePage(at: 0, in: document), "a document keeps at least one page")
        XCTAssertEqual(document.pageCount, 1)
    }

    func testInvalidMovesAreRefused() {
        let document = makeDocument(["Alpha", "Beta"])
        XCTAssertFalse(PDFPageEditing.movePage(from: 0, to: 0, in: document))
        XCTAssertFalse(PDFPageEditing.movePage(from: 0, to: 5, in: document))
        XCTAssertFalse(PDFPageEditing.movePage(from: -1, to: 1, in: document))
        XCTAssertEqual(titles(of: document), ["Alpha", "Beta"])
    }

    func testBookmarksFollowTheirPagesWhenAPageIsMoved() {
        // Pages 0...4, bookmarks on 1 and 3. Moving page 1 to the end: it becomes 4, page 3 becomes 2.
        XCTAssertEqual(PDFPageEditing.indices([1, 3], afterMovingFrom: 1, to: 4), [4, 2])
        // Moving page 4 to the front: everything before it shifts down by one position.
        XCTAssertEqual(PDFPageEditing.indices([0, 2, 4], afterMovingFrom: 4, to: 0), [1, 3, 0])
    }

    func testBookmarkRemappingAgreesWithWhatActuallyHappensToThePages() {
        for (source, destination) in [(0, 3), (3, 0), (1, 2), (2, 1)] {
            let document = makeDocument(["P0", "P1", "P2", "P3"])
            PDFPageEditing.movePage(from: source, to: destination, in: document)
            let order = titles(of: document)
            for original in 0..<4 {
                let predicted = PDFPageEditing.index(of: original, afterMovingFrom: source, to: destination)
                XCTAssertEqual(order[predicted], "P\(original)", "move \(source)->\(destination), page \(original)")
            }
        }
    }

    func testBookmarksOnADeletedPageAreDroppedAndLaterOnesShift() {
        XCTAssertEqual(PDFPageEditing.indices([0, 2, 5], afterDeleting: 2), [0, 4])
    }

    func testASinglePageCanBeExportedWithoutChangingTheDocument() throws {
        let document = makeDocument(["Alpha", "Beta", "Gamma"])
        let data = try XCTUnwrap(PDFPageEditing.singlePageData(for: try XCTUnwrap(document.page(at: 1))))

        let exported = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(titles(of: exported), ["Beta"])
        XCTAssertEqual(titles(of: document), ["Alpha", "Beta", "Gamma"])
    }

    // MARK: - Earlier versions

    func testAnEarlierVersionCanBeKeptListedAndRestored() throws {
        let url = folder.appendingPathComponent("lecture.pdf")
        try PDFFixture.makeData(pages: [.init(text: [.init("Original", at: CGPoint(x: 60, y: 300))])]).write(to: url)

        try XCTSkipUnless(PDFDocumentSaver.preserveCurrentVersion(of: url), "this volume does not keep file versions")
        try PDFDocumentSaver.write(makeDocument(["Changed", "Extra page"]), to: url)
        XCTAssertEqual(PDFDocument(url: url)?.pageCount, 2)

        let versions = PDFDocumentSaver.earlierVersions(of: url)
        XCTAssertEqual(versions.count, 1)

        try PDFDocumentSaver.restore(try XCTUnwrap(versions.first), to: url)

        XCTAssertEqual(titles(of: try XCTUnwrap(PDFDocument(url: url))), ["Original"])
        XCTAssertGreaterThanOrEqual(PDFDocumentSaver.earlierVersions(of: url).count, 1, "what was replaced is kept as a version too")
    }

    func testAFileWithNoHistoryHasNoEarlierVersions() throws {
        let url = folder.appendingPathComponent("fresh.pdf")
        try PDFFixture.makeData(pages: [.init()]).write(to: url)
        XCTAssertTrue(PDFDocumentSaver.earlierVersions(of: url).isEmpty)
        XCTAssertFalse(PDFDocumentSaver.preserveCurrentVersion(of: folder.appendingPathComponent("missing.pdf")))
    }

    // MARK: - Toast text

    func testToastsLosePictureEmojiButKeepMeaningfulMarks() {
        XCTAssertEqual(NativePDFDocumentViewer.calmToastText("🔍 Running Vision OCR on slide..."), "Running Vision OCR on slide...")
        XCTAssertEqual(NativePDFDocumentViewer.calmToastText("🖼️ Figure Hotspots On"), "Figure Hotspots On")
        XCTAssertEqual(NativePDFDocumentViewer.calmToastText("✓ Saved"), "✓ Saved")
        XCTAssertEqual(NativePDFDocumentViewer.calmToastText("⚠️ Not saved: disk full"), "⚠ Not saved: disk full")
        XCTAssertEqual(NativePDFDocumentViewer.calmToastText("Loupe Off"), "Loupe Off")
    }

    // MARK: - Accessibility

    func testVisibleBoxesAreExposedToAccessibility() throws {
        let document = makeDocument(["Alpha"])
        let page = try XCTUnwrap(document.page(at: 0))
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.document = document
        view.hotspotsByPage = [0: [
            Hotspot(pageIndex: 0, x: 0.1, y: 0.1, width: 0.3, height: 0.3, kind: .image),
            Hotspot(pageIndex: 0, x: 0.5, y: 0.5, width: 0.3, height: 0.1, kind: .text, text: "Mitral stenosis"),
        ]]
        let overlay = try XCTUnwrap(view.pdfView(view, overlayViewFor: page))

        view.isTextHotspotsVisible = false
        let figuresOnly = try XCTUnwrap(overlay.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(figuresOnly.map { $0.accessibilityLabel() }, ["Figure 1 on page 1"])

        view.isTextHotspotsVisible = true
        let both = try XCTUnwrap(overlay.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(both.last?.accessibilityValue() as? String, "Mitral stenosis")
    }
}
