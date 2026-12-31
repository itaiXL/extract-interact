import XCTest
@testable import ExtractInteract

/// Geometry rules that decide where a hotspot sits on the page and which boxes count as figures.
@MainActor
final class HotspotTests: XCTestCase {

    // MARK: - pdfRect

    func testPdfRectFlipsTheYAxisAndAppliesThePageOrigin() {
        let hotspot = Hotspot(pageIndex: 0, x: 0.25, y: 0.10, width: 0.5, height: 0.2)
        let page = CGRect(x: 10, y: 20, width: 800, height: 600)

        let rect = hotspot.pdfRect(in: page)

        XCTAssertEqual(rect.origin.x, 210, accuracy: 0.001)
        XCTAssertEqual(rect.origin.y, 440, accuracy: 0.001) // 20 + (1 - 0.1 - 0.2) * 600
        XCTAssertEqual(rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(rect.height, 120, accuracy: 0.001)
    }

    func testPdfRectIsClampedToThePage() {
        let hotspot = Hotspot(pageIndex: 0, x: 0.9, y: 0.9, width: 0.3, height: 0.3)
        let page = CGRect(x: 0, y: 0, width: 100, height: 100)

        let rect = hotspot.pdfRect(in: page)

        XCTAssertEqual(rect.minX, 90, accuracy: 0.001)
        XCTAssertEqual(rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(rect.maxX, 100, accuracy: 0.001)
        XCTAssertEqual(rect.maxY, 10, accuracy: 0.001)
    }

    func testNormalizedRectMirrorsTheStoredFields() {
        let hotspot = Hotspot(pageIndex: 3, x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        XCTAssertEqual(hotspot.normalizedRect, CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
    }

    // MARK: - isValidCandidate

    func testAnOrdinaryFigureIsAValidCandidate() {
        XCTAssertTrue(Hotspot.isValidCandidate(CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.3)))
    }

    func testAFullSlideBackgroundIsRejectedUnlessFullBleedIsAllowed() {
        let fullSlide = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertFalse(Hotspot.isValidCandidate(fullSlide))
        XCTAssertTrue(Hotspot.isValidCandidate(fullSlide, allowFullBleed: true))
    }

    func testDecorationsAndNoiseAreRejected() {
        let thinRule = CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.01)
        let tinyIcon = CGRect(x: 0.5, y: 0.5, width: 0.02, height: 0.02)
        let headerBanner = CGRect(x: 0.05, y: 0.0, width: 0.9, height: 0.1)
        let sideColumn = CGRect(x: 0.0, y: 0.0, width: 0.2, height: 1.0)
        let offscreen = CGRect(x: 1.2, y: 0.5, width: 0.2, height: 0.2)

        XCTAssertFalse(Hotspot.isValidCandidate(thinRule), "thin divider rule")
        XCTAssertFalse(Hotspot.isValidCandidate(tinyIcon), "tiny icon")
        XCTAssertFalse(Hotspot.isValidCandidate(headerBanner), "header banner strip")
        XCTAssertFalse(Hotspot.isValidCandidate(sideColumn), "full-height side column")
        XCTAssertFalse(Hotspot.isValidCandidate(offscreen), "off-page artifact")
    }

    // MARK: - mergeBoxes

    func testTouchingSlicesOfOnePictureAreMerged() {
        let top = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.2)
        let bottom = CGRect(x: 0.2, y: 0.4, width: 0.4, height: 0.2)

        let merged = Hotspot.mergeBoxes([top, bottom])

        XCTAssertEqual(merged.count, 1)
        guard let box = merged.first else { return }
        XCTAssertEqual(box.minX, 0.2, accuracy: 0.0001)
        XCTAssertEqual(box.minY, 0.2, accuracy: 0.0001)
        XCTAssertEqual(box.width, 0.4, accuracy: 0.0001)
        XCTAssertEqual(box.height, 0.4, accuracy: 0.0001)
    }

    func testSeparatePicturesStaySeparate() {
        let left = CGRect(x: 0.1, y: 0.3, width: 0.3, height: 0.3)
        let right = CGRect(x: 0.6, y: 0.3, width: 0.3, height: 0.3)
        XCTAssertEqual(Hotspot.mergeBoxes([left, right]).count, 2)
    }

    func testOverlappingPicturesInACollageAreNotMerged() {
        let back = CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3)
        let front = CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3)
        XCTAssertEqual(Hotspot.mergeBoxes([back, front]).count, 2)
    }

    func testFullWidthTiledBackgroundIsDropped() {
        let upperTile = CGRect(x: 0, y: 0.0, width: 1, height: 0.3)
        let lowerTile = CGRect(x: 0, y: 0.3, width: 1, height: 0.3)
        XCTAssertTrue(Hotspot.mergeBoxes([upperTile, lowerTile]).isEmpty)
    }
}
