import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

/// Working out which typeface a PDF font really is, so editing text does not substitute Helvetica
/// for everything.
@MainActor
final class PDFFontResolverTests: XCTestCase {

    // MARK: - T-1: embedded font programs

    /// Which stream carries the program says up front whether CoreText can read it, so the routing
    /// is decided from `/Subtype` rather than discovered by failing.
    func testFontFile3SubtypeDecidesWhetherTheProgramIsReadable() {
        XCTAssertEqual(PDFFontResolver.embeddedKindForFontFile3(subtype: "OpenType"), .openType)
        XCTAssertEqual(PDFFontResolver.embeddedKindForFontFile3(subtype: "Type1C"), .bareCFF)
        XCTAssertEqual(PDFFontResolver.embeddedKindForFontFile3(subtype: "CIDFontType0C"), .bareCFF)
        XCTAssertEqual(
            PDFFontResolver.embeddedKindForFontFile3(subtype: nil), .bareCFF,
            "An unlabelled /FontFile3 must not be claimed as a readable typeface"
        )
    }

    /// Bare CFF and Type 1 are not sfnt containers, so they report unsupported rather than being
    /// handed to CoreText. This degrades the preview only; the write-back still uses the original.
    func testBareCFFAndType1DegradeWithoutBeingParsed() {
        let bytes = Data([0x01, 0x00, 0x04, 0x01, 0x00, 0x01, 0x01, 0x01])

        guard case .unsupported(let cffKind) = PDFFontResolver.loadEmbeddedProgram(bytes, kind: .bareCFF) else {
            return XCTFail("Bare CFF must report unsupported")
        }
        XCTAssertEqual(cffKind, .bareCFF)

        guard case .unsupported(let type1Kind) = PDFFontResolver.loadEmbeddedProgram(bytes, kind: .type1) else {
            return XCTFail("Type 1 must report unsupported")
        }
        XCTAssertEqual(type1Kind, .type1)
    }

    /// An sfnt CoreText cannot open reports as stripped rather than pretending to have loaded.
    func testAnUnreadableSfntReportsStrippedRatherThanLoaded() {
        let notAFont = Data(repeating: 0x7F, count: 512)
        guard case .unsupported(let kind) = PDFFontResolver.loadEmbeddedProgram(notAFont, kind: .trueType) else {
            return XCTFail("Garbage must not be reported as a loaded typeface")
        }
        XCTAssertEqual(kind, .strippedTrueType)
        XCTAssertNil(PDFFontResolver.loadEmbeddedProgram(notAFont, kind: .trueType).descriptor)
    }

    /// A loaded program carries a cascade to its trait-matched stand-in, so a character missing
    /// from a subset is drawn by the same face the write-back will choose for it.
    func testALoadedProgramCarriesACascadeToItsStandIn() throws {
        let base = CTFontDescriptorCreateWithNameAndSize("Helvetica" as CFString, 12)
        let fallback = try XCTUnwrap(NSFont(name: "Times New Roman", size: 12)).fontDescriptor

        let cascaded = PDFFontResolver.descriptorWithCascade(base, fallback: fallback)
        let attribute = CTFontDescriptorCopyAttribute(cascaded, kCTFontCascadeListAttribute)
        let list = try XCTUnwrap(attribute as? [NSFontDescriptor])

        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.postscriptName, fallback.postscriptName)

