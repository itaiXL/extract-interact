import PDFKit
import XCTest
@testable import ExtractInteract

/// Search across the PDF's own text layer and the hotspot (OCR / figure text) layer.
@MainActor
final class PDFSearchEngineTests: XCTestCase {

    // MARK: - String helpers

    func testNormalizeFoldsCaseDiacriticsAndOuterWhitespace() {
        XCTAssertEqual(PDFSearchEngine.normalize("  Café \n"), "cafe")
    }

    func testLevenshteinDistance() {
        XCTAssertEqual(PDFSearchEngine.levenshteinDistance("kitten", "sitting"), 3)
        XCTAssertEqual(PDFSearchEngine.levenshteinDistance("", "abc"), 3)
        XCTAssertEqual(PDFSearchEngine.levenshteinDistance("ABC", "abc"), 0)
    }

    func testFuzzyMatchAcceptsStemsAndSmallTypos() {
        XCTAssertTrue(PDFSearchEngine.isFuzzyMatch(candidate: "vomiting", query: "vomit"))
        XCTAssertTrue(PDFSearchEngine.isFuzzyMatch(candidate: "hepatitis", query: "hepatits"))
        XCTAssertTrue(PDFSearchEngine.isFuzzyMatch(candidate: "Asthma", query: "ast"))
    }

    func testFuzzyMatchRejectsShortQueriesInsideOtherWordsAndUnrelatedWords() {
        XCTAssertFalse(PDFSearchEngine.isFuzzyMatch(candidate: "fast", query: "ast"))
        XCTAssertFalse(PDFSearchEngine.isFuzzyMatch(candidate: "kidney", query: "liver"))
        XCTAssertFalse(PDFSearchEngine.isFuzzyMatch(candidate: "", query: "liver"))
    }

    // MARK: - Document search

    private func makeThreePageDocument() -> PDFDocument {
        PDFFixture.makeDocument(pages: [
            .init(text: [.init("Cardiac output and stroke volume", at: CGPoint(x: 60, y: 300))]),
            .init(text: [.init("Renal clearance of creatinine", at: CGPoint(x: 60, y: 300))]),
            .init(text: [.init("Signs of cardiac tamponade", at: CGPoint(x: 60, y: 300))]),
        ])
    }

    func testExactSearchFindsTextOnTheRightPagesInOrder() async {
        let document = makeThreePageDocument()

        let matches = await PDFSearchEngine.shared.search(
            query: "cardiac", document: document, pageHotspots: [:], isFuzzy: false
        )

        XCTAssertEqual(matches.map(\.pageIndex), [0, 2])
        XCTAssertTrue(matches.allSatisfy { $0.layer == .digitalText && $0.selection != nil && $0.isExact })
    }

