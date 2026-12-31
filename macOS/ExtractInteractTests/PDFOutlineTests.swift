import PDFKit
import XCTest
@testable import ExtractInteract

/// Table-of-contents embedding, reading back, Markdown export and bulk-paste parsing.
@MainActor
final class PDFOutlineTests: XCTestCase {

    private func makeDocument(pageCount: Int) -> PDFDocument {
        let pages = (1...pageCount).map { number in
            PDFFixture.Page(text: [.init("Page \(number)", at: CGPoint(x: 60, y: 300))])
        }
        return PDFFixture.makeDocument(pages: pages)
    }

    private let sampleItems = [
        PDFTOCItem(title: "Introduction", pageNumber: 1, level: 0),
        PDFTOCItem(title: "Background", pageNumber: 2, level: 1),
        PDFTOCItem(title: "Methods", pageNumber: 3, level: 0),
        PDFTOCItem(title: "Sampling", pageNumber: 4, level: 1),
    ]

    private func assertMatchesSample(_ items: [PDFTOCItem], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(items.map(\.title), ["Introduction", "Background", "Methods", "Sampling"], file: file, line: line)
        XCTAssertEqual(items.map(\.pageNumber), [1, 2, 3, 4], file: file, line: line)
        XCTAssertEqual(items.map(\.level), [0, 1, 0, 1], file: file, line: line)
    }

    func testEmbeddedOutlineReadsBackWithTitlesPagesAndNesting() {
        let document = makeDocument(pageCount: 4)

        XCTAssertTrue(PDFOutlineEngine.shared.embedTOC(in: document, items: sampleItems))

        XCTAssertEqual(document.outlineRoot?.numberOfChildren, 2, "two top-level headings")
        assertMatchesSample(PDFOutlineEngine.shared.extractTOC(from: document).items)
    }

    /// This is the path the viewer uses for every table-of-contents edit, followed by autosave.
    func testOutlineEmbeddedInAnOpenDocumentSurvivesSavingAndReopening() throws {
        let document = makeDocument(pageCount: 4)
        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: sampleItems)

        let data = try XCTUnwrap(document.dataRepresentation())
        let reopened = try XCTUnwrap(PDFDocument(data: data))

