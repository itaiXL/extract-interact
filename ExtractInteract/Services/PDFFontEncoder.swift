//
//  PDFFontEncoder.swift
//  ExtractInteract
//
//  Decides, per character, which font can actually draw it and how to encode it — so edited
//  text is written back in the document's own font instead of being substituted wholesale.
//

import AppKit
import CoreText
import Foundation

/// Encoding decisions for writing text back into a PDF.
///
/// The central question is per character, not per run: *can this font actually draw this
/// character, and what bytes produce it?* Getting that wrong is what puts `.notdef` boxes in a
/// document, because subsetting strips the glyph outlines a font never used, so a subset
/// advertises an encoding far wider than what it can draw.
nonisolated public enum PDFFontEncoder {

    // MARK: - What a font can draw

    /// The characters a font can render, and the codes that produce them.
    public struct Coverage: Sendable {
        /// 1 for a simple font, 2 for `Identity-H` and friends.
        public let codeByteLength: Int
        /// Text to the code that produces it. Built by inverting `/ToUnicode`, so a ligature entry
        /// mapping one code to `"ffi"` inverts to the whole string rather than a single character.
        public let codeForText: [String: Int]
        /// Codes the font declares a width for, which is the best available evidence of presence
        /// when the program itself cannot be opened.
        public let codedWidths: Set<Int>
        /// Set when CoreText opened the embedded program, which lets glyph presence be tested
        /// properly rather than inferred.
        public let drawableCharacters: CharacterSet?
        /// For a Type 3 font only: the glyph names `/CharProcs` actually defines.
        ///
        /// A Type 3 font has no font program — every glyph is a little content-stream procedure —
        /// so there is nothing to substitute into and nothing to measure. A character is
        /// renderable only when its name has a procedure. `nil` for every other font type.
        public let type3GlyphNames: Set<String>?
        /// Code to glyph name, from `/Encoding /Differences`, needed to check `/CharProcs`.
        public let glyphNameForCode: [Int: String]

        public init(
            codeByteLength: Int,
            codeForText: [String: Int],
            codedWidths: Set<Int>,
            drawableCharacters: CharacterSet?,
            type3GlyphNames: Set<String>? = nil,
            glyphNameForCode: [Int: String] = [:]
        ) {
            self.codeByteLength = max(1, min(2, codeByteLength))
            self.codeForText = codeForText
            self.codedWidths = codedWidths
            self.drawableCharacters = drawableCharacters
            self.type3GlyphNames = type3GlyphNames
            self.glyphNameForCode = glyphNameForCode
        }

        /// The longest `/ToUnicode` value, so encoding knows how far to look ahead for a ligature.
        public var longestMappedText: Int {
            codeForText.keys.reduce(1) { max($0, $1.count) }
        }
    }

    /// Inverts a `/ToUnicode` map.
    ///
    /// Three things the forward map does not need and this does:
    /// the value may be several characters, so the key here is the whole string;
    /// several codes may produce the same text, so the lowest wins for determinism;
    /// and when the original run is known, the code it actually used wins over any other, so
    /// unchanged characters keep their exact bytes.
    public static func inverseToUnicode(
        _ toUnicode: [Int: String],
        preferringCodesUsedIn originalCodes: [Int] = []
    ) -> [String: Int] {
        var inverse: [String: Int] = [:]
        for (code, text) in toUnicode where !text.isEmpty {
            if let existing = inverse[text] {
                if code < existing { inverse[text] = code }
            } else {
                inverse[text] = code
            }
        }
        // A code the original run used is the most faithful choice, so it overrides.
        for code in originalCodes {
            guard let text = toUnicode[code], !text.isEmpty else { continue }
            inverse[text] = code
        }
        return inverse
    }

    /// Builds coverage for a font from what the PDF declares plus, when available, what the
    /// embedded program can really draw.
    public static func coverage(
        toUnicode: [Int: String],
        codeByteLength: Int,
        widthCodes: Set<Int>,
        embedded: PDFFontResolver.EmbeddedProgram,
        originalCodes: [Int] = [],
        type3GlyphNames: Set<String>? = nil,
        glyphNameForCode: [Int: String] = [:],
        symbolicByteCodes: Bool = false
    ) -> Coverage {
        var available = drawableCharacters(of: embedded)
        if symbolicByteCodes, codeByteLength == 1, let raw = available {
            // CoreText may lack an outline at the Unicode scalar, even though the
            // PDF's encoded byte has a verified outline. Use the actual inverse
            // mapping, including its deterministic choice among duplicate codes.
            let inverse = inverseToUnicode(toUnicode, preferringCodesUsedIn: originalCodes)
            for (text, code) in inverse where (0...255).contains(code) && widthCodes.contains(code) {
                guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
                      !raw.contains(scalar), let byte = UnicodeScalar(code),
                      let symbol = UnicodeScalar(0xF000 + code),
                      (raw.contains(byte) && !CharacterSet.whitespacesAndNewlines.contains(byte))
                        || raw.contains(symbol) else { continue }
                available?.insert(charactersIn: text)
            }
        }
        return Coverage(
            codeByteLength: codeByteLength,
            codeForText: inverseToUnicode(toUnicode, preferringCodesUsedIn: originalCodes),
            codedWidths: widthCodes,
            drawableCharacters: available,
            type3GlyphNames: type3GlyphNames,
            glyphNameForCode: glyphNameForCode
        )
    }

    /// The character set an opened font program can actually draw. `nil` when the program could
    /// not be opened, in which case presence has to be inferred from the PDF's own tables.
    public static func drawableCharacters(of embedded: PDFFontResolver.EmbeddedProgram) -> CharacterSet? {
        guard let descriptor = embedded.descriptor else { return nil }
        let key = embedded.programHash ?? "cf:\(CFHash(descriptor))"

        coverageLock.lock()
        if let cached = drawableCache[key] {
            coverageLock.unlock()
            return cached
        }
        coverageLock.unlock()

        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        let rawSet = CTFontCopyCharacterSet(font) as CharacterSet
        var verified = rawSet
        for code in UInt32(0x0021)...UInt32(0xFFFF) {
            guard let scalar = UnicodeScalar(code), rawSet.contains(scalar) else { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            var ch = UniChar(truncatingIfNeeded: code)
            var glyph = CGGlyph(0)
            guard CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1), glyph != 0 else {
                verified.remove(charactersIn: UnicodeScalar(code)!...UnicodeScalar(code)!)
                continue
            }
            if CTFontCreatePathForGlyph(font, glyph, nil) == nil {
                var bbox = CGRect.zero
                _ = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, &bbox, 1)
                if bbox.isNull || bbox.isEmpty {
                    verified.remove(charactersIn: UnicodeScalar(code)!...UnicodeScalar(code)!)
                }
            }
        }

        coverageLock.lock()
        if drawableCache.count > 256 { drawableCache.removeAll(keepingCapacity: true) }
        drawableCache[key] = verified
        coverageLock.unlock()
        return verified
    }

    private static let coverageLock = NSLock()
    private nonisolated(unsafe) static var drawableCache: [String: CharacterSet] = [:]

    /// Whether this font can both encode **and** draw `text`.
    ///
    /// Both halves matter. A subset may advertise a code for a character whose outline was
    /// stripped, and emitting against that code is exactly what renders `.notdef`. When the
    /// program could not be opened, the declared tables are the only evidence there is, so they
    /// are trusted — the saved file still references the original resource either way.
    public static func canRender(
        _ text: String,
        with coverage: Coverage,
        requireDrawableGlyphs: Bool = true
    ) -> Bool {
        guard !text.isEmpty else { return true }
        guard let codes = codes(for: text, with: coverage) else { return false }

        // A Type 3 font can only draw a character whose glyph name has a `/CharProcs` procedure.
        // There is no program to fall back on, so this is the whole test.
        if let type3GlyphNames = coverage.type3GlyphNames {
            for code in codes {
                guard let name = coverage.glyphNameForCode[code],
                      type3GlyphNames.contains(name) else { return false }
            }
            return true
        }

        guard requireDrawableGlyphs, let drawable = coverage.drawableCharacters else { return true }
        for scalar in text.unicodeScalars where !drawable.contains(scalar) {
            // A space is routinely absent from a subset's character set yet still positions
            // correctly, so it is not treated as missing.
            if scalar == " " { continue }
            return false
        }
        return true
    }

    /// The font's own codes for `text`, longest-match-first, or `nil` if any part is unencodable.
    public static func codes(for text: String, with coverage: Coverage) -> [Int]? {
        guard !text.isEmpty else { return [] }
        let characters = Array(text)
        let maxLookahead = max(1, min(coverage.longestMappedText, characters.count))
        var output: [Int] = []
        var index = 0

        while index < characters.count {
            var matched = false
            var length = min(maxLookahead, characters.count - index)
            while length >= 1 {
                let candidate = String(characters[index..<(index + length)])
                if let code = coverage.codeForText[candidate] {
                    output.append(code)
                    index += length
                    matched = true
                    break
                }
                length -= 1
            }
            if !matched { return nil }
        }
        return output
    }

    /// Encodes `text` into this font's own codes, or `nil` if any part of it cannot be encoded.
    ///
    /// Longest-match-first, so a `/ToUnicode` entry mapping one code to a ligature such as `"ffi"`
    /// is used in preference to three separate codes.
    public static func encode(_ text: String, with coverage: Coverage) -> [UInt8]? {
        guard let codes = codes(for: text, with: coverage) else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(codes.count * coverage.codeByteLength)
        for code in codes {
            appendCode(code, byteLength: coverage.codeByteLength, to: &output)
        }
        return output
    }

    private static func appendCode(_ code: Int, byteLength: Int, to output: inout [UInt8]) {
        if byteLength == 2 {
            output.append(UInt8((code >> 8) & 0xFF))
            output.append(UInt8(code & 0xFF))
        } else {
            output.append(UInt8(code & 0xFF))
        }
    }

    // MARK: - WinAnsi

    /// Whether every character can be written in WinAnsiEncoding, which decides whether a
    /// Standard-14 or simple `/TrueType` font can carry the text at all.
    public static func isWinAnsiExpressible(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { winAnsiCode(for: $0) != nil }
    }

    /// The WinAnsi byte for a scalar, covering Latin-1 plus the printable part of the 0x80...0x9F
    /// window where WinAnsi differs from Latin-1.
    public static func winAnsiCode(for scalar: Unicode.Scalar) -> UInt8? {
        switch scalar.value {
        case 0x20...0x7E, 0xA0...0xFF:
            return UInt8(scalar.value)
        default:
            // The characters WinAnsi places in the C1 range.
            let specials: [UInt32: UInt8] = [
                0x20AC: 0x80, 0x201A: 0x82, 0x0192: 0x83, 0x201E: 0x84, 0x2026: 0x85,
                0x2020: 0x86, 0x2021: 0x87, 0x02C6: 0x88, 0x2030: 0x89, 0x0160: 0x8A,
                0x2039: 0x8B, 0x0152: 0x8C, 0x017D: 0x8E, 0x2018: 0x91, 0x2019: 0x92,
                0x201C: 0x93, 0x201D: 0x94, 0x2022: 0x95, 0x2013: 0x96, 0x2014: 0x97,
                0x02DC: 0x98, 0x2122: 0x99, 0x0161: 0x9A, 0x203A: 0x9B, 0x0153: 0x9C,
                0x017E: 0x9E, 0x0178: 0x9F
            ]
            return specials[scalar.value]
        }
    }

    // MARK: - The strategy ladder

    /// How a stretch of text will be written back. Tried in order, most faithful first.
    public enum Strategy: Equatable, Sendable {
        /// Re-use the page's own `/Font` resource. Nothing is added to `/Resources`, so the glyphs
        /// are drawn by the identical embedded program.
        case originalResource(name: String)
        /// Another resource in the same document carries the same `/BaseFont` and does have the
        /// glyph. Its font object already exists in the file, so only a reference is added.
        case siblingResource(name: String, objectNumber: Int)
        /// A trait-matched installed face, written as an unembedded `/TrueType` font with its own
        /// `/FontDescriptor`, `/Widths` and `/ToUnicode`.
        case unembeddedTrueType(postScriptName: String)
        /// Outside WinAnsi: CoreText glyph outlines paired with an invisible `/ToUnicode` twin.
        case vectorOutlines
        /// Last resort.
        case standard14
    }

    /// One stretch of a run that will be written the same way.
    public struct Segment: Equatable, Sendable {
        public let text: String
        public let strategy: Strategy

        public init(text: String, strategy: Strategy) {
            self.text = text
            self.strategy = strategy
        }
    }

    /// Returns true if `text` contains right-to-left script scalars (Hebrew, Arabic, Syriac, Thaana, NKo).
    public static func containsRTL(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            let v = s.value
            return (0x0590...0x05FF).contains(v)
                || (0x0600...0x06FF).contains(v)
                || (0x0700...0x07BF).contains(v)
                || (0x07C0...0x07FF).contains(v)
                || (0x08A0...0x08FF).contains(v)
                || (0xFB50...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v)
        }
    }

    /// Splits `text` into the longest possible stretches that can each be written one way.
    ///
    /// Splitting at character level matters: a line where one new character is missing from the
    /// subset should keep every other character in the document's own font, rather than moving the
    /// whole run to a substitute.
    public static func segments(
        for text: String,
        originalResource: String?,
        coverage: Coverage?,
        siblingLookup: (Character) -> (name: String, objectNumber: Int)? = { _ in nil },
        substituteName: String? = nil
    ) -> [Segment] {
        guard !text.isEmpty else { return [] }

        // Keep BiDi / RTL runs (Hebrew, Arabic + embedded digits/punctuation) intact so CoreText shapes the full line together.
        if containsRTL(text) {
            return [Segment(text: text, strategy: .vectorOutlines)]
        }

        var segments: [Segment] = []
        let characters = Array(text)
        let maxLigature = max(1, coverage?.longestMappedText ?? 1)
        var index = 0

        while index < characters.count {
            var matchedLigature: String?
            if originalResource != nil, let coverage, maxLigature > 1 {
                let limit = min(maxLigature, characters.count - index)
                if limit >= 2 {
                    var length = limit
                    while length >= 2 {
                        let candidate = String(characters[index..<(index + length)])
                        if coverage.codeForText[candidate] != nil,
                           canRender(candidate, with: coverage) {
                            matchedLigature = candidate
                            break
                        }
                        length -= 1
                    }
                }
            }

            if let ligature = matchedLigature, let originalResource {
                let strategy = Strategy.originalResource(name: originalResource)
                if let last = segments.last, last.strategy == strategy {
                    segments[segments.count - 1] = Segment(text: last.text + ligature, strategy: strategy)
                } else {
                    segments.append(Segment(text: ligature, strategy: strategy))
                }
                index += ligature.count
                continue
            }

            let piece = String(characters[index])
            let strategy = strategyFor(
                piece,
                originalResource: originalResource,
                coverage: coverage,
                siblingLookup: siblingLookup,
                substituteName: substituteName
            )
            if let last = segments.last, last.strategy == strategy {
                segments[segments.count - 1] = Segment(text: last.text + piece, strategy: strategy)
            } else {
                segments.append(Segment(text: piece, strategy: strategy))
            }
            index += 1
        }
        return segments
    }

    static func strategyFor(
        _ piece: String,
        originalResource: String?,
        coverage: Coverage?,
        siblingLookup: (Character) -> (name: String, objectNumber: Int)?,
        substituteName: String?
    ) -> Strategy {
        // 1. The document's own font, when it can both encode and draw this character.
        if let originalResource, let coverage, canRender(piece, with: coverage) {
            return .originalResource(name: originalResource)
        }
        // 2. A sibling subset of the same face elsewhere in the document.
        if let character = piece.first, let sibling = siblingLookup(character) {
            return .siblingResource(name: sibling.name, objectNumber: sibling.objectNumber)
        }
        // 3. A measured stand-in, written unembedded, for anything WinAnsi can carry.
        if isWinAnsiExpressible(piece), let substituteName {
            return .unembeddedTrueType(postScriptName: substituteName)
        }
        // 4. Outside WinAnsi: outlines plus an invisible searchable twin.
        if !isWinAnsiExpressible(piece) {
            return .vectorOutlines
        }
        // 5. Nothing better is available.
        return .standard14
    }

    // MARK: - Unembedded /TrueType emission

    /// The PDF font dictionary and descriptor for a trait-matched installed face, written
    /// **unembedded**: `/BaseFont` names the real PostScript face and the viewer supplies it.
    ///
    /// Deliberately not embedding. macOS ships its faces as `.ttc` collections, and a raw `.ttc`
    /// is not a valid `/FontFile2`; writing one produces a file that renders nowhere. An
    /// unembedded font with accurate metrics renders correctly on this Mac and degrades to a
    /// substitute elsewhere, which is honest. Anything needing to travel goes to `vectorOutlines`.
    public struct UnembeddedFont: Sendable {
        public let postScriptName: String
        public let fontDictionary: String
        public let descriptorDictionary: String
        public let toUnicodeCMap: String
        public let firstChar: Int
        public let widths: [Int]
    }

    public static func unembeddedTrueTypeFont(for font: NSFont) -> UnembeddedFont? {
        let ctFont = font as CTFont
        let postScriptName = CTFontCopyPostScriptName(ctFont) as String
        guard !postScriptName.isEmpty else { return nil }

        let unitsPerEm = CGFloat(CTFontGetUnitsPerEm(ctFont))
        guard unitsPerEm > 0 else { return nil }
        let pointSize = CTFontGetSize(ctFont)
        guard pointSize > 0 else { return nil }

        // Widths for the WinAnsi range the font actually covers, in 1/1000 em.
        let firstChar = 32
        let lastChar = 255
        var widths: [Int] = []
        for code in firstChar...lastChar {
            guard let scalar = winAnsiScalar(for: UInt8(code)) else {
                widths.append(0)
                continue
            }
            var character = UniChar(scalar.value)
            var glyph = CGGlyph(0)
            if CTFontGetGlyphsForCharacters(ctFont, &character, &glyph, 1), glyph != 0 {
                var advance = CGSize.zero
                CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
                widths.append(Int(((advance.width / pointSize) * 1000).rounded()))
            } else {
                widths.append(0)
            }
        }

        let ascent = Int(((CTFontGetAscent(ctFont) / pointSize) * 1000).rounded())
        let descent = -Int(((CTFontGetDescent(ctFont) / pointSize) * 1000).rounded())
        let capHeight = Int(((CTFontGetCapHeight(ctFont) / pointSize) * 1000).rounded())
        let italicAngle = Int(CTFontGetSlantAngle(ctFont).rounded())
        let bbox = CTFontGetBoundingBox(ctFont)
        let scale = 1000.0 / pointSize
        let bboxValues = [
            Int((bbox.minX * scale).rounded()), Int((bbox.minY * scale).rounded()),
            Int((bbox.maxX * scale).rounded()), Int((bbox.maxY * scale).rounded())
        ]

        let symbolic = font.fontDescriptor.symbolicTraits
        var flags = 1 << 5   // Nonsymbolic
        if symbolic.contains(.monoSpace) { flags |= 1 << 0 }
        if symbolic.contains(.italic) { flags |= 1 << 6 }
        if symbolic.contains(.bold) { flags |= 1 << 18 }

        let descriptorDictionary = """
        << /Type /FontDescriptor /FontName /\(postScriptName) /Flags \(flags) \
        /FontBBox [\(bboxValues.map(String.init).joined(separator: " "))] \
        /ItalicAngle \(italicAngle) /Ascent \(ascent) /Descent \(descent) \
        /CapHeight \(capHeight) /StemV 80 >>
        """

        let fontDictionary = """
        << /Type /Font /Subtype /TrueType /BaseFont /\(postScriptName) \
        /FirstChar \(firstChar) /LastChar \(lastChar) \
        /Encoding /WinAnsiEncoding >>
        """

        return UnembeddedFont(
            postScriptName: postScriptName,
            fontDictionary: fontDictionary,
            descriptorDictionary: descriptorDictionary,
            toUnicodeCMap: winAnsiToUnicodeCMap(firstChar: firstChar, lastChar: lastChar),
            firstChar: firstChar,
            widths: widths
        )
    }

    /// A `/ToUnicode` CMap for a WinAnsi-encoded font, so the emitted text stays selectable,
    /// searchable and copyable rather than becoming an opaque run of bytes.
    public static func winAnsiToUnicodeCMap(firstChar: Int, lastChar: Int) -> String {
        var entries: [String] = []
        for code in firstChar...lastChar {
            guard let scalar = winAnsiScalar(for: UInt8(code)) else { continue }
            entries.append(String(format: "<%02X> <%04X>", code, scalar.value))
        }

        // The spec caps a bfchar block at 100 entries.
        var blocks: [String] = []
        for chunk in entries.chunked(into: 100) {
            blocks.append("\(chunk.count) beginbfchar\n\(chunk.joined(separator: "\n"))\nendbfchar")
        }

        return """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <00> <FF>
        endcodespacerange
        \(blocks.joined(separator: "\n"))
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
    }

    /// The scalar a WinAnsi byte stands for, the inverse of `winAnsiCode(for:)`.
    public static func winAnsiScalar(for byte: UInt8) -> Unicode.Scalar? {
        switch byte {
        case 0x20...0x7E, 0xA0...0xFF:
            return Unicode.Scalar(UInt32(byte))
        default:
            let specials: [UInt8: UInt32] = [
                0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026,
                0x86: 0x2020, 0x87: 0x2021, 0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160,
                0x8B: 0x2039, 0x8C: 0x0152, 0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019,
                0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014,
                0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A, 0x9C: 0x0153,
                0x9E: 0x017E, 0x9F: 0x0178
            ]
            return specials[byte].flatMap { Unicode.Scalar($0) }
        }
    }

    // MARK: - Type 0 spacing

    /// Word spacing applies only to a single-byte code 32. PDF 32000-1 §9.3.3 is explicit that it
    /// must not apply to byte 32 inside a multi-byte code, so for a two-byte font `Tw` has to be
    /// written as zero and the spacing carried by `TJ` adjustments or `Tc` instead.
    public static func wordSpacingToEmit(requested: CGFloat, codeByteLength: Int) -> CGFloat {
        codeByteLength >= 2 ? 0 : requested
    }

    /// The `TJ` adjustment, in thousandths of text space, that reproduces `wordSpacing` for a
    /// two-byte font where `Tw` cannot. The sign is negative because a positive `TJ` number moves
    /// the next glyph *left*.
    public static func wordSpacingAsTJAdjustment(_ wordSpacing: CGFloat, fontSize: CGFloat) -> CGFloat {
        guard fontSize > 0, wordSpacing != 0 else { return 0 }
        return -(wordSpacing / fontSize) * 1000.0
    }

    /// Builds a `TJ` array that writes `text` with `adjustment` inserted after every space.
    ///
    /// This is how a two-byte font is justified. `Tw` is defined only for the single-byte code 32,
    /// so for an `Identity-H` font the extra space between words has to be written as numbers in a
    /// `TJ` array instead. Returns `nil` when the text cannot be encoded.
    public static func justifiedTJArray(
        _ text: String,
        with coverage: Coverage,
        adjustmentAfterSpace adjustment: CGFloat
    ) -> String? {
        guard let codes = codes(for: text, with: coverage) else { return nil }
        guard let spaceCode = coverage.codeForText[" "] else {
            // Nothing to space out, so a plain string is correct.
            guard let bytes = encode(text, with: coverage) else { return nil }
            return "[" + hexLiteral(bytes) + "]"
        }

        var parts: [String] = []
        var pending: [UInt8] = []
        for code in codes {
            appendCode(code, byteLength: coverage.codeByteLength, to: &pending)
            if code == spaceCode {
                parts.append(hexLiteral(pending))
                pending.removeAll(keepingCapacity: true)
                parts.append(String(format: "%.2f", Double(adjustment)))
            }
        }
        if !pending.isEmpty { parts.append(hexLiteral(pending)) }
        return "[" + parts.joined(separator: " ") + "]"
    }

    private static func hexLiteral(_ bytes: [UInt8]) -> String {
        "<" + bytes.map { String(format: "%02X", $0) }.joined() + ">"
    }

    // MARK: - Justification

    /// The extra spacing a justified line needs to fill its measure, expressed both ways.
    public struct JustificationSpacing: Equatable, Sendable {
        /// Word spacing in points, for a single-byte font: written as `Tw`.
        public let wordSpacing: CGFloat
        /// The equivalent `TJ` adjustment in thousandths of text space, for a two-byte font where
        /// `Tw` has no effect.
        public let tjAdjustment: CGFloat

        public static let none = JustificationSpacing(wordSpacing: 0, tjAdjustment: 0)
        public var isZero: Bool { wordSpacing == 0 && tjAdjustment == 0 }
    }

    /// Works out what a line needs to reach `measure`.
    ///
    /// Only ever applied to a *changed, non-last* line of a justified paragraph. The last line of
    /// a justified paragraph is deliberately short — stretching it to the full measure is the
    /// classic way to make a document look wrong — so callers must not ask for it.
    ///
    /// A line with no spaces cannot be justified at all, and an absurd requirement is refused
    /// rather than pulling the words apart.
    public static func justification(
        naturalWidth: CGFloat,
        measure: CGFloat,
        spaceCount: Int,
        fontSize: CGFloat,
        codeByteLength: Int
    ) -> JustificationSpacing {
        guard spaceCount > 0, fontSize > 0, measure > 0, naturalWidth > 0 else { return .none }
        let extra = measure - naturalWidth
        guard abs(extra) > 0.01 else { return .none }

        let perSpace = extra / CGFloat(spaceCount)
        // More than a third of an em added to every space means the measurement and the text
        // disagree; filling the line would look worse than leaving it ragged.
        guard abs(perSpace) <= fontSize * 0.34 else { return .none }

        if codeByteLength >= 2 {
            return JustificationSpacing(
                wordSpacing: 0,
                tjAdjustment: wordSpacingAsTJAdjustment(perSpace, fontSize: fontSize)
            )
        }
        return JustificationSpacing(wordSpacing: perSpace, tjAdjustment: 0)
    }
}

extension Array {
    /// Splits into fixed-size chunks, used for the 100-entry `bfchar` blocks a CMap requires.
    nonisolated func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
