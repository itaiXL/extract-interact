import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

/// What actually reaches the saved file when PDF text is edited: which font it references, which
/// colour operator, and what is left untouched.
@MainActor
final class PDFTextWriteBackTests: XCTestCase {

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("writeback_\(UUID().uuidString).pdf")
    }

    /// Decompressed content stream of a page in a saved file.
    private func contentStream(of url: URL, pageIndex: Int = 0) throws -> String {
        let document = try XCTUnwrap(CGPDFDocument(CGDataProvider(url: url as CFURL)!))
        let page = try XCTUnwrap(document.page(at: pageIndex + 1))
        let pageDict = try XCTUnwrap(page.dictionary)

        var contentsObject: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(pageDict, "Contents", &contentsObject),
              let contentsObject else {
            return ""
        }

        var collected = Data()
        var stream: CGPDFStreamRef?
        if CGPDFObjectGetValue(contentsObject, .stream, &stream), let stream {
            var format: CGPDFDataFormat = .raw
            if let data = CGPDFStreamCopyData(stream, &format) { collected.append(data as Data) }
        } else {
            var array: CGPDFArrayRef?
            if CGPDFObjectGetValue(contentsObject, .array, &array), let array {
                for index in 0..<CGPDFArrayGetCount(array) {
                    var element: CGPDFStreamRef?
                    if CGPDFArrayGetStream(array, index, &element), let element {
                        var format: CGPDFDataFormat = .raw
                        if let data = CGPDFStreamCopyData(element, &format) { collected.append(data as Data) }
                    }
                }
            }
        }
        return String(data: collected, encoding: .isoLatin1) ?? ""
    }

    /// The `/Font` resource names a saved page declares.
    private func pageFontNames(of url: URL, pageIndex: Int = 0) throws -> Set<String> {
        let document = try XCTUnwrap(CGPDFDocument(CGDataProvider(url: url as CFURL)!))
        let page = try XCTUnwrap(document.page(at: pageIndex + 1))
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(try XCTUnwrap(page.dictionary), "Resources", &resources),
              let resources else { return [] }
        var fonts: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts else { return [] }

        final class Box { var names: Set<String> = [] }
        let box = Box()
        CGPDFDictionaryApplyBlock(fonts, { key, _, info in
            let box = Unmanaged<Box>.fromOpaque(info!).takeUnretainedValue()
            box.names.insert(String(cString: key))
            return true
        }, Unmanaged.passUnretained(box).toOpaque())
        return box.names
    }

    /// Edits one line of a seeded document and saves it, returning the saved file's URL.
    private func editFirstLine(
        seed: [PDFFixture.TextRun],
        at probe: CGPoint,
        replacement: [PDFStyledTextRun],
        replacementText: String
    ) throws -> URL {
        let url = temporaryURL()
        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: seed)])
        XCTAssertTrue(seedDoc.write(to: url))

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let lineSel = try XCTUnwrap(page.selectionForLine(at: probe))
        let lineRect = lineSel.bounds(for: page)

        let original = NSAttributedString(
            string: lineSel.string ?? "",
            attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black]
        )
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: original,
            on: page,
            sampledBackgroundColor: .white
        ))
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: replacementText),
            runs: replacement,
            newRect: lineRect,
            isDeleted: false,
            undoManager: nil
        )
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)
        return url
    }

    // MARK: - M2-1 / M2-11: which font the saved file references

    /// M2-1: an edit re-uses the page's own `/Font` resource at the original size, so the saved
    /// file renders the document's typeface rather than a Standard-14 substitute.
    func testAnEditReferencesThePagesOwnFontResource() throws {
        let seedFonts = try pageFontNamesOfSeed(
            [.init("Testicular tumors are common neoplasms", at: CGPoint(x: 60, y: 310), fontSize: 15),
             .init("incidentally during routine examination.", at: CGPoint(x: 60, y: 265), fontSize: 15)]
        )
        XCTAssertFalse(seedFonts.isEmpty, "The seed must embed at least one font to re-use")

        let url = try editFirstLine(
            seed: [.init("Testicular tumors are common neoplasms", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("incidentally during routine examination.", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 110, y: 270),
            replacement: [PDFStyledTextRun(
                text: "found during routine exam", x: 60, baselineY: 265, fontSize: 15,
                isBold: false, isItalic: false, color: .black,
                resourceName: seedFonts.sorted().first,
                charSpace: 0, wordSpace: 0, horizScale: 1, textRise: 0,
                colorSpec: .rgb(0, 0, 0)
            )],
            replacementText: "found during routine exam"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let stream = try contentStream(of: url)
        let savedFonts = try pageFontNames(of: url)
        let referenced = referencedFontNames(in: stream)

        XCTAssertFalse(referenced.isEmpty, "The edit must emit text")
        // M2-12: every name the stream references must exist in this page's own resources.
        for name in referenced {
            XCTAssertTrue(
                savedFonts.contains(name),
                "\(name) is referenced at page level but not declared there"
            )
        }

        // The re-emitted text must carry the original point size, not a rounded or default one.
        XCTAssertTrue(
            stream.contains("15 Tf") || stream.contains("15.0 Tf") || stream.contains("15.00 Tf"),
            "The original 15pt size must be re-emitted; stream was:\n\(stream.prefix(1200))"
        )
    }

    private func pageFontNamesOfSeed(_ runs: [PDFFixture.TextRun]) throws -> Set<String> {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let seedDoc = PDFFixture.makeInteractiveDocument(pages: [.init(text: runs)])
        XCTAssertTrue(seedDoc.write(to: url))
        return try pageFontNames(of: url)
    }

    private func referencedFontNames(in stream: String) -> Set<String> {
        var names: Set<String> = []
        let ns = stream as NSString
        if let regex = try? NSRegularExpression(pattern: "/([A-Za-z0-9_.+-]+)\\s+[0-9.]+\\s+Tf") {
            for match in regex.matches(in: stream, range: NSRange(location: 0, length: ns.length)) {
                names.insert(ns.substring(with: match.range(at: 1)))
            }
        }
        return names
    }

    // MARK: - M2-3: untouched text objects

    /// M2-3: editing one line leaves every other text object in the page byte-identical. The other
    /// lines' own `BT ... ET` blocks are copied through, not re-emitted.
    func testEditingOneLineLeavesTheOtherLinesTextObjectsUntouched() throws {
        let seed: [PDFFixture.TextRun] = [
            .init("First line stays exactly as it was", at: CGPoint(x: 60, y: 310), fontSize: 15),
            .init("second line is the one being edited", at: CGPoint(x: 60, y: 265), fontSize: 15),
            .init("third line stays exactly as it was", at: CGPoint(x: 60, y: 220), fontSize: 15)
        ]

        // Capture the untouched document's text objects first.
        let before = try { () -> [String] in
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let doc = PDFFixture.makeInteractiveDocument(pages: [.init(text: seed)])
            XCTAssertTrue(doc.write(to: url))
            return textObjects(in: try contentStream(of: url))
        }()
        XCTAssertGreaterThanOrEqual(before.count, 3, "The seed must contain separate text objects")

        let url = try editFirstLine(
            seed: seed,
            at: CGPoint(x: 110, y: 270),
            replacement: [PDFStyledTextRun(
                text: "edited line", x: 60, baselineY: 265, fontSize: 15,
                isBold: false, isItalic: false, color: .black
            )],
            replacementText: "edited line"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let after = textObjects(in: try contentStream(of: url))

        // Identify objects by the baseline their own `Tm` sets rather than by readable text:
        // Quartz splits a string into kerned `TJ` fragments, so the words are not contiguous.
        let editedBaseline: CGFloat = 265
        let survivors = before.filter { object in
            guard let y = textMatrixOriginY(in: object) else { return false }
            return abs(y - editedBaseline) > 8
        }
        XCTAssertGreaterThanOrEqual(
            survivors.count, 2,
            "The seed must place the other two lines in their own text objects"
        )
        for survivor in survivors {
            XCTAssertTrue(
                after.contains(survivor),
                "An untouched line's text object must be byte-identical after the edit"
            )
        }

        // And the edited line's original object must be gone, not merely duplicated.
        let edited = before.filter { object in
            guard let y = textMatrixOriginY(in: object) else { return false }
            return abs(y - editedBaseline) <= 8
        }
        XCTAssertFalse(edited.isEmpty, "The edited line must have had its own text object")
        for original in edited {
            XCTAssertFalse(
                after.contains(original),
                "The edited line's original text object must not survive unchanged"
            )
        }
    }

    /// The y origin of the first `Tm` inside a text object.
    private func textMatrixOriginY(in object: String) -> CGFloat? {
        let ns = object as NSString
        let pattern = "(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+Tm"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: object, range: NSRange(location: 0, length: ns.length)),
              let value = Double(ns.substring(with: match.range(at: 6))) else {
            return nil
        }
        return CGFloat(value)
    }

    /// Splits a content stream into its `BT ... ET` text objects.
    private func textObjects(in stream: String) -> [String] {
        var objects: [String] = []
        var remainder = Substring(stream)
        while let start = remainder.range(of: "BT"), let end = remainder.range(of: "ET", range: start.upperBound..<remainder.endIndex) {
            objects.append(String(remainder[start.lowerBound..<end.upperBound]))
            remainder = remainder[end.upperBound...]
        }
        return objects
    }

    // MARK: - M2-7: the colour operator survives

    /// M2-7: a CMYK fill is re-emitted as `k`, not converted to `rg`. The two look identical on
    /// screen and print differently, so flattening them loses real information.
    func testACMYKFillIsReEmittedAsCMYKRatherThanRGB() throws {
        let url = try editFirstLine(
            seed: [.init("Line one", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("coloured line to edit", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 100, y: 270),
            replacement: [PDFStyledTextRun(
                text: "now cyan", x: 60, baselineY: 265, fontSize: 15,
                isBold: false, isItalic: false, color: .cyan,
                colorSpec: .cmyk(1, 0, 0, 0)
            )],
            replacementText: "now cyan"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let stream = try contentStream(of: url)
        XCTAssertTrue(
            stream.contains(" k\n") || stream.contains(" k "),
            "A CMYK fill must be written with the k operator; stream was:\n\(stream.prefix(1200))"
        )
    }

    /// A gray fill is written with `g`, again rather than being widened to `rg`.
    func testAGrayFillIsReEmittedAsGray() throws {
        let url = try editFirstLine(
            seed: [.init("Line one", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("gray line to edit", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 100, y: 270),
            replacement: [PDFStyledTextRun(
                text: "now gray", x: 60, baselineY: 265, fontSize: 15,
                isBold: false, isItalic: false, color: .darkGray,
                colorSpec: .gray(0.25)
            )],
            replacementText: "now gray"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let stream = try contentStream(of: url)
        XCTAssertTrue(
            stream.contains("0.2500 g"),
            "A gray fill must be written with the g operator; stream was:\n\(stream.prefix(1200))"
        )
    }

    // MARK: - M2-2: text state is carried through

    /// Character spacing, horizontal scale and rise are re-emitted, so a re-written run reproduces
    /// the original spacing instead of defaulting to normal.
    func testTextStateIsCarriedIntoTheSavedStream() throws {
        let url = try editFirstLine(
            seed: [.init("Line one", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("spaced line to edit", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 100, y: 270),
            replacement: [PDFStyledTextRun(
                text: "respaced", x: 60, baselineY: 265, fontSize: 15,
                isBold: false, isItalic: false, color: .black,
                charSpace: 0.4, wordSpace: 0, horizScale: 0.9, textRise: 1.5
            )],
            replacementText: "respaced"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let stream = try contentStream(of: url)
        XCTAssertTrue(stream.contains("Tc"), "Character spacing must be emitted")
        XCTAssertTrue(stream.contains("Tz"), "Horizontal scale must be emitted")
        XCTAssertTrue(stream.contains("Ts"), "Text rise must be emitted")
        // Tz is a percentage in the file even though the run stores a ratio.
        XCTAssertTrue(
            stream.contains("90 Tz") || stream.contains("90.0 Tz") || stream.contains("90.00 Tz"),
            "A 0.9 ratio must be written as 90 percent; stream was:\n\(stream.prefix(1200))"
        )
    }

    // MARK: - Substituted segment advance

    /// Where a segment is written in a substitute face, the advance used to place the *next*
    /// segment has to be a real measurement, not a guess. Two segments emitted back to back must
    /// land at the measured width apart.
    func testASubstitutedSegmentAdvancesByItsMeasuredWidth() throws {
        // Two runs placed by the caller at a known separation: the second must land where asked,
        // which is what proves the emitter positions each segment absolutely.
        let first = "Hello "
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 15))
        let measured = (first as NSString).size(withAttributes: [.font: font]).width

        let url = try editFirstLine(
            seed: [.init("Line one", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("two segment line", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 100, y: 270),
            replacement: [
                PDFStyledTextRun(
                    text: first, x: 60, baselineY: 265, fontSize: 15,
                    isBold: false, isItalic: false, color: .black
                ),
                PDFStyledTextRun(
                    text: "world", x: 60 + measured, baselineY: 265, fontSize: 15,
                    isBold: false, isItalic: false, color: .black
                )
            ],
            replacementText: first + "world"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let stream = try contentStream(of: url)
        let xs = emittedTextMatrixOriginsX(in: stream).sorted()
        XCTAssertGreaterThanOrEqual(xs.count, 2, "Both segments must be emitted")

        // The two emitted origins must differ by the measured width of the first segment.
        let separations = zip(xs, xs.dropFirst()).map { $1 - $0 }
        XCTAssertTrue(
            separations.contains { abs($0 - measured) < 1.0 },
            "A segment must be followed at its measured width (\(measured)); saw \(separations)"
        )
    }

    func testARunNeverStartsBeforeTheRunBeforeItHasFinished() throws {
        // The editor places each run from its own AppKit layout while the glyphs inside a run
        // advance by the PDF's widths. The two agree on a run's total width and nowhere in
        // between, so a run can be handed a start its neighbour's text has already passed. Here
        // the second run is asked for 30 pt inside the first: the words must not be drawn
        // through each other.
        let first = "Revised "
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 15))
        let measured = (first as NSString).size(withAttributes: [.font: font]).width
        let overlappingStart = 60 + measured - 30

        let url = try editFirstLine(
            seed: [.init("Line one", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("heading to edit", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 100, y: 270),
            replacement: [
                PDFStyledTextRun(
                    text: first, x: 60, baselineY: 265, fontSize: 15,
                    isBold: false, isItalic: false, color: .black
                ),
                PDFStyledTextRun(
                    text: "heading", x: overlappingStart, baselineY: 265, fontSize: 15,
                    isBold: false, isItalic: false, color: .black
                )
            ],
            replacementText: first + "heading"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let xs = emittedTextMatrixOriginsX(in: try contentStream(of: url)).sorted()
        XCTAssertGreaterThanOrEqual(xs.count, 2, "both runs must be written")

        let secondStart = try XCTUnwrap(xs.last)
        XCTAssertGreaterThanOrEqual(
            secondStart, 60 + measured - 1.0,
            "the second run must start where the first one ends, not inside it"
        )
    }

    func testADeliberateGapBetweenRunsIsLeftAlone() throws {
        // Clamping must only ever push a run forward. A run placed well past its neighbour — a
        // tab stop, a table column — keeps the position it was given.
        let first = "Label"
        let gapStart: CGFloat = 320

        let url = try editFirstLine(
            seed: [.init("Line one", at: CGPoint(x: 60, y: 310), fontSize: 15),
                   .init("label and value", at: CGPoint(x: 60, y: 265), fontSize: 15)],
            at: CGPoint(x: 100, y: 270),
            replacement: [
                PDFStyledTextRun(
                    text: first, x: 60, baselineY: 265, fontSize: 15,
                    isBold: false, isItalic: false, color: .black
                ),
                PDFStyledTextRun(
                    text: "Value", x: gapStart, baselineY: 265, fontSize: 15,
                    isBold: false, isItalic: false, color: .black
                )
            ],
            replacementText: first + "\tValue"
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let xs = emittedTextMatrixOriginsX(in: try contentStream(of: url))
        XCTAssertTrue(
            xs.contains { abs($0 - gapStart) < 1.0 },
            "the column's own position must survive; saw \(xs)"
        )
    }

    /// The x origin of every `Tm` in a stream.
    private func emittedTextMatrixOriginsX(in stream: String) -> [CGFloat] {
        var origins: [CGFloat] = []
        let ns = stream as NSString
        let pattern = "(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+(-?[0-9.]+)\\s+Tm"
        if let regex = try? NSRegularExpression(pattern: pattern) {
            for match in regex.matches(in: stream, range: NSRange(location: 0, length: ns.length)) {
                if let value = Double(ns.substring(with: match.range(at: 5))) {
                    origins.append(CGFloat(value))
                }
            }
        }
        return origins
    }

    // MARK: - Step 0 Regression Tests for Indirect Resources, CID Advances, Hybrid XRef & Type 3/WinAnsi

    func testIndirectFontAndColorSpaceSubdictsPreserveOriginalResource() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try PDFFixture.indirectFontAndColorSpaceData().write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let lineSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 90, y: 304)))
        let lineRect = lineSel.bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: NSAttributedString(string: "Hello World"),
            on: page,
            sampledBackgroundColor: .white
        ))
        let replacement = [PDFStyledTextRun(
            text: "Hello Again",
            x: 60, baselineY: 300, fontSize: 18,
            isBold: false, isItalic: false,
            color: NSColor(srgbRed: 0.8, green: 0.1, blue: 0.1, alpha: 1),
            resourceName: "F1",
            colorSpec: .spaced(colorSpaceName: "CS1", components: [0.8, 0.1, 0.1], patternName: nil)
        )]
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: "Hello Again"),
            runs: replacement,
            newRect: lineRect,
            isDeleted: false,
            undoManager: nil
        )
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let stream = try contentStream(of: url)
        let referenced = referencedFontNames(in: stream)
        XCTAssertEqual(referenced, ["F1"], "Indirect /Font N 0 R must re-use original /F1 rather than adding EI_* substitute")
        XCTAssertTrue(stream.contains("/CS1 cs"), "Indirect /ColorSpace N 0 R must preserve /CS1 cs")
    }

    func testCIDFontAdvanceUsesEncodedCIDWidthNotUnicodeScalar() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try PDFFixture.cidSubsetMismatchWidthsData().write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let lineSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 68, y: 304)))
        let lineRect = lineSel.bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: NSAttributedString(string: "AB"),
            on: page,
            sampledBackgroundColor: .white
        ))
        let replacement = [PDFStyledTextRun(
            text: "AXB",
            x: 60, baselineY: 300, fontSize: 20,
            isBold: false, isItalic: false, color: .black,
            resourceName: "F1"
        )]
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: "AXB"),
            runs: replacement,
            newRect: lineRect,
            isDeleted: false,
            undoManager: nil
        )
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let stream = try contentStream(of: url)
        let xs = emittedTextMatrixOriginsX(in: stream).sorted()
        XCTAssertGreaterThanOrEqual(xs.count, 3, "Segments A, X, B should emit separate Tm origins; stream:\n\(stream)")
        // CID 3 ('A') width is 450 em at 20pt = 9.0pt -> X must start at 60 + 9 = 69, NOT 60 + 20 = 80 (/DW 1000).
        XCTAssertTrue(
            xs.contains { abs($0 - 69.0) < 0.6 },
            "Segment after 'A' (CID 3, w=450) must advance by 9.0pt to x=69.0, not 20.0pt (/DW 1000); saw xs=\(xs)"
        )
    }

    func testHybridXRefStmAndNullDecodeParmsAllowIncrementalTextEdit() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try PDFFixture.hybridXRefAndNullDecodeParmsData().write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let lineSel = try XCTUnwrap(page.selectionForLine(at: CGPoint(x: 90, y: 304)))
        let lineRect = lineSel.bounds(for: page)

        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: NSAttributedString(string: "Hybrid XRef Text"),
            on: page,
            sampledBackgroundColor: .white
        ))
        let replacement = [PDFStyledTextRun(
            text: "Patched Hybrid Text",
            x: 60, baselineY: 300, fontSize: 18,
            isBold: false, isItalic: false, color: .black
        )]
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: "Patched Hybrid Text"),
            runs: replacement,
            newRect: lineRect,
            isDeleted: false,
            undoManager: nil
        )
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let rText = reopened.page(at: 0)?.string ?? ""
        XCTAssertTrue(rText.contains("Patched Hybrid Text"), "Hybrid /XRefStm + /DecodeParms [null] must edit cleanly; got '\(rText)'")

        let cache = PDFContentStreamEditor.documentCache(for: doc)
        var sibling = PDFContentStreamEditor.SiblingFontIndex()
        sibling.insert(
            PDFContentStreamEditor.SiblingFontIndex.Candidate(
                objectNumber: 99,
                sourceResourceName: "F9",
                coverage: PDFFontEncoder.coverage(
                    toUnicode: [65: "A"], codeByteLength: 1, widthCodes: [65], embedded: .absent
                )
            ),
            baseFont: "TestFont"
        )
        cache.setSiblingFontIndex(sibling)
        PDFContentStreamEditor.clearBaselines(for: doc)
        XCTAssertNil(cache.siblingFontIndex(), "clearBaselines must clear stale siblingFontIndex across full rewrites")
    }

    func testUnembeddedTrueTypeWidthsCoverWinAnsiC1SpecialsAndType3DifferencesKeepGlyphNames() throws {
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 12))
        let spec = try XCTUnwrap(PDFFontEncoder.unembeddedTrueTypeFont(for: font))
        XCTAssertGreaterThan(spec.widths[0x80 - 32], 0, "WinAnsi 0x80 (€) must have non-zero width")
        XCTAssertGreaterThan(spec.widths[0x93 - 32], 0, "WinAnsi 0x93 (“) must have non-zero width")
        XCTAssertGreaterThan(spec.widths[0x95 - 32], 0, "WinAnsi 0x95 (•) must have non-zero width")
        XCTAssertGreaterThan(spec.widths[0x97 - 32], 0, "WinAnsi 0x97 (—) must have non-zero width")

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try PDFFixture.type3DifferencesData().write(to: url)

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let lineRect = CGRect(x: 55, y: 295, width: 20, height: 20)
        let item = try XCTUnwrap(store.beginTextEdit(
            forOriginalRect: lineRect,
            attributedText: NSAttributedString(string: "•"),
            on: page,
            sampledBackgroundColor: .white
        ))
        let replacement = [PDFStyledTextRun(
            text: "••",
            x: 60, baselineY: 300, fontSize: 18,
            isBold: false, isItalic: false, color: .black,
            resourceName: "F3"
        )]
        store.commitTextEdit(
            id: item.id,
            onPage: 0,
            attributedText: NSAttributedString(string: "••"),
            runs: replacement,
            newRect: lineRect,
            isDeleted: false,
            undoManager: nil
        )
        try PDFDocumentSaver.write(doc, to: url, hasPendingNonFigureEdits: false)

        let stream = try contentStream(of: url)
        XCTAssertEqual(referencedFontNames(in: stream), ["F3"], "Type 3 /Differences [128 /bullet] + /CharProcs /bullet must stay on /F3")
    }
}
