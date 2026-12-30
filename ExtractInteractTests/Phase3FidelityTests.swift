import AppKit
import CoreGraphics
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class Phase3FidelityTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // 1. Subset /FontFile2 GID outline verification + SHA-256 cache collision resistance
    func testSubsetTrueTypeCanRenderRejectsMissingGlyphsAndAvoidsCacheCollision() {
        let dataA = RealWorldFixtureBuilder.minimalSubsetTrueTypeData(
            includedScalars: Array("ABC".unicodeScalars),
            familyName: "SubsetSameName"
        )
        let dataB = RealWorldFixtureBuilder.minimalSubsetTrueTypeData(
            includedScalars: Array("XYZ".unicodeScalars),
            familyName: "SubsetSameName"
        )
        let progA = PDFFontResolver.loadEmbeddedProgram(dataA, kind: .trueType)
        let progB = PDFFontResolver.loadEmbeddedProgram(dataB, kind: .trueType)

        XCTAssertNotEqual(progA.programHash, progB.programHash, "Distinct font streams must produce distinct SHA-256 digests")

        let allAsciiToUnicode: [Int: String] = [
            65: "A", 66: "B", 67: "C", 88: "X", 89: "Y", 90: "Z", 81: "Q"
        ]
        let covA = PDFFontEncoder.coverage(
            toUnicode: allAsciiToUnicode,
            codeByteLength: 1,
            widthCodes: Set(allAsciiToUnicode.keys),
            embedded: progA
        )
        let covB = PDFFontEncoder.coverage(
            toUnicode: allAsciiToUnicode,
            codeByteLength: 1,
            widthCodes: Set(allAsciiToUnicode.keys),
            embedded: progB
        )

        XCTAssertTrue(PDFFontEncoder.canRender("ABC", with: covA))
        XCTAssertFalse(PDFFontEncoder.canRender("Q", with: covA), "Missing glyph Q must be rejected even if declared in ToUnicode/Widths")
        XCTAssertFalse(PDFFontEncoder.canRender("XYZ", with: covA), "Subset A must not inherit Subset B glyphs")
        XCTAssertTrue(PDFFontEncoder.canRender("XYZ", with: covB))
        XCTAssertFalse(PDFFontEncoder.canRender("A", with: covB), "Subset B must not inherit Subset A glyphs")
    }

    // 2. Ligature-aware longest-match lookahead in PDFFontEncoder.segments
    func testLigatureSegmentsPreserveMultiCharLigature() {
        let cov = PDFFontEncoder.Coverage(
            codeByteLength: 1,
            codeForText: ["a": 97, "b": 98, "fi": 1],
            codedWidths: [97, 98, 1],
            drawableCharacters: nil
        )
        let segs = PDFFontEncoder.segments(
            for: "abfi",
            originalResource: "F1",
            coverage: cov,
            substituteName: "Helvetica"
        )
        XCTAssertEqual(segs, [PDFFontEncoder.Segment(text: "abfi", strategy: .originalResource(name: "F1"))])
    }

    // 3. inspectTextLineRuns preserves superscript attributes & inherited Form XObject /Resources
    func testInspectTextLineRunsPreservesSuperscriptAndInheritedFormResources() throws {
        let stemData = RealWorldFixtureBuilder.stemAndTablePDFData()
        let stemDoc = try XCTUnwrap(PDFDocument(data: stemData))
        let stemPage = try XCTUnwrap(stemDoc.page(at: 0))
        let lineSel = try XCTUnwrap(stemDoc.findString("Calcium", withOptions: []).first)
        let lineRect = lineSel.bounds(for: stemPage).insetBy(dx: -120, dy: -10)

        let inspected = PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: lineRect,
            focusPoint: CGPoint(x: 100, y: 332),
            inBaseData: stemData,
            cacheHandle: nil
        )
        let result = try XCTUnwrap(inspected)
        XCTAssertGreaterThanOrEqual(result.runs.count, 2, "Superscript '2+' (10 pt) must stay separate from 'Calcium ion' (16 pt)")

        let formData = RealWorldFixtureBuilder.rotatedSlideWithFormXObjectPDFData()
        let formInspect = PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: CGRect(x: 60, y: 200, width: 300, height: 50),
            focusPoint: CGPoint(x: 120, y: 222),
            inBaseData: formData,
            cacheHandle: nil
        )
        let formResult = try XCTUnwrap(formInspect)
        let formJoined = formResult.runs.map(\.text).joined()
        XCTAssertTrue(formJoined.contains("Inherited Form Heading"), "Form XObject without own /Resources must inherit parent /Font: got '\(formJoined)'")
    }

    // 4. Hebrew RTL write-back preserves logical searchability (no reversed string in PDF)
    func testHebrewRTLRoundTripIsLogicallySearchable() throws {
        let url = folder.appendingPathComponent("hebrew.pdf")
        try RealWorldFixtureBuilder.hebrewRTLPDFData().write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let pageNS = (page.string ?? "") as NSString
        let range = pageNS.range(of: "שלום")
        XCTAssertNotEqual(range.location, NSNotFound)
        let origRect = try XCTUnwrap(page.selection(for: CGRect(x: 200, y: 280, width: 320, height: 40))).bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: origRect,
            attributedText: NSAttributedString(string: "שלום עולם 123"),
            on: page
        ))

        let updated = "שלום עולם 456"
        let run = PDFStyledTextRun(
            text: updated,
            x: origRect.minX,
            baselineY: origRect.minY + 3,
            fontSize: 18,
            isBold: false,
            isItalic: false,
            color: .black,
            fontName: "Helvetica"
        )
        let outcome = store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: updated),
            runs: [run],
            newRect: origRect,
            undoManager: nil
        )
        XCTAssertEqual(outcome, .committed)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let content = reopened.page(at: 0)?.string ?? ""
        XCTAssertTrue(content.contains("שלום"), "Expected logical Hebrew 'שלום' in '\(content)'")
        XCTAssertTrue(content.contains("456"), "Expected numerals '456' in '\(content)'")
    }

    // 5. 16-bit big-endian grayscale image extraction preserves smooth monotonic gradient
    func test16BitBigEndianImageExtractionPreservesSmoothGradient() throws {
        let data = RealWorldFixtureBuilder.scannedOCRAnd16BitAndDiagonalClipPDFData()
        let url = folder.appendingPathComponent("gray16.pdf")
        try data.write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let pageRef = try XCTUnwrap(page.pageRef)
        let nsImg = try XCTUnwrap(PDFImageScanner.extractNativeImage(from: pageRef, imageName: "Im16"))
        let cg = try XCTUnwrap(nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cg.width, 40)
        XCTAssertEqual(cg.height, 40)

        // Normalize into 8-bit grayscale buffer so CoreGraphics converts 16-bit big-endian -> 0..255 cleanly.
        var gray = [UInt8](repeating: 0, count: 40 * 40)
        let ctx = try XCTUnwrap(CGContext(
            data: &gray,
            width: 40,
            height: 40,
            bitsPerComponent: 8,
            bytesPerRow: 40,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 40, height: 40))

        // Top-left (row 0, col 0) is darkest, bottom-right is brightest (monotonic without MSB/LSB swap noise).
        let topLeft = Int(gray[0])
        let mid = Int(gray[20 * 40 + 20])
        let bottomRight = Int(gray[39 * 40 + 39])
        XCTAssertLessThan(topLeft, 30, "Top-left pixel should be dark: got \(topLeft)")
        XCTAssertGreaterThan(bottomRight, 220, "Bottom-right pixel should be bright: got \(bottomRight)")
        XCTAssertTrue(topLeft < mid && mid < bottomRight, "Expected smooth monotonic gradient: \(topLeft) < \(mid) < \(bottomRight)")
    }

    // 6. Rotated (/Rotate 90) slide authentic crop & upscaler preserve display aspect ratio
    func testRotatedSlideAuthenticCropAndUpscalerAspectRatio() throws {
        let url = folder.appendingPathComponent("rotated.pdf")
        try RealWorldFixtureBuilder.rotatedSlideWithFormXObjectPDFData().write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        XCTAssertEqual(page.rotation, 90)

        let pageRef = try XCTUnwrap(page.pageRef)
        let scanned = PDFImageScanner().scan(pageRef: pageRef)
        let img = try XCTUnwrap(scanned.first(where: { $0.name == "Im1" }))

        let expectedDisplay = img.rect.applying(page.transform(for: .mediaBox)).standardized
        let upscaled = try XCTUnwrap(PDFImageUpscaler.upscale(region: img.rect, on: page, scale: 2.0))
        let expectedRatio = expectedDisplay.width / max(1.0, expectedDisplay.height)
        let actualRatio = upscaled.image.size.width / max(1.0, upscaled.image.size.height)
        XCTAssertEqual(actualRatio, expectedRatio, accuracy: 0.08, "Upscaled /Rotate 90 figure must preserve display aspect ratio")
    }

    // 7. Searchable OCR preserves document metadata and clickable internal links
    func testSearchableOCRPreservesMetadataAndInternalLinks() async throws {
        let srcURL = folder.appendingPathComponent("linked_meta.pdf")
        let outURL = folder.appendingPathComponent("linked_meta_ocr.pdf")
        let data = PDFFixture.linkedDocumentData(
            info: "<< /Title (Cardio Notes) /Author (Dr. Test) >>",
            headings: ["Intro", "Methods"]
        )
        try data.write(to: srcURL)

        let recognizer: OCRRecognizer = { _ in
            [OCRRecognizedLine(text: "Recognized Header", box: CGRect(x: 0.1, y: 0.85, width: 0.4, height: 0.05))]
        }
        try await PDFOCROrchestrator.shared.makeSearchablePDF(
            sourceURL: srcURL,
            outputURL: outURL,
            scale: 1.0,
            recognizer: recognizer,
            onProgress: { _ in }
        )

        let outDoc = try XCTUnwrap(PDFDocument(url: outURL))
        XCTAssertEqual(outDoc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String, "Cardio Notes")
        XCTAssertEqual(outDoc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String, "Dr. Test")
        XCTAssertGreaterThan(outDoc.outlineRoot?.numberOfChildren ?? 0, 0)
        XCTAssertEqual(PDFFixture.linkTargets(in: outDoc), [2, 1], "Searchable OCR PDF must preserve clickable internal links")
        let links = try XCTUnwrap(outDoc.page(at: 0)).annotations.filter { $0.type == "Link" }
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy { ($0.userName ?? "").isEmpty })
    }
}
