import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionPageDictionaryTests: XCTestCase {
    private typealias Editor = PDFContentStreamEditor
    private typealias Reader = Editor.PDFIncrementalFile
    private let root = FileManager.default.temporaryDirectory
    private let high = Data(UInt8(128)...UInt8(255))

    private func literal(_ label: String) -> Data {
        Data("(\(label):".utf8) + high + Data(" \\(untouched\\) /Contents 99 0 R)".utf8)
    }

    private func fixture(indirect: Bool, count: String = "3", form: Bool = false) -> Data {
        func stream(_ bytes: Data, _ prefix: Data = Data()) -> Data {
            Data("<< ".utf8) + prefix + Data(" /Length \(bytes.count) >>\nstream\n".utf8) + bytes + Data("\nendstream".utf8)
        }
        func page(_ parent: Int, _ label: String, _ content: Int) -> Data {
            Data("<< /Type /Page /Parent \(parent) 0 R /MediaBox [0 0 720 405] /Resources 10 0 R /LabOpaque ".utf8)
                + literal(label) + Data(" /Contents \(content) 0 R /Group << /S /Transparency /CS /DeviceRGB >> >>".utf8)
        }
        let a = indirect ? "8 0 R" : count
        let b = indirect ? "9 0 R" : "2"
        let drawing = form ? " q 1 0 0 1 80 120 cm /Fm Do Q" : ""
        let resources = Data("<< /Font << /F1 11 0 R >> /Properties << /Tag << /ActualText ".utf8)
            + literal("resource") + Data(" >> >> /XObject 12 0 R >>".utf8)
        let formHeader = Data("/Type /XObject /Subtype /Form /BBox [0 0 100 100] /Resources << /XObject << /A 13 0 R >> >> /LabForm ".utf8)
            + literal("form")
        let pixels = Data(repeating: 43, count: 32 * 24)
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids 7 0 R /Count \(a) >>".utf8),
            3: Data("<< /Type /Pages /Parent 2 0 R /Kids [4 0 R 5 0 R] /Count \(b) >>".utf8),
            4: page(3, "first", 15), 5: page(3, "second", 16), 6: page(2, "third", 17),
            7: Data("[3 0 R 6 0 R]".utf8),
            8: Data(count.utf8), 9: Data("2".utf8),
            10: resources,
            11: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            12: Data("<< /Fm 14 0 R % ".utf8) + high + Data("\n>>".utf8),
            13: stream(pixels, Data("/Type /XObject /Subtype /Image /Width 32 /Height 24 /ColorSpace /DeviceGray /BitsPerComponent 8".utf8)),
            14: stream(Data("q 100 0 0 100 0 0 cm /A Do Q".utf8), formHeader),
            15: stream(Data("BT /F1 20 Tf 36 300 Td (First) Tj ET".utf8)),
            16: stream(Data("BT /F1 20 Tf 36 300 Td (Original) Tj ET\(drawing)".utf8)),
            17: stream(Data("BT /F1 20 Tf 36 300 Td (Third) Tj ET".utf8))
        ]
        var bytes = RealWorldFixtureBuilder.serializeClassicPDF(objects: objects, rootObjNum: 1,
            extraTrailerEntries: " /ID [(ID0123456789ABCD)<102030405060708090A0B0C0D0E0F000>]")
        if let r = bytes.range(of: Data("ID0123456789ABCD".utf8), options: .backwards) {
            bytes.replaceSubrange(r, with: high.suffix(16))
        }
        return bytes
    }

    private func reader(_ bytes: Data) throws -> Reader {
        var pdf = Reader(data: bytes)
        XCTAssertTrue(pdf.parseLatestXRef())
        return pdf
    }

    private func url(_ name: String) -> URL { root.appendingPathComponent("PageBytes\(name).pdf") }

    private func verify(_ saved: Data, original: Data, expected: String = "Original") throws {
        XCTAssertTrue(saved.starts(with: original))
        XCTAssertGreaterThan(saved.count, original.count)
        var before = try reader(original)
        var after = try reader(saved)
        XCTAssertEqual(after.idEntry, before.idEntry)
        for unchanged in [1,2,3,4,6,7,8,9,10,11,12,13,14,15,16,17] {
            XCTAssertEqual(after.objectBody(objNum: unchanged), before.objectBody(objNum: unchanged), "object \(unchanged)")
        }
        XCTAssertEqual(after.pageObjectNumber(atIndex: 1), 5)
        XCTAssertEqual(after.totalPageCount, 3)
        let updated = try XCTUnwrap(after.objectBody(objNum: 5))
        XCTAssertNotNil(updated.range(of: literal("second")), "Page literal changed")
        XCTAssertNotNil(updated.range(of: Data("/Parent 3 0 R".utf8)))
        let doc = try XCTUnwrap(PDFDocument(data: saved))
        XCTAssertEqual(doc.pageCount, 3)
        for (i, word) in ["First", expected, "Third"].enumerated() {
            XCTAssertEqual(doc.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), word)
        }
    }

    private func textPlan() -> Editor.PageEditPlan {
        let run = PDFStyledTextRun(text: "Revised", x: 36, baselineY: 300, fontSize: 20,
                                    isBold: false, isItalic: false, color: .black, resourceName: "F1")
        var plan = Editor.PageEditPlan()
        plan.textEdits = [.init(origRect: CGRect(x: 32, y: 294, width: 217, height: 27), replacementRuns: [run], allowFallbackMask: false)]
        return plan
    }

    func testNativeTextPreservesOpaqueBytesInBothStreamModes() throws {
        let source = fixture(indirect: false)
        try source.write(to: url("Source"))
        for compressed in [true, false] {
            var pdf = try reader(source)
            let tail = try XCTUnwrap(Editor.buildIncrementalTail(editsByPage: [1: textPlan()], parser: &pdf,
                                                                 cacheHandle: nil, compressStreams: compressed))
            let edited = source + tail
            try edited.write(to: url(compressed ? "Compressed" : "Plain"))
            try verify(edited, original: source, expected: "Revised")
        }
    }

    func testIndirectCountsReachEveryLeafAndSurviveDiskAppend() throws {
        let source = fixture(indirect: true)
        try source.write(to: url("IndirectInput"))
        var pdf = try reader(source)
        for i in [2, 0, 1, 2] { XCTAssertEqual(pdf.pageObjectNumber(atIndex: i), i+4) }
        XCTAssertNil(pdf.pageObjectNumber(atIndex: 3))
        XCTAssertEqual(pdf.totalPageCount, 3)
        let target = url("Indirect")
        try source.write(to: target)
        XCTAssertTrue(Editor.applyIncrementalUpdates(editsByPage: [1: textPlan()], toFileAt: target))
        try verify(Data(contentsOf: target), original: source, expected: "Revised")
    }

    func testInsertedImagePreservesActivePageAndResourcesAcrossSaves() throws {
        let source = fixture(indirect: false)
        let target = url("Insert")
        try source.write(to: target)
        let doc = try XCTUnwrap(PDFDocument(url: target))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: target)
        let page = try XCTUnwrap(doc.page(at: 1))
        for i in 0..<2 {
            let cg = PDFFixture.photoLikeImage(width: 120, height: 80)
            let size = CGSize(width: 108, height: 72)
            let point = CGPoint(x: 280 + 180*i, y: 110)
            _ = try XCTUnwrap(store.insertImage(NSImage(cgImage: cg, size: size), cgImage: cg,
                preferredPointSize: size, on: page, at: point, undoManager: nil))
            _ = try PDFDocumentSaver.write(doc, to: target, hasPendingNonFigureEdits: false)
            store.didCompleteDiskSave(savedURL: target, wasFullRewrite: false)
            let saved = try Data(contentsOf: target)
            if i == 0 { try saved.write(to: url("FirstInsert")) }
            try verify(saved, original: source)
            var current = try reader(saved)
            let pageBytes = try XCTUnwrap(current.objectBody(objNum: 5))
            let str = try XCTUnwrap(String(data: pageBytes, encoding: .isoLatin1))
            let ref = try XCTUnwrap(Editor.parseRef(forKey: "Resources", in: str))
            XCTAssertNotEqual(ref, 10)
            let active = try XCTUnwrap(current.objectBody(objNum: ref))
            XCTAssertNotNil(active.range(of: literal("resource")), "Resource literal changed")
            XCTAssertNotNil(active.range(of: Data("% ".utf8) + high + Data([10])), "Inlined subdictionary changed")
        }
    }

    func testFormClonePreservesOpaqueDictionary() throws {
        let source = fixture(indirect: false, form: true)
        try source.write(to: url("FormInput"))
        let target = url("Form")
        try source.write(to: target)
        var plan = Editor.PageEditPlan()
        plan.moves = [.init(origRect: CGRect(x: 80, y: 120, width: 100, height: 100),
                            newRect: CGRect(x: 420, y: 130, width: 100, height: 100), imageName: "A",
                            drawIndex: 0, formPath: ["Fm"], isVectorGraphic: false,
                            fallbackCGImage: PDFFixture.grayImage(width: 32, height: 24, solidValue: 43),
                            fallbackMaskColor: .white)]
        XCTAssertTrue(Editor.applyIncrementalUpdates(editsByPage: [1: plan], toFileAt: target))
        let saved = try Data(contentsOf: target)
        try verify(saved, original: source)
        XCTAssertNotNil(saved.dropFirst(source.count).range(of: literal("form")))
    }

    func testInvalidIndirectCountsNeverAppendOrCache() throws {
        for value in ["0", "2", "4", "-1", "3.5", "99 0 R", "8 0 R", "3 0 R", "3 4", "2147483648", "999999999999999999999", "(3)", "null"] {
            let bytes = fixture(indirect: true, count: value)
            var pdf = try reader(bytes)
            XCTAssertNil(pdf.pageObjectNumber(atIndex: 1), value)
            XCTAssertNil(pdf.pageObjectNumber(atIndex: 1), value)
            XCTAssertEqual(pdf.totalPageCount, 0, value)
            XCTAssertTrue(pdf.pageObjByIndex.isEmpty, value)
            XCTAssertNil(Editor.buildIncrementalTail(editsByPage: [1: textPlan()], parser: &pdf, cacheHandle: nil,
                                                      compressStreams: true), value)
        }
    }

    func testCountGenerationCommentsAndPrunedSibling() throws {
        var reader = try reader(fixture(indirect: true))
        reader.extraObjectBodies[2] = Data("<< /Type /Pages /Kids 7 0 R /Count 3 >>".utf8)
        reader.extraObjectBodies[3] = Data("<< /Type /Pages /Parent 2 0 R /Kids [4 0 R 5 0 R] /Count 9 % ref\n 7 R >>".utf8)
        XCTAssertNil(reader.pageObjectNumber(atIndex: 2), "Generation 7 does not match the generation 0 entry")
        guard case .inUse(let offset, _) = reader.entries[9] else { return XCTFail("Missing count object") }
        reader.entries[9] = .inUse(offset: offset, gen: 7)
        reader.extraObjectBodies[9] = Data("1".utf8)
        XCTAssertNil(reader.pageObjectNumber(atIndex: 1), "A short first branch would select page three")
        XCTAssertTrue(reader.pageObjByIndex.isEmpty)
        reader.extraObjectBodies[9] = Data("% before\r\n+2 % after".utf8)
        XCTAssertEqual(reader.pageObjectNumber(atIndex: 2), 6)
        XCTAssertEqual(reader.pageObjectNumber(atIndex: 1), 5)
        XCTAssertEqual(reader.pageObjectNumber(atIndex: 0), 4)
    }

    func testCountsInObjectStreamSurviveCrossReferenceStreamUpdate() throws {
        var source = fixture(indirect: true)
        let first = try reader(source)
        let objectOffset = source.count
        let stream = Data("8 0 9 2 3 2 ".utf8)
        source.append(Data("18 0 obj\n<< /Type /ObjStm /N 2 /First 8 /Length \(stream.count) >>\nstream\n".utf8))
        source.append(stream)
        source.append(Data("\nendstream\nendobj\n".utf8))
        let xrefOffset = source.count
        var rows = Data()
        for (kind, field, index) in [(2,18,0), (2,18,1), (1,objectOffset,0), (1,xrefOffset,0)] {
            rows.append(UInt8(kind))
            var offset = UInt32(field).bigEndian
            rows.append(Data(bytes: &offset, count: 4))
            rows.append(contentsOf: [0, UInt8(index)])
        }
        let id = try XCTUnwrap(first.idEntry?.data(using: .isoLatin1))
        source.append(Data("19 0 obj\n<< /Type /XRef /Size 20 /Root 1 0 R /Prev \(first.prevStartXRef) /ID ".utf8))
        source.append(id)
        source.append(Data(" /W [1 4 2] /Index [8 2 18 2] /Length \(rows.count) >>\nstream\n".utf8))
        source.append(rows)
        source.append(Data("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        try source.write(to: url("PackedInput"))
        let target = url("Packed")
        try source.write(to: target)
        XCTAssertTrue(Editor.applyIncrementalUpdates(editsByPage: [1: textPlan()], toFileAt: target))
        let result = try Data(contentsOf: target)
        try verify(result, original: source, expected: "Revised")
        let pdf = try reader(result)
        XCTAssertTrue(pdf.usesXRefStream)
        guard case .compressed(18, 0) = pdf.entries[8] else { return XCTFail("Count was replaced") }
    }

    func testCompactAndCommentedDictionaryUpdateKeepsTrivia() {
        let old = "<< /Contents% keep this\n  3 0 R/Resources<<>> /Lab (abc) >>"
        let updated = Editor.replaceOrInsertDictEntry(in: old, key: "Contents", value: "10 0 R")
        XCTAssertEqual(Editor.replaceOrInsertDictEntry(in: updated, key: "Resources", value: "11 0 R"),
                       "<< /Contents% keep this\n  10 0 R/Resources 11 0 R /Lab (abc) >>")
    }
}
