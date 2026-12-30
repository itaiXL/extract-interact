import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// In-memory geometry probes complement the app-window pixel checks. A current page alone
/// cannot tell us if the paper actually intersects the viewport.
@MainActor
final class RegressionPaintTests: XCTestCase {
    private func makeDocument(_ sizes: [CGSize]) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        var initialBox = CGRect(origin: .zero, size: try XCTUnwrap(sizes.first))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &initialBox, nil))
        for size in sizes {
            var box = CGRect(origin: .zero, size: size)
            let value = NSData(bytes: &box, length: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox as String: value] as CFDictionary)
            context.setFillColor(gray: 0.35, alpha: 1)
            context.fill(box.insetBy(dx: 16, dy: 16))
            context.endPDFPage()
        }
        context.closePDF()
        let document = try XCTUnwrap(PDFDocument(data: data as Data))
        PDFImageLayerStore.configureDocument(document)
        return document
    }

    private func makeView(_ document: PDFDocument, mode: PDFDisplayMode, size: CGSize) -> CustomPDFView {
        let view = CustomPDFView(frame: CGRect(origin: .zero, size: size))
        view.displayMode = mode
        view.displayBox = .mediaBox
        view.autoScales = false
        view.displaysPageBreaks = true
        view.document = document
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testSmartFitAndFitWidthUseDisplayedWidthAfterQuarterTurns() throws {
        let size = CGSize(width: 810, height: 532)
        for rotation in [90, 270] {
            let document = try makeDocument([PDFFixture.slideSize])
            let page = try XCTUnwrap(document.page(at: 0))
            page.rotation = rotation
            let view = makeView(document, mode: .singlePage, size: size)
            let width = PDFFixture.slideSize.height
            let singleWidth = size.width - 24
            XCTAssertEqual(view.smartScaleFactor(for: page) * width, singleWidth, accuracy: 1,
                           "A slide turned into a portrait page should use the reading width")
            view.fitToWidth(for: page)
            XCTAssertEqual(view.scaleFactor * width, singleWidth, accuracy: 1)
            view.setDisplayModeAnchored(.singlePageContinuous, smartFit: true)
            XCTAssertEqual(view.smartScaleFactor(for: page) * width, size.width - 48, accuracy: 1)
        }
    }

    func testSmartFitWaitsForUsableHeightBeforeConsumingInitialLayout() throws {
        let document = try makeDocument([PDFFixture.slideSize])
        let page = try XCTUnwrap(document.page(at: 0))
        let view = makeView(document, mode: .singlePage, size: CGSize(width: 1160, height: 24))
        view.setFrameSize(CGSize(width: 1160, height: 730))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.scaleFactor, view.smartScaleFactor(for: page), accuracy: 0.021,
                       "A temporary shallow layout must not consume the first usable fit")
    }

    func testSmartFitJumpsKeepNarrowPaperInViewBesidePanorama() throws {
        let slide = PDFFixture.slideSize
        let panorama = CGSize(width: 5400, height: 500)
        let handout = CGSize(width: 459, height: 650)
        let document = try makeDocument([slide, panorama, handout, slide, handout, slide])
        let view = makeView(document, mode: .singlePageContinuous, size: CGSize(width: 860, height: 520))
        for index in [0, 1, 2, 4, 0, 3] {
            let page = try XCTUnwrap(document.page(at: index))
            view.go(to: page)
            view.applySmartScale(for: page)
            view.layoutSubtreeIfNeeded()
            let frame = view.convert(page.bounds(for: view.displayBox), from: page).standardized
            let intersection = frame.intersection(view.bounds)
            let clip = view.findScrollView()?.contentView
            let detail = "p=\(index + 1) scale=\(view.scaleFactor) paper=\(frame) visible=\(intersection) clip=\(String(describing: clip?.bounds)) document=\(String(describing: clip?.documentRect))"
            print("REGRESSION_GEOMETRY \(detail)")
            XCTAssertFalse(intersection.isEmpty, detail)
            XCTAssertGreaterThan(intersection.width, min(frame.width, view.bounds.width) * 0.8, detail)
        }
    }

    func testPurgingClosedDocumentsPreservesLiveRevertAndTileCoverage() throws {
        let document = try makeDocument([PDFFixture.slideSize])
        let page = try XCTUnwrap(document.page(at: 0))
        let registry = PDFImageLayerLivePageRegistry.shared
        defer { registry.clearPages(belongingTo: document) }
        // Reverting the last live edit removes the override but still advances the token.
        registry.clearLivePage(for: page)
        let token = registry.currentRenderToken(for: page)
        XCTAssertGreaterThan(token, 0)
        let rect = page.bounds(for: .mediaBox)
        registry.markRendered(token: token, pageRect: rect, for: page)
        XCTAssertTrue(registry.hasRenderedRegion(covering: rect, atLeastToken: token, for: page))
        // Every other document's layer store invokes this when it goes away.
        registry.purgeDeallocatedPages()
        XCTAssertEqual(registry.currentRenderToken(for: page), token)
        XCTAssertEqual(registry.lastRenderedToken(for: page), token)
        XCTAssertTrue(registry.hasRenderedRegion(covering: rect, atLeastToken: token, for: page))
    }
}

