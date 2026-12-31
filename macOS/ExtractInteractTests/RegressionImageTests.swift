import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Image placements in source PDF coordinates. Reuses /A deliberately to distinguish
/// an embedded bitmap's identity from that of each drawing operation.
@MainActor
final class RegressionImageTests: XCTestCase {
    private func slideData(_ content: String, rotation: Int = 0) -> Data {
        func stream(_ header: String, _ bytes: Data) -> Data {
            var data = Data("<< \(header) /Length \(bytes.count) >>\nstream\n".utf8)
            data.append(bytes)
            data.append(Data("\nendstream".utf8))
            return data
        }
        func picture(_ color: UInt8) -> Data {
            var pixels = Data()
            for y in 0..<24 {
                for x in 0..<32 {
                    pixels.append(contentsOf: [UInt8(x * 8), UInt8(y * 10), color])
                }
            }
            return stream("/Type /XObject /Subtype /Image /Width 32 /Height 24 /ColorSpace /DeviceRGB /BitsPerComponent 8", pixels)
        }
        return RealWorldFixtureBuilder.serializeClassicPDF(objects: [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Rotate \(rotation) /Resources << /XObject << /A 4 0 R /B 5 0 R /Fm 7 0 R >> >> /Contents 6 0 R >>".utf8),
            4: picture(40), 5: picture(230),
            6: stream("", Data(content.utf8)),
            7: stream("/Type /XObject /Subtype /Form /BBox [0 0 100 100] /Resources << /XObject << /A 5 0 R >> >>",
                      Data("q 100 0 0 100 0 0 cm /A Do Q".utf8))
        ], rootObjNum: 1)
    }

    private func slide(_ content: String, rotation: Int = 0) throws -> PDFDocument {
        let doc = try XCTUnwrap(PDFDocument(data: slideData(content, rotation: rotation)))
        PDFImageLayerStore.configureDocument(doc)
        return doc
    }

