import AppKit
import XCTest
@testable import ExtractInteract

/// Inferring paragraphs from a page's geometry.
///
/// Every test here is really asking the same question: would a wrong answer cost the user
/// anything? A paragraph wrongly left as separate lines costs nothing — that is Milestone 2's
/// behaviour. A table wrongly merged into a paragraph scrambles the table. So the bias is toward
/// refusing, and most of these tests check that a refusal happens.
final class PDFTextBlockModelTests: XCTestCase {

    /// A line of body text at a given baseline, 12pt, left edge at 60, 300pt wide.
    private func line(
        _ text: String,
        baselineY: CGFloat,
        x: CGFloat = 60,
        width: CGFloat = 300,
        size: CGFloat = 12,
        resource: String? = "TT1",
        decodable: Bool = true,
        paintsInk: Bool = true,
        angle: CGFloat = 0
    ) -> PDFTextBlockModel.Line {
        PDFTextBlockModel.Line(
            text: text,
            rect: CGRect(x: x, y: baselineY - 3, width: width, height: size),
            baseline: CGPoint(x: x, y: baselineY),
            fontSize: size,
            resourceName: resource,
            angleRadians: angle,
            isDecodable: decodable,
            paintsInk: paintsInk
        )
    }

    // MARK: - Grouping what belongs together

