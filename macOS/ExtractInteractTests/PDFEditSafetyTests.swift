import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// The three page layouts that scrambled real lecture PDFs, and the guard that now stops any edit
/// which would not read back correctly from ever being shown or saved.
///
/// * A PowerPoint slide printed through Acrobat: `/Rotate 90`, text at a quarter turn. A click on
///   one bullet used to edit the whole slide body as one line, interleaving every line's letters.
/// * A Chrome summary: Type 3 fonts switching mid-word under a flipped matrix. An edited line used
///   to land a few points off its baseline, and its child line was cleared.
/// * A Word timetable: a label and its value on one baseline, a tab stop apart. Editing the value
///   used to drag it onto the label and letter-space it back out to the old width.
@MainActor
final class PDFEditSafetyTests: XCTestCase {

    private var cleanup: [URL] = []

    override func tearDown() {
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        cleanup.removeAll()
        super.tearDown()
    }

    private func open(_ data: Data, named name: String) throws -> (URL, PDFDocument, PDFImageLayerStore, PDFPage) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)_\(UUID().uuidString).pdf")
        try data.write(to: url)
        cleanup.append(url)
        if let folder = PDFDocumentSaver.backupFolder(for: url) { cleanup.append(folder) }
        let document = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(document, sourceURL: url)
        return (url, document, store, try XCTUnwrap(document.page(at: 0)))
    }

    private func inspect(
        _ document: PDFDocument,
        rect: CGRect,
        focus: CGPoint? = nil
    ) throws -> PDFContentStreamEditor.InspectedTextLineResult {
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: document))
        let base = try XCTUnwrap(store.ensureBaseData())
        return try XCTUnwrap(PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: rect,
            focusPoint: focus,
            inBaseData: base,
            cacheHandle: PDFContentStreamEditor.documentCache(for: document)
        ))
    }

    private func text(of url: URL) throws -> String {
        try XCTUnwrap(PDFDocument(url: url)?.page(at: 0)?.string)
    }

    /// One line of a saved file, read the way the editor reads it. PDFKit extracts no text from
    /// the synthetic Type 3 fonts, so those tests read through the content stream instead.
    private func savedLine(_ url: URL, around point: CGPoint) throws -> String {
        let reread = try XCTUnwrap(PDFDocument(url: url))
        PDFImageLayerStore.configureDocument(reread, sourceURL: url)
        let line = try inspect(reread, rect: CGRect(x: point.x - 40, y: point.y - 6, width: 400, height: 12), focus: point)
        return withExtendedLifetime(reread) { line.runs.map(\.text).joined() }
    }

    private func run(
        _ text: String, x: CGFloat, y: CGFloat, size: CGFloat, resource: String,
        cos: CGFloat = 1, sin: CGFloat = 0
    ) -> PDFStyledTextRun {
        PDFStyledTextRun(
            text: text, x: x, baselineY: y, fontSize: size,
            isBold: false, isItalic: false, color: .black,
            cosAngle: cos, sinAngle: sin,
            resourceName: resource,
            colorSpec: .gray(0)
        )
    }

    // MARK: - Reading a rectangle gives one line, never several interleaved

    /// The page-4 failure in one assertion: a rect over the whole slide body, clicked on one line,
    /// yields that line — not every line's letters sorted together.
    func testARectOverSeveralRotatedLinesReadsOnlyTheClickedLine() throws {
        let (_, document, _, _) = try open(PDFFixture.rotatedSlideData(), named: "rotated_read")
        let body = CGRect(x: 200, y: 50, width: 170, height: 400)
        let x = PDFFixture.rotatedSlideLineX[2]
        let clicked = CGPoint(x: x - 10, y: 120)

        let result = try inspect(document, rect: body, focus: clicked)

        XCTAssertEqual(result.runs.map(\.text).joined(), PDFFixture.rotatedSlideLines[2])
        XCTAssertGreaterThanOrEqual(result.lineCount, 4, "The rect held the whole body")
        XCTAssertTrue(result.isNarrowerThanRequest)
        XCTAssertEqual(result.anchorBaseline.x, x, accuracy: 0.01, "The anchor is that line's baseline")
        XCTAssertEqual(result.anchorBaseline.y, PDFFixture.rotatedSlideLineStartY, accuracy: 0.01)
        XCTAssertLessThan(result.lineRect.width, 40, "The returned rect is one line across, not the body")
    }

    /// Text spacing is carried in page points: `Tc` written for a `1 Tf` run under a x30 `Tm` must
    /// come back thirty times larger, or a re-emitted run is spaced wrongly.
    func testTextStateIsReadInPagePointsUnderAScaledTextMatrix() throws {
        let (_, document, _, _) = try open(PDFFixture.rotatedSlideData(), named: "rotated_units")
        let result = try inspect(document, rect: CGRect(x: 200, y: 50, width: 40, height: 400))
        let first = try XCTUnwrap(result.runs.first)
        XCTAssertEqual(first.fontSize, PDFFixture.rotatedSlideFontSize, accuracy: 0.01)
        XCTAssertEqual(first.charSpace, 0, accuracy: 0.0001)
    }

    // MARK: - Rotated slides

    /// Editing one bullet on a rotated slide changes that bullet and nothing else.
    func testEditingOneRotatedLineLeavesTheRestOfTheSlideAlone() throws {
        let (url, document, store, page) = try open(PDFFixture.rotatedSlideData(), named: "rotated_edit")
        let x = PDFFixture.rotatedSlideLineX[0]
        let line = try inspect(document, rect: CGRect(x: 200, y: 50, width: 170, height: 400),
                               focus: CGPoint(x: x - 10, y: 100))
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: line.lineRect,
            attributedText: NSAttributedString(string: PDFFixture.rotatedSlideLines[0]),
            on: page,
            sampledBackgroundColor: .white
        ))
        let outcome = store.commitTextEdit(
            id: item.id, onPage: 0,
            attributedText: NSAttributedString(string: "Generalised seizure"),
            runs: [run("Generalised seizure", x: x, y: PDFFixture.rotatedSlideLineStartY,
                       size: PDFFixture.rotatedSlideFontSize, resource: "F1", cos: 0, sin: 1)],
            newRect: line.lineRect,
            undoManager: nil
        )
        XCTAssertEqual(outcome, .committed)
        try PDFDocumentSaver.write(document, to: url, hasPendingNonFigureEdits: false)

        let saved = try text(of: url)
        XCTAssertTrue(saved.contains("Generalised seizure"))
        XCTAssertFalse(saved.contains("Generalised epileptic"))
        XCTAssertTrue(saved.contains(PDFFixture.rotatedSlideTitle), "The title must survive")
        for untouched in PDFFixture.rotatedSlideLines.dropFirst() {
            XCTAssertTrue(saved.contains(untouched), "“\(untouched)” must survive")
        }
    }

    /// Clearing the whole body for a one-line edit is exactly what scrambled the slide. Opening it
    /// is refused before anything is hidden, and the refusal says why.
    func testHidingSeveralLinesForAOneLineEditIsRefused() throws {
        // The store holds its document weakly, so the test must keep it alive.
        let (_, document, store, page) = try open(PDFFixture.rotatedSlideData(), named: "rotated_refuse")
        defer { withExtendedLifetime(document) {} }
        let item = store.beginTextEdit(
            forOriginalRect: CGRect(x: 200, y: 50, width: 170, height: 400),
            attributedText: NSAttributedString(string: "whole body"),
            on: page,
            sampledBackgroundColor: .white
        )
        XCTAssertNil(item)
        XCTAssertNotNil(store.lastTextEditRefusal)
        XCTAssertTrue(store.textItems(onPage: 0).isEmpty, "Nothing was hidden")
    }

    /// Paragraph grouping turns rotated lines upright, groups them, and turns them back.
    func testRotatedLinesGroupIntoAParagraph() {
        let angle = CGFloat.pi / 2
        let lines = [
            "Is a disorder of the brain", "characterized by an enduring", "predisposition to seizures"
        ].enumerated().map { index, text -> PDFTextBlockModel.Line in
            let x = 300 + CGFloat(index) * 30
            return PDFTextBlockModel.Line(
                text: text,
                rect: CGRect(x: x - 20, y: 60, width: 25, height: 300),
                baseline: CGPoint(x: x, y: 60),
                fontSize: 24,
                resourceName: "F1",
                angleRadians: angle
            )
        }
        let blocks = PDFTextBlockModel.blocks(from: lines)
        XCTAssertEqual(blocks.count, 1, "Three evenly spaced, aligned lines are one paragraph")
        XCTAssertEqual(blocks.first?.lines.map(\.text), lines.map(\.text), "In reading order")
        XCTAssertEqual(blocks.first?.measure ?? 0, 300, accuracy: 1, "Measured along the lines")
        XCTAssertEqual(blocks.first?.leading ?? 0, 30, accuracy: 0.5)
    }

    /// The photo on a rotated slide is stored upright and drawn at a quarter turn on a page turned
    /// back by `/Rotate`. Its copy has to come out the way the slide shows it: red on top.
    func testAPhotoOnARotatedSlideCopiesUpright() throws {
        let (_, _, _, page) = try open(PDFFixture.rotatedSlideData(), named: "rotated_photo")
        let media = page.bounds(for: .mediaBox)
        let photo = PDFFixture.rotatedSlidePhotoRect
        let hotspot = Hotspot(
            pageIndex: 0,
            x: photo.minX / media.width,
            y: (media.height - photo.maxY) / media.height,
            width: photo.width / media.width,
            height: photo.height / media.height,
            kind: .image
        )
        let copied = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let cg = try XCTUnwrap(copied.resolvedCGImage())
        XCTAssertEqual([cg.width, cg.height], [40, 30], "Upright: as wide as the stored photo")

        let rep = NSBitmapImageRep(cgImage: cg)
        let top = try XCTUnwrap(rep.colorAt(x: cg.width / 2, y: 2)?.usingColorSpace(.sRGB))
        let bottom = try XCTUnwrap(rep.colorAt(x: cg.width / 2, y: cg.height - 3)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(top.redComponent, 0.8, "Red belongs on top")
        XCTAssertLessThan(top.blueComponent, 0.2)
        XCTAssertGreaterThan(bottom.blueComponent, 0.8, "Blue belongs below")
    }

    /// A photo stored at fewer pixels than a Retina screen shows per point used to be copied as an
    /// upsampled render of itself: a 220x293 JPEG on a slide came back 385x464. A copy hands over
    /// the pixels the file holds, no more.
    func testALowResolutionPhotoCopiesAtItsOwnPixelCount() throws {
        let photo = PDFFixture.jpegBacked(PDFFixture.photoLikeImage(width: 120, height: 80))
        let placed = CGRect(x: 100, y: 100, width: 300, height: 200)
        let document = PDFFixture.makeDocument(pages: [.init(images: [.init(image: photo, rect: placed)])])
        let page = try XCTUnwrap(document.page(at: 0))
        let size = PDFFixture.slideSize
        let hotspot = Hotspot(
            pageIndex: 0,
            x: placed.minX / size.width,
            y: (size.height - placed.maxY) / size.height,
            width: placed.width / size.width,
            height: placed.height / size.height,
            kind: .image
        )
        let copied = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let cg = try XCTUnwrap(copied.resolvedCGImage())
        XCTAssertEqual([cg.width, cg.height], [120, 80], "The photo's own pixels, not a render of them")
        XCTAssertEqual(copied.size.width, placed.width, accuracy: 0.01, "Still sized as the page shows it")
    }

    // MARK: - Type 3 fonts

    func testAType3LineReadsAsItselfWithItsOwnBaseline() throws {
        let (_, document, _, _) = try open(PDFFixture.skiaType3Data(), named: "type3_read")
        // A rect over both lines, clicked on the parent: only the parent, on its own baseline.
        let both = CGRect(x: 60, y: 255, width: 300, height: 45)
        let clicked = CGPoint(x: 100, y: PDFFixture.type3ParentBaselineY + 3)
        let result = try inspect(document, rect: both, focus: clicked)
        XCTAssertEqual(result.runs.map(\.text).joined(), PDFFixture.type3ParentLine)
        XCTAssertEqual(result.anchorBaseline.y, PDFFixture.type3ParentBaselineY, accuracy: 0.01)
        XCTAssertEqual(result.anchorBaseline.x, PDFFixture.type3ParentX, accuracy: 0.01)
        XCTAssertEqual(result.lineCount, 2)
    }

    /// The Chrome summary's line came back 3.18 pt above its bullet. Such an edit is now refused;
    /// the same edit on the right baseline is kept, and the child line is untouched.
    func testAType3EditOffItsBaselineIsRefusedAndOnItIsKept() throws {
        let (url, document, store, page) = try open(PDFFixture.skiaType3Data(), named: "type3_edit")
        let line = try inspect(
            document,
            rect: CGRect(x: 60, y: 255, width: 300, height: 45),
            focus: CGPoint(x: 100, y: PDFFixture.type3ParentBaselineY + 3)
        )
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: line.lineRect,
            attributedText: NSAttributedString(string: PDFFixture.type3ParentLine),
            on: page,
            sampledBackgroundColor: .white
        ))

        let drifted = store.commitTextEdit(
            id: item.id, onPage: 0,
            attributedText: NSAttributedString(string: "Mediastinal mass"),
            runs: [run("Mediastinal mass", x: PDFFixture.type3ParentX,
                       y: PDFFixture.type3ParentBaselineY + 3.18,
                       size: PDFFixture.type3FontSize, resource: "T3a")],
            newRect: line.lineRect,
            undoManager: nil
        )
        guard case .refused = drifted else {
            return XCTFail("A line 3 pt off its baseline must be refused")
        }

        let placed = store.commitTextEdit(
            id: item.id, onPage: 0,
            attributedText: NSAttributedString(string: "Mediastinal mass"),
            runs: [run("Mediastinal mass", x: PDFFixture.type3ParentX,
                       y: PDFFixture.type3ParentBaselineY,
                       size: PDFFixture.type3FontSize, resource: "T3a")],
            newRect: line.lineRect,
            undoManager: nil
        )
        XCTAssertEqual(placed, .committed)
        try PDFDocumentSaver.write(document, to: url, hasPendingNonFigureEdits: false)
        XCTAssertEqual(
            try savedLine(url, around: CGPoint(x: PDFFixture.type3ParentX + 20, y: PDFFixture.type3ParentBaselineY + 3)),
            "Mediastinal mass"
        )
        XCTAssertEqual(
            try savedLine(url, around: CGPoint(x: PDFFixture.type3ChildX + 20, y: PDFFixture.type3ChildBaselineY + 3)),
            PDFFixture.type3ChildLine,
            "The child line must survive"
        )
    }

    // MARK: - Word tab stops

    /// The value is read on its own, at its own position, even from a rect spanning the label.
    func testAValueAfterATabStopReadsOnItsOwn() throws {
        let (_, document, _, _) = try open(PDFFixture.wordTabStopData(), named: "word_read")
        let wholeRow = CGRect(x: 50, y: 395, width: 500, height: 16)
        let onValue = CGPoint(x: 400, y: PDFFixture.wordBaselineY + 4)
        let result = try inspect(document, rect: wholeRow, focus: onValue)
        XCTAssertEqual(result.runs.map(\.text).joined(), PDFFixture.wordValue)
        XCTAssertTrue(result.wasSplitAtColumnGap)
        XCTAssertEqual(result.anchorBaseline.x, PDFFixture.wordValueX, accuracy: 0.01)
        XCTAssertGreaterThan(result.lineRect.minX, PDFFixture.wordValueX - 2)

        let onLabel = try inspect(document, rect: wholeRow, focus: CGPoint(x: 100, y: PDFFixture.wordBaselineY + 4))
        XCTAssertEqual(onLabel.runs.map(\.text).joined(), PDFFixture.wordLabel)
    }

    /// Editing the value leaves the label exactly as it was, and adds no letter-spacing.
    func testEditingAValueLeavesItsLabelAlone() throws {
        let (url, document, store, page) = try open(PDFFixture.wordTabStopData(), named: "word_edit")
        let value = try inspect(
            document,
            rect: CGRect(x: 50, y: 395, width: 500, height: 16),
            focus: CGPoint(x: 400, y: PDFFixture.wordBaselineY + 4)
        )
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: value.lineRect,
            attributedText: NSAttributedString(string: PDFFixture.wordValue),
            on: page,
            sampledBackgroundColor: .white
        ))
        let replacement = "from 27 August 2026 9.00 AM"
        let outcome = store.commitTextEdit(
            id: item.id, onPage: 0,
            attributedText: NSAttributedString(string: replacement),
            runs: [run(replacement, x: PDFFixture.wordValueX, y: PDFFixture.wordBaselineY,
                       size: 12, resource: "F1")],
            newRect: value.lineRect,
            undoManager: nil
        )
        XCTAssertEqual(outcome, .committed)
        try PDFDocumentSaver.write(document, to: url, hasPendingNonFigureEdits: false)

        let saved = try text(of: url)
        XCTAssertTrue(saved.contains(PDFFixture.wordLabel), "The label must survive untouched")
        XCTAssertTrue(saved.contains(replacement))
        XCTAssertFalse(saved.contains(PDFFixture.wordValue))
        XCTAssertTrue(saved.contains(PDFFixture.wordNextValue))

        let reread = try XCTUnwrap(PDFDocument(url: url))
        PDFImageLayerStore.configureDocument(reread, sourceURL: url)
        let edited = try inspect(reread, rect: CGRect(x: 300, y: 395, width: 250, height: 16))
        XCTAssertEqual(edited.anchorBaseline.x, PDFFixture.wordValueX, accuracy: 0.5, "The value stays in its column")
        XCTAssertEqual(edited.runs.first?.charSpace ?? 0, 0, accuracy: 0.001, "No letter-spacing was added")
    }

    // MARK: - The guard

    /// New text drawn on top of itself — all of a line's pieces at one spot — is refused.
    func testOverlappingReplacementTextIsRefused() throws {
        let (_, document, store, page) = try open(PDFFixture.wordTabStopData(), named: "guard_overlap")
        let value = try inspect(document, rect: CGRect(x: 300, y: 395, width: 250, height: 16))
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: value.lineRect,
            attributedText: NSAttributedString(string: PDFFixture.wordValue),
            on: page,
            sampledBackgroundColor: .white
        ))
        let stacked = ["from 26", "August", "2026"].map {
            run($0, x: PDFFixture.wordValueX, y: PDFFixture.wordBaselineY, size: 12, resource: "F1")
        }
        let outcome = store.commitTextEdit(
            id: item.id, onPage: 0,
            attributedText: NSAttributedString(string: "from 26 August 2026"),
            runs: stacked,
            newRect: value.lineRect,
            undoManager: nil
        )
        guard case .refused = outcome else { return XCTFail("Stacked text must be refused") }
        XCTAssertTrue(
            store.textItems(onPage: 0).allSatisfy { !$0.isCommitted },
            "A refused edit changes nothing"
        )
    }

    // MARK: - Getting a file back

    /// Each incremental save leaves the earlier file intact in front of it; restoring one gives
    /// back those exact bytes and keeps what was there as a backup.
    func testAnEarlierSaveInsideTheFileRestoresByteForByte() throws {
        let (url, document, store, page) = try open(PDFFixture.wordTabStopData(), named: "restore")
        let original = try Data(contentsOf: url)

        let value = try inspect(document, rect: CGRect(x: 300, y: 395, width: 250, height: 16))
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: value.lineRect,
            attributedText: NSAttributedString(string: PDFFixture.wordValue),
            on: page,
            sampledBackgroundColor: .white
        ))
        store.commitTextEdit(
            id: item.id, onPage: 0,
            attributedText: NSAttributedString(string: "changed"),
            runs: [run("changed", x: PDFFixture.wordValueX, y: PDFFixture.wordBaselineY, size: 12, resource: "F1")],
            newRect: value.lineRect,
            undoManager: nil
        )
        try PDFDocumentSaver.write(document, to: url, hasPendingNonFigureEdits: false)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, original.count)

        let revisions = PDFDocumentSaver.earlierRevisions(of: url)
        let last = try XCTUnwrap(revisions.first)
        XCTAssertEqual(last.savesBack, 1)
        XCTAssertEqual(last.byteCount, original.count)

        try PDFDocumentSaver.restore(last, of: url)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertFalse(PDFDocumentSaver.appBackups(of: url).isEmpty, "What was there is kept as a backup")
    }

    func testBackupsAreKeptAndBounded() throws {
        let (url, _, _, _) = try open(PDFFixture.wordTabStopData(), named: "backups")
        let start = Date()
        for step in 0..<(PDFDocumentSaver.keptBackupCount + 2) {
            XCTAssertNotNil(PDFDocumentSaver.keepBackup(of: url, now: start.addingTimeInterval(Double(step))))
        }
        let backups = PDFDocumentSaver.appBackups(of: url)
        XCTAssertEqual(backups.count, PDFDocumentSaver.keptBackupCount)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(backups.first).url), try Data(contentsOf: url))
    }
}
