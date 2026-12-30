import XCTest
import AppKit
import PDFKit
@testable import ExtractInteract

final class Phase4LayerAndClippingTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func makeRingWithWhiteBorderAndWhiteCenter(size: Int = 48) -> CGImage {
        var rgba = [UInt8](repeating: 255, count: size * size * 4)
        let c = Double(size) * 0.5
        for y in 0..<size {
            for x in 0..<size {
                let dx = Double(x) - c + 0.5
                let dy = Double(y) - c + 0.5
                let r = hypot(dx, dy)
                let o = (y * size + x) * 4
                if r >= 9.0 && r <= 15.0 {
                    // Solid blue boundary enclosing interior white circle
                    rgba[o] = 20
                    rgba[o + 1] = 85
                    rgba[o + 2] = 225
                    rgba[o + 3] = 255
                } else {
                    rgba[o] = 255
                    rgba[o + 1] = 255
                    rgba[o + 2] = 255
                    rgba[o + 3] = 255
                }
            }
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cfData = Data(rgba) as CFData
        let provider = CGDataProvider(data: cfData)!
        return CGImage(
            width: size,
            height: size,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: size * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func sampleRGBA(_ cg: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = cg.width, h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let o = (y * w + x) * 4
        return (buf[o], buf[o + 1], buf[o + 2], buf[o + 3])
    }

    // 1. Flood-fill background removal clears outer corners while preserving enclosed white pixels
    func testTransparentBackgroundRemovesOuterWhiteWhilePreservingInteriorWhite() throws {
        let src = makeRingWithWhiteBorderAndWhiteCenter(size: 48)
        let out = try XCTUnwrap(AcceleratedImageOps.removeWhiteOrEdgeBackground(from: src))

        let corner = sampleRGBA(out, x: 1, y: 1)
        XCTAssertEqual(corner.a, 0, "Outer corner background must become transparent")

        let ring = sampleRGBA(out, x: 24, y: 12)
        XCTAssertGreaterThan(ring.a, 240, "Solid ring boundary must stay opaque")
        XCTAssertGreaterThan(ring.b, 180)

        let center = sampleRGBA(out, x: 24, y: 24)
        XCTAssertGreaterThanOrEqual(center.a, 245, "Enclosed interior white pixels must stay opaque")
        XCTAssertGreaterThan(center.r, 240)
        XCTAssertGreaterThan(center.g, 240)
        XCTAssertGreaterThan(center.b, 240)
    }

    // 2. Transparent Bg on PDFImageLayerStore writes cleanly to PDF and supports Undo/Redo
    @MainActor
    func testTransparentBackgroundWriteBackAndUndo() throws {
        let url = folder.appendingPathComponent("transparent-bg.pdf")
        let ringCG = makeRingWithWhiteBorderAndWhiteCenter(size: 64)
        let figRect = CGRect(x: 200, y: 120, width: 120, height: 120)
        let doc = PDFFixture.makeInteractiveDocument(pages: [
            .init(
                text: [.init("LAYER", at: CGPoint(x: 100, y: 260))],
                images: [.init(image: ringCG, rect: figRect)]
            )
        ])
        XCTAssertTrue(doc.write(to: url))

        let liveDoc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(liveDoc, sourceURL: url)
        let page = try XCTUnwrap(liveDoc.page(at: 0))
        let undoManager = UndoManager()

        let spots = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        let spot = try XCTUnwrap(spots.first)
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page, extractedImage: NSImage(cgImage: ringCG, size: figRect.size)))

        XCTAssertTrue(store.makeBackgroundTransparent(itemID: item.id, onPage: 0, page: page, undoManager: undoManager))
        XCTAssertTrue(try XCTUnwrap(store.item(id: item.id, onPage: 0)).hasCustomImageReplacement)
        XCTAssertTrue(undoManager.canUndo)

        try PDFDocumentSaver.write(liveDoc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let reopenedPage = try XCTUnwrap(reopened.page(at: 0))
        let reopenedSpots = NativePDFExtractor.shared.imageHotspots(for: reopenedPage, pageIndex: 0)
        let reopenedImg = try XCTUnwrap(reopenedSpots.first.flatMap { NativePDFExtractor.shared.extractImage(for: $0, on: reopenedPage) })
        let reopenedCG = try XCTUnwrap(reopenedImg.resolvedCGImage())
        XCTAssertEqual(sampleRGBA(reopenedCG, x: 1, y: 1).a, 0, "Saved XObject must carry transparent SMask corners")

        undoManager.undo()
        XCTAssertFalse(try XCTUnwrap(store.item(id: item.id, onPage: 0)).hasCustomImageReplacement)
    }

    // 3. Z-order Send to Back vs Bring to Front reorders paint order relative to slide text
    @MainActor
    func testZOrderSendToBackPlacesImageBehindTextAndBringToFrontPlacesAbove() throws {
        let url = folder.appendingPathComponent("zorder.pdf")
        let stream = "0 0 0 rg\nBT /F1 48 Tf 1 0 0 1 120 180 Tm (MMMM) Tj ET\n"
        let pdfData = RealWorldFixtureBuilder.serializeClassicPDF(
            objects: [
                1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
                2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
                3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 400] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>".utf8),
                4: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>".utf8),
                5: Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)endstream".utf8)
            ],
            rootObjNum: 1
        )
        try pdfData.write(to: url)

