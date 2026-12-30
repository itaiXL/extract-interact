import PDFKit
import AppKit
import XCTest
@testable import ExtractInteract

@MainActor
final class IntegrationOCRTests: XCTestCase {
    func testVisionReadsRealRasterPages() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let input = dir.appendingPathComponent("Raster.pdf")
        let output = dir.appendingPathComponent("Recognized.pdf")
        let labels=["ORBIT STUDY", "WINTER FOREST", "GREEN APPLE"]
        let pages = try labels.map { label -> PDFFixture.Page in
            let source = PDFFixture.makeDocument(pages:[.init(text:[.init(label,at:CGPoint(x:90,y:210),fontSize:46)])])
            defer { withExtendedLifetime(source) {} }
            let page = try XCTUnwrap(source.page(at:0))
            let bitmap = try XCTUnwrap(CGContext(data:nil,width:1440,height:810,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
            bitmap.setFillColor(gray:1,alpha:1)
            bitmap.fill(CGRect(x:0,y:0,width:1440,height:810))
            bitmap.scaleBy(x:2,y:2)
            page.draw(with:.mediaBox,to:bitmap)
            return .init(images:[.init(image:try XCTUnwrap(bitmap.makeImage()),rect:CGRect(origin:.zero,size:PDFFixture.slideSize))])
        }
        try PDFFixture.makeData(pages:pages).write(to:input)
        XCTAssertTrue(PDFDocument(url:input)?.string?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ?? true)
        let initialRSS = currentResidentMiB()
        let t = CFAbsoluteTimeGetCurrent()
        _ = try await PDFOCROrchestrator.shared.runChunkedOCR(sourceURL:input,outputURL:output,preferredEngine:.visionStandard,onProgress:{_ in})
        let elapsed = (CFAbsoluteTimeGetCurrent()-t)*1000
        let doc = try XCTUnwrap(PDFDocument(url:output))
        XCTAssertEqual(doc.pageCount,3)
        let text = labels.indices.map { doc.page(at:$0)?.string?.trimmingCharacters(in:.whitespacesAndNewlines) ?? "" }
        print("QL_OCR standard_ms=\(elapsed) read=\(text) start_rss=\(initialRSS) end_rss=\(currentResidentMiB())")
        XCTAssertEqual(text,labels)
        try FileManager.default.copyItem(at:output,to:FileManager.default.temporaryDirectory.appendingPathComponent("VisionReadback.pdf"))
    }

    func testInvalidRenderScaleAbortsAndKeepsDestination() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let input = dir.appendingPathComponent("Empty.pdf")
        let output = dir.appendingPathComponent("Earlier.pdf")
        let earlier = PDFFixture.makeData(pages:[.init(text:[.init("Preserve this",at:CGPoint(x:45,y:145))])])
        try earlier.write(to:output)
        try PDFFixture.makeData(pages:[.init()]).write(to:input)
        for concurrency in [1,2] {
            do {
                try await PDFOCROrchestrator.shared.makeSearchablePDF(sourceURL:input,outputURL:output,scale:0,recognizer:{_ in []},maxConcurrentPages:concurrency,onProgress:{_ in})
                XCTFail("An invalid raster size silently replaced the earlier export")
            } catch { }
            XCTAssertEqual(try Data(contentsOf:output),earlier)
        }
    }

    func testCancellationAtLastPageKeepsExistingExport() async throws {
        let dir=try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let source=dir.appendingPathComponent("One.pdf")
        let output=dir.appendingPathComponent("Keep.pdf")
        let earlier=PDFFixture.makeData(pages:[.init(text:[.init("Untouched",at:CGPoint(x:20,y:200))])])
        try PDFFixture.makeData(pages:[.init()]).write(to:source)
        try earlier.write(to:output)
        let job=Task {
            try await PDFOCROrchestrator.shared.makeSearchablePDF(sourceURL:source,outputURL:output,scale:1,recognizer:{_ in []},onProgress:{ progress in
                if progress.currentPage==1 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do { try await job.value; XCTFail("Cancellation ignored at commit") } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf:output),earlier)
    }

    func testRecognitionErrorIsNotAnEmptyPage() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let input = dir.appendingPathComponent("Input.pdf")
        let output = dir.appendingPathComponent("Existing.pdf")
        let earlier = PDFFixture.makeData(pages:[.init(text:[.init("Existing",at:CGPoint(x:45,y:145))])])
        try earlier.write(to:output)
        try PDFFixture.makeData(pages:[.init(), .init(), .init()]).write(to:input)
        for concurrency in [1,3] {
            for scale: CGFloat in [1, .infinity, 1_000_000] {
                do {
                    try await PDFOCROrchestrator.shared.makeSearchablePDF(sourceURL:input,outputURL:output,scale:scale,recognizer:{_ in
                        if scale != 1 { XCTFail("Invalid size reached Vision") }
                        throw CocoaError(.fileReadUnknown)
                    },maxConcurrentPages:concurrency,onProgress:{_ in})
                    XCTFail("Expected export to abort")
                } catch { }
                XCTAssertEqual(try Data(contentsOf:output),earlier)
            }
        }
    }
}
