import PDFKit
import XCTest
import zlib
@testable import ExtractInteract

/// Everything that decides whether the user's work and files survive: saving, bookmarks, protected PDFs.
@MainActor
final class DocumentSavingTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private let twoPages = [
        PDFFixture.Page(text: [.init("Mitral stenosis causes left atrial enlargement", at: CGPoint(x: 60, y: 300))]),
        PDFFixture.Page(text: [.init("Second page", at: CGPoint(x: 60, y: 300))]),
    ]

    private func writeFixture(named name: String = "lecture.pdf", data: Data? = nil) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try (data ?? PDFFixture.makeData(pages: twoPages)).write(to: url)
        return url
    }

    // MARK: - PDFDocumentSaver

    func testSavingOverTheOpenFileKeepsNewAnnotations() throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 300, y: 200), text: "Revise")

        try PDFDocumentSaver.write(document, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(reopened.pageCount, 2)
        XCTAssertEqual(reopened.page(at: 0)?.annotations.first?.contents, "Revise")
    }

    func testSavingLeavesNothingElseInTheFolder() throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))

        try PDFDocumentSaver.write(document, to: url)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["lecture.pdf"])
    }

    /// A dropped presentation whose conversion failed: the viewer still shows the previous PDF, and
    /// nothing may write that PDF over the presentation.
    func testSavingRefusesAFileThatIsNotAPDFAndLeavesItByteIdentical() throws {
        let presentation = folder.appendingPathComponent("lecture.pptx")
        let original = Data("PK pretend this is a presentation".utf8)
        try original.write(to: presentation)
        let documentOnScreen = PDFFixture.makeDocument(pages: twoPages)

        XCTAssertThrowsError(try PDFDocumentSaver.write(documentOnScreen, to: presentation)) { error in
            guard case PDFDocumentSaver.SaveError.notAPDF = error else {
                return XCTFail("expected notAPDF, got \(error)")
            }
        }

        XCTAssertEqual(try Data(contentsOf: presentation), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["lecture.pptx"])
    }

    // MARK: - Changes made by other apps

    /// Gives a file a modification date other than the one it has, as another app saving later would.
    private func touch(_ url: URL, secondsLater: TimeInterval = 5) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(secondsLater)], ofItemAtPath: url.path)
    }

    func testSavingIsRefusedWhenAnotherAppChangedTheFileAndLeavesItAlone() throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        let stamp = PDFDocumentSaver.DiskStamp(of: url)
        // Another app (Preview, say) saves its own version.
        let theirs = PDFFixture.makeData(pages: [PDFFixture.Page(text: [.init("Edited elsewhere", at: CGPoint(x: 60, y: 300))])])
        try theirs.write(to: url)
        try touch(url)

        XCTAssertThrowsError(try PDFDocumentSaver.write(document, to: url, onlyIfUnchangedSince: stamp)) { error in
            guard case PDFDocumentSaver.SaveError.changedOnDisk = error else {
                return XCTFail("expected changedOnDisk, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), theirs)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["lecture.pdf"])
    }

    func testSavingGoesAheadWhenTheFileIsAsItWasLastSeenAndReportsItsNewState() throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        PDFAnnotationEngine.shared.addStickyNote(to: try XCTUnwrap(document.page(at: 0)), pageIndex: 0, at: CGPoint(x: 300, y: 200), text: "Mine")

        let first = try PDFDocumentSaver.write(document, to: url, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url))
        XCTAssertEqual(first, PDFDocumentSaver.DiskStamp(of: url))
        // The stamp it returned is good for the next save too.
        XCTAssertNoThrow(try PDFDocumentSaver.write(document, to: url, onlyIfUnchangedSince: first))
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.first?.contents, "Mine")
    }

    func testTheViewersOwnBookkeepingOnTheFileIsNotTakenForAnotherAppsChange() throws {
        let url = try writeFixture()
        let stamp = PDFDocumentSaver.DiskStamp(of: url)

        try ViewerDocumentStateStore.save(ViewerDocumentState(bookmarkedPages: [1]), for: url)

        XCTAssertEqual(PDFDocumentSaver.DiskStamp(of: url), stamp)
    }

    func testAFileThatWasDeletedMeanwhileCountsAsChanged() throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        let stamp = PDFDocumentSaver.DiskStamp(of: url)
        try FileManager.default.removeItem(at: url)

        XCTAssertThrowsError(try PDFDocumentSaver.write(document, to: url, onlyIfUnchangedSince: stamp))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDegridSlideCreationFailureOrCancellationPreservesPreExistingOutputFile() async throws {
        let source = try writeFixture(named: "source.pdf")
        let output = try writeFixture(named: "existing.pdf")
        let originalBytes = try Data(contentsOf: output)

        let cancelledTask = Task {
            try await PDFSlideLayoutEngine.shared.createNUpSlides(
                sourceURL: source,
                outputURL: output,
                layout: .oneByOne
            )
        }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(try Data(contentsOf: output), originalBytes, "Cancelled export must never truncate or overwrite an existing file")

        let missingSource = folder.appendingPathComponent("missing.pdf")
        do {
            try await PDFSlideLayoutEngine.shared.createNUpSlides(
                sourceURL: missingSource,
                outputURL: output,
                layout: .oneByOne
            )
            XCTFail("Expected error for unreadable source")
        } catch {
            // Expected
        }
        XCTAssertEqual(try Data(contentsOf: output), originalBytes, "Failed export must leave existing file untouched")
    }

    func testInFlightAsyncSaveDoesNotTriggerFalseChangedOnDiskInSynchronousCommit() async throws {
        let url = try writeFixture(named: "race.pdf")
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 0))
        let initialStamp = PDFDocumentSaver.DiskStamp(of: url)
        let ledger = ViewerSaveLedger()
        ledger.knownStamp = initialStamp

        // Start a background save with an atomic swap callback, just like `performAsyncSave`.
        PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 120, y: 120), text: "Async")
        let asyncPrepared = try PDFDocumentSaver.prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: ledger.knownStamp,
            hasPendingNonFigureEdits: true,
            onSwapped: { newStamp in
                ledger.recordInFlightSwapped(for: url, stamp: newStamp)
            }
        )
        ledger.recordInFlightStart(for: url)
        _ = try await PDFDocumentSaver.completeWriteInBackground(asyncPrepared)

        // Simulate `commitAnnotationsToDisk` firing BEFORE `@MainActor` resumes to clear `inFlight` and update `knownStamp`.
        let reservation = PDFDocumentSaver.WriteReservation(for: url)
        let effectiveStamp = ledger.effectiveKnownStamp(for: url)
        let syncPrepared = try PDFDocumentSaver.prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: effectiveStamp,
            hasPendingNonFigureEdits: true,
            reservation: reservation
        )
        let syncOutcome = try PDFDocumentSaver.completeWrite(syncPrepared)
        guard case .written = syncOutcome else {
            return XCTFail("Expected synchronous save after own background swap to succeed")
        }
        ledger.clearInFlight()
    }

    // MARK: - Saving in the background

    func testASavePreparedHereCanBeFinishedAwayFromTheDocument() async throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        PDFAnnotationEngine.shared.addStickyNote(to: try XCTUnwrap(document.page(at: 1)), pageIndex: 1, at: CGPoint(x: 100, y: 100), text: "Later")

        let prepared = try PDFDocumentSaver.prepareWrite(document, to: url, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url))
        let outcome = try await PDFDocumentSaver.completeWriteInBackground(prepared)

        guard case .written(let stamp) = outcome else { return XCTFail("expected the file to be written") }
        XCTAssertEqual(stamp, PDFDocumentSaver.DiskStamp(of: url))
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 1)?.annotations.first?.contents, "Later")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["lecture.pdf"])
    }

    func testAnOlderSaveFinishingLateNeverReplacesANewerOne() async throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 300, y: 200), text: "Old")
        let older = try PDFDocumentSaver.prepareWrite(document, to: url)
        let annotation = try XCTUnwrap(page.annotations.first)
        annotation.contents = "New"
        let newer = try PDFDocumentSaver.prepareWrite(document, to: url)

        // The newer one finishes first, as when a ⌘S or a close overtakes a background save.
        _ = try await PDFDocumentSaver.completeWriteInBackground(newer)
        let outcome = try await PDFDocumentSaver.completeWriteInBackground(older)

        guard case .superseded = outcome else { return XCTFail("the older save should have been dropped") }
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.first?.contents, "New")
    }

    func testSavingToANewLocationCreatesTheFile() throws {
        let document = PDFFixture.makeDocument(pages: twoPages)
        let target = folder.appendingPathComponent("new.pdf")

        try PDFDocumentSaver.write(document, to: target)

        XCTAssertEqual(PDFDocument(url: target)?.pageCount, 2)
    }

    func testAFailedSaveThrowsAndLeavesTheOriginalUntouched() throws {
        let url = try writeFixture()
        let before = try Data(contentsOf: url)
        let document = try XCTUnwrap(PDFDocument(url: url))
        let missingFolderTarget = folder.appendingPathComponent("no-such-folder/out.pdf")

        XCTAssertThrowsError(try PDFDocumentSaver.write(document, to: missingFolderTarget))

        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingFolderTarget.path))
    }

    func testPageRotationSurvivesSaving() throws {
        let url = try writeFixture()
        let document = try XCTUnwrap(PDFDocument(url: url))
        document.page(at: 1)?.rotation = 90

        try PDFDocumentSaver.write(document, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(reopened.page(at: 0)?.rotation, 0)
        XCTAssertEqual(reopened.page(at: 1)?.rotation, 90)
    }

    func testAPasswordProtectedFileStaysProtectedAfterSavingEdits() throws {
        let url = try writeFixture(data: PDFFixture.protectedData(pages: twoPages, userPassword: "secret"))
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(document.isLocked)
        XCTAssertTrue(document.unlock(withPassword: "secret"))
        let page = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 300, y: 200), text: "Kept")

        try PDFDocumentSaver.write(document, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(reopened.isLocked, "saving must not strip the password")
        XCTAssertTrue(reopened.unlock(withPassword: "secret"))
        XCTAssertEqual(reopened.page(at: 0)?.annotations.first?.contents, "Kept")
    }

    // MARK: - Outline and links through a real save

    func testOutlineEditsOnAnOpenFileSurviveTwoSavesAndKeepInternalLinks() throws {
        let url = try writeFixture(data: PDFFixture.linkedDocumentData())
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(PDFFixture.linkTargets(in: document), [2, 1], "fixture links should resolve before any change")

        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: [PDFTOCItem(title: "Start", pageNumber: 1)])
        try PDFDocumentSaver.write(document, to: url)
        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: [
            PDFTOCItem(title: "Start", pageNumber: 1), PDFTOCItem(title: "End", pageNumber: 3),
        ])
        try PDFDocumentSaver.write(document, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(PDFOutlineEngine.shared.extractTOC(from: reopened).items.map(\.title), ["Start", "End"])
        XCTAssertEqual(PDFFixture.linkTargets(in: reopened), [2, 1])
    }

    func testFileToFileOutlineEmbeddingKeepsInternalLinks() async throws {
        let source = try writeFixture(data: PDFFixture.linkedDocumentData())
        let output = folder.appendingPathComponent("with-toc.pdf")

        _ = try await PDFOutlineEngine.shared.embedTOC(
            sourceURL: source, outputURL: output, items: [PDFTOCItem(title: "Start", pageNumber: 1)]
        )

        let reopened = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(PDFOutlineEngine.shared.extractTOC(from: reopened).items.map(\.title), ["Start"])
        XCTAssertEqual(PDFFixture.linkTargets(in: reopened), [2, 1])
    }

    func testReplacingAnOutlineTheFileAlreadyHadIsSaved() throws {
        let url = try writeFixture()
        let first = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: first, items: [PDFTOCItem(title: "Old", pageNumber: 1)])
        try PDFDocumentSaver.write(first, to: url)

        let second = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: second, items: [PDFTOCItem(title: "New", pageNumber: 2)])
        try PDFDocumentSaver.write(second, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(PDFOutlineEngine.shared.extractTOC(from: reopened).items.map(\.title), ["New"])
    }

    // MARK: - Bookmarks stored on the file

    func testBookmarksRoundTripSortedAndWithoutDuplicates() throws {
        let url = try writeFixture()

        try ViewerDocumentStateStore.save(ViewerDocumentState(bookmarkedPages: [7, 2, 2, 0]), for: url)

        XCTAssertEqual(ViewerDocumentStateStore.load(for: url).bookmarkedPages, [0, 2, 7])
    }

    func testReadingPositionAndViewSettingsRoundTrip() throws {
        let url = try writeFixture()
        let state = ViewerDocumentState(
            bookmarkedPages: [1], lastPageIndex: 1, isContinuousScroll: true,
            isSidebarVisible: false, sidebarMode: "Notes", showsFigureBoxes: false, showsTextBlocks: true
        )

        try ViewerDocumentStateStore.save(state, for: url)

        XCTAssertEqual(ViewerDocumentStateStore.load(for: url), state)
    }

    func testStateWrittenByAnEarlierVersionStillLoads() throws {
        let url = try writeFixture()
        let old = Data(#"{"bookmarkedPages":[0,1]}"#.utf8)
        let result = old.withUnsafeBytes { setxattr(url.path, ViewerDocumentStateStore.attributeName, $0.baseAddress, old.count, 0, 0) }
        XCTAssertEqual(result, 0)

        let loaded = ViewerDocumentStateStore.load(for: url)

        XCTAssertEqual(loaded.bookmarkedPages, [0, 1])
        XCTAssertNil(loaded.lastPageIndex)
    }

    func testAFileWithoutBookmarksLoadsEmptyState() throws {
        XCTAssertTrue(ViewerDocumentStateStore.load(for: try writeFixture()).isEmpty)
    }

    func testClearingBookmarksRemovesTheStoredState() throws {
        let url = try writeFixture()
        try ViewerDocumentStateStore.save(ViewerDocumentState(bookmarkedPages: [1]), for: url)

        try ViewerDocumentStateStore.save(ViewerDocumentState(), for: url)

        XCTAssertTrue(ViewerDocumentStateStore.load(for: url).isEmpty)
        XCTAssertEqual(getxattr(url.path, ViewerDocumentStateStore.attributeName, nil, 0, 0, 0), -1)
    }

    func testBookmarksSurviveSavingTheDocumentAndRenamingTheFile() throws {
        let url = try writeFixture()
        try ViewerDocumentStateStore.save(ViewerDocumentState(bookmarkedPages: [1]), for: url)
        let document = try XCTUnwrap(PDFDocument(url: url))

        try PDFDocumentSaver.write(document, to: url)
        let renamed = folder.appendingPathComponent("renamed.pdf")
        try FileManager.default.moveItem(at: url, to: renamed)

        XCTAssertEqual(ViewerDocumentStateStore.load(for: renamed).bookmarkedPages, [1])
    }

    func testStoringBookmarksOnAMissingFileThrows() {
        let missing = folder.appendingPathComponent("missing.pdf")
        XCTAssertThrowsError(try ViewerDocumentStateStore.save(ViewerDocumentState(bookmarkedPages: [0]), for: missing))
    }

    // MARK: - Protected PDFs are never rewritten

    func testATableOfContentsIsNotWrittenIntoAProtectedFileInPlace() async throws {
        let url = try writeFixture(data: PDFFixture.protectedData(pages: twoPages))
        let before = try Data(contentsOf: url)

        do {
            _ = try await PDFOutlineEngine.shared.embedTOC(
                sourceURL: url, outputURL: nil, items: [PDFTOCItem(title: "Chapter", pageNumber: 1)]
            )
            XCTFail("replacing a protected file in place must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("protected"))
        }
        XCTAssertEqual(try Data(contentsOf: url), before, "the protected original must be byte-identical")
    }

    func testATableOfContentsCopyOfAProtectedFileIsStillAllowed() async throws {
        let url = try writeFixture(data: PDFFixture.protectedData(pages: twoPages))
        let copy = folder.appendingPathComponent("lecture (with TOC).pdf")

        _ = try await PDFOutlineEngine.shared.embedTOC(
            sourceURL: url, outputURL: copy, items: [PDFTOCItem(title: "Chapter", pageNumber: 1)]
        )

        XCTAssertEqual(PDFDocument(url: copy)?.outlineRoot?.numberOfChildren, 1)
    }

    // MARK: - Text boxes

    func testPreparingTextBoxesReplacesAPlainOneAndKeepsItsTextAndPlace() throws {
        let document = PDFFixture.makeDocument(pages: twoPages)
        let page = try XCTUnwrap(document.page(at: 0))
        let bounds = CGRect(x: 100, y: 100, width: 160, height: 24)
        let plain = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
        plain.contents = "Made in Preview"
        plain.modificationDate = Date()
        page.addAnnotation(plain)

        PDFAnnotationEngine.shared.normalizeTextBoxes(in: document)
        let prepared = try XCTUnwrap(page.annotations.first)
        PDFAnnotationEngine.shared.normalizeTextBoxes(in: document)

        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertTrue(prepared is NativeFreeTextAnnotation)
        XCTAssertTrue(page.annotations.first === prepared, "a second pass must not replace it again")
        XCTAssertEqual(prepared.contents, "Made in Preview")
        XCTAssertEqual(prepared.bounds, bounds)
    }

    func testPreparingTextBoxesRemovesOnlyAbandonedEmptyOnes() throws {
        let document = PDFFixture.makeDocument(pages: twoPages)
        let page = try XCTUnwrap(document.page(at: 0))
        let abandoned = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 80, height: 20), forType: .freeText, withProperties: nil)
        abandoned.contents = "  "
        abandoned.modificationDate = Date().addingTimeInterval(-60)
        let justCreated = PDFAnnotation(bounds: CGRect(x: 10, y: 60, width: 80, height: 20), forType: .freeText, withProperties: nil)
        justCreated.contents = ""
        justCreated.modificationDate = Date()
        page.addAnnotation(abandoned)
        page.addAnnotation(justCreated)

        PDFAnnotationEngine.shared.normalizeTextBoxes(in: document)

        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertEqual(page.annotations.first?.bounds.minY, 60)
    }

    // MARK: - Post-Write Stream Integrity Guard

    func testCorruptedStreamSafetyGuardRejectsDoubleFlateBeforeReplacingOriginalFile() throws {
        func flate(_ input: Data) -> Data {
            var bound = compressBound(uLong(input.count))
            var dst = Data(count: Int(bound))
            _ = input.withUnsafeBytes { sPtr in
                dst.withUnsafeMutableBytes { dPtr in
                    compress2(
                        dPtr.bindMemory(to: Bytef.self).baseAddress!,
                        &bound,
                        sPtr.bindMemory(to: Bytef.self).baseAddress,
                        uLong(input.count),
                        Z_DEFAULT_COMPRESSION
                    )
                }
            }
            dst.count = Int(bound)
            return dst
        }

        func makeSinglePagePDF(pageDict: String, streamPayload: Data) -> Data {
            var streamObj = Data("<</Filter/FlateDecode/Length \(streamPayload.count)>>\nstream\n".utf8)
            streamObj.append(streamPayload)
            streamObj.append(Data("\nendstream".utf8))
            let objs: [Data] = [
                Data("<</Type/Catalog/Pages 2 0 R>>".utf8),
                Data("<</Type/Pages/Kids[3 0 R]/Count 1>>".utf8),
                Data(pageDict.utf8),
                Data("<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>".utf8),
                streamObj
            ]
            var pdf = Data("%PDF-1.4\n".utf8)
            var offsets = [0]
            for (i, body) in objs.enumerated() {
                offsets.append(pdf.count)
                pdf.append(Data("\(i + 1) 0 obj\n".utf8))
                pdf.append(body)
                pdf.append(Data("\nendobj\n".utf8))
            }
            let xref = pdf.count
            pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
            for off in offsets.dropFirst() {
                pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
            }
            pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
            return pdf
        }

        let validContent = Data("BT /F1 14 Tf 1 0 0 1 60 300 Tm (Healthy Stream) Tj ET\n".utf8)
        let singleFlate = flate(validContent)
        let doubleFlate = flate(singleFlate)

        let goodURL = folder.appendingPathComponent("healthy.pdf")
        try makeSinglePagePDF(
            pageDict: "<</Type/Page/Parent 2 0 R/MediaBox[0 0 720 405]/Resources<</Font<</F1 4 0 R>>>>/Contents 5 0 R>>",
            streamPayload: singleFlate
        ).write(to: goodURL)
        XCTAssertTrue(PDFContentStreamEditor.verifyPatchedStreams(in: goodURL, pageIndices: [0]))

        let doubleFlateURL = folder.appendingPathComponent("double_flate.pdf")
        try makeSinglePagePDF(
            pageDict: "<</Type/Page/Parent 2 0 R/MediaBox[0 0 720 405]/Resources<</Font<</F1 4 0 R>>>>/Contents 5 0 R>>",
            streamPayload: doubleFlate
        ).write(to: doubleFlateURL)
        XCTAssertFalse(
            PDFContentStreamEditor.verifyPatchedStreams(in: doubleFlateURL, pageIndices: [0]),
            "Post-write integrity guard must reject double-Flate-compressed content streams"
        )

        let dupContentsURL = folder.appendingPathComponent("dup_contents.pdf")
        try makeSinglePagePDF(
            pageDict: "<</Type/Page/Parent 2 0 R/MediaBox[0 0 720 405]/Resources<</Font<</F1 4 0 R>>>>/Contents[5 0 R]/Contents 5 0 R>>",
            streamPayload: singleFlate
        ).write(to: dupContentsURL)
        XCTAssertFalse(
            PDFContentStreamEditor.verifyPatchedStreams(in: dupContentsURL, pageIndices: [0]),
            "Post-write integrity guard must reject duplicate /Contents keys on a patched page"
        )
    }

    // MARK: - Off-main-thread snapshot saves & Save Copy fast paths

    func testBackgroundSnapshotSavePersistsAnnotationsRotationsAndOutlineOffMainThread() async throws {
        let url = try writeFixture(data: PDFFixture.linkedDocumentData())
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page0 = try XCTUnwrap(document.page(at: 0))
        let page1 = try XCTUnwrap(document.page(at: 1))

        let sel = try XCTUnwrap(document.findString("Page one", withOptions: .caseInsensitive).first)
        PDFAnnotationEngine.shared.addHighlight(to: page0, pageIndex: 0, selection: sel, color: .green, style: .strikeOut)
        PDFAnnotationEngine.shared.addStickyNote(to: page0, pageIndex: 0, at: CGPoint(x: 240, y: 200), color: .pink, text: "Background note")
        let freeText = PDFAnnotationEngine.shared.addFreeTextBox(
            to: page1,
            pageIndex: 1,
            at: CGPoint(x: 180, y: 240),
            text: "Styled box",
            fontSize: 18,
            fontColor: .systemBlue,
            isBold: true,
            isItalic: false,
            alignment: .center
        )
        page1.rotation = 90

        let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document,
            sourceURL: url,
            password: nil,
            dirtyAnnotationPages: [0, 1],
            dirtyRotationPages: [1],
            outlineItems: [PDFTOCItem(title: "Intro", pageNumber: 1), PDFTOCItem(title: "Middle", pageNumber: 2)]
        ))
        XCTAssertTrue(plan.hasDocumentMutations)
        XCTAssertEqual(freeText.contents, "Styled box")

        let prepared = try PDFDocumentSaver.prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url),
            backgroundMutationPlan: plan
        )
        let outcome = try await PDFDocumentSaver.completeWriteInBackground(prepared)
        guard case .written = outcome else {
            return XCTFail("Expected background snapshot save to write file")
        }

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(reopened.pageCount, 3)
        XCTAssertEqual(reopened.page(at: 1)?.rotation, 90)
        XCTAssertEqual(PDFOutlineEngine.shared.extractTOC(from: reopened).items.map(\.title), ["Intro", "Middle"])
        XCTAssertEqual(PDFFixture.linkTargets(in: reopened), [2, 1], "Internal links must survive background snapshot save")

        let p0Anns = try XCTUnwrap(reopened.page(at: 0)?.annotations).filter { $0.type != "Link" }
        XCTAssertTrue(p0Anns.contains { $0.type == "StrikeOut" })
        XCTAssertTrue(p0Anns.contains { $0.type == "Text" && $0.contents == "Background note" })

        let p1Anns = try XCTUnwrap(reopened.page(at: 1)?.annotations).filter { $0.type != "Link" }
        let savedFreeText = try XCTUnwrap(p1Anns.first { $0.type == "FreeText" })
        XCTAssertEqual(savedFreeText.contents, "Styled box")
        XCTAssertEqual(savedFreeText.alignment, .center)
    }

    func testBackgroundSaveCopyFastPathsLeaveOriginalUntouched() async throws {
        let sourceURL = try writeFixture(named: "original.pdf")
        let originalBytes = try Data(contentsOf: sourceURL)
        let document = try XCTUnwrap(PDFDocument(url: sourceURL))

        // 1. Unedited Save Copy -> APFS copy fast path.
        let uneditedCopyURL = folder.appendingPathComponent("unedited_copy.pdf")
        let uneditedPlan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document,
            sourceURL: sourceURL,
            password: nil,
            dirtyAnnotationPages: [],
            dirtyRotationPages: [],
            outlineItems: nil
        ))
        XCTAssertFalse(uneditedPlan.hasDocumentMutations)
        let prep1 = try PDFDocumentSaver.prepareWrite(
            document,
            to: uneditedCopyURL,
            hasPendingNonFigureEdits: false,
            backgroundMutationPlan: uneditedPlan
        )
        _ = try await PDFDocumentSaver.completeWriteInBackground(prep1)
        XCTAssertEqual(try Data(contentsOf: uneditedCopyURL), originalBytes)
        XCTAssertEqual(try Data(contentsOf: sourceURL), originalBytes)

        // 2. Annotation-edited Save Copy -> background write leaves original byte-identical.
        let editedCopyURL = folder.appendingPathComponent("edited_copy.pdf")
        let page0 = try XCTUnwrap(document.page(at: 0))
        PDFAnnotationEngine.shared.addStickyNote(to: page0, pageIndex: 0, at: CGPoint(x: 150, y: 150), text: "Copy only")
        let editedPlan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document,
            sourceURL: sourceURL,
            password: nil,
            dirtyAnnotationPages: [0],
            dirtyRotationPages: [],
            outlineItems: nil
        ))
        let prep2 = try PDFDocumentSaver.prepareWrite(
            document,
            to: editedCopyURL,
            hasPendingNonFigureEdits: true,
            backgroundMutationPlan: editedPlan
        )
        _ = try await PDFDocumentSaver.completeWriteInBackground(prep2)
        XCTAssertEqual(try Data(contentsOf: sourceURL), originalBytes, "Save Copy must never modify the original file")
        XCTAssertEqual(PDFDocument(url: editedCopyURL)?.page(at: 0)?.annotations.first?.contents, "Copy only")
    }

    func testBackgroundMutationSaveAfterIncrementalFigureSaveDoesNotDuplicateFigures() async throws {
        let url = try writeFixture(named: "combined_saved_then_annotated.pdf")
        let document = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(document, sourceURL: url)
        let page0 = try XCTUnwrap(document.page(at: 0))

        // 1. Insert a figure and save incrementally (disk now contains the inserted figure).
        let cgImg = PDFFixture.photoLikeImage(width: 120, height: 80)
        let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: 120, height: 80))
        _ = try XCTUnwrap(store.insertImage(nsImg, cgImage: cgImg, preferredPointSize: CGSize(width: 120, height: 80), on: page0, at: CGPoint(x: 240, y: 180), undoManager: nil))

        let incPlan = PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document,
            sourceURL: url,
            password: nil,
            dirtyAnnotationPages: [],
            dirtyRotationPages: [],
            outlineItems: nil
        )
        let prep1 = try PDFDocumentSaver.prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url),
            hasPendingNonFigureEdits: false,
            backgroundMutationPlan: incPlan
        )
        let outcome1 = try await PDFDocumentSaver.completeWriteInBackground(prep1)
        guard case .written = outcome1 else {
            return XCTFail("Expected initial incremental figure save to write file")
        }
        store.didCompleteDiskSave(savedURL: url, wasFullRewrite: prep1.isFullRewrite)

        let afterInc = try XCTUnwrap(PDFDocument(url: url))
        let afterIncImages = NativePDFExtractor.shared.imageHotspots(for: try XCTUnwrap(afterInc.page(at: 0)), pageIndex: 0)
        XCTAssertEqual(afterIncImages.count, 1)

        // 2. Add a highlight annotation and save with a BackgroundDocumentMutationPlan.
        // Because figure edits already exist on disk (`hasSavedImageLayerEdits == true`),
        // saver must not re-apply them onto a disk-reopened copy (which would duplicate the figure).
        let sel = try XCTUnwrap(document.findString("Mitral", withOptions: .caseInsensitive).first)
        PDFAnnotationEngine.shared.addHighlight(to: page0, pageIndex: 0, selection: sel, color: .yellow)
        let docPlan = PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document,
            sourceURL: url,
            password: nil,
            dirtyAnnotationPages: [0],
            dirtyRotationPages: [],
            outlineItems: nil
        )
        let prep2 = try PDFDocumentSaver.prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url),
            hasPendingNonFigureEdits: true,
            backgroundMutationPlan: docPlan
        )
        let outcome2 = try await PDFDocumentSaver.completeWriteInBackground(prep2)
        guard case .written = outcome2 else {
            return XCTFail("Expected combined save to succeed")
        }

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let reopenedPage0 = try XCTUnwrap(reopened.page(at: 0))
        let finalImages = NativePDFExtractor.shared.imageHotspots(for: reopenedPage0, pageIndex: 0)
        XCTAssertEqual(finalImages.count, 1, "Inserted figure must remain exactly once (not duplicated)")
        XCTAssertTrue(reopenedPage0.annotations.contains { $0.type == "Highlight" })
    }

    func testBackgroundMutationSaveWithUnsavedFigureAndAnnotationPersistsBoth() async throws {
        let url = try writeFixture(named: "combined_unsaved_figure_and_ann.pdf")
        let document = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(document, sourceURL: url)
        let page0 = try XCTUnwrap(document.page(at: 0))

        let cgImg = PDFFixture.photoLikeImage(width: 120, height: 80)
        let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: 120, height: 80))
        _ = try XCTUnwrap(store.insertImage(nsImg, cgImage: cgImg, preferredPointSize: CGSize(width: 120, height: 80), on: page0, at: CGPoint(x: 240, y: 180), undoManager: nil))
        PDFAnnotationEngine.shared.addStickyNote(to: page0, pageIndex: 0, at: CGPoint(x: 120, y: 120), text: "Both saved")

        let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document,
            sourceURL: url,
            password: nil,
            dirtyAnnotationPages: [0],
            dirtyRotationPages: [],
            outlineItems: nil
        ))
        let prepared = try PDFDocumentSaver.prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url),
            hasPendingNonFigureEdits: true,
            backgroundMutationPlan: plan
        )
        let outcome = try await PDFDocumentSaver.completeWriteInBackground(prepared)
        guard case .written = outcome else {
            return XCTFail("Expected combined unsaved figure + annotation save to write")
        }

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let p0 = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertEqual(NativePDFExtractor.shared.imageHotspots(for: p0, pageIndex: 0).count, 1)
        XCTAssertTrue(p0.annotations.contains { $0.type == "Text" && $0.contents == "Both saved" })
    }
}