extension RegressionPaintTests {
    func testReplacingWithLargeDocumentClearsOldNotesAndPopover() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("First.pdf")
        let second = folder.appendingPathComponent("Second.pdf")
        let short = try makeDocument([PDFFixture.slideSize, PDFFixture.slideSize])
        let page = try XCTUnwrap(short.page(at: 1))
        let note = PDFAnnotation(bounds: CGRect(x: 90, y: 80, width: 24, height: 24), forType: .text, withProperties: nil)
        note.contents = "Only the first PDF"
        page.addAnnotation(note)
        try XCTUnwrap(short.dataRepresentation()).write(to: first)
        try PDFFixture.makeData(pages: Array(repeating: .init(), count: 65)).write(to: second)
        let viewer = NativePDFDocumentViewer(fileURL: first)
        defer {
            viewer.docState.initialAnnotationScanTask?.cancel()
            viewer.docState.handoutDetectionTask?.cancel()
            viewer.docState.searchPrewarmTask?.cancel()
            viewer.tools.imagePreScanTask?.cancel()
        }
        viewer.loadDocument()
        let record = try XCTUnwrap(viewer.sidebar.documentAnnotations.first)
        XCTAssertEqual(record.noteText, note.contents)
        viewer.tools.activePopoverRecord = record
        // The large-file path only visits the opening page and pages with /Annots.
        // The second document contains no annotations on any page.
        viewer.loadDocument(for: second)
        XCTAssertEqual(viewer.docState.totalPages, 65)
        XCTAssertTrue(viewer.sidebar.documentAnnotations.isEmpty)
        XCTAssertNil(viewer.tools.activePopoverRecord)
        await viewer.docState.initialAnnotationScanTask?.value
        XCTAssertTrue(viewer.sidebar.notesByPage.isEmpty)
        XCTAssertTrue(viewer.sidebar.documentAnnotations.isEmpty)
    }

    func testPreparingFreeTextRetainsAuthorshipAndVisibilityFlags() throws {
        let document = try makeDocument([PDFFixture.slideSize])
        let page = try XCTUnwrap(document.page(at: 0))
        let box = PDFAnnotation(bounds: CGRect(x: 22, y: 66, width: 180, height: 38), forType: .freeText, withProperties: nil)
        box.contents = "Hidden label"
        box.userName = "Synthetic author"
        box.shouldDisplay = false
        box.shouldPrint = false
        page.addAnnotation(box)
        PDFAnnotationEngine.shared.normalizeTextBoxes(on: page)
        let prepared = try XCTUnwrap(page.annotations.first)
        XCTAssertEqual(prepared.userName, box.userName)
        XCTAssertFalse(prepared.shouldDisplay)
        XCTAssertFalse(prepared.shouldPrint)
    }
}

