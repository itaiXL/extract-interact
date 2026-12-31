import AppKit
import XCTest
@testable import ExtractInteract

/// Which files the app will open, and which it has to turn away out loud.
@MainActor
final class OpenableFileTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ data: Data, named name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func testAPDFIsOpenable() throws {
        let url = try write(PDFFixture.makeData(pages: [.init(text: [.init("Slide", at: .zero)])]),
                            named: "lecture.pdf")
        XCTAssertTrue(AppDelegate.isPDF(url))
    }

    /// A PDF saved without an extension used to be turned away as the wrong kind of file.
    func testAPDFWithoutAnExtensionIsStillOpenable() throws {
        let url = try write(PDFFixture.makeData(pages: [.init(text: [.init("Slide", at: .zero)])]),
                            named: "lecture-no-extension")
        XCTAssertTrue(
            AppDelegate.isPDF(url),
            "the file's declared type settles it when the name does not"
        )
    }

    /// A deck used to open an empty window and say nothing at all.
    func testAPresentationIsNotOpenable() throws {
        let url = try write(Data("PK\u{03}\u{04}not really a deck".utf8), named: "lecture.pptx")
        XCTAssertFalse(AppDelegate.isPDF(url))
    }

    func testAFolderIsNotOpenable() throws {
        XCTAssertFalse(AppDelegate.isPDF(folder))
    }

    func testAWebAddressIsNotOpenable() throws {
        XCTAssertFalse(AppDelegate.isPDF(URL(string: "https://example.com/paper.pdf")!))
    }
}
