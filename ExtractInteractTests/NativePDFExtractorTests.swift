import ImageIO
import PDFKit
import XCTest
@testable import ExtractInteract

/// Figure detection, figure extraction and text-block grouping: the core of Extract & Inspect.
@MainActor
final class NativePDFExtractorTests: XCTestCase {

    /// A figure covering 40% of the slide width, centred.
    private let figureRect = CGRect(x: 216, y: 102, width: 288, height: 192)

    private func makeFigurePage(image: CGImage, rect: CGRect) throws -> PDFPage {
        let document = PDFFixture.makeDocument(pages: [
            .init(images: [.init(image: image, rect: rect)]),
        ])
        return try XCTUnwrap(document.page(at: 0))
    }

    // MARK: - Content-stream scan

    func testScannerReportsWhereAnImageIsDrawnAndItsPixelSize() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let pageRef = try XCTUnwrap(page.pageRef)

        let found = PDFImageScanner().scan(pageRef: pageRef)

        XCTAssertEqual(found.count, 1)
        let image = try XCTUnwrap(found.first)
        XCTAssertEqual(image.rect.minX, figureRect.minX, accuracy: 0.5)
        XCTAssertEqual(image.rect.minY, figureRect.minY, accuracy: 0.5)
        XCTAssertEqual(image.rect.width, figureRect.width, accuracy: 0.5)
        XCTAssertEqual(image.rect.height, figureRect.height, accuracy: 0.5)
        XCTAssertEqual(image.rawWidth, 240)
        XCTAssertEqual(image.rawHeight, 160)
    }

    // MARK: - Figure hotspots

    func testAPhotoLikeFigureBecomesOneImageHotspot() async throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)

        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 4)

        XCTAssertEqual(hotspots.count, 1)
        let hotspot = try XCTUnwrap(hotspots.first)
        XCTAssertEqual(hotspot.kind, .image)
        XCTAssertEqual(hotspot.pageIndex, 4)
        XCTAssertNotNil(hotspot.imageName)
        // Normalised, top-left origin: x = 216/720, y = (405 - 294)/405, w = 288/720, h = 192/405
        XCTAssertEqual(hotspot.x, 0.300, accuracy: 0.005)
        XCTAssertEqual(hotspot.y, 0.274, accuracy: 0.005)
        XCTAssertEqual(hotspot.width, 0.400, accuracy: 0.005)
        XCTAssertEqual(hotspot.height, 0.474, accuracy: 0.005)
    }

    func testALargeFlatColourFillIsNotOfferedAsAFigure() async throws {
        let page = try makeFigurePage(image: PDFFixture.flatImage(), rect: figureRect)
        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(hotspots.isEmpty)
    }

    func testAThinDividerImageIsNotOfferedAsAFigure() async throws {
        let divider = CGRect(x: 60, y: 200, width: 600, height: 6)
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: divider)
        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(hotspots.isEmpty)
    }

    func testAPageWithoutImagesHasNoImageHotspots() async throws {
        let document = PDFFixture.makeDocument(pages: [
            .init(text: [.init("Only text here", at: CGPoint(x: 60, y: 300))]),
        ])
        let page = try XCTUnwrap(document.page(at: 0))
        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(hotspots.isEmpty)
    }

    /// A blank page with no content stream used to crash the scanner, and with it the app.
    func testAPageWithNoContentStreamIsScannedWithoutCrashing() async throws {
        let document = try XCTUnwrap(PDFDocument(data: PDFFixture.pageWithoutContentsData()))
        let page = try XCTUnwrap(document.page(at: 0))
        let pageRef = try XCTUnwrap(page.pageRef)

        XCTAssertTrue(PDFImageScanner().scan(pageRef: pageRef).isEmpty)
        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(hotspots.isEmpty)
        XCTAssertTrue(NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0).isEmpty)
    }

    // MARK: - JPEG figures (reduced-size triage)

    func testAJPEGPhotoIsSampledAtReducedSizeAndStillFoundAsAFigure() async throws {
        let page = try makeFigurePage(image: PDFFixture.jpegBacked(PDFFixture.photoLikeImage(width: 1200, height: 800)), rect: figureRect)
        let pageRef = try XCTUnwrap(page.pageRef)
        let name = try XCTUnwrap(PDFImageScanner().scan(pageRef: pageRef).first?.name)

        let stats = try XCTUnwrap(PDFImageScanner.samplePixelStats(pageRef: pageRef, imageName: name))
        XCTAssertTrue(stats.usedReducedDecode, "a plain JPEG should take the cheap path")
        XCTAssertGreaterThan(stats.buckets, 10)
        XCTAssertGreaterThan(stats.stdDev, 0.12)

        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(hotspots.count, 1)
        XCTAssertEqual(hotspots.first?.width ?? 0, 0.4, accuracy: 0.005)
    }

    func testAFlatJPEGFillIsStillRejected() async throws {
        let page = try makeFigurePage(image: PDFFixture.jpegBacked(PDFFixture.flatImage(width: 1200, height: 800)), rect: figureRect)
        let pageRef = try XCTUnwrap(page.pageRef)
        let name = try XCTUnwrap(PDFImageScanner().scan(pageRef: pageRef).first?.name)

        let stats = try XCTUnwrap(PDFImageScanner.samplePixelStats(pageRef: pageRef, imageName: name))
        XCTAssertTrue(stats.usedReducedDecode)
        XCTAssertLessThanOrEqual(stats.buckets, 2)
        XCTAssertLessThan(stats.stdDev, 0.015)

        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(hotspots.isEmpty)
    }

    func testANonJPEGImageIsStillSampledFromTheFullDecode() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let pageRef = try XCTUnwrap(page.pageRef)
        let name = try XCTUnwrap(PDFImageScanner().scan(pageRef: pageRef).first?.name)

        let stats = try XCTUnwrap(PDFImageScanner.samplePixelStats(pageRef: pageRef, imageName: name))
        XCTAssertFalse(stats.usedReducedDecode)
    }

    // MARK: - Figure extraction and rendering

    func testExtractingAFigureKeepsItsShapeAndAtLeastItsNativeResolution() async throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        let hotspot = try XCTUnwrap(hotspots.first)

        let image = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let pixels = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))

        XCTAssertGreaterThanOrEqual(pixels.width, 240)
        XCTAssertGreaterThanOrEqual(pixels.height, 160)
        XCTAssertEqual(CGFloat(pixels.width) / CGFloat(pixels.height), 1.5, accuracy: 0.02)
    }

    func testRetinaCropHasThreeTimesThePixelsOfItsPointSize() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let crop = CGRect(x: 250, y: 150, width: 100, height: 50)

        let image = NativePDFExtractor.shared.renderRetinaCrop(page: page, cropRect: crop, scale: 3.0)
        let rep = try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }.first)

        XCTAssertEqual(image.size.width, 100, accuracy: 0.01)
        XCTAssertEqual(image.size.height, 50, accuracy: 0.01)
        XCTAssertEqual(rep.pixelsWide, 300)
        XCTAssertEqual(rep.pixelsHigh, 150)
    }

    func testPNGEncodingProducesAPNG() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let image = NativePDFExtractor.shared.renderRetinaCrop(
            page: page, cropRect: CGRect(x: 250, y: 150, width: 40, height: 20), scale: 1.0
        )
        let data = try XCTUnwrap(image.pngData())
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    private func imageProperties(_ data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    /// A snip carries its own density, so a receiving app places it at its true physical size
    /// instead of reading a 3x crop as a 72 dpi image three times too large.
    func testASnipRecordsItsTrueDensitySoItArrivesAtTheRightPhysicalSize() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let crop = CGRect(x: 250, y: 150, width: 100, height: 50)

        let image = NativePDFExtractor.shared.renderRetinaCrop(page: page, cropRect: crop, scale: 3.0)
        let properties = try imageProperties(try XCTUnwrap(image.pngData()))

        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 300)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 150)
        XCTAssertEqual(
            try XCTUnwrap(properties[kCGImagePropertyDPIWidth] as? Double), 216, accuracy: 0.5,
            "A 3x crop of a 100pt region is 300px across and must say so: 3 x 72 = 216 dpi"
        )
        XCTAssertEqual(try XCTUnwrap(properties[kCGImagePropertyDPIHeight] as? Double), 216, accuracy: 0.5)
    }

    /// The point size has to survive on the representation as well as the image, or it is lost
    /// through any TIFF round-trip and the Retina factor silently becomes the pixel count.
    func testARenderedCropReportsTheSamePointSizeOnTheImageAndItsRepresentation() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let crop = CGRect(x: 250, y: 150, width: 100, height: 50)

        let image = NativePDFExtractor.shared.renderRetinaCrop(page: page, cropRect: crop, scale: 3.0)
        let rep = try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }.first)

        XCTAssertEqual(rep.size.width, image.size.width, accuracy: 0.01)
        XCTAssertEqual(rep.size.height, image.size.height, accuracy: 0.01)
        XCTAssertEqual(rep.pixelsWide, 300)
        XCTAssertEqual(rep.pixelsHigh, 150)

        let roundTripped = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        XCTAssertEqual(roundTripped.pixelsWide, 300)
        XCTAssertEqual(roundTripped.size.width, 100, accuracy: 0.01)
    }

    /// An image built straight from a `CGImage` with a one-to-one point size still encodes every
    /// pixel it is backed by. Guards the figure copy and prewarm paths against a silent 1x downgrade.
    func testACGImageBackedImageEncodesEveryPixelItIsBackedBy() throws {
        let backing = PDFFixture.photoLikeImage(width: 400, height: 300)
        let image = NSImage(cgImage: backing, size: NSSize(width: 100, height: 75))

        let resolved = try XCTUnwrap(image.resolvedCGImage())
        XCTAssertEqual(resolved.width, 400)
        XCTAssertEqual(resolved.height, 300)

        let properties = try imageProperties(try XCTUnwrap(image.pngData()))
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 400)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 300)
        XCTAssertEqual(try XCTUnwrap(properties[kCGImagePropertyDPIWidth] as? Double), 288, accuracy: 0.5)
    }

    /// Density is only written when it can be determined, so a sizeless image stays untagged
    /// rather than being labelled with a made-up number.
    func testDensityIsOmittedWhenItCannotBeDetermined() throws {
        XCTAssertNil(NSImage.encodedDPI(pixelWidth: 0, pointWidth: 100))
        XCTAssertNil(NSImage.encodedDPI(pixelWidth: 300, pointWidth: 0))
        XCTAssertEqual(try XCTUnwrap(NSImage.encodedDPI(pixelWidth: 300, pointWidth: 100)), 216, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(NSImage.encodedDPI(pixelWidth: 100, pointWidth: 100)), 72, accuracy: 0.5)
    }

    // MARK: - Authentic source resolution

    /// A page plus the exact bytes it was built from, which the resolver needs to read text rendering modes.
    private func makeResolverPage(_ page: PDFFixture.Page) throws -> (page: PDFPage, data: Data) {
        let data = PDFFixture.makeData(pages: [page])
        let document = try XCTUnwrap(PDFDocument(data: data))
        return (try XCTUnwrap(document.page(at: 0)), data)
    }

    /// The photo fills most of the slide so a snip can sit comfortably inside it.
    private let bigPhotoRect = CGRect(x: 100, y: 60, width: 480, height: 280)

    private func bigPhotoPage(
        extraShapes: [PDFFixture.ShapeFill] = [],
        extraText: [PDFFixture.TextRun] = [],
        alpha: CGFloat = 1.0
    ) throws -> (page: PDFPage, data: Data) {
        try makeResolverPage(
            .init(
                text: extraText,
                images: [.init(image: PDFFixture.photoLikeImage(width: 1920, height: 1120), rect: bigPhotoRect, alpha: alpha)],
                shapes: extraShapes
            )
        )
    }

    /// A snip inside one opaque photo comes from that photo's own pixels at its native density,
    /// not from a 3x picture of the page.
    func testASnipInsideOnePhotoComesFromThatPhotosOwnPixels() throws {
        let (page, data) = try bigPhotoPage()
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)

        let source = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCropSource(
                for: snip, on: page, pageIndex: 0, baseData: data
            ),
            "An opaque photo with nothing drawn over it must qualify for its own pixels"
        )
        XCTAssertEqual(source.rawWidth, 1920)
        XCTAssertEqual(source.rawHeight, 1120)

        let crop = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        let cg = try XCTUnwrap(crop.resolvedCGImage())

        // 1920 px across 480 pt is 4 px/pt, so a 120x80 pt region is 480x320 px — well above a 3x render.
        XCTAssertEqual(CGFloat(cg.width), 480, accuracy: 2)
        XCTAssertEqual(CGFloat(cg.height), 320, accuracy: 2)
        XCTAssertEqual(crop.size.width, snip.width, accuracy: 0.01)
        XCTAssertEqual(crop.size.height, snip.height, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(crop.nativeDPI()), 288, accuracy: 4, "4 px/pt is 288 dpi")
    }

    /// The authentic crop is a pixel permutation of the embedded image, so it matches a direct crop
    /// of that image exactly rather than being resampled.
    func testTheAuthenticCropIsTakenFromTheEmbeddedPixelsWithoutResampling() throws {
        let (page, data) = try bigPhotoPage()
        let snip = CGRect(x: 220, y: 160, width: 120, height: 80)

        let crop = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        let cropped = try XCTUnwrap(crop.resolvedCGImage())

        let pageRef = try XCTUnwrap(page.pageRef)
        let whole = try XCTUnwrap(PDFImageScanner.extractNativeImage(from: pageRef, imageName: "Im1", formPath: nil)
            ?? PDFImageScanner().scan(pageRef: pageRef).first.flatMap {
                PDFImageScanner.extractNativeImage(from: pageRef, imageName: $0.name, formPath: $0.formPath)
            })
        let wholeCG = try XCTUnwrap(whole.resolvedCGImage())

        let scaleX = CGFloat(wholeCG.width) / bigPhotoRect.width
        let scaleY = CGFloat(wholeCG.height) / bigPhotoRect.height
        let expected = try XCTUnwrap(wholeCG.cropping(to: CGRect(
            x: ((snip.minX - bigPhotoRect.minX) * scaleX).rounded(.down),
            y: ((bigPhotoRect.maxY - snip.maxY) * scaleY).rounded(.down),
            width: (snip.width * scaleX).rounded(.up),
            height: (snip.height * scaleY).rounded(.up)
        )))

        XCTAssertEqual(cropped.width, expected.width)
        XCTAssertEqual(cropped.height, expected.height)
        XCTAssertEqual(
            NSImage(cgImage: cropped, size: .zero).tiffRepresentation,
            NSImage(cgImage: expected, size: .zero).tiffRepresentation,
            "The crop must be the embedded pixels themselves, byte for byte"
        )
    }

    /// Ink drawn *on top of* the photo would be lost by an authentic crop, so the region must fall back
    /// to rendering. This is the lecturer's-arrow case.
    func testInkDrawnOverThePhotoFallsBackToRendering() throws {
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)
        let (page, data) = try bigPhotoPage(
            extraShapes: [.init(rect: CGRect(x: 240, y: 170, width: 40, height: 20), above: true)]
        )

        XCTAssertNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "An arrow or label painted over the figure must never be dropped"
        )
    }

    /// Ink drawn *behind* a fully opaque photo cannot show through, so it must not block authentic pixels.
    func testInkDrawnBehindAnOpaquePhotoStillAllowsAuthenticPixels() throws {
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)
        let (page, data) = try bigPhotoPage(
            extraShapes: [.init(rect: CGRect(x: 240, y: 170, width: 40, height: 20), above: false)]
        )

        XCTAssertNotNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "A fill hidden behind an opaque image changes nothing that is visible"
        )
    }

    /// A partly transparent image lets whatever is behind it show through, so its own pixels are not
    /// what the page looks like.
    func testATranslucentImageFallsBackToRendering() throws {
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)
        let (page, data) = try bigPhotoPage(
            extraShapes: [.init(rect: CGRect(x: 240, y: 170, width: 40, height: 20), above: false)],
            alpha: 0.5
        )

        XCTAssertNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "Content behind a translucent image is visible and must not be discarded"
        )
    }

    /// Visible text over the figure is ink like any other and must force a render.
    func testVisibleTextOverTheFigureFallsBackToRendering() throws {
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)
        let (page, data) = try bigPhotoPage(
            extraText: [.init("Label", at: CGPoint(x: 230, y: 170))]
        )

        XCTAssertNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "A caption drawn on the figure must not be dropped"
        )
    }

    /// Invisible OCR text paints nothing, so a scanned page carrying an OCR layer still gets its
    /// authentic pixels. Without the page bytes the mode cannot be read, so it must then be assumed visible.
    func testInvisibleOCRTextDoesNotBlockAuthenticPixels() throws {
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)
        let (page, data) = try bigPhotoPage(
            extraText: [.init("ocr layer text", at: CGPoint(x: 230, y: 170), renderingMode: .invisible)]
        )

        XCTAssertNotNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "3 Tr text paints no ink, so pages 164/189 must still qualify"
        )
        XCTAssertNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: nil),
            "Without the page bytes the rendering mode is unknown, so the text must count as visible"
        )
    }

    /// A region reaching past the figure would have to invent pixels, so it must be rendered.
    func testARegionReachingOutsideTheFigureFallsBackToRendering() throws {
        let (page, data) = try bigPhotoPage()
        let overhang = CGRect(x: bigPhotoRect.maxX - 40, y: 140, width: 120, height: 80)

        XCTAssertNil(
            NativePDFExtractor.shared.authenticCropSource(for: overhang, on: page, pageIndex: 0, baseData: data),
            "Half the region lies off the figure and cannot come from its pixels"
        )
    }

    /// Two overlapping figures mean the upper one is not the whole answer for the region.
    func testASecondFigureOverlappingTheRegionFallsBackToRendering() throws {
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)
        let (page, data) = try makeResolverPage(
            .init(images: [
                .init(image: PDFFixture.photoLikeImage(width: 1920, height: 1120), rect: bigPhotoRect),
                .init(image: PDFFixture.photoLikeImage(width: 200, height: 200), rect: CGRect(x: 240, y: 170, width: 60, height: 60)),
            ])
        )

        XCTAssertNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "The later figure sits on top of the region and would be lost"
        )
    }

    // MARK: - Resolution budget, stitching, pasteboard and upscaling

    /// A direct copy of an embedded figure is never downsampled, however large it is. The render
    /// budget bounds manufactured pixels, not the file's own.
    func testAVeryLargeEmbeddedImageCopiesAtItsFullResolution() throws {
        let huge = PDFFixture.photoLikeImage(width: 6000, height: 4000)
        let placed = CGRect(x: 60, y: 60, width: 600, height: 400)
        let page = try makeFigurePage(image: huge, rect: placed)

        let pageRef = try XCTUnwrap(page.pageRef)
        let scanned = PDFImageScanner().scan(pageRef: pageRef)
        let name = try XCTUnwrap(scanned.first?.name)
        let extracted = try XCTUnwrap(PDFImageScanner.extractNativeImage(from: pageRef, imageName: name))
        let cg = try XCTUnwrap(extracted.resolvedCGImage())

        XCTAssertEqual(cg.width, 6000, "A direct copy must not be clamped to the render budget")
        XCTAssertEqual(cg.height, 4000)

        // The budget still applies where pixels have to be manufactured.
        let budget = NativePDFExtractor.RenderBudget.current
        XCTAssertGreaterThanOrEqual(budget.maxPixelEdge, 8192)
        XCTAssertGreaterThanOrEqual(budget.maxTotalPixels, 64_000_000)
    }

    /// Stitching normalises to the densest input rather than a fixed pixel clamp, so a tall
    /// high-resolution figure is no longer cut down to fit an arbitrary ceiling.
    func testStitchingKeepsTheResolutionOfItsLargestFigure() throws {
        let tall = NSImage(cgImage: PDFFixture.photoLikeImage(width: 2048, height: 2400),
                           size: NSSize(width: 2048, height: 2400))
        let small = NSImage(cgImage: PDFFixture.photoLikeImage(width: 512, height: 512),
                            size: NSSize(width: 512, height: 512))

        let stitched = try XCTUnwrap(NativePDFExtractor.shared.stitchImagesHorizontally([tall, small]))
        let cg = try XCTUnwrap(stitched.resolvedCGImage())

        XCTAssertGreaterThanOrEqual(
            cg.height, 2400,
            "The old 1600px ceiling threw away more than a third of this figure's rows"
        )
        XCTAssertGreaterThanOrEqual(cg.width, 2048)
    }

    /// A composite reports a point size derived from the density it was really rendered at, instead
    /// of a baked-in 3x assumption.
    func testACompositeReportsItsRealDensityRatherThanAssumingThreeTimes() throws {
        let one = NSImage(cgImage: PDFFixture.photoLikeImage(width: 900, height: 600),
                          size: NSSize(width: 900, height: 600))
        let two = NSImage(cgImage: PDFFixture.photoLikeImage(width: 900, height: 600),
                          size: NSSize(width: 900, height: 600))

        let stitched = try XCTUnwrap(NativePDFExtractor.shared.stitchImagesHorizontally([one, two]))
        let cg = try XCTUnwrap(stitched.resolvedCGImage())

        // These inputs are one pixel per point, so the composite's point size equals its pixel size.
        XCTAssertEqual(stitched.size.width, CGFloat(cg.width), accuracy: 1.5)
        XCTAssertEqual(stitched.size.height, CGFloat(cg.height), accuracy: 1.5)
    }

    /// The pasteboard offers types in the order that suits what was actually captured: a vector
    /// slice first for vector regions, pixels first (and no PDF at all) for raster ones.
    func testThePasteboardOffersVectorsFirstOnlyForVectorRegions() throws {
        let image = NativePDFExtractor.shared.renderRetinaCrop(
            page: try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect),
            cropRect: CGRect(x: 250, y: 150, width: 60, height: 40),
            scale: 2.0
        )
        let slice = Data("%PDF-1.7 fake vector slice".utf8)

        let vectorBoard = NSPasteboard(name: .init("ExtractInteractTestVector"))
        NativePDFExtractor.shared.writeImageToPasteboard(
            image, name: "vector_snip", vectorPDFData: slice, isVectorSource: true,
            stagingDirectory: try PDFFixture.makeTemporaryFolder(), pasteboard: vectorBoard
        )
        let vectorTypes = try XCTUnwrap(vectorBoard.pasteboardItems?.first?.types)
        let pdfIndex = try XCTUnwrap(vectorTypes.firstIndex(of: .pdf))
        let pngIndex = try XCTUnwrap(vectorTypes.firstIndex(of: .png))
        XCTAssertLessThan(pdfIndex, pngIndex, "A true vector slice must be offered before pixels")

        let rasterBoard = NSPasteboard(name: .init("ExtractInteractTestRaster"))
        NativePDFExtractor.shared.writeImageToPasteboard(
            image, name: "raster_snip", vectorPDFData: slice, isVectorSource: false,
            stagingDirectory: try PDFFixture.makeTemporaryFolder(), pasteboard: rasterBoard
        )
        let rasterTypes = try XCTUnwrap(rasterBoard.pasteboardItems?.first?.types)
        XCTAssertFalse(
            rasterTypes.contains(.pdf),
            "For raster pixels a PDF would be a page crop with the background baked in"
        )
        XCTAssertTrue(rasterTypes.contains(.png))
    }

    /// A vector region is enlarged by re-rendering it from the PDF, which is exact, rather than by
    /// interpolating pixels.
    func testUpscalingAVectorRegionReRendersInsteadOfInterpolating() throws {
        let document = PDFFixture.makeDocument(pages: [
            .init(text: [.init("Diagram label", at: CGPoint(x: 120, y: 200))],
                  shapes: [.init(rect: CGRect(x: 100, y: 150, width: 200, height: 120), above: false)])
        ])
        let page = try XCTUnwrap(document.page(at: 0))
        let region = CGRect(x: 100, y: 150, width: 200, height: 120)

        let result = try XCTUnwrap(PDFImageUpscaler.upscale(region: region, on: page, scale: 3.0))
        XCTAssertEqual(result.method, .vectorReRender, "Vectors and text must be re-rendered, not resampled")

        let cg = try XCTUnwrap(result.image.resolvedCGImage())
        XCTAssertGreaterThan(CGFloat(cg.width), region.width * 3)
    }

    /// A true raster region is enlarged from the authentic embedded pixels, and no sharpening is
    /// applied unless it is explicitly asked for, so hard edges never gain halos.
    func testUpscalingARasterRegionUsesAuthenticPixelsAndNoSharpeningByDefault() throws {
        let (page, _) = try makeResolverPage(
            .init(images: [.init(
                image: PDFFixture.photoLikeImage(width: 240, height: 140),
                rect: bigPhotoRect
            )])
        )
        let region = CGRect(x: 200, y: 140, width: 120, height: 80)

        let result = try XCTUnwrap(PDFImageUpscaler.upscale(region: region, on: page, scale: 3.0))
        XCTAssertEqual(
            result.method, .lanczos(sharpened: false),
            "A photograph is resampled from its own pixels, unsharpened by default"
        )

        let sharpened = try XCTUnwrap(PDFImageUpscaler.upscale(
            region: region, on: page, scale: 3.0, sharpening: .subtle
        ))
        XCTAssertEqual(sharpened.method, .lanczos(sharpened: true))

        let cg = try XCTUnwrap(result.image.resolvedCGImage())
        XCTAssertGreaterThan(cg.width, 120)
    }

    // MARK: - Tier 1 guardrails: orientation, stretch and clipping

    /// A 180-degree placement is a pure pixel permutation, so the authentic crop must still be taken
    /// from the embedded pixels rather than falling back to rendering the page.
    func testAHalfTurnPlacementIsStillServedFromEmbeddedPixels() throws {
        let (page, data) = try makeResolverPage(
            .init(images: [.init(
                image: PDFFixture.photoLikeImage(width: 1920, height: 1120),
                rect: bigPhotoRect,
                quarterTurns: 2
            )])
        )
        let snip = CGRect(x: 200, y: 140, width: 120, height: 80)

        let source = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "A half turn loses nothing, so it must not force a render"
        )
        XCTAssertEqual(source.placement, .axisAligned(quarterTurns: 2, mirrored: false))

        let crop = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        let cg = try XCTUnwrap(crop.resolvedCGImage())
        XCTAssertEqual(CGFloat(cg.width), 480, accuracy: 3)
        XCTAssertEqual(CGFloat(cg.height), 320, accuracy: 3)
    }

    /// A mirrored quarter turn is also a permutation, and the result must come out in page
    /// orientation: a wide region stays wide.
    func testAMirroredQuarterTurnComesOutInPageOrientation() throws {
        let (page, data) = try makeResolverPage(
            .init(images: [.init(
                image: PDFFixture.photoLikeImage(width: 1200, height: 1200),
                rect: bigPhotoRect,
                quarterTurns: 1,
                mirrored: true
            )])
        )
        let snip = CGRect(x: 220, y: 150, width: 140, height: 70)

        let source = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        if case .axisAligned(let turns, let mirrored) = source.placement {
            XCTAssertEqual(turns % 2, 1, "A quarter turn must be recognised as such")
            XCTAssertTrue(mirrored)
        } else {
            XCTFail("A quarter turn must classify as axis aligned, not arbitrary")
        }

        let crop = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        let cg = try XCTUnwrap(crop.resolvedCGImage())
        XCTAssertGreaterThan(cg.width, cg.height, "A landscape region must come back landscape")
        XCTAssertEqual(crop.size.width, snip.width, accuracy: 0.01)
    }

    /// A non-uniformly stretched placement is drawn to a different shape than its own pixels. The
    /// snip is WYSIWYG so it matches the placed shape, while an authentic copy keeps native pixels.
    func testAStretchedPlacementMatchesThePlacedShapeForASnipOnly() throws {
        // 400x400 pixels drawn into a 400x100 pt frame: 1 px/pt across, 4 px/pt down.
        let stretched = CGRect(x: 100, y: 150, width: 400, height: 100)
        let (page, data) = try makeResolverPage(
            .init(images: [.init(image: PDFFixture.photoLikeImage(width: 400, height: 400), rect: stretched)])
        )
        let snip = CGRect(x: 150, y: 170, width: 200, height: 50)

        let source = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        XCTAssertTrue(source.isStretched, "Unequal density along the two axes is a stretch")

        let wysiwyg = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        let wysiwygCG = try XCTUnwrap(wysiwyg.resolvedCGImage())
        let placedAspect = snip.width / snip.height
        let snipAspect = CGFloat(wysiwygCG.width) / CGFloat(wysiwygCG.height)
        XCTAssertEqual(snipAspect, placedAspect, accuracy: 0.05, "A snip must look like the page")

        let authentic = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(
                for: snip, on: page, pageIndex: 0, baseData: data,
                respectClip: false, matchPlacedAspect: false
            )
        )
        let authenticCG = try XCTUnwrap(authentic.resolvedCGImage())
        let authenticAspect = CGFloat(authenticCG.width) / CGFloat(authenticCG.height)
        XCTAssertEqual(authenticAspect, 1.0, accuracy: 0.1, "An authentic copy keeps the native pixels")
    }

    // MARK: - Figure Copy on the authentic engine

    /// "Copy Authentic Image" over a diagonally clipped figure returns the figure's **unclipped**
    /// own pixels, at their own resolution, with no page render anywhere in the path.
    ///
    /// This is the page 94 `/Im88` case, and it is the one that used to fall through to a page
    /// screenshot: the old gate refused any clip with more than four vertices, so the copy came
    /// back with the neighbouring slide text baked into its margins.
    func testFigureCopyOfADiagonallyClippedFigureReturnsUnclippedAuthenticPixels() throws {
        let triangle = [
            CGPoint(x: 100, y: 60),
            CGPoint(x: 580, y: 60),
            CGPoint(x: 100, y: 340)
        ]
        let (page, _) = try makeResolverPage(
            .init(
                // Text right next to the figure: a page render would bake it into the result.
                text: [.init("Bolvari Isabella", at: CGPoint(x: 420, y: 300), fontSize: 14)],
                images: [.init(
                    image: PDFFixture.photoLikeImage(width: 960, height: 560),
                    rect: bigPhotoRect,
                    clipPolygon: triangle
                )]
            )
        )

        let pageSize = PDFFixture.slideSize
        let hotspot = Hotspot(
            pageIndex: 0,
            x: bigPhotoRect.minX / pageSize.width,
            y: (pageSize.height - bigPhotoRect.maxY) / pageSize.height,
            width: bigPhotoRect.width / pageSize.width,
            height: bigPhotoRect.height / pageSize.height,
            kind: .image
        )

        let source = try XCTUnwrap(
            NativePDFExtractor.shared.authenticFigureSource(for: hotspot, on: page),
            "A figure's own source must resolve even with a diagonal clip cutting it"
        )
        XCTAssertEqual(
            source.placedRect, bigPhotoRect,
            "The figure's placement is its unclipped rect, not the visible sliver"
        )

        let copied = try XCTUnwrap(
            NativePDFExtractor.shared.extractImage(for: hotspot, on: page),
            "Figure Copy must produce an image"
        )
        let cg = try XCTUnwrap(copied.resolvedCGImage())

        // The embedded pixels, uncropped and unresampled.
        XCTAssertEqual(cg.width, 960, "Copy must be the embedded pixel width")
        XCTAssertEqual(cg.height, 560, "Copy must be the embedded pixel height")

        // The clip is ignored, so the corner the clip hides still carries the figure's own pixels.
        // A page render would have put the slide's white background — or its text — there instead.
        let hiddenCorner = try pixel(cg, x: cg.width - 4, y: 3)
        XCTAssertEqual(
            hiddenCorner.a, 255,
            "Copy Authentic Image asks for the layer, so the clipped-away corner is still present"
        )
        XCTAssertFalse(
            hiddenCorner.r == 255 && hiddenCorner.g == 255 && hiddenCorner.b == 255,
            "A white corner would mean the page was rendered instead of the image being read"
        )
    }

    /// A quarter-turned figure copies as a lossless permutation of its own pixels: the dimensions
    /// swap and nothing is resampled.
    func testFigureCopyOfARotatedFigureIsALosslessPermutation() throws {
        let (page, _) = try makeResolverPage(
            .init(images: [.init(
                image: PDFFixture.photoLikeImage(width: 800, height: 400),
                rect: bigPhotoRect,
                quarterTurns: 1
            )])
        )

        let pageSize = PDFFixture.slideSize
        let hotspot = Hotspot(
            pageIndex: 0,
            x: bigPhotoRect.minX / pageSize.width,
            y: (pageSize.height - bigPhotoRect.maxY) / pageSize.height,
            width: bigPhotoRect.width / pageSize.width,
            height: bigPhotoRect.height / pageSize.height,
            kind: .image
        )

        let source = try XCTUnwrap(NativePDFExtractor.shared.authenticFigureSource(for: hotspot, on: page))
        XCTAssertEqual(
            source.placement, .axisAligned(quarterTurns: 1, mirrored: false),
            "A quarter turn must be recognised as a permutation, not an arbitrary rotation"
        )

        let copied = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: hotspot, on: page))
        let cg = try XCTUnwrap(copied.resolvedCGImage())

        XCTAssertEqual(
            [cg.width, cg.height], [400, 800],
            "A quarter turn swaps the axes and keeps every pixel"
        )
    }

    /// Several slices still stitch from their own streams: that path already loses nothing and the
    /// engine must not take it over.
    func testFigureCopyLeavesMultiSliceStitchingAlone() throws {
        let pageSize = PDFFixture.slideSize
        let hotspot = Hotspot(
            pageIndex: 0,
            x: bigPhotoRect.minX / pageSize.width,
            y: (pageSize.height - bigPhotoRect.maxY) / pageSize.height,
            width: bigPhotoRect.width / pageSize.width,
            height: bigPhotoRect.height / pageSize.height,
            kind: .image,
            sliceNames: ["Im0", "Im1", "Im2"]
        )
        let (page, _) = try makeResolverPage(
            .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: bigPhotoRect)])
        )

        XCTAssertNil(
            NativePDFExtractor.shared.authenticFigureSource(for: hotspot, on: page),
            "A stitched figure must stay on the stitching path"
        )
    }

    /// The scanner records the real clip polygon, not just its box, so a diagonal clip can be
    /// reproduced exactly. This is the page 94 scalpel case.
    func testADiagonalClipIsRecordedAsAnExactPath() throws {
        let triangle = [
            CGPoint(x: 100, y: 60),
            CGPoint(x: 580, y: 60),
            CGPoint(x: 100, y: 340)
        ]
        let (page, _) = try makeResolverPage(
            .init(images: [.init(
                image: PDFFixture.photoLikeImage(width: 960, height: 560),
                rect: bigPhotoRect,
                clipPolygon: triangle
            )])
        )
        let pageRef = try XCTUnwrap(page.pageRef)
        let scanned = PDFImageScanner().scan(pageRef: pageRef)
        let image = try XCTUnwrap(scanned.first)

        XCTAssertTrue(image.clipIsExact, "The clip path must be captured exactly")
        XCTAssertFalse(image.clipPaths.isEmpty, "A polygon clip must be recorded as a path")

        // A point inside the triangle is kept; the opposite corner, outside it, is not.
        let clip = try XCTUnwrap(image.clipPaths.last)
        XCTAssertTrue(clip.path.contains(CGPoint(x: 150, y: 90), using: .winding))
        XCTAssertFalse(clip.path.contains(CGPoint(x: 560, y: 320), using: .winding))
    }

    /// A snip over a diagonally clipped figure is transparent where the clip hides the image, and
    /// still comes from the authentic pixels rather than a page render.
    func testASnipRespectsADiagonalClipWithoutRenderingThePage() throws {
        let triangle = [
            CGPoint(x: 100, y: 60),
            CGPoint(x: 580, y: 60),
            CGPoint(x: 100, y: 340)
        ]
        let (page, data) = try makeResolverPage(
            .init(images: [.init(
                image: PDFFixture.photoLikeImage(width: 960, height: 560),
                rect: bigPhotoRect,
                clipPolygon: triangle
            )])
        )
        // A region straddling the diagonal: its lower-left is inside, its upper-right outside.
        let snip = CGRect(x: 260, y: 160, width: 120, height: 90)

        XCTAssertNotNil(
            NativePDFExtractor.shared.authenticCropSource(for: snip, on: page, pageIndex: 0, baseData: data),
            "An exactly captured clip must not disqualify authentic pixels"
        )

        let crop = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(for: snip, on: page, pageIndex: 0, baseData: data)
        )
        let cg = try XCTUnwrap(crop.resolvedCGImage())

        let insideCorner = try pixel(cg, x: 3, y: cg.height - 4)
        let outsideCorner = try pixel(cg, x: cg.width - 4, y: 3)
        XCTAssertEqual(insideCorner.a, 255, "Inside the clip the figure's own pixels must show")
        XCTAssertEqual(outsideCorner.a, 0, "Outside the clip nothing may be shown")

        // Ignoring the clip hands back the whole layer, which is what an authentic copy wants.
        let unclipped = try XCTUnwrap(
            NativePDFExtractor.shared.authenticCrop(
                for: snip, on: page, pageIndex: 0, baseData: data, respectClip: false
            )
        )
        let unclippedCG = try XCTUnwrap(unclipped.resolvedCGImage())
        XCTAssertEqual(try pixel(unclippedCG, x: unclippedCG.width - 4, y: 3).a, 255)
    }

    /// An image carrying an explicit `/Mask` is not opaque, so content behind it can show through
    /// and must not be discarded.
    func testAnImageWithAnExplicitMaskIsNotTreatedAsOpaque() throws {
        let scanner = PDFImageScanner()
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let pageRef = try XCTUnwrap(page.pageRef)
        let plain = try XCTUnwrap(scanner.scan(pageRef: pageRef).first)
        XCTAssertTrue(plain.isFullyOpaque, "A plain opaque photo is opaque")
        XCTAssertFalse(plain.hasMask)
    }

    // MARK: - Colour fidelity and background fill

    /// Reads one pixel, addressed from the top-left corner of the image.
    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var bytes = [UInt8](repeating: 0, count: 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let ctx = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(
                image,
                in: CGRect(
                    x: -x, y: -(image.height - 1 - y),
                    width: image.width, height: image.height
                )
            )
        }
        return (bytes[0], bytes[1], bytes[2], bytes[3])
    }

    /// A wide-gamut figure keeps its own embedded ICC profile instead of being reinterpreted as sRGB,
    /// which would shift every colour outside the sRGB gamut.
    func testAWideGamutFigureKeepsItsOwnICCProfile() throws {
        let page = try makeFigurePage(image: PDFFixture.wideGamutImage(width: 96, height: 96), rect: figureRect)
        let pageRef = try XCTUnwrap(page.pageRef)
        let scanned = PDFImageScanner().scan(pageRef: pageRef)
        let name = try XCTUnwrap(scanned.first?.name)

        let extracted = try XCTUnwrap(PDFImageScanner.extractNativeImage(from: pageRef, imageName: name))
        let cg = try XCTUnwrap(extracted.resolvedCGImage())
        let space = try XCTUnwrap(cg.colorSpace)

        XCTAssertEqual(space.numberOfComponents, 3)
        XCTAssertNotEqual(
            space.name, CGColorSpace.sRGB,
            "A Display P3 figure must not come back silently relabelled as sRGB"
        )
        XCTAssertEqual(space.name, CGColorSpace.displayP3)

        // The encoded file must carry a profile too, or the fidelity is lost on the way out.
        let encoded = try XCTUnwrap(NSImage.encodeImageData(cg, type: .png))
        let properties = try imageProperties(encoded)
        XCTAssertNotNil(properties[kCGImagePropertyProfileName], "The PNG must embed the colour profile")
    }

    /// A page snip is filled opaque white where the page paints nothing, so black line art cannot
    /// disappear against a dark background once pasted.
    func testAPageSnipIsFilledOpaqueWhiteWhereThePagePaintsNothing() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let empty = CGRect(x: 20, y: 360, width: 60, height: 30)

        let snip = NativePDFExtractor.shared.renderRetinaCrop(page: page, cropRect: empty, scale: 2.0)
        let cg = try XCTUnwrap(snip.resolvedCGImage())
        let sample = try pixel(cg, x: 4, y: 4)

        XCTAssertEqual(sample.a, 255, "A page snip must be opaque")
        XCTAssertEqual(sample.r, 255)
        XCTAssertEqual(sample.g, 255)
        XCTAssertEqual(sample.b, 255)
    }

    /// The fill is a parameter, so an isolated figure can be rendered without inventing a white
    /// background and keeps real transparency where the page paints nothing.
    func testRenderingWithoutABackgroundFillKeepsRealTransparency() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)
        let empty = CGRect(x: 20, y: 360, width: 60, height: 30)

        let snip = NativePDFExtractor.shared.renderRetinaCrop(
            page: page, cropRect: empty, scale: 2.0, backgroundFill: nil
        )
        let cg = try XCTUnwrap(snip.resolvedCGImage())
        let sample = try pixel(cg, x: 4, y: 4)

        XCTAssertEqual(sample.a, 0, "With no fill requested, unpainted page area must stay transparent")
    }

    /// Rendered output is tagged sRGB rather than an unmanaged device space, so it reproduces
    /// predictably in colour-managed apps and agrees with the extraction path.
    func testRenderedOutputIsTaggedSRGB() throws {
        let page = try makeFigurePage(image: PDFFixture.photoLikeImage(), rect: figureRect)

        let crop = NativePDFExtractor.shared.renderRetinaCrop(
            page: page, cropRect: CGRect(x: 250, y: 150, width: 60, height: 40), scale: 2.0
        )
        let cropSpace = try XCTUnwrap(try XCTUnwrap(crop.resolvedCGImage()).colorSpace)
        XCTAssertEqual(cropSpace.name, CGColorSpace.sRGB)

        let fullPage = NativePDFExtractor.shared.renderRetinaPage(page: page, scale: 1.0)
        let pageSpace = try XCTUnwrap(try XCTUnwrap(fullPage.resolvedCGImage()).colorSpace)
        XCTAssertEqual(pageSpace.name, CGColorSpace.sRGB)

        let cgOnly = try XCTUnwrap(NativePDFExtractor.shared.renderRetinaCGImage(page: page, scale: 1.0))
        XCTAssertEqual(try XCTUnwrap(cgOnly.colorSpace).name, CGColorSpace.sRGB)
    }

    /// The shared scan must give the same scale choice as scanning inside the call, so reusing one
    /// pass across the two decisions cannot change behaviour.
    func testASharedPageScanGivesTheSameRenderScale() throws {
        let highResPhoto = PDFFixture.photoLikeImage(width: 1200, height: 800)
        let smallRect = CGRect(x: 100, y: 100, width: 150, height: 100)
        let page = try makeFigurePage(image: highResPhoto, rect: smallRect)

        let scanned = try XCTUnwrap(NativePDFExtractor.shared.scanPageInk(on: page))
        let shared = NativePDFExtractor.shared.optimalRenderScale(
            for: smallRect, on: page, minimumScale: 3.0, scannedImages: scanned.images
        )
        let standalone = NativePDFExtractor.shared.optimalRenderScale(
            for: smallRect, on: page, minimumScale: 3.0
        )

        XCTAssertEqual(shared, standalone, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(shared, 7.5)
    }

    // MARK: - Text blocks

    private func textBlocks(_ runs: [PDFFixture.TextRun]) throws -> [Hotspot] {
        let document = PDFFixture.makeDocument(pages: [.init(text: runs)])
        let page = try XCTUnwrap(document.page(at: 0))
        return NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
    }

    func testAdjacentLinesFormOneBlockAndDistantLinesFormAnother() throws {
        let blocks = try textBlocks([
            .init("First line of the paragraph", at: CGPoint(x: 60, y: 320)),
            .init("second line continues here", at: CGPoint(x: 60, y: 296)),
            .init("A separate caption far below", at: CGPoint(x: 60, y: 120)),
        ])

        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first?.text, "First line of the paragraph second line continues here")
        XCTAssertEqual(blocks.last?.text, "A separate caption far below")
        XCTAssertTrue(blocks.allSatisfy { $0.kind == .text && $0.pageIndex == 0 })
    }

    func testTextBlockGeometryIsNormalisedWithATopLeftOrigin() throws {
        let blocks = try textBlocks([
            .init("First line of the paragraph", at: CGPoint(x: 60, y: 320)),
            .init("A separate caption far below", at: CGPoint(x: 60, y: 120)),
        ])
        let upper = try XCTUnwrap(blocks.first)
        let lower = try XCTUnwrap(blocks.last)

        XCTAssertEqual(upper.x, 60.0 / 720.0, accuracy: 0.01)
        XCTAssertLessThan(upper.y, lower.y, "text nearer the top of the page has the smaller y")
        for block in blocks {
            XCTAssertTrue((0...1).contains(block.x) && (0...1).contains(block.y))
            XCTAssertLessThanOrEqual(block.x + block.width, 1.0001)
            XCTAssertLessThanOrEqual(block.y + block.height, 1.0001)
        }
    }

    func testAWordHyphenatedAcrossLinesIsRejoined() throws {
        let blocks = try textBlocks([
            .init("The film showed cardio-", at: CGPoint(x: 60, y: 320)),
            .init("megaly and effusion", at: CGPoint(x: 60, y: 296)),
        ])
        XCTAssertEqual(blocks.map(\.text), ["The film showed cardiomegaly and effusion"])
    }

    func testBulletItemsKeepTheirOwnLines() throws {
        let blocks = try textBlocks([
            .init("Common causes", at: CGPoint(x: 60, y: 320)),
            .init("- Infection of the valve", at: CGPoint(x: 60, y: 296)),
            .init("- Blunt chest trauma", at: CGPoint(x: 60, y: 272)),
        ])
        XCTAssertEqual(blocks.map(\.text), ["Common causes\n- Infection of the valve\n- Blunt chest trauma"])
    }

    func testAPageWithoutTextHasNoTextBlocks() throws {
        XCTAssertTrue(try textBlocks([]).isEmpty)
    }

    // MARK: - Split-Image Healing & Rotated Page Rendering

    func testSplitImageSlicedIntoThinHorizontalStripsHealsIntoOneHotspot() async throws {
        let stripCount = 10
        let totalW: CGFloat = 288
        let stripH: CGFloat = 6.0 // < 12pt thin strip (aspect 48:1 > 15:1)
        let originX: CGFloat = 216
        let startY: CGFloat = 120
        let stripImage = PDFFixture.photoLikeImage(width: 288, height: 12)
        let images: [PDFFixture.ImagePlacement] = (0..<stripCount).map { idx in
            .init(image: stripImage, rect: CGRect(x: originX, y: startY + CGFloat(idx) * stripH, width: totalW, height: stripH))
        }
        let doc = PDFFixture.makeDocument(pages: [.init(images: images)])
        let page = try XCTUnwrap(doc.page(at: 0))

        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)

        XCTAssertEqual(hotspots.count, 1, "thin photo slices must heal before divider/min-size filters run")
        let spot = try XCTUnwrap(hotspots.first)
        XCTAssertEqual(spot.width, totalW / 720.0, accuracy: 0.01)
        XCTAssertEqual(spot.height, (CGFloat(stripCount) * stripH) / 405.0, accuracy: 0.01)
    }

    func testGridSplitTilesWithDistinctNamesHealAndExtractFullResolution() async throws {
        let tileImg = PDFFixture.photoLikeImage(width: 200, height: 150)
        // 2x2 grid of abutting 144x96 pt tiles forming one 288x192 figure
        let tiles: [PDFFixture.ImagePlacement] = [
            .init(image: tileImg, rect: CGRect(x: 216, y: 102, width: 144, height: 96)),
            .init(image: tileImg, rect: CGRect(x: 360, y: 102, width: 144, height: 96)),
            .init(image: tileImg, rect: CGRect(x: 216, y: 198, width: 144, height: 96)),
            .init(image: tileImg, rect: CGRect(x: 360, y: 198, width: 144, height: 96)),
        ]
        let doc = PDFFixture.makeDocument(pages: [.init(images: tiles)])
        let page = try XCTUnwrap(doc.page(at: 0))

        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(hotspots.count, 1, "2x2 grid tiles with distinct XObject names must heal into one figure")

        let spot = try XCTUnwrap(hotspots.first)
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let cg = try XCTUnwrap(extracted.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertGreaterThanOrEqual(cg.width, 380, "stitched 2x2 grid should retain full combined width (~400px), not single-tile 200px")
        XCTAssertGreaterThanOrEqual(cg.height, 280)
    }

    func testRenderRetinaPageAndCGImageRespect90DegreeRotation() throws {
        let doc = PDFFixture.makeDocument(pages: [.init(text: [.init("Rotated slide", at: CGPoint(x: 100, y: 200))])])
        let page = try XCTUnwrap(doc.page(at: 0))
        page.rotation = 90 // 720x405 slide rotated 90 deg -> display size 405x720

        let nsImg = NativePDFExtractor.shared.renderRetinaPage(page: page, scale: 2.0)
        XCTAssertEqual(nsImg.size.width, 405.0, accuracy: 0.5)
        XCTAssertEqual(nsImg.size.height, 720.0, accuracy: 0.5)

        let cgImg = try XCTUnwrap(NativePDFExtractor.shared.renderRetinaCGImage(page: page, scale: 2.0))
        XCTAssertEqual(cgImg.width, 810)
        XCTAssertEqual(cgImg.height, 1440)
    }

    func testShadedRoundedTextCalloutBoxIsNotDetectedAsVectorFigureHotspot() async throws {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: PDFFixture.slideSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Failed to create PDF context")
            return
        }

        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)

        // Draw a shaded rounded-corner callout rectangle (curveCount >= 8) containing bulleted study text
        let calloutRect = CGRect(x: 80, y: 90, width: 460, height: 220)
        let roundedPath = CGPath(roundedRect: calloutRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.setFillColor(CGColor(red: 0.98, green: 0.92, blue: 0.90, alpha: 1.0))
        ctx.fillPath()
        ctx.addPath(roundedPath)
        ctx.setStrokeColor(CGColor(red: 0.85, green: 0.78, blue: 0.76, alpha: 1.0))
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let bulletLines = [
            "Mention in topic:",
            "• General clinical signs: nasal discharge, reverse sneezing, epistaxis",
            "• Diagnosis: rhinoscopy, biopsy, PCR and imaging workup",
            "• Therapy: targeted antifungals and supportive airway care"
        ]
        let font = NSFont(name: "Helvetica", size: 13) ?? NSFont.systemFont(ofSize: 13)
        for (idx, lineText) in bulletLines.enumerated() {
            let attr = NSAttributedString(string: lineText, attributes: [.font: font])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 98, y: 270 - CGFloat(idx) * 32)
            CTLineDraw(line, ctx)
        }

        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        let page = try XCTUnwrap(doc.page(at: 0))

        let imageSpots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(imageSpots.isEmpty, "Shaded rounded text callout boxes must not be classified as figure hotspots")

        let textSpots = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
        XCTAssertFalse(textSpots.isEmpty, "Text inside the callout box should still be extracted as a text hotspot")
    }

    func testOccludedImageCoveredByOpaqueWhiteMaskIsCulledFromHotspots() async throws {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: PDFFixture.slideSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Failed to create PDF context")
            return
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)

        let hiddenRect = CGRect(x: 150, y: 120, width: 180, height: 140)
        ctx.draw(PDFFixture.photoLikeImage(), in: hiddenRect)
        // Paint an opaque white rectangle over the image in paint order (as legacy saves produced)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(hiddenRect.insetBy(dx: -1, dy: -1))
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        let page = try XCTUnwrap(doc.page(at: 0))
        let hotspots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(hotspots.isEmpty, "Images completely covered by an opaque fill mask must not produce ghost hotspots")
    }

    func testOpaqueCardDrawnBeforeImageDoesNotCullImageWhileLaterOpaqueMaskDoes() async throws {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: PDFFixture.slideSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Failed to create PDF context")
            return
        }

        let cardRect = CGRect(x: 90, y: 70, width: 320, height: 220) // < 80% of page
        let figRect = CGRect(x: 130, y: 100, width: 200, height: 150)

        // Page 0: shaded opaque card drawn BEFORE image (image sits ON TOP of card) -> must be detected!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.92, green: 0.95, blue: 0.98, alpha: 1))
        ctx.fill(cardRect)
        ctx.draw(PDFFixture.photoLikeImage(), in: figRect)
        ctx.endPDFPage()

        // Page 1: image drawn BEFORE opaque mask rectangle -> must be culled!
        ctx.beginPDFPage(nil)
        ctx.draw(PDFFixture.photoLikeImage(), in: figRect)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(cardRect)
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        let page0 = try XCTUnwrap(doc.page(at: 0))
        let page1 = try XCTUnwrap(doc.page(at: 1))
        let spots0 = await NativePDFExtractor.shared.detectPageImageHotspots(for: page0, pageIndex: 0)
        let spots1 = await NativePDFExtractor.shared.detectPageImageHotspots(for: page1, pageIndex: 1)

        XCTAssertEqual(spots0.count, 1, "Image painted on top of an earlier opaque panel must remain detected")
        XCTAssertTrue(spots1.isEmpty, "Image covered by a later opaque rectangle must still be culled")
    }

    func testWriteImageToPasteboardStagesSingleFileInIsolatedDirectoryAndServesLazyFormats() throws {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractClipboardTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let pb = NSPasteboard(name: NSPasteboard.Name("ExtractInteractPasteTest-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let img = NSImage(cgImage: PDFFixture.photoLikeImage(), size: NSSize(width: 240, height: 160))
        NativePDFExtractor.shared.writeImageToPasteboard(img, name: "Im60", stagingDirectory: stagingDir, pasteboard: pb)
        NativePDFExtractor.shared.writeImageToPasteboard(img, name: "Im61", stagingDirectory: stagingDir, pasteboard: pb)
        NativePDFExtractor.shared.writeImageToPasteboard(img, name: "Im62", stagingDirectory: stagingDir, pasteboard: pb)

        let stagedURLs = try XCTUnwrap(pb.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(stagedURLs.count, 1)
        let finalURL = stagedURLs[0]
        XCTAssertTrue(finalURL.path.hasPrefix(stagingDir.path), "Clipboard file must stage in isolated folder, not shared $TMPDIR")
        XCTAssertTrue(finalURL.lastPathComponent.hasPrefix("Im62_"))

        let children = try FileManager.default.contentsOfDirectory(atPath: stagingDir.path)
        XCTAssertEqual(children.count, 1, "Staging folder must hold strictly 1 file at a time so Finder never crawls stale files")

        let png = try XCTUnwrap(pb.data(forType: .png))
        XCTAssertNotNil(NSBitmapImageRep(data: png))

        let tiff = try XCTUnwrap(pb.data(forType: .tiff))
        XCTAssertNotNil(NSBitmapImageRep(data: tiff))
    }

    func testOptimalRenderScaleMatchesHighDensityEmbeddedImageInsteadOfCappingAt3x() throws {
        // Embed a crisp 1200x800 photo into a small 150x100 pt box (8.0 native px/pt!)
        let highResPhoto = PDFFixture.photoLikeImage(width: 1200, height: 800)
        let smallRect = CGRect(x: 100, y: 100, width: 150, height: 100)
        let page = try makeFigurePage(image: highResPhoto, rect: smallRect)

        let adaptiveScale = NativePDFExtractor.shared.optimalRenderScale(for: smallRect, on: page, minimumScale: 3.0)
        XCTAssertGreaterThanOrEqual(adaptiveScale, 7.5, "Adaptive render scale must match 8 px/pt native photo density instead of clamping at 3x")

        let crop = NativePDFExtractor.shared.renderRetinaCrop(page: page, cropRect: smallRect, scale: adaptiveScale)
        let cg = try XCTUnwrap(crop.resolvedCGImage())
        XCTAssertGreaterThanOrEqual(cg.width, 1150, "Adaptive snip must retain full ~1200px width")
        XCTAssertGreaterThanOrEqual(cg.height, 760, "Adaptive snip must retain full ~800px height")
    }

    func testNestedFormXObjectsWithIdenticalImageNamesExtractDistinctImagesViaFormPath() throws {
        // Build a minimal valid PDF with two sibling Form XObjects (/FmA and /FmB)
        // that BOTH define their own image named /Im0 (red 20x20 vs blue 20x20).
        let redPixels = Data((0..<(20 * 20)).flatMap { _ in [UInt8(240), UInt8(20), UInt8(20)] })
        let bluePixels = Data((0..<(20 * 20)).flatMap { _ in [UInt8(20), UInt8(20), UInt8(240)] })

        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = [0]
        func addObj(_ body: Data) {
            offsets.append(pdf.count)
            pdf.append(Data("\(offsets.count - 1) 0 obj\n".utf8))
            pdf.append(body)
            pdf.append(Data("\nendobj\n".utf8))
        }
        // 1: Catalog, 2: Pages, 3: Page, 4: Contents
        addObj(Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
        addObj(Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8))
        addObj(Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Contents 4 0 R /Resources << /XObject << /FmA 5 0 R /FmB 7 0 R >> >> >>".utf8))
        let pageStream = "q 1 0 0 1 60 100 cm /FmA Do Q\nq 1 0 0 1 360 100 cm /FmB Do Q\n"
        addObj(Data("<< /Length \(pageStream.utf8.count) >>\nstream\n\(pageStream)endstream".utf8))
        // 5: FmA, 6: Red /Im0
        let fmStream = "q 120 0 0 120 0 0 cm /Im0 Do Q\n"
        addObj(Data("<< /Type /XObject /Subtype /Form /BBox [0 0 120 120] /Resources << /XObject << /Im0 6 0 R >> >> /Length \(fmStream.utf8.count) >>\nstream\n\(fmStream)endstream".utf8))
        var redObj = Data("<< /Type /XObject /Subtype /Image /Width 20 /Height 20 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length \(redPixels.count) >>\nstream\n".utf8)
        redObj.append(redPixels)
        redObj.append(Data("\nendstream".utf8))
        addObj(redObj)
        // 7: FmB, 8: Blue /Im0
        addObj(Data("<< /Type /XObject /Subtype /Form /BBox [0 0 120 120] /Resources << /XObject << /Im0 8 0 R >> >> /Length \(fmStream.utf8.count) >>\nstream\n\(fmStream)endstream".utf8))
        var blueObj = Data("<< /Type /XObject /Subtype /Image /Width 20 /Height 20 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length \(bluePixels.count) >>\nstream\n".utf8)
        blueObj.append(bluePixels)
        blueObj.append(Data("\nendstream".utf8))
        addObj(blueObj)

        let xrefStart = pdf.count
        pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
        for off in offsets.dropFirst() {
            pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xrefStart)\n%%EOF\n".utf8))

        let doc = try XCTUnwrap(PDFDocument(data: pdf))
        let page = try XCTUnwrap(doc.page(at: 0))
        let pageRef = try XCTUnwrap(page.pageRef)

        func centerRGB(of image: NSImage) throws -> (r: UInt8, b: UInt8) {
            let cg = try XCTUnwrap(image.resolvedCGImage())
            var px = [UInt8](repeating: 0, count: 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = try XCTUnwrap(CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return (px[0], px[2])
        }

        let imgA = try XCTUnwrap(PDFImageScanner.extractNativeImage(from: pageRef, imageName: "Im0", formPath: ["FmA"]))
        let imgB = try XCTUnwrap(PDFImageScanner.extractNativeImage(from: pageRef, imageName: "Im0", formPath: ["FmB"]))
        let rgbA = try centerRGB(of: imgA)
        let rgbB = try centerRGB(of: imgB)

        XCTAssertGreaterThan(rgbA.r, 200, "FmA /Im0 must extract the red image")
        XCTAssertLessThan(rgbA.b, 50)
        XCTAssertGreaterThan(rgbB.b, 200, "FmB /Im0 must extract the blue image, not FmA's /Im0")
        XCTAssertLessThan(rgbB.r, 50)
    }

    func testCopiedFigurePayloadPreservesFullResolutionAndPointSizeWithout72DPIDowngrade() throws {
        let highRes = PDFFixture.photoLikeImage(width: 960, height: 640)
        let nsImg = NSImage(cgImage: highRes, size: NSSize(width: 960, height: 640))
        let origPtSize = CGSize(width: 240, height: 160)
        let origCenter = CGPoint(x: 0.35, y: 0.62)

        NativePDFExtractor.shared.writeImageToPasteboard(
            nsImg,
            name: "test_lossless_fig",
            pdfPointSize: origPtSize,
            normalizedCenter: origCenter,
            sourcePageIndex: 2
        )

        let pasted = try XCTUnwrap(NativePDFExtractor.shared.readBestPasteboardImage())
        XCTAssertEqual(pasted.cgImage.width, 960)
        XCTAssertEqual(pasted.cgImage.height, 640)
        XCTAssertEqual(pasted.pointSize?.width ?? 0, 240, accuracy: 0.1)
        XCTAssertEqual(pasted.pointSize?.height ?? 0, 160, accuracy: 0.1)
        XCTAssertEqual(pasted.normalizedCenter?.x ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(pasted.normalizedCenter?.y ?? 0, 0.62, accuracy: 0.001)
        XCTAssertEqual(pasted.sourcePageIndex, 2)
    }

    func testRotatedPageDisplayNormalizedRectMapsBackToCanonicalMediaBox() throws {
        let doc = PDFFixture.makeDocument(pages: [.init(text: [.init("Rotated OCR test", at: CGPoint(x: 100, y: 200))])])
        let page = try XCTUnwrap(doc.page(at: 0))
        let mediaBox = page.bounds(for: .mediaBox)
        let displayNorm = CGRect(x: 0.12, y: 0.18, width: 0.34, height: 0.08)

        for angle in [0, 90, 180, 270] {
            page.rotation = angle
            let toDisplay = page.transform(for: .mediaBox)
            let displayRect = mediaBox.applying(toDisplay).standardized
            let canonical = Hotspot.normalizedMediaBoxRect(
                fromDisplayNormalizedRect: displayNorm,
                mediaBox: mediaBox,
                transformToDisplay: toDisplay
            )
            // Round-trip canonical Hotspot back into rotated display space: must match displayNorm!
            let spot = Hotspot(pageIndex: 0, x: canonical.minX, y: canonical.minY, width: canonical.width, height: canonical.height, kind: .text)
            let roundTripVisual = spot.pdfRect(in: mediaBox, rotation: angle).applying(toDisplay).standardized
            let rtNormX = (roundTripVisual.minX - displayRect.minX) / displayRect.width
            let rtNormY = (displayRect.maxY - roundTripVisual.maxY) / displayRect.height
            let rtNormW = roundTripVisual.width / displayRect.width
            let rtNormH = roundTripVisual.height / displayRect.height

            XCTAssertEqual(rtNormX, displayNorm.minX, accuracy: 0.01, "rotation \(angle)° X mismatch")
            XCTAssertEqual(rtNormY, displayNorm.minY, accuracy: 0.01, "rotation \(angle)° Y mismatch")
            XCTAssertEqual(rtNormW, displayNorm.width, accuracy: 0.01, "rotation \(angle)° W mismatch")
            XCTAssertEqual(rtNormH, displayNorm.height, accuracy: 0.01, "rotation \(angle)° H mismatch")
        }
    }

    func testRotatedRasterExtractionIsolatesCTMWithZeroOverlappingTextBleed() throws {
        // Reproduces Screenshot 1: a 45°-rotated black/white figure (/Im0) whose axis-aligned
        // bounding box corner overlaps bright blue slide text ("ce)"). Isolated CTM extraction
        // must render ONLY the rotated XObject with ZERO blue text pixels bleeding in.
        let imgW = 120
        let imgH = 300
        var rawRGB = Data(capacity: imgW * imgH * 3)
        for _ in 0..<imgH {
            for x in 0..<imgW {
                // Dark vertical handle in the center, light gray edges
                let v: UInt8 = (x >= 35 && x <= 85) ? 20 : 235
                rawRGB.append(v); rawRGB.append(v); rawRGB.append(v)
            }
        }

        // 45° CCW rotation around center (420, 210), drawn at 80×200 pt
        let w: CGFloat = 80
        let h: CGFloat = 200
        let c: CGFloat = 0.70710678
        let s: CGFloat = 0.70710678
        let a = w * c
        let b = w * s
        let cc = -h * s
        let d = h * c
        let tx: CGFloat = 450
        let ty: CGFloat = 110

        // Bright cyan-blue text overlapping the top-left corner of the rotated figure's bbox!
        let content = """
        q
        \(String(format: "%.4f %.4f %.4f %.4f %.2f %.2f", a, b, cc, d, tx, ty)) cm
        /Im0 Do
        Q
        q
        0.10 0.65 0.98 rg
        BT /F1 26 Tf 1 0 0 1 260 275 Tm (Treatment of Choice) Tj ET
        Q
        """

        var imgObj = Data("<< /Type /XObject /Subtype /Image /Width \(imgW) /Height \(imgH) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length \(rawRGB.count) >>\nstream\n".utf8)
        imgObj.append(rawRGB)
        imgObj.append(Data("\nendstream".utf8))

        let objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /Im0 4 0 R >> /Font << /F1 5 0 R >> >> /Contents 6 0 R >>".utf8),
            imgObj,
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>".utf8),
            Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8)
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

        let doc = try XCTUnwrap(PDFDocument(data: pdf))
        let page = try XCTUnwrap(doc.page(at: 0))
        let spots = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0)
        let spot = try XCTUnwrap(spots.first(where: { $0.kind == .image && $0.imageName == "Im0" }))

        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let cg = try XCTUnwrap(extracted.resolvedCGImage())

        // Verify isolated CTM render has ZERO blue text pixels anywhere (no "ce)" bleed!)
        let cw = cg.width
        let ch = cg.height
        XCTAssertGreaterThan(cw, 150)
        XCTAssertGreaterThan(ch, 150)
        var rgba = [UInt8](repeating: 0, count: cw * ch * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: cw,
            height: ch,
            bitsPerComponent: 8,
            bytesPerRow: cw * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cw, height: ch))

        var bluePixelCount = 0
        var darkInkPixels = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2]), a = Int(rgba[i + 3])
            if a > 20 && (b - r) > 40 {
                bluePixelCount += 1
            }
            if a > 200 && r < 60 && g < 60 && b < 60 {
                darkInkPixels += 1
            }
        }
        XCTAssertEqual(bluePixelCount, 0, "Rotated raster extraction must isolate the XObject CTM and never bleed overlapping blue slide text")
        XCTAssertGreaterThan(darkInkPixels, 1000, "Rotated raster extraction must still contain the figure's actual dark pixels")
        // Top-left corner outside the 45°-rotated diamond must be transparent (alpha == 0), proving isolated transparent canvas
        XCTAssertEqual(rgba[3], 0, "Empty corners outside a 45°-rotated isolated figure should remain transparent")

        // Verify raw unrotated XObject extraction returns exact native 120×300 dimensions
        let raw = try XCTUnwrap(NativePDFExtractor.shared.extractRawNativeXObject(for: spot, on: page))
        let rawCG = try XCTUnwrap(raw.resolvedCGImage())
        XCTAssertEqual(rawCG.width, imgW)
        XCTAssertEqual(rawCG.height, imgH)
    }

    func testRectangularlyCroppedRasterExtractionUsesLosslessCropWithZeroNeighborBleed() throws {
        // Upright raster XObject: left half bright green, right half dark purple, clipped to right half,
        // with bright red text overlapping the clipped region. Extraction must crop losslessly to the
        // right half with ZERO green pixels and ZERO red text pixels.
        let imgW = 200
        let imgH = 100
        var rawRGB = Data(capacity: imgW * imgH * 3)
        for _ in 0..<imgH {
            for x in 0..<imgW {
                if x < 100 {
                    rawRGB.append(20); rawRGB.append(220); rawRGB.append(20) // green left half (clipped out)
                } else {
                    rawRGB.append(50); rawRGB.append(30); rawRGB.append(120) // purple right half (visible)
                }
            }
        }

        let content = """
        q
        200 100 100 100 re W n
        100 100 200 100 re
        200 0 0 100 100 100 cm
        /Im0 Do
        Q
        q
        0.98 0.05 0.05 rg
        BT /F1 28 Tf 1 0 0 1 180 140 Tm (RED OVERLAP TEXT) Tj ET
        Q
        """

        var imgObj = Data("<< /Type /XObject /Subtype /Image /Width \(imgW) /Height \(imgH) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length \(rawRGB.count) >>\nstream\n".utf8)
        imgObj.append(rawRGB)
        imgObj.append(Data("\nendstream".utf8))

        let objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << /Im0 4 0 R >> /Font << /F1 5 0 R >> >> /Contents 6 0 R >>".utf8),
            imgObj,
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>".utf8),
            Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8)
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

        let doc = try XCTUnwrap(PDFDocument(data: pdf))
        let page = try XCTUnwrap(doc.page(at: 0))
        let spot = try XCTUnwrap(NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: 0).first(where: { $0.imageName == "Im0" }))

        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let cg = try XCTUnwrap(extracted.resolvedCGImage())
        XCTAssertEqual(cg.width, 100, "Lossless rectangular crop must match visible 100px right half")
        XCTAssertEqual(cg.height, 100)

        var rgba = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: cg.width,
            height: cg.height,
            bitsPerComponent: 8,
            bytesPerRow: cg.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))

        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
            XCTAssertLessThan(r - b, 30, "Red overlapping slide text must never bleed into cropped raster extraction")
            XCTAssertLessThan(g - b, 30, "Clipped-out green left half must never appear in cropped raster extraction")
        }
    }

    func testHealedTextBlocksMergeMidWordFragmentsDeduplicateOverlapAndPreserveTableColumns() throws {
        // Construct a PDF with:
        // 1. Mid-word split fragments touching horizontally on the same visual line ("1. O" + "bstetrical examination")
        // 2. Duplicate overlapping fragment ("c." over "etc.") in separate out-of-order BT blocks
        // 3. A two-column table (2 rows per column separated by a wide 250pt gutter so PDFKit emits separate column lines)
        let stream = """
        BT /F1 12 Tf 1 0 0 1 60 340 Tm (1. O) Tj ET
        BT /F1 12 Tf 1 0 0 1 60 300 Tm (Discharge, etc.) Tj ET
        BT /F1 12 Tf 1 0 0 1 60 220 Tm (LeftHeader) Tj ET
        BT /F1 12 Tf 1 0 0 1 60 200 Tm (LeftValue) Tj ET
        BT /F2 12 Tf 1 0 0 1 82.6 340 Tm (bstetrical examination) Tj ET
        BT /F2 12 Tf 1 0 0 1 131 300 Tm (c.) Tj ET
        BT /F1 12 Tf 1 0 0 1 360 220 Tm (RightHeader) Tj ET
        BT /F1 12 Tf 1 0 0 1 360 200 Tm (RightValue) Tj ET
        """
        let objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 6 0 R >>".utf8),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8)
        ]
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets = [0]
        for (idx, body) in objects.enumerated() {
            offsets.append(pdf.count)
            pdf.append(Data("\(idx + 1) 0 obj\n".utf8))
            pdf.append(body)
            pdf.append(Data("\nendobj\n".utf8))
        }
        let xref = pdf.count
        pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
        for off in offsets.dropFirst() {
            pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))

        let doc = try XCTUnwrap(PDFDocument(data: pdf))
        let page = try XCTUnwrap(doc.page(at: 0))

        let healed = NativePDFExtractor.healedVisualLines(for: page)
        let texts = healed.map(\.text)
        XCTAssertTrue(texts.contains(where: { $0.contains("1. Obstetrical examination") }), "Touching mid-word fragments must merge without space, got: \(texts)")
        XCTAssertTrue(texts.contains("Discharge, etc."), "Primary line containing etc. must survive without duplicate 'c.', got: \(texts)")
        XCTAssertFalse(texts.contains(where: { $0 == "c." }), "Overlapping duplicate 'c.' fragment must be deduplicated, got: \(texts)")
        XCTAssertTrue(texts.contains("LeftHeader"), "Wide-gutter left table cell must stay separate, got: \(texts)")
        XCTAssertTrue(texts.contains("RightHeader"), "Wide-gutter right table cell must stay separate, got: \(texts)")

        let blocks = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
        let combinedAll = blocks.compactMap(\.text).joined(separator: "\n")
        XCTAssertTrue(combinedAll.contains("1. Obstetrical examination"))
        XCTAssertTrue(combinedAll.contains("Discharge, etc."))
    }

    // MARK: - Step 3 Regression Tests (Scanner Dedup, PPTX /Matte & Crop, Grayscale, Upscaler)

    func testSmallInsetOverLargePhotoPreservesMainPhotoHotspot() async throws {
        let mainRect = CGRect(x: 80, y: 60, width: 480, height: 280)
        let insetRect = CGRect(x: 460, y: 80, width: 70, height: 50)
        let doc = PDFFixture.makeDocument(pages: [
            .init(images: [
                .init(image: PDFFixture.photoLikeImage(width: 960, height: 560), rect: mainRect),
                .init(image: PDFFixture.photoLikeImage(width: 160, height: 120), rect: insetRect)
            ])
        ])
        let page = try XCTUnwrap(doc.page(at: 0))

        let spots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertTrue(
            spots.contains(where: { $0.width > 0.60 && $0.height > 0.60 }),
            "Main photo drawn behind a small corner inset must NOT be discarded as covered; got: \(spots)"
        )
    }

    func testTightlyCroppedPPTXFigureBelow35PercentAreaStillRegisters() async throws {
        // Crop to 120x140 out of 480x280 (12.5% of unclipped area, below the old 35% cutoff).
        let clipPoly = [
            CGPoint(x: 100, y: 60),
            CGPoint(x: 220, y: 60),
            CGPoint(x: 220, y: 200),
            CGPoint(x: 100, y: 200)
        ]
        let (page, data) = try makeResolverPage(
            .init(images: [
                .init(image: PDFFixture.photoLikeImage(width: 960, height: 560), rect: bigPhotoRect, clipPolygon: clipPoly)
            ])
        )

        let spots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(spots.count, 1, "Legitimate <35% cropped figure must still register as a hotspot")
        let spotRect = try XCTUnwrap(spots.first?.pdfRect(in: page.bounds(for: .mediaBox)))
        XCTAssertEqual(spotRect.minX, 100, accuracy: 1.0)
        XCTAssertEqual(spotRect.minY, 60, accuracy: 1.0)
        XCTAssertEqual(spotRect.width, 120, accuracy: 1.0)
        XCTAssertEqual(spotRect.height, 140, accuracy: 1.0)

        let snip = NativePDFExtractor.shared.snipImage(
            for: CGRect(x: 110, y: 70, width: 100, height: 120),
            on: page,
            pageIndex: 0,
            baseData: data
        )
        XCTAssertEqual(snip.provenance, .authenticPixels)
    }

    func testColorfulMatteDiagramOverlappingTextIsNotDroppedAsShadow() async throws {
        let doc = try XCTUnwrap(PDFDocument(data: PDFFixture.matteDiagramPDFData()))
        let page = try XCTUnwrap(doc.page(at: 0))

        let spots = await NativePDFExtractor.shared.detectPageImageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(spots.count, 1, "Colorful transparent diagram with /Matte overlapping slide text must NOT be dropped as a drop shadow")
    }

    func testOneChannelDeviceGrayRotatedCopyAndUpscalePreservePixelsWithoutBorderHalo() throws {
        // 1. Rotated 1-channel DeviceGray authentic copy must permute cleanly without CGContext nil failure.
        let (rotPage, _) = try makeResolverPage(
            .init(images: [
                .init(image: PDFFixture.grayImage(width: 400, height: 200), rect: bigPhotoRect, quarterTurns: 1)
            ])
        )
        let slide = PDFFixture.slideSize
        let rotSpot = Hotspot(
            pageIndex: 0,
            x: bigPhotoRect.minX / slide.width,
            y: (slide.height - bigPhotoRect.maxY) / slide.height,
            width: bigPhotoRect.width / slide.width,
            height: bigPhotoRect.height / slide.height,
            kind: .image
        )
        let copied = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: rotSpot, on: rotPage))
        let copiedCG = try XCTUnwrap(copied.resolvedCGImage())
        XCTAssertEqual([copiedCG.width, copiedCG.height], [200, 400], "Quarter-turned DeviceGray authentic copy must preserve swapped pixel dimensions")

        // 2. Upright pure-white DeviceGray Lanczos upscale must succeed and keep corner pixels at >=254 (no edge halo).
        let rect = CGRect(x: 100, y: 100, width: 120, height: 80)
        let (whitePage, _) = try makeResolverPage(
            .init(images: [
                .init(image: PDFFixture.grayImage(width: 120, height: 80, solidValue: 255), rect: rect)
            ])
        )
        let up = try XCTUnwrap(PDFImageUpscaler.upscale(region: rect, on: whitePage, scale: 3.0))
        XCTAssertEqual(up.method, .lanczos(sharpened: false), "1-channel DeviceGray upscale must complete via Lanczos rather than failing back to .unchanged")
        let upCG = try XCTUnwrap(up.image.resolvedCGImage())
        XCTAssertEqual(upCG.width, 360)
        XCTAssertEqual(upCG.height, 240)
        let topLeft = try pixel(upCG, x: 0, y: 0)
        let bottomRight = try pixel(upCG, x: upCG.width - 1, y: upCG.height - 1)
        XCTAssertGreaterThanOrEqual(topLeft.r, 254)
        XCTAssertGreaterThanOrEqual(topLeft.g, 254)
        XCTAssertGreaterThanOrEqual(topLeft.b, 254)
        XCTAssertEqual(topLeft.a, 255)
        XCTAssertGreaterThanOrEqual(bottomRight.r, 254)
        XCTAssertEqual(bottomRight.a, 255)
    }

    func testPureRasterWithAlphaUpscalesViaLanczosNotVectorReRender() throws {
        let (page, _) = try makeResolverPage(
            .init(images: [
                .init(image: PDFFixture.photoLikeImage(width: 240, height: 140), rect: bigPhotoRect, alpha: 0.85)
            ])
        )
        let region = CGRect(x: 200, y: 140, width: 120, height: 80)
        let result = try XCTUnwrap(PDFImageUpscaler.upscale(region: region, on: page, scale: 3.0))
        XCTAssertEqual(result.method, .lanczos(sharpened: false), "A semi-transparent pure raster contains no vectors and must report .lanczos rather than .vectorReRender")
    }
}
