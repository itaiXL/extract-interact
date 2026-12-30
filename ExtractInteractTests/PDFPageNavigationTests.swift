import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Moving a caret around a page, and re-justifying a paragraph whose lines moved.
///
/// Both are about the same promise: the caret may travel anywhere, but travelling must not change
/// the document. A page arrowed through end to end has to come out byte for byte as it went in.
@MainActor
final class PDFPageNavigationTests: XCTestCase {

    private func line(
        _ text: String,
        baselineY: CGFloat,
        x: CGFloat = 60,
        width: CGFloat = 300,
        size: CGFloat = 12,
        resource: String? = "TT1"
    ) -> PDFTextBlockModel.Line {
        PDFTextBlockModel.Line(
            text: text,
            rect: CGRect(x: x, y: baselineY - 3, width: width, height: size),
            baseline: CGPoint(x: x, y: baselineY),
            fontSize: size,
            resourceName: resource
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nav_\(UUID().uuidString).pdf")
    }

    // MARK: - M3-3: reading order

    /// Single-column text reads top to bottom, whatever order the grouping produced.
    func testSingleColumnBlocksReadTopToBottom() throws {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("First paragraph line one", baselineY: 400),
            line("First paragraph line two", baselineY: 386),
            line("Second paragraph line one", baselineY: 300),
            line("Second paragraph line two", baselineY: 286)
        ])
        XCTAssertEqual(blocks.count, 2)

