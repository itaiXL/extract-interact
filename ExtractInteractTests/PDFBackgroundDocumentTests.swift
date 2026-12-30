import PDFKit
import XCTest
@testable import ExtractInteract

/// The private copy of a document that does scanning, search and thumbnails off the main thread.
@MainActor
final class PDFBackgroundDocumentTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private let figureRect = CGRect(x: 216, y: 102, width: 288, height: 192)

    private var pages: [PDFFixture.Page] {
        [
            .init(text: [.init("Cardiac output and stroke volume", at: CGPoint(x: 60, y: 340))],
                  images: [.init(image: PDFFixture.photoLikeImage(), rect: figureRect)]),
            .init(text: [.init("Renal clearance of creatinine", at: CGPoint(x: 60, y: 300))]),
            .init(text: [.init("Signs of cardiac tamponade", at: CGPoint(x: 60, y: 300))]),
        ]
    }

    private func writeFixture(data: Data? = nil) throws -> URL {
        let url = folder.appendingPathComponent("deck.pdf")
        try (data ?? PDFFixture.makeData(pages: pages)).write(to: url)
        return url
    }

    func testFindsTheSameFiguresAndTextAsTheDirectEngineCalls() async throws {
        let url = try writeFixture()
        let background = PDFBackgroundDocument(url: url)
        let onScreen = try XCTUnwrap(PDFDocument(url: url))
        let firstPage = try XCTUnwrap(onScreen.page(at: 0))

        let foundFigures = await background.imageHotspots(pageIndex: 0)
        let foundText = await background.textBlocks(pageIndex: 0)
        let figures = try XCTUnwrap(foundFigures)
        let text = try XCTUnwrap(foundText)

        let expectedFigures = NativePDFExtractor.shared.imageHotspots(for: firstPage, pageIndex: 0)
        let expectedText = NativePDFExtractor.shared.extractTextBlocks(for: firstPage, pageIndex: 0)
        XCTAssertEqual(figures.map(\.normalizedRect), expectedFigures.map(\.normalizedRect))
        XCTAssertEqual(figures.count, 1)
        XCTAssertEqual(text.map(\.text), expectedText.map(\.text))
        XCTAssertEqual(text.first?.text, "Cardiac output and stroke volume")
    }

    func testDetectsTheSameHeadingsAsTheOnScreenDocumentWithoutTouchingIt() async throws {
        let url = try writeFixture()
        let background = PDFBackgroundDocument(url: url)
        let onScreen = try XCTUnwrap(PDFDocument(url: url))

        let found = await background.detectTableOfContents()
        let result = try XCTUnwrap(found)

        XCTAssertEqual(result.pageCount, 3)
        let expected = PDFOutlineEngine.shared.smartDetectTOC(in: onScreen)
        XCTAssertFalse(expected.isEmpty, "the fixture's slide titles should be found")
        XCTAssertEqual(result.items.map(\.title), expected.map(\.title))
        XCTAssertEqual(result.items.map(\.pageNumber), expected.map(\.pageNumber))
    }

    // MARK: - Figure cache on disk

    func testFigureResultsAreReusedTheNextTimeTheFileIsOpened() async throws {
        let url = try writeFixture()
        let cache = folder.appendingPathComponent("cache", isDirectory: true)

        let first = PDFBackgroundDocument(url: url, cacheFolder: cache)
        let found = await first.imageHotspots(pageIndex: 0)
        await first.saveFigureCache()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path).count, 1)

        let second = PDFBackgroundDocument(url: url, cacheFolder: cache)
        let reused = await second.imageHotspots(pageIndex: 0)

        XCTAssertEqual(found?.count, 1)
        XCTAssertEqual(reused?.map(\.id), found?.map(\.id), "the stored result, with the same identity, is returned")
    }

    func testAChangedFileDoesNotReuseOldFigureResults() async throws {
        let url = try writeFixture()
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let first = PDFBackgroundDocument(url: url, cacheFolder: cache)
        let before = await first.imageHotspots(pageIndex: 0)
        await first.saveFigureCache()

        // Replace the file with one whose first page has no figure.
        try PDFFixture.makeData(pages: [.init(text: [.init("No figure here", at: CGPoint(x: 60, y: 300))])]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)

        let second = PDFBackgroundDocument(url: url, cacheFolder: cache)
        let after = await second.imageHotspots(pageIndex: 0)

        XCTAssertEqual(before?.count, 1)
        XCTAssertEqual(after?.count, 0, "boxes from the old file must not be shown on the new one")
    }

    @MainActor
    func testDidSaveDocumentUpdatesFigureCacheAndInvalidatesStaleHotspotsForNextSession() async throws {
        let url = try writeFixture()
        let cache = folder.appendingPathComponent("cache", isDirectory: true)

        let first = PDFBackgroundDocument(url: url, cacheFolder: cache)
        let fetchedPreSave = await first.imageHotspots(pageIndex: 0)
        let preSaveSpots = try XCTUnwrap(fetchedPreSave)
        XCTAssertEqual(preSaveSpots.count, 1)
        await first.saveFigureCache()

        // Move the figure on page 0 via PDFImageLayerStore and save incrementally
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page0 = try XCTUnwrap(doc.page(at: 0))
        let spot = preSaveSpots[0]
        let extracted = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page0))
        let item = try XCTUnwrap(store.ensureItem(for: spot, on: page0, extractedImage: extracted))
        let movedRect = CGRect(x: 420, y: 120, width: 160, height: 110)
        store.commitMoveOrResize(itemID: item.id, onPage: 0, from: item.rect, to: movedRect, undoManager: nil)
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        store.didCompleteDiskSave(savedURL: url, wasFullRewrite: false)

        let postSaveSpots = NativePDFExtractor.shared.imageHotspots(for: page0, pageIndex: 0)
        await first.didSaveDocument(editedPages: [0], updatedImageHotspots: [0: postSaveSpots])

        // Opening a brand-new background document with the same cache folder must read the new post-save position
        let reopenedBg = PDFBackgroundDocument(url: url, cacheFolder: cache)
        let fetchedReopened = await reopenedBg.imageHotspots(pageIndex: 0)
        let cachedAfterReopen = try XCTUnwrap(fetchedReopened)
        XCTAssertEqual(cachedAfterReopen.count, 1)
        let reopenedRect = cachedAfterReopen[0].pdfRect(in: page0.bounds(for: .mediaBox))
        XCTAssertEqual(reopenedRect.minX, movedRect.minX, accuracy: 2.0)
        XCTAssertEqual(reopenedRect.minY, movedRect.minY, accuracy: 2.0)
    }

    func testNothingIsWrittenWhenCachingIsOff() async throws {
        let background = PDFBackgroundDocument(url: try writeFixture(), cacheFolder: nil)
        _ = await background.imageHotspots(pageIndex: 0)
        await background.saveFigureCache()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["deck.pdf"])
    }

    func testTheEnteredPasswordIsKeptSoAReplacementCopyCanOpenTheSameFile() throws {
        let url = try writeFixture()
        let first = PDFBackgroundDocument(url: url, password: "secret", cacheFolder: nil)
        let replacement = PDFBackgroundDocument(url: url, password: first.password, cacheFolder: nil)
        XCTAssertEqual(replacement.password, "secret")
        XCTAssertNil(PDFBackgroundDocument(url: url, cacheFolder: nil).password)
    }

    func testPagesOutsideTheDocumentAndMissingFilesGiveNoResult() async throws {
        let background = PDFBackgroundDocument(url: try writeFixture())
        let outOfRange = await background.imageHotspots(pageIndex: 99)
        XCTAssertNil(outOfRange)
        let count = await background.pageCount
        XCTAssertEqual(count, 3)

        let missing = PDFBackgroundDocument(url: folder.appendingPathComponent("gone.pdf"))
        let missingCount = await missing.pageCount
        let missingText = await missing.textBlocks(pageIndex: 0)
        XCTAssertEqual(missingCount, 0)
        XCTAssertNil(missingText)
    }

    func testSearchMatchesCanBeSelectedInTheOnScreenCopy() async throws {
        let url = try writeFixture()
        let background = PDFBackgroundDocument(url: url)
        let onScreen = try XCTUnwrap(PDFDocument(url: url))

        let found = await background.search(query: "cardiac", pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(found.map(\.pageIndex), [0, 2])
        XCTAssertTrue(found.allSatisfy { $0.selection == nil && $0.textRange != nil },
                      "matches cross threads as character ranges, not selections")

        let attached = PDFSearchEngine.attachingSelections(found, in: onScreen)
        XCTAssertEqual(attached.compactMap { $0.selection?.string?.lowercased() }, ["cardiac", "cardiac"])
        for match in attached {
            let selection = try XCTUnwrap(match.selection)
            XCTAssertTrue(selection.pages.first === onScreen.page(at: match.pageIndex),
                          "the selection must belong to the on-screen document")
        }
    }

    func testFuzzySearchResultsAlsoCarryOver() async throws {
        let url = try writeFixture()
        let background = PDFBackgroundDocument(url: url)
        let onScreen = try XCTUnwrap(PDFDocument(url: url))

        let found = await background.search(query: "creatinin", pageHotspots: [:], isFuzzy: true)
        let attached = PDFSearchEngine.attachingSelections(found, in: onScreen)

        XCTAssertTrue(attached.contains { $0.pageIndex == 1 && $0.selection != nil })
    }

    func testThumbnailKeepsThePageShapeAndRequestedSize() async throws {
        let background = PDFBackgroundDocument(url: try writeFixture())

        let rendered = await background.thumbnail(pageIndex: 0, maxDimension: 200)
        let thumbnail = try XCTUnwrap(rendered)

        XCTAssertEqual(CGFloat(thumbnail.width) / CGFloat(thumbnail.height), 720.0 / 405.0, accuracy: 0.05)
        XCTAssertGreaterThanOrEqual(thumbnail.width, 200)
    }

    func testAPasswordProtectedFileIsReadWithThePasswordAndNotWithoutIt() async throws {
        let url = try writeFixture(data: PDFFixture.protectedData(pages: pages, userPassword: "secret"))

        let withPassword = PDFBackgroundDocument(url: url, password: "secret")
        let withoutPassword = PDFBackgroundDocument(url: url)

        let text = await withPassword.textBlocks(pageIndex: 1)
        let lockedCount = await withoutPassword.pageCount
        XCTAssertEqual(text?.first?.text, "Renal clearance of creatinine")
        XCTAssertEqual(lockedCount, 0)
    }

    func testACancelledRequestDoesNoWork() async throws {
        let background = PDFBackgroundDocument(url: try writeFixture())
        let task = Task { () -> [Hotspot]? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await background.imageHotspots(pageIndex: 0)
        }
        let result = await task.value
        XCTAssertNil(result)
    }

    func testTIFFIsOnlyProducedWhenTheClipboardIsAskedForIt() throws {
        let image = NSImage(cgImage: PDFFixture.photoLikeImage(), size: NSSize(width: 240, height: 160))
        let item = NSPasteboardItem()
        let provider = LazyTIFFPasteboardProvider(image: image)
        item.setDataProvider(provider, forTypes: [.tiff])
        XCTAssertTrue(item.types.contains(.tiff), "the type is advertised")

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ExtractInteractTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])

        let data = try XCTUnwrap(pasteboard.data(forType: .tiff))
        XCTAssertNotNil(NSBitmapImageRep(data: data))
    }
}
