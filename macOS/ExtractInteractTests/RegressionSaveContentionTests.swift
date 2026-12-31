import AppKit
import PDFKit
import XCTest
import os
@testable import ExtractInteract

@MainActor
final class RegressionSaveContentionTests: XCTestCase {
    private typealias Saver = PDFDocumentSaver
    private let root = FileManager.default.temporaryDirectory

    private func sheet(_ label: String) -> Data {
        PDFFixture.makeData(pages: [.init(text: [.init(label, at: CGPoint(x: 72, y: 180))])])
    }

    private func destination(_ name: String) throws -> URL {
        let url = root.appendingPathComponent("Race-\(name).pdf")
        try sheet("Original \(name)").write(to: url, options: .atomic)
        return url
    }

    private func editedViewer(_ url: URL, note: String) throws -> NativePDFDocumentViewer {
        let viewer = NativePDFDocumentViewer(fileURL: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        viewer.docState.pdfDocument = doc
        viewer.docState.saveLedger.knownStamp = try XCTUnwrap(Saver.DiskStamp(of: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let mark = PDFAnnotation(bounds: CGRect(x: 34, y: 42, width: 26, height: 26), forType: .square, withProperties: nil)
        mark.contents = note
        page.addAnnotation(mark)
        viewer.scheduleAutoSave(annotationPage: 0)
        return viewer
    }

    // Wait for an actual coordinated peer, then give the validated writer a
    // head start. The timeout frees even a blocked main actor on the old code.
    private func withSlowWriter(_ name: String, during: () async throws -> Void) async throws {
        let url = try destination(name)
        let entered = expectation(description: "entered")
        let release = DispatchSemaphore(value: 0)
        let validated = expectation(description: "validated")
        let finished = OSAllocatedUnfairLock(initialState: false)
        let peer = expectation(description: "peer")
        let holding = OSAllocatedUnfairLock(initialState: false)
        let started = ProcessInfo.processInfo.systemUptime
        let doc = try XCTUnwrap(PDFDocument(data: sheet("Local \(name)")))
        let prepared = try Saver.prepareWrite(doc, to: url, onlyIfUnchangedSince: Saver.DiskStamp(of: url),
            validating: { _ in validated.fulfill(); return true })
        DispatchQueue.global(qos: .userInitiated).async {
            defer { peer.fulfill() }
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { _ in
                holding.withLock { $0 = true }
                entered.fulfill()
                _ = release.wait(timeout: .now() + 0.85)
                holding.withLock { $0 = false }
            }
            XCTAssertNil(error)
        }
        defer { release.signal() }
        await fulfillment(of: [entered], timeout: 3)
        let slow = Task.detached {
            defer { finished.withLock { $0 = true } }
            return try Saver.completeWrite(prepared)
        }
        await fulfillment(of: [validated], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(finished.withLock { $0 })
        let start = ProcessInfo.processInfo.systemUptime
        try await during()
        let end = ProcessInfo.processInfo.systemUptime
        let held = holding.withLock { $0 }
        release.signal()
        guard case .written = try await slow.value else { return XCTFail("Lost the first document") }
        await fulfillment(of: [peer], timeout: 3)
        print("QL_CONTENTION case=\(name) otherMS=\((end-start)*1000) totalMS=\((ProcessInfo.processInfo.systemUptime-started)*1000) held=\(held)")
        XCTAssertTrue(held, "A different destination waited for the coordinated writer")
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.string, "Local \(name)")
    }

    func testIndependentPreparationAndSwapDuringCoordination() async throws {
        let url = try destination("second")
        let doc = try XCTUnwrap(PDFDocument(data: sheet("Local second")))
        try await withSlowWriter("first") {
            let t = ProcessInfo.processInfo.systemUptime
            let other = try Saver.prepareWrite(doc, to: url, onlyIfUnchangedSince: Saver.DiskStamp(of: url))
            let p = ProcessInfo.processInfo.systemUptime
            guard case .written(let stamp) = try Saver.completeWrite(other) else { return XCTFail() }
            print("QL_OTHER prepareMS=\((p-t)*1000) finishMS=\((ProcessInfo.processInfo.systemUptime-p)*1000)")
            XCTAssertEqual(stamp, Saver.DiskStamp(of: url))
        }
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.string, "Local second")
    }

    func testIndependentCloseDuringCoordination() async throws {
        let url = try destination("close")
        let original = try Data(contentsOf: url)
        let viewer = try editedViewer(url, note: "Close mark")
        defer { viewer.docState.autoSaveTask?.cancel() }
        try await withSlowWriter("busy") {
            XCTAssertTrue(viewer.prepareToLeaveDocument(closing: true))
            XCTAssertFalse(viewer.docState.hasUnsavedAnnotations)
            XCTAssertEqual(viewer.docState.saveLedger.knownStamp, Saver.DiskStamp(of: url))
        }
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.map(\.contents), ["Close mark"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(Saver.sessionOriginalBackup(of: url)).url), original)
    }

    func testSameFileCloseAfterSwapBeforeMainActorCompletion() async throws {
        let url = try destination("late")
        let viewer = try editedViewer(url, note: "First mark")
        let state = viewer.docState
        let ledger = state.saveLedger
        defer { state.autoSaveTask?.cancel() }
        let initial = try XCTUnwrap(ledger.knownStamp)
        let earlier = try XCTUnwrap(viewer.performAsyncSave(showFeedback: false))
        // Run after the save is handed to its worker, but hold the main
        // actor until the worker posts its stamp. No modal input is needed.
        func interceptSwap() throws {
            let until = ProcessInfo.processInfo.systemUptime + 3
            while ledger.effectiveKnownStamp(for: url) == initial && ProcessInfo.processInfo.systemUptime < until {
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard ledger.inFlight, ledger.effectiveKnownStamp(for: url) != initial else {
                return XCTFail("Did not intercept the gap between swap and completion")
            }
            let box = try XCTUnwrap(state.pdfDocument?.page(at: 0)?.annotations.first)
            box.contents = "Latest mark"
            viewer.scheduleAutoSave(annotationPage: 0)
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(viewer.prepareToLeaveDocument(closing: true))
            print("QL_CLOSE afterSwapMS=\((ProcessInfo.processInfo.systemUptime-start)*1000)")
            XCTAssertEqual(ledger.knownStamp, Saver.DiskStamp(of: url))
            XCTAssertEqual(ledger.effectiveKnownStamp(for: url), Saver.DiskStamp(of: url))
        }
        let close = Task { @MainActor in try interceptSwap() }
        try await close.value
        await earlier.value
        XCTAssertFalse(ledger.inFlight)
        XCTAssertFalse(state.hasUnsavedAnnotations)
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.map(\.contents), ["Latest mark"])
        XCTAssertEqual(ledger.knownStamp, Saver.DiskStamp(of: url), "Older completion must not regress the stamp")
    }

    func testCoordinatedDeletionDoesNotResurrectFile() async throws {
        let url = try destination("delete")
        let entered = expectation(description: "coordinated deletion")
        let finished = expectation(description: "deletion finished")
        let validated = DispatchSemaphore(value: 0)
        let doc = try XCTUnwrap(PDFDocument(data: sheet("Stale local")))
        let prepared = try Saver.prepareWrite(doc, to: url, onlyIfUnchangedSince: Saver.DiskStamp(of: url),
            validating: { _ in validated.signal(); return true })
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { coordinated in
                entered.fulfill()
                XCTAssertEqual(validated.wait(timeout: .now() + 3), .success)
                Thread.sleep(forTimeInterval: 0.18)
                do { try FileManager.default.removeItem(at: coordinated) } catch { XCTFail("\(error)") }
            }
            XCTAssertNil(error)
            finished.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        do {
            _ = try await Saver.completeWriteInBackground(prepared)
            XCTFail("Resurrected a deleted destination")
        } catch Saver.SaveError.changedOnDisk { }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testIndependentViewerSaveDuringCoordination() async throws {
        let url = try destination("feedback")
        let viewer = try editedViewer(url, note: "Manual mark")
        defer { viewer.docState.autoSaveTask?.cancel() }
        try await withSlowWriter("working") {
            let save = try XCTUnwrap(viewer.performAsyncSave(showFeedback: true))
            await save.value
            XCTAssertFalse(viewer.docState.hasUnsavedAnnotations)
            XCTAssertNil(viewer.docState.savingStatusText)
            XCTAssertEqual(viewer.docState.saveLedger.knownStamp, Saver.DiskStamp(of: url))
        }
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.map(\.contents), ["Manual mark"])
    }

    func testCloseOvertakesQueuedWorkerThenAnotherSaveStarts() async throws {
        let url = try destination("early")
        let viewer = try editedViewer(url, note: "Draft")
        let state = viewer.docState
        defer { state.autoSaveTask?.cancel() }
        let box = try XCTUnwrap(state.pdfDocument?.page(at: 0)?.annotations.first)
        let first = try XCTUnwrap(viewer.performAsyncSave(showFeedback: true))
        box.contents = "Close won"
        viewer.scheduleAutoSave(annotationPage: 0)
        XCTAssertNil(viewer.performAsyncSave(showFeedback: true))
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(viewer.prepareToLeaveDocument(closing: true))
        print("QL_CLOSE beforeWorkerMS=\((ProcessInfo.processInfo.systemUptime-start)*1000)")
        XCTAssertNil(state.savingStatusText)
        XCTAssertNil(state.saveLedger.pendingSaveFeedback)
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.map(\.contents), ["Close won"])
        // Keep the viewer alive to exercise a later save before the older
        // completion runs. A stale failure must not clear this new request.
        box.contents = "Next edit"
        viewer.scheduleAutoSave(annotationPage: 0)
        let latest = try XCTUnwrap(viewer.performAsyncSave(showFeedback: true))
        await first.value
        await latest.value
        XCTAssertFalse(state.saveLedger.inFlight)
        XCTAssertFalse(state.hasUnsavedAnnotations)
        XCTAssertNil(state.saveErrorMessage)
        XCTAssertFalse(state.saveLedger.conflictPending)
        XCTAssertEqual(state.saveLedger.knownStamp, Saver.DiskStamp(of: url))
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.annotations.map(\.contents), ["Next edit"])
    }

    func testSameDestinationWaitsThroughStampPublication() async throws {
        let url = try destination("ordered")
        let ledger = ViewerSaveLedger()
        ledger.knownStamp = try XCTUnwrap(Saver.DiskStamp(of: url))
        let swapped = expectation(description: "ready to publish")
        let first = try XCTUnwrap(PDFDocument(data: sheet("First revision")))
        let second = try XCTUnwrap(PDFDocument(data: sheet("Last revision")))
        let prepared = try Saver.prepareWrite(first, to: url, onlyIfUnchangedSince: ledger.knownStamp,
            onSwapped: { stamp in
                swapped.fulfill()
                Thread.sleep(forTimeInterval: 0.25)
                ledger.recordInFlightSwapped(for: url, stamp: stamp)
            })
        ledger.recordInFlightStart(for: url)
        let earlier = Task.detached { try Saver.completeWrite(prepared) }
        await fulfillment(of: [swapped], timeout: 3)
        let start = ProcessInfo.processInfo.systemUptime
        let reservation = Saver.WriteReservation(for: url)
        let current = try XCTUnwrap(ledger.effectiveKnownStamp(for: url))
        print("QL_CLOSE publicationMS=\((ProcessInfo.processInfo.systemUptime-start)*1000)")
        XCTAssertNotEqual(current, ledger.knownStamp)
        XCTAssertEqual(current, Saver.DiskStamp(of: url))
        let next = try Saver.prepareWrite(second, to: url, onlyIfUnchangedSince: current, reservation: reservation)
        guard case .written = try Saver.completeWrite(next) else { return XCTFail("Lost the latest revision") }
        guard case .written = try await earlier.value else { return XCTFail("Lost the first revision") }
        XCTAssertEqual(PDFDocument(url: url)?.page(at: 0)?.string, "Last revision")
    }

    func testRejectedNewerSaveDoesNotReviveOlderWritesOrNoOp() async throws {
        let url = try destination("reject")
        let original = try Data(contentsOf: url)
        let stamp = try XCTUnwrap(Saver.DiskStamp(of: url))
        let doc = try XCTUnwrap(PDFDocument(data: sheet("Older save")))
        let old = try Saver.prepareWrite(doc, to: url, onlyIfUnchangedSince: stamp)
        let unchanged = try Saver.prepareWrite(doc, to: url, onlyIfUnchangedSince: stamp, hasPendingNonFigureEdits: false)
        XCTAssertFalse(unchanged.isFullRewrite)
        let invalid = try Saver.prepareWrite(doc, to: url, onlyIfUnchangedSince: stamp, validating: { _ in false })
        XCTAssertThrowsError(try Saver.completeWrite(invalid)) { error in
            guard case Saver.SaveError.writtenFileDiffers = error else { return XCTFail("\(error)") }
        }
        for pending in [old, unchanged] {
            guard case .superseded = try await Saver.completeWriteInBackground(pending) else { return XCTFail() }
        }
        XCTAssertEqual(stamp, Saver.DiskStamp(of: url))
        XCTAssertEqual(original, try Data(contentsOf: url))
    }
}