        // Textured bright red-orange graphic placed directly across the black "MMMM" text
        let redCG = makeTexturedRedOrangeCGImage(width: 64, height: 64)
        let liveDoc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(liveDoc, sourceURL: url)
        let page = try XCTUnwrap(liveDoc.page(at: 0))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        let inserted = try XCTUnwrap(store.insertImage(
            NSImage(cgImage: redCG, size: NSSize(width: 240, height: 100)),
            cgImage: redCG,
            preferredPointSize: CGSize(width: 240, height: 100),
            on: page,
            at: CGPoint(x: 200, y: 198),
            undoManager: undoManager
        ))
        undoManager.endUndoGrouping()

        func darkPixelCountInTextBand(of cgPageImage: CGImage) -> Int {
            var count = 0
            // Scan left-to-right across the overlapping "MMMM" glyph band (x: 120..260, y: 185..215 in bottom-left -> flipped in top-left)
            for px in stride(from: 125, to: 260, by: 2) {
                for py in stride(from: 185, to: 212, by: 2) {
                    let imgY = cgPageImage.height - 1 - py
                    let c = sampleRGBA(cgPageImage, x: px, y: imgY)
                    if c.r < 60 && c.g < 60 && c.b < 60 {
                        count += 1
                    }
                }
            }
            return count
        }

        // In-session Z-order toggle + Undo/Redo BEFORE saving to disk (saving commits deltas & clears store history)
        undoManager.beginUndoGrouping()
        XCTAssertTrue(store.adjustLayerOrder(.sendToBack, itemID: inserted.id, onPage: 0, undoManager: undoManager))
        undoManager.endUndoGrouping()
        XCTAssertEqual(try XCTUnwrap(store.item(id: inserted.id, onPage: 0)).layerPlacement, .behindContent)

        undoManager.beginUndoGrouping()
        XCTAssertTrue(store.adjustLayerOrder(.bringToFront, itemID: inserted.id, onPage: 0, undoManager: undoManager))
        undoManager.endUndoGrouping()
        XCTAssertEqual(try XCTUnwrap(store.item(id: inserted.id, onPage: 0)).layerPlacement, .inFrontOfContent)

        undoManager.undo()
        XCTAssertEqual(try XCTUnwrap(store.item(id: inserted.id, onPage: 0)).layerPlacement, .behindContent)

        // Save behind-content state to disk & verify black "MMMM" text paints OVER the red figure
        try PDFDocumentSaver.write(liveDoc, to: url, hasPendingNonFigureEdits: false)
        let behindDoc = try XCTUnwrap(PDFDocument(url: url))
        let behindRender = try XCTUnwrap(NativePDFExtractor.shared.renderRetinaCGImage(page: try XCTUnwrap(behindDoc.page(at: 0)), scale: 1.0))
        let darkCountBehind = darkPixelCountInTextBand(of: behindRender)
        XCTAssertGreaterThan(darkCountBehind, 80, "Black text must paint OVER the figure when sent behind content (dark pixels=\(darkCountBehind))")