    /// Never order this window onto the desktop. PDFView still supplies the real page transforms.
    private func withCanvas(_ doc: PDFDocument, _ body: (CustomPDFView, PDFPage, PDFImageLayerStore) throws -> Void) throws {
        let frame = NSRect(x: 0, y: 0, width: 900, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = CustomPDFView(frame: frame)
        window.contentView = view
        let page = try XCTUnwrap(doc.page(at: 0))
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: doc))
        defer { store.reset() }
        view.displayBox = .mediaBox
        view.displayMode = .singlePage
        view.document = doc
        view.go(to: page)
        view.layoutSubtreeIfNeeded()
        // Smart Fit intentionally fills the width of a tall page. Fit both axes
        // here so PDFKit never clips away a sample on a portrait /Rotate 90 page.
        view.isSmartFitActive = false
        view.autoScales = false
        let box = page.bounds(for: .mediaBox).applying(page.transform(for: .mediaBox)).standardized
        view.scaleFactor = min((view.bounds.width - 64) / box.width, (view.bounds.height - 64) / box.height)
        view.layoutSubtreeIfNeeded()
        let overlay = try XCTUnwrap(view.overlayView)
        overlay.frame = view.bounds
        let found = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        // Simulate reopening the figure cache to catch loss of placement geometry.
        view.hotspots = try JSONDecoder().decode([Hotspot].self, from: JSONEncoder().encode(found))
        try body(view, page, store)
    }

    private func assertHit(_ expected: Hotspot?, _ x: CGFloat, _ y: CGFloat, on page: PDFPage, in view: CustomPDFView,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let overlay = try XCTUnwrap(view.overlayView)
        let pt = overlay.convert(view.convert(CGPoint(x: x, y: y), from: page), from: view)
        XCTAssertTrue(overlay.visibleDocumentViewport().contains(pt),
                      "Projected point \(pt) outside \(overlay.visibleDocumentViewport())",
                      file: file, line: line)
        for editing in [false, true] {
            view.isImageEditModeActive = editing
            let target = CanvasHitResolver.resolve(at: pt, overlay: overlay, pdfView: view)
            let actual: UUID?
            switch target {
            case .figureItem(let item, _, _, _): actual = item.id
            case .figureHotspot(let spot, _): actual = spot.id
            case .none: actual = nil
            default: return XCTFail("Unexpected target \(target)", file: file, line: line)
            }
            XCTAssertEqual(actual, expected?.id, "Page point (\(x), \(y)), editing=\(editing)", file: file, line: line)
        }
    }

    func testAdjacentPhotographsAreSeparateButOneFlattenedPlacementStaysWhole() throws {
        let doc = try slide("""
        q 160 0 0 100 50 70 cm /A Do Q
        q 160 0 0 100 50 170 cm /B Do Q
        q 160 0 0 200 350 70 cm /A Do Q
        """)
        try withCanvas(doc) { view, page, _ in
            XCTAssertEqual(view.hotspots.count, 3)
            let lower = try XCTUnwrap(view.hotspots.first { $0.drawIndex == 0 })
            let upper = try XCTUnwrap(view.hotspots.first { $0.drawIndex == 1 })
            let flat = try XCTUnwrap(view.hotspots.first { $0.drawIndex == 2 })
            XCTAssertTrue(view.hotspots.allSatisfy { $0.sliceNames == nil })
            try assertHit(lower, 120, 120, on: page, in: view)
            try assertHit(upper, 120, 220, on: page, in: view)
            try assertHit(flat, 420, 120, on: page, in: view)
            try assertHit(flat, 420, 220, on: page, in: view)
        }
    }

    func testRepeatedResourceAndNestedNameAreSeparateAtOnePointGutter() throws {
        let doc = try slide("""
        q 100 0 0 100 90 140 cm /A Do Q
        q 100 0 0 100 191 140 cm /A Do Q
        q 1 0 0 1 291 140 cm /Fm Do Q
        """)
        try withCanvas(doc) { view, page, store in
            XCTAssertEqual(view.hotspots.count, 3)
            let source = try XCTUnwrap(view.hotspots.first { $0.drawIndex == 0 })
            let repeated = try XCTUnwrap(view.hotspots.first { $0.drawIndex == 1 })
            let nested = try XCTUnwrap(view.hotspots.first { $0.formPath == ["Fm"] })
            let image = try XCTUnwrap(view.image(for: source, on: page))
            _ = try XCTUnwrap(store.ensureItem(for: source, on: page, extractedImage: image))
            XCTAssertNil(store.item(at: CGPoint(x: 190.5, y: 170), on: page))
            try assertHit(nil, 190.5, 170, on: page, in: view)
            try assertHit(repeated, 192, 170, on: page, in: view)
            try assertHit(nested, 310, 170, on: page, in: view)
        }
    }

    func testRotatedPageClippedPictureAndShearRejectEmptyCornersEvenWhenTracked() throws {
        let doc = try slide("""
        q 300 70 m 460 70 l 300 170 l h W n 160 0 0 100 300 70 cm /B Do Q
        q 100 0 60 100 80 190 cm /A Do Q
        """, rotation: 90)
        try withCanvas(doc) { view, page, store in
            let triangular = try XCTUnwrap(view.hotspots.first { $0.imageName == "B" })
            let oblique = try XCTUnwrap(view.hotspots.first { $0.imageName == "A" })
            try assertHit(triangular, 320, 100, on: page, in: view)
            try assertHit(nil, 440, 150, on: page, in: view)
            try assertHit(oblique, 150, 240, on: page, in: view)
            try assertHit(nil, 90, 270, on: page, in: view)
            let image = try XCTUnwrap(view.image(for: triangular, on: page))
            _ = try XCTUnwrap(store.ensureItem(for: triangular, on: page, extractedImage: image))
            XCTAssertNil(store.item(at: CGPoint(x: 440, y: 150), on: page))
            try assertHit(nil, 440, 150, on: page, in: view)
        }
    }

    func testEvenOddClipKeepsOuterRingAndRejectsHoleAndDisjointClips() throws {
        let doc = try slide("""
        q 100 100 160 120 re 150 140 50 40 re W* n 160 0 0 120 100 100 cm /A Do Q
        q 0 0 10 10 re W n 30 30 10 10 re W n 130 0 0 120 340 160 cm /B Do Q
        """)
        try withCanvas(doc) { view, page, _ in
            let ring = try XCTUnwrap(view.hotspots.first { $0.imageName == "A" })
            XCTAssertEqual(view.hotspots.count, 1, "The second placement is entirely clipped out")
            try assertHit(ring, 120, 150, on: page, in: view)
            try assertHit(nil, 165, 155, on: page, in: view)
            try assertHit(nil, 360, 185, on: page, in: view)
        }
    }

    func testMovedBackgroundLeavesDistinctOverlappingPictureSelectableAndUndoable() throws {
        let doc = try slide("""
        q 0.12 0.31 0.78 rg 0 0 720 405 re f Q
        q 220 0 0 130 100 140 cm /A Do Q
        q 180 0 0 110 190 150 cm /B Do Q
        """)
        try withCanvas(doc) { view, page, store in
            let back = try XCTUnwrap(view.hotspots.first { $0.imageName == "A" })
            let front = try XCTUnwrap(view.hotspots.first { $0.imageName == "B" })
            try assertHit(front, 230, 200, on: page, in: view)
            let image = try XCTUnwrap(view.image(for: back, on: page))
            let item = try XCTUnwrap(store.ensureItem(for: back, on: page, extractedImage: image))
            let undo = UndoManager()
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
            store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect,
                                     to: CGRect(x: 420, y: 150, width: 250, height: 130), undoManager: undo)
            undo.endUndoGrouping()
            for state in 0..<3 {
                if state == 1 { undo.undo() }
                if state == 2 { undo.redo() }
                try assertHit(front, 230, 200, on: page, in: view)
                try assertHit(state == 1 ? back : nil, 130, 200, on: page, in: view)
                try assertHit(state == 1 ? nil : back, 630, 200, on: page, in: view)
            }
        }
    }

    func testEqualSizedOverlapsPreferLastPaintRegardlessOfTrackingOrder() throws {
        let doc = try slide("""
        q 180 0 0 110 100 140 cm /A Do Q
        q 180 0 0 110 190 150 cm /B Do Q
        """)
        try withCanvas(doc) { view, page, store in
            let back = try XCTUnwrap(view.hotspots.first { $0.imageName == "A" })
            let front = try XCTUnwrap(view.hotspots.first { $0.imageName == "B" })
            try assertHit(front, 230, 200, on: page, in: view)
            let image = try XCTUnwrap(view.image(for: back, on: page))
            _ = try XCTUnwrap(store.ensureItem(for: back, on: page, extractedImage: image))
            try assertHit(front, 230, 200, on: page, in: view)
            try assertHit(back, 120, 180, on: page, in: view)
        }
    }
    private typealias Editor = PDFContentStreamEditor

    private func forEachReopenedPage(data: Data, plan: Editor.PageEditPlan, _ check: (CGPDFPage) throws -> Void) throws {
        for compress in [false, true] {
            var parser = Editor.PDFIncrementalFile(data: data, cacheHandle: nil)
            XCTAssertTrue(parser.parseLatestXRef())
            let tail = try XCTUnwrap(Editor.buildIncrementalTail(
                editsByPage: [0: plan], parser: &parser, cacheHandle: nil, compressStreams: compress))
            let provider = try XCTUnwrap(CGDataProvider(data: (data + tail) as CFData))
            let reopened = try XCTUnwrap(CGPDFDocument(provider))
            try withExtendedLifetime(reopened) { try check(XCTUnwrap(reopened.page(at: 1))) }
        }
    }

    /// One independent Quartz raster sample. All synthetic picture pixels are nonwhite.
    private func ink(at x: Int, _ y: Int, in page: CGPDFPage) throws -> Bool {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        context.translateBy(x: CGFloat(-x), y: CGFloat(-y))
        context.drawPDFPage(page)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return min(bytes[0], bytes[1], bytes[2]) < 242
    }

    func testMovingTrianglePreservesItsClipInLiveAndSavedStreams() throws {
        let data = slideData("q 100 100 m 260 100 l 100 220 l h W n 160 0 0 120 100 100 cm /A Do Q")
        var plan = Editor.PageEditPlan()
        plan.moves = [.init(origRect: CGRect(x: 100, y: 100, width: 160, height: 120),
                            newRect: CGRect(x: 400, y: 110, width: 200, height: 160), imageName: "A",
                            isVectorGraphic: false, fallbackCGImage: nil, fallbackMaskColor: .white)]
        try forEachReopenedPage(data: data, plan: plan) { page in
            XCTAssertFalse(try ink(at: 130, 130, in: page), "Source must be gone")
            XCTAssertTrue(try ink(at: 430, 150, in: page), "Resized image must be present")
            XCTAssertFalse(try ink(at: 570, 240, in: page), "Clipped corner must remain empty")
        }
    }

    func testRepeatedFormDeleteOnlyRemovesTheClickedOccurrence() throws {
        let data = slideData("""
        q 1 0 0 1 80 120 cm /Fm Do Q
        q 1 0 0 1 380 120 cm /Fm Do Q
        """)
        var plan = Editor.PageEditPlan()
        plan.deletes = [.init(origRect: CGRect(x: 380, y: 120, width: 100, height: 100), imageName: "A",
                              drawIndex: 1, formPath: ["Fm"], isVectorGraphic: false, fallbackMaskColor: .white)]
        try forEachReopenedPage(data: data, plan: plan) { page in
            XCTAssertTrue(try ink(at: 130, 170, in: page), "First invocation of the same Form was not selected")
            XCTAssertFalse(try ink(at: 430, 170, in: page), "Second invocation should be empty")
            XCTAssertEqual(PDFImageScanner().scan(pageRef: page).count, 1)
        }
    }

    func testMovingFormChildDoesNotMoveSameNamedParentImage() throws {
        let data = slideData("""
        q 100 0 0 100 100 130 cm /A Do Q
        q 1 0 0 1 140 130 cm /Fm Do Q
        """)
        var plan = Editor.PageEditPlan()
        plan.moves = [.init(origRect: CGRect(x: 140, y: 130, width: 100, height: 100),
                            newRect: CGRect(x: 420, y: 130, width: 100, height: 100), imageName: "A",
                            drawIndex: 1, formPath: ["Fm"], isVectorGraphic: false,
                            fallbackCGImage: PDFFixture.photoLikeImage(), fallbackMaskColor: .white)]
        try forEachReopenedPage(data: data, plan: plan) { page in
            XCTAssertTrue(try ink(at: 112, 160, in: page), "A different /A in the page scope must remain")
            XCTAssertFalse(try ink(at: 224, 160, in: page), "Form child must vacate its old position")
            XCTAssertTrue(try ink(at: 460, 160, in: page))
            XCTAssertEqual(PDFImageScanner().scan(pageRef: page).count, 2)
        }
    }

    func testPressShowsShapedPreviewWithoutChangingAuthenticCopy() throws {
        let doc = try slide("q 100 100 m 260 100 l 100 220 l h W n 160 0 0 120 100 100 cm /A Do Q")
        try withCanvas(doc) { view, page, store in
            view.isImageEditModeActive = true
            let overlay = try XCTUnwrap(view.overlayView)
            let window = try XCTUnwrap(view.window)
            let spot = try XCTUnwrap(view.hotspots.first)
            let point = view.convert(view.convert(CGPoint(x: 125, y: 120), from: page), to: nil)
            @MainActor func press(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            func opacity(_ image: CGImage, x: CGFloat, y: CGFloat) throws -> UInt8 {
                let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.translateBy(x: -x * CGFloat(image.width), y: -y * CGFloat(image.height))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)[3]
            }
            overlay.mouseDown(with: try press(.leftMouseDown))
            let staged = try XCTUnwrap(overlay.liveImagePreviewItem?.cgImage)
            XCTAssertGreaterThan(try opacity(staged, x: 0.15, y: 0.15), 240)
            XCTAssertLessThan(try opacity(staged, x: 0.85, y: 0.85), 10,
                              "Clicking or dragging a clipped photo must not temporarily reveal the hidden corner")
            overlay.mouseUp(with: try press(.leftMouseUp))
            let original = try XCTUnwrap(store.existingItem(for: spot, on: 0)?.cgImage)
            XCTAssertGreaterThan(try opacity(original, x: 0.85, y: 0.85), 240,
                                 "A preview must leave the authentic-image copy payload untouched")
            XCTAssertTrue(store.editPlan(forPage: 0, forDiskSave: true).isEmpty)
        }
    }
    func testComplementaryClipShapesSharingOneFrameAreIndependentlySelectable() throws {
        let doc = try slide("""
        q 100 100 m 260 100 l 100 220 l h W n 160 0 0 120 100 100 cm /A Do Q
        q 260 220 m 260 100 l 100 220 l h W n 160 0 0 120 100 100 cm /B Do Q
        """)
        try withCanvas(doc) { view, page, _ in
            let a = try XCTUnwrap(view.hotspots.first { $0.imageName == "A" })
            let b = try XCTUnwrap(view.hotspots.first { $0.imageName == "B" })
            XCTAssertEqual(a.normalizedRect, b.normalizedRect)
            XCTAssertEqual(view.preparedHotspots(forPage: 0).images.count, 2)
            try assertHit(a, 130, 120, on: page, in: view)
            try assertHit(b, 230, 190, on: page, in: view)
        }
    }
    func testReadModeDoubleClickThenDragMovesSelectedImageInsteadOfStartingFileExport() throws {
        let doc = try slide("q 160 0 0 120 100 100 cm /A Do Q")
        try withCanvas(doc) { view, page, store in
            let overlay = try XCTUnwrap(view.overlayView)
            let window = try XCTUnwrap(view.window)
            let spot = try XCTUnwrap(view.hotspots.first)
            XCTAssertFalse(view.isImageEditModeActive)
            let start = CGPoint(x: 180, y: 160)
            let end = CGPoint(x: 470, y: 240)
            @MainActor func event(_ type: NSEvent.EventType, _ pt: CGPoint, clicks: Int = 1) throws -> NSEvent {
                let location = view.convert(view.convert(pt, from: page), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
            }
            overlay.mouseDown(with: try event(.leftMouseDown, start, clicks: 2))
            overlay.mouseUp(with: try event(.leftMouseUp, start, clicks: 2))
            XCTAssertEqual(overlay.selectedImageItemID, spot.id)
            overlay.mouseDown(with: try event(.leftMouseDown, start))
            // Do not initiate any external dragging session, even on a broken build.
            guard overlay.dragCandidateImageItemID == spot.id, overlay.dragCandidateHotspot == nil else {
                return XCTFail("The selected picture would be exported instead of moved on this page")
            }
            overlay.mouseDragged(with: try event(.leftMouseDragged, end))
            let preview = try XCTUnwrap(overlay.liveImageDragRect)
            XCTAssertEqual(preview.midX, end.x, accuracy: 0.5)
            XCTAssertEqual(preview.midY, end.y, accuracy: 0.5)
            overlay.mouseUp(with: try event(.leftMouseUp, end))
            let moves = store.editPlan(forPage: 0, forDiskSave: true).moves
            XCTAssertEqual(moves.count, 1)
            XCTAssertEqual(moves.first?.newRect, preview)
        }
    }
    func testRotatedLargePictureOutlineAndPointerUseSameIntrinsicCoordinates() throws {
        let photo = CGRect(x: 38, y: 119, width: 380, height: 290)
        for angle in [90, 180, 270] {
            let doc = PDFFixture.makeInteractiveDocument(pageSize: CGSize(width: 455, height: 640), pages: [
                .init(text: [.init("A rotated page", at: CGPoint(x: 36, y: 588), fontSize: 24)],
                      images: [.init(image: PDFFixture.photoLikeImage(), rect: photo)])
            ])
            let page = try XCTUnwrap(doc.page(at: 0))
            page.rotation = angle
            try withCanvas(doc) { view, page, _ in
                let spot = try XCTUnwrap(view.hotspots.first { $0.kind == .image })
                let pageOverlay = HotspotPageOverlayView(pdfView: view, page: page)
                pageOverlay.frame = page.bounds(for: .mediaBox)
                pageOverlay.draw(pageOverlay.bounds)
                let shapes = pageOverlay.layer?.sublayers?.flatMap { $0.sublayers ?? [] }.compactMap { $0 as? CAShapeLayer }
                let rect = try XCTUnwrap(shapes?.first?.path?.boundingBoxOfPath)
                // PDFKit rotates its page overlay host once, after these local coordinates.
                XCTAssertEqual(rect.minX, photo.minX, accuracy: 0.1)
                XCTAssertEqual(rect.minY, photo.minY, accuracy: 0.1)
                XCTAssertEqual(rect.width, photo.width, accuracy: 0.1)
                XCTAssertEqual(rect.height, photo.height, accuracy: 0.1)
                try assertHit(spot, 180, 230, on: page, in: view)
                try assertHit(spot, 62, 381, on: page, in: view)
                try assertHit(nil, 180, 75, on: page, in: view)
            }
        }
    }
}
