import IOSurface
import PDFKit
import QuartzCore
import XCTest
@testable import ExtractInteract

/// The per-page views that draw hotspot boxes on top of each page.
@MainActor
final class HotspotOverlayTests: XCTestCase {
    // Isolate clipboard use for this audit copy only.
    private var auditPasteboard: NSPasteboard!
    private var previousPasteboard: NSPasteboard?

    override func setUp() async throws {
        previousPasteboard = NativePDFExtractor.debugPasteboardOverride
        auditPasteboard = NSPasteboard(name: NSPasteboard.Name("ExtractInteractAudit-" + UUID().uuidString))
        NativePDFExtractor.debugPasteboardOverride = auditPasteboard
    }

    override func tearDown() async throws {
        NativePDFExtractor.debugPasteboardOverride = previousPasteboard
        auditPasteboard?.releaseGlobally()
        auditPasteboard = nil
    }


    private let figureRect = CGRect(x: 216, y: 102, width: 288, height: 192)

    private func makeHostedView() throws -> (CustomPDFView, NSWindow, PDFPage) {
        let document = PDFFixture.makeInteractiveDocument(pages: [
            .init(text: [.init("Cardiac output", at: CGPoint(x: 60, y: 340))],
                  images: [.init(image: PDFFixture.photoLikeImage(), rect: figureRect)]),
            .init(text: [.init("Second page", at: CGPoint(x: 60, y: 300))]),
        ])
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePage
        view.autoScales = false
        view.document = document
        view.scaleFactor = 1.0
        window.orderBack(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        return (view, window, try XCTUnwrap(document.page(at: 0)))
    }

    private func contextMenu(in view: CustomPDFView, on page: PDFPage, at point: CGPoint) throws -> NSMenu {
        let window = try XCTUnwrap(view.window)
        let overlay = try XCTUnwrap(view.overlayView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: view.convert(view.convert(point, from: page), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let menu = try XCTUnwrap(overlay.menu(for: event))
        // AppKit validates each submenu as it opens. Dispatch alone bypasses this check.
        menu.update()
        for item in menu.items { item.submenu?.update() }
        return menu
    }

    func testRightClickValidatesAndUpscalesWithoutSelectingFigureFirst() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        view.hotspotsByPage = [0: [Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0,
                                           width: 0.4, height: 192.0 / 405.0, kind: .image)]]
        view.isImageEditModeActive = false
        view.isImageHotspotsVisible = true
        let overlay = try XCTUnwrap(view.overlayView)
        for action in [#selector(PDFOverlayView.copy(_:)), #selector(PDFOverlayView.cut(_:)),
                       #selector(NSResponder.selectAll(_:))] {
            let unrelated = NSMenuItem(title: "", action: action, keyEquivalent: "")
            unrelated.target = overlay
            XCTAssertFalse(overlay.validateUserInterfaceItem(unrelated))
        }
        let menu = try contextMenu(in: view, on: page, at: CGPoint(x: figureRect.midX, y: figureRect.midY))
        XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.title.hasPrefix("Source:") }).isEnabled)
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Copy Figure (Best Quality)")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Copy Full Embedded Image (Includes Hidden Crop)")).isEnabled)
        let parent = try XCTUnwrap(menu.item(withTitle: "Upscale & Copy"))
        let scales = try XCTUnwrap(parent.submenu)
        XCTAssertTrue(parent.isEnabled)
        XCTAssertTrue(try XCTUnwrap(scales.item(withTitle: "Subtle Sharpening (photos only)")).isEnabled)
        for scale in [2, 4] {
            let index = try XCTUnwrap(scales.items.firstIndex { $0.title.hasPrefix("\(scale)×") })
            guard parent.isEnabled && scales.items[index].isEnabled else {
                XCTFail("\(scale)× disabled after menu validation")
                continue
            }
            let count = auditPasteboard.changeCount
            scales.performActionForItem(at: index)
            XCTAssertGreaterThan(auditPasteboard.changeCount, count)
            let png = try XCTUnwrap(auditPasteboard.data(forType: .png))
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(pixels.pixelsWide, 240 * scale)
            XCTAssertEqual(pixels.pixelsHigh, 160 * scale)
        }
        view.document = nil
        scales.update()
        XCTAssertFalse(scales.items[0].isEnabled, "A stale menu cannot act on a closed document")
    }

    func testRightClickValidatesSlideAnnotationAndSelectionMenus() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        let point = CGPoint(x: 50, y: 50)
        let slide = try contextMenu(in: view, on: page, at: point)
        XCTAssertTrue(try XCTUnwrap(slide.item(withTitle: "Copy All Slide Text")).isEnabled)
        XCTAssertNil(slide.item(withTitle: "Paste Image Here"))
        let note = PDFAnnotation(bounds: CGRect(x: 40, y: 40, width: 20, height: 20), forType: .text, withProperties: nil)
        page.addAnnotation(note)
        let notes = try contextMenu(in: view, on: page, at: point)
        XCTAssertTrue(try XCTUnwrap(notes.item(withTitle: "Open Note Pop-out")).isEnabled)
        let colors = try XCTUnwrap(notes.item(withTitle: "Change Color")?.submenu)
        XCTAssertTrue(try XCTUnwrap(colors.items.first).isEnabled)
        page.removeAnnotation(note)
        let selection = try XCTUnwrap(page.selection(for: page.bounds(for: .mediaBox)))
        view.setCurrentSelection(selection, animate: false)
        let text = try contextMenu(in: view, on: page, at: point)
        let copy = try XCTUnwrap(text.item(withTitle: "Copy Selected Text"))
        XCTAssertTrue(copy.isEnabled)
        view.clearSelection()
        text.update()
        XCTAssertFalse(copy.isEnabled)
    }

    private func overlay(in view: NSView) -> HotspotPageOverlayView? {
        if let found = view as? HotspotPageOverlayView { return found }
        for subview in view.subviews {
            if let found = overlay(in: subview) { return found }
        }
        return nil
    }

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Alpha of the rendered overlay at a point given in page coordinates (origin bottom-left).
    private func alpha(in rep: NSBitmapImageRep, of view: NSView, atPagePoint point: CGPoint) -> CGFloat {
        let scaleX = CGFloat(rep.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(rep.pixelsHigh) / view.bounds.height
        let x = Int(point.x * scaleX)
        let y = rep.pixelsHigh - 1 - Int(point.y * scaleY)
        return rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
    }

    func testAPageOverlayDrawsTheFigureBoxWhereTheFigureIs() throws {
        let (view, window, _) = try makeHostedView()
        defer { window.close() }
        let figure = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [figure]]
        view.hoveredHotspot = figure // solid outline and fill, easier to sample than the dashed resting state
        view.invalidateHotspotOverlays()

        let pageOverlay = try XCTUnwrap(overlay(in: view), "PDFKit should have asked for a page overlay")
        XCTAssertEqual(pageOverlay.bounds.width, 720, accuracy: 1)
        XCTAssertEqual(pageOverlay.bounds.height, 405, accuracy: 1)
        XCTAssertNil(pageOverlay.hitTest(NSPoint(x: 300, y: 200)), "the overlay must never take mouse events")

        let rep = try render(pageOverlay)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractTests-overlay.png"))

        XCTAssertGreaterThan(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: figureRect.midX, y: figureRect.midY)), 0.1,
                             "inside the hovered figure is tinted")
        XCTAssertGreaterThan(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: figureRect.minX, y: figureRect.midY)), 0.5,
                             "the figure's left edge is outlined")
        XCTAssertEqual(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: 60, y: 40)), 0, accuracy: 0.01,
                       "away from any hotspot nothing is drawn")
    }

    /// Reproduces the report "figure boxes stay after turning them off": each state change must make
    /// AppKit redraw the page overlay on its own, without anyone rendering it by hand.
    func testChangingHotspotStateRepaintsThePageOverlay() throws {
        let (view, window, _) = try makeHostedView()
        defer { window.close() }
        let figure = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        let pageOverlay = try XCTUnwrap(overlay(in: view))
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        settle()

        var before = pageOverlay.drawCount
        view.hotspotsByPage = [0: [figure]]
        settle()
        XCTAssertGreaterThan(pageOverlay.drawCount, before, "new hotspots must repaint the overlay")

        before = pageOverlay.drawCount
        view.isImageHotspotsVisible = false
        settle()
        XCTAssertGreaterThan(pageOverlay.drawCount, before, "hiding figure boxes must repaint the overlay")

        before = pageOverlay.drawCount
        view.isTextHotspotsVisible = true
        settle()
        XCTAssertGreaterThan(pageOverlay.drawCount, before, "showing text blocks must repaint the overlay")
    }

    func testHiddenFigureBoxesAreNotDrawn() throws {
        let (view, window, _) = try makeHostedView()
        defer { window.close() }
        let figure = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [figure]]
        view.hoveredHotspot = figure
        view.isImageHotspotsVisible = false
        view.invalidateHotspotOverlays()

        let pageOverlay = try XCTUnwrap(overlay(in: view))
        let rep = try render(pageOverlay)

        XCTAssertEqual(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: figureRect.midX, y: figureRect.midY)), 0, accuracy: 0.01)
    }

    /// PDFKit can hand out a page's next overlay before it retires the previous one. The retired one
    /// must not take the new one out of the set that gets repainted, or that page's boxes go stale.
    func testAPageOverlayStaysRegisteredWhenItsPredecessorIsRetired() throws {
        let document = PDFFixture.makeDocument(pages: [.init(text: [.init("Page", at: CGPoint(x: 60, y: 300))])])
        let page = try XCTUnwrap(document.page(at: 0))
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.document = document

        let first = try XCTUnwrap(view.pdfView(view, overlayViewFor: page))
        let second = try XCTUnwrap(view.pdfView(view, overlayViewFor: page))
        view.pdfView(view, willEndDisplayingOverlayView: first, for: page)

        XCTAssertTrue(view.liveHotspotOverlays.contains { $0 === second },
                      "the overlay still on screen must stay in the set that gets repainted")
    }

    func testPreparedHotspotsDropNearDuplicatesAndSplitByKind() throws {
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let figure = Hotspot(pageIndex: 0, x: 0.30, y: 0.30, width: 0.4, height: 0.3, kind: .image)
        let sameFigureAgain = Hotspot(pageIndex: 0, x: 0.301, y: 0.30, width: 0.4, height: 0.3, kind: .image)
        let text = Hotspot(pageIndex: 0, x: 0.30, y: 0.30, width: 0.4, height: 0.3, kind: .text, text: "Label")
        view.hotspotsByPage = [0: [figure, sameFigureAgain, text]]

        let prepared = view.preparedHotspots(forPage: 0)

        XCTAssertEqual(prepared.images.map(\.id), [figure.id])
        XCTAssertEqual(prepared.texts.map(\.id), [text.id])
        XCTAssertTrue(view.preparedHotspots(forPage: 5).images.isEmpty)
    }

    func testImageLayerMoveRendersMovedFigureWithoutWhiteMasksOrAnnotations() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        let doc = try XCTUnwrap(view.document)

        let hotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let store = PDFImageLayerStore.configureDocument(doc)
        let item = try XCTUnwrap(store.ensureItem(for: hotspot, on: page, extractedImage: extracted))
        let movedRect = CGRect(x: 450, y: 80, width: 200, height: 140)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        // Overlay must NOT draw fake white masks or bitmaps when hotspots are off, and page.annotations must remain empty.
        view.isImageHotspotsVisible = false
        view.invalidateHotspotOverlays()
        XCTAssertTrue(page.annotations.isEmpty)

        // Live NativePDFPage draws moved pixels directly in content stream and vacates the old location cleanly.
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
        page.draw(with: .mediaBox, to: ctx)

        let oldRow = h - 1 - Int(figureRect.midY)
        let oldOffset = (oldRow * w + Int(figureRect.minX + 20)) * 4
        XCTAssertGreaterThan(rgba[oldOffset], 235)
        XCTAssertGreaterThan(rgba[oldOffset + 1], 235)
        XCTAssertGreaterThan(rgba[oldOffset + 2], 235)

        let movedRow = h - 1 - Int(movedRect.midY)
        let movedOffset = (movedRow * w + Int(movedRect.midX)) * 4
        XCTAssertLessThan(min(rgba[movedOffset], min(rgba[movedOffset + 1], rgba[movedOffset + 2])), 230)
    }

    func testLockedMovedImageBecomesSelectableHotspotWhenEditModeTurnsOff() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        let doc = try XCTUnwrap(view.document)

        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]

        view.isImageEditModeActive = true
        let extracted = try XCTUnwrap(view.image(for: origHotspot, on: page))
        let store = PDFImageLayerStore.configureDocument(doc)
        let item = try XCTUnwrap(store.ensureItem(for: origHotspot, on: page, extractedImage: extracted))
        let movedRect = CGRect(x: 460, y: 60, width: 180, height: 120)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        // Turn Edit mode OFF ("unedit") and F hotspot mode ON
        view.isImageEditModeActive = false
        view.isImageHotspotsVisible = true

        let active = view.activeImageHotspots(on: page, pageIndex: 0)
        XCTAssertEqual(active.count, 1, "Moved figure should replace the old superseded hotspot in F mode")
        let movedSpot = try XCTUnwrap(active.first)
        XCTAssertEqual(movedSpot.pdfRect(in: page.bounds(for: .mediaBox)).minX, movedRect.minX, accuracy: 1.0)
        XCTAssertNotNil(view.image(for: movedSpot, on: page))
    }

    func testMovedFigureIsImmediatelyClickableAndCopyableWithoutReopeningAndPreservesCleanPasteboard() throws {
        let doc = PDFFixture.makeInteractiveDocument(pages: [
            .init(
                text: [.init("BACKGROUND_TEXT_DO_NOT_LEAK", at: CGPoint(x: 420, y: 120))],
                images: [.init(image: PDFFixture.photoLikeImage(), rect: figureRect)]
            )
        ])
        let page = try XCTUnwrap(doc.page(at: 0))
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePage
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1.0
        window.orderBack(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        defer { window.close() }

        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]

        view.isImageEditModeActive = true
        let extracted = try XCTUnwrap(view.image(for: origHotspot, on: page))
        let store = PDFImageLayerStore.configureDocument(doc)
        let item = try XCTUnwrap(store.ensureItem(for: origHotspot, on: page, extractedImage: extracted))
        let movedRect = CGRect(x: 410, y: 80, width: 200, height: 140)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        // 1. In Edit mode with figure selected, native Cmd+C / copy(_:) copies the selected figure cleanly
        let ov = try XCTUnwrap(view.overlayView)
        let updatedItem = try XCTUnwrap(store.item(id: item.id, onPage: 0))
        ov.selectImageLayerItem(updatedItem, on: page)
        auditPasteboard.clearContents()
        view.copy(nil)
        XCTAssertEqual(view.copiedHotspotId, origHotspot.id)
        XCTAssertNotNil(auditPasteboard.data(forType: .png))
        XCTAssertNil(auditPasteboard.data(forType: .pdf), "Moved raster figure must not copy stale underlying PDF slice at destination")

        // 2. Turn Edit mode OFF and click the moved figure directly in F mode (no save/quit/reopen)
        view.copiedHotspotId = nil
        view.isImageEditModeActive = false
        view.isImageHotspotsVisible = true
        auditPasteboard.clearContents()

        let movedMidInPdfView = view.convert(CGPoint(x: movedRect.midX, y: movedRect.midY), from: page)
        let movedMidInWindow = view.convert(movedMidInPdfView, to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: movedMidInWindow,
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: movedMidInWindow,
            modifierFlags: [],
            timestamp: 1.05,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        ))
        ov.mouseDown(with: down)
        ov.mouseUp(with: up)

        XCTAssertEqual(view.copiedHotspotId, origHotspot.id, "Clicking a moved figure with E off & F on must copy it immediately")
        XCTAssertNotNil(auditPasteboard.data(forType: .png))
        XCTAssertNil(auditPasteboard.data(forType: .pdf))
    }

    func testDeletingMovedFigureFromHotspotAndUndoingRestoresImageLayerWithoutMasks() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        let doc = try XCTUnwrap(view.document)

        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]

        let extracted = try XCTUnwrap(view.image(for: origHotspot, on: page))
        let store = PDFImageLayerStore.configureDocument(doc)
        let item = try XCTUnwrap(store.ensureItem(for: origHotspot, on: page, extractedImage: extracted))
        let movedRect = CGRect(x: 450, y: 80, width: 200, height: 140)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        let ov = try XCTUnwrap(view.overlayView)
        let movedSpot = try XCTUnwrap(store.item(id: item.id, onPage: 0)).hotspotRepresentation(on: page, pageIndex: 0)
        ov.multiSelectedHotspots = [(movedSpot, page)]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        ov.deleteFigureHotspot(movedSpot, on: page, undoManager: undoManager)

        XCTAssertTrue(page.annotations.isEmpty)
        XCTAssertNil(store.item(id: item.id, onPage: 0))
        XCTAssertTrue(view.activeImageHotspots(on: page, pageIndex: 0).isEmpty)
        XCTAssertTrue(ov.multiSelectedHotspots.isEmpty, "Deleting a figure should drop it from multi-selection")

        undoManager.undo()
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect, movedRect)
        XCTAssertEqual(view.activeImageHotspots(on: page, pageIndex: 0).count, 1)

        undoManager.redo()
        XCTAssertNil(store.item(id: item.id, onPage: 0))
        XCTAssertTrue(page.annotations.isEmpty)
    }

    func testDragPromiseProviderWritesDestinationDirectlyAndMicroDragWithin14PtStillClickCopies() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }

        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]
        view.isImageEditModeActive = false
        view.isImageHotspotsVisible = true

        let ov = try XCTUnwrap(view.overlayView)
        let img = try XCTUnwrap(view.image(for: origHotspot, on: page))
        let provider = ImageDragPromiseProvider(delegate: ov, image: img, preferredFileName: "figure_drag.png")

        let pb = NSPasteboard(name: NSPasteboard.Name("ExtractInteractDragPromise-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let types = provider.writableTypes(for: pb)
        XCTAssertTrue(types.contains(.png))
        XCTAssertTrue(types.contains(.tiff))
        XCTAssertEqual(provider.writingOptions(forType: .png, pasteboard: pb), .promised)
        XCTAssertEqual(provider.writingOptions(forType: .tiff, pasteboard: pb), .promised)

        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractPromiseDrop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destDir) }
        let destURL = destDir.appendingPathComponent(ov.filePromiseProvider(provider, fileNameForType: "public.png"))

        let exp = expectation(description: "NSFilePromiseProvider writes PNG")
        var writeError: Error?
        ov.operationQueue(for: provider).addOperation {
            ov.filePromiseProvider(provider, writePromiseTo: destURL) { err in
                writeError = err
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 5.0)
        XCTAssertNil(writeError)
        let written = try Data(contentsOf: destURL)
        XCTAssertNotNil(NSBitmapImageRep(data: written))

        // Verify a 9pt trackpad wobble on click does NOT cancel click-to-copy (< 14pt threshold)
        auditPasteboard.clearContents()
        let midPdf = view.convert(CGPoint(x: figureRect.midX, y: figureRect.midY), from: page)
        let startWin = view.convert(midPdf, to: nil)
        let movedWin = NSPoint(x: startWin.x + 9.0, y: startWin.y + 3.0)
        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: startWin, modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: movedWin, modifierFlags: [], timestamp: 1.02, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)))
        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: movedWin, modifierFlags: [], timestamp: 1.04, windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0)))

        XCTAssertEqual(view.copiedHotspotId, origHotspot.id)
        XCTAssertNotNil(auditPasteboard.data(forType: .png))
    }

    func testInvalidateRenderedPagePreservesIOSurfaceTilesAndUpdatesBackgroundLayer() throws {
        let figureImage = PDFFixture.photoLikeImage()
        let wideRect = CGRect(x: 180, y: 90, width: 320, height: 220)
        let pages = (0..<10).map { idx in
            PDFFixture.Page(
                text: [.init("Slide \(idx + 1)", at: CGPoint(x: 40, y: 360))],
                images: idx == 5 ? [.init(image: figureImage, rect: wideRect)] : []
            )
        }
        let doc = PDFFixture.makeInteractiveDocument(pages: pages)
        let page5 = try XCTUnwrap(doc.page(at: 5))

        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePageContinuous
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1.6
        window.orderBack(nil)
        defer { window.close() }

        view.go(to: page5)
        RunLoop.current.run(until: Date().addingTimeInterval(0.9))

        func findPageLayer(in layer: CALayer, pageIndex: Int) -> CALayer? {
            if NSStringFromClass(type(of: layer)) == "PDFPageLayer",
               layer.name?.contains("page index \(pageIndex)") == true {
                return layer
            }
            for sub in layer.sublayers ?? [] {
                if let found = findPageLayer(in: sub, pageIndex: pageIndex) { return found }
            }
            return nil
        }

        let rootLayer = try XCTUnwrap(view.documentView?.layer)
        let pageLayer = try XCTUnwrap(findPageLayer(in: rootLayer, pageIndex: 5))
        let initialTiles = (pageLayer.value(forKey: "_tiles") as? [CALayer]) ?? []
        XCTAssertGreaterThanOrEqual(initialTiles.count, 2, "Scale 1.6 should produce multi-tile PDFPageLayer grid")
        let initialGen = (pageLayer.value(forKey: "_generationCount") as? Int) ?? 0

        let hotspot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page5, pageIndex: 5).first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page5))
        let store = PDFImageLayerStore.configureDocument(doc)
        let item = try XCTUnwrap(store.ensureItem(for: hotspot, on: page5, extractedImage: extracted))

        let movedRect = CGRect(x: 350, y: 110, width: 220, height: 150)
        store.commitMoveOrResize(itemID: item.id, onPage: 5, from: item.rect, to: movedRect, undoManager: nil)
        view.invalidateRenderedPage(at: 5)
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))

        let updatedTiles = (pageLayer.value(forKey: "_tiles") as? [CALayer]) ?? []
        XCTAssertFalse(updatedTiles.isEmpty)
        for tile in updatedTiles {
            let contents = try XCTUnwrap(tile.contents, "Tile must retain IOSurface contents")
            XCTAssertEqual(
                CFGetTypeID(contents as CFTypeRef),
                IOSurfaceGetTypeID(),
                "invalidateRenderedPage must regenerate IOSurface tiles rather than replacing them with CABackingStore"
            )
        }
        let updatedGen = (pageLayer.value(forKey: "_generationCount") as? Int) ?? 0
        XCTAssertGreaterThan(updatedGen, initialGen)

        let bgLayer = try XCTUnwrap(pageLayer.sublayers?.first(where: { $0.name == "backgroundLayer" }))
        let bgImg = try XCTUnwrap(bgLayer.contents as? NSImage, "backgroundLayer must receive an updated post-move image")
        let cgBg = try XCTUnwrap(bgImg.cgImage(forProposedRect: nil, context: nil, hints: nil))
        do {
            let w = cgBg.width
            let h = cgBg.height
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = try XCTUnwrap(CGContext(
                data: &rgba,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(cgBg, in: CGRect(x: 0, y: 0, width: w, height: h))
            // Sample inside the vacated pre-move area (x = 220, y = 200 in 720x405)
            let px = Int((220.0 / 720.0) * CGFloat(w))
            let py = h - 1 - Int((200.0 / 405.0) * CGFloat(h))
            let off = (py * w + px) * 4
            XCTAssertGreaterThan(rgba[off], 230, "backgroundLayer must be synchronized to post-move pixels at vacated spot")
            XCTAssertGreaterThan(rgba[off + 1], 230)
            XCTAssertGreaterThan(rgba[off + 2], 230)
        }
    }

    func testDragAndDropHandoffKeepsSpritePinnedUntilTilesFinishAndAvoidsPerFrameHotspotRedraws() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        view.scaleFactor = 1.6
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))

        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]
        view.isImageEditModeActive = true
        view.isImageHotspotsVisible = true

        let pageOverlay = try XCTUnwrap(overlay(in: view))
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let ov = try XCTUnwrap(view.overlayView)

        let startPdf = view.convert(CGPoint(x: figureRect.midX, y: figureRect.midY), from: page)
        let startWin = view.convert(startPdf, to: nil)

        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )))

        // Cross the 3pt threshold once
        let firstDragWin = NSPoint(x: startWin.x + 12.0, y: startWin.y + 4.0)
        ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: firstDragWin,
            modifierFlags: [],
            timestamp: 1.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1.0
        )))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let drawCountAtDragStart = pageOverlay.drawCount

        // Subsequent drag frames must NOT redraw HotspotPageOverlayView on every mouseDragged event
        var finalWin = firstDragWin
        for step in 2...10 {
            finalWin = NSPoint(x: startWin.x + CGFloat(step) * 12.0, y: startWin.y + CGFloat(step) * 3.0)
            ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: finalWin,
                modifierFlags: [],
                timestamp: 1.02 + Double(step) * 0.008,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: step + 1,
                clickCount: 1,
                pressure: 1.0
            )))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(pageOverlay.drawCount, drawCountAtDragStart, "Per-frame mouseDragged must not trigger HotspotPageOverlayView redraws")

        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: finalWin,
            modifierFlags: [],
            timestamp: 1.2,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 20,
            clickCount: 1,
            pressure: 0.0
        )))

        // Synchronously after mouseUp, the sprite stays pinned while PDFKit swaps tiles asynchronously
        XCTAssertNil(ov.dragCandidateImageItemID)
        XCTAssertFalse(ov.isDraggingImageItem)
        XCTAssertTrue(ov.hasPendingCommitSprite, "Drop handoff must keep the sprite pinned until PDFPageLayer finishes rendering the new tiles")
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: try XCTUnwrap(view.document)))
        let committed = try XCTUnwrap(store.item(id: origHotspot.id, onPage: 0))
        XCTAssertGreaterThan(committed.rect.minX, figureRect.minX + 40.0)

        let deadline = Date().addingTimeInterval(0.8)
        while ov.hasPendingCommitSprite && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(ov.hasPendingCommitSprite, "Pinned commit sprite must clear automatically once tile swap completes")
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertGreaterThan(pageOverlay.drawCount, drawCountAtDragStart, "Hotspot overlay should refresh once after tile handoff completes")

        // Verify corner-handle resize also keeps the sprite pinned across mouseUp until tile swap completes
        let resizeStartPdf = view.convert(CGPoint(x: committed.rect.maxX, y: committed.rect.maxY), from: page)
        let resizeStartWin = view.convert(resizeStartPdf, to: nil)
        let resizeEndWin = NSPoint(x: resizeStartWin.x - 36.0, y: resizeStartWin.y - 24.0)
        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: resizeStartWin,
            modifierFlags: [],
            timestamp: 2.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 30,
            clickCount: 1,
            pressure: 1.0
        )))
        let drawCountBeforeResize = pageOverlay.drawCount
        for step in 1...4 {
            let pt = NSPoint(
                x: resizeStartWin.x - CGFloat(step) * 9.0,
                y: resizeStartWin.y - CGFloat(step) * 6.0
            )
            ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: pt,
                modifierFlags: [],
                timestamp: 2.0 + Double(step) * 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 30 + step,
                clickCount: 1,
                pressure: 1.0
            )))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertLessThanOrEqual(pageOverlay.drawCount - drawCountBeforeResize, 1)

        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: resizeEndWin,
            modifierFlags: [],
            timestamp: 2.1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 40,
            clickCount: 1,
            pressure: 0.0
        )))
        XCTAssertTrue(ov.hasPendingCommitSprite)
        let resizedItem = try XCTUnwrap(store.item(id: origHotspot.id, onPage: 0))
        XCTAssertLessThan(resizedItem.rect.width, committed.rect.width - 10.0)

        let resizeDeadline = Date().addingTimeInterval(0.8)
        while ov.hasPendingCommitSprite && Date() < resizeDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(ov.hasPendingCommitSprite)
    }

    /// A figure clicked in Edit Mode is selected, so there is something to resize.
    ///
    /// The resize handles are drawn only for a selected image-layer item. A plain click that
    /// promoted the figure's hotspot but never produced an item left nothing selected, and the
    /// thick teal outline still on screen was the hotspot's own hover state — so the figure
    /// looked ready to resize and had no handles to grab, and a press where a handle should be
    /// fell through to dragging the whole figure.
    func testClickingAFigureInEditModeLeavesSomethingToResize() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        view.scaleFactor = 1.0
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        view.hotspotsByPage = [0: [Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0,
                                           width: 0.4, height: 192.0 / 405.0, kind: .image)]]
        view.isImageEditModeActive = true
        view.isImageHotspotsVisible = true
        let ov = try XCTUnwrap(view.overlayView)

        let centre = view.convert(view.convert(CGPoint(x: figureRect.midX, y: figureRect.midY), from: page), to: nil)
        func press(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: centre, modifierFlags: [], timestamp: 1.0,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1.0
            ))
        }
        ov.mouseDown(with: try press(.leftMouseDown))
        ov.mouseUp(with: try press(.leftMouseUp))

        let selected = ov.activeSelectedImageDisplay()
        XCTAssertNotNil(selected, "a figure clicked in Edit Mode must become a selected item")
        XCTAssertFalse(
            selected?.rect.isEmpty ?? true,
            "the selection needs a rect for its handles to sit on"
        )

        // The overlay draws the frame and its handles only while the hardware drag chrome is
        // not standing in for this item, and that chrome is shown for as long as the press is
        // staged. A click that never became a drag must leave nothing staged, or the figure is
        // left wearing a plain border with nothing to take hold of.
        let pressStillStaged = ov.dragCandidateImageItemID != nil
            && ov.dragCandidateImageItemID == ov.liveImagePreviewItem?.id
            && ov.liveImageDragRect != nil
        XCTAssertFalse(
            pressStillStaged,
            "a click that did not drag must unstage, so the selection frame and its handles are drawn"
        )
    }

    func testMouseDownStagesSpriteAndAlreadySelectedFigureDragsWithZeroDeadZone() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }
        view.scaleFactor = 1.0
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]
        view.isImageEditModeActive = true
        view.isImageHotspotsVisible = true
        let ov = try XCTUnwrap(view.overlayView)

        let startPdf = view.convert(CGPoint(x: figureRect.midX, y: figureRect.midY), from: page)
        let startWin = view.convert(startPdf, to: nil)

        // 1. Clicking unselected figure stages liveImageDragRect immediately on mouseDown
        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )))
        XCTAssertNotNil(ov.liveImageDragRect, "mouseDown must immediately stage dragSpriteLayer at resting bounds")
        XCTAssertFalse(ov.isDraggingImageItem)

        // 1.0 pt movement on newly selected (previously unselected) figure respects 1.5 pt click-slop
        ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: startWin.x + 1.0, y: startWin.y),
            modifierFlags: [],
            timestamp: 1.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1.0
        )))
        XCTAssertFalse(ov.isDraggingImageItem, "Unselected click should absorb <= 1.5pt jitter before starting drag")

        // Plain mouseUp without dragging restores hiddenDuringDrag cleanly
        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: startWin,
            modifierFlags: [],
            timestamp: 1.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0.0
        )))
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: try XCTUnwrap(view.document)))
        XCTAssertFalse(store.hasHiddenDragItem(onPage: 0))

        // Wait for any no-op tile restoration to finish before testing 2nd drag
        let settleDeadline = Date().addingTimeInterval(0.6)
        while ov.hasPendingCommitSprite && Date() < settleDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        // 2. Clicking the NOW ALREADY-SELECTED figure begins dragging immediately at 1.0 pt (0pt dead zone)
        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: [],
            timestamp: 2.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1.0
        )))
        ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: startWin.x + 1.0, y: startWin.y),
            modifierFlags: [],
            timestamp: 2.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 11,
            clickCount: 1,
            pressure: 1.0
        )))
        XCTAssertTrue(ov.isDraggingImageItem, "Already-selected figure must enter drag at 0pt dead-zone on first pixel move")

        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: startWin.x + 1.0, y: startWin.y),
            modifierFlags: [],
            timestamp: 2.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 12,
            clickCount: 1,
            pressure: 0.0
        )))
    }

    func testNoOpMouseDownDoesNotTriggerHideTilesAndQuickDragWaitsForAllQuadrants() throws {
        let figureImage = PDFFixture.photoLikeImage()
        let startFigureRect = CGRect(x: 160, y: 100, width: 320, height: 190)
        let data = PDFFixture.makeData(
            pageSize: PDFFixture.slideSize,
            pages: [.init(
                text: [.init("Top right slide header", at: CGPoint(x: 420, y: 360))],
                images: [.init(image: figureImage, rect: startFigureRect)]
            )]
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_quick_drag_\(UUID().uuidString).pdf")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let delegate = NativePDFDocumentDelegate()
        doc.delegate = delegate
        defer { _ = delegate }
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)

        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePage
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1.8
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))

        let page = try XCTUnwrap(doc.page(at: 0))
        let origHotspot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0).first)
        view.hotspotsByPage = [0: [origHotspot]]
        view.isImageEditModeActive = true
        view.isImageHotspotsVisible = true

        func findPageLayer(in layer: CALayer) -> CALayer? {
            if NSStringFromClass(type(of: layer)) == "PDFPageLayer" { return layer }
            for sub in layer.sublayers ?? [] {
                if let found = findPageLayer(in: sub) { return found }
            }
            return nil
        }

        let pageLayer = try XCTUnwrap(view.documentView?.layer.flatMap { findPageLayer(in: $0) })
        let initialGen = (pageLayer.value(forKey: "_generationCount") as? Int) ?? 0
        let ov = try XCTUnwrap(view.overlayView)

        let startPdf = view.convert(CGPoint(x: startFigureRect.midX, y: startFigureRect.midY), from: page)
        let startWin = view.convert(startPdf, to: nil)

        // 1. Plain mouseDown + hold + mouseUp must NOT trigger an eager hiddenDuringDrag rebuild or tile generation bump.
        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )))
        XCTAssertNotNil(ov.liveImageDragRect)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(store.hasHiddenDragItem(onPage: 0), "mouseDown alone should not trigger destructive hiddenDuringDrag")
        XCTAssertEqual(NativePDFPage.currentRenderToken(for: page), 0)

        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: startWin,
            modifierFlags: [],
            timestamp: 1.1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        )))
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual((pageLayer.value(forKey: "_generationCount") as? Int) ?? 0, initialGen, "No-op click should enqueue zero tile invalidations")

        // 2. Quick drag and drop spanning multiple PDFPageLayerTiles must wait until every covering quadrant renders committed token.
        ov.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: [],
            timestamp: 2.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1.0
        )))
        let dragEndWin = NSPoint(x: startWin.x + 90.0, y: startWin.y + 30.0)
        ov.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: dragEndWin,
            modifierFlags: [],
            timestamp: 2.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 1.0
        )))
        ov.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: dragEndWin,
            modifierFlags: [],
            timestamp: 2.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 5,
            clickCount: 1,
            pressure: 0.0
        )))

        XCTAssertTrue(ov.hasPendingCommitSprite)
        let deadline = Date().addingTimeInterval(2.0)
        while ov.hasPendingCommitSprite && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(ov.hasPendingCommitSprite)

        let committed = try XCTUnwrap(store.item(id: origHotspot.id, onPage: 0))
        let dirtyRect = startFigureRect.union(committed.rect)
        let finalToken = NativePDFPage.currentRenderToken(for: page)
        XCTAssertGreaterThan(finalToken, 0)
        XCTAssertTrue(
            NativePDFPage.hasRenderedRegion(covering: dirtyRect, atLeastToken: finalToken, for: page),
            "Sprite handoff must only finish once all quadrants covering moved figure rendered the committed token"
        )
    }

    func testPinchZoomMagnificationAndScrollDrawsCompleteCyanHighlightWithoutHorizontalClip() throws {
        // Reproduce tall A4 page with centered figure spanning the horizontal midline (similar to STENOTIC NARES).
        let pageSize = CGSize(width: 595, height: 842)
        let midFigureRect = CGRect(x: 40, y: 285, width: 470, height: 300)
        let doc = PDFFixture.makeInteractiveDocument(
            pageSize: pageSize,
            pages: [.init(
                text: [.init("Clinical Figure Slide", at: CGPoint(x: 40, y: 790))],
                images: [.init(image: PDFFixture.photoLikeImage(), rect: midFigureRect)]
            )]
        )

        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 1100, height: 780))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePageContinuous
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 0.85
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))

        let page = try XCTUnwrap(doc.page(at: 0))
        let figure = Hotspot(
            pageIndex: 0,
            x: midFigureRect.minX / pageSize.width,
            y: (pageSize.height - midFigureRect.maxY) / pageSize.height,
            width: midFigureRect.width / pageSize.width,
            height: midFigureRect.height / pageSize.height,
            kind: .image
        )
        view.hotspotsByPage = [0: [figure]]
        view.isImageEditModeActive = true
        view.isImageHotspotsVisible = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        let scrollView = try XCTUnwrap(view.findScrollView())
        let docView = try XCTUnwrap(scrollView.documentView)
        let ov = try XCTUnwrap(view.overlayView)

        // Simulate trackpad pinch-zoom centered near lower edge first, then ending magnify and centering full figure.
        let lowerInDoc = docView.convert(view.convert(NSPoint(x: midFigureRect.midX, y: 200), from: page), from: view)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveMagnifyNotification, object: scrollView)
        scrollView.setMagnification(2.0, centeredAt: lowerInDoc)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Scroll so the entire midFigureRect (285..585 -> height 300pt inside 390pt viewport at 2.0x) is visible.
        let centerInDoc = docView.convert(view.convert(NSPoint(x: midFigureRect.midX, y: midFigureRect.midY), from: page), from: view)
        var nextOrigin = scrollView.contentView.bounds.origin
        nextOrigin.y = centerInDoc.y - scrollView.contentView.bounds.height * 0.5
        scrollView.contentView.scroll(to: nextOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Trigger hover via real mouseMoved (matching user hovering in F mode after pinch-zoom).
        let hoverPdf = view.convert(NSPoint(x: midFigureRect.midX, y: midFigureRect.midY), from: page)
        let hoverWin = view.convert(hoverPdf, to: nil)
        ov.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: hoverWin,
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0.0
        )))
        XCTAssertEqual(view.hoveredHotspot?.id, figure.id)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        let pageOverlay = try XCTUnwrap(overlay(in: view))
        if let parentBounds = pageOverlay.superview?.bounds {
            XCTAssertEqual(pageOverlay.frame.width, parentBounds.width, accuracy: 1.0)
            XCTAssertEqual(pageOverlay.frame.height, parentBounds.height, accuracy: 1.0)
        }

        // Verify live CoreAnimation backing layer contents (not just synchronous cacheDisplay) contain full top & bottom box.
        if let layer = pageOverlay.layer {
            let layerRep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(pageSize.width),
                pixelsHigh: Int(pageSize.height),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            let cgCtx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: layerRep)).cgContext
            layer.render(in: cgCtx)
            XCTAssertGreaterThan(alpha(in: layerRep, of: pageOverlay, atPagePoint: CGPoint(x: midFigureRect.midX, y: midFigureRect.minY + 25)), 0.1)
            XCTAssertGreaterThan(alpha(in: layerRep, of: pageOverlay, atPagePoint: CGPoint(x: midFigureRect.midX, y: midFigureRect.maxY - 25)), 0.1)
        }

        let rep = try render(pageOverlay)
        // Both bottom and top halves + top & bottom edges of the cyan highlight box must be painted.
        XCTAssertGreaterThan(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: midFigureRect.midX, y: midFigureRect.minY + 25)), 0.1)
        XCTAssertGreaterThan(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: midFigureRect.midX, y: midFigureRect.maxY - 25)), 0.1)
        XCTAssertGreaterThan(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: midFigureRect.midX, y: midFigureRect.minY)), 0.4)
        XCTAssertGreaterThan(alpha(in: rep, of: pageOverlay, atPagePoint: CGPoint(x: midFigureRect.midX, y: midFigureRect.maxY)), 0.4)
    }

    func testScrollPrewarmDebouncesRapidPageChangesWhileHoverBypassesDebounce() throws {
        let pages = (0..<24).map { idx in
            PDFFixture.Page(
                text: [.init("Page \(idx + 1)", at: CGPoint(x: 40, y: 340))],
                images: idx == 18 ? [.init(image: PDFFixture.photoLikeImage(), rect: figureRect)] : []
            )
        }
        let doc = PDFFixture.makeInteractiveDocument(pages: pages)
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePageContinuous
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1.0
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        var recordedPrewarms: [(pages: [Int], priority: Hotspot?)] = []
        view.onPrewarmVisiblePages = { pageIndices, priorityHotspot in
            recordedPrewarms.append((pageIndices, priorityHotspot))
        }
        view.isImageEditModeActive = true
        XCTAssertEqual(recordedPrewarms.count, 1, "Turning on edit mode should prewarm immediately")
        recordedPrewarms.removeAll()

        // Simulate rapid scroll hops across pages 0 -> 18 within ~30ms.
        for idx in 1...18 {
            if let p = doc.page(at: idx) {
                view.go(to: p)
                view.noteScrollActivity(scheduleEditPrewarm: true)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }

        // Before the 140ms settle window elapses, intermediate scrolled-past pages must NOT prewarm.
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(recordedPrewarms.count, 0, "Rapid scrolling must not trigger intermediate page pre-warming")

        // After scrolling settles past 140ms, prewarming fires once on the settled viewport page (18).
        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        XCTAssertEqual(recordedPrewarms.count, 1)
        XCTAssertTrue(recordedPrewarms.first?.pages.contains(18) == true)

        // Direct figure hover must bypass scroll debounce immediately.
        recordedPrewarms.removeAll()
        let page18 = try XCTUnwrap(doc.page(at: 18))
        let hoverSpot = Hotspot(pageIndex: 18, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.prewarmHoveredFigure(hoverSpot, on: page18)
        XCTAssertEqual(recordedPrewarms.count, 1)
        XCTAssertEqual(recordedPrewarms.first?.priority?.id, hoverSpot.id)
    }

    func testSnipModeHitTestInterceptsClicksDirectlyOverPDFLinkAnnotations() throws {
        let doc = try XCTUnwrap(PDFDocument(data: PDFFixture.linkedDocumentData()))
        let page = try XCTUnwrap(doc.page(at: 0))
        let linkAnn = try XCTUnwrap(page.annotations.first(where: { $0.type == "Link" || $0.destination != nil }))

        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePage
        view.document = doc
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        let ov = try XCTUnwrap(view.overlayView)
        let linkCenterInView = view.convert(NSPoint(x: linkAnn.bounds.midX, y: linkAnn.bounds.midY), from: page)
        let linkCenterInOverlay = ov.convert(linkCenterInView, from: view)

        // In normal Read Mode, clicking a link passes through to PDFView (hitTest == nil)
        view.isSnipModeActive = false
        XCTAssertNil(ov.hitTest(linkCenterInOverlay), "Normal clicks on links must pass through to PDFView")

        // In Snip Mode (S), clicking directly on a link must be intercepted by PDFOverlayView!
        view.isSnipModeActive = true
        XCTAssertTrue(ov.hitTest(linkCenterInOverlay) === ov, "Snip Mode must intercept clicks even directly over PDF link annotations")
    }

    func testInlineEditingClickPlacesCaretWithinTextWithoutSelectAllWipe() throws {
        let doc = PDFFixture.makeDocument(pages: [.init(text: [.init("Background slide", at: CGPoint(x: 60, y: 340))])])
        let page = try XCTUnwrap(doc.page(at: 0))
        let box = PDFAnnotationEngine.shared.addFreeTextBox(
            to: page, pageIndex: 0, at: CGPoint(x: 300, y: 200), text: "Hello World Testing", fontSize: 16
        )

        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayMode = .singlePage
        view.document = doc
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        let ov = try XCTUnwrap(view.overlayView)
        let boxInView = view.convert(box.bounds, from: page)
        let boxInOverlay = ov.convert(boxInView, from: view)
        // Click near the middle of the text box
        let midClick = NSPoint(x: boxInOverlay.midX, y: boxInOverlay.midY)

        ov.startInlineEditing(for: box, on: page, clickPointInOverlay: midClick, selectAllOnOpen: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let tv = try XCTUnwrap(ov.inlineTextView)
        let sel = tv.selectedRange()
        XCTAssertEqual(sel.length, 0, "Clicking into existing text must place a 0-length caret, NEVER selectAll wipe")
        XCTAssertGreaterThan(sel.location, 0, "Clicking the middle of text should place caret within the text")
        XCTAssertLessThan(sel.location, (tv.string as NSString).length)

        // Clicking past the right edge of the text places caret at the end (ready to append after text)
        let afterClick = NSPoint(x: boxInOverlay.maxX + 10, y: boxInOverlay.midY)
        ov.startInlineEditing(for: box, on: page, clickPointInOverlay: afterClick, selectAllOnOpen: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let tv2 = try XCTUnwrap(ov.inlineTextView)
        XCTAssertEqual(tv2.selectedRange().length, 0)
        XCTAssertEqual(tv2.selectedRange().location, (tv2.string as NSString).length, "Clicking after text must place caret at the end")
    }

    func testTextSelectionNeverShowsImageActionBarAndRealPDFTextEditFiresCallback() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }

        let ov = try XCTUnwrap(view.overlayView)
        var inlineStates: [Bool] = []
        view.onInlineTextEditingChanged = { inlineStates.append($0) }

        // 1. Selecting a FreeText annotation must NEVER show the floating dark action pill (Text ≠ Image)
        let box = PDFAnnotationEngine.shared.addFreeTextBox(
            to: page, pageIndex: 0, at: CGPoint(x: 200, y: 260), text: "Student note text", fontSize: 15
        )
        ov.selectTextAnnotation(matching: StudentAnnotationRecord.canonicalID(for: box, on: 0))
        XCTAssertTrue(ov.selectionActionBarButtons().isEmpty, "Floating Edit/Duplicate/Delete pill must NEVER cover text boxes")

        // 2. Editing real native PDF slide text uses PDFImageLayerStore (ZERO new FreeText annotations) and fires inline state callback
        let initialAnnCount = page.annotations.count
        let slideSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 90, y: 345)))
        let slideRect = slideSel.bounds(for: page)
        ov.beginInPlaceEditingOfPDFText(
            rect: slideRect,
            text: slideSel.string ?? "Slide title",
            on: page,
            selection: slideSel
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(inlineStates, [true], "Entering inline PDF text editing must report isInlineTextEditing = true")
        XCTAssertEqual(page.annotations.count, initialAnnCount, "Real PDF text edit must create ZERO FreeText white-out annotations")
        XCTAssertTrue(ov.selectionActionBarButtons().isEmpty, "Action bar must never appear while editing text")

        let tv = try XCTUnwrap(ov.inlineTextView)
        tv.string = "Updated Slide Heading"
        // Setting `string` in code is not typing; announce it the way the text system does for a
        // keystroke, which is what marks the session as edited.
        tv.didChangeText()
        ov.endInlineEditing(commit: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(inlineStates, [true, false], "Ending inline text editing must report isInlineTextEditing = false")
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: try XCTUnwrap(view.document)))
        let textItems = store.textItems(onPage: 0)
        XCTAssertEqual(textItems.count, 1)
        XCTAssertTrue(textItems[0].isCommitted)
        XCTAssertEqual(textItems[0].runs.map(\.text).joined(), "Updated Slide Heading")
        XCTAssertTrue(ov.selectionActionBarButtons().isEmpty, "Committed TextLayerItem must never show image action bar")

        // 3. Selecting an image figure DOES show the floating figure action pill
        let origHotspot = Hotspot(pageIndex: 0, x: 0.3, y: 111.0 / 405.0, width: 0.4, height: 192.0 / 405.0, kind: .image)
        view.hotspotsByPage = [0: [origHotspot]]
        view.isImageEditModeActive = true
        _ = ov.selectAndPrepareImageHotspot(origHotspot, on: page)
        let imgButtons = ov.selectionActionBarButtons()
        XCTAssertEqual(imgButtons.map(\.title), ["Copy", "Duplicate", "Transparent Bg", "Back", "Front", "Delete"])
    }

    func testCanonicalShortcutKeySupportsASCIIAndNonLatinPhysicalKeyCodes() throws {
        // US ASCII events map directly
        let usEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 1.0,
            windowNumber: 0,
            context: nil,
            characters: "s",
            charactersIgnoringModifiers: "s",
            isARepeat: false,
            keyCode: 1
        ))
        XCTAssertEqual(CustomPDFView.canonicalShortcutKey(for: usEvent), "s")

        // Non-Latin (Hebrew) events fall back to physical ANSI virtual keyCodes so shortcuts never break
        let hebrewMappings: [(hebrew: String, keyCode: UInt16, expected: String)] = [
            ("ש", 0, "a"),
            ("ד", 1, "s"),
            ("ג", 2, "d"),
            ("ק", 14, "e"),
            ("ב", 8, "c"),
            ("ה", 9, "v"),
            ("ז", 6, "z"),
            ("נ", 11, "b"),
            ("ן", 34, "i")
        ]
        for pair in hebrewMappings {
            let ev = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 1.0,
                windowNumber: 0,
                context: nil,
                characters: pair.hebrew,
                charactersIgnoringModifiers: pair.hebrew,
                isARepeat: false,
                keyCode: pair.keyCode
            ))
            XCTAssertEqual(
                CustomPDFView.canonicalShortcutKey(for: ev),
                pair.expected,
                "Hebrew key '\(pair.hebrew)' on ANSI keyCode \(pair.keyCode) must resolve to '\(pair.expected)'"
            )
        }
    }

    func testFormattingBarAndCommandBoldPersistWithoutTyping() throws {
        let (view, window, page) = try makeHostedView()
        defer { window.close() }

        let ov = try XCTUnwrap(view.overlayView)
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: try XCTUnwrap(view.document)))
        view.isImageEditModeActive = true

        let slideSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 80, y: 344)))
        ov.beginInPlaceEditingOfPDFText(
            rect: slideSel.bounds(for: page),
            text: "Cardiac output",
            on: page,
            selection: slideSel
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        // Color + bold change without typing a single character
        XCTAssertTrue(ov.updateSelectedTextFormatting(textColor: .systemRed, isBold: true))
        ov.endInlineEditing(commit: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let items1 = store.textItems(onPage: 0)
        XCTAssertEqual(items1.count, 1, "Color/bold change via markup bar must commit rather than cancel")
        XCTAssertTrue(items1[0].isCommitted)
        XCTAssertTrue(items1[0].runs.allSatisfy(\.isBold), "Bold trait must persist on commit")
        XCTAssertTrue(items1[0].runs.allSatisfy { $0.resourceName == nil }, "Font change must clear original pdfFontIdentity")
        XCTAssertTrue(items1[0].runs.allSatisfy { $0.colorSpec == nil }, "Color change must clear original pdfColorSpec")
        let srgb = try XCTUnwrap(items1[0].runs.first?.color.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(srgb.redComponent, 0.7, "Red text color must persist rather than reverting to black")

        // Second check: ⌘B shortcut via onFormatShortcut without typing
        ov.startInlineEditing(forTextLayerItem: items1[0], on: page)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let tv = try XCTUnwrap(ov.inlineTextView)
        tv.setSelectedRange(NSRange(location: 0, length: (tv.string as NSString).length))
        tv.onFormatShortcut?(.bold)
        ov.endInlineEditing(commit: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let items2 = store.textItems(onPage: 0)
        XCTAssertEqual(items2.count, 1)
        XCTAssertFalse(items2[0].runs.first?.isBold ?? true, "Toggling ⌘B off without typing must commit non-bold state")
    }

    func testSingleClickInEditModeOpensInlineTextEditorWhenTextHotspotsHidden() throws {
        let (view, window, _) = try makeHostedView()
        defer { window.close() }

        let ov = try XCTUnwrap(view.overlayView)
        let page = try XCTUnwrap(view.document?.page(at: 0))
        view.isImageEditModeActive = true
        view.isTextHotspotsVisible = false
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let clickViewPt = view.convert(NSPoint(x: 90, y: 344), from: page)
        let clickWinPt = view.convert(clickViewPt, to: nil)
        let mouseDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickWinPt,
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ))
        let mouseUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickWinPt,
            modifierFlags: [],
            timestamp: 1.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        ))
        // Queue mouseUp so if mouseDown falls through to PDFView's synchronous tracking loop,
        // it exits cleanly instead of blocking waiting for an event.
        NSApp.postEvent(mouseUp, atStart: false)
        ov.mouseDown(with: mouseDown)
        ov.mouseUp(with: mouseUp)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertNotNil(ov.inlineTextView, "Single click on editable PDF text in Edit Mode must open inline editor even when T-boxes are off")
    }
}
