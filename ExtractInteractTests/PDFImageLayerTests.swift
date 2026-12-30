import AppKit
import PDFKit
import XCTest
import zlib
@testable import ExtractInteract

/// End-to-end regression tests for the True Image-Layer architecture:
/// 1. Colored backgrounds & overlapping images with zero white-out masks
/// 2. Escaping enclosing slide-margin clip frames (`drawCount > 1`) while preserving tight single-figure crop clips
/// 3. Nested `/Form` XObjects & repeated moves producing flat `q ... cm ... Q` wrappers across Undo/Redo
/// 4. Paired `SMask` drop-shadows moving & deleting together with their primary figure
/// 5. Live vacated-spot exclusion + `NativePDFPage.liveRevision` invalidation
@MainActor
final class PDFImageLayerTests: XCTestCase {

    // MARK: - Helpers

    private func renderRGBA(page: PDFPage, size: CGSize = PDFFixture.slideSize) throws -> [UInt8] {
        let w = Int(size.width)
        let h = Int(size.height)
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
        return rgba
    }

    private func pixel(_ rgba: [UInt8], width: Int, height: Int = Int(PDFFixture.slideSize.height), x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let row = height - 1 - y
        let off = (row * width + x) * 4
        return (rgba[off], rgba[off + 1], rgba[off + 2])
    }

    private func buildPDF(objects: [Int: Data], rootObj: Int = 1) -> Data {
        var out = Data("%PDF-1.4\n".utf8)
        let maxObj = objects.keys.max() ?? 1
        var offsets = [Int](repeating: 0, count: maxObj + 1)
        for num in 1...maxObj {
            offsets[num] = out.count
            out.append(Data("\(num) 0 obj\n".utf8))
            if let body = objects[num] {
                out.append(body)
            } else {
                out.append(Data("null".utf8))
            }
            out.append(Data("\nendobj\n".utf8))
        }
        let xrefPos = out.count
        var xref = "xref\n0 \(maxObj + 1)\n0000000000 65535 f \n"
        for num in 1...maxObj {
            xref += String(format: "%010d 00000 n \n", offsets[num])
        }
        xref += "trailer\n<< /Size \(maxObj + 1) /Root \(rootObj) 0 R >>\nstartxref\n\(xrefPos)\n%%EOF\n"
        out.append(Data(xref.utf8))
        return out
    }

    private func makeSolidImageObject(width: Int = 16, height: Int = 16, r: UInt8, g: UInt8, b: UInt8, smaskObj: Int? = nil) -> Data {
        var pixels = Data(capacity: width * height * 3)
        for _ in 0..<(width * height) {
            pixels.append(r)
            pixels.append(g)
            pixels.append(b)
        }
        let smaskEntry = smaskObj.map { " /SMask \($0) 0 R" } ?? ""
        var data = Data("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceRGB /BitsPerComponent 8\(smaskEntry) /Length \(pixels.count) >>\nstream\n".utf8)
        data.append(pixels)
        data.append(Data("\nendstream".utf8))
        return data
    }

