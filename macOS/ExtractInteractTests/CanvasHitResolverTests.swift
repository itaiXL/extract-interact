import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class CanvasHitResolverTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        DebugAutomationHarness.isAutomationMode = true
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        DebugAutomationHarness.isAutomationMode = false
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeHost(pdfData: Data, filename: String = "HitTest.pdf") throws -> (
        window: NSWindow,
        pdfView: CustomPDFView,
        overlay: PDFOverlayView,
        document: PDFDocument,
        page: PDFPage,
        store: PDFImageLayerStore
    ) {
        let url = folder.appendingPathComponent(filename)
        try pdfData.write(to: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))

        PDFImageLayerStore.configureDocument(doc).reset()
        let store = PDFImageLayerStore.configureDocument(doc)

        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 900, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let pdfView = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        pdfView.displayMode = .singlePage
        pdfView.displayBox = .mediaBox
        pdfView.autoScales = false
        pdfView.document = doc
        pdfView.go(to: page)
        pdfView.scaleFactor = 1.0

        window.contentView = pdfView
        window.orderBack(nil)
        pdfView.layoutSubtreeIfNeeded()
        pdfView.applySmartScale(for: page)
        pdfView.layoutSubtreeIfNeeded()

        let overlay = try XCTUnwrap(pdfView.overlayView)
        overlay.frame = pdfView.bounds
        overlay.layoutSubtreeIfNeeded()

        return (window, pdfView, overlay, doc, page, store)
    }

    private func overlayPoint(forPagePoint pagePt: CGPoint, page: PDFPage, pdfView: CustomPDFView, overlay: PDFOverlayView) -> NSPoint {
        let ptInPDF = pdfView.convert(pagePt, from: page)
        return overlay.convert(ptInPDF, from: pdfView)
    }

    func testOverlappingFullPageAndInnerFigureSelectsInnerFigureBeforeAndAfterTracking() throws {
        let host = try makeHost(pdfData: RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData())
        defer {
            host.store.reset()
            host.window.close()
        }

        let fullPageHotspot = Hotspot(
            pageIndex: 0,
            x: 0, y: 0, width: 1, height: 1,
            kind: .image,
            imageName: "/Im1"
        )
        // Page is 720x405; inner figure rect is (330, 155, 220, 150) in PDF bottom-left coords.
        let innerHotspot = Hotspot(
            pageIndex: 0,
            x: 330.0 / 720.0,
            y: (405.0 - 305.0) / 405.0,
            width: 220.0 / 720.0,
            height: 150.0 / 405.0,
            kind: .image,
            imageName: "/Im2"
        )
        host.pdfView.hotspots = [fullPageHotspot, innerHotspot]
        host.pdfView.isImageEditModeActive = true

        let innerCenterInOverlay = overlayPoint(forPagePoint: CGPoint(x: 440, y: 230), page: host.page, pdfView: host.pdfView, overlay: host.overlay)
        let beforeTracking = CanvasHitResolver.resolve(at: innerCenterInOverlay, overlay: host.overlay, pdfView: host.pdfView)
        if case .figureHotspot(let h, _) = beforeTracking {
            XCTAssertEqual(h.id, innerHotspot.id, "Smallest-area figure must win before tracking")
        } else {
            XCTFail("Expected .figureHotspot for inner figure, got \(beforeTracking)")
        }

        // Track full-page figure in PDFImageLayerStore; inner baseline hotspot must still beat tracked background.
        let img = NSImage(size: NSSize(width: 720, height: 405))
        _ = host.store.ensureItem(for: fullPageHotspot, on: host.page, extractedImage: img)

        let afterTracking = CanvasHitResolver.resolve(at: innerCenterInOverlay, overlay: host.overlay, pdfView: host.pdfView)
        if case .figureHotspot(let h, _) = afterTracking {
            XCTAssertEqual(h.id, innerHotspot.id, "Inner baseline figure must still beat tracked full-page figure")
        } else {
            XCTFail("Expected .figureHotspot for inner figure after background tracked, got \(afterTracking)")
        }
    }

    func testSingleClickNativeTextOverFullPageFigureResolvesToEditableNativeText() throws {
        let host = try makeHost(pdfData: RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData())
        defer {
            host.store.reset()
            host.window.close()
        }

        let fullPageHotspot = Hotspot(pageIndex: 0, x: 0, y: 0, width: 1, height: 1, kind: .image, imageName: "/Im1")
        host.pdfView.hotspots = [fullPageHotspot]
        host.pdfView.isImageEditModeActive = true

        // "Cardiac Output Formula" is at (60, 340), fontSize 20.
        let textPoint = overlayPoint(forPagePoint: CGPoint(x: 110, y: 345), page: host.page, pdfView: host.pdfView, overlay: host.overlay)
        let target = CanvasHitResolver.resolve(at: textPoint, overlay: host.overlay, pdfView: host.pdfView)
        if case .editableNativeText = target {
            // Pass
        } else {
            XCTFail("Expected .editableNativeText over full-page figure in Edit Mode, got \(target)")
        }
    }

    func testClampedHandlesStayInsideViewportAndBeatFiguresAndText() throws {
        let host = try makeHost(pdfData: RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData())
        defer {
            host.store.reset()
            host.window.close()
        }

        let fullPageHotspot = Hotspot(pageIndex: 0, x: 0, y: 0, width: 1, height: 1, kind: .image, imageName: "/Im1")
        let img = NSImage(size: NSSize(width: 720, height: 405))
        let item = try XCTUnwrap(host.store.ensureItem(for: fullPageHotspot, on: host.page, extractedImage: img))
        host.store.selectedItemID = item.id
        host.overlay.selectedImageItemID = item.id
        host.overlay.selectedImagePage = host.page
        host.pdfView.isImageEditModeActive = true

        let viewport = host.overlay.visibleDocumentViewport()
        let pageRectInPDF = host.pdfView.convert(item.rect, from: host.page)
        let frameRect = host.overlay.convert(pageRectInPDF, from: host.pdfView)
        let centers = host.overlay.clampedHandleCenters(for: frameRect, within: viewport)
        XCTAssertEqual(centers.count, 8)
        let insetViewport = viewport.insetBy(dx: 7.5, dy: 7.5)
        for (handle, pt) in centers {
            XCTAssertTrue(insetViewport.contains(pt), "Clamped handle \(handle) point \(pt) must stay inside \(insetViewport)")
        }

        if let cornerPt = centers.first?.point {
            let resolved = CanvasHitResolver.resolve(at: cornerPt, overlay: host.overlay, pdfView: host.pdfView)
            if case .selectedImageHandle(_, let hitItem, _) = resolved {
                XCTAssertEqual(hitItem.id, item.id)
            } else {
                XCTFail("Expected .selectedImageHandle at clamped handle point, got \(resolved)")
            }
        }
    }

    func testOverlappingHighlightDoesNotHijackEditModeTextClick() throws {
        let host = try makeHost(pdfData: RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData())
        defer {
            host.store.reset()
            host.window.close()
        }

        let highlight = PDFAnnotation(bounds: CGRect(x: 50, y: 330, width: 220, height: 30), forType: .highlight, withProperties: nil)
        highlight.contents = "Highlighted text"
        host.page.addAnnotation(highlight)
        host.pdfView.isImageEditModeActive = true

        let textPoint = overlayPoint(forPagePoint: CGPoint(x: 110, y: 345), page: host.page, pdfView: host.pdfView, overlay: host.overlay)
        let target = CanvasHitResolver.resolve(at: textPoint, overlay: host.overlay, pdfView: host.pdfView)
        if case .editableNativeText = target {
            // Pass
        } else {
            XCTFail("Highlight annotation must not hijack native text click in Edit Mode; got \(target)")
        }
    }

    func testFreeTextEscCancelsAndCommitRegistersRealUndo() throws {
        let host = try makeHost(pdfData: RealWorldFixtureBuilder.stemAndTablePDFData())
        defer {
            host.store.reset()
            host.window.close()
        }

        let freeText = PDFAnnotation(bounds: CGRect(x: 340, y: 120, width: 180, height: 36), forType: .freeText, withProperties: nil)
        freeText.contents = "Original note"
        freeText.font = NSFont.systemFont(ofSize: 14)
        freeText.fontColor = .black
        host.page.addAnnotation(freeText)

        // 1. Esc / cancel restores original contents without committing draft.
        host.overlay.startInlineEditing(for: freeText, on: host.page, clickPointInOverlay: nil, selectAllOnOpen: false)
        let tv1 = try XCTUnwrap(host.overlay.inlineTextView)
        tv1.string = "Typed draft"
        host.overlay.endInlineEditing(commit: false)
        XCTAssertNil(host.overlay.inlineTextView)
        XCTAssertEqual(freeText.contents, "Original note")

        // 2. Commit registers real UndoManager entry reverting back to "Original note".
        host.overlay.startInlineEditing(for: freeText, on: host.page, clickPointInOverlay: nil, selectAllOnOpen: false)
        let tv2 = try XCTUnwrap(host.overlay.inlineTextView)
        tv2.string = "Committed edit"
        freeText.contents = "Committed edit"
        host.overlay.endInlineEditing(commit: true)
        XCTAssertEqual(freeText.contents, "Committed edit")

        let undoManager = try XCTUnwrap(host.window.undoManager)
        XCTAssertTrue(undoManager.canUndo)
        undoManager.undo()
        XCTAssertEqual(freeText.contents, "Original note")
    }

    func testUndoOfDeleteRecoversBaselineFigureHotspot() throws {
        let host = try makeHost(pdfData: RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData())
        defer {
            host.store.reset()
            host.window.close()
        }

        let innerHotspot = Hotspot(
            pageIndex: 0,
            x: 330.0 / 720.0,
            y: (405.0 - 305.0) / 405.0,
            width: 220.0 / 720.0,
            height: 150.0 / 405.0,
            kind: .image,
            imageName: "/Im2"
        )
        // Seed baseline into liveImageHotspots first.
        _ = host.store.liveImageHotspots(on: host.page, pageIndex: 0, baseHotspots: [innerHotspot])
        XCTAssertEqual(host.store.liveImageHotspots(on: host.page, pageIndex: 0, baseHotspots: [innerHotspot]).map(\.id), [innerHotspot.id])

        // Delete baseline hotspot; simulate caller pruning baseHotspots to [] (like viewer's tools.pageHotspots).
        host.store.deleteItemOrHotspot(hotspot: innerHotspot, on: host.page, undoManager: host.window.undoManager)
        XCTAssertTrue(host.store.liveImageHotspots(on: host.page, pageIndex: 0, baseHotspots: []).isEmpty)

        // Undo must recover the baseline hotspot even with empty baseHotspots passed in.
        let undoManager = try XCTUnwrap(host.window.undoManager)
        XCTAssertTrue(undoManager.canUndo)
        undoManager.undo()
        let restored = host.store.liveImageHotspots(on: host.page, pageIndex: 0, baseHotspots: [])
        XCTAssertEqual(restored.map(\.id), [innerHotspot.id], "Undo of Delete must recover pruned baseline figure hotspot")
    }

    func testPromoteAndDemoteOutlineNodeOrderAndLevels() {
        let grandchild = TOCItemNode(title: "Grandchild 1a", pageIndex: 0, level: 2)
        let child1 = TOCItemNode(title: "Child 1", pageIndex: 0, level: 1, children: [grandchild])
        let child2 = TOCItemNode(title: "Child 2", pageIndex: 1, level: 1)
        let parentA = TOCItemNode(title: "Parent A", pageIndex: 0, level: 0, children: [child1, child2])
        let parentB = TOCItemNode(title: "Parent B", pageIndex: 2, level: 0)

        var nodes = [parentA, parentB]
        XCTAssertTrue(TOCItemNode.promote(nodeId: child1.id, in: &nodes))

        XCTAssertEqual(nodes.map(\.title), ["Parent A", "Child 1", "Parent B"])
        XCTAssertEqual(nodes[0].children.map(\.title), ["Child 2"])
        XCTAssertEqual(nodes[1].level, 0)
        XCTAssertEqual(nodes[1].children.first?.title, "Grandchild 1a")
        XCTAssertEqual(nodes[1].children.first?.level, 1)

        // Demote Child 1 back under Parent A
        XCTAssertTrue(TOCItemNode.demote(nodeId: child1.id, in: &nodes))
        XCTAssertEqual(nodes.map(\.title), ["Parent A", "Parent B"])
        XCTAssertEqual(nodes[0].children.map(\.title), ["Child 2", "Child 1"])
        XCTAssertEqual(nodes[0].children[1].level, 1)
        XCTAssertEqual(nodes[0].children[1].children.first?.level, 2)
    }
}
