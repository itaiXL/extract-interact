import PDFKit
import XCTest
@testable import ExtractInteract

/// The Notes list is rebuilt page by page; listing a page must give exactly that page's part of the whole list.
@MainActor
final class NotesPerPageTests: XCTestCase {

    func testListingPageByPageMatchesListingTheWholeDocument() throws {
        let document = PDFFixture.makeDocument(pages: [
            .init(text: [.init("Aortic stenosis murmur radiates", at: CGPoint(x: 60, y: 300))]),
            .init(text: [.init("Nothing marked on this page", at: CGPoint(x: 60, y: 300))]),
            .init(text: [.init("Mitral regurgitation is holosystolic", at: CGPoint(x: 60, y: 330)),
                         .init("Tricuspid findings vary with breathing", at: CGPoint(x: 60, y: 120))]),
        ])
        let engine = PDFAnnotationEngine.shared
        let first = try XCTUnwrap(document.page(at: 0))
        let third = try XCTUnwrap(document.page(at: 2))
        let lower = try XCTUnwrap(document.findString("Tricuspid", withOptions: []).first)
        let upper = try XCTUnwrap(document.findString("Mitral", withOptions: []).first)
        engine.addHighlight(to: third, pageIndex: 2, selection: lower, color: .green)
        engine.addHighlight(to: third, pageIndex: 2, selection: upper, color: .blue)
        engine.addStickyNote(to: first, pageIndex: 0, at: CGPoint(x: 300, y: 300), text: "Check grading")

        let whole = engine.extractAllAnnotations(from: document)
        let pieced = (0..<document.pageCount).flatMap { index in
            engine.annotationRecords(on: document.page(at: index)!, pageIndex: index)
        }

        XCTAssertEqual(pieced.map(\.id), whole.map(\.id))
        XCTAssertEqual(pieced.map(\.pageIndex), [0, 2, 2])
        XCTAssertEqual(pieced.last?.color, .green, "within a page, top of the page first")
    }

    func testTidyingOnePageLeavesTheOthersAlone() throws {
        let document = PDFFixture.makeDocument(pages: [.init(text: []), .init(text: [])])
        let engine = PDFAnnotationEngine.shared
        for index in 0..<2 {
            let page = try XCTUnwrap(document.page(at: index))
            let abandoned = PDFAnnotation(bounds: CGRect(x: 50, y: 50, width: 100, height: 20), forType: .freeText, withProperties: nil)
            abandoned.contents = ""
            abandoned.modificationDate = Date().addingTimeInterval(-60)
            page.addAnnotation(abandoned)
        }

        engine.normalizeTextBoxes(on: try XCTUnwrap(document.page(at: 1)))

        XCTAssertEqual(document.page(at: 0)?.annotations.count, 1, "page 1 was not asked about")
        XCTAssertEqual(document.page(at: 1)?.annotations.count, 0, "an empty text box abandoned a minute ago is removed")
    }
}
