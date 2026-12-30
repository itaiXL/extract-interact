import XCTest
import PDFKit
import AppKit
@testable import ExtractInteract

@MainActor
final class RegressionSaveRepairTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
    private let binary = Data([0, 255, 10, 195, 40, 62, 62, 65])
    private let encoded = "/ABCDXY#2BHelvetica#232016#2320Tf#23200#2320g"

    // The /Length1-only body models damaged Quartz output. A valid control
    // always includes /Length. The binary data is a stream, not a real font.
    private func fixture(da: String = "(/Helvetica 16 Tf 0 g)", length: String = "/Length1 8",
                         eol: String = "\n", separator: String? = nil, comment: String = "",
                         imageBytes: Int = 0, marker: String = "", prefix: String = "",
                         pages: Int = 1, boxes: Bool = true, imageFirst: Bool = true) -> Data {
        let image = imageBytes > 0
        let content = image ? "q 64 0 0 64 10 10 cm /Im Do Q" : "0 0 1 rg 10 10 32 32 re f"
        let pageIDs = [3] + (1..<pages).map { 9 + $0 }
        let kids = pageIDs.map { "\($0) 0 R" }.joined(separator: " ")
        var bodies: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R /Probe 6 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [\(kids)] /Count \(pages) >>".utf8),
            4: Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8),
            5: Data("<< \(prefix) /Type /Annot /Subtype /FreeText /Rect [20 120 190 160] /Contents (Reading) /DA \(da) >>".utf8),
            6: Data("<< \(length) >>\(eol)stream\(eol)".utf8) + binary + Data("\(separator ?? eol)endstream\(eol)endobj\(eol)\(comment)".utf8),
            7: Data("8".utf8)
        ]
        if image {
            var pixels = Data(repeating: 107, count: imageBytes)
            pixels.replaceSubrange(512..<(512+marker.utf8.count), with: marker.utf8)
            bodies[8] = Data("<< /Type /XObject /Subtype /Image /Width 5120 /Height \(imageBytes / 5120) /ColorSpace /DeviceGray /BitsPerComponent 8 /Length \(imageBytes) >>\nstream\n".utf8) + pixels + Data("\nendstream".utf8)
        }
        for num in pageIDs {
            let resources = image ? "/XObject << /Im 8 0 R >>" : ""
            let annotations = boxes && num == 3 ? "/Annots [5 0 R]" : ""
            bodies[num] = Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 240 200] /Contents 4 0 R /Resources << \(resources) >> \(annotations) >>".utf8)
        }
        // Test both orders independently of the object numbers in the table.
        var bytes = Data("%PDF-1.6\n".utf8)
        var offsets = [Int: Int]()
        func rank(_ id: Int) -> Int { imageFirst && id == 8 ? 0 : id }
        for id in bodies.keys.sorted(by: { rank($0) < rank($1) }) {
            offsets[id] = bytes.count
            bytes.append(Data("\(id) 0 obj\n".utf8))
            bytes.append(bodies[id]!)
            if id != 6 { bytes.append(Data("\nendobj\n".utf8)) }
        }
        let start = bytes.count, size = bodies.keys.max()! + 1
        var xref = "xref\n0 \(size)\n"
        for i in 0..<size {
            xref += offsets[i].map { String(format: "%010lld 00000 n \n", $0) } ?? "0000000000 65535 f \n"
        }
        bytes.append(Data("\(xref)trailer\n<< /Size \(size) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8))
        return bytes
    }

    func testValidLengthsAndStringsRemainByteIdentical() throws {
        for (i, eol) in ["\n", "\r\n"].enumerated() {
            for (j, length) in ["/Length 8 /Length1 8", "/Length 7 0 R /Length1 7 0 R"].enumerated() {
                let url = root.appendingPathComponent("RepairValid\(i)\(j).pdf")
                let data = fixture(da: "(0 g /Helvetica 16 Tf)", length: length, eol: eol,
                                   comment: "% between objects\n", prefix: "/Subj (literal /DA /notAName /Length1)")
                try data.write(to: url)
                try PDFKitSaveRepair.normalize(url)
                XCTAssertEqual(try Data(contentsOf: url), data)
            }
        }
    }

    func testRepairOnlyAfterCheckingLengthAndDelimiters() throws {
        for (id, data) in [
            ("CRLF", fixture(da: encoded, eol: "\r\n")),
            ("Comment", fixture(da: encoded, comment: "% harmless between objects\r\n")),
            ("Indirect", fixture(da: encoded, length: "/Length1 7 0 R")),
            ("Mixed", fixture(da: encoded, eol: "\n", separator: "\r\n", comment: " % text after endobj\r\n")),
            ("Literal", fixture(da: encoded, prefix: "/Subj (literal /ByteRange /Linearized /Length1 77 /DA /Fake)")),
            ("Adjacent", fixture(da: encoded, separator: "")),
            ("Long", fixture(da: encoded, prefix: "/Subj (" + String(repeating: "x", count: 12_000) + ")")),
            ("Marker", fixture(da: encoded, imageBytes: 5120, marker: "/ByteRange /Linearized /FreeText /DA /Fake#20Tf\nendstream\nendobj"))
        ] {
            let url = root.appendingPathComponent("Repair\(id).pdf")
            try data.write(to: url)
            do { try PDFKitSaveRepair.normalize(url) } catch { XCTFail("\(id) \(error)"); continue }
            let saved = try Data(contentsOf: url)
            XCTAssertNotNil(saved.range(of: Data("/Length 8 ".utf8)), id)
            XCTAssertNotNil(saved.range(of: Data("/DA (/ABCDXY+Helvetica 16 Tf 0 g)".utf8)), id)
            XCTAssertNotNil(saved.range(of: binary), id)
            try PDFKitSaveRepair.normalize(url)
            XCTAssertEqual(try Data(contentsOf: url), saved, id)
        }
    }

    // A second Quartz write can retain a line feed after the font, then
    // append a second one. Exercise the actual writer and a known-good control.
    func testRewritingQuartzSystemFontAfterUnrelatedEdit() throws {
        let doc = try XCTUnwrap(PDFDocument(data: RealWorldFixtureBuilder.stemAndTablePDFData()))
        let page = try XCTUnwrap(doc.page(at: 0))
        let text = PDFAnnotation(bounds: CGRect(x: 380, y: 80, width: 180, height: 36),
                                 forType: .freeText, withProperties: nil)
        text.contents = "Keep me intact"
        text.font = NSFont.systemFont(ofSize: 14)
        text.fontColor = .black
        text.userName = "Fixture"
        page.addAnnotation(text)
        let raw = root.appendingPathComponent("RenderFontInput.pdf")
        let saved = root.appendingPathComponent("RenderFontOutput.pdf")
        XCTAssertTrue(doc.write(to: raw))
        let reopened = try XCTUnwrap(PDFDocument(url: raw))
        let mark = PDFAnnotation(bounds: CGRect(x: 24, y: 28, width: 16, height: 16),
                                 forType: .circle, withProperties: nil)
        mark.contents = "Control mark"
        mark.userName = "Fixture"
        try XCTUnwrap(reopened.page(at: 0)).addAnnotation(mark)
        try PDFDocumentSaver.write(reopened, to: saved)
        let checked = try XCTUnwrap(PDFDocument(url: saved))
        let contents = try XCTUnwrap(checked.page(at: 0)).annotations.compactMap { $0.contents }
        XCTAssertTrue(contents.contains("Control mark"))
        XCTAssertTrue(contents.contains("Keep me intact"))
        let bytes = try Data(contentsOf: saved)
        try PDFKitSaveRepair.normalize(saved)
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testExtraStreamSeparatorRequiresProvenFontLength() throws {
        let path = root.appendingPathComponent("RenderRejected.pdf")
        for separator in ["\n\n", "\n\n\n", "\n \n"] {
            let bytes = fixture(da: encoded, separator: separator)
            try bytes.write(to: path)
            XCTAssertThrowsError(try PDFKitSaveRepair.normalize(path))
            XCTAssertEqual(try Data(contentsOf: path), bytes)
        }
    }

    func testAppearanceGrammar() {
        XCTAssertEqual(PDFKitSaveRepair.appearanceString(encoded), "(/ABCDXY+Helvetica 16 Tf 0 g)")
        XCTAssertEqual(PDFKitSaveRepair.appearanceString("/0#200#201#20rg#20#2FFont#2BOne#2012#20Tf"), "(0 0 1 rg /Font+One 12 Tf)")
        XCTAssertEqual(PDFKitSaveRepair.appearanceString("/Font#232BTwo#232012#2320Tf"), "(/Font+Two 12 Tf)")
        XCTAssertNil(PDFKitSaveRepair.appearanceString("/Font#20NaN#20Tf"))
        XCTAssertNil(PDFKitSaveRepair.appearanceString("/Font#2012#20Tf#20ET"))
        XCTAssertNil(PDFKitSaveRepair.appearanceString("/Font#201e5#20Tf"))
    }

    func testAmbiguousDamageFailsBeforeAnyWrite() throws {
        let url = root.appendingPathComponent("RepairBroken.pdf")
        for bytes in [fixture(da: encoded, length: "/Length1 12"), fixture(da: encoded, length: "/Length1 6 0 R"),
                      fixture(da: encoded, length: "/Length1 8 /Filter /FlateDecode"),
                      fixture(da: "/Font#20oops#20Tf"), fixture(da: encoded, length: "/Length1 8 /Length1 9")] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try PDFKitSaveRepair.normalize(url))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testBrokenCrossReferenceCannotPartiallyRepair() throws {
        let url = root.appendingPathComponent("RepairBrokenTable.pdf")
        var data = fixture(da: encoded)
        let last = try XCTUnwrap(data.range(of: Data(" 00000 n ".utf8), options: .backwards))
        data.replaceSubrange((last.lowerBound - 10)..<last.lowerBound, with: "0000000031".utf8)
        try data.write(to: url)
        XCTAssertThrowsError(try PDFKitSaveRepair.normalize(url))
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    private final class ControlledWriter: PDFDocument {
        var payload = Data()
        var scratch: URL?
        override func write(to url: URL, withOptions options: [PDFDocumentWriteOption: Any]? = nil) -> Bool {
            scratch = url
            do { try payload.write(to: url); return true } catch { return false }
        }
    }

    // Supply known bytes *in place of* Quartz, then exercise the real pre-swap path.
    func testFailedRepairKeepsLastGoodFileAndCleansUp() throws {
        let good = fixture(length: "/Length 8 /Length1 8")
        let url = root.appendingPathComponent("RepairLastGood.pdf")
        try good.write(to: url)
        let doc = try XCTUnwrap(ControlledWriter(data: good))
        for payload in [fixture(da: encoded, length: "/Length1 99"),
                        fixture(da: "/Font#20invalid#20Tf"), fixture(da: encoded, length: "/Length1 8 /Filter /FlateDecode")] {
            doc.payload = payload
            XCTAssertThrowsError(try PDFDocumentSaver.write(doc, to: url)) { error in
                guard case PDFDocumentSaver.SaveError.writtenFileIsUnreadable = error else { return XCTFail("\(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: url), good)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(doc.scratch).path))
        }
    }

    func testControlledRecoverableOutputReachesReplacement() throws {
        let good = fixture(length: "/Length 8 /Length1 8")
        let url = root.appendingPathComponent("RepairRecovered.pdf")
        try good.write(to: url)
        let doc = try XCTUnwrap(ControlledWriter(data: good))
        doc.payload = fixture(da: encoded, length: "/Length1 7 0 R", eol: "\r\n", comment: "% after object\n")
        _ = try PDFDocumentSaver.write(doc, to: url)
        let output = try Data(contentsOf: url)
        XCTAssertNotNil(output.range(of: Data("/DA (/ABCDXY+Helvetica 16 Tf 0 g)".utf8)))
        XCTAssertNotNil(output.range(of: Data("/Length 8 ".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(doc.scratch).path))
    }

    func testSavingThroughQuartzAndExplicitAppearance() throws {
        for (i, font) in ["Helvetica-Bold", "Times-Roman", "Courier"].enumerated() {
            let doc = try XCTUnwrap(PDFDocument(data: RealWorldFixtureBuilder.stemAndTablePDFData()))
            let box = NativeFreeTextAnnotation(bounds: CGRect(x: 32, y: 12, width: 300, height: 48), forType: .freeText, withProperties: nil)
            box.font = NSFont(name: font, size: 16)
            box.fontColor = .blue
            box.contents = "Repair sample \(i)"
            if i == 1 { XCTAssertTrue(box.setValue("/Times-Roman 16 Tf 0 0 1 rg", forAnnotationKey: PDFAnnotationKey(rawValue: "/DA"))) }
            try XCTUnwrap(doc.page(at: 0)).addAnnotation(box)
            let raw = root.appendingPathComponent("RepairQuartz\(i).pdf")
            let saved = root.appendingPathComponent("RepairApp\(i).pdf")
            XCTAssertTrue(doc.write(to: raw))
            _ = try PDFDocumentSaver.write(doc, to: saved)
            XCTAssertEqual(PDFDocument(url: saved)?.page(at: 0)?.annotations.first?.contents, box.contents)
        }
    }

    func testLargeImageScanAndRepair() throws {
        for change in [false, true] {
            let url = root.appendingPathComponent(change ? "RepairLarge.pdf" : "RepairLargeControl.pdf")
            let source = fixture(da: change ? encoded : "(/Helvetica 16 Tf 0 g)",
                                 length: change ? "/Length1 8" : "/Length 8 /Length1 8",
                                 imageBytes: 50 * 1024 * 1024, marker: "binary /FreeText\nendstream\nendobj")
            for trial in 0..<3 {
                try source.write(to: url)
                let t = CFAbsoluteTimeGetCurrent()
                let metrics = try PDFKitSaveRepair.normalize(url)
                let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
                XCTAssertLessThan(metrics.bytesRead, 64 * 1024)
                XCTAssertLessThan(metrics.bytesWritten, 64 * 1024)
                XCTAssertEqual(metrics.patches, change ? 2 : 0)
                print("QL_REPAIR_IO change=\(change) trial=\(trial) read=\(metrics.bytesRead) written=\(metrics.bytesWritten) scratch=\(metrics.peakScratchBytes)")
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                print("QL_REPAIR change=\(change) trial=\(trial) ms=\(ms) input=\(source.count) output=\(size)")
                if !change { XCTAssertEqual(try Data(contentsOf: url), source) }
            }
        }
    }

    func testLargeImageAfterFontPreservesEveryByte() throws {
        let url = root.appendingPathComponent("RepairShift.pdf")
        let count = 50 * 1024 * 1024
        let marker = "binary /FreeText /Length1 4\nendstream\nendobj"
        let source = fixture(da: encoded, imageBytes: count, marker: marker, imageFirst: false)
        for trial in 0..<3 {
            try source.write(to: url)
            let t = CFAbsoluteTimeGetCurrent()
            let metrics = try PDFKitSaveRepair.normalize(url)
            let ms = (CFAbsoluteTimeGetCurrent()-t) * 1000
            print("QL_SHIFT trial=\(trial) ms=\(ms) input=\(source.count) read=\(metrics.bytesRead) written=\(metrics.bytesWritten) scratch=\(metrics.peakScratchBytes)")
            XCTAssertLessThan(metrics.peakScratchBytes, source.count + 32)
            let output = try Data(contentsOf: url, options: .mappedIfSafe)
            let header = Data("/Length \(count) >>\nstream\n".utf8)
            let before = try XCTUnwrap(source.range(of: header)).upperBound
            let after = try XCTUnwrap(output.range(of: header)).upperBound
            XCTAssertTrue(source[before..<before+count] == output[after..<after+count])
        }
    }

    func testManySmallObjectsWithoutFreeText() throws {
        let url = root.appendingPathComponent("RepairMany.pdf")
        let count = 7576
        var bodies: [Int: Data] = [1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8)]
        let kids = (0..<count).map { "\(3 + 2*$0) 0 R" }.joined(separator: " ")
        bodies[2] = Data("<< /Type /Pages /Count \(count) /Kids [\(kids)] >>".utf8)
        for i in 0..<count {
            let id = 3 + 2*i
            bodies[id] = Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << >> /Contents \(id+1) 0 R >>".utf8)
            bodies[id+1] = Data("<< /Length 3 >>\nstream\nq Q\nendstream".utf8)
        }
        let source = RealWorldFixtureBuilder.serializeClassicPDF(objects: bodies, rootObjNum: 1)
        try source.write(to: url)
        for trial in 0..<3 {
            let t = CFAbsoluteTimeGetCurrent()
            let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
            XCTAssertNil(mapped.range(of: Data("/FreeText".utf8)))
            let old = CFAbsoluteTimeGetCurrent()
            let metrics = try PDFKitSaveRepair.normalize(url)
            let ms = (CFAbsoluteTimeGetCurrent()-old) * 1000
            print("QL_MANY trial=\(trial) input=\(source.count) oldGuardMS=\((old-t)*1000) ms=\(ms) read=\(metrics.bytesRead) written=\(metrics.bytesWritten)")
            XCTAssertLessThanOrEqual(metrics.bytesRead, source.count)
            XCTAssertEqual(metrics.bytesWritten, 0)
        }
        XCTAssertEqual(try Data(contentsOf: url), source)
    }

    private func footprintMiB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint)/1048576 : -1
    }

    private weak var savedDocument: PDFDocument?
    private weak var replaySource: PDFDocumentSaver.ReplaySource?

    func testRetainedSourceAcrossManyEditedPages() async throws {
        try await saveManyPages()
        let end = ProcessInfo.processInfo.systemUptime
        for delay in [50, 950] {
            try await Task.sleep(for: .milliseconds(delay))
            let ms = (ProcessInfo.processInfo.systemUptime - end) * 1000
            print("QL_RELEASE ms=\(ms) document=\(savedDocument != nil) source=\(replaySource != nil) rss=\(currentResidentMiB()) footprint=\(footprintMiB())")
        }
        XCTAssertNil(savedDocument)
        XCTAssertNil(replaySource)
    }

    private func saveManyPages() async throws {
        let url = root.appendingPathComponent("RepairReplay.pdf")
        let count = 96
        try fixture(length: "/Length 8 /Length1 8", imageBytes: 50 * 1024 * 1024,
                    pages: count, boxes: false).write(to: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        savedDocument = doc
        replaySource = PDFDocumentSaver.ReplaySource.of(doc)
        let initial = currentResidentMiB()
        let initialFootprint = footprintMiB()
        let phases = [[0], [0], Array(1..<count), [0], [0], [0]]
        for (step, pages) in phases.enumerated() {
            for index in pages {
                let page = try XCTUnwrap(doc.page(at: index))
                let box = page.annotations.first ?? PDFAnnotation(bounds: CGRect(x: 12, y: 98, width: 26, height: 26), forType: .square, withProperties: nil)
                box.contents = "Page \(index) edit \(step)"
                if box.page == nil { page.addAnnotation(box) }
            }
            let before = currentResidentMiB()
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let t = CFAbsoluteTimeGetCurrent()
            let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(for: doc, sourceURL: url, password: nil, dirtyAnnotationPages: Set(pages), dirtyRotationPages: [], outlineItems: nil))
            let prep = try PDFDocumentSaver.prepareWrite(doc, to: url, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: url), backgroundMutationPlan: plan)
            let prepared = CFAbsoluteTimeGetCurrent()
            guard case .written = try await PDFDocumentSaver.completeWriteInBackground(prep) else { return XCTFail("Superseded") }
            let elapsed = (CFAbsoluteTimeGetCurrent() - t) * 1000
            let after = currentResidentMiB()
            print("QL_FOOTPRINT step=\(step) initial=\(initialFootprint) after=\(footprintMiB())")
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            print("QL_REPLAY step=\(step) dirty=\(pages.count) input=\(bytes) output=\(size) prepareMS=\((prepared-t)*1000) totalMS=\(elapsed) initialRSS=\(initial) beforeRSS=\(before) afterRSS=\(after)")
        }
        let readback = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(readback.pageCount, count)
        for index in 0..<count {
            XCTAssertEqual(readback.page(at: index)?.annotations.map(\.contents), ["Page \(index) edit \(index == 0 ? 5 : 2)"])
        }
    }

    // The same fixture, snapshots and replay routine as the background writer.
    // Time a fresh PDFKit write separately from mutation. The last control
    // serializes already-saved marks with no replay on a new document.
    func testReplayAndSerializationControls() async throws {
        let url = root.appendingPathComponent("Timing-blank.pdf")
        try fixture(length: "/Length 8 /Length1 8", imageBytes: 50 * 1024 * 1024,
                    pages: 96, boxes: false).write(to: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        for index in 0..<96 {
            let page = try XCTUnwrap(doc.page(at: index))
            let box = PDFAnnotation(bounds: CGRect(x: 12, y: 98, width: 26, height: 26), forType: .square, withProperties: nil)
            box.contents = "Page \(index) edit \(index == 0 ? 5 : 2)"
            page.addAnnotation(box)
        }
        let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: doc, sourceURL: url, password: nil, dirtyAnnotationPages: Set(0..<96),
            dirtyRotationPages: [], outlineItems: nil))
        XCTAssertEqual(plan.pageAnnotations.count, 96)
        try await Self.measureControls(plan)
    }

    @concurrent
    private static func measureControls(_ plan: PDFDocumentSaver.BackgroundDocumentMutationPlan) async throws {
        let folder = plan.sourceURL.deletingLastPathComponent()
        let source = try plan.source.data(from: plan.sourceURL)
        let reference = folder.appendingPathComponent("Timing-96.pdf")
        // Alternate order to limit systematic warm-up effects. Each write uses
        // a fresh document. Check content only after stopping both clocks.
        for trial in 0..<3 {
            for count in [[0, 1, 96, -1], [-1, 96, 1, 0], [1, 0, -1, 96]][trial] {
                try autoreleasepool {
                    let label = count < 0 ? "already" : String(count)
                    let target = folder.appendingPathComponent("Timing-\(label).pdf")
                    let bytes = count < 0 ? try Data(contentsOf: reference, options: .mappedIfSafe) : source
                    let start = ProcessInfo.processInfo.systemUptime
                    let worker = try XCTUnwrap(PDFDocument(data: bytes))
                    XCTAssertEqual(worker.pageCount, 96)
                    let opened = ProcessInfo.processInfo.systemUptime
                    if count > 0 {
                        for (index, pagePlan) in plan.pageAnnotations where index < count {
                            guard let page = worker.page(at: index),
                                  PDFDocumentSaver.BackgroundDocumentMutationPlan.replay(pagePlan, on: page)
                            else { return XCTFail("Replay failed on page \(index)") }
                        }
                    }
                    let replayed = ProcessInfo.processInfo.systemUptime
                    let written = NativeFreeTextAnnotation.withOffscreenRendering {
                        worker.write(to: target, withOptions: [:])
                    }
                    let end = ProcessInfo.processInfo.systemUptime
                    XCTAssertTrue(written)
                    print("QL_CONTROL trial=\(trial) case=\(label) openMS=\((opened-start)*1000) replayMS=\((replayed-opened)*1000) writeMS=\((end-replayed)*1000)")
                    let reopened = try XCTUnwrap(PDFDocument(url: target))
                    XCTAssertEqual(reopened.pageCount, 96)
                    for index in 0..<96 {
                        let expected = count < 0 || index < count ? ["Page \(index) edit \(index == 0 ? 5 : 2)"] : []
                        XCTAssertEqual(reopened.page(at: index)?.annotations.compactMap(\.contents), expected)
                    }
                }
            }
        }
    }
}
