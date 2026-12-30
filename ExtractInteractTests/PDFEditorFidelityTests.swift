import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// What the live editor keeps hold of: the PDF's own metadata across a round trip, exact advances
/// at any zoom, and refusing to offer a caret where text cannot be read.
@MainActor
final class PDFEditorFidelityTests: XCTestCase {

    // MARK: - Metadata round trip

    /// `NSFont` and `NSColor` cannot express which `/Font` resource drew a run, its exact
    /// fractional size, or the operator its colour used. These attributes carry all of it through
    /// the editor so the write-back can re-use the document's own font instead of inferring one.
    func testPDFMetadataSurvivesOnTheEditorsString() throws {
        let identity = PDFRunFontIdentity(
            resourceName: "TT190", fontSize: 15.984, isBold: false, isItalic: false
        )
        let state = PDFRunTextState(charSpace: 0.3, wordSpace: 0.5, horizScale: 0.9, textRise: 1.5)
        let string = NSMutableAttributedString(string: "Palatino run", attributes: [
            .font: NSFont.systemFont(ofSize: 15.984),
            .pdfFontIdentity: identity,
            .pdfTextState: state,
            .pdfColorSpec: PDFColorSpec.cmyk(0, 0.9, 0.9, 0)
        ])

        let readIdentity = try XCTUnwrap(string.pdfFontIdentity(at: 0))
        XCTAssertEqual(readIdentity.resourceName, "TT190")
        XCTAssertEqual(
            readIdentity.fontSize, 15.984, accuracy: 0.0001,
            "The measured size must survive exactly, not be rounded to 16"
        )

        let readState = try XCTUnwrap(string.pdfTextState(at: 0))
        XCTAssertEqual(readState, state)
        XCTAssertEqual(try XCTUnwrap(string.pdfColorSpec(at: 0)), .cmyk(0, 0.9, 0.9, 0))

        // Out-of-range indices answer nil rather than trapping.
        XCTAssertNil(string.pdfFontIdentity(at: -1))
        XCTAssertNil(string.pdfFontIdentity(at: string.length))
    }

    /// When the user picks a font themselves, the run stops claiming to be the document's own, so
    /// the write-back honours their choice instead of re-using the original resource.
    func testAnExplicitFontChangeDropsTheDocumentsFontIdentity() throws {
        let string = NSMutableAttributedString(string: "abcdef", attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .pdfFontIdentity: PDFRunFontIdentity(
                resourceName: "TT190", fontSize: 15.984, isBold: false, isItalic: false
            ),
            .pdfColorSpec: PDFColorSpec.rgb(1, 0, 0)
        ])

        string.clearPDFFontIdentity(in: NSRange(location: 2, length: 2))

        XCTAssertNotNil(string.pdfFontIdentity(at: 0), "Untouched characters keep their identity")
        XCTAssertNil(string.pdfFontIdentity(at: 2), "The changed characters must give it up")
        XCTAssertNotNil(string.pdfFontIdentity(at: 4))

        // The colour is a separate decision, so changing the font leaves it alone.
        XCTAssertNotNil(string.pdfColorSpec(at: 2))

