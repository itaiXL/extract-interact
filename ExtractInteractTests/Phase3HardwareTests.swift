import XCTest
import AppKit
import PDFKit
import CoreImage
@testable import ExtractInteract

final class Phase3HardwareTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // 1. HardwareProfile scales cleanly from 8 GB Air to 64 GB M1 Max
    func testHardwareProfileScalesMonotonicallyAcross8GBTo64GB() {
        let p8 = HardwareProfile.make(physicalMemoryBytes: 8 * 1024 * 1024 * 1024, activeProcessorCount: 8, hasMetalGPU: true)
        let p16 = HardwareProfile.make(physicalMemoryBytes: 16 * 1024 * 1024 * 1024, activeProcessorCount: 8, hasMetalGPU: true)
        let p32 = HardwareProfile.make(physicalMemoryBytes: 32 * 1024 * 1024 * 1024, activeProcessorCount: 10, hasMetalGPU: true)
        let p64 = HardwareProfile.make(physicalMemoryBytes: 64 * 1024 * 1024 * 1024, activeProcessorCount: 10, hasMetalGPU: true)
        let pNoMetal = HardwareProfile.make(physicalMemoryBytes: 8 * 1024 * 1024 * 1024, activeProcessorCount: 4, hasMetalGPU: false)

        XCTAssertGreaterThan(p64.thumbnailCacheByteLimit, p16.thumbnailCacheByteLimit)
        XCTAssertGreaterThan(p16.thumbnailCacheByteLimit, p8.thumbnailCacheByteLimit)
        XCTAssertGreaterThanOrEqual(p64.thumbnailCacheCountLimit, p16.thumbnailCacheCountLimit)
        XCTAssertGreaterThan(p64.ocrConcurrencyLimit, p8.ocrConcurrencyLimit)
        XCTAssertGreaterThanOrEqual(p64.thumbnailWorkerCount, p8.thumbnailWorkerCount)
        XCTAssertGreaterThan(p64.defaultRenderBudget.maxPixelEdge, p16.defaultRenderBudget.maxPixelEdge)
        XCTAssertGreaterThan(p64.defaultRenderBudget.maxTotalPixels, p32.defaultRenderBudget.maxTotalPixels)
        XCTAssertGreaterThanOrEqual(p64.loupeMaxScale, p8.loupeMaxScale)
        XCTAssertGreaterThan(p64.prefetchRadius, p8.prefetchRadius)
        XCTAssertTrue(p8.gpuLoupeEnabled)
        XCTAssertFalse(pNoMetal.gpuLoupeEnabled)
    }

    // 2. Shared Metal CIContext produces crisp sRGB CGImages
    func testSharedMetalCIContextRendersOutput() {
        let extent = CGRect(x: 0, y: 0, width: 32, height: 24)
        let ci = CIImage(color: CIColor(red: 0.85, green: 0.25, blue: 0.15, alpha: 1.0)).cropped(to: extent)
        let out = HardwareProfile.sharedMetalCIContext.createCGImage(ci, from: extent)
        XCTAssertNotNil(out)
        XCTAssertEqual(out?.width, 32)
        XCTAssertEqual(out?.height, 24)
    }

    // 3. Accelerate vImage + vDSP SIMD image ops
    func testAcceleratedImageOpsChromaticStatsAndScale() throws {
        let gray = PDFFixture.grayImage(width: 64, height: 64, solidValue: 140)
        XCTAssertFalse(AcceleratedImageOps.hasChromaticRegions(gray))

        let color = PDFFixture.wideGamutImage(width: 64, height: 64)
        XCTAssertTrue(AcceleratedImageOps.hasChromaticRegions(color))

        let photo = PDFFixture.photoLikeImage(width: 120, height: 80)
        let stats = try XCTUnwrap(AcceleratedImageOps.channelStdDevAndAlphaStats(photo))
        XCTAssertGreaterThan(stats.buckets, 5)
        XCTAssertGreaterThan(stats.stdDev, 0.05)

        let scaled = try XCTUnwrap(AcceleratedImageOps.scaleRGBA8888(photo, to: CGSize(width: 60, height: 40)))
        XCTAssertEqual(scaled.width, 60)
        XCTAssertEqual(scaled.height, 40)
    }

    // 4. Three-lane PDFBackgroundDocument serves hotspots, thumbnails, and prefetch concurrently and syncs on save
    func testBackgroundDocumentThreeLanesConcurrentAndSaveSync() async throws {
        let url = folder.appendingPathComponent("three-lanes.pdf")
        let cacheDir = folder.appendingPathComponent("fig-cache")
        let doc = await MainActor.run {
            PDFFixture.makeInteractiveDocument(pages: [
                .init(
                    text: [.init("Heading One", at: CGPoint(x: 60, y: 340))],
                    images: [.init(image: PDFFixture.photoLikeImage(), rect: CGRect(x: 180, y: 80, width: 280, height: 180))]
                ),
                .init(text: [.init("Heading Two", at: CGPoint(x: 60, y: 340))])
            ])
        }
        XCTAssertTrue(doc.write(to: url))

        let bg = PDFBackgroundDocument(url: url, cacheFolder: cacheDir)
        async let spotsTask = bg.imageHotspots(pageIndex: 0)
        async let thumbTask = bg.thumbnail(pageIndex: 0, maxDimension: 200)
        async let tocTask = bg.detectTableOfContents()

        let (spots, thumb, toc) = await (spotsTask, thumbTask, tocTask)
        XCTAssertFalse((spots ?? []).isEmpty)
        XCTAssertNotNil(thumb)
        XCTAssertEqual(toc?.pageCount, 2)

        await bg.didSaveDocument(editedPages: [0], updatedImageHotspots: [0: []])
        let updatedSpots = await bg.imageHotspots(pageIndex: 0)
        XCTAssertEqual(updatedSpots?.count, 0)
    }

    // 5. CachedEditableLines distinguishes visible vs 3 Tr invisible OCR lines and hits cache in sub-millisecond time
    func testCachedEditableLinesExcludesInvisibleOCRAndIsFast() throws {
        let content = """
        BT /F1 16 Tf 0 Tr 1 0 0 1 60 300 Tm (Visible Editable) Tj ET
        BT /F1 12 Tf 3 Tr 1 0 0 1 60 120 Tm (Invisible OCR) Tj ET
        """
        let pdfData = RealWorldFixtureBuilder.serializeClassicPDF(
            objects: [
                1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
                2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
                3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 400] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>".utf8),
                4: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".utf8),
                5: Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8)
            ],
            rootObjNum: 1
        )

        let cache = PDFContentStreamEditor.DocumentCacheHandle()
        let lines = try XCTUnwrap(
            PDFContentStreamEditor.cachedEditableLines(onPage: 0, inBaseData: pdfData, cacheHandle: cache)
        )
        XCTAssertTrue(lines.contains { $0.paintsInk && $0.isDecodable && $0.rect.midY > 250 })
        XCTAssertTrue(lines.contains { !$0.paintsInk && $0.rect.midY < 180 })

        let start = ContinuousClock.now
        for _ in 0..<1000 {
            _ = PDFContentStreamEditor.cachedEditableLines(onPage: 0, inBaseData: pdfData, cacheHandle: cache)
        }
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .milliseconds(250), "1000 cached lookups should complete well under 250ms")
    }

    // 6. Bounded concurrent OCR pipeline maintains strict page order and memory ceiling
    func testBoundedConcurrentOCRPipelinePreservesOrderAndMemoryBound() async throws {
        let source = folder.appendingPathComponent("multi-ocr.pdf")
        let output = folder.appendingPathComponent("multi-ocr-out.pdf")
        let pages = (1...6).map { PDFFixture.Page(text: [.init("Page \($0)", at: CGPoint(x: 60, y: 60))]) }
        try PDFFixture.makeData(pages: pages).write(to: source)

        let counter = OCRRenderedPageCounter()
        let stub: OCRRecognizer = { _ in
            Thread.sleep(forTimeInterval: 0.015)
            return [OCRRecognizedLine(text: "OCRStub", box: CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.05))]
        }

        try await PDFOCROrchestrator.shared.makeSearchablePDF(
            sourceURL: source,
            outputURL: output,
            scale: 1.0,
            recognizer: stub,
            counter: counter,
            maxConcurrentPages: 3,
            onProgress: { _ in }
        )

        XCTAssertGreaterThan(counter.peak, 0)
        XCTAssertLessThanOrEqual(counter.peak, 4, "Bounded concurrency=3 must cap peak rendered pages at <= 4")

        let result = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(result.pageCount, 6)
        for i in 0..<6 {
            let txt = try XCTUnwrap(result.page(at: i)?.string)
            XCTAssertTrue(txt.contains("Page \(i + 1)"), "Expected Page \(i + 1) in page \(i): got '\(txt)'")
            XCTAssertTrue(txt.contains("OCRStub"), "Expected OCRStub on page \(i)")
        }
    }

    // 7. Parallel exportAllNativeImages preserves deterministic filenames across pages
    func testParallelExportAllNativeImagesDeterministicOrder() async throws {
        let source = folder.appendingPathComponent("figures-export.pdf")
        let outDir = folder.appendingPathComponent("export-dest")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let figRect = CGRect(x: 160, y: 80, width: 240, height: 160)
        let doc = await MainActor.run {
            PDFFixture.makeInteractiveDocument(pages: [
                .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: figRect)]),
                .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: figRect)]),
                .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: figRect)]),
                .init(images: [.init(image: PDFFixture.photoLikeImage(), rect: figRect)])
            ])
        }
        XCTAssertTrue(doc.write(to: source))

        let result = try await NativePDFExtractor.shared.exportAllNativeImages(from: source, destinationDir: outDir)
        XCTAssertEqual(result.imageURLs.map(\.lastPathComponent), [
            "img_p01_001.png",
            "img_p02_002.png",
            "img_p03_003.png",
            "img_p04_004.png"
        ])
        for fileURL in result.imageURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    // 8. GPU CALayer Loupe updates position cleanly without marking the NSView dirty
    @MainActor
    func testGPULoupeUpdatesLayerWithoutRedraw() throws {
        try XCTSkipUnless(HardwareProfile.current.gpuLoupeEnabled, "Requires Metal GPU")

        let doc = PDFFixture.makeInteractiveDocument(pages: [
            .init(text: [.init("Loupe Inspection Target", at: CGPoint(x: 120, y: 200))])
        ])
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        view.displayMode = .singlePage
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1.0
        window.orderBack(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        let overlay = try XCTUnwrap(view.overlayView)
        overlay.needsDisplay = false
        overlay.isLoupeEnabled = true
        overlay.updateGPULoupe(at: NSPoint(x: 240, y: 260))

        XCTAssertTrue(overlay.isGPULoupeVisible)
        XCTAssertFalse(overlay.needsDisplay, "Moving GPU loupe should update CALayers directly without NSView redraw")

        overlay.updateGPULoupe(at: NSPoint(x: 300, y: 280))
        XCTAssertTrue(overlay.isGPULoupeVisible)
        XCTAssertFalse(overlay.needsDisplay)

        overlay.isLoupeEnabled = false
        overlay.updateGPULoupe(at: nil)
        XCTAssertFalse(overlay.isGPULoupeVisible)
    }
}