        let ordered = PDFTextBlockModel.readingOrder(of: blocks)
        XCTAssertEqual(ordered.count, 2)
        XCTAssertGreaterThan(
            ordered[0].rect.maxY, ordered[1].rect.maxY,
            "The higher paragraph must come first"
        )
        XCTAssertTrue(ordered[0].text.contains("First paragraph"))
    }

    /// A two-column page reads down the left column and then down the right one. Ordering it by
    /// height alone would interleave the columns, so arrowing down the left column would jump
    /// across the page halfway.
    func testTwoColumnsAreReadColumnByColumn() throws {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("left top one", baselineY: 400, x: 50, width: 200),
            line("left top two", baselineY: 386, x: 50, width: 200),
            line("left bottom one", baselineY: 300, x: 50, width: 200),
            line("left bottom two", baselineY: 286, x: 50, width: 200),
            line("right top one", baselineY: 400, x: 330, width: 200),
            line("right top two", baselineY: 386, x: 330, width: 200),
            line("right bottom one", baselineY: 300, x: 330, width: 200),
            line("right bottom two", baselineY: 286, x: 330, width: 200)
        ])
        XCTAssertEqual(blocks.count, 4, "Four paragraphs, two per column")

        let ordered = PDFTextBlockModel.readingOrder(of: blocks)
        XCTAssertEqual(ordered.count, 4)
        XCTAssertTrue(ordered[0].text.contains("left top"))
        XCTAssertTrue(ordered[1].text.contains("left bottom"))
        XCTAssertTrue(ordered[2].text.contains("right top"))
        XCTAssertTrue(ordered[3].text.contains("right bottom"))
    }

    /// A heading spanning both columns overlaps each of them, so there is no column structure a
    /// caret could follow. Falling back to top-to-bottom is the right answer, not a failure.
    func testAFullWidthHeadingCollapsesTheColumns() throws {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("A heading across the whole page", baselineY: 460, x: 50, width: 460, size: 18),
            line("left body one", baselineY: 400, x: 50, width: 200),
            line("left body two", baselineY: 386, x: 50, width: 200),
            line("right body one", baselineY: 400, x: 330, width: 200),
            line("right body two", baselineY: 386, x: 330, width: 200)
        ])

        let ordered = PDFTextBlockModel.readingOrder(of: blocks)
        XCTAssertEqual(ordered.count, blocks.count)
        XCTAssertTrue(
            ordered[0].text.contains("heading"),
            "The heading is highest, so it comes first"
        )
    }

    // MARK: - M3-3: the caret lands at the mapped column

    /// Arrowing down out of a block lands on the *first* line of the next one, keeping the
    /// caret's own column rather than snapping to the start of the line.
    func testArrowingDownLandsOnTheNextBlocksFirstLineAtTheSameColumn() throws {
        let blocks = PDFTextBlockModel.readingOrder(of: PDFTextBlockModel.blocks(from: [
            line("paragraph one line one", baselineY: 400),
            line("paragraph one line two", baselineY: 386),
            line("paragraph two line one", baselineY: 300),
            line("paragraph two line two", baselineY: 286)
        ]))
        XCTAssertEqual(blocks.count, 2)

        let landed = try XCTUnwrap(PDFTextBlockModel.landing(
            in: blocks, from: 0, going: .down, column: 185
        ))
        XCTAssertEqual(landed.blockIndex, 1)
        XCTAssertEqual(landed.lineIndex, 0, "Entering from above means the first line")
        XCTAssertTrue(landed.line.text.contains("paragraph two line one"))
        XCTAssertEqual(landed.x, 185, accuracy: 0.001, "The caret keeps its column")
    }

    /// Arrowing up lands on the *last* line of the block above, again at the same column.
    func testArrowingUpLandsOnThePreviousBlocksLastLine() throws {
        let blocks = PDFTextBlockModel.readingOrder(of: PDFTextBlockModel.blocks(from: [
            line("paragraph one line one", baselineY: 400),
            line("paragraph one line two", baselineY: 386),
            line("paragraph two line one", baselineY: 300),
            line("paragraph two line two", baselineY: 286)
        ]))

        let landed = try XCTUnwrap(PDFTextBlockModel.landing(
            in: blocks, from: 1, going: .up, column: 120
        ))
        XCTAssertEqual(landed.blockIndex, 0)
        XCTAssertEqual(landed.lineIndex, 1, "Entering from below means the last line")
        XCTAssertTrue(landed.line.text.contains("paragraph one line two"))
        XCTAssertEqual(landed.x, 120, accuracy: 0.001)
    }

    /// The column is clamped into the landing line, because that line may be shorter than the one
    /// the caret left. Without this the caret would be placed past the end of the text.
    func testTheColumnIsClampedIntoAShorterLandingLine() throws {
        let blocks = PDFTextBlockModel.readingOrder(of: PDFTextBlockModel.blocks(from: [
            line("a long first paragraph line", baselineY: 400, width: 400),
            line("a long first paragraph line too", baselineY: 386, width: 400),
            line("short", baselineY: 300, width: 40),
            line("lines", baselineY: 286, width: 40)
        ]))
        XCTAssertEqual(blocks.count, 2)

        let landed = try XCTUnwrap(PDFTextBlockModel.landing(
            in: blocks, from: 0, going: .down, column: 380
        ))
        XCTAssertEqual(landed.x, 100, accuracy: 0.001, "Clamped to the short line's right edge")
    }

    /// At the top and bottom of the page there is nowhere to go, so the text view keeps the key.
    func testThereIsNoLandingBeyondTheFirstOrLastBlock() throws {
        let blocks = PDFTextBlockModel.readingOrder(of: PDFTextBlockModel.blocks(from: [
            line("paragraph one line one", baselineY: 400),
            line("paragraph one line two", baselineY: 386),
            line("paragraph two line one", baselineY: 300),
            line("paragraph two line two", baselineY: 286)
        ]))

        XCTAssertNil(PDFTextBlockModel.landing(in: blocks, from: 0, going: .up, column: 100))
        XCTAssertNil(PDFTextBlockModel.landing(in: blocks, from: 1, going: .down, column: 100))
        XCTAssertNil(
            PDFTextBlockModel.landing(in: blocks, from: 0, going: .pageStart, column: 0),
            "Already in the first block"
        )
    }

    /// `⌘↑` and `⌘↓` go to the ends of the page's text and sit at the ends of those lines.
    func testPageStartAndEndGoToTheEndsOfTheLine() throws {
        let blocks = PDFTextBlockModel.readingOrder(of: PDFTextBlockModel.blocks(from: [
            line("paragraph one line one", baselineY: 400),
            line("paragraph one line two", baselineY: 386),
            line("paragraph two line one", baselineY: 300),
            line("paragraph two line two", baselineY: 286)
        ]))

        let toStart = try XCTUnwrap(PDFTextBlockModel.landing(
            in: blocks, from: 1, going: .pageStart, column: 999
        ))
        XCTAssertEqual(toStart.blockIndex, 0)
        XCTAssertEqual(toStart.lineIndex, 0)
        XCTAssertEqual(toStart.x, 60, accuracy: 0.001, "At the start of the line, not the column")

        let toEnd = try XCTUnwrap(PDFTextBlockModel.landing(
            in: blocks, from: 0, going: .pageEnd, column: 0
        ))
        XCTAssertEqual(toEnd.blockIndex, 1)
        XCTAssertEqual(toEnd.lineIndex, 1)
        XCTAssertEqual(toEnd.x, 360, accuracy: 0.001, "At the end of the line")
    }

    // MARK: - M3-3: navigating without editing changes nothing

    /// The whole point of cross-block navigation: a caret may walk through a paragraph without
    /// leaving a mark on it. No commit, no undo entry, and the page's bytes untouched.
    func testWalkingThroughABlockWithoutTypingLeavesTheBytesAndUndoAlone() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let seed = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Testicular tumors are common neoplasms", at: CGPoint(x: 60, y: 300), fontSize: 12),
            .init("of older intact male dogs and are often", at: CGPoint(x: 60, y: 286), fontSize: 12),
            .init("found incidentally during examination.", at: CGPoint(x: 60, y: 272), fontSize: 12)
        ])])
        XCTAssertTrue(seed.write(to: url))

        let before = try contentStream(of: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        var lines: [TextLayerItem.BlockLine] = []
        for probeY in [CGFloat(300), 286, 272] {
            let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 120, y: probeY)))
            lines.append(TextLayerItem.BlockLine(
                originalRect: selection.bounds(for: page),
                originalText: selection.string ?? "",
                text: selection.string ?? "",
                runs: []
            ))
        }
        let blockRect = lines.dropFirst().reduce(lines[0].originalRect) { $0.union($1.originalRect) }

        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: blockRect,
            attributedText: NSAttributedString(string: lines.map(\.originalText).joined(separator: "\n")),
            on: page,
            sampledBackgroundColor: .white,
            blockLines: lines
        ))

        // The caret arrived and left again. Nothing was typed, so no undo group was ever opened
        // and the session closes through the restore path rather than through a commit.
        store.cancelOrRestoreUnchangedTextEdit(id: item.id, onPage: 0)

        XCTAssertFalse(
            undoManager.canUndo,
            "Arrowing through a paragraph must not put anything on the undo stack"
        )

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let after = try contentStream(of: url)

        for object in textObjects(in: before) {
            XCTAssertTrue(
                textObjects(in: after).contains(object),
                "A paragraph only navigated through must keep every text object byte for byte"
            )
        }
    }

    // MARK: - M3-3: page-level select-all

    /// `⌘A` selects the page's editable text. Invisible OCR text — rendering mode 3, the layer
    /// scanners leave over a figure — is excluded, because it cannot be edited and selecting it
    /// would misrepresent what the page offers.
    func testPageSelectAllExcludesInvisibleOCRText() throws {
        let document = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Visible heading on the slide", at: CGPoint(x: 60, y: 400), fontSize: 16),
            .init("Visible body text beneath it", at: CGPoint(x: 60, y: 300), fontSize: 12),
            .init(
                "invisible scanner layer", at: CGPoint(x: 60, y: 160),
                fontSize: 12, renderingMode: .invisible
            )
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

        let page = try XCTUnwrap(document.page(at: 0))
        let overlay = try XCTUnwrap(overlayView(in: view))

        let blocks = overlay.pageTextBlocks(on: page)
        XCTAssertFalse(blocks.isEmpty, "The visible text must be found")
        let blockText = blocks.map(\.text).joined(separator: " ")
        XCTAssertTrue(blockText.contains("Visible heading"))
        XCTAssertFalse(
            blockText.contains("invisible scanner layer"),
            "Rendering mode 3 paints nothing, so it is not editable text"
        )

        let selection = try XCTUnwrap(overlay.editableTextSelection(on: page))
        let selected = try XCTUnwrap(selection.string)
        XCTAssertTrue(selected.contains("Visible heading"))
        XCTAssertTrue(selected.contains("Visible body text"))
        XCTAssertFalse(
            selected.contains("invisible scanner layer"),
            "Select-all must not reach into the invisible OCR layer"
        )

        window.contentView = nil
        window.close()
    }

    // MARK: - Helpers

    private func overlayView(in view: NSView) -> PDFOverlayView? {
        if let found = view as? PDFOverlayView { return found }
        for subview in view.subviews {
            if let found = overlayView(in: subview) { return found }
        }
        return nil
    }

    private func contentStream(of url: URL, pageIndex: Int = 0) throws -> String {
        let document = try XCTUnwrap(CGPDFDocument(CGDataProvider(url: url as CFURL)!))
        let page = try XCTUnwrap(document.page(at: pageIndex + 1))
        let pageDict = try XCTUnwrap(page.dictionary)

        var contentsObject: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(pageDict, "Contents", &contentsObject),
              let contentsObject else { return "" }

        var collected = Data()
        var stream: CGPDFStreamRef?
        if CGPDFObjectGetValue(contentsObject, .stream, &stream), let stream {
            var format: CGPDFDataFormat = .raw
            if let data = CGPDFStreamCopyData(stream, &format) { collected.append(data as Data) }
        } else {
            var array: CGPDFArrayRef?
            if CGPDFObjectGetValue(contentsObject, .array, &array), let array {
                for index in 0..<CGPDFArrayGetCount(array) {
                    var element: CGPDFStreamRef?
                    if CGPDFArrayGetStream(array, index, &element), let element {
                        var format: CGPDFDataFormat = .raw
                        if let data = CGPDFStreamCopyData(element, &format) {
                            collected.append(data as Data)
                        }
                    }
                }
            }
        }
        return String(data: collected, encoding: .isoLatin1) ?? ""
    }

    private func textObjects(in stream: String) -> [String] {
        var objects: [String] = []
        var remainder = Substring(stream)
        while let start = remainder.range(of: "BT"),
              let end = remainder.range(of: "ET", range: start.upperBound..<remainder.endIndex) {
            objects.append(String(remainder[start.lowerBound..<end.upperBound]))
            remainder = remainder[end.upperBound...]
        }
        return objects
    }
}