        string.clearPDFColorSpec(in: NSRange(location: 2, length: 2))
        XCTAssertNil(string.pdfColorSpec(at: 2))
        XCTAssertNotNil(string.pdfColorSpec(at: 0))
    }

    // MARK: - Exact advances

    /// AppKit lays text out with the typeface's natural advances while the PDF uses its own
    /// `/Widths`. Left alone the run is the wrong width, which is what makes text reflow and the
    /// last character wrap. A per-character kern makes the editor's run match the page exactly.
    func testAKernMakesTheEditorsRunAsWideAsThePages() throws {
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 12))
        let text = "Testicular"
        let natural = (text as NSString).size(withAttributes: [.font: font]).width

        // A run the PDF drew 20pt wider than this face would lay it out.
        let widerRun = makeRun(text: text, startX: 100, endX: 100 + natural + 20)
        let kerned = PDFOverlayView.kernedAttributedString(
            text: text, attributes: [.font: font], font: font, run: widerRun, scale: 1.0
        )
        let measured = (kerned.string as NSString).size(
            withAttributes: kerned.attributes(at: 0, effectiveRange: nil)
        ).width
        let kern = try XCTUnwrap(kerned.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat)

        XCTAssertGreaterThan(kern, 0, "A wider run needs positive kerning")
        XCTAssertEqual(
            kern, 20.0 / CGFloat((text as NSString).length - 1), accuracy: 0.001,
            "The correction spreads over all but the last character"
        )
        XCTAssertGreaterThan(measured, natural)

        // The last character carries no kern, so there is no trailing gap.
        let lastIndex = (text as NSString).length - 1
        XCTAssertNil(kerned.attribute(.kern, at: lastIndex, effectiveRange: nil))
    }

    /// A single character has nothing to spread a correction over, and an implausible correction is
    /// refused rather than distorting the line.
    func testAnImplausibleOrUnspreadableCorrectionIsRefused() throws {
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 12))

        let single = makeRun(text: "A", startX: 0, endX: 400)
        let singleResult = PDFOverlayView.kernedAttributedString(
            text: "A", attributes: [.font: font], font: font, run: single, scale: 1.0
        )
        XCTAssertNil(singleResult.attribute(.kern, at: 0, effectiveRange: nil))

        // A run claiming to be hundreds of points wider than the text can plausibly be.
        let absurd = makeRun(text: "AB", startX: 0, endX: 4000)
        let absurdResult = PDFOverlayView.kernedAttributedString(
            text: "AB", attributes: [.font: font], font: font, run: absurd, scale: 1.0
        )
        XCTAssertNil(
            absurdResult.attribute(.kern, at: 0, effectiveRange: nil),
            "A correction larger than the font size means the measurement disagrees with the text"
        )
    }

    /// Newly typed characters must use the typeface's own advances. The width compensation applied
    /// to original characters belongs to those glyphs; inherited it would make the line creep.
    func testNewlyTypedCharactersDoNotInheritTheWidthCompensation() {
        // No character spacing in the run means no kern for new typing at all.
        XCTAssertNil(PDFOverlayView.typingKern(forCharSpace: 0, scale: 1.0))
        XCTAssertNil(PDFOverlayView.typingKern(forCharSpace: 0, scale: 3.0))

        // Real character spacing is carried, and scales with the zoom.
        XCTAssertEqual(try XCTUnwrap(PDFOverlayView.typingKern(forCharSpace: 0.5, scale: 1.0)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(PDFOverlayView.typingKern(forCharSpace: 0.5, scale: 2.0)), 1.0, accuracy: 0.0001)
    }

    // MARK: - Zoom fidelity

    /// Zooming rescales each run's **own** face through its descriptor. The previous version
    /// re-resolved every font by family and traits, so one substitution became permanent: a run
    /// that had fallen back could never recover its real face.
    func testZoomingKeepsEachRunsOwnFaceAndScalesItsKern() throws {
        let view = InlinePDFTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        let storage = try XCTUnwrap(view.textStorage)

        let times = try XCTUnwrap(NSFont(name: "Times New Roman", size: 10))
        let courier = try XCTUnwrap(NSFont(name: "Courier New", size: 20))
        let mixed = NSMutableAttributedString(string: "abc", attributes: [.font: times, .kern: 1.0])
        mixed.append(NSAttributedString(string: "def", attributes: [.font: courier, .kern: 2.0]))
        storage.setAttributedString(mixed)

        view.rescaleRunFonts(by: 2.0)

        let first = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let second = try XCTUnwrap(storage.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)

        XCTAssertEqual(first.familyName, "Times New Roman", "The face must not change")
        XCTAssertEqual(second.familyName, "Courier New", "A second face must not be flattened into the first")
        XCTAssertEqual(first.pointSize, 20, accuracy: 0.01)
        XCTAssertEqual(second.pointSize, 40, accuracy: 0.01)

        // Kern is a length, so it scales too, or the width correction is wrong at every zoom.
        XCTAssertEqual(try XCTUnwrap(storage.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat), 2.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(storage.attribute(.kern, at: 3, effectiveRange: nil) as? CGFloat), 4.0, accuracy: 0.001)
    }

    /// The applied zoom is tracked so a later zoom is a ratio, not a re-derivation.
    func testTheEditorTracksItsAppliedZoom() {
        let view = InlinePDFTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        XCTAssertEqual(view.appliedZoomScale, 1.0, accuracy: 0.001)
        view.applyZoomScale(2.5)
        XCTAssertEqual(view.appliedZoomScale, 2.5, accuracy: 0.001)
        // Below the floor the view clamps, and reports what it actually applied.
        view.applyZoomScale(0.1)
        XCTAssertEqual(view.appliedZoomScale, 0.25, accuracy: 0.001)
    }

    private func makeRun(
        text: String,
        startX: CGFloat,
        endX: CGFloat
    ) -> PDFContentStreamEditor.InspectedTextRun {
        PDFContentStreamEditor.InspectedTextRun(
            text: text,
            pageRect: CGRect(x: startX, y: 100, width: endX - startX, height: 14),
            startBaselinePt: CGPoint(x: startX, y: 100),
            endBaselinePt: CGPoint(x: endX, y: 100),
            fontSize: 12,
            fontFamily: "Helvetica",
            isBold: false,
            isItalic: false,
            color: .black,
            angleRadians: 0,
            renderingMode: 0,
            resourceName: "TT1",
            charSpace: 0,
            wordSpace: 0,
            horizScale: 1,
            textRise: 0,
            colorSpec: .rgb(0, 0, 0),
            editorFont: nil
        )
    }
}
