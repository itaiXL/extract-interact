import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

/// Deciding, per character, which font can draw it and what bytes produce it — the part that
/// stops edited text being rewritten in the wrong typeface or, worse, as `.notdef` boxes.
@MainActor
final class PDFFontEncoderTests: XCTestCase {

    // MARK: - Inverting /ToUnicode (T-5)

    /// A `/ToUnicode` value can be several characters, so the inverse keys on the whole string.
    /// That is what lets a ligature be written back as the single code that produces it.
    func testTheInverseMapKeysOnWholeStringsSoLigaturesInvert() {
        let forward: [Int: String] = [0x01: "f", 0x02: "i", 0x03: "ffi", 0x04: "fl"]
        let inverse = PDFFontEncoder.inverseToUnicode(forward)

        XCTAssertEqual(inverse["ffi"], 0x03)
        XCTAssertEqual(inverse["fl"], 0x04)
        XCTAssertEqual(inverse["f"], 0x01)
    }

    /// When several codes produce the same text the lowest wins, so the result is deterministic.
    func testTheLowestCodeWinsWhenSeveralProduceTheSameText() {
        let forward: [Int: String] = [0x41: "A", 0x20: "A", 0x80: "A"]
        XCTAssertEqual(PDFFontEncoder.inverseToUnicode(forward)["A"], 0x20)
    }

    /// A code the original run actually used is the most faithful choice, so it overrides the
    /// lowest-code rule. This is what keeps unchanged characters byte-identical.
    func testACodeTheOriginalRunUsedOverridesTheLowestCode() {
        let forward: [Int: String] = [0x41: "A", 0x20: "A"]
        let inverse = PDFFontEncoder.inverseToUnicode(forward, preferringCodesUsedIn: [0x41])
        XCTAssertEqual(inverse["A"], 0x41, "The code the document already used must win")
    }

    // MARK: - Encoding

    private func coverage(
        _ forward: [Int: String],
        bytes: Int = 1,
        drawable: CharacterSet? = nil
    ) -> PDFFontEncoder.Coverage {
        PDFFontEncoder.Coverage(
            codeByteLength: bytes,
            codeForText: PDFFontEncoder.inverseToUnicode(forward),
            codedWidths: Set(forward.keys),
            drawableCharacters: drawable
        )
    }

    /// Longest match first, so a ligature entry is preferred over separate characters.
    func testEncodingPrefersTheLongestAvailableMatch() throws {
        let cov = coverage([0x01: "f", 0x02: "i", 0x03: "ffi"])
        XCTAssertEqual(try XCTUnwrap(PDFFontEncoder.encode("ffi", with: cov)), [0x03])
        XCTAssertEqual(try XCTUnwrap(PDFFontEncoder.encode("fi", with: cov)), [0x01, 0x02])
    }

    /// Two-byte codes are written big-endian, as Identity-H requires.
    func testTwoByteCodesAreWrittenBigEndian() throws {
        let cov = coverage([0x0003: " ", 0x004C: "i", 0x0056: "s"], bytes: 2)
        let encoded = try XCTUnwrap(PDFFontEncoder.encode("is ", with: cov))
        XCTAssertEqual(encoded, [0x00, 0x4C, 0x00, 0x56, 0x00, 0x03])
    }

    /// Encoding refuses rather than substituting when a character has no code at all.
    func testEncodingRefusesACharacterTheFontCannotExpress() {
        let cov = coverage([0x41: "A"])
        XCTAssertNil(PDFFontEncoder.encode("AB", with: cov))
        XCTAssertNil(PDFFontEncoder.encode("α", with: cov))
    }

    /// M2-6: subsetting strips the outlines a font never used, so a code can exist for a glyph
    /// that cannot be drawn. Emitting against it is what produces a tofu box, so presence is
    /// tested against the program itself whenever the program could be opened.
    func testAGlyphStrippedBySubsettingIsNeverConsideredRenderable() {
        // The font declares codes for A and B, but can only draw A.
        let declared: [Int: String] = [0x41: "A", 0x42: "B"]
        let onlyA = CharacterSet(charactersIn: "A")
        let cov = coverage(declared, drawable: onlyA)

        XCTAssertTrue(PDFFontEncoder.canRender("A", with: cov))
        XCTAssertFalse(
            PDFFontEncoder.canRender("B", with: cov),
            "B encodes but its outline was stripped, so it must not be emitted against this subset"
        )
        XCTAssertFalse(PDFFontEncoder.canRender("AB", with: cov))

        // Without an openable program the declared tables are the only evidence, so they are trusted.
        let noProgram = coverage(declared, drawable: nil)
        XCTAssertTrue(PDFFontEncoder.canRender("B", with: noProgram))
    }

