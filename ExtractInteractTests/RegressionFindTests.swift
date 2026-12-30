import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionFindTests: XCTestCase {
    private func lecture(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("Lecture.pdf")
        let lines = (0..<16).map { i in
            PDFFixture.TextRun("Line \(i) transport across membrane channels and concentration gradient.",
                            at: CGPoint(x: 24, y: 380 - 20*i), fontSize: 10)
        }
        var pages = Array(repeating: PDFFixture.Page(text: lines), count: 801)
        pages[770] = PDFFixture.Page(text: [.init("Needle sample", at: CGPoint(x: 30, y: 200))])
        try PDFFixture.makeData(pages: pages).write(to: url)
        return url
    }

    func testCancelledOnlyQueryLeavesNoCompletedCache() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try lecture(in: dir)
        let cache = dir.appendingPathComponent("Index")
        let file = PDFSearchIndex.cacheFile(forIdentity: try XCTUnwrap(PDFSearchIndex.diskIdentity(for: url)), in: cache)
        let reader = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: cache)
        let query = Task { await reader.search(query: "Needle", pageHotspots: [:], isFuzzy: false) }
        try await Task.sleep(for: .milliseconds(50))
        query.cancel()
        let cancelled = await query.value
        XCTAssertTrue(cancelled.isEmpty)
        await reader.retire()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let retry = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: cache)
        let hits = await retry.search(query: "Needle", pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(hits.map(\.pageIndex), [770])
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        await retry.retire()
    }

    func testDismissingFindReleasesItsPrewarmAndQuery() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let viewer = NativePDFDocumentViewer(fileURL: try lecture(in: dir), isEmbedded: true)
        viewer.search.isSearchVisible = true
        let warming = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        defer { warming.cancel() }
        viewer.docState.searchPrewarmTask = warming
        viewer.debounceAndPerformSearch(query: "Needle")
        let previous = try XCTUnwrap(viewer.search.searchTask)
        viewer.closeSearch()
        XCTAssertTrue(previous.isCancelled)
        XCTAssertTrue(warming.isCancelled)
        XCTAssertNil(viewer.docState.searchPrewarmTask)
        XCTAssertFalse(viewer.search.isSearching)
        XCTAssertFalse(viewer.search.isSearchVisible)
        XCTAssertTrue(viewer.search.searchResults.isEmpty)
    }
}

extension RegressionFindTests {
    func testConcurrentWaitersCancelIndependentlyAndRepeatReusesIndex() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reader = PDFBackgroundDocument(url: try lecture(in: dir), cacheFolder: nil, searchCacheFolder: nil)
        var firstSteps: [Int] = [], keptSteps: [Int] = []
        let first = Task {
            await reader.search(query: "gradient", pageHotspots: [:], isFuzzy: false) { step in
                firstSteps.append(step)
            }
        }
        let other = Task {
            await reader.search(query: "Needle", pageHotspots: [:], isFuzzy: false) { step in
                keptSteps.append(step)
            }
        }
        for _ in 0..<500 where firstSteps.isEmpty || keptSteps.isEmpty {
            try await Task.sleep(for: .milliseconds(4))
        }
        XCTAssertEqual(firstSteps.first, 0)
        XCTAssertEqual(keptSteps.first, 0)
        first.cancel()
        let abandoned = await first.value
        XCTAssertTrue(abandoned.isEmpty)
        let stepsWhenCancelled = firstSteps
        let retained = await other.value
        XCTAssertEqual(retained.map(\.pageIndex), [770])
        XCTAssertEqual(firstSteps, stepsWhenCancelled)
        XCTAssertEqual(keptSteps, Set(keptSteps).sorted())
        XCTAssertTrue(keptSteps.contains { $0 > 0 && $0 < 100 })
        let again = await reader.search(query: "needle", pageHotspots: [:], isFuzzy: false) { _ in
            XCTFail("An in-memory repeat must not start a new build")
        }
        XCTAssertEqual(again.map(\.textRange), retained.map(\.textRange))
        print("QL_FIND shared cancelled=\(firstSteps) retained=\(keptSteps)")
        await reader.retire()
    }

    func testColdAndCachedBatchesMatchSerialIndexIncludingSplitWords() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Boundaries.pdf")
        let pages = (0..<805).map { i in
            PDFFixture.Page(text: [
                .init("Café \(i) repro", at: CGPoint(x: 40, y: 250)),
                .init("ductive marker \(i % 7)", at: CGPoint(x: 40, y: 210))
            ])
        }
        try PDFFixture.makeData(pages: pages).write(to: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let raw = try (0..<805).map { try XCTUnwrap(doc.page(at: $0)?.string) }
        let serial = PDFSearchIndex(rawTexts: raw)
        XCTAssertEqual(serial.wordToPages["cafe"], Array(0..<805))
        XCTAssertFalse(serial.splitEdgesByPage.isEmpty)
        let cache = dir.appendingPathComponent("Cache")
        let identity = try XCTUnwrap(PDFSearchIndex.diskIdentity(for: url))
        let file = PDFSearchIndex.cacheFile(forIdentity: identity, in: cache)
        for pass in 0...1 {
            if pass == 1 {
                for _ in 0..<200 where !FileManager.default.fileExists(atPath: file.path) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(PDFSearchIndex.loadFromCache(url: url, cacheFolder: cache)?.rawTexts, raw)
            }
            let result = await PDFSearchIndex.build(url: url, password: nil, cacheFolder: cache)
            let index = try XCTUnwrap(result)
            XCTAssertEqual(index.pageCount, 805)
            XCTAssertEqual(index.rawTexts, serial.rawTexts)
            XCTAssertEqual(index.foldedTexts, serial.foldedTexts)
            XCTAssertEqual(index.hasNewline, serial.hasNewline)
            XCTAssertEqual(index.pageUTF16Lengths, serial.pageUTF16Lengths)
            XCTAssertEqual(index.wordToPages, serial.wordToPages)
            XCTAssertEqual(Set(index.uniqueWords), Set(serial.uniqueWords))
            XCTAssertEqual(index.splitEdgesByPage.keys.sorted(), serial.splitEdgesByPage.keys.sorted())
            for (page, edge) in serial.splitEdgesByPage {
                let other = try XCTUnwrap(index.splitEdgesByPage[page])
                XCTAssertEqual(Set(other.ends), Set(edge.ends))
                XCTAssertEqual(Set(other.lowerStarts), Set(edge.lowerStarts))
                XCTAssertEqual(other.collapsedFolded, edge.collapsedFolded)
            }
        }
    }
}