        assertMatchesSample(PDFOutlineEngine.shared.extractTOC(from: reopened).items)
    }

    /// The file-to-file path rebuilds the document, and that one does persist.
    func testOutlineEmbeddedFileToFileSurvivesReopening() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let source = folder.appendingPathComponent("source.pdf")
        let output = folder.appendingPathComponent("with-toc.pdf")
        let pages = (1...4).map { PDFFixture.Page(text: [.init("Page \($0)", at: CGPoint(x: 60, y: 300))]) }
        try PDFFixture.makeData(pages: pages).write(to: source)

        let written = try await PDFOutlineEngine.shared.embedTOC(sourceURL: source, outputURL: output, items: sampleItems)

        XCTAssertEqual(written.standardizedFileURL, output.standardizedFileURL)
        let reopened = try XCTUnwrap(PDFDocument(url: output))
        assertMatchesSample(PDFOutlineEngine.shared.extractTOC(from: reopened).items)
        XCTAssertNil(PDFDocument(url: source)?.outlineRoot, "the source file must be left untouched")
    }

    func testAPageNumberPastTheEndIsClampedToTheLastPage() {
        let document = makeDocument(pageCount: 3)
        _ = PDFOutlineEngine.shared.embedTOC(in: document, items: [PDFTOCItem(title: "Appendix", pageNumber: 99)])
        XCTAssertEqual(PDFOutlineEngine.shared.extractTOC(from: document).items.map(\.pageNumber), [3])
    }

    func testADocumentWithoutAnOutlineHasNoItems() {
        XCTAssertTrue(PDFOutlineEngine.shared.extractTOC(from: makeDocument(pageCount: 2)).items.isEmpty)
    }

    func testMarkdownExportUsesHeadingDepthPerLevel() {
        let markdown = PDFOutlineEngine.shared.generateMarkdown(for: sampleItems, title: "Lecture 1")
        let lines = markdown.components(separatedBy: "\n")

        XCTAssertEqual(lines.first, "# Table of Contents: Lecture 1")
        XCTAssertTrue(lines.contains("## Introduction *(Page 1)*"))
        XCTAssertTrue(lines.contains("  ### Background *(Page 2)*"))
    }

    func testBulkPasteReadsHeadingMarkersAndCommonPageNumberStyles() {
        let pasted = """
        # Introduction ........ 1
        ## Background (p. 3)
        ### Detail - 12
        1.2 Dosage  20
        """

        let items = PDFOutlineEngine.shared.parseBulkTOCText(pasted)

        XCTAssertEqual(items.map(\.title), ["Introduction", "Background", "Detail", "1.2 Dosage"])
        XCTAssertEqual(items.map(\.pageNumber), [1, 3, 12, 20])
        XCTAssertEqual(items.map(\.level), [0, 1, 2, 1])
    }

    func testBulkPasteNumbersPagelessLinesFromTheStartPage() {
        let items = PDFOutlineEngine.shared.parseBulkTOCText("Alpha\nBeta\n\nGamma", defaultStartPage: 5)
        XCTAssertEqual(items.map(\.title), ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(items.map(\.pageNumber), [5, 6, 7])
    }

    func testBulkPasteTreatsFourSpaceIndentAsOneLevel() {
        let items = PDFOutlineEngine.shared.parseBulkTOCText("Chapter\n    Section\n        Subsection")
        XCTAssertEqual(items.map(\.level), [0, 1, 2])
    }

    func testDeferredOutlinePrepDoesNotMutatePageCountAndPersistsViaSaver() throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("deferred-toc.pdf")
        try makeDocument(pageCount: 10).dataRepresentation()?.write(to: file)

        let liveDoc = try XCTUnwrap(PDFDocument(url: file))
        XCTAssertTrue(PDFOutlineEngine.shared.embedTOC(in: liveDoc, items: sampleItems, prepareForFileWrite: false))
        XCTAssertEqual(liveDoc.pageCount, 10)

        _ = try PDFDocumentSaver.write(liveDoc, to: file)
        let reopened = try XCTUnwrap(PDFDocument(url: file))
        assertMatchesSample(PDFOutlineEngine.shared.extractTOC(from: reopened).items)
    }

    func testSmartHeadingDetectionOn200PageDocumentFindsChaptersQuickly() throws {
        let pages: [PDFFixture.Page] = (1...200).map { i in
            if i % 50 == 1 {
                return PDFFixture.Page(text: [.init("Chapter \(i / 50 + 1): Physiology", at: CGPoint(x: 60, y: 340))])
            }
            return PDFFixture.Page(text: [.init("Body paragraph line on slide \(i).", at: CGPoint(x: 60, y: 260))])
        }
        let doc = PDFFixture.makeDocument(pages: pages)
        let detected = PDFOutlineEngine.shared.smartDetectTOC(in: doc)
        XCTAssertTrue(detected.contains(where: { $0.title.contains("Chapter 1") && $0.pageNumber == 1 }))

        let firstPage = try XCTUnwrap(doc.page(at: 0))
        XCTAssertEqual(PDFOutlineEngine.shared.detectHeading(on: firstPage, pageNumber: 1), "Chapter 1: Physiology")
    }

    func testExtractTOCReadsGoToActionOutlineDestinations() throws {
        let doc = try XCTUnwrap(PDFDocument(data: PDFFixture.goToOutlineDocumentData(headings: ["One", "Two", "Three"])))
        let result = PDFOutlineEngine.shared.extractTOC(from: doc)
        XCTAssertEqual(result.items.map(\.title), ["One", "Two", "Three"])
        XCTAssertEqual(result.items.map(\.pageNumber), [1, 2, 3])

        // Also cover programmatic PDFOutline nodes whose `destination` is nil and only `action` holds PDFActionGoTo.
        let progDoc = makeDocument(pageCount: 3)
        let root = PDFOutline()
        for (i, title) in ["Alpha", "Beta", "Gamma"].enumerated() {
            let child = PDFOutline()
            child.label = title
            if let page = progDoc.page(at: i) {
                child.action = PDFActionGoTo(destination: PDFDestination(page: page, at: .zero))
            }
            root.insertChild(child, at: i)
        }
        progDoc.outlineRoot = root
        let progItems = PDFOutlineEngine.shared.extractTOC(from: progDoc).items
        XCTAssertEqual(progItems.map(\.title), ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(progItems.map(\.pageNumber), [1, 2, 3])
    }

    func testOutlineWalkersDoNotTrapOnDetachedPageDestination() throws {
        let doc = makeDocument(pageCount: 2)
        let root = PDFOutline()
        let detachedChild = PDFOutline()
        detachedChild.label = "Orphan"
        detachedChild.destination = PDFDestination(page: PDFPage(), at: .zero)
        root.insertChild(detachedChild, at: 0)
        doc.outlineRoot = root

        let engineItems = PDFOutlineEngine.shared.extractTOC(from: doc).items
        XCTAssertEqual(engineItems.map(\.title), ["Orphan"])
        XCTAssertEqual(engineItems.map(\.pageNumber), [1])

        let markerItems = PDFTOCMarker.outlineItems(of: doc)
        XCTAssertEqual(markerItems.map(\.title), ["Orphan"])
        XCTAssertEqual(markerItems.map(\.pageNumber), [1])
    }
}