    /// A space is routinely missing from a subset's character set yet still positions correctly,
    /// so it must not be treated as an absent glyph.
    func testASpaceIsNotTreatedAsAMissingGlyph() {
        let cov = coverage([0x20: " ", 0x41: "A"], drawable: CharacterSet(charactersIn: "A"))
        XCTAssertTrue(PDFFontEncoder.canRender("A A", with: cov))
    }

    // MARK: - WinAnsi

    func testWinAnsiExpressibilityAndRoundTrip() throws {
        XCTAssertTrue(PDFFontEncoder.isWinAnsiExpressible("Hello, world."))
        XCTAssertTrue(PDFFontEncoder.isWinAnsiExpressible("café — \u{201C}quoted\u{201D}"))
        XCTAssertFalse(PDFFontEncoder.isWinAnsiExpressible("α"))
        XCTAssertFalse(PDFFontEncoder.isWinAnsiExpressible("→"))
        XCTAssertFalse(PDFFontEncoder.isWinAnsiExpressible("שלום"))

        // The C1 window is where WinAnsi differs from Latin-1, so it round-trips both ways.
        let euro = try XCTUnwrap(Unicode.Scalar(0x20AC))
        XCTAssertEqual(PDFFontEncoder.winAnsiCode(for: euro), 0x80)
        XCTAssertEqual(PDFFontEncoder.winAnsiScalar(for: 0x80), euro)
        let emDash = try XCTUnwrap(Unicode.Scalar(0x2014))
        XCTAssertEqual(PDFFontEncoder.winAnsiCode(for: emDash), 0x97)
        XCTAssertEqual(PDFFontEncoder.winAnsiScalar(for: 0x97), emDash)
    }

    // MARK: - The strategy ladder (T-4)

    /// Characters the document's own font can draw stay in it; this is the common case and must
    /// add nothing to `/Resources`.
    func testCharactersTheOriginalFontCanDrawStayInIt() {
        let cov = coverage([0x41: "A", 0x42: "B"], drawable: CharacterSet(charactersIn: "AB"))
        let segments = PDFFontEncoder.segments(
            for: "AB", originalResource: "TT190", coverage: cov, substituteName: "Palatino-Roman"
        )
        XCTAssertEqual(segments, [.init(text: "AB", strategy: .originalResource(name: "TT190"))])
    }

    /// A run is split at character level, so one missing character does not move the rest of the
    /// line out of the document's own font.
    func testARunSplitsAtCharacterLevelAroundAMissingGlyph() {
        let cov = coverage([0x41: "A", 0x42: "B", 0x43: "C"], drawable: CharacterSet(charactersIn: "AC"))
        let segments = PDFFontEncoder.segments(
            for: "ABC", originalResource: "TT190", coverage: cov, substituteName: "Palatino-Roman"
        )
        XCTAssertEqual(segments, [
            .init(text: "A", strategy: .originalResource(name: "TT190")),
            .init(text: "B", strategy: .unembeddedTrueType(postScriptName: "Palatino-Roman")),
            .init(text: "C", strategy: .originalResource(name: "TT190"))
        ])
    }

    /// A sibling subset of the same face elsewhere in the document is preferred over substituting,
    /// because its font object already exists in the file.
    func testASiblingResourceIsPreferredOverSubstituting() {
        let cov = coverage([0x41: "A"], drawable: CharacterSet(charactersIn: "A"))
        let segments = PDFFontEncoder.segments(
            for: "B",
            originalResource: "TT190",
            coverage: cov,
            siblingLookup: { $0 == "B" ? (name: "TT42", objectNumber: 77) : nil },
            substituteName: "Palatino-Roman"
        )
        XCTAssertEqual(
            segments,
            [.init(text: "B", strategy: .siblingResource(name: "TT42", objectNumber: 77))]
        )
    }

    /// Outside WinAnsi there is no simple font that can carry the text, so it goes to outlines
    /// paired with an invisible searchable twin rather than being mangled into Standard-14.
    func testNonWinAnsiCharactersGoToOutlinesRatherThanStandard14() {
        let segments = PDFFontEncoder.segments(
            for: "α→", originalResource: nil, coverage: nil, substituteName: "Helvetica"
        )
        XCTAssertEqual(segments, [.init(text: "α→", strategy: .vectorOutlines)])
    }

    /// With nothing else available, Standard-14 is the last resort — not the first answer.
    func testStandard14IsOnlyTheLastResort() {
        let segments = PDFFontEncoder.segments(
            for: "Hi", originalResource: nil, coverage: nil, substituteName: nil
        )
        XCTAssertEqual(segments, [.init(text: "Hi", strategy: .standard14)])
    }

    // MARK: - Type 0 spacing (T-5)