extension RegressionFindTests {
    func testSupersededQueryCannotPublishProgressAfterClearOrRetry() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try lecture(in: dir)
        let viewer = NativePDFDocumentViewer(fileURL: url, isEmbedded: true)
        let reader = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: nil)
        viewer.docState.pdfDocument = try XCTUnwrap(PDFDocument(url: url))
        viewer.docState.backgroundDocument = reader
        viewer.docState.totalPages = 801
        let search = viewer.search
        search.isSearchVisible = true
        search.searchQuery = "gradient"
        viewer.performSearch(query: search.searchQuery, isFuzzy: false)
        let first = try XCTUnwrap(search.searchTask)
        for _ in 0..<500 where (search.indexingPercent ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(search.indexingPercent ?? 0, 0)
        XCTAssertTrue(search.isSearching)
        XCTAssertTrue(search.searchStatus.contains("%"))
        search.searchQuery = ""
        viewer.clearSearch()
        XCTAssertNil(search.indexingPercent)
        XCTAssertTrue(first.isCancelled)
        await first.value
        XCTAssertTrue(search.searchResults.isEmpty)
        search.searchQuery = "Needle"
        viewer.performSearch(query: search.searchQuery, isFuzzy: false)
        await search.searchTask?.value
        XCTAssertNil(search.indexingPercent)
        XCTAssertFalse(search.isSearching)
        XCTAssertEqual(search.searchResults.map(\.pageIndex), [770])
        XCTAssertEqual(search.activeSearchSelection?.string, "Needle")
        viewer.closeSearch()
        XCTAssertNil(search.indexingPercent)
        XCTAssertTrue(search.searchResults.isEmpty)
        await reader.retire()
    }

    func testLockedMultiBatchIndexRequiresCredentialAndNeverPersists() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Locked.pdf")
        let cache = dir.appendingPathComponent("Cache")
        let pages = (0..<401).map { i in
            PDFFixture.Page(text: [.init("Index sample \(i)", at: CGPoint(x: 40, y: 250))])
        }
        try PDFFixture.protectedData(pages: pages, userPassword: "fixture").write(to: url)
        let denied = await PDFSearchIndex.build(url: url, password: nil, cacheFolder: cache)
        XCTAssertNil(denied)
        let result = await PDFSearchIndex.build(url: url, password: "fixture", cacheFolder: cache)
        let index = try XCTUnwrap(result)
        XCTAssertTrue(index.isProtected)
        XCTAssertEqual(index.wordToPages["sample"], Array(0..<401))
        XCTAssertEqual(index.wordToPages["400"], [400])
        index.saveToCache(url: url, expectedIdentity: try XCTUnwrap(PDFSearchIndex.diskIdentity(for: url)), cacheFolder: cache)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }
}

extension RegressionFindTests {
    func testFindShowsPrewarmProgressWhileWaitingForAnnotationScan() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let viewer = NativePDFDocumentViewer(fileURL: try lecture(in: dir), isEmbedded: true)
        viewer.search.isSearchVisible = true
        viewer.loadDocument()
        let state = viewer.docState
        let reader = try XCTUnwrap(state.backgroundDocument)
        state.initialAnnotationScanTask?.cancel()
        let scan = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        state.initialAnnotationScanTask = scan
        defer { scan.cancel() }
        viewer.search.searchQuery = "Needle"
        viewer.performSearch(query: "Needle", isFuzzy: false)
        for _ in 0..<400 where !viewer.search.searchStatus.contains("%") {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(viewer.search.searchStatus.contains("%"), viewer.search.searchStatus)
        XCTAssertTrue(viewer.search.isSearching)
        XCTAssertTrue(viewer.search.searchResults.isEmpty)
        viewer.closeSearch()
        scan.cancel()
        XCTAssertFalse(viewer.search.searchStatus.contains("%"))
        await reader.retire()
        XCTAssertTrue(viewer.search.searchResults.isEmpty)
    }
}
