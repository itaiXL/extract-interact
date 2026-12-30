import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionPrivacyTests: XCTestCase {
    private let pass = "FixturePass8451"
    private let marker = "StudyToken6752"
    private let file = "FixtureTitle3921.pdf"
    private var sheet: PDFFixture.Page {
        .init(text: [.init(marker, at: CGPoint(x: 60, y: 345))],
              images: [.init(image: PDFFixture.photoLikeImage(), rect: CGRect(x: 216, y: 102, width: 288, height: 192))])
    }

    private func fixture(_ label: String, locked: Bool = true, count: Int = 1) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LabPrivacy-" + label)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(file)
        let bytes = PDFFixture.protectedData(pages: Array(repeating: sheet, count: count),
                                             ownerPassword: "FixtureOwner4367", userPassword: locked ? pass : nil)
        try bytes.write(to: url, options: .atomic)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(pdf.isEncrypted)
        XCTAssertEqual(pdf.isLocked, locked)
        return url
    }

    private func cache(_ url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("Cache")
    }

    private func reader(_ url: URL, _ password: String?) -> PDFBackgroundDocument {
        PDFBackgroundDocument(url: url, password: password, cacheFolder: cache(url), searchCacheFolder: cache(url))
    }

    private func entries(_ url: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: cache(url).path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: cache(url).path).sorted()
    }

    func testProtectedAutomaticFlushAndSaveKeepDataInMemory() async throws {
        let url = try fixture("Flush", count: 12)
        let original = try Data(contentsOf: url)
        let open = reader(url, pass)
        for page in 0..<12 {
            let figures = await open.imageHotspots(pageIndex: page)
            XCTAssertEqual(figures?.count, 1)
        }
        let first = try entries(url)
        XCTAssertTrue(first.isEmpty, "The automatic flush wrote a cache")
        let results = await open.search(query: marker, pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(results.count, 12)
        await open.didSaveDocument(editedPages: [0], updatedImageHotspots: [:])
        await open.saveFigureCache()
        await open.retire()
        let final = try entries(url)
        print("QL_PRIVACY automatic=\(first.count) after_retire=\(final.count)")
        XCTAssertTrue(final.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testOwnerOnlyFiguresAndSearchDoNotPersist() async throws {
        let url = try fixture("Owner", locked: false)
        let bg = reader(url, nil)
        let figures = await bg.imageHotspots(pageIndex: 0)
        let hits = await bg.search(query: marker, pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(figures?.count, 1)
        XCTAssertEqual(hits.count, 1)
        await bg.saveFigureCache()
        await bg.retire()
        XCTAssertTrue(try entries(url).isEmpty)
    }

    func testFailedOpenCannotReadPriorFigureMetadata() async throws {
        let url = try fixture("Denied")
        let open = reader(url, pass)
        let figures = await open.imageHotspots(pageIndex: 0)
        XCTAssertEqual(figures?.count, 1)
        await open.saveFigureCache()
        await open.retire()
        for password in [nil, "WrongFixture123"] {
            let denied = reader(url, password)
            let count = await denied.pageCount
            let boxes = await denied.imageHotspots(pageIndex: 0)
            let hits = await denied.search(query: marker, pageHotspots: [:], isFuzzy: false)
            let thumbnail = await denied.thumbnail(pageIndex: 0)
            print("QL_PRIVACY locked_count=\(count) figures=\(boxes?.count ?? -1) hits=\(hits.count)")
            XCTAssertEqual(count, 0)
            XCTAssertTrue(boxes == nil)
            XCTAssertTrue(hits.isEmpty)
            XCTAssertNil(thumbnail)
            await denied.retire()
        }
        XCTAssertTrue(try entries(url).isEmpty)
    }

    func testRetiredReaderDropsCredentialAndRefusesLateWork() async throws {
        let url = try fixture("Retired")
        let bg = reader(url, pass)
        let spots = await bg.imageHotspots(pageIndex: 0)
        XCTAssertEqual(spots?.count, 1)
        await bg.prewarmSearchIndex()
        XCTAssertTrue(bg.password == pass)
        await bg.retire()
        await bg.didSaveDocument(editedPages: [0], updatedImageHotspots: [0: spots ?? []])
        await bg.saveFigureCache()
        let boxes = await bg.imageHotspots(pageIndex: 0)
        let text = await bg.textBlocks(pageIndex: 0)
        let hits = await bg.search(query: marker, pageHotspots: [:], isFuzzy: false)
        XCTAssertTrue(bg.password == nil)
        XCTAssertNil(boxes)
        XCTAssertNil(text)
        XCTAssertTrue(hits.isEmpty)
        XCTAssertTrue(try entries(url).isEmpty)
    }

    func testSharedImageCachesExcludeProtectedContentAndKeepPlainContent() throws {
        for secure in [false, true] {
            let doc = try secure ? XCTUnwrap(PDFDocument(url: fixture("Pixels"))) : PDFFixture.makeDocument(pages: [sheet])
            if secure { XCTAssertTrue(doc.unlock(withPassword: pass)) }
            let page = try XCTUnwrap(doc.page(at: 0))
            let engine = NativePDFExtractor.shared
            let spot = try XCTUnwrap(engine.imageHotspots(for: page, pageIndex: 0).first)
            let image = try XCTUnwrap(engine.extractImage(for: spot, on: page))
            XCTAssertEqual(engine.hasCachedImage(for: spot, on: page), !secure)
            engine.seedCachedImage(image, for: spot, on: page, forceRetinaCrop: true)
            XCTAssertEqual(engine.hasCachedImage(for: spot, on: page, forceRetinaCrop: true), !secure)
            let key = SlideThumbnailCache.key(for: doc)
            SlideThumbnailCache.shared.set(image, for: key, pageIndex: 0)
            XCTAssertEqual(SlideThumbnailCache.shared.get(for: key, pageIndex: 0) != nil, !secure)
        }
    }

    func testFailedViewerSwitchDiscardsOldSearchAndHotspots() async throws {
        let url = try fixture("Switch", locked: false)
        let viewer = NativePDFDocumentViewer(fileURL: url, isEmbedded: true)
        viewer.loadDocument()
        let state = viewer.docState
        let old = try XCTUnwrap(state.backgroundDocument)
        let text = await old.textBlocks(pageIndex: 0)
        viewer.tools.pageHotspots[0] = try XCTUnwrap(text)
        viewer.tools.ocredPages = [0]
        viewer.search.searchQuery = marker
        viewer.search.searchResults = await old.search(query: marker, pageHotspots: [:], isFuzzy: false)
        XCTAssertFalse(viewer.search.searchResults.isEmpty)
        let unsupported = url.deletingLastPathComponent().appendingPathComponent("Rejected.txt")
        try Data("Synthetic".utf8).write(to: unsupported)
        viewer.loadDocument(for: unsupported)
        XCTAssertNotNil(state.loadErrorMessage)
        XCTAssertNil(state.pdfDocument)
        XCTAssertNil(state.backgroundDocument)
        XCTAssertTrue(viewer.tools.pageHotspots.isEmpty)
        XCTAssertTrue(viewer.tools.ocredPages.isEmpty)
        XCTAssertTrue(viewer.search.searchResults.isEmpty)
        XCTAssertTrue(viewer.search.searchQuery.isEmpty)
    }

    func testUnreadableViewerStateExercisesLogWithSyntheticFilename() throws {
        let url = try fixture("Log")
        let corrupt = Data("invalid".utf8)
        let status = corrupt.withUnsafeBytes {
            setxattr(url.path, ViewerDocumentStateStore.attributeName, $0.baseAddress, corrupt.count, 0, 0)
        }
        XCTAssertEqual(status, 0)
        XCTAssertTrue(ViewerDocumentStateStore.load(for: url).isEmpty)
        print("QL_PRIVACY viewer_state_warning_exercised")
    }
}

extension RegressionPrivacyTests {
    // Construct the previous release's filename independently, including its version.
    private func legacyScan(_ url: URL, in folder: URL) throws -> URL {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let modified = try XCTUnwrap(attrs[.modificationDate] as? Date).timeIntervalSince1970
        let bytes = try XCTUnwrap(attrs[.size] as? Int64)
        let inode = try XCTUnwrap(attrs[.systemFileNumber] as? NSNumber).uint64Value
        let key = "v7|\(url.standardizedFileURL.path)|\(modified)|\(bytes)|\(inode)"
        let hash = key.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return folder.appendingPathComponent("\(String(hash, radix: 16)).json")
    }

    func testLegacyEntryIsNeverTrustedAndOnlyMatchingFileIsRemoved() async throws {
        let url = try fixture("Legacy")
        let folder = cache(url)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = try legacyScan(url, in: folder)
        let unrelated = folder.appendingPathComponent("unrelated.json")
        let data = try JSONEncoder().encode([0: [Hotspot]()])
        try data.write(to: unrelated)
        for password in ["Incorrect", pass] {
            try data.write(to: old)
            let bg = reader(url, password)
            let results = await bg.imageHotspots(pageIndex: 0)
            if password == pass { XCTAssertEqual(results?.count, 1) } else { XCTAssertNil(results) }
            await bg.saveFigureCache()
            await bg.retire()
            XCTAssertEqual(try entries(url), ["unrelated.json"])
            XCTAssertEqual(try Data(contentsOf: unrelated), data)
        }
    }

    func testWrongPasswordCancelRetryAndSamePathReload() async throws {
        let url = try fixture("Retry")
        let bytes = try Data(contentsOf: url)
        let viewer = NativePDFDocumentViewer(fileURL: url, isEmbedded: true)
        let folder = try XCTUnwrap(PDFBackgroundDocument.defaultCacheFolder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let obsolete = try legacyScan(url, in: folder)
        try Data("{}".utf8).write(to: obsolete, options: .withoutOverwriting)
        var prompts: [Bool] = []
        viewer.loadDocument { _, retry in
            prompts.append(retry)
            return retry ? nil : "WrongFixture123"
        }
        XCTAssertEqual(prompts, [false, true])
        XCTAssertNil(viewer.docState.pdfDocument)
        XCTAssertNil(viewer.docState.backgroundDocument)
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsolete.path))

        viewer.loadDocument { _, _ in self.pass }
        let bg = try XCTUnwrap(viewer.docState.backgroundDocument)
        let doc = try XCTUnwrap(viewer.docState.pdfDocument)
        let page = try XCTUnwrap(doc.page(at: 0))
        let figures = await bg.imageHotspots(pageIndex: 0)
        let spot = try XCTUnwrap(figures?.first)
        let image = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: page))
        let scratch = try XCTUnwrap(viewer.writeFigureFile(image, pageIndex: 0, suffix: "preview"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.path))
        viewer.feedback.quickLookURL = scratch
        viewer.search.searchQuery = marker
        viewer.search.searchResults = await bg.search(query: marker, pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(viewer.search.searchResults.count, 1)
        let canvas = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        canvas.document = doc
        canvas.hotspots = [spot]
        viewer.docState.primaryPDFView = canvas
        viewer.loadDocument { _, _ in nil }
        for _ in 0..<100 where bg.password != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(bg.password == nil)
        XCTAssertNil(viewer.docState.backgroundDocument)
        XCTAssertNil(viewer.docState.pdfDocument)
        XCTAssertNil(viewer.feedback.quickLookURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertNil(canvas.document)
        XCTAssertTrue(canvas.hotspots.isEmpty)
        XCTAssertTrue(viewer.search.searchResults.isEmpty)
        XCTAssertTrue(viewer.search.searchQuery.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        print("QL_PRIVACY password_retry_and_cancel_checked")
    }

    func testChangingProtectionCannotCarryPrivatePagesIntoOrdinaryCache() async throws {
        let url = try fixture("Changed", count: 2)
        let bg = reader(url, pass)
        let original = await bg.imageHotspots(pageIndex: 1)
        XCTAssertEqual(original?.count, 1)
        await bg.prewarmSearchIndex()
        let previous = await PDFSearchIndex.build(url: url, password: pass, cacheFolder: cache(url))
        let old = try XCTUnwrap(previous)
        let newPage = PDFFixture.Page(text: [.init("Ordinary replacement", at: CGPoint(x: 60, y: 300))])
        try PDFFixture.makeData(pages: [newPage, newPage]).write(to: url, options: .atomic)
        let identity = try XCTUnwrap(PDFSearchIndex.diskIdentity(for: url))
        old.updating(pages: [0: "Updated"]).saveToCache(url: url, expectedIdentity: identity, cacheFolder: cache(url))
        XCTAssertNil(PDFSearchIndex.loadFromCache(url: url, cacheFolder: cache(url)))
        await bg.didSaveDocument(editedPages: [0], updatedImageHotspots: [:])
        let current = await bg.imageHotspots(pageIndex: 1)
        let oldHits = await bg.search(query: marker, pageHotspots: [:], isFuzzy: false)
        let newHits = await bg.search(query: "Ordinary", pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(current?.count, 0)
        XCTAssertTrue(oldHits.isEmpty)
        XCTAssertEqual(newHits.count, 2)
        await bg.saveFigureCache()
        await bg.retire()
        for _ in 0..<100 where PDFSearchIndex.loadFromCache(url: url, cacheFolder: cache(url)) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reopened = try XCTUnwrap(PDFSearchIndex.loadFromCache(url: url, cacheFolder: cache(url)))
        XCTAssertEqual(reopened.rawTexts, ["Ordinary replacement", "Ordinary replacement"])
    }

    func testRetirementDuringConcurrentReadsLeavesNoReusableData() async throws {
        let url = try fixture("Concurrent", count: 15)
        let bg = reader(url, pass)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<15 {
                group.addTask { _ = await bg.imageHotspots(pageIndex: i) }
                group.addTask { _ = await bg.thumbnail(pageIndex: i, maxDimension: 128) }
            }
            group.addTask { await bg.prewarmSearchIndex() }
            group.addTask { _ = await bg.annotatedPageIndices() }
            await Task.yield()
            await bg.retire()
        }
        let count = await bg.pageCount
        let boxes = await bg.imageHotspots(pageIndex: 0)
        let results = await bg.search(query: marker, pageHotspots: [:], isFuzzy: false)
        let thumbnail = await bg.thumbnail(pageIndex: 0)
        let notes = await bg.annotatedPageIndices()
        XCTAssertEqual(count, 0)
        XCTAssertTrue(bg.password == nil)
        XCTAssertNil(boxes)
        XCTAssertTrue(results.isEmpty)
        XCTAssertNil(thumbnail)
        XCTAssertNil(notes)
        XCTAssertTrue(try entries(url).isEmpty)
    }
}

extension RegressionPrivacyTests {
    func testOrdinaryCloneRebindsFiguresOnlyOnConfirmedSave() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Ordinary.pdf")
        let data = PDFFixture.makeData(pages: [sheet, sheet])
        try data.write(to: url)
        let before = try XCTUnwrap(PDFDocumentSaver.DiskStamp(of: url))
        let bg = reader(url, nil)
        let first = await bg.imageHotspots(pageIndex: 0)
        XCTAssertEqual(first?.count, 1)
        try data.write(to: url, options: .atomic)
        await bg.resetPreviews(to: before)
        let stale = await bg.imageHotspots(pageIndex: 1)
        XCTAssertNil(stale)
        await bg.resetPreviews(to: PDFDocumentSaver.DiskStamp(of: url))
        let fresh = await bg.imageHotspots(pageIndex: 1)
        XCTAssertEqual(fresh?.count, 1)
        await bg.saveFigureCache()
        await bg.retire()
        let reopened = reader(url, nil)
        let cached = await reopened.imageHotspots(pageIndex: 0)
        XCTAssertEqual(cached?.first?.id, first?.first?.id)
        await reopened.retire()
    }

    func testRealProtectedSaveKeepsCachePrivateAndReopens() async throws {
        let url = try fixture("Saved")
        let doc = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(doc.unlock(withPassword: pass))
        let bg = reader(url, pass)
        let first = await bg.imageHotspots(pageIndex: 0)
        XCTAssertEqual(first?.count, 1)
        await bg.prewarmSearchIndex()
        let page = try XCTUnwrap(doc.page(at: 0))
        PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 50, y: 220), text: "NoteCanary8346")
        let stamp = try PDFDocumentSaver.write(doc, to: url)
        await bg.didSaveDocument(editedPages: [0], updatedImageHotspots: [:], stamp: stamp)
        let scanned = await bg.imageHotspots(pageIndex: 0)
        let found = await bg.search(query: marker, pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(scanned?.count, 1)
        XCTAssertEqual(found.count, 1)
        await bg.saveFigureCache()
        await bg.retire()
        let saved = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(saved.isLocked)
        XCTAssertTrue(saved.unlock(withPassword: pass))
        XCTAssertEqual(saved.page(at: 0)?.annotations.first?.contents, "NoteCanary8346")
        XCTAssertTrue(try entries(url).isEmpty)
    }
}
