import PDFKit
import XCTest
@testable import ExtractInteract

/// Highlights, notes, undo, and the annotation list shown in the Notes sidebar.
@MainActor
final class PDFAnnotationEngineTests: XCTestCase {

    private let sentence = "Mitral stenosis causes left atrial enlargement"

    private func makeDocument() -> PDFDocument {
        PDFFixture.makeDocument(pages: [
            .init(text: [.init(sentence, at: CGPoint(x: 60, y: 300))]),
        ])
    }

    private func selection(of phrase: String, in document: PDFDocument) throws -> PDFSelection {
        try XCTUnwrap(document.findString(phrase, withOptions: [.caseInsensitive]).first)
    }

    // MARK: - Creating markup

    func testNewMarkupOmitsPersonalAuthorAndRetainsImportedCreditAfterSaving() throws {
        let doc = makeDocument()
        let page = try XCTUnwrap(doc.page(at: 0))
        let engine = PDFAnnotationEngine.shared
        let imported = PDFAnnotation(bounds: CGRect(x: 20, y: 50, width: 36, height: 24),
                                     forType: .square, withProperties: nil)
        imported.userName = "Sample reviewer"
        page.addAnnotation(imported)
        let highlight = try XCTUnwrap(engine.addHighlight(to: page, pageIndex: 0,
                                                        selection: try selection(of: "left atrial", in: doc)))
        let note = engine.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 80, y: 200), text: "Check")
        let text = engine.addFreeTextBox(to: page, pageIndex: 0, at: CGPoint(x: 250, y: 120), text: "Caption")
        for mark in [highlight, note, text] {
            XCTAssertTrue((mark.userName ?? "").isEmpty)
        }

        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("Credits.pdf")
        try PDFDocumentSaver.write(doc, to: output)
        let reopened = try XCTUnwrap(PDFDocument(url: output))
        let marks = try XCTUnwrap(reopened.page(at: 0)).annotations
        for kind in ["Highlight", "Text", "FreeText"] {
            let mark = try XCTUnwrap(marks.first { $0.type == kind })
            XCTAssertTrue((mark.userName ?? "").isEmpty, kind)
        }
        XCTAssertEqual(marks.first { $0.type == "Square" }?.userName, "Sample reviewer")
    }

    func testHighlightIsAStandardHighlightAnnotationWithoutNoteContents() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let selected = try selection(of: "left atrial", in: document)

        let annotation = try XCTUnwrap(PDFAnnotationEngine.shared.addHighlight(
            to: page, pageIndex: 0, selection: selected, color: .green, style: .highlight
        ))

        XCTAssertEqual(annotation.type, "Highlight")
        XCTAssertTrue((annotation.contents ?? "").isEmpty, "a plain highlight must not carry note text")
        XCTAssertEqual(annotation.quadrilateralPoints?.count, 4, "one quad for a single-line selection")
        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertEqual(StudentHighlightColor.closest(to: annotation.color), .green)
    }

    func testUnderlineAndStrikethroughUseTheirOwnAnnotationTypes() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let selected = try selection(of: "stenosis", in: document)

        let underline = PDFAnnotationEngine.shared.addHighlight(to: page, pageIndex: 0, selection: selected, style: .underline)
        let strike = PDFAnnotationEngine.shared.addHighlight(to: page, pageIndex: 0, selection: selected, style: .strikeOut)

        XCTAssertEqual(underline?.type, "Underline")
        XCTAssertEqual(strike?.type, "StrikeOut")
    }

    // MARK: - Listing

    func testListingReportsAHighlightWithItsQuotedText() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addHighlight(
            to: page, pageIndex: 0, selection: try selection(of: "left atrial", in: document), color: .blue
        )

        let records = PDFAnnotationEngine.shared.extractAllAnnotations(from: document)

        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.style, .highlight)
        XCTAssertEqual(record.color, .blue)
        XCTAssertEqual(record.pageIndex, 0)
        XCTAssertTrue(record.selectedText.contains("atrial"), "got: \(record.selectedText)")
        XCTAssertTrue(record.noteText.isEmpty)
    }

    func testListingReportsAStickyNoteWithItsText() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addStickyNote(
            to: page, pageIndex: 0, at: CGPoint(x: 400, y: 200), color: .pink, text: "Ask about this"
        )

        let records = PDFAnnotationEngine.shared.extractAllAnnotations(from: document)

        XCTAssertEqual(records.map(\.style), [.note])
        XCTAssertEqual(records.first?.noteText, "Ask about this")
        XCTAssertEqual(records.first?.color, .pink)
    }

    func testListingIsOrderedByPageThenTopToBottom() throws {
        let document = PDFFixture.makeDocument(pages: [
            .init(text: [.init("page one", at: CGPoint(x: 60, y: 300))]),
            .init(text: [.init("page two", at: CGPoint(x: 60, y: 300))]),
        ])
        let first = try XCTUnwrap(document.page(at: 0))
        let second = try XCTUnwrap(document.page(at: 1))
        PDFAnnotationEngine.shared.addStickyNote(to: second, pageIndex: 1, at: CGPoint(x: 100, y: 300), text: "C")
        PDFAnnotationEngine.shared.addStickyNote(to: first, pageIndex: 0, at: CGPoint(x: 100, y: 100), text: "B")
        PDFAnnotationEngine.shared.addStickyNote(to: first, pageIndex: 0, at: CGPoint(x: 100, y: 350), text: "A")

        let records = PDFAnnotationEngine.shared.extractAllAnnotations(from: document)

        XCTAssertEqual(records.map(\.noteText), ["A", "B", "C"])
    }

    func testListingDoesNotReplaceATextBoxMadeElsewhere() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let textBox = PDFAnnotation(
            bounds: CGRect(x: 100, y: 100, width: 160, height: 24), forType: .freeText, withProperties: nil
        )
        textBox.contents = "Made in Preview"
        textBox.modificationDate = Date()
        page.addAnnotation(textBox)

        _ = PDFAnnotationEngine.shared.extractAllAnnotations(from: document)

        XCTAssertTrue(page.annotations.first === textBox, "the original annotation object should still be on the page")
    }

    // MARK: - Removing, undo, persistence

    func testRemovingAnAnnotationTakesItOffThePageAndOutOfTheList() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let note = PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 200, y: 200), text: "temp")

        PDFAnnotationEngine.shared.removeAnnotation(note, from: page)

        XCTAssertTrue(page.annotations.isEmpty)
        XCTAssertTrue(PDFAnnotationEngine.shared.extractAllAnnotations(from: document).isEmpty)
    }

    func testUndoRemovesAHighlightAndRedoRestoresIt() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        PDFAnnotationEngine.shared.addHighlight(
            to: page, pageIndex: 0, selection: try selection(of: "stenosis", in: document), undoManager: undoManager
        )
        undoManager.endUndoGrouping()
        XCTAssertEqual(page.annotations.count, 1)

        undoManager.undo()
        XCTAssertTrue(page.annotations.isEmpty, "undo should remove the highlight")

        undoManager.redo()
        XCTAssertEqual(page.annotations.count, 1, "redo should put the highlight back")
    }

    func testAHighlightSurvivesSavingAndReopening() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addHighlight(
            to: page, pageIndex: 0, selection: try selection(of: "left atrial", in: document), color: .green
        )

        let data = try XCTUnwrap(document.dataRepresentation())
        let reopened = try XCTUnwrap(PDFDocument(data: data))
        let records = PDFAnnotationEngine.shared.extractAllAnnotations(from: reopened)

        XCTAssertEqual(records.map(\.style), [.highlight])
        XCTAssertEqual(records.first?.color, .green)
    }

    // MARK: - Colours

    func testEveryHighlightColourIsRecognisedFromItsOwnSwatch() {
        for color in StudentHighlightColor.allCases {
            XCTAssertEqual(StudentHighlightColor.closest(to: color.solidNSColor), color, "\(color.rawValue)")
        }
    }

    func testAMissingColourFallsBackToYellow() {
        XCTAssertEqual(StudentHighlightColor.closest(to: nil), .yellow)
    }

    // MARK: - Explicit Wrap Width & Native Figure Editing

    func testFreeTextBoxWithExplicitWidthWrapsAndResizesVertically() throws {
        let document = makeDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let ann = try XCTUnwrap(PDFAnnotationEngine.shared.addFreeTextBox(
            to: page, pageIndex: 0, at: CGPoint(x: 200, y: 200), text: "Short"
        ) as? NativeFreeTextAnnotation)

        ann.explicitWidth = 110.0
        PDFAnnotationEngine.shared.updateAnnotationContents(
            ann,
            text: "A much longer sentence that must wrap cleanly across multiple lines inside the fixed column width.",
            autoResize: true
        )

        XCTAssertEqual(ann.bounds.width, 110.0, accuracy: 0.5)
        XCTAssertGreaterThan(ann.bounds.height, 45.0, "wrapping text inside fixed 110pt width must expand height vertically")
    }

    func testMoveFigureInImageLayerSupportsUndoAndNeverPollutesNotesAnnotations() throws {
        let imgRect = CGRect(x: 120, y: 120, width: 160, height: 120)
        let document = PDFFixture.makeInteractiveDocument(pages: [
            .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: imgRect)])
        ])
        let page = try XCTUnwrap(document.page(at: 0))
        let hotspot = Hotspot(
            pageIndex: 0,
            x: imgRect.minX / 720.0,
            y: (405.0 - imgRect.maxY) / 405.0,
            width: imgRect.width / 720.0,
            height: imgRect.height / 405.0,
            kind: .image
        )
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let store = PDFImageLayerStore.configureDocument(document)

        let item = try XCTUnwrap(store.ensureItem(for: hotspot, on: page, extractedImage: extracted))
        XCTAssertTrue(page.annotations.isEmpty, "True Image Layer must never add annotations to PDFPage.annotations")
        XCTAssertTrue(PDFAnnotationEngine.shared.extractAllAnnotations(from: document).isEmpty)

        let movedBounds = CGRect(x: 320, y: 150, width: 200, height: 150)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedBounds, undoManager: undoManager)
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect, movedBounds)
        XCTAssertTrue(page.annotations.isEmpty, "Moving a figure must keep Notes count at 0")
        XCTAssertTrue(PDFAnnotationEngine.shared.extractAllAnnotations(from: document).isEmpty)

        undoManager.undo()
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect.origin.x ?? -1, imgRect.origin.x, accuracy: 1.0)

        undoManager.redo()
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect, movedBounds)
    }

    private func makeSolidCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    func testSampleBackgroundColorAroundSolidBlackImageReturnsExteriorWhiteSlideBackground() throws {
        let blackImage = makeSolidCGImage(width: 160, height: 120, r: 0, g: 0, b: 0)
        let imgRect = CGRect(x: 100, y: 120, width: 160, height: 120)
        let document = PDFFixture.makeDocument(pages: [.init(images: [.init(image: blackImage, rect: imgRect)])])
        let page = try XCTUnwrap(document.page(at: 0))

        let sampled = PDFAnnotationEngine.sampleBackgroundColor(on: page, around: imgRect)
        let srgb = try XCTUnwrap(sampled.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(srgb.redComponent, 0.95)
        XCTAssertGreaterThan(srgb.greenComponent, 0.95)
        XCTAssertGreaterThan(srgb.blueComponent, 0.95)
    }

    func testSavingWithPDFDocumentSaverBakesFigureEditsIntoContentStreamWithoutLeftoverAnnotations() throws {
        let redImage = makeSolidCGImage(width: 160, height: 120, r: 220, g: 20, b: 20)
        let origRect = CGRect(x: 100, y: 120, width: 160, height: 120)
        let document = PDFFixture.makeInteractiveDocument(pages: [.init(images: [.init(image: redImage, rect: origRect)])])
        let page = try XCTUnwrap(document.page(at: 0))

        // Attach an outline pointing at page 0 so we verify destination remapping survives page saving
        let rootOutline = PDFOutline()
        let childOutline = PDFOutline()
        childOutline.label = "Slide 1"
        childOutline.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: 405))
        rootOutline.insertChild(childOutline, at: 0)
        document.outlineRoot = rootOutline
        PDFOutlineEngine.ensureOutlineIsWritten(for: document)

        let hotspot = Hotspot(
            pageIndex: 0,
            x: origRect.minX / PDFFixture.slideSize.width,
            y: 1.0 - (origRect.maxY / PDFFixture.slideSize.height),
            width: origRect.width / PDFFixture.slideSize.width,
            height: origRect.height / PDFFixture.slideSize.height,
            kind: .image
        )
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let store = PDFImageLayerStore.configureDocument(document)
        let item = try XCTUnwrap(store.ensureItem(for: hotspot, on: page, extractedImage: extracted))
        let movedRect = CGRect(x: 420, y: 120, width: 160, height: 120)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractBakeTest-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: outURL) }

        try PDFDocumentSaver.write(document, to: outURL)

        XCTAssertTrue(page.annotations.isEmpty)

        // Saved PDF must have zero leftover Square/Stamp annotations and preserved outline page reference
        let savedDoc = try XCTUnwrap(PDFDocument(url: outURL))
        let savedPage = try XCTUnwrap(savedDoc.page(at: 0))
        let leftoverFigureAnnots = savedPage.annotations.filter {
            $0.type == "Square" || $0.type == "Stamp" || $0.userName?.contains("ExtractInteract") == true
        }
        XCTAssertTrue(leftoverFigureAnnots.isEmpty, "Saved PDF should move figures cleanly with zero annotations")
        XCTAssertTrue(savedDoc.outlineRoot?.child(at: 0)?.destination?.page === savedPage, "Outline destination should remap to saved page")

        // Pixel verification into deterministic RGBA buffer: original spot is empty slide background, moved spot shows red figure
        let w = Int(PDFFixture.slideSize.width)
        let h = Int(PDFFixture.slideSize.height)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        savedPage.draw(with: .mediaBox, to: ctx)

        func samplePixel(pdfX: Int, pdfY: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let offset = (pdfY * w + pdfX) * 4
            return (rgba[offset], rgba[offset + 1], rgba[offset + 2])
        }

        let origCenter = samplePixel(pdfX: 180, pdfY: 180)
        XCTAssertGreaterThan(origCenter.r, 235)
        XCTAssertGreaterThan(origCenter.g, 235)
        XCTAssertGreaterThan(origCenter.b, 235)

        let movedCenter = samplePixel(pdfX: 500, pdfY: 180)
        XCTAssertGreaterThan(movedCenter.r, 190)
        XCTAssertLessThan(movedCenter.g, 60)
        XCTAssertLessThan(movedCenter.b, 60)

        // Content stream verification: true XObject move leaves ONLY 1 image at the new location (zero hidden original!)
        let scanned = PDFImageScanner().scan(pageRef: savedPage.pageRef!)
        XCTAssertEqual(scanned.count, 1, "Moved XObject should move directly in content stream without leaving a covered duplicate")
        XCTAssertEqual(scanned[0].rect.minX, movedRect.minX, accuracy: 1.0)
        XCTAssertEqual(scanned[0].rect.minY, movedRect.minY, accuracy: 1.0)
    }

    func testIncrementalFigureMoveAndUndoResaveRoundTripsWithoutFullRewrite() throws {
        let img = makeSolidCGImage(width: 140, height: 100, r: 30, g: 180, b: 90)
        let origRect = CGRect(x: 90, y: 120, width: 140, height: 100)
        let movedRect = CGRect(x: 420, y: 150, width: 140, height: 100)
        let doc = PDFFixture.makeDocument(pages: [.init(images: [.init(image: img, rect: origRect)])])

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractIncrRoundTrip-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: outURL) }
        try PDFDocumentSaver.write(doc, to: outURL)

        let reopenedDoc = try XCTUnwrap(PDFDocument(url: outURL))
        let store = PDFImageLayerStore.configureDocument(reopenedDoc, sourceURL: outURL)
        let page = try XCTUnwrap(reopenedDoc.page(at: 0))
        let scannedImg = try XCTUnwrap(PDFImageScanner().scan(pageRef: try XCTUnwrap(page.pageRef)).first)
        let spot = Hotspot(
            pageIndex: 0,
            x: scannedImg.rect.minX / PDFFixture.slideSize.width,
            y: 1.0 - (scannedImg.rect.maxY / PDFFixture.slideSize.height),
            width: scannedImg.rect.width / PDFFixture.slideSize.width,
            height: scannedImg.rect.height / PDFFixture.slideSize.height,
            kind: .image,
            imageName: scannedImg.name,
            drawIndex: scannedImg.drawIndex,
            formPath: scannedImg.formPath
        )
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page, extractedImage: extracted))
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: undoManager)

        // Save #1 using figure-only incremental fast path (clone + stream update)
        try PDFDocumentSaver.write(reopenedDoc, to: outURL, hasPendingNonFigureEdits: false)
        XCTAssertTrue(
            PDFContentStreamEditor.hasBaseline(for: reopenedDoc, pageIndex: 0),
            "Save #1 should apply incrementally and cache page 0 baseline"
        )
        let afterMove = try XCTUnwrap(PDFDocument(url: outURL))
        let scannedAfterMove = PDFImageScanner().scan(pageRef: afterMove.page(at: 0)!.pageRef!)
        XCTAssertEqual(scannedAfterMove.count, 1)
        XCTAssertEqual(scannedAfterMove[0].rect.minX, movedRect.minX, accuracy: 1.0)
        XCTAssertEqual(scannedAfterMove[0].rect.minY, movedRect.minY, accuracy: 1.0)

        // Undo move back to original and save #2 incrementally
        undoManager.undo()
        XCTAssertTrue(page.annotations.isEmpty)
        try PDFDocumentSaver.write(reopenedDoc, to: outURL, hasPendingNonFigureEdits: false)
        let afterUndo = try XCTUnwrap(PDFDocument(url: outURL))
        let scannedAfterUndo = PDFImageScanner().scan(pageRef: afterUndo.page(at: 0)!.pageRef!)
        XCTAssertEqual(scannedAfterUndo.count, 1)
        XCTAssertEqual(scannedAfterUndo[0].rect.minX, origRect.minX, accuracy: 1.0)
        XCTAssertEqual(scannedAfterUndo[0].rect.minY, origRect.minY, accuracy: 1.0)
    }

    func testEditedFigureTrackingOnlyInspectsEditedPagesAndBakesInBackground() async throws {
        let img = makeSolidCGImage(width: 120, height: 90, r: 20, g: 140, b: 220)
        let rect = CGRect(x: 80, y: 120, width: 120, height: 90)
        var pages = Array(repeating: PDFFixture.Page(), count: 25)
        pages[3] = .init(images: [.init(image: img, rect: rect)])
        let doc = PDFFixture.makeInteractiveDocument(pages: pages)
        let editedPage = try XCTUnwrap(doc.page(at: 3))

        let hotspot = Hotspot(
            pageIndex: 3,
            x: rect.minX / PDFFixture.slideSize.width,
            y: 1.0 - (rect.maxY / PDFFixture.slideSize.height),
            width: rect.width / PDFFixture.slideSize.width,
            height: rect.height / PDFFixture.slideSize.height,
            kind: .image
        )
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: editedPage))
        let store = PDFImageLayerStore.configureDocument(doc)
        let item = try XCTUnwrap(store.ensureItem(for: hotspot, on: editedPage, extractedImage: extracted))
        store.commitMoveOrResize(
            itemID: item.id,
            onPage: 3,
            from: item.rect,
            to: CGRect(x: 420, y: 120, width: 120, height: 90),
            undoManager: nil
        )

        XCTAssertEqual(store.editedPageIndices, [3])
        let plan = store.captureSavePlan()
        XCTAssertEqual(Array(plan.keys), [3])

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractBgBake-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let prepared = try PDFDocumentSaver.prepareWrite(doc, to: outURL)
        let outcome = try await PDFDocumentSaver.completeWriteInBackground(prepared)
        if case .written = outcome {} else {
            XCTFail("Expected background write outcome")
        }

        let reopened = try XCTUnwrap(PDFDocument(url: outURL))
        let savedPage = try XCTUnwrap(reopened.page(at: 3))
        XCTAssertTrue(savedPage.annotations.isEmpty)
        let rescanned = PDFImageScanner().scan(pageRef: savedPage.pageRef!)
        XCTAssertEqual(rescanned.count, 1)
        XCTAssertEqual(rescanned[0].rect.minX, 420, accuracy: 1.0)
    }

    func testInPlaceTextEditMatchesSlideStylePreservesBackgroundAndUndoesCleanly() throws {
        let doc = PDFFixture.makeDocument(pages: [
            .init(text: [.init("Original slide heading", at: CGPoint(x: 80, y: 280), fontSize: 18)])
        ])
        let page = try XCTUnwrap(doc.page(at: 0))
        let blocks = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
        let block = try XCTUnwrap(blocks.first)
        let pdfRect = block.pdfRect(in: page.bounds(for: .mediaBox))

        let um = UndoManager()
        let inPlace = PDFAnnotationEngine.shared.createInPlaceTextEdit(
            on: page,
            pageIndex: 0,
            originalRect: pdfRect,
            text: "Original slide heading edited",
            undoManager: um
        )

        XCTAssertTrue(inPlace.hasBackgroundFill)
        XCTAssertEqual(inPlace.userName, "ExtractInteract_InPlaceTextEdit")
        XCTAssertEqual(inPlace.border?.lineWidth ?? -1, 0.0, accuracy: 0.01)
        XCTAssertEqual(inPlace.font?.pointSize ?? 0, 18.0, accuracy: 2.0)

        let originalBg = inPlace.customBackgroundColor
        // Updating bold/size with hasBackground: true must NOT replace the sampled slide background with yellow highlight!
        PDFAnnotationEngine.shared.updateFreeTextFormatting(
            inPlace,
            fontSize: 20.0,
            isBold: true,
            hasBackground: true,
            backgroundColor: NSColor.systemYellow.withAlphaComponent(0.25)
        )
        XCTAssertEqual(inPlace.customBackgroundColor, originalBg)
        XCTAssertEqual(inPlace.border?.lineWidth ?? -1, 0.0, accuracy: 0.01)

        // Undo reverts cleanly to the untouched original PDF page
        um.undo()
        XCTAssertTrue(page.annotations.isEmpty)
    }

    func testNormalizeTextBoxesProtectsActivelyEditedEmptyBox() throws {
        let doc = PDFFixture.makeDocument(pages: [.init(text: [.init("Slide", at: CGPoint(x: 60, y: 300))])])
        let page = try XCTUnwrap(doc.page(at: 0))
        let activeBox = PDFAnnotationEngine.shared.addFreeTextBox(
            to: page, pageIndex: 0, at: CGPoint(x: 200, y: 200), text: "", allowEmpty: true
        )
        activeBox.modificationDate = Date().addingTimeInterval(-30) // older than 3s threshold
        let abandonedBox = PDFAnnotationEngine.shared.addFreeTextBox(
            to: page, pageIndex: 0, at: CGPoint(x: 400, y: 200), text: "", allowEmpty: true
        )
        abandonedBox.modificationDate = Date().addingTimeInterval(-30)

        PDFAnnotationEngine.shared.normalizeTextBoxes(on: page, excluding: activeBox)

        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertTrue(page.annotations.first === activeBox, "Active empty text box must never be pruned while user is editing it")
    }
}
