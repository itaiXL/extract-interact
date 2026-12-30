import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class IndependentAuditTests: XCTestCase {
    func testProtectedPDFTextIsNotPersistedOrServedWithoutPassword() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("synthetic-protected.pdf")
        let cache = folder.appendingPathComponent("index-cache", isDirectory: true)
        let pages = [PDFFixture.Page(text: [.init("Synthetic confidential marker", at: CGPoint(x: 60, y: 300))])]
        try PDFFixture.protectedData(pages: pages, userPassword: "synthetic-password").write(to: url)
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: url)).isLocked)
        let initiallyLocked = await PDFSearchIndex.build(url: url, password: nil, cacheFolder: cache)
        XCTAssertNil(initiallyLocked, "A locked document should not produce an index")
        let unlocked = await PDFSearchIndex.build(url: url, password: "synthetic-password", cacheFolder: cache)
        XCTAssertTrue(try XCTUnwrap(unlocked).rawTexts.joined().contains("confidential marker"))
        for _ in 0..<30 {
            if PDFSearchIndex.loadFromCache(url: url, cacheFolder: cache) != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(PDFSearchIndex.loadFromCache(url: url, cacheFolder: cache),
                     "Password-protected text must not be stored in a readable cache")
        let stillLocked = await PDFSearchIndex.build(url: url, password: nil, cacheFolder: cache)
        XCTAssertNil(stillLocked, "A prior successful unlock must not allow future indexing without the password")
    }

    func testAnnotationSnapshotPreservesBezierInkCurve() throws {
        let original = PDFAnnotation(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), forType: .ink, withProperties: nil)
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 10, y: 10))
        path.curve(to: CGPoint(x: 90, y: 10), controlPoint1: CGPoint(x: 20, y: 90), controlPoint2: CGPoint(x: 80, y: 90))
        original.add(path)
        let before = try XCTUnwrap(original.paths?.first)
        XCTAssertEqual(before.element(at: 1), .cubicCurveTo, "Fixture should contain a real curve")
        let snapshot = try XCTUnwrap(PDFDocumentSaver.AnnotationSnapshot.capture(from: original))
        let reconstructed = snapshot.makePDFAnnotation()
        let after = try XCTUnwrap(reconstructed.paths?.first)
        XCTAssertEqual(after.element(at: 1), before.element(at: 1),
                       "Snapshot-based saving must preserve the curve instead of converting it to a straight line")
        XCTAssertEqual(after.bounds, before.bounds, "Ink geometry must survive snapshot reconstruction")
    }
}
