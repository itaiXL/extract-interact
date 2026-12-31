import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RealFontSubsetWriteBackTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testInSubsetFontFile2EditCommitsAndSurvivesDiskSave() throws {
        let url = folder.appendingPathComponent("subset.pdf")
        try RealWorldFixtureBuilder.embeddedFontSubsetPDFData(initialText: "Hello abc").write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let pageNS = (page.string ?? "") as NSString
        let range = pageNS.range(of: "Hello abc")
        let origRect = try XCTUnwrap(page.selection(for: range)).bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: origRect,
            attributedText: NSAttributedString(string: "Hello abc"),
            on: page
        ))

        let newAttr = NSAttributedString(string: "Hello cab")
        let run = PDFStyledTextRun(
            text: "Hello cab",
            x: origRect.minX,
            baselineY: origRect.minY + 3,
            fontSize: 18,
            isBold: false,
            isItalic: false,
            color: .black
        )
        let outcome = store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: newAttr,
            runs: [run],
            newRect: origRect,
            undoManager: nil
        )
        XCTAssertEqual(outcome, .committed, "Editing with characters present in the /FontFile2 subset must commit cleanly")

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let text = reopened.page(at: 0)?.string ?? ""
        XCTAssertTrue(text.contains("Hello cab"), "Edited subset text must survive disk write: got \(text)")
    }

    func testSaveACopyKeepsLiveBaselinesAndDirtyStateIsolated() throws {
        let liveURL = folder.appendingPathComponent("live.pdf")
        let copyURL = folder.appendingPathComponent("copy.pdf")
        let data = PDFFixture.makeData(pages: [
            PDFFixture.Page(text: [.init("Live baseline text", at: CGPoint(x: 60, y: 300))])
        ])
        try data.write(to: liveURL)

        let doc = try XCTUnwrap(PDFDocument(url: liveURL))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: liveURL)
        let page = try XCTUnwrap(doc.page(at: 0))
        let pageNS = (page.string ?? "") as NSString
        let range = pageNS.range(of: "Live baseline text")
        let origRect = try XCTUnwrap(page.selection(for: range)).bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: origRect,
            attributedText: NSAttributedString(string: "Live baseline text"),
            on: page
        ))
        let run = PDFStyledTextRun(
            text: "Copied version text",
            x: origRect.minX,
            baselineY: origRect.minY + 3,
            fontSize: 18,
            isBold: false,
            isItalic: false,
            color: .black
        )
        XCTAssertEqual(
            store.commitTextEdit(
                id: item.id,
                onPage: 0,
                attributedText: NSAttributedString(string: "Copied version text"),
                runs: [run],
                newRect: origRect,
                undoManager: nil
            ),
            .committed
        )

        // Ensure baselines exist on the live document before Save a Copy.
        XCTAssertTrue(PDFContentStreamEditor.hasBaseline(for: doc, pageIndex: 0))

        // Save a Copy to `copyURL` as a full rewrite.
        try PDFDocumentSaver.write(doc, to: copyURL, hasPendingNonFigureEdits: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: copyURL.path))
        XCTAssertTrue(PDFDocument(url: copyURL)?.page(at: 0)?.string?.contains("Copied version text") ?? false)
        // Live URL must still be untouched, and live document's dirty edit plan must NOT have been marked saved.
        XCTAssertTrue(PDFDocument(url: liveURL)?.page(at: 0)?.string?.contains("Live baseline text") ?? false)
        XCTAssertTrue(PDFContentStreamEditor.hasBaseline(for: doc, pageIndex: 0))
        let remainingPlan = PDFImageLayerStore.captureSavePlan(for: doc, forFullRewrite: false)
        XCTAssertFalse(remainingPlan.editsByPage.isEmpty, "Save a Copy must not mark live dirty edits as saved")
    }

    func testSessionOriginalBackupKeepBackupUniquenessAndStreamEOFGuard() throws {
        let url = folder.appendingPathComponent("guarded.pdf")
        let initialData = PDFFixture.makeData(pages: [
            PDFFixture.Page(text: [.init("Revision One", at: CGPoint(x: 60, y: 300))])
        ])
        try initialData.write(to: url)

        // Pin session original, then rotate rolling backups > keptBackupCount with identical Date().
        let pinned = PDFDocumentSaver.ensureSessionOriginalBackup(of: url)
        XCTAssertNotNil(pinned)
        let sameDate = Date()
        for _ in 0..<(PDFDocumentSaver.keptBackupCount + 2) {
            XCTAssertNotNil(PDFDocumentSaver.keepBackup(of: url, now: sameDate))
        }
        let rolling = PDFDocumentSaver.appBackups(of: url)
        XCTAssertEqual(rolling.count, PDFDocumentSaver.keptBackupCount, "Rolling backups must stay bounded and exclude session-original.pdf")
        XCTAssertNotNil(PDFDocumentSaver.sessionOriginalBackup(of: url))

        // Build synthetic PDF containing literal "%%EOF" inside a stream BEFORE the real trailer startxref.
        let innerWithFakeEOF = "BT /F1 12 Tf 1 0 0 1 40 200 Tm (%%EOF marker in comment) Tj ET"
        let fakeStream = Data("<< /Length \(innerWithFakeEOF.utf8.count) >>\nstream\n\(innerWithFakeEOF)\nendstream".utf8)
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>".utf8),
            4: fakeStream,
            5: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8)
        ]
        let pdfBytes = RealWorldFixtureBuilder.serializeClassicPDF(objects: objects, rootObjNum: 1)
        // Only ONE real trailer exists, so earlierRevisions(in:) must be empty despite the stream containing "%%EOF".
        XCTAssertTrue(PDFDocumentSaver.earlierRevisions(in: pdfBytes).isEmpty)
    }

    func testPDFFileIdentifierHandlesExtensionlessPDFAndRejectsPPTX() throws {
        let extlessURL = folder.appendingPathComponent("LectureSlidesNoExt")
        try PDFFixture.makeData(pages: [PDFFixture.Page(text: [.init("Valid header", at: CGPoint(x: 60, y: 300))])]).write(to: extlessURL)
        XCTAssertTrue(PDFFileIdentifier.isPDF(extlessURL))

        let fakePPTX = folder.appendingPathComponent("deck.pptx")
        try Data("PK\u{03}\u{04}pretend zip archive".utf8).write(to: fakePPTX)
        XCTAssertFalse(PDFFileIdentifier.isPDF(fakePPTX))
    }
}