        // With nothing to fall back to, the descriptor is returned untouched.
        let untouched = PDFFontResolver.descriptorWithCascade(base, fallback: nil)
        XCTAssertNil(CTFontDescriptorCopyAttribute(untouched, kCTFontCascadeListAttribute))
    }

    /// With no program at all, the resolver still produces a usable face from the traits.
    func testAFontWithNoEmbeddedProgramStillResolvesToAFace() throws {
        let traits = PDFFontResolver.Traits(baseFont: "PalatinoLinotype-Roman", flags: 1 << 1)
        let font = try XCTUnwrap(PDFFontResolver.editorFont(embedded: .absent, traits: traits, size: 15.984))
        XCTAssertEqual(font.pointSize, 15.984, accuracy: 0.001, "The measured size must survive")
        XCTAssertFalse(font.familyName?.contains("Helvetica") ?? true, "Palatino must not become Helvetica")
    }

    // MARK: - T-3: the trait-matched fallback matcher

    /// Stage 1: the families Office documents actually use map onto what macOS ships, including the
    /// ones macOS has no equivalent for.
    func testWindowsFamiliesMapOntoInstalledFaces() {
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "PalatinoLinotype-Roman"), "Palatino")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "Cambria-Bold"), "Georgia")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "TwCenMT-Regular"), "Futura")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "CenturyGothic"), "Avenir Next")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "Consolas"), "Menlo")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "Tahoma"), "Verdana")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "Calibri-Light"), "Helvetica Neue")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "Aptos"), "Helvetica Neue")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "SegoeUI"), "Helvetica Neue")
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "ArialMT"), "Arial")

        // A six-letter subset prefix is stripped before matching.
        XCTAssertEqual(PDFFontResolver.mappedFamilyName(for: "AAAAIX+PalatinoLinotype-Roman"), "Palatino")
        XCTAssertEqual(PDFFontResolver.stripSubsetPrefix("AAAAIX+PalatinoLinotype-Roman"), "PalatinoLinotype-Roman")

        // macOS's own system fonts must never be instantiated by their internal names.
        XCTAssertNil(PDFFontResolver.mappedFamilyName(for: ".SFNS-Regular_wght2580000"))
        XCTAssertNil(PDFFontResolver.mappedFamilyName(for: "SFProText-Bold"))
    }

    /// The real `/FontWeight` is carried through instead of collapsing every weight into Regular
    /// or Bold, which is what loses a Light or Semibold original.
    func testTheRealFontWeightIsCarriedThroughRatherThanCollapsed() {
        func weight(_ value: CGFloat?, bold: Bool = false) -> Int {
            PDFFontResolver.Traits(baseFont: "Any", weight: value, isBold: bold).fontManagerWeight
        }
        XCTAssertEqual(weight(300), 4, "Light must not become Regular")
        XCTAssertEqual(weight(400), 5)
        XCTAssertEqual(weight(500), 6, "Medium must not become Regular")
        XCTAssertEqual(weight(600), 8, "Semibold must not become Bold")
        XCTAssertEqual(weight(700), 9)
        XCTAssertEqual(weight(900), 12)

        // With no /FontWeight the bold flag still decides.
        XCTAssertEqual(weight(nil, bold: true), 9)
        XCTAssertEqual(weight(nil, bold: false), 5)
    }

    /// Stage 2 picks its candidates from the descriptor's own flags, because macOS has no symbolic
    /// "serif" trait to ask the system for.
    func testCandidateFacesFollowTheDescriptorFlags() {
        let serif = PDFFontResolver.Traits(baseFont: "Unknown", flags: 1 << 1)
        XCTAssertEqual(PDFFontResolver.candidateFamilies(for: serif).first, "Times New Roman")
        XCTAssertTrue(serif.isSerif)

        let mono = PDFFontResolver.Traits(baseFont: "Unknown", flags: 1 << 0)
        XCTAssertEqual(PDFFontResolver.candidateFamilies(for: mono).first, "Menlo")
        XCTAssertTrue(mono.isFixedPitch)

        let sans = PDFFontResolver.Traits(baseFont: "Unknown", flags: 0)
        XCTAssertEqual(PDFFontResolver.candidateFamilies(for: sans).first, "Helvetica")
        XCTAssertFalse(sans.isSerif)
    }

    /// `/Widths` measured from one installed face, in 1/1000 em.
    private func widths(ofFamily family: String, size: CGFloat = 12) throws -> [Int: CGFloat] {
        let font = try XCTUnwrap(NSFont(name: family, size: size)) as CTFont
        var result: [Int: CGFloat] = [:]
        for code in 32...126 {
            guard let scalar = UnicodeScalar(UInt32(code)) else { continue }
            var character = UniChar(scalar.value)
            var glyph = CGGlyph(0)
            guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1), glyph != 0 else { continue }
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
            result[code] = (advance.width / size) * 1000.0
        }
        return result
    }

    /// Stage 3 settles between candidates by measuring. Widths taken from Times must select Times,
    /// not merely "some serif", which is what stops a serif becoming a visibly wider serif.
    func testMeasuredWidthsSelectTheMetricallyClosestFace() throws {
        let timesWidths = try widths(ofFamily: "Times New Roman")
        // No usable name, so stages 1 and 2 cannot settle it; only measurement can.
        let traits = PDFFontResolver.Traits(
            baseFont: "QXBZPL+UnknownSubsetFont",
            flags: 1 << 1,
            widthsByCode: timesWidths
        )

        let descriptor = try XCTUnwrap(PDFFontResolver.matchedFontDescriptor(for: traits, size: 12))
        let font = try XCTUnwrap(NSFont(descriptor: descriptor, size: 12))
        XCTAssertEqual(font.familyName, "Times New Roman")

        // The chosen face must measure closer than another serif in the same candidate set.
        let chosenError = try XCTUnwrap(
            PDFFontResolver.meanAbsoluteWidthError(of: descriptor, against: traits, size: 12)
        )
        let georgia = try XCTUnwrap(NSFont(name: "Georgia", size: 12)).fontDescriptor
        let georgiaError = try XCTUnwrap(
            PDFFontResolver.meanAbsoluteWidthError(of: georgia, against: traits, size: 12)
        )
        XCTAssertLessThan(chosenError, georgiaError)
        XCTAssertLessThan(chosenError, 0.01, "Measuring against its own widths should be near-exact")
    }

    /// Too few comparable codes means no opinion, rather than a score from one or two samples.
    func testMeasurementDeclinesToScoreWithoutEnoughSamples() throws {
        let descriptor = try XCTUnwrap(NSFont(name: "Helvetica", size: 12)).fontDescriptor
        let thin = PDFFontResolver.Traits(baseFont: "Any", widthsByCode: [65: 600, 66: 600])
        XCTAssertNil(PDFFontResolver.meanAbsoluteWidthError(of: descriptor, against: thin, size: 12))
    }

    // MARK: - T-2: the colour a run was actually drawn in

    func testColourSpecsRenderTheirOperatorFormForDisplay() {
        let gray = PDFColorSpec.gray(0.25).displayColor
        XCTAssertEqual(gray.redComponent, 0.25, accuracy: 0.01)
        XCTAssertEqual(gray.blueComponent, 0.25, accuracy: 0.01)

        let rgb = PDFColorSpec.rgb(0.8, 0.1, 0.1).displayColor
        XCTAssertEqual(rgb.redComponent, 0.8, accuracy: 0.01)
        XCTAssertEqual(rgb.greenComponent, 0.1, accuracy: 0.01)

        // Registration black in CMYK renders black, but is a different operator from `0 0 0 rg`.
        let cmyk = PDFColorSpec.cmyk(0, 0, 0, 1).displayColor
        XCTAssertEqual(cmyk.redComponent, 0, accuracy: 0.01)
        XCTAssertNotEqual(PDFColorSpec.cmyk(0, 0, 0, 1), PDFColorSpec.rgb(0, 0, 0))

        // A named space falls back to its component count for display while keeping its identity.
        let spot = PDFColorSpec.spaced(colorSpaceName: "CS0", components: [0.2, 0.4, 0.6], patternName: nil)
        XCTAssertEqual(spot.displayColor.greenComponent, 0.4, accuracy: 0.01)
        XCTAssertEqual(
            spot, .spaced(colorSpaceName: "CS0", components: [0.2, 0.4, 0.6], patternName: nil)
        )
    }

    /// An inspected run carries the text state and the colour operator it was drawn with, plus the
    /// font the editor should use, so none of it has to be guessed downstream.
    func testAnInspectedRunCarriesItsTextStateColourAndResolvedFont() throws {
        let red = CGColor(srgbRed: 0.8, green: 0.1, blue: 0.1, alpha: 1)
        let data = PDFFixture.makeData(pages: [
            .init(text: [.init("Coloured run", at: CGPoint(x: 80, y: 220), fontSize: 15.984, color: red)])
        ])
        let document = try XCTUnwrap(PDFDocument(data: data))
        _ = try XCTUnwrap(document.page(at: 0))

        let inspected = try XCTUnwrap(PDFContentStreamEditor.inspectTextLineRuns(
            onPage: 0,
            intersectingRect: CGRect(x: 60, y: 205, width: 400, height: 40),
            inBaseData: data,
            cacheHandle: nil
        ))
        let run = try XCTUnwrap(inspected.runs.first)

        XCTAssertFalse(run.text.isEmpty)
        XCTAssertNotNil(run.resourceName, "The run must name the /Font resource it came from")
        XCTAssertEqual(run.horizScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(run.wordSpace, 0.0, accuracy: 0.001)
        XCTAssertEqual(run.textRise, 0.0, accuracy: 0.001)
        // Quartz emits a small `Tc` of its own, so this is near zero rather than exactly zero.
        XCTAssertEqual(run.charSpace, 0.0, accuracy: 0.01)

        // The fill arrives in its original operator form. Quartz writes an ICCBased space and
        // `sc` rather than `rg`, which is precisely why the operator form is kept rather than
        // being flattened into an NSColor.
        let spec = try XCTUnwrap(run.colorSpec)
        let components: [CGFloat]
        switch spec {
        case .rgb(let r, let g, let b):
            components = [r, g, b]
        case .spaced(_, let values, let patternName):
            XCTAssertNil(patternName)
            components = values
        default:
            return XCTFail("A text fill must come back as rgb or a named space, got \(spec)")
        }
        XCTAssertEqual(components.count, 3, "An RGB-ish fill must keep three components")
        XCTAssertEqual(components[0], 0.8, accuracy: 0.05)
        XCTAssertEqual(components[1], 0.1, accuracy: 0.05)
        XCTAssertEqual(components[2], 0.1, accuracy: 0.05)
        XCTAssertEqual(spec.displayColor.redComponent, 0.8, accuracy: 0.05)

        XCTAssertNotNil(run.editorFont, "The resolver's font must reach the run")
        XCTAssertEqual(run.fontSize, 15.984, accuracy: 0.05, "The measured size must not be rounded")
    }

    /// A styled run keeps the same information on the way back out, ready for the write-back.
    func testAStyledRunKeepsItsStateThroughTranslation() {
        let run = PDFStyledTextRun(
            text: "x", x: 10, baselineY: 20, fontSize: 15.984,
            isBold: false, isItalic: false, color: .red,
            fontName: "PalatinoLinotype-Roman",
            resourceName: "TT190", charSpace: 0.3, wordSpace: 0.5,
            horizScale: 0.9, textRise: 1.5, colorSpec: .cmyk(0, 0.9, 0.9, 0)
        )
        let moved = run.translatedBy(dx: 5, dy: -5)

        XCTAssertEqual(moved.x, 15)
        XCTAssertEqual(moved.baselineY, 15)
        XCTAssertEqual(moved.resourceName, "TT190")
        XCTAssertEqual(moved.charSpace, 0.3)
        XCTAssertEqual(moved.wordSpace, 0.5)
        XCTAssertEqual(moved.horizScale, 0.9)
        XCTAssertEqual(moved.textRise, 1.5)
        XCTAssertEqual(moved.colorSpec, .cmyk(0, 0.9, 0.9, 0))
    }

    // MARK: - T-3: estimateTextStyle no longer distorts what it reads

    /// A low-contrast colour used to be discarded by a luminance gate and replaced with black,
    /// which is exactly how a dark red word became black.
    func testALowContrastTextColourIsKeptRatherThanForcedToBlack() throws {
        let palePink = CGColor(srgbRed: 1.0, green: 0.85, blue: 0.86, alpha: 1)
        let document = PDFFixture.makeDocument(pages: [
            .init(text: [.init("Pale on white", at: CGPoint(x: 80, y: 220), color: palePink)])
        ])
        let page = try XCTUnwrap(document.page(at: 0))

        let style = PDFAnnotationEngine.estimateTextStyle(
            on: page,
            in: CGRect(x: 60, y: 205, width: 400, height: 40),
            text: "Pale on white"
        )
        let detected = try XCTUnwrap(style.textColor.usingColorSpace(.sRGB))

        XCTAssertGreaterThan(
            detected.redComponent, 0.5,
            "A pale colour within the old 0.15 luminance gate must survive, not become black"
        )
        XCTAssertGreaterThan(detected.greenComponent, 0.4)
    }

    /// Sizes are reported as measured. The old 8...72 clamp moved genuinely large text.
    func testALargeFontSizeIsReportedRatherThanClamped() throws {
        let document = PDFFixture.makeDocument(pages: [
            .init(text: [.init("Big", at: CGPoint(x: 80, y: 180), fontSize: 96)])
        ])
        let page = try XCTUnwrap(document.page(at: 0))

        let style = PDFAnnotationEngine.estimateTextStyle(
            on: page,
            in: CGRect(x: 60, y: 160, width: 500, height: 130),
            text: "Big"
        )
        XCTAssertGreaterThan(style.fontSize, 72.0, "The old clamp capped this at 72")
    }
    // MARK: - The face used to write characters the page's own font cannot draw

    /// The stand-in has to be a face that actually owns the glyphs.
    ///
    /// `editorFont` deliberately returns the document's own embedded face so the editor on screen
    /// matches the page. Handing that same face to the write-back was the bug: a page font is
    /// almost always a subset carrying only the glyphs the page already used, so the widths
    /// measured from it came back as 0 for every character the reader had just typed, and a
    /// viewer honouring a declared width of zero drew the whole run at one pen position.
    func testTheStandInFaceHasAWidthForEveryCharacterItWillBeAskedToDraw() throws {
        let traits = PDFFontResolver.Traits(baseFont: "Tahoma", isBold: false)
        let standIn = try XCTUnwrap(
            PDFFontResolver.standInFont(for: traits, size: 16),
            "there is always some installed face to stand in"
        )
        let spec = try XCTUnwrap(
            PDFFontEncoder.unembeddedTrueTypeFont(for: standIn),
            "the stand-in must be writable as a PDF font"
        )

        for code in 33...126 {
            guard code >= spec.firstChar, code - spec.firstChar < spec.widths.count,
                  let scalar = UnicodeScalar(UInt8(code)) as UnicodeScalar? else { continue }
            XCTAssertGreaterThan(
                spec.widths[code - spec.firstChar], 0,
                "'\(Character(scalar))' is written with this face, so it must declare a width"
            )
        }
    }

    func testTheStandInIsNotTheDocumentsOwnEmbeddedFace() throws {
        // A subset prefix is stripped before matching, so the stand-in is chosen from the family
        // name alone and never carries the embedded program's gaps.
        let subset = PDFFontResolver.Traits(baseFont: "Helvetica", isBold: true)
        let standIn = try XCTUnwrap(PDFFontResolver.standInFont(for: subset, size: 14))
        let spec = try XCTUnwrap(PDFFontEncoder.unembeddedTrueTypeFont(for: standIn))
        XCTAssertFalse(
            spec.postScriptName.contains("+"),
            "a subset-prefixed name would mean the page's own cut-down font was written out"
        )
    }

    // MARK: - A real embedded program with a real gap

    /// Loads a system TrueType face that genuinely cannot draw Latin letters, as a stand-in for
    /// the subsets real documents carry. Returns nil if the file is not on this machine, so the
    /// test skips rather than fails. Nothing font-derived is committed: it is read at run time.
    private func embeddedProgramWithoutLatin() -> (program: PDFFontResolver.EmbeddedProgram, face: CTFont)? {
        let path = "/System/Library/Fonts/Supplemental/Mishafi.ttf"
        guard let data = FileManager.default.contents(atPath: path) as CFData?,
              let provider = CGDataProvider(data: data),
              let cgFont = CGFont(provider) else { return nil }
        let face = CTFontCreateWithGraphicsFont(cgFont, 16, nil, nil)
        return (.loaded(CTFontCopyFontDescriptor(face), kind: .trueType), face)
    }

    private func canDraw(_ character: Character, with face: CTFont) -> Bool {
        var chars = Array(String(character).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        return CTFontGetGlyphsForCharacters(face, &chars, &glyphs, chars.count) && glyphs[0] != 0
    }

    /// The face a character is written with must be one that owns its glyph.
    ///
    /// This is the whole of the corruption bug in one assertion. `editorFont` hands back the
    /// document's own embedded program, which is right for the editor on screen and wrong for the
    /// write-back: the glyph the reader just typed is exactly the one that program lacks. Its
    /// widths, measured with `CTFontGetGlyphsForCharacters`, came back as 0, and a viewer that
    /// honours a declared width of zero draws a whole run at a single pen position.
    func testACharacterTheEmbeddedProgramCannotDrawIsNotMeasuredWithIt() throws {
        guard let (program, embeddedFace) = embeddedProgramWithoutLatin() else {
            throw XCTSkip("no system TrueType face without Latin coverage on this machine")
        }
        let missing: Character = "Q"
        XCTAssertFalse(
            canDraw(missing, with: embeddedFace),
            "the fixture is only meaningful while this face really cannot draw '\(missing)'"
        )

        let traits = PDFFontResolver.Traits(baseFont: "AAAAAA+Mishafi")

        // What the editor uses: the document's own face, which cannot draw it.
        let editorFace = try XCTUnwrap(PDFFontResolver.editorFont(embedded: program, traits: traits, size: 16))
        let editorSpec = PDFFontEncoder.unembeddedTrueTypeFont(for: editorFace)
        let code = Int(missing.unicodeScalars.first!.value)
        if let editorSpec, code >= editorSpec.firstChar, code - editorSpec.firstChar < editorSpec.widths.count {
            XCTAssertEqual(
                editorSpec.widths[code - editorSpec.firstChar], 0,
                "this records why the editor's face must not be written: it declares no width here"
            )
        }

        // What the write-back uses, and must keep using: a face that owns the glyph.
        let standIn = try XCTUnwrap(PDFFontResolver.standInFont(for: traits, size: 16))
        XCTAssertTrue(canDraw(missing, with: standIn as CTFont), "the stand-in must own the glyph it is asked to draw")
        let spec = try XCTUnwrap(PDFFontEncoder.unembeddedTrueTypeFont(for: standIn))
        XCTAssertGreaterThanOrEqual(code, spec.firstChar)
        XCTAssertLessThan(code - spec.firstChar, spec.widths.count)
        XCTAssertGreaterThan(
            spec.widths[code - spec.firstChar], 0,
            "'\(missing)' is written with this face, so the file must declare a width for it"
        )
    }

}
