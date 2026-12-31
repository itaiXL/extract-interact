import PDFKit
import XCTest
@testable import ExtractInteract

/// Making a PDF searchable: bounded memory, pages drawn as they are shown, and no harm done on failure.
/// A stand-in recognizer replaces Vision, so these tests are fast and do not depend on what Vision reads.
@MainActor
final class PDFOCROrchestratorTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Recognizes one line, "Stub", in an empty area near the top left of every page, slowly enough
    /// that a renderer running ahead unchecked would pile up pages.
    private nonisolated static let stubBox = CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.05)
    private let slowStub: OCRRecognizer = { _ in
        Thread.sleep(forTimeInterval: 0.01)
        return [OCRRecognizedLine(text: "Stub", box: PDFOCROrchestratorTests.stubBox)]
    }

    private func writeLongFixture(pages: Int) throws -> URL {
        let url = folder.appendingPathComponent("long.pdf")
        let content = (1...pages).map { PDFFixture.Page(text: [.init("Page \($0)", at: CGPoint(x: 60, y: 60))]) }
        try PDFFixture.makeData(pages: content).write(to: url)
        return url
    }

    func testALongDocumentHoldsOnlyAFewRenderedPagesAtOnce() async throws {
        let source = try writeLongFixture(pages: 40)
        let output = folder.appendingPathComponent("long (OCR).pdf")
        let counter = OCRRenderedPageCounter()

        try await PDFOCROrchestrator.shared.makeSearchablePDF(
            sourceURL: source, outputURL: output, scale: 1, recognizer: slowStub, counter: counter, onProgress: { _ in }
        )

        XCTAssertGreaterThan(counter.peak, 0)
        XCTAssertLessThanOrEqual(counter.peak, 2, "the page being recognized and the one rendered ahead of it")
        let result = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(result.pageCount, 40)
        let lastPage = try XCTUnwrap(result.page(at: 39)?.string)
        XCTAssertTrue(lastPage.contains("Page 40"), "the page's own text is kept")
        XCTAssertTrue(lastPage.contains("Stub"), "the recognized text is added")
    }

    func testARotatedPageWithAnOffsetMediaBoxComesOutUprightWithTheTextWhereItWasSeen() async throws {
        let document = PDFFixture.makeDocument(pages: [PDFFixture.Page(text: [.init("Offset page", at: CGPoint(x: 160, y: 300))])])
        let page = try XCTUnwrap(document.page(at: 0))
        page.setBounds(CGRect(x: 100, y: 50, width: 620, height: 355), for: .mediaBox)
        page.rotation = 90
        let source = folder.appendingPathComponent("turned.pdf")
        XCTAssertTrue(document.write(to: source))
        let output = folder.appendingPathComponent("turned (OCR).pdf")

        try await PDFOCROrchestrator.shared.makeSearchablePDF(
            sourceURL: source, outputURL: output, scale: 1, recognizer: slowStub, onProgress: { _ in }
        )

        let result = try XCTUnwrap(PDFDocument(url: output))
        let written = try XCTUnwrap(result.page(at: 0))
        // Shown sideways, the 620 × 355 box is 355 wide and 620 tall; the copy is drawn that way up.
        XCTAssertEqual(written.bounds(for: .mediaBox), CGRect(x: 0, y: 0, width: 355, height: 620))
        XCTAssertEqual(written.rotation, 0)
        XCTAssertTrue(written.string?.contains("Offset page") == true)

        let stub = try XCTUnwrap(result.findString("Stub", withOptions: []).first)
        let bounds = stub.bounds(for: written)
        let expected = CGRect(x: Self.stubBox.minX * 355, y: Self.stubBox.minY * 620,
                              width: Self.stubBox.width * 355, height: Self.stubBox.height * 620)
        XCTAssertEqual(bounds.minX, expected.minX, accuracy: 3, "recognized text sits where it was seen on the page")
        XCTAssertTrue(bounds.midY > expected.minY - 3 && bounds.midY < expected.maxY + 3, "\(bounds) vs \(expected)")
    }

    // MARK: - Failure leaves things as they were

    private func writeExistingResult() throws -> (url: URL, data: Data) {
        let url = folder.appendingPathComponent("lecture (OCR).pdf")
        let data = PDFFixture.makeData(pages: [PDFFixture.Page(text: [.init("Earlier good result", at: CGPoint(x: 60, y: 300))])])
        try data.write(to: url)
        return (url, data)
    }

    func testAFailedRunLeavesAnExistingOutputFileUntouched() async throws {
        let existing = try writeExistingResult()
        let source = folder.appendingPathComponent("lecture.pdf")
        try Data("not a PDF".utf8).write(to: source)

        do {
            _ = try await PDFOCROrchestrator.shared.runChunkedOCR(
                sourceURL: source, outputURL: existing.url, preferredEngine: .visionStandard, onProgress: { _ in }
            )
            XCTFail("OCR of a file that is not a PDF should fail")
        } catch {}

        XCTAssertEqual(try Data(contentsOf: existing.url), existing.data)
    }

    func testARunCancelledHalfwayLeavesAnExistingOutputFileUntouched() async throws {
        let existing = try writeExistingResult()
        let source = try writeLongFixture(pages: 12)

        let run = Task.detached { [slowStub] in
            try await PDFOCROrchestrator.shared.makeSearchablePDF(
                sourceURL: source, outputURL: existing.url, scale: 1, recognizer: slowStub,
                onProgress: { progress in
                    if progress.currentPage == 4 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
        }
        do {
            try await run.value
            XCTFail("the run should stop when cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: existing.url), existing.data)
    }

    func testScaleXIsClampedForExtremelyNarrowVisionBoxes() async throws {
        let source = folder.appendingPathComponent("narrow.pdf")
        try PDFFixture.makeData(pages: [PDFFixture.Page(text: [.init("Slide", at: CGPoint(x: 40, y: 40))])]).write(to: source)
        let output = folder.appendingPathComponent("narrow (OCR).pdf")

        let degenerateStub: OCRRecognizer = { _ in
            [OCRRecognizedLine(text: "Very Long Recognized String In Tiny Box", box: CGRect(x: 0.2, y: 0.6, width: 0.0005, height: 0.04))]
        }
        try await PDFOCROrchestrator.shared.makeSearchablePDF(
            sourceURL: source, outputURL: output, scale: 1, recognizer: degenerateStub, onProgress: { _ in }
        )

        let result = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(result.pageCount, 1)
        XCTAssertTrue(result.page(at: 0)?.string?.contains("Very Long") == true)
    }
}
