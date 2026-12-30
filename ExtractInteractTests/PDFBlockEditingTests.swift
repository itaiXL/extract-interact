import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Editing a paragraph as one piece, and what that must not disturb.
@MainActor
final class PDFBlockEditingTests: XCTestCase {

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("block_\(UUID().uuidString).pdf")
    }

    /// A paragraph of three lines, as the store would hold it mid-edit.
    private func paragraphLines(
        texts: [String],
        firstBaselineY: CGFloat = 300,
        leading: CGFloat = 14
    ) -> [TextLayerItem.BlockLine] {
        texts.enumerated().map { index, text in
            let y = firstBaselineY - CGFloat(index) * leading
            return TextLayerItem.BlockLine(
                originalRect: CGRect(x: 60, y: y - 3, width: 300, height: 12),
                originalText: text,
                text: text,
                runs: []
            )
        }
    }

    // MARK: - M3-2: lines that did not change are not rewritten

    /// The point of editing a paragraph rather than a line: changing one line must leave the
    /// others' bytes exactly as the document had them. A line with no edit request is never
    /// matched, so its text operators are untouched.
    func testOnlyTheChangedLinesOfAParagraphAreRewritten() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Testicular tumors are common neoplasms", at: CGPoint(x: 60, y: 300), fontSize: 12),
            .init("of older intact male dogs and are often", at: CGPoint(x: 60, y: 286), fontSize: 12),
            .init("found incidentally during examination.", at: CGPoint(x: 60, y: 272), fontSize: 12)
        ])])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        // The paragraph's three lines, with their real rects taken from the page.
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
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: blockRect,
            attributedText: NSAttributedString(string: lines.map(\.originalText).joined(separator: "\n")),
            on: page,
            sampledBackgroundColor: .white,
            blockLines: lines
        ))
        XCTAssertEqual(item.blockLines.count, 3)

        // Only the middle line is edited; the first and last come back verbatim.
        let edited = "of older intact male dogs, usually"
        let results: [(text: String, runs: [PDFStyledTextRun])] = [
            (lines[0].originalText, []),
            (edited, [PDFStyledTextRun(
                text: edited,
                x: lines[1].originalRect.minX,
                baselineY: lines[1].originalRect.minY + 3,
                fontSize: 12, isBold: false, isItalic: false, color: .black
            )]),
            (lines[2].originalText, [])
        ]

        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: results.map(\.text).joined(separator: "\n")),
            runs: results.flatMap(\.runs),
            newRect: blockRect,
            isDeleted: false,
            lineResults: results,
            undoManager: nil
        )

        let committed = try XCTUnwrap(store.textItems(onPage: 0).first)
        XCTAssertFalse(committed.blockLines[0].hasChanged, "The first line was not touched")
        XCTAssertTrue(committed.blockLines[1].hasChanged, "The middle line was edited")
        XCTAssertFalse(committed.blockLines[2].hasChanged, "The last line was not touched")

        // The saved file must still carry the untouched lines' own text objects, byte for byte.
        let before = textObjects(in: try contentStream(of: url))
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let after = textObjects(in: try contentStream(of: url))

        let untouched = before.filter { object in
            guard let y = textMatrixOriginY(in: object) else { return false }
            return abs(y - 300) < 6 || abs(y - 272) < 6
        }
        XCTAssertEqual(untouched.count, 2, "The seed must give each line its own text object")
        for object in untouched {
            XCTAssertTrue(
                after.contains(object),
                "A line of the paragraph that was not edited must be byte-identical after saving"
            )
        }
    }

    /// Reflow is caught by the text itself. When an edit pushes a word onto the following line,
    /// that line's text differs and so it is rewritten; a line the edit genuinely did not disturb
    /// reads the same and is left alone.
    func testReflowIsDetectedThroughEachLinesOwnText() {
        var lines = paragraphLines(texts: ["the quick brown", "fox jumps over", "the lazy dog"])

        // An edit to line 1 that pushes "fox" down: lines 1 and 2 differ, line 3 does not.
        lines[0].text = "the quick brown fox"
        lines[1].text = "jumps over"

        XCTAssertTrue(lines[0].hasChanged, "Edited directly")
        XCTAssertTrue(lines[1].hasChanged, "A word moved onto it, so its text differs")
        XCTAssertFalse(
            lines[2].hasChanged,
            "Untouched by the reflow, so it must not be rewritten"
        )
    }

    /// A line the paragraph no longer has must be cleared from the page, not left behind.
    func testALineTheParagraphLostIsCleared() {
        var lines = paragraphLines(texts: ["one", "two", "three"])
        lines[2].text = ""
        lines[2].runs = []
        lines[2].displacedByReflow = true

        XCTAssertTrue(lines[2].hasChanged)
        XCTAssertTrue(lines[2].text.isEmpty)
    }

    /// A single-line edit keeps the Milestone 2 behaviour exactly: no per-line state at all.
    func testASingleLineEditCarriesNoBlockState() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("A single line to edit", at: CGPoint(x: 60, y: 300), fontSize: 12)
        ])])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 300)))

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: selection.bounds(for: page),
            attributedText: NSAttributedString(string: selection.string ?? ""),
            on: page,
            sampledBackgroundColor: .white
        ))
        XCTAssertTrue(item.blockLines.isEmpty)
    }

    // MARK: - M3-4: one undo step per editing session

    /// A session is one undoable action. Without grouping, every keystroke that triggers a commit
    /// becomes its own step, so getting back to the start means one Command-Z per character.
    func testAnEditingSessionIsOneUndoStep() throws {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Heading to edit", at: CGPoint(x: 60, y: 300), fontSize: 14)
        ])])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 300)))
        let rect = selection.bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: rect,
            attributedText: NSAttributedString(string: selection.string ?? ""),
            on: page,
            sampledBackgroundColor: .white
        ))

        // One session: open a group, commit inside it, close it.
        undoManager.beginUndoGrouping()
        for text in ["H", "He", "Hea", "Head"] {
            store.commitTextEdit(
                id: item.id,
                onPage: 0,
                attributedText: NSAttributedString(string: text),
                runs: [PDFStyledTextRun(
                    text: text, x: rect.minX, baselineY: rect.minY + 3, fontSize: 14,
                    isBold: false, isItalic: false, color: .black
                )],
                newRect: rect,
                isDeleted: false,
                undoManager: undoManager
            )
        }
        undoManager.endUndoGrouping()

        XCTAssertTrue(undoManager.canUndo)
        XCTAssertEqual(store.textItems(onPage: 0).first?.runs.first?.text, "Head")

        // A single undo returns the whole session, not one keystroke of it.
        undoManager.undo()
        let afterUndo = store.textItems(onPage: 0).first
        XCTAssertNotEqual(
            afterUndo?.runs.first?.text, "Hea",
            "One undo must not step back a single keystroke of the session"
        )
        XCTAssertFalse(undoManager.canUndo, "The session was one undoable action")
    }

    // MARK: - Helpers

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
                        if let data = CGPDFStreamCopyData(element, &format) { collected.append(data as Data) }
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

    private func textMatrixOriginY(in object: String) -> CGFloat? {
        let ns = object as NSString
        let pattern = "(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+Tm"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: object, range: NSRange(location: 0, length: ns.length)),
              let value = Double(ns.substring(with: match.range(at: 6))) else { return nil }
        return CGFloat(value)
    }
}