    /// M2-8: word spacing applies only to a single-byte code 32. PDF 32000-1 §9.3.3 forbids it for
    /// byte 32 inside a multi-byte code, so `Tw` must be written as zero for a two-byte font.
    func testWordSpacingIsNeverWrittenForATwoByteFont() {
        XCTAssertEqual(PDFFontEncoder.wordSpacingToEmit(requested: 2.5, codeByteLength: 1), 2.5)
        XCTAssertEqual(
            PDFFontEncoder.wordSpacingToEmit(requested: 2.5, codeByteLength: 2), 0,
            "Tw has no effect on a two-byte code and must not be emitted"
        )
    }

    /// The spacing a two-byte font cannot express with `Tw` is carried by a `TJ` adjustment
    /// instead. A positive `TJ` number moves the next glyph left, so the sign is inverted.
    func testWordSpacingBecomesATJAdjustmentForTwoByteFonts() {
        let adjustment = PDFFontEncoder.wordSpacingAsTJAdjustment(2.0, fontSize: 10)
        XCTAssertEqual(adjustment, -200, accuracy: 0.001, "2pt at 10pt em is 0.2 em, written as -200")
        XCTAssertEqual(PDFFontEncoder.wordSpacingAsTJAdjustment(0, fontSize: 10), 0)
        XCTAssertEqual(PDFFontEncoder.wordSpacingAsTJAdjustment(2.0, fontSize: 0), 0)
    }

    // MARK: - Strategy 3: unembedded /TrueType (M2-5)

    /// The substitute is written unembedded with accurate metrics. Embedding is deliberately not
    /// attempted: macOS ships faces as `.ttc` collections and a raw `.ttc` is not a valid
    /// `/FontFile2`, so embedding one would produce a file that renders nowhere.
    func testTheSubstituteFontIsWrittenUnembeddedWithRealMetrics() throws {
        let font = try XCTUnwrap(NSFont(name: "Times New Roman", size: 12))
        let spec = try XCTUnwrap(PDFFontEncoder.unembeddedTrueTypeFont(for: font))

        XCTAssertEqual(spec.postScriptName, CTFontCopyPostScriptName(font as CTFont) as String)
        XCTAssertTrue(spec.fontDictionary.contains("/Subtype /TrueType"))
        XCTAssertTrue(spec.fontDictionary.contains("/BaseFont /\(spec.postScriptName)"))
        XCTAssertTrue(spec.fontDictionary.contains("/Encoding /WinAnsiEncoding"))
        XCTAssertFalse(
            spec.descriptorDictionary.contains("FontFile"),
            "No font program may be embedded for a system face"
        )

        // Widths cover the WinAnsi range and are real measurements in 1/1000 em.
        XCTAssertEqual(spec.firstChar, 32)
        XCTAssertEqual(spec.widths.count, 224)
        let capitalM = spec.widths[Int(Character("M").asciiValue!) - 32]
        let lowercaseI = spec.widths[Int(Character("i").asciiValue!) - 32]
        XCTAssertGreaterThan(capitalM, lowercaseI, "An M must measure wider than an i")
        XCTAssertGreaterThan(capitalM, 500)

        // The descriptor carries the metrics a viewer needs to substitute sensibly.
        for key in ["/Ascent", "/Descent", "/CapHeight", "/FontBBox", "/Flags", "/ItalicAngle"] {
            XCTAssertTrue(spec.descriptorDictionary.contains(key), "Descriptor must carry \(key)")
        }
    }

    /// The emitted text stays selectable and searchable because a `/ToUnicode` CMap accompanies it.
    func testTheSubstituteFontCarriesAToUnicodeCMap() throws {
        let font = try XCTUnwrap(NSFont(name: "Helvetica", size: 12))
        let spec = try XCTUnwrap(PDFFontEncoder.unembeddedTrueTypeFont(for: font))
        let cmap = spec.toUnicodeCMap

        XCTAssertTrue(cmap.contains("begincmap"))
        XCTAssertTrue(cmap.contains("endcmap"))
        XCTAssertTrue(cmap.contains("beginbfchar"))
        XCTAssertTrue(cmap.contains("<41> <0041>"), "A must map to U+0041")
        XCTAssertTrue(cmap.contains("<80> <20AC>"), "WinAnsi 0x80 is the euro sign")

        // The spec caps a bfchar block at 100 entries, so the map is written in blocks.
        let blocks = cmap.components(separatedBy: "beginbfchar").count - 1
        XCTAssertGreaterThan(blocks, 1)
        for block in cmap.components(separatedBy: "beginbfchar").dropFirst() {
            let count = block.components(separatedBy: "endbfchar").first?
                .split(separator: "\n").filter { $0.contains("<") }.count ?? 0
            XCTAssertLessThanOrEqual(count, 100, "A bfchar block may hold at most 100 entries")
        }
    }
}
