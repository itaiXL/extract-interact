import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Telling the user which tier an export came from.
///
/// The difference between the file's own pixels, an exact vector re-render and a photograph of
/// the page is invisible once the image is on the clipboard, so the app has to say it. These
/// tests pin down what it says.
@MainActor
final class SourceProvenanceTests: XCTestCase {

    private let figureRect = CGRect(x: 100, y: 60, width: 480, height: 280)

    private func page(_ fixture: PDFFixture.Page) throws -> PDFPage {
        let document = try XCTUnwrap(PDFDocument(data: PDFFixture.makeData(pages: [fixture])))
        return try XCTUnwrap(document.page(at: 0))
    }

    private func figureHotspot(for rect: CGRect, isVector: Bool = false) -> Hotspot {
        let pageSize = PDFFixture.slideSize
        return Hotspot(
            pageIndex: 0,
            x: rect.minX / pageSize.width,
            y: (pageSize.height - rect.maxY) / pageSize.height,
            width: rect.width / pageSize.width,
            height: rect.height / pageSize.height,
            kind: .image,
            isVectorGraphic: isVector
        )
    }

    private func figureHotspot(isVector: Bool = false) -> Hotspot {
        figureHotspot(for: figureRect, isVector: isVector)
    }

    // MARK: - Which tier, and how big

    /// A raster figure reports the authentic tier and the pixel count actually available, which
    /// is the number the user needs in order to know whether it is worth upscaling at all.
    func testARasterFigureReportsAuthenticPixelsAtTheirTrueSize() throws {
        let page = try page(.init(images: [.init(
            image: PDFFixture.photoLikeImage(width: 960, height: 560),
            rect: figureRect
        )]))

        let report = NativePDFExtractor.shared.sourceReport(for: figureHotspot(), on: page)

        XCTAssertEqual(report.tier, .authentic)
        XCTAssertEqual(report.pixelWidth, 960, accuracy: 2)
        XCTAssertEqual(report.pixelHeight, 560, accuracy: 2)
        XCTAssertTrue(
            report.label.hasPrefix("Authentic "),
            "The label leads with the tier: \(report.label)"
        )
        XCTAssertTrue(report.label.contains("×"), "And carries the dimensions: \(report.label)")
    }

    /// A rectangular crop reports what the crop holds, not the whole sheet it was cut from —
    /// otherwise the number would promise pixels the user is not going to get.
    func testACroppedFigureReportsTheCropNotTheWholeSheet() throws {
        // Clipped to the right half, so only half the image's pixels are the figure.
        let rightHalf = CGRect(
            x: figureRect.midX, y: figureRect.minY,
            width: figureRect.width / 2, height: figureRect.height
        )
        let page = try page(.init(images: [.init(
            image: PDFFixture.photoLikeImage(width: 960, height: 560),
            rect: figureRect,
            clipPolygon: [
                CGPoint(x: rightHalf.minX, y: rightHalf.minY),
                CGPoint(x: rightHalf.maxX, y: rightHalf.minY),
                CGPoint(x: rightHalf.maxX, y: rightHalf.maxY),
                CGPoint(x: rightHalf.minX, y: rightHalf.maxY)
            ]
        )]))

        let spot = figureHotspot(for: rightHalf)
        let report = NativePDFExtractor.shared.sourceReport(for: spot, on: page)

        XCTAssertEqual(report.tier, .authentic)
        XCTAssertEqual(
            report.pixelWidth, 480, accuracy: 4,
            "Half the placement is half the pixels"
        )
    }

    /// Two figures on the same page must each report their own embedded dimensions rather than matching by accident.
    func testTwoFiguresOnSamePageReportTheirOwnAuthenticDimensions() throws {
        let leftRect = CGRect(x: 40, y: 80, width: 300, height: 200)
        let rightRect = CGRect(x: 380, y: 80, width: 240, height: 140)
        let page = try page(.init(images: [
            .init(image: PDFFixture.photoLikeImage(width: 600, height: 400), rect: leftRect),
            .init(image: PDFFixture.photoLikeImage(width: 960, height: 560), rect: rightRect)
        ]))

        let leftReport = NativePDFExtractor.shared.sourceReport(for: figureHotspot(for: leftRect), on: page)
        XCTAssertEqual(leftReport.tier, .authentic)
        XCTAssertEqual(leftReport.pixelWidth, 600, accuracy: 2)
        XCTAssertEqual(leftReport.pixelHeight, 400, accuracy: 2)

        let rightReport = NativePDFExtractor.shared.sourceReport(for: figureHotspot(for: rightRect), on: page)
        XCTAssertEqual(rightReport.tier, .authentic)
        XCTAssertEqual(rightReport.pixelWidth, 960, accuracy: 2)
        XCTAssertEqual(rightReport.pixelHeight, 560, accuracy: 2)
    }