    /// Consecutive lines at a consistent leading, same font and size, aligned left, are one
    /// paragraph — and the leading is remembered so a re-emitted line can use the page's own.
    func testConsecutiveBodyLinesFormOneParagraph() throws {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("Testicular tumors are common neoplasms", baselineY: 300),
            line("of older intact male dogs and are often", baselineY: 286),
            line("found incidentally during examination.", baselineY: 272)
        ])

        XCTAssertEqual(blocks.count, 1)
        let block = try XCTUnwrap(blocks.first)
        XCTAssertEqual(block.lines.count, 3)
        XCTAssertEqual(try XCTUnwrap(block.leading), 14, accuracy: 0.01)
        XCTAssertFalse(block.isSingleLine)
        XCTAssertTrue(block.text.contains("\n"))
    }

    /// A paragraph justified on both edges is recognised, because re-breaking one means
    /// re-justifying it rather than leaving ragged lines.
    func testAJustifiedParagraphIsRecognised() throws {
        // Every line but the last spans exactly the same column.
        let blocks = PDFTextBlockModel.blocks(from: [
            line("first line filling the measure", baselineY: 300, width: 300),
            line("second line filling the measure", baselineY: 286, width: 300),
            line("third line filling the measure", baselineY: 272, width: 300),
            line("short last line", baselineY: 258, width: 120)
        ])

        let block = try XCTUnwrap(blocks.first)
        XCTAssertEqual(block.lines.count, 4)
        XCTAssertTrue(block.isJustified, "Both edges line up, so this is set justified")
    }

    /// Ragged-right text is not reported as justified, so it is not needlessly re-justified.
    func testRaggedRightTextIsNotReportedAsJustified() throws {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("a line of some length", baselineY: 300, width: 300),
            line("a noticeably shorter line", baselineY: 286, width: 220),
            line("another length again", baselineY: 272, width: 260)
        ])
        XCTAssertFalse(try XCTUnwrap(blocks.first).isJustified)
    }

    // MARK: - Guard rails: what must never merge

    /// Two columns sit side by side. Merging them would interleave unrelated sentences.
    func testTwoColumnsNeverMerge() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("left column first line", baselineY: 300, x: 60, width: 200),
            line("right column first line", baselineY: 300, x: 320, width: 200),
            line("left column second line", baselineY: 286, x: 60, width: 200),
            line("right column second line", baselineY: 286, x: 320, width: 200)
        ])

        XCTAssertEqual(blocks.count, 2, "Each column is its own paragraph")
        for block in blocks {
            let xs = Set(block.lines.map { $0.rect.minX })
            XCTAssertEqual(xs.count, 1, "A block must not mix columns")
        }
    }

    /// Table cells in a row share a baseline; cells in a column do not overlap horizontally with
    /// their neighbours. Neither may be grouped.
    func testTableCellsNeverMerge() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("Dose", baselineY: 300, x: 60, width: 50),
            line("Route", baselineY: 300, x: 160, width: 50),
            line("10 mg", baselineY: 282, x: 60, width: 50),
            line("oral", baselineY: 282, x: 160, width: 50)
        ])
        XCTAssertEqual(blocks.count, 4, "Every cell stands alone")
    }

    /// Each list item is its own paragraph: joining them would reflow or renumber the list.
    func testBulletAndNumberedItemsStayApart() {
        let bulleted = PDFTextBlockModel.blocks(from: [
            line("• first item", baselineY: 300),
            line("• second item", baselineY: 286),
            line("• third item", baselineY: 272)
        ])
        XCTAssertEqual(bulleted.count, 3)

        let numbered = PDFTextBlockModel.blocks(from: [
            line("1. first item", baselineY: 300),
            line("2. second item", baselineY: 286)
        ])
        XCTAssertEqual(numbered.count, 2)

        // A dash bullet counts, but a hyphenated word continuing a sentence does not.
        XCTAssertTrue(PDFTextBlockModel.startsListItem("- an item"))
        XCTAssertTrue(PDFTextBlockModel.startsListItem("iv) roman item"))
        XCTAssertTrue(PDFTextBlockModel.startsListItem("a) lettered item"))
        XCTAssertFalse(PDFTextBlockModel.startsListItem("non-specific findings"))
        XCTAssertFalse(PDFTextBlockModel.startsListItem("ordinary body text"))
        XCTAssertFalse(PDFTextBlockModel.startsListItem("1.5 mg was given"))
    }

    /// A caption or heading is set at a different size, so it never joins the body text.
    func testACaptionOrHeadingDoesNotJoinTheBody() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("Main Types of Testicular Tumors", baselineY: 300, size: 16),
            line("Sertoli cell tumors are the most", baselineY: 284, size: 12),
            line("frequently reported of the three.", baselineY: 270, size: 12)
        ])

        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first?.lines.count, 1, "The heading stands alone")
        XCTAssertEqual(blocks.last?.lines.count, 2)
    }

    /// Different fonts are different paragraphs, however well the geometry agrees.
    func testLinesInDifferentFontsDoNotMerge() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("set in one face", baselineY: 300, resource: "TT1"),
            line("set in another face", baselineY: 286, resource: "TT2")
        ])
        XCTAssertEqual(blocks.count, 2)
    }

    /// Ink between two lines separates them, whatever their metrics say — a rule, a figure, a box.
    func testInkBetweenTwoLinesSeparatesThem() {
        let lines = [
            line("above the divider", baselineY: 300),
            line("below the divider", baselineY: 286)
        ]
        XCTAssertEqual(PDFTextBlockModel.blocks(from: lines).count, 1, "Without ink these group")

        // The rule has to sit in the gap between the two glyph boxes, not inside one of them:
        // with a 12pt face on a 14pt leading that gap is the 2pt band from 295 to 297.
        let divider = CGRect(x: 55, y: 295.2, width: 310, height: 1.4)
        XCTAssertEqual(
            PDFTextBlockModel.blocks(from: lines, obstacles: [divider]).count, 2,
            "A rule drawn between them means they are not one paragraph"
        )
    }

    /// A wide gap is a paragraph break even when every other rule agrees.
    func testAWideGapEndsTheParagraph() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("first paragraph line one", baselineY: 300),
            line("first paragraph line two", baselineY: 286),
            line("second paragraph after space", baselineY: 240)
        ])
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first?.lines.count, 2)
    }

    /// Inconsistent leading means the lines were not set as one paragraph.
    func testInconsistentLeadingEndsTheParagraph() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("line one", baselineY: 300),
            line("line two", baselineY: 286),   // 14pt leading
            line("line three", baselineY: 266)  // 20pt: not this paragraph
        ])
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first?.lines.count, 2)
    }

    /// Rotated text is not grouped with horizontal text.
    func testRotatedTextDoesNotJoinHorizontalText() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("horizontal line", baselineY: 300),
            line("rotated label", baselineY: 286, angle: .pi / 2)
        ])
        XCTAssertEqual(blocks.count, 2)
    }

    // MARK: - Exclusions

    /// Invisible OCR text paints nothing and is not editable, so it neither joins a paragraph nor
    /// splits one. This is the scanned-page case.
    func testInvisibleOCRTextIsExcludedEntirely() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("real first line", baselineY: 300),
            line("ocr layer text", baselineY: 293, paintsInk: false),
            line("real second line", baselineY: 286)
        ])

        XCTAssertEqual(blocks.count, 1, "The OCR line must not split the paragraph")
        XCTAssertEqual(blocks.first?.lines.count, 2)
        XCTAssertFalse(blocks.first?.text.contains("ocr") ?? true)
    }

    /// Text the engine cannot read back is excluded too: it cannot be edited, so it must not be
    /// drawn into an editable block.
    func testUndecodableTextIsExcluded() {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("readable line", baselineY: 300),
            line("\u{FFFD}\u{FFFD}\u{FFFD}", baselineY: 286, decodable: false)
        ])
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks.first?.lines.count, 1)
    }

    func testEmptyInputProducesNoBlocks() {
        XCTAssertTrue(PDFTextBlockModel.blocks(from: []).isEmpty)
        XCTAssertTrue(PDFTextBlockModel.blocks(from: [line("", baselineY: 300)]).isEmpty)
    }

    // MARK: - Picking a block

    /// Clicking inside a line selects its paragraph; clicking in the space between paragraphs
    /// selects neither, so a stray click does not open an editor.
    func testClickingSelectsTheParagraphUnderThePoint() throws {
        let blocks = PDFTextBlockModel.blocks(from: [
            line("first paragraph line one", baselineY: 300),
            line("first paragraph line two", baselineY: 286),
            line("second paragraph", baselineY: 200)
        ])
        XCTAssertEqual(blocks.count, 2)

        let insideFirst = try XCTUnwrap(PDFTextBlockModel.block(at: CGPoint(x: 100, y: 300), in: blocks))
        XCTAssertEqual(insideFirst.lines.count, 2)

        let insideSecond = try XCTUnwrap(PDFTextBlockModel.block(at: CGPoint(x: 100, y: 200), in: blocks))
        XCTAssertEqual(insideSecond.lines.count, 1)

        XCTAssertNil(
            PDFTextBlockModel.block(at: CGPoint(x: 100, y: 250), in: blocks),
            "A point in the gap between paragraphs belongs to neither"
        )
        XCTAssertNil(PDFTextBlockModel.block(at: CGPoint(x: 1000, y: 300), in: blocks))
    }

    // MARK: - The refusal rules, read one at a time

    func testEachRefusalReasonIsReportedOnItsOwn() throws {
        let rules = PDFTextBlockModel.Rules()
        let base = line("body text line", baselineY: 300)

        func reason(_ candidate: PDFTextBlockModel.Line, leading: CGFloat? = nil) -> String? {
            PDFTextBlockModel.refusalReason(
                joining: candidate,
                to: base,
                gap: base.baseline.y - candidate.baseline.y,
                establishedLeading: leading,
                obstacles: [],
                rules: rules
            )
        }

        XCTAssertNil(reason(line("next line", baselineY: 286)), "A plain following line joins")
        XCTAssertNotNil(reason(line("same row", baselineY: 300, x: 400)))
        XCTAssertNotNil(reason(line("above", baselineY: 320)))
        XCTAssertNotNil(reason(line("bigger", baselineY: 286, size: 20)))
        XCTAssertNotNil(reason(line("other font", baselineY: 286, resource: "TT9")))
        XCTAssertNotNil(reason(line("far right", baselineY: 286, x: 500)))
        XCTAssertNotNil(reason(line("• item", baselineY: 286)))
        XCTAssertNotNil(reason(line("tilted", baselineY: 286, angle: 0.3)))
        XCTAssertNotNil(
            reason(line("wrong leading", baselineY: 266), leading: 14),
            "A 34pt gap in a 14pt-leaded paragraph is a break"
        )
    }
}
