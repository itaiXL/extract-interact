import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class WindowLifecycleAndLeakTests: XCTestCase {

    func testViewerDocumentModelDoesNotStronglyRetainPrimaryPDFView() {
        let model = ViewerDocumentModel(
            url: URL(fileURLWithPath: "/tmp/nonexistent-leak-check.pdf"),
            importedFrom: nil
        )
        weak var weakView: CustomPDFView?
        autoreleasepool {
            let pdfView = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            weakView = pdfView
            model.primaryPDFView = pdfView
            XCTAssertNotNil(weakView)
            XCTAssertNotNil(model.primaryPDFView)
        }
        XCTAssertNil(weakView, "ViewerDocumentModel.primaryPDFView must remain weak so closed viewer windows release cleanly")
        XCTAssertNil(model.primaryPDFView)
    }

    func testWindowManagerRejectsNonPDFExtensionAndHeader() throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let txt = folder.appendingPathComponent("notes.txt")
        try Data("plain text notes".utf8).write(to: txt)
        XCTAssertFalse(PDFFileIdentifier.isPDF(txt))

        // Calling openViewer on a non-PDF should no-op safely without crashing or mutating state.
        PDFDocumentWindowManager.shared.openViewer(for: txt)
    }
}