    private func makePhotoImageObject(width: Int = 16, height: Int = 16) -> Data {
        var pixels = Data(capacity: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                pixels.append(UInt8((x * 240) / max(1, width - 1)))
                pixels.append(UInt8((y * 220) / max(1, height - 1)))
                pixels.append(((x + y) % 2 == 0) ? 210 : 30)
            }
        }
        var data = Data("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length \(pixels.count) >>\nstream\n".utf8)
        data.append(pixels)
        data.append(Data("\nendstream".utf8))
        return data
    }

    private func makeSoftShadowMaskObject(width: Int = 16, height: Int = 16) -> Data {
        var pixels = Data(capacity: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let isBorder = (x == 0 || y == 0 || x == width - 1 || y == height - 1)
                pixels.append(isBorder ? 0 : 180)
            }
        }
        var data = Data("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceGray /BitsPerComponent 8 /Length \(pixels.count) >>\nstream\n".utf8)
        data.append(pixels)
        data.append(Data("\nendstream".utf8))
        return data
    }

    // MARK: - 1. Zero White Mask on Colored Background & Overlapping Figure

    func testImageMoveOnColoredBackgroundAndOverlapLeavesZeroWhiteHoleAndExposesUnderlyingContent() throws {
        // Blue background (30, 80, 200) across entire slide; green /Im1 behind red /Im2 which partially overlaps /Im1.
        let stream = """
        q 0.12 0.31 0.78 rg 0 0 720 405 re f Q
        q 140 0 0 120 180 140 cm /Im1 Do Q
        q 160 0 0 120 90 140 cm /Im2 Do Q
        """
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /Im1 4 0 R /Im2 5 0 R >> >> /Contents 6 0 R >>".utf8),
            4: makeSolidImageObject(r: 20, g: 200, b: 60),
            5: makeSolidImageObject(r: 220, g: 20, b: 20),
            6: Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8)
        ]

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ColoredOverlap-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try buildPDF(objects: objects).write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let spots = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        let redSpot = try XCTUnwrap(spots.first { $0.imageName == "Im2" })
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: redSpot, on: page))
        let item = try XCTUnwrap(store.ensureItem(for: redSpot, on: page, extractedImage: extracted))

        // Move red /Im2 away to the right so both blue background and the overlapped left part of green /Im1 are uncovered.
        let movedRect = CGRect(x: 470, y: 140, width: 160, height: 120)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        XCTAssertTrue(page.annotations.isEmpty, "Image move must never add annotations/white masks")

        // Verify live NativePDFPage pixels (before saving to disk)
        let liveRGBA = try renderRGBA(page: page)
        let oldNonOverlap = pixel(liveRGBA, width: 720, x: 130, y: 200)
        XCTAssertLessThan(oldNonOverlap.r, 60, "Vacated area over blue slide must expose blue, never a white hole")
        XCTAssertGreaterThan(oldNonOverlap.b, 170)

        let uncoveredGreen = pixel(liveRGBA, width: 720, x: 215, y: 200)
        XCTAssertGreaterThan(uncoveredGreen.g, 165, "Vacated overlap must cleanly reveal underlying green image")
        XCTAssertLessThan(uncoveredGreen.r, 60)

        let movedRed = pixel(liveRGBA, width: 720, x: 550, y: 200)
        XCTAssertGreaterThan(movedRed.r, 185)
        XCTAssertLessThan(movedRed.g, 60)

        // Save incrementally and verify reopened document matches pixel-for-pixel
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let savedPage = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertTrue(savedPage.annotations.isEmpty)
        let savedRGBA = try renderRGBA(page: savedPage)
        XCTAssertLessThan(pixel(savedRGBA, width: 720, x: 130, y: 200).r, 60)
        XCTAssertGreaterThan(pixel(savedRGBA, width: 720, x: 215, y: 200).g, 165)
        XCTAssertGreaterThan(pixel(savedRGBA, width: 720, x: 550, y: 200).r, 185)
    }

    // MARK: - 2. Enclosing Slide-Margin Clip Escape vs Tight Crop Preservation

    func testEscapingEnclosingOuterClipPreventsRightHalfSliceWhileTightSingleFigureCropStaysClipped() throws {
        // Simulates Page 115 / Page 107 outer slide frame: `q 72 72 280 260 re W n` encloses BOTH text and `/Im1`!
        let outerClipStream = """
        q
        72 72 280 260 re W n
        BT /F1 14 Tf 80 300 Td (Header) Tj ET
        q 160 0 0 120 120 120 cm /Im1 Do Q
        Q
        """
        // Page 2 wraps a single `/Im2` in a tight half-crop clip `140 120 80 120 re W n` (crops right 80pt of 160pt image).
        let tightCropStream = """
        q
        140 120 80 120 re W n
        160 0 0 120 140 120 cm
        /Im2 Do
        Q
        """
        let fontObj = Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".utf8)
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 7 0 R >> /XObject << /Im1 5 0 R >> >> /Contents 8 0 R >>".utf8),
            4: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /Im2 6 0 R >> >> /Contents 9 0 R >>".utf8),
            5: makeSolidImageObject(r: 220, g: 30, b: 30),
            6: makeSolidImageObject(r: 30, g: 80, b: 220),
            7: fontObj,
            8: Data("<< /Length \(outerClipStream.utf8.count) >>\nstream\n\(outerClipStream)\nendstream".utf8),
            9: Data("<< /Length \(tightCropStream.utf8.count) >>\nstream\n\(tightCropStream)\nendstream".utf8)
        ]

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ClipEscape-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try buildPDF(objects: objects).write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)

        // Page 1: Move /Im1 far right to x = [300, 460], crossing past outer clip right wall x = 352!
        let p0 = try XCTUnwrap(doc.page(at: 0))
        let spot0 = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: p0, pageIndex: 0).first)
        let item0 = try XCTUnwrap(store.ensureItem(for: spot0, on: p0, extractedImage: try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot0, on: p0))))
        store.commitMoveOrResize(itemID: item0.id, onPage: 0, from: item0.rect, to: CGRect(x: 300, y: 120, width: 160, height: 120), undoManager: nil)

        // Page 2: Move tight-cropped 80pt-wide figure to [400, 480] — its clip must translate too so [485, 560] remains unrendered!
        let p1 = try XCTUnwrap(doc.page(at: 1))
        let spot1 = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: p1, pageIndex: 1).first)
        XCTAssertEqual(spot1.pdfRect(in: p1.bounds(for: .mediaBox)).width, 80, accuracy: 1.5, "Scanner must report tight clipped width (80pt)")
        let item1 = try XCTUnwrap(store.ensureItem(for: spot1, on: p1, extractedImage: try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot1, on: p1))))
        store.commitMoveOrResize(itemID: item1.id, onPage: 1, from: item1.rect, to: CGRect(x: 400, y: 120, width: 80, height: 120), undoManager: nil)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))

        // Verify Page 1 escaped outer clip so right half (x = 420 > 352) renders solid red!
        let savedP0 = try XCTUnwrap(reopened.page(at: 0))
        let rgba0 = try renderRGBA(page: savedP0)
        let rightHalf = pixel(rgba0, width: 720, x: 420, y: 180)
        XCTAssertGreaterThan(rightHalf.r, 185, "Escaped outer clip must not slice off right half of moved figure")
        XCTAssertLessThan(rightHalf.g, 60)

        // Verify Page 2 preserved tight single-figure crop clip at x = [400, 480]
        let savedP1 = try XCTUnwrap(reopened.page(at: 1))
        let rgba1 = try renderRGBA(page: savedP1)
        let croppedInside = pixel(rgba1, width: 720, x: 440, y: 180)
        XCTAssertGreaterThan(croppedInside.b, 185)
        let clippedOutside = pixel(rgba1, width: 720, x: 520, y: 180)
        XCTAssertGreaterThan(clippedOutside.r, 235, "Tight single-figure crop clip must keep uncropped portion hidden")
    }

    // MARK: - 3. Nested Form XObject + Flat CTM Across Multi-Moves & Undo/Redo

    func testNestedFormXObjectAlignsBoundsAndKeepsFlatCTMAcrossMultipleMovesAndUndoRedo() throws {
        // Outer page applies `1 0 0 1 20 15 cm /Fm1 Do`, `/Fm1` has `/Matrix [0.5 0 0 0.5 10 20]` and draws `240 0 0 180 40 40 cm /Im1 Do`.
        // Effective bottom-left: x = 20 + (0.5 * 40 + 10) = 50; y = 15 + (0.5 * 40 + 20) = 55; width = 120, height = 90.
        let pageStream = "q 1 0 0 1 20 15 cm /Fm1 Do Q\n"
        let formStream = "q 240 0 0 180 40 40 cm /Im1 Do Q\n"
        let formObj = Data("<< /Type /XObject /Subtype /Form /FormType 1 /BBox [0 0 400 300] /Matrix [0.5 0 0 0.5 10 20] /Resources << /XObject << /Im1 5 0 R >> >> /Length \(formStream.utf8.count) >>\nstream\n\(formStream)\nendstream".utf8)
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /Fm1 4 0 R >> >> /Contents 6 0 R >>".utf8),
            4: formObj,
            5: makeSolidImageObject(r: 20, g: 130, b: 210),
            6: Data("<< /Length \(pageStream.utf8.count) >>\nstream\n\(pageStream)\nendstream".utf8)
        ]

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("NestedForm-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try buildPDF(objects: objects).write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let spots = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(spots.count, 1)
        let spot = spots[0]
        let detected = spot.pdfRect(in: page.bounds(for: .mediaBox))
        XCTAssertEqual(detected.minX, 50, accuracy: 0.5)
        XCTAssertEqual(detected.minY, 55, accuracy: 0.5)
        XCTAssertEqual(detected.width, 120, accuracy: 0.5)
        XCTAssertEqual(detected.height, 90, accuracy: 0.5)

        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page, extractedImage: extracted))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        let pos1 = CGRect(x: 200, y: 100, width: 120, height: 90)
        let pos2 = CGRect(x: 380, y: 150, width: 150, height: 112)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: pos1, undoManager: undoManager)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: pos1, to: pos2, undoManager: undoManager)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let savedAfterMoves = try XCTUnwrap(PDFDocument(url: url))
        let scannedAfterMoves = PDFImageScanner().scan(pageRef: savedAfterMoves.page(at: 0)!.pageRef!)
        XCTAssertEqual(scannedAfterMoves.count, 1)
        XCTAssertEqual(scannedAfterMoves[0].rect.minX, pos2.minX, accuracy: 1.0)
        XCTAssertEqual(scannedAfterMoves[0].rect.minY, pos2.minY, accuracy: 1.0)
        XCTAssertEqual(scannedAfterMoves[0].rect.width, pos2.width, accuracy: 1.0)

        // Undo twice back to original nested Form position and save incrementally again
        undoManager.undo()
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect.minX ?? -1, pos1.minX, accuracy: 0.5)
        undoManager.undo()
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect.minX ?? -1, 50, accuracy: 0.5)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let savedAfterUndo = try XCTUnwrap(PDFDocument(url: url))
        let scannedAfterUndo = PDFImageScanner().scan(pageRef: savedAfterUndo.page(at: 0)!.pageRef!)
        XCTAssertEqual(scannedAfterUndo.count, 1)
        XCTAssertEqual(scannedAfterUndo[0].rect.minX, 50, accuracy: 0.5)
        XCTAssertEqual(scannedAfterUndo[0].rect.minY, 55, accuracy: 0.5)
    }

    // MARK: - 4. Paired SMask Drop-Shadow Grouped Move & Delete

    func testPairedSMaskDropShadowMovesAndDeletesTogetherWithPrimaryFigure() throws {
        // /ImSh is an offset low-variance gray shadow (x + 5, y - 5) with SMask drawn right behind /ImPhoto.
        let stream = """
        q 160 0 0 120 105 135 cm /ImSh Do Q
        q 160 0 0 120 100 140 cm /ImPhoto Do Q
        """
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /ImSh 4 0 R /ImPhoto 6 0 R >> >> /Contents 7 0 R >>".utf8),
            4: makeSolidImageObject(r: 90, g: 90, b: 90, smaskObj: 5),
            5: makeSoftShadowMaskObject(),
            6: makePhotoImageObject(),
            7: Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8)
        ]

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ShadowPair-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try buildPDF(objects: objects).write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let spots = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(spots.count, 1, "Paired SMask shadow must fold into the primary figure hotspot")
        let photoSpot = spots[0]
        XCTAssertEqual(photoSpot.pairedShadowNames, ["ImSh"])

        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: photoSpot, on: page))
        let item = try XCTUnwrap(store.ensureItem(for: photoSpot, on: page, extractedImage: extracted))
        let movedRect = CGRect(x: 420, y: 140, width: 160, height: 120)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let afterMoveDoc = try XCTUnwrap(PDFDocument(url: url))
        let scannedMove = PDFImageScanner().scan(pageRef: afterMoveDoc.page(at: 0)!.pageRef!)
        let movedSh = try XCTUnwrap(scannedMove.first { $0.name == "ImSh" })
        XCTAssertEqual(movedSh.rect.minX, 425, accuracy: 1.5, "Paired drop shadow must move by exact delta alongside primary photo")

        // Also check nothing remains at the old shadow protrusion x = 262
        let liveAfterMoveRGBA = try renderRGBA(page: page)
        let oldShadowProtrusion = pixel(liveAfterMoveRGBA, width: 720, x: 262, y: 140)
        XCTAssertGreaterThan(oldShadowProtrusion.r, 240, "Old shadow edge must not stick out after move")

        // Delete primary figure and verify paired shadow deletes cleanly too
        store.deleteItemOrHotspot(itemID: item.id, hotspot: photoSpot, on: page, undoManager: nil)
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let afterDeleteDoc = try XCTUnwrap(PDFDocument(url: url))
        let scannedDelete = PDFImageScanner().scan(pageRef: afterDeleteDoc.page(at: 0)!.pageRef!)
        XCTAssertTrue(scannedDelete.isEmpty, "Deleting primary figure must also remove paired SMask shadow")
    }

    // MARK: - 5. Vacated Old Spot Hit-Testing & Live Revision Tracking

    func testVacatedOldSpotCannotReappearOnHitTestAndLiveRevisionIncrements() throws {
        let origRect = CGRect(x: 80, y: 120, width: 150, height: 100)
        let doc = PDFFixture.makeInteractiveDocument(pages: [
            .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: origRect)])
        ])
        let store = PDFImageLayerStore.configureDocument(doc)
        let page = try XCTUnwrap(doc.page(at: 0))

        let spots = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        let spot = try XCTUnwrap(spots.first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page, extractedImage: extracted))

        let rev0 = NativePDFPage.liveRevision(for: page)
        let movedRect = CGRect(x: 420, y: 120, width: 150, height: 100)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)
        let rev1 = NativePDFPage.liveRevision(for: page)
        XCTAssertGreaterThan(rev1, rev0, "Loupe cache depends on liveRevision incrementing after image move")

        // Hit-testing old vacated position must return nil, while new position returns the moved item
        XCTAssertNil(store.item(at: CGPoint(x: origRect.midX, y: origRect.midY), on: page))
        XCTAssertEqual(store.item(at: CGPoint(x: movedRect.midX, y: movedRect.midY), on: page)?.id, item.id)

        // Live hotspots must contain ONLY the moved spot (never the vacated old spot)
        let liveSpots = store.liveImageHotspots(on: page, pageIndex: 0, baseHotspots: spots)
        XCTAssertEqual(liveSpots.count, 1)
        let liveRect = liveSpots[0].pdfRect(in: page.bounds(for: .mediaBox))
        XCTAssertEqual(liveRect.minX, movedRect.minX, accuracy: 0.5)
    }

    // MARK: - 6. Zero-Copy Pre-Warm Cache, Uncompressed Preview vs Flate Save, & Async Drag Lifecycle

    func testPrewarmDocumentCacheAndZeroCopyPreviewVsFlateDiskSave() throws {
        let origRect = CGRect(x: 90, y: 140, width: 160, height: 110)
        let movedRect = CGRect(x: 340, y: 140, width: 160, height: 110)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_prewarm_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [
            .init(images: []),
            .init(images: []),
            .init(images: []),
            .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: origRect)]),
            .init(images: []),
            .init(images: [])
        ])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let baseData = try Data(contentsOf: url, options: .mappedIfSafe)
        let cacheHandle = PDFContentStreamEditor.documentCache(for: doc)

        // Pre-warm structure & page 3 off the main thread
        let exp = expectation(description: "off-main prewarm finishes")
        DispatchQueue.global(qos: .userInitiated).async {
            PDFContentStreamEditor.prewarmDocumentCache(
                baseData: baseData,
                pageIndices: [3],
                cacheHandle: cacheHandle
            )
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)

        XCTAssertTrue(PDFContentStreamEditor.hasBaseline(for: doc, pageIndex: 3))

        let targetPage = try XCTUnwrap(doc.page(at: 3))
        let spot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: targetPage, pageIndex: 3).first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: targetPage))
        let cg = PDFAnnotationEngine.fullResolutionCGImage(from: extracted)

        let plan = PDFContentStreamEditor.PageEditPlan(
            deletes: [],
            moves: [.init(
                origRect: origRect,
                newRect: movedRect,
                imageName: spot.imageName,
                sliceNames: spot.sliceNames,
                sliceRects: spot.sliceRects,
                pairedShadowNames: spot.pairedShadowNames,
                pairedShadowRects: spot.pairedShadowRects,
                drawIndex: spot.drawIndex,
                formPath: spot.formPath,
                isVectorGraphic: false,
                fallbackCGImage: cg,
                fallbackMaskColor: .white
            )],
            inserts: []
        )

        // Memory-only live preview patch skips FlateDecode for zero-latency preview rendering
        let patch = try XCTUnwrap(PDFContentStreamEditor.buildLivePreviewPatch(
            editsByPage: [3: plan],
            againstBaseData: baseData,
            baselineOwner: doc,
            cacheHandle: cacheHandle
        ))
        XCTAssertEqual(patch.totalPageCount, 6)
        let tailStr = String(data: patch.tailData, encoding: .isoLatin1) ?? ""
        XCTAssertFalse(tailStr.contains("/Filter /FlateDecode"), "In-memory live preview patch must skip Flate compression")

        // Disk incremental save still Flate-compresses stream and produces exact reopened layout
        XCTAssertTrue(PDFContentStreamEditor.applyIncrementalUpdates(
            editsByPage: [3: plan],
            toFileAt: url,
            baselineOwner: doc
        ))
        let reloaded = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(reloaded.pageCount, 6)
        let reloadedPage = try XCTUnwrap(reloaded.page(at: 3))
        let reloadedScanned = PDFImageScanner().scan(pageRef: try XCTUnwrap(reloadedPage.pageRef))
        XCTAssertEqual(reloadedScanned.count, 1)
        XCTAssertEqual(reloadedScanned[0].rect.minX, movedRect.minX, accuracy: 0.75)
    }

    func testAsyncInteractiveHideNoOpClickRestoreAndCommitMove() throws {
        let origRect = CGRect(x: 100, y: 120, width: 140, height: 90)
        let movedRect = CGRect(x: 380, y: 120, width: 140, height: 90)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_async_drag_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [
            .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: origRect)])
        ])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let spot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0).first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page, extractedImage: extracted))

        let preClick = try XCTUnwrap(store.capturePreDragLivePageState(onPage: 0))
        var hideApplied = false
        store.setInteractiveDragHiddenInteractive(true, itemID: item.id, onPage: 0) {
            hideApplied = true
        }
        let hideDeadline = Date().addingTimeInterval(1.0)
        while !hideApplied && Date() < hideDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(hideApplied)
        XCTAssertTrue(store.hasHiddenDragItem(onPage: 0))

        // No-op click release must restore pre-click state and clear hiddenDuringDrag synchronously
        let needsHandoff = store.restoreAfterNoOpClick(
            itemID: item.id,
            onPage: 0,
            preClickSnapshot: preClick.snapshot,
            expectedCommittedRevision: preClick.committedRevision
        )
        XCTAssertTrue(needsHandoff)
        XCTAssertFalse(store.hasHiddenDragItem(onPage: 0))
        XCTAssertEqual(NativePDFPage.liveRevision(for: page), preClick.committedRevision)

        // Real interactive commit must update rect + Undo + apply live page asynchronously
        let um = UndoManager()
        var commitApplied = false
        store.commitMoveOrResizeInteractive(
            itemID: item.id,
            onPage: 0,
            from: origRect,
            to: movedRect,
            undoManager: um
        ) {
            commitApplied = true
        }
        XCTAssertEqual(store.item(id: item.id, onPage: 0)?.rect.minX ?? -1, movedRect.minX, accuracy: 0.5)
        let commitDeadline = Date().addingTimeInterval(1.0)
        while !commitApplied && Date() < commitDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(commitApplied)
        XCTAssertGreaterThan(NativePDFPage.liveRevision(for: page), 0)
        XCTAssertTrue(um.canUndo)
    }

    func testPerRegionRenderTokenCoverageRequiresAllQuadrantsAndDetectsStaleTile() throws {
        let origRect = CGRect(x: 120, y: 80, width: 420, height: 220)
        let data = PDFFixture.makeData(
            pageSize: CGSize(width: 720, height: 405),
            pages: [.init(
                text: [.init("Top text", at: CGPoint(x: 40, y: 360))],
                images: [.init(image: PDFFixture.photoLikeImage(), rect: origRect)]
            )]
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_region_tokens_\(UUID().uuidString).pdf")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let delegate = NativePDFDocumentDelegate()
        doc.delegate = delegate
        defer { _ = delegate }
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let spot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0).first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page, extractedImage: extracted))

        // Commit move so a live patched token is active on NativePDFPage.
        let newRect = CGRect(x: 180, y: 90, width: 420, height: 220)
        var commitApplied = false
        store.commitMoveOrResizeInteractive(
            itemID: item.id,
            onPage: 0,
            from: origRect,
            to: newRect,
            undoManager: nil
        ) {
            commitApplied = true
        }
        let deadline = Date().addingTimeInterval(1.0)
        while !commitApplied && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(commitApplied)

        let targetToken = NativePDFPage.currentRenderToken(for: page)
        let dirtyUnion = origRect.union(newRect)

        func drawClippedTile(_ clipRect: CGRect) throws {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = try XCTUnwrap(CGContext(
                data: nil,
                width: 720,
                height: 405,
                bitsPerComponent: 8,
                bytesPerRow: 720 * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.clip(to: clipRect)
            page.draw(with: .mediaBox, to: ctx)
        }

        // Drawing only the left quadrant must NOT satisfy full-figure region coverage, even though scalar lastRenderedToken >= targetToken.
        try drawClippedTile(CGRect(x: 0, y: 0, width: 320, height: 405))
        XCTAssertEqual(NativePDFPage.lastRenderedToken(for: page), targetToken)
        XCTAssertFalse(
            NativePDFPage.hasRenderedRegion(covering: dirtyUnion, atLeastToken: targetToken, for: page),
            "Partial left-tile draw must not mark right quadrants ready"
        )

        // Drawing the right half completes coverage across the whole dirtyUnion.
        try drawClippedTile(CGRect(x: 320, y: 0, width: 400, height: 405))
        XCTAssertTrue(
            NativePDFPage.hasRenderedRegion(covering: dirtyUnion, atLeastToken: targetToken, for: page),
            "Full coverage must report true once all quadrants draw targetToken"
        )

        // Advance to a newer token; old-covered quadrants must detect stale state until redrawn.
        let staleToken = targetToken
        var secondCommit = false
        store.commitMoveOrResizeInteractive(
            itemID: item.id,
            onPage: 0,
            from: newRect,
            to: origRect,
            undoManager: nil
        ) {
            secondCommit = true
        }
        let deadline2 = Date().addingTimeInterval(1.0)
        while !secondCommit && Date() < deadline2 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(secondCommit)
        let nextToken = NativePDFPage.currentRenderToken(for: page)
        XCTAssertGreaterThan(nextToken, staleToken)
        XCTAssertTrue(NativePDFPage.hasStaleDraw(below: nextToken, intersecting: dirtyUnion, for: page))
        XCTAssertFalse(NativePDFPage.hasRenderedRegion(covering: dirtyUnion, atLeastToken: nextToken, for: page))

        try drawClippedTile(CGRect(x: 0, y: 0, width: 720, height: 405))
        XCTAssertFalse(NativePDFPage.hasStaleDraw(below: nextToken, intersecting: dirtyUnion, for: page))
        XCTAssertTrue(NativePDFPage.hasRenderedRegion(covering: dirtyUnion, atLeastToken: nextToken, for: page))
    }

    func testPNGAndTIFFPredictorsDecodeAccurately() throws {
        // 3 rows x 4 columns (1 byte per pixel) using PNG filters: None (0), Sub (1), Up (2), Average (3), Paeth (4)
        // Expected decoded rows:
        // Row 0: [10, 20, 30, 40] -> Sub(1): [1, 10, 10, 10, 10]
        // Row 1: [15, 25, 35, 45] -> Up(2):  [2, 5, 5, 5, 5]
        // Row 2: [20, 30, 40, 50] -> Avg(3): left=[0,20,30,40], up=[15,25,35,45], avg=[7,22,32,42] -> raw=[13,8,8,8]
        // Row 3: [25, 35, 45, 55] -> Paeth(4):
        //   col0: a=0, b=20, c=0 -> p=20 -> pr=20 -> raw=5
        //   col1: a=25, b=30, c=20 -> p=35 -> pa=10,pb=5,pc=15 -> pr=30 -> raw=5
        //   col2: a=35, b=40, c=30 -> p=45 -> pr=40 -> raw=5
        //   col3: a=45, b=50, c=40 -> p=55 -> pr=50 -> raw=5
        let pngEncoded = Data([
            1, 10, 10, 10, 10,
            2, 5, 5, 5, 5,
            3, 13, 8, 8, 8,
            4, 5, 5, 5, 5
        ])
        let pngDecoded = try XCTUnwrap(PDFContentStreamEditor.undoPNGPredictor(pngEncoded, columns: 4, colors: 1, bitsPerComponent: 8))
        XCTAssertEqual(Array(pngDecoded), [
            10, 20, 30, 40,
            15, 25, 35, 45,
            20, 30, 40, 50,
            25, 35, 45, 55
        ])

        // TIFF Predictor 2 (horizontal differencing, 3 columns x 1 color)
        let tiffEncoded = Data([10, 5, 7, 100, 10, 20])
        let tiffDecoded = try XCTUnwrap(PDFContentStreamEditor.undoTIFFPredictor2(tiffEncoded, columns: 3, colors: 1, bitsPerComponent: 8))
        XCTAssertEqual(Array(tiffDecoded), [10, 15, 22, 100, 110, 130])
    }

    func testDuplicateAndCrossPageTransferPreserveFullPixelsAndUndoAtomically() throws {
        let origRect = CGRect(x: 100, y: 120, width: 160, height: 110)
        let photo = PDFFixture.photoLikeImage(width: 480, height: 330)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_dup_transfer_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [
            .init(images: [.init(image: photo, rect: origRect)]),
            .init(text: [.init("Destination slide", at: CGPoint(x: 60, y: 320))])
        ])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page0 = try XCTUnwrap(doc.page(at: 0))
        let spot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page0, pageIndex: 0).first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page0))
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page0, extractedImage: extracted))

        let um = UndoManager()
        um.groupsByEvent = false
        // 1. Duplicate on Page 0 -> cascades (+18, -18) and preserves full 480x330 native pixels
        let dup = try XCTUnwrap(store.duplicateItem(id: item.id, onPage: 0, undoManager: um))
        XCTAssertEqual(dup.rect.minX, origRect.minX + 18, accuracy: 0.5)
        XCTAssertEqual(dup.rect.minY, origRect.minY - 18, accuracy: 0.5)
        XCTAssertEqual(dup.rect.size.width, origRect.width, accuracy: 0.5)
        XCTAssertEqual(dup.cgImage?.width, 480)
        XCTAssertEqual(dup.cgImage?.height, 330)

        // 2. Transfer duplicated figure from Page 0 to Page 1 -> atomically updates both pages
        let dstRect = CGRect(x: 240, y: 140, width: 160, height: 110)
        let transferred = try XCTUnwrap(store.transferItem(id: dup.id, fromPage: 0, toPage: 1, targetRect: dstRect, undoManager: um))
        XCTAssertEqual(transferred.pageIndex, 1)
        XCTAssertNil(store.item(id: dup.id, onPage: 0))
        XCTAssertNotNil(store.item(id: transferred.id, onPage: 1))
        XCTAssertEqual(transferred.cgImage?.width, 480)

        // 3. Save incrementally and verify disk round-trip has 1 image on Page 0 and 1 image on Page 1
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let p0Imgs = PDFImageScanner().scan(pageRef: try XCTUnwrap(reopened.page(at: 0)?.pageRef))
        let p1Imgs = PDFImageScanner().scan(pageRef: try XCTUnwrap(reopened.page(at: 1)?.pageRef))
        XCTAssertEqual(p0Imgs.count, 1)
        XCTAssertEqual(p1Imgs.count, 1)
        XCTAssertEqual(p1Imgs[0].rawWidth, 480)
        XCTAssertEqual(p1Imgs[0].rect.minX, 240, accuracy: 1.0)

        // 4. First Undo atomically reverses the cross-page transfer back to Page 0
        um.undo()
        XCTAssertNotNil(store.item(id: dup.id, onPage: 0))
        XCTAssertNil(store.item(id: transferred.id, onPage: 1))

        // 5. Second Undo removes the duplicate cleanly
        um.undo()
        XCTAssertNil(store.item(id: dup.id, onPage: 0))
        XCTAssertNotNil(store.item(id: item.id, onPage: 0))
    }

    func testRealContentStreamTextEditReplacesPDFTextWithZeroWhiteOutAndUndoesCleanly() throws {
        // Reproduces Screenshot 2 slide layout: editing native PDF text must strip the original text
        // from the PDF content stream and emit real transparent PDF text with ZERO FreeText white-out masks.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_real_text_edit_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Testicular tumors are common neoplasms of older intact male dogs", at: CGPoint(x: 60, y: 310), fontSize: 15),
            .init("incidentally during routine examination.", at: CGPoint(x: 60, y: 265), fontSize: 15),
            .init("Main Types of Testicular Tumors", at: CGPoint(x: 60, y: 195), fontSize: 16)
        ])])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let lineSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 110, y: 270)))
        let lineRect = lineSel.bounds(for: page)
        XCTAssertTrue((lineSel.string ?? "").contains("incidentally"))

        let um = UndoManager()
        um.groupsByEvent = false

        let initAttr = NSAttributedString(string: "incidentally during routine examination.", attributes: [
            .font: NSFont.systemFont(ofSize: 15),
            .foregroundColor: NSColor.black
        ])
        let textItem = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: initAttr,
            on: page,
            sampledBackgroundColor: .white
        ))

        let newAttr = NSMutableAttributedString(string: "found ", attributes: [
            .font: PDFAnnotationEngine.makeFont(baseFont: nil, size: 15, isBold: true, isItalic: false),
            .foregroundColor: NSColor.black
        ])
        newAttr.append(NSAttributedString(string: "during routine exam!", attributes: [
            .font: PDFAnnotationEngine.makeFont(baseFont: nil, size: 15, isBold: false, isItalic: false),
            .foregroundColor: NSColor.black
        ]))
        let runs: [PDFStyledTextRun] = [
            PDFStyledTextRun(text: "found ", x: lineRect.minX, baselineY: lineRect.minY + 3, fontSize: 15, isBold: true, isItalic: false, color: .black),
            PDFStyledTextRun(text: "during routine exam!", x: lineRect.minX + 46, baselineY: lineRect.minY + 3, fontSize: 15, isBold: false, isItalic: false, color: .black)
        ]

        store.commitTextEdit(
            id: textItem.id,
            onPage: 0,
            attributedText: newAttr,
            runs: runs,
            newRect: lineRect,
            isDeleted: false,
            undoManager: um
        )

        XCTAssertTrue(page.annotations.isEmpty, "Real PDF text editing must NOT add fake white-out FreeText annotations")

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let rPage = try XCTUnwrap(reopened.page(at: 0))
        let rText = rPage.string ?? ""
        XCTAssertTrue(rPage.annotations.isEmpty, "Saved PDF must have zero FreeText sticker annotations")
        XCTAssertFalse(rText.contains("incidentally"), "Original edited line must be genuinely removed from PDF content stream")
        XCTAssertTrue(rText.contains("found"), "Replacement bold run must exist in saved PDF content stream")
        XCTAssertTrue(rText.contains("during routine exam!"), "Replacement regular run must exist in saved PDF content stream")
        XCTAssertTrue(rText.contains("Testicular tumors"), "Line above must remain completely untouched")
        XCTAssertTrue(rText.contains("Main Types of Testicular Tumors"), "Line below must remain completely untouched")

        // Undo must restore original text cleanly on disk too
        um.undo()
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let undoneDoc = try XCTUnwrap(PDFDocument(url: url))
        let undoneText = undoneDoc.page(at: 0)?.string ?? ""
        XCTAssertTrue(undoneText.contains("incidentally"), "Undo must restore original PDF text")
        XCTAssertFalse(undoneText.contains("routine exam!"))
    }

    func testMovingEditedTextOverAnotherLineIsTransparentAndNeverWhiteOutsTextBelow() throws {
        // Directly verifies the exact Screenshot 2 failure is impossible now:
        // moving "incidentally during routine examination." right onto "Main Types of Testicular Tumors"
        // clears the original spot AND never paints a white box over "Main Types of Testicular Tumors"!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_transparent_text_move_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("incidentally during routine examination.", at: CGPoint(x: 60, y: 280), fontSize: 16),
            .init("Main Types of Testicular Tumors", at: CGPoint(x: 60, y: 195), fontSize: 16)
        ])])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let lineSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 110, y: 286)))
        let lineRect = lineSel.bounds(for: page)

        let attr = NSAttributedString(string: "incidentally during routine examination.", attributes: [
            .font: PDFAnnotationEngine.makeFont(baseFont: nil, size: 16, isBold: false, isItalic: false),
            .foregroundColor: NSColor.black
        ])
        let textItem = try XCTUnwrap(store.beginTextEdit(forOriginalRect: lineRect, attributedText: attr, on: page))
        let initialRun = PDFStyledTextRun(text: "incidentally during routine examination.", x: lineRect.minX, baselineY: lineRect.minY + 3, fontSize: 16, isBold: false, isItalic: false, color: .black)
        store.commitTextEdit(id: textItem.id, onPage: 0, attributedText: attr, runs: [initialRun], newRect: lineRect, isDeleted: false, undoManager: nil)

        // Move text right down over "Main Types of Testicular Tumors" (shifted right by +120pt so "Main Types" sits directly under left edge)
        store.moveTextItem(id: textItem.id, onPage: 0, deltaX: 120, deltaY: -85, undoManager: nil)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let rPage = try XCTUnwrap(reopened.page(at: 0))
        let rText = rPage.string ?? ""
        XCTAssertTrue(rText.contains("Main Types of Testicular Tumors"), "Underlying line must remain intact")
        XCTAssertTrue(rText.contains("incidentally during routine examination."), "Moved text must appear at new location")

        // Render reopened page and verify:
        // (1) Old location at y=280..300 (x=60..300) is 100% pure white (original glyphs genuinely stripped!)
        // (2) Underlying "Main Types of Testicular Tumors" at x=60..220, y=195..215 STILL has dark ink pixels (NOT white-outed!)
        let media = rPage.bounds(for: .mediaBox)
        let w = Int(media.width), h = Int(media.height)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(media)
        rPage.draw(with: .mediaBox, to: ctx)

        func darkPixelCount(in rect: CGRect) -> Int {
            var count = 0
            let minX = max(0, Int(rect.minX)), maxX = min(w - 1, Int(rect.maxX))
            let minY = max(0, Int(rect.minY)), maxY = min(h - 1, Int(rect.maxY))
            for pdfY in minY...maxY {
                let row = h - 1 - pdfY
                for x in minX...maxX {
                    let off = (row * w + x) * 4
                    if rgba[off] < 160 && rgba[off + 1] < 160 && rgba[off + 2] < 160 {
                        count += 1
                    }
                }
            }
            return count
        }

        XCTAssertEqual(darkPixelCount(in: CGRect(x: 55, y: 274, width: 260, height: 28)), 0, "Original text spot must be completely clear after moving")
        XCTAssertGreaterThan(darkPixelCount(in: CGRect(x: 58, y: 190, width: 160, height: 26)), 80, "Underlying line 'Main Types of Testicular Tumors' must NOT be white-outed")
    }

    func testMovingCommittedMultiLineParagraphRelocatesAllBlockLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_multiline_text_move_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("First paragraph line", at: CGPoint(x: 60, y: 300), fontSize: 16),
            .init("Second paragraph line", at: CGPoint(x: 60, y: 278), fontSize: 16)
        ])])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let sel0 = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 90, y: 304)))
        let sel1 = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 90, y: 282)))
        let r0 = sel0.bounds(for: page)
        let r1 = sel1.bounds(for: page)
        let unionRect = r0.union(r1)

        let font = PDFAnnotationEngine.makeFont(baseFont: nil, size: 16, isBold: false, isItalic: false)
        let attr = NSAttributedString(string: "First paragraph line\nSecond paragraph line", attributes: [
            .font: font,
            .foregroundColor: NSColor.black
        ])
        let run0 = PDFStyledTextRun(text: "First paragraph line", x: r0.minX, baselineY: r0.minY + 3, fontSize: 16, isBold: false, isItalic: false, color: .black)
        let run1 = PDFStyledTextRun(text: "Second paragraph line", x: r1.minX, baselineY: r1.minY + 3, fontSize: 16, isBold: false, isItalic: false, color: .black)
        let blockLines = [
            TextLayerItem.BlockLine(originalRect: r0, originalText: "First paragraph line", text: "First paragraph line", runs: []),
            TextLayerItem.BlockLine(originalRect: r1, originalText: "Second paragraph line", text: "Second paragraph line", runs: [])
        ]

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: unionRect,
            attributedText: attr,
            on: page,
            sampledBackgroundColor: .white,
            blockLines: blockLines
        ))
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: attr,
            runs: [run0, run1],
            newRect: unionRect,
            isDeleted: false,
            lineResults: [
                (text: "First paragraph line", runs: [run0]),
                (text: "Second paragraph line", runs: [run1])
            ],
            undoManager: nil
        )

        store.moveTextItem(id: item.id, onPage: 0, deltaX: 160, deltaY: -120, undoManager: nil)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let rPage = try XCTUnwrap(reopened.page(at: 0))
        let media = rPage.bounds(for: .mediaBox)
        let w = Int(media.width), h = Int(media.height)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(media)
        rPage.draw(with: .mediaBox, to: ctx)

        func darkPixelCount(in rect: CGRect) -> Int {
            var count = 0
            let minX = max(0, Int(rect.minX)), maxX = min(w - 1, Int(rect.maxX))
            let minY = max(0, Int(rect.minY)), maxY = min(h - 1, Int(rect.maxY))
            guard minX <= maxX, minY <= maxY else { return 0 }
            for pdfY in minY...maxY {
                let row = h - 1 - pdfY
                for x in minX...maxX {
                    let off = (row * w + x) * 4
                    if rgba[off] < 160 && rgba[off + 1] < 160 && rgba[off + 2] < 160 {
                        count += 1
                    }
                }
            }
            return count
        }

        XCTAssertEqual(darkPixelCount(in: r0.union(r1).insetBy(dx: -4, dy: -4)), 0, "Original multi-line block spot must be completely empty after move")
        XCTAssertGreaterThan(darkPixelCount(in: r0.offsetBy(dx: 160, dy: -120).insetBy(dx: -4, dy: -4)), 40, "First line must render at moved destination")
        XCTAssertGreaterThan(darkPixelCount(in: r1.offsetBy(dx: 160, dy: -120).insetBy(dx: -4, dy: -4)), 40, "Second line must render at moved destination")
    }

    func testDeletingEditedTextAndNonWinAnsiUnicodeAndFormXObjectText() throws {
        // 1. Delete text & commit non-WinAnsi Unicode (Hebrew + Greek) on a standard page
        let url1 = FileManager.default.temporaryDirectory.appendingPathComponent("test_text_del_unicode_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url1) }

        let seed1 = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Delete this line completely", at: CGPoint(x: 60, y: 310), fontSize: 15),
            .init("Replace with Unicode here", at: CGPoint(x: 60, y: 240), fontSize: 15),
            .init("Keep me untouched", at: CGPoint(x: 60, y: 170), fontSize: 15)
        ])])
        XCTAssertTrue(seed1.write(to: url1))

        let doc1 = try XCTUnwrap(PDFDocument(url: url1))
        let store1 = PDFImageLayerStore.configureDocument(doc1, sourceURL: url1)
        let page1 = try XCTUnwrap(doc1.page(at: 0))

        let delRect = try XCTUnwrap(page1.selectionForLine(at: CGPoint(x: 100, y: 315))).bounds(for: page1)
        let delItem = try XCTUnwrap(store1.beginTextEdit(forOriginalRect: delRect, attributedText: NSAttributedString(string: "Delete this line completely"), on: page1))
        store1.deleteTextItem(id: delItem.id, onPage: 0, undoManager: nil)

        let uniRect = try XCTUnwrap(page1.selectionForLine(at: CGPoint(x: 100, y: 245))).bounds(for: page1)
        let uniItem = try XCTUnwrap(store1.beginTextEdit(forOriginalRect: uniRect, attributedText: NSAttributedString(string: "Replace with Unicode here"), on: page1))
        let uniRun = PDFStyledTextRun(text: "שלום α ≥ β", x: uniRect.minX, baselineY: uniRect.minY + 3, fontSize: 16, isBold: false, isItalic: false, color: .black)
        store1.commitTextEdit(id: uniItem.id, onPage: 0, attributedText: NSAttributedString(string: "שלום α ≥ β"), runs: [uniRun], newRect: uniRect, isDeleted: false, undoManager: nil)

        try PDFDocumentSaver.write(doc1, to: url1, hasPendingNonFigureEdits: false)
        let reopened1 = try XCTUnwrap(PDFDocument(url: url1))
        let rPage1 = try XCTUnwrap(reopened1.page(at: 0))
        let rStr1 = rPage1.string ?? ""
        XCTAssertFalse(rStr1.contains("Delete this line"), "Deleted line must be absent from PDF content stream")
        XCTAssertFalse(rStr1.contains("Replace with Unicode"), "Replaced line must be stripped from PDF content stream")
        XCTAssertTrue(rStr1.contains("Keep me untouched"))

        // Render and verify CoreText-outlined Hebrew/Greek glyphs painted dark ink pixels cleanly
        let media = rPage1.bounds(for: .mediaBox)
        let w = Int(media.width), h = Int(media.height)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(media)
        rPage1.draw(with: .mediaBox, to: ctx)
        var unicodeInk = 0
        for pdfY in 234...266 {
            let row = h - 1 - pdfY
            for x in 55...220 {
                let off = (row * w + x) * 4
                if rgba[off] < 160 { unicodeInk += 1 }
            }
        }
        XCTAssertGreaterThan(unicodeInk, 40, "Non-WinAnsi Unicode text must render crisp CoreText vector glyph outlines")

        // 2. Chrome/Skia flipped CTM + multi-column TJ array + Form XObject text edit
        let formStream = "BT /F1 14 Tf 1 0 0 1 60 300 Tm (Form Text To Replace) Tj ET\n"
        // Flipped Y scale (0.5, -0.5) + multi-column TJ array with big negative kerning gap between LeftCol and RightCol
        let pageStream = """
        q /Fm0 Do Q
        q 0.5 0 0 -0.5 0 405 cm
        BT /F1 28 Tf 1 0 0 -1 120 400 Tm [(LeftColumn) -9000 (RightColumn)] TJ ET
        Q
        """
        let objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /Fm0 4 0 R >> /Font << /F1 5 0 R >> >> /Contents 6 0 R >>".utf8),
            Data("<< /Type /XObject /Subtype /Form /BBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> >> /Length \(formStream.utf8.count) >>\nstream\n\(formStream)\nendstream".utf8),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            Data("<< /Length \(pageStream.utf8.count) >>\nstream\n\(pageStream)\nendstream".utf8)
        ]
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = [0]
        for (idx, body) in objects.enumerated() {
            offsets.append(pdf.count)
            pdf.append(Data("\(idx + 1) 0 obj\n".utf8))
            pdf.append(body)
            pdf.append(Data("\nendobj\n".utf8))
        }
        let xrefStart = pdf.count
        pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
        for off in offsets.dropFirst() {
            pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xrefStart)\n%%EOF\n".utf8))

        let url2 = FileManager.default.temporaryDirectory.appendingPathComponent("test_form_and_skia_tj_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url2) }
        try pdf.write(to: url2)

        let doc2 = try XCTUnwrap(PDFDocument(url: url2))
        let page2 = try XCTUnwrap(doc2.page(at: 0))
        XCTAssertTrue((page2.string ?? "").contains("Form Text To Replace"))
        XCTAssertTrue((page2.string ?? "").contains("LeftColumn"))
        XCTAssertTrue((page2.string ?? "").contains("RightColumn"))

        // Target Form text (x=60..220, y=296..316) AND LeftColumn only (x=60..145, y=200..222)
        var plan = PDFContentStreamEditor.PageEditPlan()
        plan.textEdits = [
            .init(
                origRect: CGRect(x: 58, y: 296, width: 170, height: 18),
                replacementRuns: [PDFStyledTextRun(text: "Patched Form Text", x: 60, baselineY: 300, fontSize: 14, isBold: false, isItalic: false, color: .black)]
            ),
            .init(
                origRect: CGRect(x: 58, y: 201, width: 85, height: 18),
                replacementRuns: [PDFStyledTextRun(text: "EditedLeft", x: 60, baselineY: 205, fontSize: 14, isBold: false, isItalic: false, color: .black)]
            )
        ]

        XCTAssertTrue(PDFContentStreamEditor.applyIncrementalUpdates(editsByPage: [0: plan], toFileAt: url2))
        let patchedDoc = try XCTUnwrap(PDFDocument(url: url2))
        let pText = patchedDoc.page(at: 0)?.string ?? ""
        XCTAssertFalse(pText.contains("Form Text To Replace"), "Text inside Form XObject must be stripped cleanly")
        XCTAssertTrue(pText.contains("Patched Form Text"))
        XCTAssertFalse(pText.contains("LeftColumn"), "Matched TJ column under flipped Chrome/Skia CTM must be stripped")
        XCTAssertTrue(pText.contains("EditedLeft"))
        XCTAssertTrue(pText.contains("RightColumn"), "Unmatched column in the same TJ array must remain completely intact")
    }

    // MARK: - Compact PDF, Prewarm Isolation, Type3 FontWeight, Searchable Unicode & Inline Editor Regressions

    private func flateCompress(_ input: Data) -> Data {
        var bound = compressBound(uLong(input.count))
        var dst = Data(count: Int(bound))
        let rc = input.withUnsafeBytes { sPtr in
            dst.withUnsafeMutableBytes { dPtr in
                let srcBase = sPtr.bindMemory(to: Bytef.self).baseAddress
                let dstBase = dPtr.bindMemory(to: Bytef.self).baseAddress!
                return compress2(dstBase, &bound, srcBase, uLong(input.count), Z_DEFAULT_COMPRESSION)
            }
        }
        XCTAssertEqual(rc, Z_OK)
        dst.count = Int(bound)
        return dst
    }

    private func buildRawPDF(objects: [Data]) -> Data {
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = [0]
        for (idx, body) in objects.enumerated() {
            offsets.append(pdf.count)
            pdf.append(Data("\(idx + 1) 0 obj\n".utf8))
            pdf.append(body)
            pdf.append(Data("\nendobj\n".utf8))
        }
        let xrefStart = pdf.count
        pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
        for off in offsets.dropFirst() {
            pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xrefStart)\n%%EOF\n".utf8))
        return pdf
    }

    func testCompactPDFSyntaxNoSpacesDecompressesCleanlyAndProducesNoDuplicateContentsKeys() throws {
        // Simulates Skia/PDF m149 compact syntax: zero space after /Filter, /Contents, /Resources, /Font, /XObject
        let formRaw = Data("BT /F1 14 Tf 1 0 0 1 60 300 Tm (Compact Form Heading) Tj ET\n".utf8)
        let formFlate = flateCompress(formRaw)
        var formObj = Data("<</Type/XObject/Subtype/Form/BBox[0 0 720 405]/Resources<</Font<</F1 5 0 R>>>>/Filter/FlateDecode/Length \(formFlate.count)>>\nstream\n".utf8)
        formObj.append(formFlate)
        formObj.append(Data("\nendstream".utf8))

        let part1Flate = flateCompress(Data("q /Fm0 Do Q\n".utf8))
        var stream1Obj = Data("<</Filter/FlateDecode/Length \(part1Flate.count)>>\nstream\n".utf8)
        stream1Obj.append(part1Flate)
        stream1Obj.append(Data("\nendstream".utf8))

        let part2Flate = flateCompress(Data("BT /F1 14 Tf 1 0 0 1 60 220 Tm (Compact Page Line) Tj ET\n".utf8))
        var stream2Obj = Data("<</Length \(part2Flate.count)/Filter/FlateDecode>>\nstream\n".utf8)
        stream2Obj.append(part2Flate)
        stream2Obj.append(Data("\nendstream".utf8))

        let objects: [Data] = [
            Data("<</Type/Catalog/Pages 2 0 R>>".utf8),
            Data("<</Type/Pages/Kids[3 0 R]/Count 1>>".utf8),
            Data("<</Type/Page/Parent 2 0 R/MediaBox[0 0 720 405]/Resources<</XObject<</Fm0 4 0 R>>/Font<</F1 5 0 R>>>>/Contents[6 0 R 7 0 R]>>".utf8),
            formObj,
            Data("<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>".utf8),
            stream1Obj,
            stream2Obj
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_compact_skia_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try buildRawPDF(objects: objects).write(to: url)

        let beforeDoc = try XCTUnwrap(PDFDocument(url: url))
        let beforeText = beforeDoc.page(at: 0)?.string ?? ""
        XCTAssertTrue(beforeText.contains("Compact Form Heading"))
        XCTAssertTrue(beforeText.contains("Compact Page Line"))

        var plan = PDFContentStreamEditor.PageEditPlan()
        plan.textEdits = [
            .init(
                origRect: CGRect(x: 58, y: 296, width: 180, height: 18),
                replacementRuns: [PDFStyledTextRun(text: "Updated Form Heading", x: 60, baselineY: 300, fontSize: 14, isBold: false, isItalic: false, color: .black)]
            ),
            .init(
                origRect: CGRect(x: 58, y: 216, width: 160, height: 18),
                replacementRuns: [PDFStyledTextRun(text: "Updated Page Line", x: 60, baselineY: 220, fontSize: 14, isBold: false, isItalic: false, color: .black)]
            )
        ]

        XCTAssertTrue(PDFContentStreamEditor.applyIncrementalUpdates(editsByPage: [0: plan], toFileAt: url, verifyAfterWrite: true))
        XCTAssertTrue(PDFContentStreamEditor.verifyPatchedStreams(in: url, pageIndices: [0]))

        let afterDoc = try XCTUnwrap(PDFDocument(url: url))
        let afterText = afterDoc.page(at: 0)?.string ?? ""
        XCTAssertTrue(afterText.contains("Updated Form Heading"), "Updated form text must render cleanly, got: \(afterText)")
        XCTAssertTrue(afterText.contains("Updated Page Line"), "Updated page text must render cleanly, got: \(afterText)")
        XCTAssertFalse(afterText.contains("Compact Form Heading"))
        XCTAssertFalse(afterText.contains("Compact Page Line"))

        // Verify the incremental tail contains no duplicate /Contents on the updated page dict
        // and no duplicate /Filter or /Length on the cloned Form XObject
        let rawTail = try String(data: Data(contentsOf: url), encoding: .isoLatin1) ?? ""
        let pageObjSlices = rawTail.components(separatedBy: "3 0 obj")
        let latestPageObj = try XCTUnwrap(pageObjSlices.last).components(separatedBy: "endobj").first ?? ""
        XCTAssertEqual(latestPageObj.components(separatedBy: "/Contents").count - 1, 1, "Updated page dict must have exactly one /Contents entry, got: \(latestPageObj)")

        if let formRange = rawTail.range(of: "/Subtype/Form", options: .backwards) {
            let tailAfterForm = String(rawTail[formRange.lowerBound...])
            let dictPart = tailAfterForm.components(separatedBy: "stream").first ?? ""
            XCTAssertEqual(dictPart.components(separatedBy: "/Filter").count - 1, 1, "Cloned Form XObject must have exactly one /Filter entry")
            XCTAssertEqual(dictPart.components(separatedBy: "/Length").count - 1, 1, "Cloned Form XObject must have exactly one /Length entry")
        }
    }

    func testPrewarmWithoutEditsWritesZeroBytesAndDoesNotReEmbedPreviouslySavedImages() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_prewarm_isolation_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seed = PDFFixture.makeInteractiveDocument(pages: [
            .init(text: [.init("Page One Original", at: CGPoint(x: 60, y: 300), fontSize: 15)]),
            .init(text: [.init("Page Two Original", at: CGPoint(x: 60, y: 300), fontSize: 15)])
        ])
        XCTAssertTrue(seed.write(to: url))
        let originalBytes = try Data(contentsOf: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let cacheHandle = PDFContentStreamEditor.documentCache(for: doc)
        let baseData = try XCTUnwrap(store.ensureBaseData())

        // Simulate pressing `E` (Edit Mode): prewarms visible pages [0, 1] into DocumentCacheHandle
        PDFContentStreamEditor.prewarmDocumentCache(baseData: baseData, pageIndices: [0, 1], cacheHandle: cacheHandle)
        XCTAssertTrue(PDFContentStreamEditor.hasBaseline(for: doc, pageIndex: 0))
        XCTAssertTrue(PDFContentStreamEditor.hasBaseline(for: doc, pageIndex: 1))
        XCTAssertTrue(store.editedPageIndices.isEmpty, "Prewarming must NEVER mark untouched pages as edited")
        let emptyPlan = PDFImageLayerStore.captureSavePlan(for: doc, forFullRewrite: false)
        XCTAssertTrue(emptyPlan.editsByPage.isEmpty, "Save plan must be empty when only prewarmed")

        // Saving with no edits must leave the file byte-identical (0 bytes appended)
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let afterNoOpBytes = try Data(contentsOf: url)
        XCTAssertEqual(afterNoOpBytes, originalBytes, "Saving after pressing E without edits must write 0 bytes")

        // Save 1: insert a large photographic image onto Page 0 ONLY
        let page0 = try XCTUnwrap(doc.page(at: 0))
        let bigImg = PDFFixture.photoLikeImage(width: 400, height: 300)
        let nsBigImg = NSImage(cgImage: bigImg, size: NSSize(width: 200, height: 150))
        _ = store.insertImage(nsBigImg, cgImage: bigImg, preferredPointSize: CGSize(width: 200, height: 150), on: page0, at: CGPoint(x: 300, y: 155), undoManager: nil)
        XCTAssertEqual(store.editedPageIndices, [0])
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let sizeAfterSave1 = try Data(contentsOf: url).count
        let addedInSave1 = sizeAfterSave1 - originalBytes.count
        XCTAssertGreaterThan(addedInSave1, 2000, "Save 1 should embed the image on Page 0")

        // Save 2: edit ONLY text on Page 1 — must NOT re-write Page 0 or re-embed Page 0's image!
        let page1 = try XCTUnwrap(doc.page(at: 1))
        let lineRect = try XCTUnwrap(page1.selectionForLine(at: CGPoint(x: 90, y: 305))).bounds(for: page1)
        let item = try XCTUnwrap(store.beginTextEdit(forOriginalRect: lineRect, attributedText: NSAttributedString(string: "Page Two Original"), on: page1))
        let run = PDFStyledTextRun(text: "Page Two Updated", x: lineRect.minX, baselineY: lineRect.minY + 3, fontSize: 15, isBold: false, isItalic: false, color: .black)
        store.commitTextEdit(id: item.id, onPage: 1, attributedText: NSAttributedString(string: "Page Two Updated"), runs: [run], newRect: lineRect, isDeleted: false, undoManager: nil)

        let planForSave2 = PDFImageLayerStore.captureSavePlan(for: doc, forFullRewrite: false)
        XCTAssertEqual(Set(planForSave2.editsByPage.keys), [1], "Save 2 must only patch Page 1, never re-patching already-saved Page 0")
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        let sizeAfterSave2 = try Data(contentsOf: url).count
        let addedInSave2 = sizeAfterSave2 - sizeAfterSave1
        XCTAssertLessThan(addedInSave2, addedInSave1, "Save 2 must not re-embed Page 0's image (no save bloat)")

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue((reopened.page(at: 1)?.string ?? "").contains("Page Two Updated"))
        XCTAssertTrue((reopened.page(at: 0)?.string ?? "").contains("Page One Original"))
    }

    func testCancellingTextEditOnPrewarmedPageClearsLivePageCleanly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_cancel_prewarm_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let contentFlate = flateCompress(Data("BT /F1 14 Tf 1 0 0 1 60 300 Tm (Untouched Compact Line) Tj ET\n".utf8))
        var streamObj = Data("<</Filter/FlateDecode/Length \(contentFlate.count)>>\nstream\n".utf8)
        streamObj.append(contentFlate)
        streamObj.append(Data("\nendstream".utf8))
        let pdf = buildRawPDF(objects: [
            Data("<</Type/Catalog/Pages 2 0 R>>".utf8),
            Data("<</Type/Pages/Kids[3 0 R]/Count 1>>".utf8),
            Data("<</Type/Page/Parent 2 0 R/MediaBox[0 0 720 405]/Resources<</Font<</F1 4 0 R>>>>/Contents[5 0 R]>>".utf8),
            Data("<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>".utf8),
            streamObj
        ])
        try pdf.write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let delegate = NativePDFDocumentDelegate()
        doc.delegate = delegate
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        PDFContentStreamEditor.prewarmDocumentCache(
            baseData: try XCTUnwrap(store.ensureBaseData()),
            pageIndices: [0],
            cacheHandle: PDFContentStreamEditor.documentCache(for: doc)
        )

        let lineRect = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 90, y: 305))).bounds(for: page)
        let item = try XCTUnwrap(store.beginTextEdit(forOriginalRect: lineRect, attributedText: NSAttributedString(string: "Untouched Compact Line"), on: page))
        store.cancelOrRestoreUnchangedTextEdit(id: item.id, onPage: 0)

        XCTAssertNil(PDFImageLayerLivePageRegistry.shared.snapshot(for: page).cgPage, "Cancelling an unchanged edit on a prewarmed page must clear the live page override")
        XCTAssertTrue(store.editedPageIndices.isEmpty)
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        XCTAssertEqual(try Data(contentsOf: url), pdf, "No bytes should be written after cancelling an unchanged edit")
    }

    func testType3FontWeightAndMidWordFragmentedTextEditsCleanlyWithoutTurningBold() throws {
        // Simulates Dors Summary.pdf: flipped CTM + Type3 FontMatrix 1/2048 + FontDescriptor /FontWeight 600 vs 400 + per-char Td/Tj
        let cmapStr = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <00> <FF>
        endcodespacerange
        6 beginbfchar
        <01> <0048>
        <02> <0065>
        <03> <0061>
        <04> <0064>
        <05> <0042>
        <06> <006F>
        endbfchar
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
        let cmapFlate = flateCompress(Data(cmapStr.utf8))
        var cmapObj = Data("<</Filter/FlateDecode/Length \(cmapFlate.count)>>\nstream\n".utf8)
        cmapObj.append(cmapFlate)
        cmapObj.append(Data("\nendstream".utf8))

        let glyphProc = Data("1200 0 d0 0 0 1000 1200 re f".utf8)
        let glyphObj = Data("<</Length \(glyphProc.count)>>\nstream\n".utf8) + glyphProc + Data("\nendstream".utf8)

        // Combined CTM: 0.24 * 3.125 = 0.75, d = -0.75, ty = 841.92
        // Line 1 (Heading, blue, FontWeight 600): baseline y_page = 841.92 - 0.75 * 100 = 766.92
        // Line 2 (Body, black, FontWeight 400): baseline y_page = 841.92 - 0.75 * 140 = 736.92
        let pageStreamStr = """
        q
        .24 0 0 -.24 0 841.92 cm
        3.125 0 0 3.125 0 0 cm
        .0353 .4118 .8549 rg
        BT
        /FHead 16 Tf
        1 0 0 -1 80 100 Tm
        <01> Tj 9.5 0 Td <02> Tj 9.5 0 Td <03> Tj 9.5 0 Td <04> Tj
        ET
        0 0 0 rg
        BT
        /FBody 16 Tf
        1 0 0 -1 80 140 Tm
        <05> Tj 9.5 0 Td <06> Tj 9.5 0 Td <04> Tj
        ET
        Q
        """
        let pageFlate = flateCompress(Data(pageStreamStr.utf8))
        var pageStreamObj = Data("<</Filter/FlateDecode/Length \(pageFlate.count)>>\nstream\n".utf8)
        pageStreamObj.append(pageFlate)
        pageStreamObj.append(Data("\nendstream".utf8))

        let objects: [Data] = [
            Data("<</Type/Catalog/Pages 2 0 R>>".utf8), // 1
            Data("<</Type/Pages/Kids[3 0 R]/Count 1>>".utf8), // 2
            Data("<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 841.92]/Resources<</Font<</FHead 4 0 R/FBody 5 0 R>>>>/Contents[11 0 R]>>".utf8), // 3
            // 4: Heading Type3 font (FontWeight 600 with misleading "Regular" in variable font name)
            Data("<</Type/Font/Subtype/Type3/FontBBox[0 0 1200 1200]/FontMatrix[.00048828127 0 0 -.00048828127 0 0]/FirstChar 1/LastChar 6/Widths[1200 1200 1200 1200 1200 1200]/CharProcs<</g1 10 0 R>>/Encoding<</Type/Encoding/Differences[1/g1/g1/g1/g1/g1/g1]>>/FontDescriptor 6 0 R/ToUnicode 8 0 R>>".utf8),
            // 5: Body Type3 font (FontWeight 400)
            Data("<</Type/Font/Subtype/Type3/FontBBox[0 0 1200 1200]/FontMatrix[.00048828127 0 0 -.00048828127 0 0]/FirstChar 1/LastChar 6/Widths[1200 1200 1200 1200 1200 1200]/CharProcs<</g1 10 0 R>>/Encoding<</Type/Encoding/Differences[1/g1/g1/g1/g1/g1/g1]>>/FontDescriptor 7 0 R/ToUnicode 8 0 R>>".utf8),
            // 6: Heading descriptor (/FontWeight 600)
            Data("<</Type/FontDescriptor/FontName/MAAAAA+.SFNS-Regular_wdth_opsz110000_GRAD_wght2580000/FontWeight 600/ItalicAngle 0>>".utf8),
            // 7: Body descriptor (/FontWeight 400)
            Data("<</Type/FontDescriptor/FontName/NAAAAA+.SFNS-Regular/FontWeight 400/ItalicAngle 0>>".utf8),
            cmapObj, // 8
            Data("<</Dummy 1>>".utf8), // 9
            glyphObj, // 10
            pageStreamObj // 11
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_type3_weight_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let pdfData = buildRawPDF(objects: objects)
        try pdfData.write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let cache = PDFContentStreamEditor.documentCache(for: doc)

        // Inspect Heading line (y ≈ 766.92, x ≈ 60..95)
        let headRes = try XCTUnwrap(PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: CGRect(x: 56, y: 763, width: 45, height: 14),
            inBaseData: pdfData,
            cacheHandle: cache
        ))
        XCTAssertTrue(headRes.decodedTextReliable)
        XCTAssertEqual(headRes.runs.map(\.text).joined(), "Head")
        XCTAssertTrue(headRes.runs[0].isBold, "FontWeight 600 must resolve as bold even when FontName contains 'Regular'")
        XCTAssertEqual(headRes.anchorBaseline.y, 766.92, accuracy: 0.2)
        let headRGB = try XCTUnwrap(headRes.runs[0].color.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(headRGB.blueComponent, 0.75)

        // Inspect Body line (y ≈ 736.92, x ≈ 60..85)
        let bodyRes = try XCTUnwrap(PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: CGRect(x: 56, y: 733, width: 35, height: 14),
            inBaseData: pdfData,
            cacheHandle: cache
        ))
        XCTAssertTrue(bodyRes.decodedTextReliable)
        XCTAssertEqual(bodyRes.runs.map(\.text).joined(), "Bod")
        XCTAssertFalse(bodyRes.runs[0].isBold, "FontWeight 400 Type3 body text must resolve as Regular (NOT bold)")

        // Strip and replace the body line cleanly with zero leftovers
        var plan = PDFContentStreamEditor.PageEditPlan()
        plan.textEdits = [.init(
            origRect: bodyRes.lineRect,
            replacementRuns: [PDFStyledTextRun(text: "Body Edited", x: bodyRes.anchorBaseline.x, baselineY: bodyRes.anchorBaseline.y, fontSize: 12, isBold: false, isItalic: false, color: .black)]
        )]
        XCTAssertTrue(PDFContentStreamEditor.applyIncrementalUpdates(editsByPage: [0: plan], toFileAt: url, verifyAfterWrite: true))

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let outText = reopened.page(at: 0)?.string ?? ""
        XCTAssertTrue(outText.contains("Body Edited"))
        XCTAssertTrue(outText.contains("Head"), "Heading line above must remain completely untouched")
        XCTAssertFalse(outText.contains("Bod\n") || outText.contains("Bod "), "Old per-character Type3 glyphs must be completely stripped")
    }

    func testUnicodeArrowsGreekAndHebrewRemainSearchableAndSelectableAfterSave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_searchable_unicode_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seed = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Replace this clinical line", at: CGPoint(x: 60, y: 260), fontSize: 14)
        ])])
        XCTAssertTrue(seed.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let origRect = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 265))).bounds(for: page)
        let item = try XCTUnwrap(store.beginTextEdit(forOriginalRect: origRect, attributedText: NSAttributedString(string: "Replace this clinical line"), on: page))
        let unicodeText = "dorsally → cranially α ≥ β שלום"
        let run = PDFStyledTextRun(text: unicodeText, x: origRect.minX, baselineY: origRect.minY + 3, fontSize: 14, isBold: false, isItalic: false, color: .black)
        store.commitTextEdit(id: item.id, onPage: 0, attributedText: NSAttributedString(string: unicodeText), runs: [run], newRect: origRect, isDeleted: false, undoManager: nil)

        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertFalse(reopened.findString("→", withOptions: []).isEmpty, "Arrow → must remain searchable via PDFDocument.findString after save")
        XCTAssertFalse(reopened.findString("cranially", withOptions: .caseInsensitive).isEmpty, "WinAnsi word after → must remain searchable")
        XCTAssertFalse(reopened.findString("α", withOptions: []).isEmpty, "Greek α must remain searchable after save")
        XCTAssertFalse(reopened.findString("≥", withOptions: []).isEmpty, "Math ≥ must remain searchable after save")
        XCTAssertFalse(reopened.findString("שלום", withOptions: []).isEmpty, "RTL Hebrew שלום must remain searchable in logical order after save")

        // Verify rendered glyph ink exists on the edited line
        let rPage = try XCTUnwrap(reopened.page(at: 0))
        let rgba = try renderRGBA(page: rPage)
        let w = Int(PDFFixture.slideSize.width), h = Int(PDFFixture.slideSize.height)
        var darkPixels = 0
        for pdfY in 252...282 {
            let row = h - 1 - pdfY
            for x in 55...340 {
                let off = (row * w + x) * 4
                if rgba[off] < 160 { darkPixels += 1 }
            }
        }
        XCTAssertGreaterThan(darkPixels, 80, "Rendered Unicode line must draw crisp vector glyphs")

        // Verify re-inspecting the saved Unicode line via content-stream inspector recovers logical text cleanly
        let savedData = try Data(contentsOf: url)
        let inspected = try XCTUnwrap(PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: CGRect(x: 55, y: 254, width: 320, height: 22),
            inBaseData: savedData,
            cacheHandle: nil
        ))
        let reconstructed = inspected.runs.map(\.text).joined()
        XCTAssertTrue(reconstructed.contains("→"))
        XCTAssertTrue(reconstructed.contains("שלום"))
    }

    func testMixedBoldAndColorPreservedInInlineEditorAndEscapeReverts() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_mixed_inline_escape_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seed = PDFFixture.makeInteractiveDocument(pages: [.init(text: [
            .init("Header Body", at: CGPoint(x: 60, y: 260), fontSize: 15)
        ])])
        XCTAssertTrue(seed.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let pdfView = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 720, height: 405))
        pdfView.document = doc
        pdfView.scaleFactor = 1.0
        let overlay = PDFOverlayView(frame: pdfView.bounds)
        overlay.pdfView = pdfView
        pdfView.overlayView = overlay
        pdfView.addSubview(overlay)

        let mixed = NSMutableAttributedString()
        mixed.append(NSAttributedString(string: "Header ", attributes: [
            .font: PDFAnnotationEngine.makeFont(baseFont: nil, size: 15, isBold: true, isItalic: false),
            .foregroundColor: NSColor(srgbRed: 0.85, green: 0.1, blue: 0.1, alpha: 1)
        ]))
        mixed.append(NSAttributedString(string: "Body", attributes: [
            .font: PDFAnnotationEngine.makeFont(baseFont: nil, size: 15, isBold: false, isItalic: false),
            .foregroundColor: NSColor(srgbRed: 0.1, green: 0.2, blue: 0.85, alpha: 1)
        ]))

        let origRect = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 80, y: 265))).bounds(for: page)
        let item = try XCTUnwrap(store.beginTextEdit(forOriginalRect: origRect, attributedText: mixed, on: page))
        overlay.startInlineEditing(forTextLayerItem: item, on: page)

        let tv = try XCTUnwrap(overlay.inlineTextView)
        let storage = try XCTUnwrap(tv.textStorage)
        let font0 = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let font1 = try XCTUnwrap(storage.attribute(.font, at: 7, effectiveRange: nil) as? NSFont)
        let color0 = try XCTUnwrap((storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))
        let color1 = try XCTUnwrap((storage.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))

        XCTAssertTrue(NSFontManager.shared.traits(of: font0).contains(.boldFontMask), "First span must stay Bold")
        XCTAssertFalse(NSFontManager.shared.traits(of: font1).contains(.boldFontMask), "Second span must stay Regular (must NOT be clobbered by tv.font)")
        XCTAssertGreaterThan(color0.redComponent, 0.7)
        XCTAssertGreaterThan(color1.blueComponent, 0.7, "Second span must stay Blue (must NOT be clobbered by tv.textColor)")

        // Recolor ONLY the second word ("Body") to green; first word ("Header") must remain red!
        tv.setSelectedRange(NSRange(location: 7, length: 4))
        XCTAssertTrue(overlay.updateSelectedTextFormatting(textColor: NSColor(srgbRed: 0.1, green: 0.75, blue: 0.2, alpha: 1)))
        let color0After = try XCTUnwrap((storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))
        let color1After = try XCTUnwrap((storage.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color0After.redComponent, 0.7, "Changing color on selected range must NOT overwrite unselected spans")
        XCTAssertGreaterThan(color1After.greenComponent, 0.6)

        // Mutate text then press Escape (`onCancel`) -> must cancel & revert without mutating the page!
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "Should Be Discarded")
        tv.onCancel?()
        XCTAssertNil(overlay.inlineTextView)
        XCTAssertTrue(store.editedPageIndices.isEmpty, "Pressing Escape must cancel & revert the text edit cleanly")
    }

    // MARK: - 14. 3-Tier Lossless Diagram / Grayscale / Photo Encoding

    func testInsertedSharpDiagramAndGrayScanUseLosslessFlateWhileLargePhotoUsesJPEG() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_3tier_insert_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init()])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))

        let diagramRect = CGRect(x: 40, y: 220, width: 160, height: 110)
        let grayRect = CGRect(x: 230, y: 220, width: 120, height: 80)
        let photoRect = CGRect(x: 400, y: 180, width: 240, height: 160)

        let diagramCG = PDFFixture.sharpDiagramImage(width: 320, height: 220)
        let grayCG = PDFFixture.grayImage(width: 240, height: 160)
        let photoCG = PDFFixture.photoLikeImage(width: 600, height: 400)
        let diagramImg = NSImage(cgImage: diagramCG, size: diagramRect.size)
        let grayImg = NSImage(cgImage: grayCG, size: grayRect.size)
        let photoImg = NSImage(cgImage: photoCG, size: photoRect.size)

        let insertedDiagram = try XCTUnwrap(store.insertImage(
            diagramImg, cgImage: diagramCG, preferredPointSize: diagramRect.size,
            on: page, at: CGPoint(x: diagramRect.midX, y: diagramRect.midY), undoManager: nil
        ))
        XCTAssertNotNil(store.insertImage(
            grayImg, cgImage: grayCG, preferredPointSize: grayRect.size,
            on: page, at: CGPoint(x: grayRect.midX, y: grayRect.midY), undoManager: nil
        ))
        XCTAssertNotNil(store.insertImage(
            photoImg, cgImage: photoCG, preferredPointSize: photoRect.size,
            on: page, at: CGPoint(x: photoRect.midX, y: photoRect.midY), undoManager: nil
        ))

        let plan = store.editPlan(forPage: 0, forDiskSave: true)
        XCTAssertTrue(PDFContentStreamEditor.applyIncrementalUpdates(
            editsByPage: [0: plan],
            toFileAt: url,
            baselineOwner: doc
        ))

        let savedData = try Data(contentsOf: url)
        let latin1 = String(data: savedData, encoding: .isoLatin1) ?? ""
        XCTAssertTrue(latin1.contains("/ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode"), "Opaque 1-channel DeviceGray insert must encode losslessly as DeviceGray FlateDecode")
        XCTAssertTrue(latin1.contains("/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode"), "Low-bucket sharp diagram insert must encode losslessly as DeviceRGB FlateDecode")
        XCTAssertTrue(latin1.contains("/Filter /DCTDecode"), "Large continuous-tone photo insert must still encode compactly as DCTDecode")

        // Verify the reopened diagram retains exact crisp pure white adjacent to the 1px red line (zero JPEG ringing).
        let reloaded = try XCTUnwrap(PDFDocument(url: url))
        let reloadedPage = try XCTUnwrap(reloaded.page(at: 0))
        let extractedDiagram = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: insertedDiagram.rect, on: reloadedPage, pageIndex: 0, baseData: savedData)
        )
        let cg = try XCTUnwrap(extractedDiagram.resolvedCGImage())
        var rgba = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: cg.width, height: cg.height,
            bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))

        // Find the red horizontal line at x = 100 and check its neighbor row is exact (255, 255, 255).
        var redRow: Int?
        for y in 1..<(cg.height - 1) {
            let off = (y * cg.width + 100) * 4
            if rgba[off] > 200 && rgba[off + 1] < 50 && rgba[off + 2] < 50 {
                redRow = y
                break
            }
        }
        let foundRedRow = try XCTUnwrap(redRow, "1px red line must survive round-trip")
        let neighborOff = ((foundRedRow - 1) * cg.width + 100) * 4
        XCTAssertEqual(rgba[neighborOff], 255, "White pixel adjacent to 1px red diagram line must not suffer JPEG ringing")
        XCTAssertEqual(rgba[neighborOff + 1], 255)
        XCTAssertEqual(rgba[neighborOff + 2], 255)
    }
}