    func testQueriesShorterThanTwoCharactersReturnNothing() async {
        let matches = await PDFSearchEngine.shared.search(
            query: " c ", document: makeThreePageDocument(), pageHotspots: [:], isFuzzy: false
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testExactSearchAlsoMatchesFigureTextHeldInHotspots() async {
        let figureText = Hotspot(
            pageIndex: 1, x: 0.1, y: 0.6, width: 0.3, height: 0.1,
            kind: .text, text: "Mitochondria (labelled in the figure)"
        )

        let matches = await PDFSearchEngine.shared.search(
            query: "mitochondria", document: makeThreePageDocument(),
            pageHotspots: [1: [figureText]], isFuzzy: false
        )

        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.layer, .figureOCR)
        XCTAssertEqual(matches.first?.pageIndex, 1)
        XCTAssertEqual(matches.first?.hotspotId, figureText.id)
    }

    func testATextHotspotCoveringARealTextMatchIsNotReportedTwice() async throws {
        let document = makeThreePageDocument()
        let page = try XCTUnwrap(document.page(at: 0))
        let blocks = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
        XCTAssertFalse(blocks.isEmpty, "fixture page should yield a text block")

        let matches = await PDFSearchEngine.shared.search(
            query: "cardiac", document: document, pageHotspots: [0: blocks], isFuzzy: false
        )

        XCTAssertEqual(matches.filter { $0.pageIndex == 0 }.count, 1)
        XCTAssertEqual(matches.first { $0.pageIndex == 0 }?.layer, .digitalText)
    }

    func testFuzzySearchToleratesATypo() async {
        let matches = await PDFSearchEngine.shared.search(
            query: "tamponad", document: makeThreePageDocument(), pageHotspots: [:], isFuzzy: true
        )
        XCTAssertTrue(matches.contains { $0.pageIndex == 2 })
    }

    func testSearchFindsMidWordNewlineSplitWordsAndRoundTripsDetachedSelections() async throws {
        // Put fragments on the same visual line in separate out-of-order BT blocks so PDFKit inserts mid-word `\n`
        // between "speculu" and "m" and between "reprodu" and "ctive", breaking native `document.findString`.
        let stream = """
        BT /F1 12 Tf 1 0 0 1 60 320 Tm (General and reprodu) Tj ET
        BT /F1 12 Tf 1 0 0 1 60 280 Tm (speculu) Tj ET
        BT /F2 12 Tf 1 0 0 1 170.0 320 Tm (ctive history) Tj ET
        BT /F2 12 Tf 1 0 0 1 101.4 280 Tm (m introduced dorsally) Tj ET
        """
        let objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 6 0 R >>".utf8),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8)
        ]
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets = [0]
        for (idx, body) in objects.enumerated() {
            offsets.append(pdf.count)
            pdf.append(Data("\(idx + 1) 0 obj\n".utf8))
            pdf.append(body)
            pdf.append(Data("\nendobj\n".utf8))
        }
        let xref = pdf.count
        pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
        for off in offsets.dropFirst() {
            pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))

        let doc = try XCTUnwrap(PDFDocument(data: pdf))
        // Confirm native PDFKit misses the split word in this fixture
        XCTAssertTrue(doc.findString("reproductive", withOptions: .caseInsensitive).isEmpty)
        XCTAssertTrue(doc.findString("speculum", withOptions: .caseInsensitive).isEmpty)

