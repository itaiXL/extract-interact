import PDFKit
import XCTest
@testable import ExtractInteract

/// The `HasTOC` keyword that makes "has a Table of Contents" visible to Spotlight: when it is written,
/// what else in the file it must leave alone, and the folder pass that adds it to existing PDFs.
@MainActor
final class TOCMarkerTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private let lectureInfo = "<< /Title (Lecture 4) /Author (Dr. Example) /Subject (Renal) /Creator (PowerPoint) /Producer (Acme PDF 1.0) /Keywords (alpha, beta gamma) /CreationDate (D:20200102030405Z) /ModDate (D:20210102030405Z) /Company (Uni) >>"

    private let realHeadings = ["Introduction", "Anatomy", "Pathology"]
    private let slideHeadings = ["1. dia: Neurology 3. Inflammatory", "2. dia: Inflammatory diseases", "3. dia"]

    private var realItems: [PDFTOCItem] {
        realHeadings.enumerated().map { PDFTOCItem(title: $1, pageNumber: $0 + 1) }
    }

    @discardableResult
    private func writeFile(_ name: String, info: String? = nil, headings: [String] = [], in subfolder: String? = nil) throws -> URL {
        var directory: URL = folder
        if let subfolder {
            directory = folder.appendingPathComponent(subfolder, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let url = directory.appendingPathComponent(name)
        try PDFFixture.linkedDocumentData(info: info, headings: headings).write(to: url)
        return url
    }

    private func titles(in url: URL) throws -> [String] {
        PDFTOCMarker.outlineItems(of: try XCTUnwrap(PDFDocument(url: url))).map(\.title)
    }

    // MARK: - Writing the marker with a Table of Contents

    func testEmbeddingARealTOCAddsTheMarkerAsAnOrdinaryKeywordsString() throws {
        let url = try writeFile("lecture.pdf", info: lectureInfo)
        let document = try XCTUnwrap(PDFDocument(url: url))

        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: realItems)
        try PDFDocumentSaver.write(document, to: url)

        XCTAssertEqual(PDFFixture.rawInformation(at: url)["Keywords"], "alpha, beta gamma, HasTOC",
                       "existing keywords are kept and the field stays a plain string, not an array")
        XCTAssertTrue(PDFTOCMarker.isMarked(try XCTUnwrap(PDFDocument(url: url))))
        XCTAssertEqual(try titles(in: url), realHeadings)
    }

    func testAFileWithoutKeywordsGetsOnlyTheMarker() throws {
        let url = try writeFile("bare.pdf")
        let document = try XCTUnwrap(PDFDocument(url: url))

        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: realItems)
        try PDFDocumentSaver.write(document, to: url)

        XCTAssertEqual(PDFFixture.rawInformation(at: url)["Keywords"], "HasTOC")
    }

    func testEditingTheTOCAgainDoesNotDuplicateTheMarker() throws {
        let url = try writeFile("lecture.pdf", info: lectureInfo)
        let first = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: first, items: realItems)
        try PDFDocumentSaver.write(first, to: url)
        _ = PDFOutlineEngine.shared.embedTOC(in: first, items: realItems + [PDFTOCItem(title: "Summary", pageNumber: 3)])
        try PDFDocumentSaver.write(first, to: url)

        let second = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: second, items: realItems)
        try PDFDocumentSaver.write(second, to: url)

        XCTAssertEqual(PDFFixture.rawInformation(at: url)["Keywords"], "alpha, beta gamma, HasTOC")
        XCTAssertEqual(PDFTOCMarker.keywords(of: try XCTUnwrap(PDFDocument(url: url))), ["alpha", "beta gamma", "HasTOC"])
    }

    func testNoHeadingsMeansNoMarker() throws {
        let url = try writeFile("lecture.pdf", info: lectureInfo)
        let document = try XCTUnwrap(PDFDocument(url: url))

        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: [])
        try PDFDocumentSaver.write(document, to: url)

        XCTAssertEqual(PDFFixture.rawInformation(at: url)["Keywords"], "alpha, beta gamma")
    }

    func testEmptyingTheTOCRemovesTheMarkerAndNothingElse() throws {
        let url = try writeFile("lecture.pdf", info: lectureInfo)
        let document = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: realItems)
        try PDFDocumentSaver.write(document, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: reopened, items: [])
        try PDFDocumentSaver.write(reopened, to: url)

        XCTAssertEqual(PDFFixture.rawInformation(at: url)["Keywords"], "alpha, beta gamma")
        XCTAssertEqual(try titles(in: url), [])
    }

    func testRemovingTheOnlyKeywordRemovesTheField() throws {
        let url = try writeFile("bare.pdf")
        let document = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: realItems)
        try PDFDocumentSaver.write(document, to: url)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFOutlineEngine.shared.embedTOC(in: reopened, items: [])
        try PDFDocumentSaver.write(reopened, to: url)

        XCTAssertNil(PDFFixture.rawInformation(at: url)["Keywords"])
    }

    func testSlideNumberBookmarksAreNotMarkedButAnExistingMarkerStays() throws {
        let url = try writeFile("slides.pdf", info: lectureInfo)
        let document = try XCTUnwrap(PDFDocument(url: url))
        let slideItems = slideHeadings.enumerated().map { PDFTOCItem(title: $1, pageNumber: $0 + 1) }

        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: slideItems)
        XCTAssertFalse(PDFTOCMarker.isMarked(document), "an export's per-slide bookmarks are not a Table of Contents")

        PDFTOCMarker.setMarked(true, in: document)
        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: slideItems)
        XCTAssertTrue(PDFTOCMarker.isMarked(document), "a marker set by hand is not taken away by a later edit")
    }

    // MARK: - What a TOC save must keep

    func testATOCSaveKeepsAllDocumentInformationLinksAndAnnotations() throws {
        let url = try writeFile("lecture.pdf", info: lectureInfo)
        let document = try XCTUnwrap(PDFDocument(url: url))
        PDFAnnotationEngine.shared.addStickyNote(to: try XCTUnwrap(document.page(at: 1)), pageIndex: 1, at: CGPoint(x: 300, y: 200), text: "Revise")

        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: realItems)
        try PDFDocumentSaver.write(document, to: url)

        let raw = PDFFixture.rawInformation(at: url)
        XCTAssertEqual(raw["Title"], "Lecture 4")
        XCTAssertEqual(raw["Author"], "Dr. Example")
        XCTAssertEqual(raw["Subject"], "Renal")
        XCTAssertEqual(raw["Creator"], "PowerPoint")
        XCTAssertEqual(raw["Producer"], "Acme PDF 1.0", "the producer is not replaced by the system's PDF writer")
        XCTAssertEqual(raw["Company"], "Uni", "entries outside the standard set are kept")

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let created = try XCTUnwrap(reopened.documentAttributes?[PDFDocumentAttribute.creationDateAttribute] as? Date)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let expected = try XCTUnwrap(calendar.date(from: DateComponents(year: 2020, month: 1, day: 2, hour: 3, minute: 4, second: 5)))
        XCTAssertEqual(created.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1, "the creation date is not reset to today")

        XCTAssertEqual(PDFFixture.linkTargets(in: reopened), [2, 1])
        XCTAssertEqual(reopened.page(at: 1)?.annotations.first?.contents, "Revise")
        XCTAssertEqual(try titles(in: url), realHeadings)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["lecture.pdf"])
    }

    func testAFailedValidationLeavesTheFileUntouched() throws {
        let url = try writeFile("lecture.pdf", info: lectureInfo)
        let original = try Data(contentsOf: url)
        let document = try XCTUnwrap(PDFDocument(url: url))
        PDFTOCMarker.setMarked(true, in: document)

        XCTAssertThrowsError(try PDFDocumentSaver.write(document, to: url) { _ in false })

        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["lecture.pdf"])
    }

    // MARK: - Telling a real outline from an automatic one

    func testAssessmentOfOutlines() {
        func assess(_ titles: [String], pages: Int) -> PDFTOCMarker.OutlineAssessment {
            PDFTOCMarker.assess(items: titles.enumerated().map { PDFTOCItem(title: $1, pageNumber: $0 + 1) }, pageCount: pages)
        }
        func isAutomatic(_ titles: [String], pages: Int) -> Bool {
            assess(titles, pages: pages).autoGeneratedReason != nil
        }

        XCTAssertEqual(assess([], pages: 10), .empty)
        XCTAssertEqual(assess(["Introduction", "Anatomy", "Physiology", "Pathology"], pages: 40), .genuine)
        XCTAssertEqual(assess(["1. Diagnosis", "2. Dialysis", "2.1 Access"], pages: 30), .genuine,
                       "numbered chapters are not slide numbers")
        XCTAssertEqual(assess(["Intro", "Heart", "Lungs", "Summary"], pages: 4), .genuine,
                       "one heading per page is fine when the titles differ")

        XCTAssertTrue(isAutomatic(slideHeadings, pages: 3))
        XCTAssertTrue(isAutomatic(["21. dia", "22. dia", "23. dia: Rabies"], pages: 30))
        XCTAssertTrue(isAutomatic(["Slide 1", "Slide 2: Overview", "slide 3"], pages: 3))
        XCTAssertTrue(isAutomatic(["1", "2", "3", "4"], pages: 4))
        XCTAssertTrue(isAutomatic(["Contents"], pages: 20), "a single heading is not a Table of Contents")
        XCTAssertTrue(isAutomatic(["", "  "], pages: 20))
        XCTAssertTrue(isAutomatic(
            ["Intro", "Canine distemper", "Canine distemper", "Canine distemper", "Rabies", "Rabies"], pages: 6
        ), "one bookmark per slide, repeating the topic")
        XCTAssertTrue(isAutomatic(["Heart", "Heart", "Heart", "Lungs", "Lungs", "Liver"], pages: 60),
                      "mostly repeated titles, even in a long document")
    }
}
