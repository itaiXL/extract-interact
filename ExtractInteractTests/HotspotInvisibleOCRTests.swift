import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Invisible OCR text, and keeping old hotspot caches readable.
///
/// A scanned page carries a text layer drawn in rendering mode 3, which paints nothing. Those
/// boxes are small, so they used to win the smallest-element tie-break in hit-testing and steal
/// clicks from the figure underneath — on a scanned page, the only thing on it worth clicking.
final class HotspotInvisibleOCRTests: XCTestCase {

    // MARK: - Reading the rendering mode

    /// Mode 3 text is recognised as painting nothing, and ordinary text as painting.
    func testTheScannerSeparatesInvisibleTextFromVisibleText() throws {
        let data = PDFFixture.makeData(pages: [.init(text: [
            .init("Visible caption", at: CGPoint(x: 60, y: 400), fontSize: 14),
            .init("ocr layer text", at: CGPoint(x: 60, y: 200), fontSize: 14, renderingMode: .invisible)
        ])])
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        let pageRef = try XCTUnwrap(page.pageRef)

        let scanner = PDFImageScanner()
        _ = scanner.scan(pageRef: pageRef)
        let shown = scanner.textBaselines

        XCTAssertFalse(shown.isEmpty, "Both strings must be recorded")
        XCTAssertTrue(shown.contains { $0.paintsInk }, "The caption paints")
        XCTAssertTrue(shown.contains { !$0.paintsInk }, "The OCR layer does not")

        // And they are told apart by where they sit, not merely counted.
        let high = shown.filter { $0.point.y > 300 }
        let low = shown.filter { $0.point.y < 300 }
        XCTAssertTrue(high.allSatisfy(\.paintsInk), "The visible caption is the higher one")
        XCTAssertTrue(low.allSatisfy { !$0.paintsInk }, "The invisible layer is the lower one")
    }

    /// A text hotspot built over an invisible layer is flagged; a real caption is not.
    func testTextHotspotsCarryTheInvisibleOCRFlag() throws {
        let data = PDFFixture.makeData(pages: [.init(text: [
            .init("Visible caption text here", at: CGPoint(x: 60, y: 400), fontSize: 14),
            .init("invisible scanner layer", at: CGPoint(x: 60, y: 200), fontSize: 14, renderingMode: .invisible)
        ])])
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))

        let spots = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
        XCTAssertFalse(spots.isEmpty, "Both lines are still selectable text, so both get hotspots")

        let visible = spots.filter { !$0.isInvisibleOCR }
        let invisible = spots.filter { $0.isInvisibleOCR }

        XCTAssertTrue(
            visible.contains { ($0.text ?? "").contains("Visible caption") },
            "A caption that paints ink must not be flagged"
        )
        XCTAssertTrue(
            invisible.contains { ($0.text ?? "").contains("invisible scanner layer") },
            "A mode-3 line must be flagged as an invisible OCR layer"
        )
    }

    /// A page with no invisible text flags nothing, so ordinary documents are untouched.
    func testAnOrdinaryPageFlagsNothing() throws {
        let data = PDFFixture.makeData(pages: [.init(text: [
            .init("A heading on the slide", at: CGPoint(x: 60, y: 400), fontSize: 18),
            .init("Some body text below it", at: CGPoint(x: 60, y: 340), fontSize: 12)
        ])])
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))

        let spots = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: 0)
        XCTAssertFalse(spots.isEmpty)
        XCTAssertTrue(
            spots.allSatisfy { !$0.isInvisibleOCR },
            "Nothing on an ordinary page is an OCR layer"
        )
    }

    // MARK: - Codable compatibility

    /// The field has to be optional on the wire. Hotspot caches on disk were written before it
    /// existed, and a cache that fails to decode is a page that silently loses its figures.
    func testLegacyCachedHotspotJSONWithoutTheNewKeyStillDecodes() throws {
        // Exactly the shape the old encoder produced: no `isInvisibleOCR` anywhere.
        let legacy = """
        {
            "id": "7B1E6A2C-19F4-4E2B-9A77-2C8D4F0B1A33",
            "pageIndex": 163,
            "x": 0.1,
            "y": 0.2,
            "width": 0.5,
            "height": 0.4,
            "kind": "image",
            "imageName": "Im88",
            "drawIndex": 7,
            "isVectorGraphic": false
        }
        """
        let decoded = try JSONDecoder().decode(Hotspot.self, from: Data(legacy.utf8))

        XCTAssertEqual(decoded.pageIndex, 163)
        XCTAssertEqual(decoded.imageName, "Im88")
        XCTAssertEqual(decoded.drawIndex, 7)
        XCTAssertFalse(
            decoded.isInvisibleOCR,
            "An old cache knew nothing about invisibility, which is the same as not invisible"
        )
    }

    /// A whole legacy array decodes, since that is how caches are actually stored.
    func testALegacyCachedArrayDecodes() throws {
        let legacy = """
        [
            {"id":"7B1E6A2C-19F4-4E2B-9A77-2C8D4F0B1A33","pageIndex":0,"x":0,"y":0,
             "width":0.5,"height":0.5,"kind":"image"},
            {"id":"9C2F7B3D-28E5-4F3C-8B66-3D9E5A1C2B44","pageIndex":1,"x":0.1,"y":0.1,
             "width":0.2,"height":0.1,"kind":"text","text":"A caption"}
        ]
        """
        let decoded = try JSONDecoder().decode([Hotspot].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertTrue(decoded.allSatisfy { !$0.isInvisibleOCR })
    }

    /// And the flag survives a round trip, so a cache written now reads back correctly.
    func testTheFlagRoundTripsThroughJSON() throws {
        let spot = Hotspot(
            pageIndex: 188, x: 0.1, y: 0.1, width: 0.3, height: 0.05,
            kind: .text, text: "ocr", isInvisibleOCR: true
        )
        let encoded = try JSONEncoder().encode(spot)
        let decoded = try JSONDecoder().decode(Hotspot.self, from: encoded)

        XCTAssertTrue(decoded.isInvisibleOCR)
        XCTAssertEqual(decoded, spot, "A round trip must not change anything else either")
    }

    /// Encoding must actually write the key, or the flag would be lost on every save.
    func testEncodingWritesTheKey() throws {
        let spot = Hotspot(
            pageIndex: 0, x: 0, y: 0, width: 0.2, height: 0.1,
            kind: .text, isInvisibleOCR: true
        )
        let json = try XCTUnwrap(String(data: try JSONEncoder().encode(spot), encoding: .utf8))
        XCTAssertTrue(json.contains("isInvisibleOCR"), "The flag has to be persisted")
    }
}
