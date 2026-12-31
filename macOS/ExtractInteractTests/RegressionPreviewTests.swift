import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionPreviewTests: XCTestCase {
    private func sheets(_ count: Int = 1) -> [PDFFixture.Page] {
        Array(repeating: .init(shapes: [.init(rect: CGRect(x: 40, y: 40, width: 120, height: 90),
                                              gray: 0, above: false)]), count: count)
    }

    func testThumbnailRejectsExternalReplacementBeforeFirstRead() async throws {
        let root = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Replace.pdf")
        let data = PDFFixture.makeData(pages: sheets())
        try data.write(to: url)
        let stamp = try XCTUnwrap(PDFDocumentSaver.DiskStamp(of: url))
        let reader = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: nil)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: stamp.modified], ofItemAtPath: url.path)
        XCTAssertNotEqual(stamp.fileNumber, PDFDocumentSaver.DiskStamp(of: url)?.fileNumber)
        let stale = await reader.thumbnail(pageIndex: 0)
        XCTAssertNil(stale)
        await reader.didSaveDocument(editedPages: [0], updatedImageHotspots: [:])
        let fresh = await reader.thumbnail(pageIndex: 0)
        XCTAssertNotNil(fresh)
        await reader.resetPreviews(to: stamp)
        let afterLateReset = await reader.thumbnail(pageIndex: 0)
        XCTAssertNotNil(afterLateReset)
        await reader.retire()
    }

    func testQuarterTurnRepairsMissingBackground() async throws {
        let document = PDFFixture.makeInteractiveDocument(pages: sheets())
        let page = try XCTUnwrap(document.page(at: 0))
        page.rotation = 90
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 650, height: 750))
        view.displayMode = .singlePage
        view.displayBox = .mediaBox
        view.document = document
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        view.go(to: page)
        view.applySmartScale(for: page)
        try await Task.sleep(for: .milliseconds(720))
        let layer = try XCTUnwrap(background(in: view.documentView?.layer, index: 0))
        layer.contents = nil
        view.syncVisibleEditedPageBackgrounds()
        for _ in 0..<60 where layer.contents == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let image = try XCTUnwrap(layer.contents as? NSImage)
        XCTAssertEqual(image.size.width / image.size.height, 405.0 / 720, accuracy: 0.01)
        XCTAssertEqual(page.rotation, 90)
    }

    private func background(in layer: CALayer?, index: Int) -> CALayer? {
        guard let layer else { return nil }
        if CustomPDFView.layerName(layer.name ?? "", matchesPageIndex: index),
           let child = layer.sublayers?.first(where: { $0.name == "backgroundLayer" }) { return child }
        for child in layer.sublayers ?? [] {
            if let found = background(in: child, index: index) { return found }
        }
        return nil
    }

    func testConcurrentProtectedThumbnailsAndPreviewsUsePrivateReader() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LabPreviewProtected.pdf")
        let bytes = PDFFixture.protectedData(pages: sheets(20), userPassword: "synthetic-only")
        try bytes.write(to: url)
        let shown = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(shown.isLocked)
        XCTAssertTrue(shown.unlock(withPassword: "synthetic-only"))
        let page = try XCTUnwrap(shown.page(at: 0))
        let request = try XCTUnwrap(PDFPreviewRequest(page: page, index: 0, count: 20, box: .mediaBox))
        let denied = PDFBackgroundDocument(url: url, password: "incorrect", cacheFolder: nil, searchCacheFolder: nil)
        let deniedThumbnail = await denied.thumbnail(pageIndex: 0)
        let deniedPreview = await denied.preview(request)
        XCTAssertNil(deniedThumbnail)
        XCTAssertNil(deniedPreview)
        await denied.retire()

        let reader = PDFBackgroundDocument(url: url, password: "synthetic-only", cacheFolder: nil, searchCacheFolder: nil)
        let count = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<20 {
                group.addTask { await reader.thumbnail(pageIndex: index, maxDimension: 160) != nil }
            }
            group.addTask { await reader.preview(request) != nil }
            var finished = 0
            for await success in group where success { finished += 1 }
            return finished
        }
        XCTAssertEqual(count, 21)
        XCTAssertFalse(shown.isLocked)
        XCTAssertEqual(shown.pageCount, 20)
        XCTAssertEqual(page.rotation, 0)
        await reader.retire()
        await reader.resetPreviews(to: PDFDocumentSaver.DiskStamp(of: url))
        let late = await reader.preview(request)
        XCTAssertNil(late)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        print("QL_PREVIEW protected thumbnails=20 preview=1 completed=\(count)")
    }

    func testAllQuarterTurnsPreserveCornerAndSource() async throws {
        let root = FileManager.default.temporaryDirectory
        let url = root.appendingPathComponent("LabPreviewCorner.pdf")
        let bytes = PDFFixture.makeData(pages: sheets())
        try bytes.write(to: url)
        let shown = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(shown.page(at: 0))
        let reader = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: nil)
        for angle in [0, 90, 180, 270] {
            page.rotation = angle
            let request = try XCTUnwrap(PDFPreviewRequest(page: page, index: 0, count: 1, box: .mediaBox))
            let result = await reader.preview(request)
            let image = try XCTUnwrap(result)
            let sidebar = await reader.thumbnail(pageIndex: 0, rotation: angle)
            let thumb = try XCTUnwrap(sidebar)
            XCTAssertEqual(thumb.height > thumb.width, angle % 180 != 0)
            XCTAssertEqual(image.width, angle % 180 == 0 ? 1024 : 576)
            XCTAssertEqual(image.height, angle % 180 == 0 ? 576 : 1024)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: root.appendingPathComponent("LabPreview-\(angle).png"))
            // The marker starts at the bottom left. PDF rotation is clockwise.
            for corner in 0..<4 {
                let x = (corner < 2 ? 1 : 7) * image.width / 8
                let y = ([0, 3].contains(corner) ? 4 : 1) * image.height / 5
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                XCTAssertEqual(color.redComponent < 0.3, corner == angle / 90, "angle \(angle), corner \(corner)")
            }
            XCTAssertTrue(request.matches(page, in: shown, box: .mediaBox))
            XCTAssertFalse(request.matches(page, in: shown, box: .cropBox))
            page.rotation = (angle + 90) % 360
            XCTAssertFalse(request.matches(page, in: shown, box: .mediaBox))
        }
        await reader.retire()
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testCancelledOrMismatchedRequestsCannotRender() async throws {
        let root = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Cancel.pdf")
        try PDFFixture.makeData(pages: sheets()).write(to: url)
        let reader = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: nil)
        let shown = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(shown.page(at: 0))
        let request = try XCTUnwrap(PDFPreviewRequest(page: page, index: 0, count: 1, box: .mediaBox))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let full = await reader.preview(request)
            let thumb = await reader.thumbnail(pageIndex: 0)
            return full == nil && thumb == nil
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        let mismatch = try XCTUnwrap(PDFPreviewRequest(page: page, index: 0, count: 2, box: .mediaBox))
        let invalid = await reader.preview(mismatch)
        XCTAssertNil(invalid)
        XCTAssertNil(PDFPreviewRequest(page: page, index: 1, count: 1, box: .mediaBox))
        let valid = await reader.preview(request)
        XCTAssertNotNil(valid)
        await reader.retire()
    }

    func testCacheSeparatesTwoOpensOfSameFileWithoutRetainingEither() throws {
        let root = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Again.pdf")
        try PDFFixture.makeData(pages: sheets()).write(to: url)
        weak var original: PDFDocument?
        let firstKey = try autoreleasepool {
            let doc = try XCTUnwrap(PDFDocument(url: url))
            original = doc
            let key = SlideThumbnailCache.key(for: doc)
            XCTAssertEqual(SlideThumbnailCache.key(for: doc), key)
            return key
        }
        XCTAssertNil(original)
        let second = try XCTUnwrap(PDFDocument(url: url))
        let secondKey = SlideThumbnailCache.key(for: second)
        XCTAssertNotEqual(firstKey, secondKey)
        let cache = SlideThumbnailCache.shared
        let image = NSImage(size: CGSize(width: 80, height: 60))
        cache.set(image, for: firstKey, pageIndex: 0)
        XCTAssertTrue(cache.get(for: firstKey, pageIndex: 0) === image)
        XCTAssertNil(cache.get(for: secondKey, pageIndex: 0))
        cache.invalidate(docKey: firstKey, pageIndex: 0)
    }

    func testEditedPreviewRotationAndBaselineUndo() async throws {
        let doc = PDFFixture.makeInteractiveDocument(pages: sheets())
        let page = try XCTUnwrap(doc.page(at: 0))
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 820, height: 670))
        view.displayMode = .singlePage
        view.displayBox = .mediaBox
        view.document = doc
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        let patch = PDFFixture.makeData(pages: [.init(shapes: [
            .init(rect: CGRect(x: 0, y: 0, width: 720, height: 405), gray: 0.15, above: false)
        ])])
        let provider = try XCTUnwrap(CGDataProvider(data: patch as CFData))
        let patched = try XCTUnwrap(CGPDFDocument(provider))
        let registry = PDFImageLayerLivePageRegistry.shared
        registry.setLivePage(cgDoc: patched, cgPage: try XCTUnwrap(patched.page(at: 1)), for: page, revision: 1)
        defer { registry.clearPages(belongingTo: doc) }
        let token = NativePDFPage.currentRenderToken(for: page)
        for angle in [0, 90] {
            page.rotation = angle
            view.layoutDocumentView()
            view.go(to: page)
            view.applySmartScale(for: page)
            try await Task.sleep(for: .milliseconds(450))
            let layer = try XCTUnwrap(background(in: view.documentView?.layer, index: 0))
            layer.contents = nil
            view.syncVisibleEditedPageBackgrounds()
            for _ in 0..<60 where layer.contents == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            let image = try XCTUnwrap(layer.contents as? NSImage)
            XCTAssertEqual(image.size, angle == 0 ? CGSize(width: 1024, height: 576) : CGSize(width: 576, height: 1024))
            XCTAssertEqual(NativePDFPage.currentRenderToken(for: page), token)
            let ink = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let center = NSBitmapImageRep(cgImage: ink).colorAt(x: ink.width / 2, y: ink.height / 2)
            XCTAssertLessThan(try XCTUnwrap(center?.usingColorSpace(.deviceRGB)).redComponent, 0.5)
        }
        registry.clearLivePage(for: page)
        let layer = try XCTUnwrap(background(in: view.documentView?.layer, index: 0))
        layer.contents = nil
        view.syncVisibleEditedPageBackgrounds()
        let baseline = try XCTUnwrap((layer.contents as? NSImage)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let center = NSBitmapImageRep(cgImage: baseline).colorAt(x: baseline.width / 2, y: baseline.height / 2)
        XCTAssertGreaterThan(try XCTUnwrap(center?.usingColorSpace(.deviceRGB)).redComponent, 0.9)
        XCTAssertGreaterThan(NativePDFPage.currentRenderToken(for: page), token)
    }
}
