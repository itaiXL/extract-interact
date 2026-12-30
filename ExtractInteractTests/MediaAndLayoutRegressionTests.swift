import CoreGraphics
import PDFKit
import XCTest
@testable import ExtractInteract

final class MediaAndLayoutRegressionTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeInkHandoutPDF(
        pageSize: CGSize = CGSize(width: 842, height: 595),
        pageCount: Int,
        lastPageCellCount: Int? = nil,
        cells: [CGRect]
    ) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            fatalError("CGContext creation failed")
        }
        for pageIdx in 0..<pageCount {
            ctx.beginPDFPage(nil)
            let count = (pageIdx == pageCount - 1 && lastPageCellCount != nil) ? lastPageCellCount! : cells.count
            for cell in cells.prefix(count) {
                // Draw dark inner content bands slightly inset so detectInkGrid sees distinct quadrants without stroke rects (no Stage A grid).
                ctx.setFillColor(gray: 0.15, alpha: 1.0)
                ctx.fill(CGRect(x: cell.minX + 12, y: cell.minY + 12, width: cell.width - 24, height: cell.height - 24))
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    func testNormalOneUpSlideWithMarginsDoesNotFalsePositiveAsSubPageHandout() throws {
        let pageSize = CGSize(width: 720, height: 405)
        // Normal 1-up slide filling ~85% width x ~80% height inside comfortable margins
        // with typical multi-element slide bands (title bar + body + footer) so Stage B (detectInkGrid) runs.
        let data = makeInkHandoutPDF(
            pageSize: pageSize,
            pageCount: 2,
            cells: [
                CGRect(x: 45, y: 295, width: 630, height: 70),
                CGRect(x: 45, y: 120, width: 630, height: 185),
                CGRect(x: 45, y: 35, width: 630, height: 95)
            ]
        )
        let pdfDoc = try XCTUnwrap(PDFDocument(data: data))
        let cgDoc = try XCTUnwrap(pdfDoc.documentRef)
        let result = PDFSlideLayoutEngine.shared.detectHandoutGrid(in: cgDoc, pdfDoc: pdfDoc)
        XCTAssertFalse(result.isMultiSlideHandout, "Normal 1-up slide with margins must not be cropped by detectInkGrid")
    }

    func testBorderlessTwoByTwoInkGridOrdersTopRowBeforeBottomRow() throws {
        let pageSize = CGSize(width: 842, height: 595)
        // PDF bottom-left origin: Top row y=320..560, Bottom row y=35..275; Left x=40..400, Right x=440..800.
        let topLeft = CGRect(x: 40, y: 320, width: 360, height: 240)
        let topRight = CGRect(x: 440, y: 320, width: 360, height: 240)
        let bottomLeft = CGRect(x: 40, y: 35, width: 360, height: 240)
        let bottomRight = CGRect(x: 440, y: 35, width: 360, height: 240)

        let data = makeInkHandoutPDF(
            pageSize: pageSize,
            pageCount: 2,
            cells: [topLeft, topRight, bottomLeft, bottomRight]
        )
        let pdfDoc = try XCTUnwrap(PDFDocument(data: data))
        let cgDoc = try XCTUnwrap(pdfDoc.documentRef)
        let result = PDFSlideLayoutEngine.shared.detectHandoutGrid(in: cgDoc, pdfDoc: pdfDoc)

        XCTAssertTrue(result.isMultiSlideHandout)
        XCTAssertEqual(result.rows, 2)
        XCTAssertEqual(result.columns, 2)
        XCTAssertGreaterThanOrEqual(result.slideTiles.count, 4)

        let t0 = result.slideTiles[0].rectInPage
        let t1 = result.slideTiles[1].rectInPage
        let t2 = result.slideTiles[2].rectInPage
        XCTAssertGreaterThan(t0.midY, t2.midY, "Top row tile must have larger PDF Y than bottom row tile (top-to-bottom reading order)")
        XCTAssertLessThan(t0.midX, t1.midX, "Top-left must precede top-right")
    }

    func testOverThirtyPageHandoutPrunesEmptyTrailingSlotOnFinalPage() throws {
        let pageSize = CGSize(width: 595, height: 842)
        // 2-up landscape-cell slides stacked vertically on portrait A4
        let topCell = CGRect(x: 60, y: 450, width: 475, height: 320)
        let bottomCell = CGRect(x: 60, y: 70, width: 475, height: 320)

        let data = makeInkHandoutPDF(
            pageSize: pageSize,
            pageCount: 32,
            lastPageCellCount: 1,
            cells: [topCell, bottomCell]
        )
        let pdfDoc = try XCTUnwrap(PDFDocument(data: data))
        let cgDoc = try XCTUnwrap(pdfDoc.documentRef)
        let result = PDFSlideLayoutEngine.shared.detectHandoutGrid(in: cgDoc, pdfDoc: pdfDoc)

        XCTAssertTrue(result.isMultiSlideHandout)
        XCTAssertEqual(result.slideTiles.count, 63, "Page 32 has only 1 occupied slide so the empty bottom slot must be dropped (31*2 + 1)")
    }

    func testVisionOCRManagerRunsNonisolatedOffMainActorSafely() async throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let tinyCG = ctx.makeImage() else {
            return XCTFail("Failed to allocate tiny test CGImage")
        }

        let elements = await Task.detached(priority: .utility) {
            await VisionOCRManager.shared.recognizeTextElements(in: tinyCG, enhanced: false)
        }.value
        XCTAssertTrue(elements.isEmpty)
    }
}
