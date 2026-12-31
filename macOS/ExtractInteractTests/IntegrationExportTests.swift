import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class IntegrationExportTests: XCTestCase {
    func testCancellationPreservesPreexistingExportDirectory() async throws {
        let fm = FileManager.default
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? fm.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Notes.pdf")
        try PDFFixture.makeData(pages:[.init()]).write(to:url)
        let prior = folder.appendingPathComponent("Notes_extracted_images")
        try fm.createDirectory(at:prior,withIntermediateDirectories:false)
        let marker = prior.appendingPathComponent("Synthetic.txt")
        let sentinel = Data("keep previous study materials".utf8)
        try sentinel.write(to:marker)
        let export = Task {
            try await NativePDFExtractor.shared.exportAllNativeImages(from:url,destinationDir:folder) { _, status in
                if status.hasPrefix("Processed page") { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await export.value; XCTFail("Cancellation ignored") } catch is CancellationError {}
        XCTAssertEqual(try? Data(contentsOf:marker),sentinel)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:folder.path).sorted(),["Notes.pdf","Notes_extracted_images"])
    }

    func testRepeatedExportsPreservePreviousPNGAndReturnFreshURLs() async throws {
        for count in [1,2] {
            let fm = FileManager.default
            let folder = try PDFFixture.makeTemporaryFolder()
            defer { try? fm.removeItem(at:folder) }
            let url = folder.appendingPathComponent("Lecture.pdf")
            let rect = CGRect(x:160,y:80,width:240,height:160)
            let page = PDFFixture.Page(images:[.init(image:PDFFixture.photoLikeImage(),rect:rect)])
            let doc = PDFFixture.makeInteractiveDocument(pages:Array(repeating:page,count:count))
            XCTAssertTrue(doc.write(to:url))
            let prior = folder.appendingPathComponent("Lecture_extracted_images")
            try fm.createDirectory(at:prior,withIntermediateDirectories:false)
            let marker = prior.appendingPathComponent("img_p01_001.png")
            let sentinel = Data("synthetic prior version".utf8)
            try sentinel.write(to:marker)
            do {
                let result = try await NativePDFExtractor.shared.exportAllNativeImages(from:url,destinationDir:folder)
                XCTAssertEqual(result.outputDirectory.lastPathComponent,"Lecture_extracted_images 2")
                XCTAssertEqual(result.imageURLs.count,count)
                for file in result.imageURLs {
                    XCTAssertEqual(file.deletingLastPathComponent().path,result.outputDirectory.path)
                    XCTAssertTrue(try Data(contentsOf:file).starts(with:[137,80,78,71]))
                }
            } catch { XCTFail("Export failed on collision: \(error)") }
            XCTAssertEqual(try? Data(contentsOf:marker),sentinel)
        }
    }
}