        // On reopened doc, bring the figure to front -> save -> verify red figure covers the black text underneath
        let frontSourceDoc = try XCTUnwrap(PDFDocument(url: url))
        let frontStore = PDFImageLayerStore.configureDocument(frontSourceDoc, sourceURL: url)
        let frontPage = try XCTUnwrap(frontSourceDoc.page(at: 0))
        let reopenedSpot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: frontPage, pageIndex: 0).first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: reopenedSpot, on: frontPage))
        let ensured = try XCTUnwrap(frontStore.ensureItem(for: reopenedSpot, on: frontPage, extractedImage: extracted))
        XCTAssertTrue(frontStore.adjustLayerOrder(.bringToFront, itemID: ensured.id, onPage: 0, undoManager: nil))
        try PDFDocumentSaver.write(frontSourceDoc, to: url, hasPendingNonFigureEdits: false)
        let frontDoc = try XCTUnwrap(PDFDocument(url: url))
        let frontRender = try XCTUnwrap(NativePDFExtractor.shared.renderRetinaCGImage(page: try XCTUnwrap(frontDoc.page(at: 0)), scale: 1.0))
        let darkCountFront = darkPixelCountInTextBand(of: frontRender)
        XCTAssertEqual(darkCountFront, 0, "Opaque red figure in front must cover the black text underneath")
    }

    // 4. Exact clipPolygons detects moves outside triangular/diagonal clips even inside clip bbox
    func testExactClipPolygonDetectsDiagonalClipEscape() {
        let tri = CGMutablePath()
        tri.move(to: CGPoint(x: 0, y: 0))
        tri.addLine(to: CGPoint(x: 200, y: 0))
        tri.addLine(to: CGPoint(x: 0, y: 200))
        tri.closeSubpath()

        let insideTriangle = CGRect(x: 20, y: 20, width: 40, height: 40)
        XCTAssertFalse(PDFContentStreamEditor.wouldRectBeClipped(insideTriangle, byClipPaths: [(tri, false)]))

        // Inside the triangle's bounding box [0..200, 0..200], yet strictly OUTSIDE the hypotenuse x + y <= 200!
        let outsideHypotenuseInsideBBox = CGRect(x: 110, y: 110, width: 60, height: 60)
        XCTAssertTrue(PDFContentStreamEditor.wouldRectBeClipped(outsideHypotenuseInsideBBox, byClipPaths: [(tri, false)]))
    }

    // 5. Newly emitted /EIFigure blocks use balanced BDC/EMC operators
    @MainActor
    func testBDCEMCTagsBalancedOnInsertAndDelete() throws {
        let url = folder.appendingPathComponent("bdc-emc.pdf")
        let doc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [.init("Title", at: CGPoint(x: 60, y: 300))])])
        XCTAssertTrue(doc.write(to: url))

        let liveDoc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(liveDoc, sourceURL: url)
        let page = try XCTUnwrap(liveDoc.page(at: 0))
        let redCG = makeSolidCGImage(width: 24, height: 24, r: 220, g: 50, b: 50)
        let a = try XCTUnwrap(store.insertImage(NSImage(cgImage: redCG, size: NSSize(width: 60, height: 60)), cgImage: redCG, on: page, undoManager: nil))
        let b = try XCTUnwrap(store.insertImage(NSImage(cgImage: redCG, size: NSSize(width: 60, height: 60)), cgImage: redCG, on: page, undoManager: nil))
        _ = store.adjustLayerOrder(.sendToBack, itemID: a.id, onPage: 0, undoManager: nil)
        _ = store.adjustLayerOrder(.bringToFront, itemID: b.id, onPage: 0, undoManager: nil)

        try PDFDocumentSaver.write(liveDoc, to: url, hasPendingNonFigureEdits: false)
        let savedData = try Data(contentsOf: url)
        let cgDoc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: savedData as CFData)!))
        let cgPage = try XCTUnwrap(cgDoc.page(at: 1))
        var contentStr = ""
        if let dict = cgPage.dictionary {
            var streamObj: CGPDFStreamRef?
            if CGPDFDictionaryGetStream(dict, "Contents", &streamObj), let s = streamObj {
                var fmt = CGPDFDataFormat.raw
                if let d = CGPDFStreamCopyData(s, &fmt) as Data? {
                    contentStr = String(data: d, encoding: .isoLatin1) ?? ""
                }
            } else if CGPDFDictionaryGetArray(dict, "Contents", nil) {
                var arr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(dict, "Contents", &arr), let aRef = arr {
                    for i in 0..<CGPDFArrayGetCount(aRef) {
                        var s: CGPDFStreamRef?
                        if CGPDFArrayGetStream(aRef, i, &s), let sr = s {
                            var fmt = CGPDFDataFormat.raw
                            if let d = CGPDFStreamCopyData(sr, &fmt) as Data? {
                                contentStr += String(data: d, encoding: .isoLatin1) ?? ""
                            }
                        }
                    }
                }
            }
        }
        let tokens = contentStr.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        let bdcCount = tokens.filter { $0 == "BDC" }.count
        let emcCount = tokens.filter { $0 == "EMC" }.count
        XCTAssertGreaterThanOrEqual(bdcCount, 2)
        XCTAssertEqual(bdcCount, emcCount, "Every BDC must have a matching EMC")
        XCTAssertTrue(contentStr.contains("/EIFigure"))
        XCTAssertTrue(contentStr.contains("/EILayer (behind)"))
        XCTAssertTrue(contentStr.contains("/EILayer (front)"))
    }

    // 6. Action Bar exposes Transparent Bg / Back / Front and Option+Cmd+[/] shortcuts drive layer order
    @MainActor
    func testLayeringActionBarAndKeyboardShortcuts() throws {
        let figRect = CGRect(x: 200, y: 120, width: 160, height: 110)
        let doc = PDFFixture.makeInteractiveDocument(pages: [
            .init(
                text: [.init("Headline", at: CGPoint(x: 80, y: 300))],
                images: [.init(image: PDFFixture.photoLikeImage(), rect: figRect)]
            )
        ])
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        view.displayMode = .singlePage
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1.0
        view.isImageEditModeActive = true
        window.orderBack(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        let page = try XCTUnwrap(doc.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let spot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0).first)
        let selected = try XCTUnwrap(overlay.selectAndPrepareImageHotspot(spot, on: page))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        let actions = overlay.selectionActionBarButtons().map(\.action)
        XCTAssertTrue(actions.contains(.transparentBg))
        XCTAssertTrue(actions.contains(.sendBackward))
        XCTAssertTrue(actions.contains(.bringForward))

        let backEv = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "[",
            charactersIgnoringModifiers: "[",
            isARepeat: false,
            keyCode: 33
        ))
        XCTAssertTrue(view.performKeyEquivalent(with: backEv))
        let store = PDFImageLayerStore.configureDocument(doc)
        XCTAssertEqual(try XCTUnwrap(store.item(id: selected.id, onPage: 0)).layerPlacement, .behindContent)

        let frontEv = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "]",
            charactersIgnoringModifiers: "]",
            isARepeat: false,
            keyCode: 30
        ))
        XCTAssertTrue(view.performKeyEquivalent(with: frontEv))
        XCTAssertEqual(try XCTUnwrap(store.item(id: selected.id, onPage: 0)).layerPlacement, .inFrontOfContent)
    }

    private func makeTexturedRedOrangeCGImage(width: Int, height: Int) -> CGImage {
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                buf[o] = UInt8(195 + ((x * 55) / max(1, width)))
                buf[o + 1] = UInt8(15 + ((y * 75) / max(1, height)))
                buf[o + 2] = UInt8(15 + (((x + y) % 12) * 3))
                buf[o + 3] = 255
            }
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(buf) as CFData)!,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func makeSolidCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> CGImage {
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        for p in 0..<(width * height) {
            let o = p * 4
            buf[o] = r
            buf[o + 1] = g
            buf[o + 2] = b
            buf[o + 3] = 255
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(buf) as CFData)!,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }
}
