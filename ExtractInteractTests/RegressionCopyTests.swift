import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionCopyTests: XCTestCase {
    private let rect = CGRect(x: 75, y: 85, width: 140, height: 75)

    private func fixture() -> PDFDocument {
        PDFFixture.makeDocument(pages: [.init(
            text: [.init("Outside ABC123", at: CGPoint(x: 32, y: 320))],
            images: [.init(image: PDFFixture.photoLikeImage(),
                           rect: CGRect(x: 400, y: 100, width: 200, height: 150))],
            shapes: [.init(rect: rect, gray: 0.3, above: true)]
        )])
    }

    func testChartDoesNotExportOffscreenPhotoOrTextResources() throws {
        let doc = fixture()
        let page = try XCTUnwrap(doc.page(at: 0))
        let data = try XCTUnwrap(NativePDFExtractor.shared.extractVectorPDFSlice(from: page, pdfRect: rect))
        let result = try XCTUnwrap(PDFDocument(data: data))
        let crop = try XCTUnwrap(result.page(at: 0))
        XCTAssertEqual(crop.bounds(for: .mediaBox).size, rect.size)
        let dict = try XCTUnwrap(crop.pageRef?.dictionary)
        var resources: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(dict, "Resources", &resources))
        let res = try XCTUnwrap(resources)
        var sub: CGPDFDictionaryRef?
        XCTAssertFalse(CGPDFDictionaryGetDictionary(res,"XObject",&sub), "An off-page photo remained extractable")
        XCTAssertFalse(CGPDFDictionaryGetDictionary(res,"Font",&sub), "The unrelated heading's font leaked")
        let scan = try XCTUnwrap(NativePDFExtractor.shared.scanPageInk(on: crop))
        XCTAssertFalse(scan.vectorPrimitives.isEmpty)
    }

    func testTextInsideCropNeverLeaksTheRestOfThePage() throws {
        let doc = fixture()
        let page = try XCTUnwrap(doc.page(at: 0))
        XCTAssertNil(NativePDFExtractor.shared.extractVectorPDFSlice(
            from: page, pdfRect: CGRect(x: 22, y: 300, width: 185, height: 60)))
    }

    func testRawImageNeverSubstitutesAChartRender() throws {
        let doc = fixture()
        let page = try XCTUnwrap(doc.page(at: 0))
        let h = Hotspot(pageIndex: 0, x: 75/720, y: 245/405, width: 140/720, height: 75/405,
                        kind: .image, isVectorGraphic: true)
        XCTAssertNil(NativePDFExtractor.shared.extractRawNativeXObject(for: h, on: page))
    }

    func testNoOverlapCannotCopyAnUnrelatedImage() throws {
        let doc = fixture()
        let page = try XCTUnwrap(doc.page(at: 0))
        let h = Hotspot(pageIndex: 0, x: 75/720, y: 245/405, width: 140/720, height: 75/405,
                        kind: .image, imageName: "MissingPlacement")
        XCTAssertNil(NativePDFExtractor.shared.extractRawNativeXObject(for: h, on: page))
    }

    func testVectorFilePromiseAndFallbackAreBothAvailable() throws {
        let doc = fixture()
        let page = try XCTUnwrap(doc.page(at: 0))
        let data = try XCTUnwrap(NativePDFExtractor.shared.extractVectorPDFSlice(from: page, pdfRect: rect))
        let overlay = PDFOverlayView(frame: .zero)
        let image = NativePDFExtractor.shared.renderRetinaCrop(page: page, cropRect: rect, scale: 3)
        let provider = ImageDragPromiseProvider(delegate: overlay, image: image,
                                                preferredFileName: "chart.png", vectorPDF: data)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let types = provider.writableTypes(for: board)
        XCTAssertLessThan(try XCTUnwrap(types.firstIndex(of: .pdf)), try XCTUnwrap(types.firstIndex(of: .png)))
        XCTAssertTrue(types.contains(.tiff))
        XCTAssertEqual(provider.pasteboardPropertyList(forType: .pdf) as? Data, data)
        XCTAssertNotNil(NSBitmapImageRep(data: try XCTUnwrap(provider.encodedPNGData())))
        XCTAssertEqual(provider.preferredFileName, "chart.pdf")
        let directory = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dest = directory.appendingPathComponent(provider.preferredFileName)
        let done = expectation(description: "PDF file promise delivered")
        overlay.filePromiseProvider(provider, writePromiseTo: dest) { error in
            XCTAssertNil(error)
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(try Data(contentsOf: dest), data)
    }

    func testManualScaleUsesNativeAspectEvenOnAStretchedSlide() throws {
        let source = NSImage(cgImage: PDFFixture.photoLikeImage(), size: CGSize(width: 90, height: 100))
        let result = try XCTUnwrap(PDFImageUpscaler.enlargeFigure(source, scale: 2, sharpening: nil))
        let pixels = try XCTUnwrap(result.image.resolvedCGImage())
        XCTAssertEqual(pixels.width, 480)
        XCTAssertEqual(pixels.height, 320)
        XCTAssertEqual(result.method, .lanczos(sharpened: false))
    }

    func testPrivateCopySurvivesReadbackWithoutInternalImageCache() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertFalse(board === NativePDFExtractor.activePasteboard)
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = NSImage(cgImage: PDFFixture.photoLikeImage(), size: CGSize(width: 120, height: 80))
        XCTAssertTrue(NativePDFExtractor.shared.writeImageToPasteboard(image, stagingDirectory: dir, pasteboard: board))
        XCTAssertEqual(try XCTUnwrap(board.pasteboardItems?.first?.types.first), .png)
        XCTAssertNil(board.data(forType: .pdf))
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(board.data(forType: type))))
            XCTAssertEqual(rep.pixelsWide, 240)
            XCTAssertEqual(rep.pixelsHigh, 160)
        }
        let staged = try XCTUnwrap(board.data(forType: .fileURL))
        let path = try XCTUnwrap(URL(dataRepresentation: staged, relativeTo: nil))
        XCTAssertEqual(try Data(contentsOf: path), board.data(forType: .png))
    }

    func testEnlargedEdgesPreserveOpaqueAndTranslucentSourceAlpha() throws {
        for alpha: CGFloat in [1, 0.5] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 96, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: 0.1, green: 0.4, blue: 0.7, alpha: alpha)
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 96))
            let image = try XCTUnwrap(context.makeImage())
            for scale in [2,4] {
                let large = try XCTUnwrap(PDFImageUpscaler.lanczos(image, targetWidth: 120 * scale, targetHeight: 96 * scale))
                let data = try XCTUnwrap(NSImage.encodeImageData(large, type: .png))
                let decoded = try XCTUnwrap(NSBitmapImageRep(data: data))
                let expected = CGFloat(decoded.colorAt(x: 16, y: 16)?.alphaComponent ?? 0)
                XCTAssertEqual(expected, alpha, accuracy: 1.0 / 255)
                for x in [0, large.width - 1] {
                    for y in [0,large.height - 1] {
                        let corner = try XCTUnwrap(decoded.colorAt(x: x, y: y))
                        XCTAssertEqual(corner.alphaComponent, expected, accuracy: 1.0 / 255)
                    }
                }
            }
        }
    }
}