extension RegressionPaintTests {
    func testBackgroundRejectsStretchedPortraitAndAllowsRounding() {
        let slide = CGSize(width: 720, height: 405)
        XCTAssertTrue(CustomPDFView.backgroundMismatch(image: .init(width: 489, height: 652), page: slide))
        XCTAssertFalse(CustomPDFView.backgroundMismatch(image: .init(width: 513, height: 288), page: slide))
        XCTAssertFalse(CustomPDFView.backgroundMismatch(image: .zero, page: slide))
        XCTAssertFalse(CustomPDFView.backgroundMismatch(image: slide, page: .init(width: CGFloat.nan, height: 10)))
    }

    func testLayerNameRequiresEntirePageNumber() {
        XCTAssertTrue(CustomPDFView.layerName("page index 11", matchesPageIndex: 11))
        XCTAssertTrue(CustomPDFView.layerName("layer (page index 1)", matchesPageIndex: 1))
        XCTAssertFalse(CustomPDFView.layerName("layer (page index 111)", matchesPageIndex: 1))
        XCTAssertFalse(CustomPDFView.layerName("page index 10", matchesPageIndex: 1))
        XCTAssertFalse(CustomPDFView.layerName("page index invalid", matchesPageIndex: 0))
    }

    func testMalformedMarkupSkipsTrailingPoints() {
        for count in 0...31 {
            let indices = Array(PDFOverlayView.completeQuadOffsets(pointCount: count))
            XCTAssertEqual(indices.count, count / 4)
            XCTAssertTrue(indices.allSatisfy { $0.isMultiple(of: 4) && $0 + 3 < count })
        }
    }

    func testOutOfRangeAnnotationOriginCanStillBeIdentified() {
        let box = PDFAnnotation(bounds: CGRect(x: 1e24, y: -1e24, width: 1e16, height: 1e16),
                                forType: .text, withProperties: nil)
        let id = StudentAnnotationRecord.canonicalID(for: box, on: 3)
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(id, StudentAnnotationRecord.canonicalID(for: box, on: 3))
    }
}

extension RegressionPaintTests {
    /// Hold on to both old AppKit objects as the window server sometimes does. A
    /// close must still release their document and spare an immediately reopened PDF.
    func testManagedCloseDetachesRetainedCanvasAndSparesImmediateReopen() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        let url = folder.appendingPathComponent("ManagedClose.pdf")
        let bytes = PDFFixture.makeData(pages: (1...72).map {
            .init(text: [.init("Synthetic page \($0)", at: CGPoint(x: 48, y: 120))])
        })
        try bytes.write(to: url)
        let oldMode = DebugAutomationHarness.isAutomationMode
        let previous = NativePDFExtractor.debugPasteboardOverride
        let board = NSPasteboard.withUniqueName()
        NativePDFExtractor.debugPasteboardOverride = board
        DebugAutomationHarness.isAutomationMode = true
        defer {
            PDFDocumentWindowManager.shared.closeViewer(for: url)
            DebugAutomationHarness.isAutomationMode = oldMode
            NativePDFExtractor.debugPasteboardOverride = previous
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
        }

