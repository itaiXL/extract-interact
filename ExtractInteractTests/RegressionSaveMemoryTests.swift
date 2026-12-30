import XCTest
import PDFKit
import AppKit
@testable import ExtractInteract

@MainActor
final class RegressionSaveMemoryTests: XCTestCase {
    private typealias Stream = PDFContentStreamEditor

    private func verify(_ url: URL, names: [String]) throws {
        let data = try Data(contentsOf: url)
        var file = Stream.PDFIncrementalFile(data: data)
        XCTAssertTrue(file.parseLatestXRef())
        var boxes = 0
        for id in Array(file.entries.keys) {
            guard let object = file.objectBody(objNum: id),
                  let range = Stream.topLevelDictionaryRange(in: object),
                  let dict = String(bytes: object[range], encoding: .isoLatin1) else { continue }
            if Stream.hasTopLevelDictKey("Length1", in: dict) {
                let length = Stream.parseInt(forKey: "Length", in: dict)
                XCTAssertNotNil(length, "Missing stream length for font \(id)")
                if !Stream.hasTopLevelDictKey("Filter", in: dict) {
                    XCTAssertEqual(length, Stream.parseInt(forKey: "Length1", in: dict))
                }
            }
            if Stream.parseNameValue(forKey: "Subtype", in: dict) == "FreeText" {
                boxes += 1
                let da = try XCTUnwrap(Stream.lastTopLevelDictValue(forKey: "DA", in: dict))
                XCTAssertTrue(da.hasPrefix("(") || da.hasPrefix("<"), "FreeText DA must be a PDF string: \(da)")
                XCTAssertTrue(Stream.hasTopLevelDictKey("AP", in: dict))
            }
        }
        XCTAssertEqual(boxes, names.count)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let boxesOnPage = page.annotations.filter { $0.type == "FreeText" }
        XCTAssertEqual(boxesOnPage.compactMap(\.contents).sorted(), names.sorted())
        XCTAssertEqual(boxesOnPage.first?.font?.pointSize ?? 0, 16, accuracy: 0.05)
        XCTAssertTrue(page.string?.contains("Alpha target") == true)
    }

    func testFreeTextFullSaveAndBackgroundResaveUseValidAppearanceObjects() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Annotations.pdf")
        let doc = try XCTUnwrap(PDFDocument(data: RealWorldFixtureBuilder.stemAndTablePDFData()))
        let page = try XCTUnwrap(doc.page(at: 0))
        let names = ["Study 0", "Review (A) /DA /FreeText #20"]
        for (i, name) in names.enumerated() {
            let box = NativeFreeTextAnnotation(bounds: CGRect(x: 40, y: 20 + 54 * i, width: 365, height: 48),
                                               forType: .freeText, withProperties: nil)
            box.font = NSFont(name: "Helvetica-Bold", size: 16)
            box.fontColor = .blue
            box.contents = name
            box.color = .clear
            page.addAnnotation(box)
        }
        _ = try PDFDocumentSaver.write(doc, to: url)
        try verify(url, names: names)
        try Data(contentsOf: url).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("FreeTextDirect.pdf"))
        let second = try XCTUnwrap(PDFDocument(url: url))
        let a = try XCTUnwrap(second.page(at: 0)?.annotations.first { $0.contents == names[0] })
        a.contents = "Study 1"
        let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: second, sourceURL: url, password: nil, dirtyAnnotationPages: [0], dirtyRotationPages: [], outlineItems: nil))
        let prepared = try PDFDocumentSaver.prepareWrite(second, to: url, backgroundMutationPlan: plan)
        guard case .written = try await PDFDocumentSaver.completeWriteInBackground(prepared) else {
            return XCTFail("The second save was superseded")
        }
        try verify(url, names: ["Study 1", names[1]])
        try Data(contentsOf: url).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("FreeTextSecond.pdf"))
    }

    func testRetiredBackgroundCannotReopenAfterLateSaveOrPrewarm() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Study.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to: url)
        let background = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: nil)
        let count = await background.pageCount
        XCTAssertEqual(count, 2)
        let thumb = await background.thumbnail(pageIndex: 0)
        let annotations = await background.annotatedPageIndices()
        let before = await background.search(query: "Alpha", pageHotspots: [:], isFuzzy: false)
        XCTAssertNotNil(thumb)
        XCTAssertNotNil(annotations)
        XCTAssertFalse(before.isEmpty)
        await background.retire()
        let other = PDFBackgroundDocument(url: url, cacheFolder: nil, searchCacheFolder: nil)
        await background.didSaveDocument(editedPages: [0], updatedImageHotspots: [:])
        await background.prewarmSearchIndex()
        let after = await background.search(query: "Alpha", pageHotspots: [:], isFuzzy: false)
        let lateThumb = await background.thumbnail(pageIndex: 0)
        let lateAnnotations = await background.annotatedPageIndices()
        let lateFigures = await background.imageHotspots(pageIndex: 0)
        let lateCount = await background.pageCount
        let liveCount = await other.pageCount
        XCTAssertEqual(lateCount, 0)
        XCTAssertTrue(after.isEmpty)
        XCTAssertNil(lateThumb)
        XCTAssertNil(lateAnnotations)
        XCTAssertNil(lateFigures)
        XCTAssertEqual(liveCount, 2)
    }
}

