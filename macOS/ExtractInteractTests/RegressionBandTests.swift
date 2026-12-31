import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionBandTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BandCorpus")
    private let extractor = NativePDFExtractor.shared

    private func check(_ name: String, rows: Bool, cuts: [Int], panels: Bool = false,
                       gap: CGFloat = 0, extra: Bool = false, scale: CGFloat = 1) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let width = rows ? 276 : cuts.last!
        let height = rows ? cuts.last! : 198
        let source = PDFFixture.photoLikeImage(width: width, height: height)
        var placements = [PDFFixture.ImagePlacement]()
        var expected = [CGImage]()
        for (i, pair) in zip(cuts, cuts.dropFirst()).enumerated() {
            let (start, end) = pair
            let pixels = rows
                ? CGRect(x: 0, y: start, width: width, height: end-start)
                : CGRect(x: start, y: 0, width: end-start, height: height)
            let image = panels ? PDFFixture.photoLikeImage(width: Int(pixels.width), height: Int(pixels.height))
                : try XCTUnwrap(source.cropping(to: pixels))
            let rect = CGRect(x: 90 + pixels.minX / scale + (rows ? 0 : CGFloat(i)*gap),
                              y: 300 - pixels.maxY / scale - (rows ? CGFloat(i)*gap : 0),
                              width: pixels.width / scale, height: pixels.height / scale)
            placements.append(.init(image: image, rect: rect))
            if panels || gap != 0 { expected.append(image) }
        }
        if expected.isEmpty { expected.append(source) }
        if extra {
            let other = PDFFixture.photoLikeImage(width: 276, height: 80)
            placements.append(.init(image: other, rect: CGRect(x: 90, y: 22, width: 276, height: 80)))
            expected.append(other)
        }
        // Resource order deliberately runs opposite to reading order.
        let data = PDFFixture.makeData(pages: [.init(images: placements.reversed())])
        try data.write(to: folder.appendingPathComponent(name + ".pdf"))
        let doc = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(doc.page(at: 0))
        let detected = extractor.imageHotspots(for: page, pageIndex: 0)
        let spots = try JSONDecoder().decode([Hotspot].self, from: JSONEncoder().encode(detected))
            .sorted { rows ? $0.y < $1.y : $0.x < $1.x }
        print("QL_BANDS", name, "members", spots.map { $0.sliceNames?.count ?? 1 })
        XCTAssertEqual(spots.count, expected.count, name)
        guard spots.count == expected.count else { return }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (i, spot) in spots.enumerated() {
            let count = i == 0 && !panels && gap == 0 ? cuts.count-1 : 1
            XCTAssertEqual(spot.sliceNames?.count ?? 1, count, name)
            XCTAssertEqual(spot.sliceRects?.count ?? 1, count, name)
            let rect = spot.pdfRect(in: page.bounds(for: .mediaBox))
            XCTAssertEqual(rect.width, CGFloat(expected[i].width)/scale, accuracy: 0.001)
            XCTAssertEqual(rect.height, CGFloat(expected[i].height)/scale, accuracy: 0.001)
            if extra && i == 0 { try verifyMove(data, name: name, spot: spot, rect: rect) }
            let image = try XCTUnwrap(extractor.extractImage(for: spot, on: page))
            XCTAssertTrue(extractor.writeImageToPasteboard(image,
                stagingDirectory: folder.appendingPathComponent("Staging"), pasteboard: board))
            let png = try XCTUnwrap(board.data(forType: .png))
            let tiff = try XCTUnwrap(board.data(forType: .tiff))
            let base = folder.appendingPathComponent(name + "-\(i)")
            try png.write(to: base.appendingPathExtension("png"))
            try tiff.write(to: base.appendingPathExtension("tiff"))
            let actual = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(actual.pixelsWide, expected[i].width, name)
            XCTAssertEqual(actual.pixelsHigh, expected[i].height, name)
            XCTAssertTrue(try rgb(try XCTUnwrap(actual.cgImage)) == rgb(expected[i]), name)
        }
    }

    private func verifyMove(_ data: Data, name: String, spot: Hotspot, rect: CGRect) throws {
        typealias Editor = PDFContentStreamEditor
        var plan = Editor.PageEditPlan()
        let target = rect.offsetBy(dx: 300, dy: 0)
        plan.moves = [.init(origRect: rect, newRect: target, imageName: spot.imageName,
                            sliceNames: spot.sliceNames, sliceRects: spot.sliceRects, drawIndex: spot.drawIndex,
                            isVectorGraphic: false, fallbackCGImage: nil, fallbackMaskColor: .white)]
        var parser = Editor.PDFIncrementalFile(data: data, cacheHandle: nil)
        XCTAssertTrue(parser.parseLatestXRef())
        let tail = try XCTUnwrap(Editor.buildIncrementalTail(editsByPage: [0: plan], parser: &parser,
                                                           cacheHandle: nil, compressStreams: true))
        let url = folder.appendingPathComponent(name + "-moved.pdf")
        try (data + tail).write(to: url)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(reopened.page(at: 0))
        let spots = extractor.imageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(spots.count, 2)
        let moved = try XCTUnwrap(spots.first { $0.sliceNames != nil })
        XCTAssertEqual(moved.sliceNames?.count, spot.sliceNames?.count)
        XCTAssertEqual(moved.pdfRect(in: page.bounds(for: .mediaBox)).minX, target.minX, accuracy: 0.001)
    }

    private func rgb(_ image: CGImage) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(ctx.data), count: image.width*image.height*4)
    }

    func testContiguousBands() throws {
        try check("rows2", rows: true, cuts: [0,99,198])
        try check("rows3", rows: true, cuts: [0,66,132,198], scale: 2)
        try check("columns2", rows: false, cuts: [0,138,276])
        try check("columns3", rows: false, cuts: [0,91,181,276], scale: 2)
        try check("thin", rows: true, cuts: [0,42,84,126])
        try check("neighbor", rows: true, cuts: [0,99,198], extra: true)
    }

    func testThreeBandsNextToAnotherPicture() throws {
        try check("neighbor3", rows: true, cuts: [0,66,132,198], extra: true)
    }

    func testMagnifiedPlacementKeepsNativePixelCount() throws {
        try check("magnified", rows: true, cuts: [0,66,132,198], scale: 0.75)
    }

    func testIndependentPanels() throws {
        try check("rowPanels", rows: true, cuts: [0,99,198], panels: true)
        try check("columnPanels", rows: false, cuts: [0,92,184,276], panels: true)
        try check("thinPanels", rows: true, cuts: [0,42,84,126], panels: true)
        try check("gutter", rows: false, cuts: [0,138,276], gap: 0.2)
    }

    func testMissingBandCannotProducePartialImage() throws {
        let doc = PDFFixture.makeDocument(pages: [.init(images: [
            .init(image: PDFFixture.photoLikeImage(), rect: CGRect(x: 40, y: 40, width: 120, height: 80))
        ])])
        let ref = try XCTUnwrap(doc.page(at: 0)?.pageRef)
        let first = try XCTUnwrap(PDFImageScanner().scan(pageRef: ref).first)
        XCTAssertNil(NativePDFExtractor.stitchNativeSlices(sliceNames: [first.name, "Missing"], on: ref))
        XCTAssertNil(NativePDFExtractor.stitchNativeSlices(sliceNames: [first.name], sliceRects: [], on: ref))
        XCTAssertNil(NativePDFExtractor.stitchNativeSlices(sliceNames: [first.name],
            sliceRects: [first.rect.offsetBy(dx: 200, dy: 0)], on: ref))
    }
}
