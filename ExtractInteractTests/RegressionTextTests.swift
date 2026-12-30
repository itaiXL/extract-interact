import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

/// Slide-like content streams crafted in memory to control the exact text state and pen positions.
@MainActor
final class RegressionTextTests: XCTestCase {
    private typealias Editor = PDFContentStreamEditor

    private func slide(_ content: String) -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> /Contents 4 0 R >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>"
        ]
        var data = Data("%PDF-1.4\n".utf8)
        var xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for (index, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", data.count)
            data.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        let offset = data.count
        data.append(Data("\(xref)trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(offset)\n%%EOF\n".utf8))
        return data
    }

    private func inspect(_ data: Data) throws -> Editor.InspectedTextLineResult {
        try XCTUnwrap(Editor.inspectTextLineRuns(
            onPage: 0, intersectingRect: CGRect(x: 0, y: 0, width: 720, height: 405),
            inBaseData: data, cacheHandle: nil
        ))
    }

    private func liveLine(_ content: String) throws -> NSAttributedString {
        let line = try inspect(slide(content))
        let result = NSMutableAttributedString()
        for run in line.runs {
            let font = try XCTUnwrap(NSFont(name: run.isBold ? "Helvetica-Bold" : "Helvetica", size: run.fontSize))
            result.append(PDFOverlayView.kernedAttributedString(
                text: run.text, attributes: [.font: font], font: font, run: run, scale: 1
            ))
        }
        return result
    }

    private func x(_ line: NSAttributedString, _ index: Int) -> CGFloat {
        // CTLineGetOffsetForStringIndex reports a caret, halfway through extra tracking.
        // Compare actual visible glyph positions for the ASCII probes in these tests.
        let ct = CTLineCreateWithAttributedString(line)
        if index == line.length {
            return CGFloat(CTLineGetTypographicBounds(ct, nil, nil, nil))
        }
        let runs = CTLineGetGlyphRuns(ct) as! [CTRun]
        for run in runs {
            let span = CTRunGetStringRange(run)
            if index >= span.location && index < span.location + span.length {
                var point = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: index - span.location, length: 1), &point)
                return point.x
            }
        }
        return -.infinity
    }

    func testPositionedWordGapDoesNotStretchLettersOrShiftNextWord() throws {
        let reference = try liveLine("BT /F1 22 Tf 36 300 Td (Study) Tj ET")
        let words = try liveLine("BT /F1 22 Tf 36 300 Td [(Study) -1050 (design)] TJ ET")
        XCTAssertEqual(words.string, "Study design")
        print("REGRESSION TJ glyphs y=\(x(words, 4)) / \(x(reference, 4)), d=\(x(words, 6)) / \(x(reference, 5) + 1.05 * 22)")
        XCTAssertEqual(x(words, 4), x(reference, 4), accuracy: 0.5)
        XCTAssertEqual(x(words, 6), x(reference, 5) + 1.05 * 22, accuracy: 0.5)
    }

    func testInterStyleWordGapHasItsOwnWidth() throws {
        let reference = try liveLine("BT /F1 22 Tf 36 300 Td (Study) Tj ET")
        let words = try liveLine("BT /F1 22 Tf 36 300 Td (Study) Tj [-680] TJ /F2 22 Tf 1 0 0 rg (design) Tj ET")
        XCTAssertEqual(words.string, "Study design")
        XCTAssertEqual(x(words, 4), x(reference, 4), accuracy: 0.5)
        XCTAssertEqual(x(words, 6), x(reference, 5) + 0.68 * 22, accuracy: 0.5)
    }

    func testNarrowHorizontalScaleStillRecognizesAWordBreak() throws {
        let result = try inspect(slide("BT /F1 22 Tf 60 Tz 36 300 Td [(Study) -280 (design)] TJ ET"))
        XCTAssertEqual(result.runs.map(\.text).joined(), "Study design")
        let tight = try inspect(slide("BT /F1 22 Tf 60 Tz 36 300 Td [(Stu) -35 (dy)] TJ ET"))
        XCTAssertEqual(tight.runs.map(\.text).joined(), "Study")
    }

    func testExplicitWordSpaceIsAppliedAtSpacesOnly() throws {
        let plain = try liveLine("BT /F1 22 Tf 36 300 Td (Study design) Tj ET")
        let spaced = try liveLine("BT /F1 22 Tf 36 300 Td 9 Tw (Study design) Tj ET")
        XCTAssertEqual(x(spaced, 4), x(plain, 4), accuracy: 0.5)
        XCTAssertEqual(x(spaced, 6), x(plain, 6) + 9, accuracy: 0.5)
    }

    func testAnisotropicTransformCarriesCorrectScaleAndSpacingIntoWriteBack() throws {
        let result = try inspect(slide(
            "q .8 0 0 .5 0 0 cm BT /F1 1 Tf 75 Tz .05 Tc .25 Tw 20 0 0 20 50 500 Tm (aa bb) Tj ET Q"
        ))
        let run = try XCTUnwrap(result.runs.first)
        XCTAssertEqual(run.fontSize, 10, accuracy: 0.001)
        XCTAssertEqual(run.horizScale, 1.2, accuracy: 0.001)
        XCTAssertEqual(run.charSpace, 0.5, accuracy: 0.001)
        XCTAssertEqual(run.wordSpace, 2.5, accuracy: 0.001)
    }

    func testTwoByteSubsetDoesNotInheritInactiveWordSpacing() throws {
        let data = PDFFixture.cidSubsetMismatchWidthsData()
        var parser = Editor.PDFIncrementalFile(data: data, cacheHandle: nil)
        XCTAssertTrue(parser.parseLatestXRef())
        let fonts = Editor.loadFontMetrics(
            resourcesData: Data("<< /Font << /F1 5 0 R >> >>".utf8), parser: &parser
        )
        let content = Data("BT /F1 20 Tf 9 Tw 60 300 Td <00030004> Tj ET".utf8)
        let scan = Editor.scanTextFragments(
            contentData: content, tokens: Editor.tokenizeContentStream(content),
            formInfos: [:], fonts: fonts, parser: &parser, targetRect: nil
        )
        let first = try XCTUnwrap(scan.visible.first)
        XCTAssertEqual(first.text, "AB")
        XCTAssertEqual(first.endBaselinePt.x - first.startBaselinePt.x, 19, accuracy: 0.01)
        XCTAssertEqual(first.wordSpace, 0, "Tw is ineffective for the two-byte codes in this font")
    }

    func testCompensationNeverSplitsASurrogatePairOrCombiningSequence() throws {
        let run = try XCTUnwrap(inspect(slide("BT /F1 18 Tf 36 300 Td (WW) Tj ET")).runs.first)
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 18))
        for text in ["x🙂", "xe\u{0301}"] {
            let result = PDFOverlayView.kernedAttributedString(
                text: text, attributes: [.font: font], font: font, run: run, scale: 1
            )
            let cluster = (text as NSString).rangeOfComposedCharacterSequence(at: 1)
            var range = NSRange()
            _ = result.attributes(at: 1, effectiveRange: &range)
            XCTAssertTrue(NSLocationInRange(NSMaxRange(cluster) - 1, range), "A write-back run splits \(text)")
        }
    }

    private func verdict(_ content: String, runs: [PDFStyledTextRun] = []) throws -> Editor.TextEditVerdict {
        var plan = Editor.PageEditPlan()
        plan.textEdits = [.init(origRect: CGRect(x: 32, y: 294, width: 217, height: 27), replacementRuns: runs)]
        return try XCTUnwrap(Editor.evaluateTextEdits(
            onPage: 0, plan: plan, againstBaseData: slide(content), cacheHandle: nil
        ))
    }

    func testLayeredTitleIsPreservedAndOrdinaryBoldRemainsEditable() throws {
        let title = "BT /F2 22 Tf 36 300 Td (Study design) Tj ET"
        let shadow = "q .4 g BT /F2 22 Tf 37.5 298.5 Td (Study design) Tj ET Q\n"
        let protected = try verdict(shadow + title)
        XCTAssertFalse(protected.isSafe, "The editor would concatenate two offset layers of one title")
        XCTAssertTrue(try verdict(title).isSafe)
        XCTAssertTrue(try verdict("BT /F2 22 Tf 36 300 Td [(Study ) (Study ) (Study)] TJ ET").isSafe)
    }

    func testAnExtraRowCannotOverwriteAnUntouchedNeighbor() throws {
        let content = "BT /F1 20 Tf 36 300 Td (Heading) Tj 0 -24 Td (Neighbor) Tj ET"
        func run(_ text: String, _ x: CGFloat, _ y: CGFloat) -> PDFStyledTextRun {
            PDFStyledTextRun(text: text, x: x, baselineY: y, fontSize: 20,
                             isBold: false, isItalic: false, color: .black, resourceName: "F1")
        }
        let first = run("Edited heading", 36, 300)
        XCTAssertFalse(try verdict(content, runs: [first, run("New row", 36, 276)]).isSafe)
        XCTAssertTrue(try verdict(content, runs: [first, run("Separate column", 340, 276)]).isSafe)
    }

    private func reopen(_ store: PDFImageLayerStore) throws -> PDFDocument {
        let plan = store.editPlan(forPage: 0, forDiskSave: true)
        XCTAssertFalse(plan.textEdits.isEmpty, "\(store.lastTextEditRefusal ?? "No commit")")
        let original = try XCTUnwrap(store.ensureBaseData())
        var parser = Editor.PDFIncrementalFile(data: original, cacheHandle: nil)
        XCTAssertTrue(parser.parseLatestXRef())
        let tail = try XCTUnwrap(Editor.buildIncrementalTail(
            editsByPage: [0: plan], parser: &parser, cacheHandle: nil, compressStreams: true
        ))
        return try XCTUnwrap(PDFDocument(data: original + tail))
    }

    private func canvas(_ doc: PDFDocument) -> (CustomPDFView, PDFOverlayView) {
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        view.displayMode = .singlePage
        view.autoScales = false
        view.document = doc
        view.scaleFactor = 1
        let overlay = PDFOverlayView(frame: view.bounds)
        overlay.pdfView = view
        view.overlayView = overlay
        view.addSubview(overlay)
        view.layoutSubtreeIfNeeded()
        return (view, overlay)
    }

    func testAppendingRetainsPositionedWordInTextKitAndAfterReopen() throws {
        let doc = try XCTUnwrap(PDFDocument(data: slide("BT /F1 22 Tf 36 300 Td [(Study) -1050 (design)] TJ ET")))
        let store = PDFImageLayerStore.configureDocument(doc)
        let page = try XCTUnwrap(doc.page(at: 0))
        let (view, overlay) = canvas(doc)
        defer { withExtendedLifetime(view) {} }
        let rect = CGRect(x: 34, y: 293, width: 190, height: 30)
        let selection = try XCTUnwrap(page.selection(for: rect))
        func relativeX(on page: PDFPage) throws -> CGFloat {
            let text = try XCTUnwrap(page.string) as NSString
            let idx = text.range(of: "design").location
            guard idx != NSNotFound else {
                XCTFail("No design in \(text)")
                return -.infinity
            }
            return page.characterBounds(at: idx).minX - page.characterBounds(at: 0).minX
        }
        let source = try relativeX(on: page)
        overlay.beginInPlaceEditingOfPDFText(
            rect: rect, text: selection.string ?? "", on: page, selection: selection
        )
        let tv = try XCTUnwrap(overlay.inlineTextView)
        XCTAssertEqual(tv.string, "Study design")
        tv.insertText(" revised", replacementRange: NSRange(location: (tv.string as NSString).length, length: 0))
        let lm = try XCTUnwrap(tv.layoutManager)
        let tc = try XCTUnwrap(tv.textContainer)
        lm.ensureLayout(for: tc)
        let index = (tv.string as NSString).range(of: "design").location
        guard index != NSNotFound else { return XCTFail("Missing positioned word") }
        let glyph = lm.glyphIndexForCharacter(at: index)
        let live = (lm.location(forGlyphAt: glyph).x - lm.location(forGlyphAt: 0).x) / view.scaleFactor
        overlay.endInlineEditing(commit: true)
        let output = try reopen(store)
        let saved = try XCTUnwrap(output.page(at: 0))
        let savedX = try relativeX(on: saved)
        print("REGRESSION TJ relative offsets original=\(source) live=\(live) reopened=\(savedX)")
        XCTAssertTrue(saved.string?.contains("revised") == true)
        XCTAssertEqual(live, source, accuracy: 1.5)
        XCTAssertEqual(savedX, source, accuracy: 1.5)
        XCTAssertEqual(savedX, live, accuracy: 1.5)
    }

    func testKeysAddedToASubsetKeepDistinctGlyphPositionsAndResourceIdentity() throws {
        let doc = PDFFixture.makeInteractiveDocument(pages: [.init(
            text: [.init("Study design", at: CGPoint(x: 36, y: 300), fontSize: 22)]
        )])
        let store = PDFImageLayerStore.configureDocument(doc)
        let page = try XCTUnwrap(doc.page(at: 0))
        let (view, overlay) = canvas(doc)
        defer { withExtendedLifetime(view) {} }
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 70, y: 305)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page), text: selection.string ?? "", on: page, selection: selection
        )
        let tv = try XCTUnwrap(overlay.inlineTextView)
        let storage = try XCTUnwrap(tv.textStorage)
        let start = storage.length
        let identity = try XCTUnwrap(storage.pdfFontIdentity(at: start - 1))
        for letter in " sample" {
            tv.setSelectedRange(NSRange(location: storage.length, length: 0))
            tv.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        let lm = try XCTUnwrap(tv.layoutManager)
        lm.ensureLayout(for: try XCTUnwrap(tv.textContainer))
        var advances: [CGFloat] = []
        for index in start..<(storage.length - 1) {
            let current = lm.location(forGlyphAt: lm.glyphIndexForCharacter(at: index))
            let next = lm.location(forGlyphAt: lm.glyphIndexForCharacter(at: index + 1))
            advances.append((next.x - current.x) / view.scaleFactor)
        }
        print("REGRESSION typed ' sample' advances=\(advances)")
        XCTAssertTrue(advances.allSatisfy { $0 > 1 })
        XCTAssertEqual(storage.pdfFontIdentity(at: storage.length - 1), identity)
        XCTAssertEqual(tv.string, "Study design sample")
        overlay.endInlineEditing(commit: true)
        let output = try reopen(store)
        XCTAssertEqual(output.page(at: 0)?.string?.filter { !$0.isWhitespace }, "Studydesignsample")
    }

    func testAppendingToSlideBulletWrapsBeforePhotoAndSurvivesIncrementalReopen() throws {
        let photo = CGRect(x: 265, y: 125, width: 225, height: 210)
        let doc = PDFFixture.makeInteractiveDocument(pages: [.init(
            text: [.init("Study design", at: CGPoint(x: 36, y: 300), fontSize: 22)],
            images: [.init(image: PDFFixture.photoLikeImage(), rect: photo)]
        )])
        let store = PDFImageLayerStore.configureDocument(doc)
        let page = try XCTUnwrap(doc.page(at: 0))
        let (view, overlay) = canvas(doc)
        defer { withExtendedLifetime(view) {} }
        let selection = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 70, y: 305)))
        overlay.beginInPlaceEditingOfPDFText(
            rect: selection.bounds(for: page), text: selection.string ?? "", on: page, selection: selection
        )
        let tv = try XCTUnwrap(overlay.inlineTextView)
        let extra = " with sample size and careful control groups"
        tv.insertText(extra, replacementRange: NSRange(location: (tv.string as NSString).length, length: 0))
        let live = overlay.extractStyledTextRunsAndUnscaledAttr(from: tv, on: page)
        print("REGRESSION wrap live scale=\(view.scaleFactor) bounds=\(live.pageBounds) lines=\(live.lineResults.count)")
        XCTAssertGreaterThan(live.lineResults.count, 1)
        XCTAssertLessThanOrEqual(live.pageBounds.maxX, photo.minX)
        let intended = tv.string.filter { !$0.isWhitespace }
        overlay.endInlineEditing(commit: true)
        let reopened = try reopen(store)
        let saved = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertEqual(saved.string?.filter { !$0.isWhitespace }, intended)
        var rightmost: CGFloat = 0
        for index in 0..<saved.numberOfCharacters {
            let rect = saved.characterBounds(at: index)
            guard !rect.isNull, rect.width > 0 else { continue }
            rightmost = max(rightmost, rect.maxX)
        }
        print("REGRESSION wrap reopened right=\(rightmost) photo left=\(photo.minX), text=\(saved.string ?? "")")
        XCTAssertLessThanOrEqual(rightmost, photo.minX + 0.5, "Reopened text extends into photo")
    }
}