// Scratch writer tests for the post-checkpoint API
extension RegressionSaveMemoryTests {
    func testMissingFillStaysTransparentAndExplicitYellowSurvivesResave() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Colors.pdf")
        let doc = try XCTUnwrap(PDFDocument(data: RealWorldFixtureBuilder.stemAndTablePDFData()))
        let page = try XCTUnwrap(doc.page(at: 0))
        for i in 0...1 {
            let box = NativeFreeTextAnnotation(bounds: CGRect(x: 20, y: 24 + i * 58, width: 120, height: 32),
                                               forType: .freeText, withProperties: nil)
            box.contents = i == 0 ? "Plain" : "Yellow"
            box.font = .systemFont(ofSize: 14)
            box.color = i == 0 ? .clear : .yellow
            box.customBackgroundColor = box.color
            box.hasBackgroundFill = i == 1
            page.addAnnotation(box)
        }
        _ = try PDFDocumentSaver.write(doc, to: url)
        let second = try XCTUnwrap(PDFDocument(url: url))
        let p = try XCTUnwrap(second.page(at: 0))
        for a in p.annotations where a.type == "FreeText" {
            XCTAssertEqual(a.value(forAnnotationKey: .color) != nil, a.contents == "Yellow")
            let snap = try XCTUnwrap(PDFDocumentSaver.AnnotationSnapshot.capture(from: a))
            XCTAssertEqual(snap.hasBackgroundFill, a.contents == "Yellow")
        }
        PDFAnnotationEngine.shared.normalizeTextBoxes(on: p)
        for key in ["Plain", "Yellow"] {
            let native = try XCTUnwrap(p.annotations.first { $0.contents == key } as? NativeFreeTextAnnotation)
            XCTAssertEqual(native.hasBackgroundFill, key == "Yellow")
            native.contents = key + " revised"
        }
        let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: second, sourceURL: url, password: nil, dirtyAnnotationPages: [0], dirtyRotationPages: [], outlineItems: nil))
        let prepared = try PDFDocumentSaver.prepareWrite(second, to: url, backgroundMutationPlan: plan)
        guard case .written = try await PDFDocumentSaver.completeWriteInBackground(prepared) else { return XCTFail() }
        let check = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(check.page(at: 0)?.annotations.compactMap(\.contents).sorted(), ["Plain revised", "Yellow revised"])
        let after = try XCTUnwrap(check.page(at: 0))
        for a in after.annotations where a.type == "FreeText" {
            XCTAssertEqual(a.value(forAnnotationKey: .color) != nil, a.contents == "Yellow revised")
        }
        try Data(contentsOf: url).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("FreeTextColors.pdf"))
    }

    func testSearchDeferralIsLimitedToVeryLargeDocuments() {
        XCTAssertFalse(PDFBackgroundDocument.deferSearchUntilFind(pageCount: 3024))
        XCTAssertFalse(PDFBackgroundDocument.deferSearchUntilFind(pageCount: 4999))
        XCTAssertTrue(PDFBackgroundDocument.deferSearchUntilFind(pageCount: 5000))
        XCTAssertTrue(PDFBackgroundDocument.deferSearchUntilFind(pageCount: 7576))
    }

    func testRepairIsIdempotentAndDoesNotMatchLiteralOrStreamBytes() throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Scratch.pdf")
        let literal = "/Length1 a \\(note\\) /DA /Fake#232012#2320Tf " + String(repeating: "a", count: 600)
        let stream = "fake\nendstream\nendobj\n/FreeText /DA /Fake#232012#2320Tf"
        func fixture(_ length: Int, trailer: String = "", extra: String = "") -> Data {
            let bodies = [
                "<< /Type /Catalog \(extra) >>",
                "<< /Contents (\(literal)) /Subtype /FreeText /DA /Helvetica#232016#2320Tf#23200#2320g >>",
                "<< /Length1 \(length) >> \nstream\n\(stream)\nendstream",
                "<< /Test 1 >>"
            ]
            var pdf = "%PDF-1.6\n"
            var xref = "xref\n0 5\n0000000000 65535 f \n"
            for (k, body) in bodies.enumerated() {
                xref += String(format: "%010lld 00000 n \n", pdf.utf8.count)
                pdf += "\(k + 1) 0 obj\n\(body)\nendobj\n"
            }
            let start = pdf.utf8.count
            return Data((pdf + xref + "\ntrailer\n<< /Size 5 /Root 1 0 R \(trailer) >>\nstartxref\n\(start)\n%%EOF\n").utf8)
        }
        let n = stream.utf8.count
        try fixture(n).write(to: url)
        try PDFKitSaveRepair.normalize(url)
        let fixed = try Data(contentsOf: url)
        XCTAssertNotNil(fixed.range(of: Data("/DA (/Helvetica 16 Tf 0 g)".utf8)))
        XCTAssertNotNil(fixed.range(of: Data("/Length \(n) ".utf8)))
        XCTAssertNotNil(fixed.range(of: Data(literal.utf8)))
        XCTAssertNotNil(fixed.range(of: Data(stream.utf8)))
        var file = Stream.PDFIncrementalFile(data: fixed)
        XCTAssertTrue(file.parseLatestXRef())
        XCTAssertTrue(file.objectBody(objNum: 4).map { String(decoding: $0, as: UTF8.self).contains("/Test 1") } == true)
        try PDFKitSaveRepair.normalize(url)
        XCTAssertEqual(try Data(contentsOf: url), fixed)
        for unmodified in [fixture(n, trailer: "/Encrypt 4 0 R"), fixture(n, extra: "/ByteRange [0 1 2 3]"),
                           fixture(n, extra: "/Linearized 1"), fixture(n, trailer: "/XRefStm 0")] {
            try unmodified.write(to: url)
            try PDFKitSaveRepair.normalize(url)
            XCTAssertEqual(try Data(contentsOf: url), unmodified)
        }
        let bad = fixture(n + 1)
        try bad.write(to: url)
        XCTAssertThrowsError(try PDFKitSaveRepair.normalize(url))
        XCTAssertEqual(try Data(contentsOf: url), bad)
    }
}
