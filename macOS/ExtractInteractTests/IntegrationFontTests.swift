import AppKit
import CoreText
import XCTest
@testable import ExtractInteract

@MainActor
final class IntegrationFontTests: XCTestCase {
    func testDifferentSubsetsWithSameFaceKeepTheirOwnOutlines() throws {
        let traits = PDFFontResolver.Traits(baseFont:"QualityStudySubset")
        for letters in ["ABC","XYZ","ABC"] {
            let data = RealWorldFixtureBuilder.minimalSubsetTrueTypeData(includedScalars:Array(letters.unicodeScalars),familyName:traits.baseFont)
            let program = PDFFontResolver.loadEmbeddedProgram(data,kind:.trueType)
            let descriptor = try XCTUnwrap(program.descriptor)
            let face = try XCTUnwrap(PDFFontResolver.editorFont(embedded:program,traits:traits,size:16))
            let original = CTFontCreateWithFontDescriptor(descriptor,16,nil)
            let count = outlineCount(letters,in:face)
            print("QL_FONT expected=\(letters) original=\(outlineCount(letters,in:original)) preview=\(count) descriptor=\(CFHash(descriptor))")
            XCTAssertEqual(outlineCount(letters,in:original),3)
            XCTAssertEqual(count,3)
        }
    }

    private func outlineCount(_ letters: String, in font: CTFont) -> Int {
        var n = 0
        for code in letters.utf16 {
            var unit = code
            var glyph:CGGlyph = 0
            if CTFontGetGlyphsForCharacters(font,&unit,&glyph,1), glyph != 0,
               let outline = CTFontCreatePathForGlyph(font,glyph,nil), !outline.isEmpty { n += 1 }
        }
        return n
    }
}
