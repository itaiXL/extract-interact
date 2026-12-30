import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Re-spacing a justified paragraph whose line breaks moved.
///
/// Justified spacing is not a property of the words — it is whatever was needed to make that
/// particular set of words reach the margin. Edit the paragraph and the stored spacing is simply
/// wrong for every line that re-broke. These tests pin down both what gets re-spaced and, more
/// importantly, what must not.
@MainActor
final class PDFJustificationTests: XCTestCase {

    private func coverage(
        _ forward: [Int: String],
        bytes: Int = 1
    ) -> PDFFontEncoder.Coverage {
        PDFFontEncoder.Coverage(
            codeByteLength: bytes,
            codeForText: PDFFontEncoder.inverseToUnicode(forward),
            codedWidths: Set(forward.keys),
            drawableCharacters: nil
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("just_\(UUID().uuidString).pdf")
    }

    // MARK: - The arithmetic

    /// The extra width is shared equally between the line's spaces.
    func testTheExtraWidthIsSharedBetweenTheSpaces() {
        let spacing = PDFFontEncoder.justification(
            naturalWidth: 200, measure: 212, spaceCount: 4, fontSize: 12, codeByteLength: 1
        )
        XCTAssertEqual(spacing.wordSpacing, 3.0, accuracy: 0.0001)
        XCTAssertEqual(spacing.tjAdjustment, 0, "A single-byte font uses Tw")
    }

    /// A two-byte font cannot use `Tw` at all, so the same spacing comes back as the `TJ`
    /// adjustment that reproduces it — negative, because a positive `TJ` number moves left.
    func testATwoByteFontGetsATJAdjustmentAndNeverWordSpacing() {
        let spacing = PDFFontEncoder.justification(
            naturalWidth: 200, measure: 212, spaceCount: 4, fontSize: 12, codeByteLength: 2
        )
        XCTAssertEqual(spacing.wordSpacing, 0, "Tw must never be asked for on a two-byte font")
        XCTAssertEqual(spacing.tjAdjustment, -250.0, accuracy: 0.0001, "3pt at 12pt em = 250/1000")
    }

    /// A line with no spaces cannot be justified. One long word is left as it is rather than
    /// having its letters pulled apart.
    func testALineWithNoSpacesIsNotJustified() {
        let spacing = PDFFontEncoder.justification(
            naturalWidth: 100, measure: 300, spaceCount: 0, fontSize: 12, codeByteLength: 1
        )
        XCTAssertTrue(spacing.isZero)
    }

    /// A difference too small to see is not worth rewriting the line for.
    func testANegligibleDifferenceIsRefused() {
        let spacing = PDFFontEncoder.justification(
            naturalWidth: 200, measure: 200.005, spaceCount: 4, fontSize: 12, codeByteLength: 1
        )
        XCTAssertTrue(spacing.isZero)
    }

    /// An absurd requirement means the measurement and the text disagree. Filling the line would
    /// look far worse than leaving it ragged, so it is refused.
    func testAnAbsurdSpacingRequirementIsRefused() {
        let spacing = PDFFontEncoder.justification(
            naturalWidth: 100, measure: 400, spaceCount: 2, fontSize: 12, codeByteLength: 1
        )
        XCTAssertTrue(
            spacing.isZero,
            "150pt added to each space on a 12pt line is not justification"
        )
    }

    /// Tightening is allowed as well as stretching: a line that grew past the margin is pulled
    /// back in, which is what a typesetter would do.
    func testALineThatOvershotIsTightened() {
        let spacing = PDFFontEncoder.justification(
            naturalWidth: 212, measure: 200, spaceCount: 4, fontSize: 12, codeByteLength: 1
        )
        XCTAssertEqual(spacing.wordSpacing, -3.0, accuracy: 0.0001)
    }

    // MARK: - Which lines may be touched

    /// The two rules that matter, together: the last line is never stretched, and a line whose
    /// text did not change is never touched at all.
    func testOnlyChangedNonLastLinesAreRespaced() {
        let lines = [
            PDFTextBlockModel.Justifier.LineInput(
                text: "the quick brown fox jumps", naturalWidth: 200,
                fontSize: 12, isChanged: true
            ),
            PDFTextBlockModel.Justifier.LineInput(
                text: "over the lazy dog and then", naturalWidth: 200,
                fontSize: 12, isChanged: false
            ),
            PDFTextBlockModel.Justifier.LineInput(
                text: "stops.", naturalWidth: 40,
                fontSize: 12, isChanged: true
            )
        ]
        let spacing = PDFTextBlockModel.Justifier.spacing(for: lines, measure: 212)

        XCTAssertEqual(spacing.count, 3)
        XCTAssertEqual(spacing[0].wordSpacing, 3.0, accuracy: 0.0001, "Changed, not last: re-spaced")
        XCTAssertTrue(spacing[1].isZero, "Unchanged lines keep their original bytes")
        XCTAssertTrue(
            spacing[2].isZero,
            "The final line of a justified paragraph is deliberately short and is never stretched"
        )
    }

    /// A line the reflow emptied is not the paragraph's final line, so the last line that still
    /// has text is the one spared.
    func testTheLastLineWithTextIsTheOneSpared() {
        let lines = [
            PDFTextBlockModel.Justifier.LineInput(
                text: "first line of the paragraph", naturalWidth: 200,
                fontSize: 12, isChanged: true
            ),
            PDFTextBlockModel.Justifier.LineInput(
                text: "second and final line", naturalWidth: 120,
                fontSize: 12, isChanged: true
            ),
            PDFTextBlockModel.Justifier.LineInput(
                text: "", naturalWidth: 0, fontSize: 12, isChanged: true
            )
        ]
        let spacing = PDFTextBlockModel.Justifier.spacing(for: lines, measure: 212)
        XCTAssertEqual(spacing[0].wordSpacing, 3.0, accuracy: 0.0001)
        XCTAssertTrue(spacing[1].isZero, "Still the paragraph's final line of text")
        XCTAssertTrue(spacing[2].isZero, "An emptied line has nothing to space")
    }

    /// Only interior spaces count. Padding a line's leading or trailing space would push the text
    /// off the margin it is supposed to be reaching.
    func testOnlyInteriorSpacesCount() {
        XCTAssertEqual(PDFTextBlockModel.Justifier.spaceCount(in: "  a b c  "), 2)
        XCTAssertEqual(PDFTextBlockModel.Justifier.spaceCount(in: "one"), 0)
        XCTAssertEqual(PDFTextBlockModel.Justifier.spaceCount(in: "one two"), 1)
    }

    // MARK: - What gets written

    /// The `TJ` array a two-byte font is justified with: the adjustment follows every space, and
    /// the glyph codes stay exactly as the font encodes them.
    func testTheTJArrayPutsTheAdjustmentAfterEverySpace() throws {
        // Identity-H style: space is glyph 3, not ASCII 32.
        let cov = coverage([0x0003: " ", 0x004C: "i", 0x0056: "s"], bytes: 2)
        let array = try XCTUnwrap(
            PDFFontEncoder.justifiedTJArray("is is", with: cov, adjustmentAfterSpace: -250)
        )

        XCTAssertEqual(
            array, "[<004C00560003> -250.00 <004C0056>]",
            "The space glyph still belongs to the string it ends; the adjustment follows it"
        )
    }

    /// With no space in the font there is nothing to adjust, so a plain string comes back and the
    /// caller writes it unchanged.
    func testTheTJArrayFallsBackToAPlainStringWithoutASpaceCode() throws {
        let cov = coverage([0x004C: "i", 0x0056: "s"], bytes: 2)
        let array = try XCTUnwrap(
            PDFFontEncoder.justifiedTJArray("is", with: cov, adjustmentAfterSpace: -250)
        )
        XCTAssertEqual(array, "[<004C0056>]")
    }

    // MARK: - Which operator the writer chooses

    /// A single-byte font carries its spacing in `Tw`, so the string itself is written with a
    /// plain `Tj` and nothing about it changes.
    func testASingleByteJustifiedRunIsWrittenWithTj() throws {
        let cov = coverage([0x20: " ", 0x41: "A", 0x42: "B"])
        let show = try XCTUnwrap(PDFContentStreamEditor.showOperator(
            "A B", coverage: cov, wordSpace: 3.0, fontSize: 12
        ))
        XCTAssertEqual(show, "<412042> Tj")
        XCTAssertFalse(show.contains("TJ"), "Tw carries the spacing for a one-byte font")
    }

    /// A two-byte font gets a `TJ` array instead, because `Tw` has no effect on it at all. This
    /// is the bug the array exists to prevent: without it the glyphs would be written tight while
    /// the advance arithmetic assumed they had been spread.
    func testATwoByteJustifiedRunIsWrittenWithATJArray() throws {
        let cov = coverage([0x0003: " ", 0x004C: "i", 0x0056: "s"], bytes: 2)
        let show = try XCTUnwrap(PDFContentStreamEditor.showOperator(
            "is is", coverage: cov, wordSpace: 3.0, fontSize: 12
        ))
        XCTAssertTrue(show.hasSuffix(" TJ"), "Spacing has to travel as numbers, not as Tw")
        XCTAssertTrue(show.contains("-250.00"), "3pt at a 12pt em is 250 thousandths")
    }

    /// With no spacing to carry, a two-byte run is written as plainly as any other: the array is
    /// only there when it has something to say.
    func testATwoByteRunWithNoSpacingStaysAPlainTj() throws {
        let cov = coverage([0x0003: " ", 0x004C: "i", 0x0056: "s"], bytes: 2)
        let show = try XCTUnwrap(PDFContentStreamEditor.showOperator(
            "is is", coverage: cov, wordSpace: 0, fontSize: 12
        ))
        XCTAssertEqual(show, "<004C00560003004C0056> Tj")
    }

    // MARK: - End to end

    /// The save itself: editing a non-last line of a justified paragraph writes that line's new
    /// word spacing, and leaves the paragraph's final line byte-identical.
    func testEditingAJustifiedParagraphRespacesOnlyTheChangedLine() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let seed = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Testicular tumors are common", at: CGPoint(x: 60, y: 300), fontSize: 12),
            .init("neoplasms of older intact dogs", at: CGPoint(x: 60, y: 286), fontSize: 12),
            .init("and are often found.", at: CGPoint(x: 60, y: 272), fontSize: 12)
        ])])
        XCTAssertTrue(seed.write(to: url))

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

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: blockRect,
            attributedText: NSAttributedString(
                string: lines.map(\.originalText).joined(separator: "\n")
            ),
            on: page,
            sampledBackgroundColor: .white,
            blockLines: lines,
            blockIsJustified: true,
            blockMeasure: blockRect.width
        ))
        XCTAssertTrue(item.blockIsJustified)
        XCTAssertEqual(item.blockMeasure, blockRect.width, accuracy: 0.001)

        // The first line is shortened, which in a justified paragraph means its spaces have to
        // widen to reach the margin again. The other two lines are untouched.
        let edited = "Testicular tumors are rare"
        let results: [(text: String, runs: [PDFStyledTextRun])] = [
            (edited, [PDFStyledTextRun(
                text: edited,
                x: lines[0].originalRect.minX,
                baselineY: lines[0].originalRect.minY + 3,
                fontSize: 12, isBold: false, isItalic: false, color: .black
            )]),
            (lines[1].originalText, []),
            (lines[2].originalText, [])
        ]

        let before = textObjects(in: try contentStream(of: url))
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
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let afterStream = try contentStream(of: url)
        let after = textObjects(in: afterStream)

        // The edited line was re-spaced: a Tw operator now carries the extra width.
        let rewritten = after.filter { $0.contains("rare") }
        XCTAssertFalse(rewritten.isEmpty, "The edited line must have been written")
        XCTAssertTrue(
            rewritten.contains { $0.contains(" Tw") },
            "A shortened line of a justified paragraph must be re-spaced with Tw"
        )

        // The paragraph's final line was never stretched, and its bytes did not move.
        let finalLine = before.filter { object in
            guard let y = textMatrixOriginY(in: object) else { return false }
            return abs(y - 272) < 6
        }
        XCTAssertEqual(finalLine.count, 1, "The seed gives each line its own text object")
        XCTAssertTrue(
            after.contains(finalLine[0]),
            "The final line of a justified paragraph must be byte-identical after saving"
        )
    }

    /// An unjustified paragraph is left alone: no measure is asked for, so no spacing is written
    /// and a ragged-right paragraph stays ragged.
    func testAnUnjustifiedParagraphIsNeverRespaced() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let seed = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Testicular tumors are common", at: CGPoint(x: 60, y: 300), fontSize: 12),
            .init("neoplasms of older intact dogs", at: CGPoint(x: 60, y: 286), fontSize: 12)
        ])])
        XCTAssertTrue(seed.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        var lines: [TextLayerItem.BlockLine] = []
        for probeY in [CGFloat(300), 286] {
            let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 120, y: probeY)))
            lines.append(TextLayerItem.BlockLine(
                originalRect: selection.bounds(for: page),
                originalText: selection.string ?? "",
                text: selection.string ?? "",
                runs: []
            ))
        }
        let blockRect = lines[0].originalRect.union(lines[1].originalRect)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: blockRect,
            attributedText: NSAttributedString(
                string: lines.map(\.originalText).joined(separator: "\n")
            ),
            on: page,
            sampledBackgroundColor: .white,
            blockLines: lines
        ))
        XCTAssertFalse(item.blockIsJustified, "Nothing said this paragraph was justified")

        let edited = "Testicular tumors are rare"
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: edited + "\n" + lines[1].originalText),
            runs: [PDFStyledTextRun(
                text: edited,
                x: lines[0].originalRect.minX,
                baselineY: lines[0].originalRect.minY + 3,
                fontSize: 12, isBold: false, isItalic: false, color: .black
            )],
            newRect: blockRect,
            isDeleted: false,
            lineResults: [(edited, [PDFStyledTextRun(
                text: edited,
                x: lines[0].originalRect.minX,
                baselineY: lines[0].originalRect.minY + 3,
                fontSize: 12, isBold: false, isItalic: false, color: .black
            )]), (lines[1].originalText, [])],
            undoManager: nil
        )
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let rewritten = textObjects(in: try contentStream(of: url)).filter { $0.contains("rare") }
        XCTAssertFalse(rewritten.isEmpty, "The edited line must have been written")
        for object in rewritten {
            XCTAssertFalse(
                object.contains(" Tw"),
                "A paragraph that was not justified must not acquire word spacing"
            )
        }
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

    private func textMatrixOriginY(in object: String) -> CGFloat? {
        let ns = object as NSString
        let pattern = "(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+Tm"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: object, range: NSRange(location: 0, length: ns.length)),
              let value = Double(ns.substring(with: match.range(at: 6))) else { return nil }
        return CGFloat(value)
    }
}