        // Exact search via PDFSearchEngine must heal the visual lines and find both split words
        let reproMatches = await PDFSearchEngine.shared.search(query: "reproductive", document: doc, pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(reproMatches.count, 1)
        XCTAssertNotNil(reproMatches.first?.selection)
        XCTAssertEqual(reproMatches.first?.pageIndex, 0)

        let specMatches = await PDFSearchEngine.shared.search(query: "speculum", document: doc, pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(specMatches.count, 1)
        XCTAssertNotNil(specMatches.first?.selection)

        // Fuzzy search must also find split words (even with a 1-letter typo)
        let fuzzyMatches = await PDFSearchEngine.shared.search(query: "speculim", document: doc, pageHotspots: [:], isFuzzy: true)
        XCTAssertFalse(fuzzyMatches.isEmpty, "Fuzzy search should find typo query matching mid-word split 'speculum'")

        // Round-trip detached -> attached selections across document copies (background search thread handoff)
        let detached = PDFSearchEngine.detachingSelections(specMatches)
        XCTAssertNil(detached.first?.selection)
        let copyDoc = try XCTUnwrap(PDFDocument(data: pdf))
        let reattached = PDFSearchEngine.attachingSelections(detached, in: copyDoc)
        let reattachedSel = try XCTUnwrap(reattached.first?.selection)
        let reattachedPage = try XCTUnwrap(copyDoc.page(at: 0))
        XCTAssertGreaterThan(reattachedSel.bounds(for: reattachedPage).width, 20.0)
    }
    // MARK: - Search must agree with the page as it now reads

    /// A word an edit removed must not still be findable.
    ///
    /// Search reads two layers: PDFKit's own text, and the lines the content-stream reader
    /// recovers. An edit replaces a line by hiding the original glyphs and drawing new ones, so
    /// the old run can still be sitting in the stream for the second reader to find — reported as
    /// a match, with the wording from before the edit, at a page the reader is then taken to.
    func testAWordAnEditRemovedIsNoLongerFound() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-after-edit-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let seeded = PDFFixture.makeInteractiveDocument(pages: [
            .init(text: [.init("Naturally occuring sphinx cat", at: CGPoint(x: 60, y: 300), fontSize: 15)]),
            .init(text: [.init("Second page", at: CGPoint(x: 60, y: 300), fontSize: 15)]),
        ])
        XCTAssertTrue(seeded.write(to: url))

        let document = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(document, sourceURL: url)
        let page = try XCTUnwrap(document.page(at: 0))
        let line = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 100, y: 303)))
        let lineRect = line.bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: NSAttributedString(string: line.string ?? ""),
            on: page,
            sampledBackgroundColor: .white
        ))
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: "Naturally occuring tabby cat"),
            runs: [PDFStyledTextRun(
                text: "Naturally occuring tabby cat",
                x: lineRect.minX, baselineY: lineRect.minY + 3, fontSize: 15,
                isBold: false, isItalic: false, color: .black
            )],
            newRect: lineRect,
            isDeleted: false,
            undoManager: nil
        )

        let matches = await PDFSearchEngine.shared.search(
            query: "sphinx", document: document, pageHotspots: [:], isFuzzy: false
        )
        XCTAssertTrue(
            matches.isEmpty,
            "the word was replaced, so nothing should point at it; got \(matches.map { "page \($0.pageIndex): \($0.snippet)" })"
        )

        // And the words the edit added are findable straight away, without saving first.
        let current = await PDFSearchEngine.shared.search(
            query: "tabby", document: document, pageHotspots: [:], isFuzzy: false
        )
        XCTAssertEqual(
            current.map(\.pageIndex), [0],
            "the words the line now carries must be found on its own page"
        )
    }

    // MARK: - Indexed large-PDF search, disk cache, and centered snippets

    func testSearchIndexExactFuzzyCompoundWordsDistinctSnippetsAndDiskCacheRoundTrip() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        let cacheFolder = folder.appendingPathComponent("TextIndexCache", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let pdfURL = folder.appendingPathComponent("indexed.pdf")
        let data = PDFFixture.makeData(pages: [
            PDFFixture.Page(text: [
                .init("First morning lecture covers cardiac auscultation.", at: CGPoint(x: 60, y: 360)),
                .init("Second morning session reviews abdominal palpation.", at: CGPoint(x: 60, y: 180))
            ]),
            PDFFixture.Page(text: [
                .init("Young animals show diarrhea and \"potbelly\" appearance.", at: CGPoint(x: 60, y: 300))
            ]),
            PDFFixture.Page(text: [
                .init("Cushing syndrome causes a classic pot-belly contour.", at: CGPoint(x: 60, y: 300))
            ])
        ])
        try data.write(to: pdfURL)

        let built = await PDFSearchIndex.build(url: pdfURL, password: nil, cacheFolder: cacheFolder)
        let index = try XCTUnwrap(built)
        XCTAssertEqual(index.pageCount, 3)

        // Wait briefly for detached LZFSE cache write and verify cache reload works cleanly.
        try await Task.sleep(nanoseconds: 150_000_000)
        let cached = PDFSearchIndex.loadFromCache(url: pdfURL, cacheFolder: cacheFolder)
        XCTAssertNotNil(cached)
        XCTAssertEqual(cached?.rawTexts, index.rawTexts)

        // Use PDFBackgroundDocument with custom search cache folder.
        let background = PDFBackgroundDocument(url: pdfURL, searchCacheFolder: cacheFolder)
        let morningMatches = await background.search(query: "morning", pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(morningMatches.count, 2)
        XCTAssertNotEqual(
            morningMatches[0].snippet,
            morningMatches[1].snippet,
            "multiple occurrences on the same page must yield distinct centered snippets"
        )

        // Fuzzy search for "pot belly" must match both "potbelly" (page 1) and "pot-belly" (page 2).
        let potBellyMatches = await background.search(query: "pot belly", pageHotspots: [:], isFuzzy: true)
        let matchedPages = Set(potBellyMatches.map(\.pageIndex))
        XCTAssertTrue(matchedPages.contains(1), "Fuzzy search must find compound 'potbelly'")
        XCTAssertTrue(matchedPages.contains(2), "Fuzzy search must find hyphenated 'pot-belly'")
    }

    func testIndexedSearchPerformanceOnLargeDocument() async throws {
        let pageCount = 1500
        var pages = [String]()
        pages.reserveCapacity(pageCount)
        for i in 0..<pageCount {
            if i == 312 || i == 1153 {
                pages.append("Slide \(i + 1) Roundworms in small intestine causing potbelly and diarrhea")
            } else if i % 47 == 0 {
                pages.append("Slide \(i + 1) Good morning everyone let us review gastrointestinal findings")
            } else {
                pages.append("Slide \(i + 1) Clinical diagnostic approach to thoracic radiography and cardiology")
            }
        }
        let index = PDFSearchIndex(rawTexts: pages)
        let noopCallbacks = PDFSearchEngine.IndexedPageCallbacks(
            normalizedRects: { _, _ in [] },
            healedExact: { _, _, _, _ in [] },
            healedFuzzy: { _, _, _, _, _, _ in [] }
        )

        let exactStart = CFAbsoluteTimeGetCurrent()
        let exactMatches = await PDFSearchEngine.shared.searchIndexed(
            query: "morning",
            index: index,
            callbacks: noopCallbacks,
            pageHotspots: [:],
            isFuzzy: false
        )
        let exactElapsed = CFAbsoluteTimeGetCurrent() - exactStart
        XCTAssertEqual(exactMatches.count, (0..<pageCount).filter { $0 % 47 == 0 }.count)
        XCTAssertLessThan(exactElapsed, 0.25, "Indexed exact search across \(pageCount) pages must be near-instant")

        let fuzzyStart = CFAbsoluteTimeGetCurrent()
        let fuzzyMatches = await PDFSearchEngine.shared.searchIndexed(
            query: "pot belly",
            index: index,
            callbacks: noopCallbacks,
            pageHotspots: [:],
            isFuzzy: true
        )
        let fuzzyElapsed = CFAbsoluteTimeGetCurrent() - fuzzyStart
        XCTAssertEqual(Set(fuzzyMatches.map(\.pageIndex)), [312, 1153])
        XCTAssertLessThan(fuzzyElapsed, 0.25, "Indexed fuzzy search across \(pageCount) pages must be near-instant")
    }

    func testFuzzyMultiTokenIndexedSearchFindsMatchWhenFirstTokenIsMissing() async throws {
        let index = PDFSearchIndex(rawTexts: [
            "Normal control slide with unrelated topic.",
            "Evaluation of cardiac valve stenosis in canine patients."
        ])
        let noopCallbacks = PDFSearchEngine.IndexedPageCallbacks(
            normalizedRects: { _, _ in [] },
            healedExact: { _, _, _, _ in [] },
            healedFuzzy: { _, _, _, _, _, _ in [] }
        )

        let matches = await PDFSearchEngine.shared.searchIndexed(
            query: "nonexistent cardiac valve",
            index: index,
            callbacks: noopCallbacks,
            pageHotspots: [:],
            isFuzzy: true
        )
        XCTAssertEqual(matches.map(\.pageIndex), [1], "3-token fuzzy query must match when 2 of 3 tokens match even if token 0 is absent")
    }
}
