import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionGlyphTests: XCTestCase {
    private typealias Editor = PDFContentStreamEditor
    private let title = "Lateral"

    /// Two real nonempty glyphs. The synthetic font's first contour is shorter so that
    /// comparing glyph identities also has a measurable effect on the rendered outline.
    private func program(conflict: Bool) throws -> Data {
        let chars = Array("3Lateral".unicodeScalars)
        var font = RealWorldFixtureBuilder.minimalSubsetTrueTypeData(
            includedScalars: chars, familyName: conflict ? "LabConflictingMap" : "LabFaithfulMap"
        )
        // The fixture's tables are sorted and its cmap has one format-4 segment per code.
        func offset(_ tag: String) throws -> Int {
            let table = try XCTUnwrap(font.range(of: Data(tag.utf8))).lowerBound
            return font[(table + 8)..<(table + 12)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let contour = try offset("glyf")
        for index in [contour + 8, contour + 30] {
            font.replaceSubrange(index..<(index + 2), with: [UInt8(1), UInt8(244)]) // 500 units
        }
        if conflict {
            // Unicode L now resolves to the glyph of 3. PDF Identity-H still selects GID 2.
            let segments = Set(chars).count + 1
            let delta = try offset("cmap") + 12 + 16 + 4 * segments + 2
            font[delta + 1] &-= 1
        }
        return font
    }

    private func fixture(
        conflict: Bool, map: String, explicit: [UInt8]? = nil, prefixDigit: Bool = false
    ) throws -> Data {
        func ascii(_ string: String) -> Data { Data(string.utf8) }
        func stream(_ bytes: Data) -> Data {
            let zipped = RealWorldFixtureBuilder.zlibDeflate(bytes)
            return ascii("<< /Length \(zipped.count) /Filter /FlateDecode >>\nstream\n") + zipped + ascii("\nendstream")
        }
        let codes = Array(Set("3Lateral".unicodeScalars)).sorted { $0.value < $1.value }
        let base = explicit == nil ? 1 : 41
        let entries = codes.enumerated().map { String(format: "<%04X> <%04X>", $0.offset + base, $0.element.value) }
        let hexText = try title.unicodeScalars.map { String(format: "%04X", try XCTUnwrap(codes.firstIndex(of: $0)) + base) }.joined()
        let show = prefixDigit ? "[<0001> 0 <\(hexText)>] TJ" : "<\(hexText)> Tj"
        let unicode = """
        /CIDInit /ProcSet findresource begin
        12 dict begin begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /LabTitle def /CMapType 2 def
        1 begincodespacerange
        <0000> <FFFF>
        endcodespacerange
        \(codes.count) beginbfchar
        \(entries.joined(separator: "\n"))
        endbfchar
        endcmap CMapName currentdict /CMap defineresource pop end end
        """
        let face = conflict ? "LabConflictingMap" : "LabFaithfulMap"
        var objects = [
            1: ascii("<< /Type /Catalog /Pages 2 0 R >>"),
            2: ascii("<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            3: ascii("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /Title 5 0 R >> >> /Contents 4 0 R >>"),
            4: stream(ascii("BT /Title 24 Tf 36 300 Td \(show) ET")),
            5: ascii("<< /Type /Font /Subtype /Type0 /BaseFont /LABPDF+\(face) /Encoding /Identity-H /DescendantFonts [6 0 R] /ToUnicode 7 0 R >>"),
            6: ascii("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /LABPDF+\(face) /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor 8 0 R /DW 520 \(map) >>"),
            7: stream(ascii(unicode)),
            8: ascii("<< /Type /FontDescriptor /FontName /LABPDF+\(face) /Flags 4 /FontBBox [0 0 600 750] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile2 9 0 R >>"),
            9: stream(try program(conflict: conflict))
        ]
        if let explicit { objects[10] = stream(Data(explicit)) }
        return RealWorldFixtureBuilder.serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    private func preview(_ data: Data) throws -> NSFont {
        let line = try XCTUnwrap(Editor.inspectTextLineRuns(onPage: 0, intersectingRect: CGRect(x: 25, y: 285, width: 180, height: 50), inBaseData: data, cacheHandle: nil))
        XCTAssertEqual(line.runs.map(\.text).joined(), title)
        XCTAssertEqual(line.runs.first?.resourceName, "Title")
        return try XCTUnwrap(line.runs.first?.editorFont)
    }

    private func glyph(_ unit: UniChar, in face: NSFont) throws -> CGGlyph {
        var scalar = unit
        var value: CGGlyph = 0
        XCTAssertTrue(CTFontGetGlyphsForCharacters(face as CTFont, &scalar, &value, 1))
        let path = try XCTUnwrap(CTFontCreatePathForGlyph(face as CTFont, value, nil))
        XCTAssertFalse(path.isEmpty)
        return value
    }

    func testIdentityCIDAndUnicodeCMapDisagreeOnTwoRealOutlines() throws {
        for map in ["/CIDToGIDMap /Identity", ""] {
            let data = try fixture(conflict: true, map: map)
            let face = try preview(data)
            let letter = try glyph(76, in: face)
            let digit = try glyph(51, in: face)
            print("REGRESSION glyph face=\(face.fontName) L=\(letter) 3=\(digit) source=2")
            XCTAssertNotEqual(letter, digit, "The editor must not show a digit for the decoded L.")
        }
    }

    func testExplicitMapUsesBigEndianGlyphIDsWithoutReplacingFaithfulFace() throws {
        let table = [UInt8](repeating: 0, count: 82) + (1...7).flatMap { [UInt8(0), UInt8($0)] }
        let correct = try preview(fixture(conflict: false, map: "/CIDToGIDMap 10 0 R", explicit: table))
        XCTAssertEqual(try glyph(76, in: correct), 2)
        let repaired = try preview(fixture(conflict: true, map: "/CIDToGIDMap 10 0 R", explicit: table))
        XCTAssertNotEqual(try glyph(76, in: repaired), try glyph(51, in: repaired))
    }

    func testIncompleteMapDoesNotGuessThatTheCIDIsTheGlyph() throws {
        var oversized = [UInt8](repeating: 0, count: 131_074)
        oversized[2 * 42 + 1] = 1 // Would falsely substitute a face if the map were trusted.
        for table in [[UInt8(0), 0], [UInt8(0), 0, 1], [UInt8](repeating: 255, count: 96), oversized] {
            let face = try preview(fixture(conflict: false, map: "/CIDToGIDMap 10 0 R", explicit: table))
            XCTAssertEqual(try glyph(76, in: face), 2)
        }
    }

    func testSplitTJDoesNotMergeTheConflictingLetterBackIntoTheFirstFace() throws {
        let data = try fixture(conflict: true, map: "/CIDToGIDMap /Identity", prefixDigit: true)
        let line = try XCTUnwrap(Editor.inspectTextLineRuns(
            onPage: 0, intersectingRect: CGRect(x: 25, y: 285, width: 180, height: 50),
            inBaseData: data, cacheHandle: nil
        ))
        XCTAssertEqual(line.runs.map(\.text), ["3", title])
        XCTAssertTrue(line.runs.allSatisfy { $0.resourceName == "Title" })
        let first = try XCTUnwrap(line.runs.first?.editorFont)
        let last = try XCTUnwrap(line.runs.last?.editorFont)
        XCTAssertEqual(try glyph(51, in: first), 1)
        XCTAssertNotEqual(try glyph(76, in: last), try glyph(51, in: last))
    }
}

extension RegressionGlyphTests {
    // Simple symbolic TrueType. The page indexes its own byte codes. TextKit instead
    // asks the embedded Unicode cmap for the string decoded using /ToUnicode.
    private func byteFixture(remapped: Bool, missingMap: Bool = false) throws -> Data {
        func ascii(_ s: String) -> Data { Data(s.utf8) }
        func stream(_ data: Data) -> Data {
            ascii("<< /Length \(data.count) >>\nstream\n") + data + ascii("\nendstream")
        }
        let encoded = remapped ? "3ateral" : "Lateral"
        let pairs = zip(encoded.utf8, title.utf8).map { String(format: "<%02X> <%04X>", $0, $1) }
        let cmap = """
        begincmap
        1 begincodespacerange
        <00> <FF>
        endcodespacerange
        \(pairs.count) beginbfchar
        \(pairs.joined(separator: "\n"))
        endbfchar
        endcmap
        """
        let map = missingMap ? "" : "/ToUnicode 7 0 R"
        return RealWorldFixtureBuilder.serializeClassicPDF(objects: [
            1: ascii("<< /Type /Catalog /Pages 2 0 R >>"),
            2: ascii("<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            3: ascii("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /Title 5 0 R >> >> /Contents 4 0 R >>"),
            4: stream(ascii("BT /Title 24 Tf 36 300 Td (\(encoded)) Tj ET")),
            5: ascii("<< /Type /Font /Subtype /TrueType /BaseFont /LABPDF+LabFaithfulMap /FirstChar 32 /LastChar 126 /Widths [\(String(repeating: "520 ", count: 95))] /FontDescriptor 8 0 R \(map) >>"),
            7: stream(ascii(cmap)),
            8: ascii("<< /Type /FontDescriptor /FontName /LABPDF+LabFaithfulMap /Flags 4 /FontBBox [0 0 600 750] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile2 9 0 R >>"),
            9: stream(try program(conflict: false))
        ], rootObjNum: 1)
    }

    func testByteFontPreviewChangesOnlyWhenPDFAndEditorOutlinesConflict() throws {
        let faithful = try preview(byteFixture(remapped: false))
        XCTAssertEqual(try glyph(76, in: faithful), 2)
        let repaired = try preview(byteFixture(remapped: true))
        XCTAssertNotEqual(faithful.fontName, repaired.fontName)
        XCTAssertNotEqual(try glyph(76, in: repaired), try glyph(51, in: repaired))
    }

    func testSymbolicWidthsAreNotProofOfReadableCharacters() throws {
        let bytes = try byteFixture(remapped: true, missingMap: true)
        let inspected = Editor.inspectTextLineRuns(onPage: 0, intersectingRect: CGRect(x: 25, y: 285, width: 180, height: 50), inBaseData: bytes, cacheHandle: nil)
        XCTAssertFalse(inspected?.decodedTextReliable == true)
    }

    func testUnmappedPrintableCIDsAreNotASCII() throws {
        let table = [UInt8](repeating: 0, count: 82) + (1...7).flatMap { [UInt8(0), UInt8($0)] }
        var pdf = try fixture(conflict: false, map: "/CIDToGIDMap 10 0 R", explicit: table)
        let range = try XCTUnwrap(pdf.range(of: Data("/ToUnicode".utf8)))
        pdf.replaceSubrange(range, with: Data("/NoUnicode".utf8))
        let inspected = Editor.inspectTextLineRuns(onPage: 0, intersectingRect: CGRect(x: 25, y: 285, width: 180, height: 50), inBaseData: pdf, cacheHandle: nil)
        XCTAssertFalse(inspected?.decodedTextReliable == true)
    }
}

extension RegressionGlyphTests {
    func testSubstituteMeasurementAndWritingRespectPDFByteCodes() throws {
        var parser = Editor.PDFIncrementalFile(data: try byteFixture(remapped: true))
        XCTAssertTrue(parser.parseLatestXRef())
        let info = try XCTUnwrap(Editor.loadFontMetrics(
            resourcesData: Data("<< /Font << /Title 5 0 R >> >>".utf8), parser: &parser
        )["Title"])
        XCTAssertEqual(info.widthsByCode[51], 520)
        XCTAssertEqual(info.traits.widthsByCode[76], 520)
        XCTAssertNil(info.traits.widthsByCode[51], "Byte 51 is not the digit 3 in this PDF")
        // A verified outline at the raw code can draw the mapped letter. This
        // font program lacks W and the unrelated char Z is not encodable.
        let coverage = PDFFontEncoder.coverage(
            toUnicode: [51: "W"], codeByteLength: 1, widthCodes: [51],
            embedded: info.embeddedProgram, symbolicByteCodes: true
        )
        XCTAssertTrue(PDFFontEncoder.canRender("W", with: coverage))
        XCTAssertEqual(PDFFontEncoder.codes(for: "W", with: coverage), [51])
        XCTAssertFalse(PDFFontEncoder.canRender("Z", with: coverage))
    }
}

extension RegressionGlyphTests {
    func testPunctuationAliasGuardRequiresActualFontEvidence() throws {
        var parser = Editor.PDFIncrementalFile(data: try byteFixture(remapped: false))
        XCTAssertTrue(parser.parseLatestXRef())
        let info = try XCTUnwrap(Editor.loadFontMetrics(
            resourcesData: Data("<< /Font << /Title 5 0 R >> >>".utf8), parser: &parser
        )["Title"])
        let punctuation = [33: "!", 34: "\""]
        XCTAssertFalse(Editor.hasAmbiguousByteMap(punctuation, in: .absent))
        XCTAssertFalse(Editor.hasAmbiguousByteMap(punctuation, in: info.embeddedProgram))
        XCTAssertFalse(Editor.hasAmbiguousByteMap([33: "L", 34: "a"], in: info.embeddedProgram))
    }
}