        func canvas(in root: NSView?) -> CustomPDFView? {
            guard let root else { return nil }
            if let view = root as? CustomPDFView { return view }
            for child in root.subviews {
                if let found = canvas(in: child) { return found }
            }
            return nil
        }
        func readyCanvas(_ window: NSWindow) async throws -> CustomPDFView {
            for _ in 0..<200 {
                if let view = canvas(in: window.contentView), view.currentPage != nil { return view }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NSError(domain: "Regression.NoManagedCanvas", code: 1)
        }
        func open() throws -> NSWindow {
            AppDelegate().application(NSApp, open: [url])
            return try XCTUnwrap(NSApp.windows.first { $0.representedURL == url && $0.isVisible })
        }

        let started = CFAbsoluteTimeGetCurrent()
        let oldWindow = try open()
        let oldCanvas = try await readyCanvas(oldWindow)
        weak var oldHost: NSViewController?
        oldHost = oldWindow.contentViewController
        weak var oldCoordinator = oldCanvas.viewerCoordinator
        weak var previousDoc: PDFDocument?
        previousDoc = oldCanvas.document
        XCTAssertEqual(previousDoc?.pageCount, 72)
        await Task.yield()
        let closeTime = CFAbsoluteTimeGetCurrent()
        let undo = try XCTUnwrap(oldWindow.undoManager)
        let target = NSObject()
        undo.registerUndo(withTarget: target) { _ in }
        XCTAssertTrue(undo.canUndo)
        oldWindow.performClose(nil)
        XCTAssertFalse(oldWindow.isVisible)
        let newWindow = try open()
        XCTAssertTrue(oldWindow !== newWindow)
        let newCanvas = try await readyCanvas(newWindow)
        for _ in 0..<80 where oldCanvas.document != nil || previousDoc != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        print("REGRESSION_CLOSE old_host_detached=\(oldWindow.contentViewController == nil) old_document_detached=\(oldCanvas.document == nil) old_document_released=\(previousDoc == nil) replacement_pages=\(newCanvas.document?.pageCount ?? -1)")
        XCTAssertNil(oldWindow.contentViewController)
        XCTAssertNil(oldCanvas.document)
        XCTAssertFalse(undo.canUndo)
        // Keep the original deadline and assertion. If it fails, sample long enough to
        // distinguish a transient owner from retention through the rest of this run.
        XCTAssertNil(previousDoc)
        let missedDeadline = previousDoc != nil
        let firstCheck = Int((CFAbsoluteTimeGetCurrent() - closeTime) * 1000)
        for _ in 0..<80 where previousDoc != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        print("REGRESSION_RELEASE hostAlive=\(oldHost != nil) coordinatorAlive=\(oldCoordinator != nil) initial_ms=\(Int((closeTime-started)*1000)) first_check_ms=\(firstCheck) missed=\(missedDeadline) last_check_ms=\(Int((CFAbsoluteTimeGetCurrent()-closeTime)*1000)) alive=\(previousDoc != nil)")
        XCTAssertEqual(newCanvas.document?.pageCount, 72)
        XCTAssertTrue(newWindow.isVisible)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
}

extension RegressionPaintTests {
    func testLocalizedAnnotationClipAndNestedOutputScopes() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 340, height: 240, bitsPerComponent: 8,
            bytesPerRow: 340, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: 150, height: 48)
        // The page and a mark at its corner can both map the origin to zero.
        XCTAssertFalse(NativeFreeTextAnnotation.shouldSuppressOnScreenLayer(in: ctx, bounds: bounds))
        ctx.clip(to: bounds)
        XCTAssertTrue(NativeFreeTextAnnotation.shouldSuppressOnScreenLayer(in: ctx, bounds: bounds))
        enum Stop: Error { case probe }
        XCTAssertThrowsError(try NativeFreeTextAnnotation.withOffscreenRendering {
            XCTAssertFalse(NativeFreeTextAnnotation.shouldSuppressOnScreenLayer(in: ctx, bounds: bounds))
            NativeFreeTextAnnotation.withOffscreenRendering {
                XCTAssertFalse(NativeFreeTextAnnotation.shouldSuppressOnScreenLayer(in: ctx, bounds: bounds))
            }
            XCTAssertTrue(NativeFreeTextAnnotation.isOffscreenRenderingOnCurrentThread)
            throw Stop.probe
        })
        XCTAssertFalse(NativeFreeTextAnnotation.isOffscreenRenderingOnCurrentThread)
        // A standalone annotation has no overlay. Even a tight bitmap must get ink.
        let label = NativeFreeTextAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
        label.contents = "Corner"
        label.fontColor = .black
        label.font = NSFont.systemFont(ofSize: 20)
        label.color = .clear
        label.border = nil
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(bounds)
        label.draw(with: .mediaBox, in: ctx)
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        let dark = (192..<240).reduce(0) { sum, row in
            sum + (0..<150).filter { bytes[row * 340 + $0] < 128 }.count
        }
        XCTAssertGreaterThan(dark, 70)
    }
}
