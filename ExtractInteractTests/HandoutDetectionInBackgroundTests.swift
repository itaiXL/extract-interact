import PDFKit
import XCTest
@testable import ExtractInteract

/// The viewer detects handouts on its background copy of the document, never on the one on screen.
@MainActor
final class HandoutDetectionInBackgroundTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testBackgroundCopyGivesTheSameAnswerAsTheEngineOnTheFile() async throws {
        let url = folder.appendingPathComponent("lecture.pdf")
        let pages = (1...4).map { PDFFixture.Page(text: [.init("Slide \($0) heading", at: CGPoint(x: 60, y: 300))]) }
        try PDFFixture.makeData(pages: pages).write(to: url)

        let fromBackground = await PDFBackgroundDocument(url: url).detectHandoutGrid()
        let direct = try XCTUnwrap(PDFDocument(url: url))
        let expected = PDFSlideLayoutEngine.shared.detectHandoutGrid(in: try XCTUnwrap(direct.documentRef), pdfDoc: direct)

        let result = try XCTUnwrap(fromBackground)
        XCTAssertEqual(result.isMultiSlideHandout, expected.isMultiSlideHandout)
        XCTAssertEqual(result.rows, expected.rows)
        XCTAssertEqual(result.columns, expected.columns)
        XCTAssertEqual(result.totalDetectedSlides, expected.totalDetectedSlides)
        XCTAssertFalse(result.isMultiSlideHandout, "one slide per page")
    }

    func testAFileThatCannotBeOpenedGivesNoAnswer() async {
        let missing = folder.appendingPathComponent("gone.pdf")
        let result = await PDFBackgroundDocument(url: missing).detectHandoutGrid()
        XCTAssertNil(result)
    }
}