    /// A vector figure has no pixel count of its own: it is exact at whatever size it is asked
    /// for, and saying "Vector" is the honest answer.
    func testAVectorFigureReportsTheVectorTier() throws {
        let page = try page(.init(text: [
            .init("A chart label", at: CGPoint(x: 120, y: 200), fontSize: 12)
        ]))

        let report = NativePDFExtractor.shared.sourceReport(
            for: figureHotspot(isVector: true), on: page
        )

        XCTAssertEqual(report.tier, .vector)
        XCTAssertEqual(report.label, "Vector", "No dimensions, because there is no fixed size")
    }

    /// With no single image owning the region, the page has to be rendered, and the report says
    /// so along with the density chosen.
    func testARegionWithNoSingleImageReportsComposite() throws {
        let page = try page(.init(text: [
            .init("Overlapping label", at: CGPoint(x: 120, y: 200), fontSize: 12)
        ]))

        let report = NativePDFExtractor.shared.sourceReport(for: figureHotspot(), on: page)

        XCTAssertEqual(report.tier, .composite)
        XCTAssertGreaterThan(report.pixelWidth, 0, "A render has a chosen size, so it is reported")
        XCTAssertTrue(report.label.hasPrefix("Composite "), report.label)
    }

    // MARK: - The snip's own report

    /// A snip already knows its provenance, so the report just names it and measures the result.
    func testASnipsProvenanceMapsOntoTheSameLabels() throws {
        let image = NSImage(
            cgImage: PDFFixture.photoLikeImage(width: 300, height: 200),
            size: NSSize(width: 100, height: 67)
        )

        let authentic = NativePDFExtractor.shared.sourceReport(
            for: .authenticPixels, image: image
        )
        XCTAssertEqual(authentic.tier, .authentic)
        XCTAssertEqual(authentic.label, "Authentic 300×200")

        let composite = NativePDFExtractor.shared.sourceReport(
            for: .compositeRender, image: image
        )
        XCTAssertEqual(composite.label, "Composite 300×200")

        let vector = NativePDFExtractor.shared.sourceReport(for: .vector, image: image)
        XCTAssertEqual(vector.tier, .vector)
        XCTAssertEqual(vector.label, "Vector", "A vector slice is not described by a pixel count")
    }

    // MARK: - Sharpening stays off

    /// Sharpening is opt-in. On the hard black lines of a diagram it rings exactly where it is
    /// most visible, so it must never be on because nobody turned it off.
    func testUpscaleSharpeningIsOffUnlessAskedFor() {
        let key = "ExtractInteract.UpscaleSharpening"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertFalse(
            PDFOverlayView.upscaleSharpeningEnabled,
            "A fresh install must not sharpen"
        )

        PDFOverlayView.upscaleSharpeningEnabled = true
        XCTAssertTrue(PDFOverlayView.upscaleSharpeningEnabled, "And the choice is remembered")

        PDFOverlayView.upscaleSharpeningEnabled = false
        XCTAssertFalse(PDFOverlayView.upscaleSharpeningEnabled)
    }

    /// The default sharpening amounts stay in the range chosen to sit below visible ringing.
    func testTheSubtleSharpeningDefaultsStayMild() {
        let subtle = PDFImageUpscaler.Sharpening.subtle
        XCTAssertEqual(subtle.radius, 0.8, accuracy: 0.0001)
        XCTAssertEqual(subtle.intensity, 0.3, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(
            subtle.intensity, 0.3,
            "Raising this is what produces halos, so it is pinned"
        )
    }
}

private func XCTAssertEqual(
    _ lhs: Int, _ rhs: Int, accuracy: Int,
    _ message: String = "",
    file: StaticString = #filePath, line: UInt = #line
) {
    XCTAssertLessThanOrEqual(
        abs(lhs - rhs), accuracy,
        message.isEmpty ? "\(lhs) is not within \(accuracy) of \(rhs)" : message,
        file: file, line: line
    )
}
