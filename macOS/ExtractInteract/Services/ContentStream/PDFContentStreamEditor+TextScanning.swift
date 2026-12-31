import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import zlib
import os

nonisolated extension PDFContentStreamEditor {

    // MARK: - Content-Stream Font Metrics, Text Inspector, Matching & Unicode Emission

    /// Identity-H character codes are CIDs. Only a CIDFontType2 descendant gives the
    /// direct CID-to-TrueType glyph relationship needed to check the Unicode preview.
    enum EditorCIDMap: Sendable {
        case identity
        case table(Int)

        func glyph(for cid: Int, resolve: (Int) -> Data?) -> CGGlyph? {
            guard let code = UInt16(exactly: cid) else { return nil }
            switch self {
            case .identity: return code
            case .table(let ref):
                guard let bytes = resolve(ref) else { return nil }
                let offset = cid * 2
                guard offset + 1 < bytes.count else { return nil }
                let index = bytes.startIndex + offset
                return (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
            }
        }
    }

    static func editorCIDMap(for descendant: String) -> EditorCIDMap? {
        guard parseNameValue(forKey: "Subtype", in: descendant) == "CIDFontType2" else { return nil }
        if !hasTopLevelDictKey("CIDToGIDMap", in: descendant)
            || parseNameValue(forKey: "CIDToGIDMap", in: descendant) == "Identity" {
            return .identity
        }
        // An explicit but unreadable map is never evidence of identity.
        return parseRef(forKey: "CIDToGIDMap", in: descendant).map(EditorCIDMap.table)
    }

    static func loadEditorCIDTable(_ ref: Int, parser: inout PDFIncrementalFile) -> Data? {
        // Each entry is two big-endian bytes and an Identity-H code is at most 16 bits.
        let limit = 2 * (Int(UInt16.max) + 1)
        guard let body = parser.objectBody(objNum: ref), body.count <= limit * 2,
              let range = topLevelDictionaryRange(in: body),
              let dict = String(bytes: body[range], encoding: .isoLatin1),
              let bytes = decompressStreamObject(
                  body,
                  dictStr: dict,
                  resolvedLength: parser.resolveIntValue(forKey: "Length", in: dict),
                  resolvedDecodeParms: parser.resolveDictValue(forKey: "DecodeParms", in: dict),
                  resolvedFilters: parser.resolveFilterNames(in: dict),
                  maximumInflatedBytes: limit
              ), !bytes.isEmpty, bytes.count <= limit, bytes.count.isMultiple(of: 2) else { return nil }
        return bytes
    }

    struct PDFFontMetricsInfo: @unchecked Sendable {
        let resourceName: String
        let subtype: String
        let isType0: Bool
        let isTwoByteEncoding: Bool
        let baseFont: String
        let fontFamily: String?
        let fontWeight: CGFloat?
        let isBold: Bool
        let isItalic: Bool
        let fontMatrixScaleX: CGFloat
        let defaultWidth: CGFloat
        let widthsByCode: [Int: CGFloat]
        let hasExplicitWidths: Bool
        let toUnicodeMap: [Int: String]
        let toUnicodeCodeByteLen: Int
        let baseEncoding: String?
        let encodingDiffs: [Int: String]
        /// Raw PostScript glyph names from `/Differences` (without leading `/`), keyed by byte code.
        let encodingGlyphNames: [Int: String]
        /// For a Type 3 font: the glyph names `/CharProcs` defines. `nil` for every other subtype.
        let charProcNames: Set<String>?
        /// The document's own font program, when one is embedded and CoreText can read it.
        /// `.unsupported` degrades the *preview* only; the write-back still uses this resource.
        let embeddedProgram: PDFFontResolver.EmbeddedProgram
        let editorCIDMap: EditorCIDMap?
        /// `/FontDescriptor` traits, kept so a stand-in face can be matched and measured.
        let traits: PDFFontResolver.Traits

        // A symbolic TrueType subset can map byte 0x21 to a letter and also have an
        // unrelated, present glyph under that letter's Unicode code point. TextKit
        // looks up the latter. Check both symbol cmap ranges without assuming byte == GID.
        private func bytePreviewConflicts(_ face: NSFont, bytes: [UInt8]) -> Bool {
            guard subtype == "TrueType", !isType0, traits.isSymbolic, baseEncoding == nil,
                  encodingGlyphNames.isEmpty, embeddedProgram.descriptor != nil else { return false }
            let font = face as CTFont
            let count = CTFontGetGlyphCount(font)
            func glyph(_ value: UInt16) -> CGGlyph? {
                var unit = value
                var g: CGGlyph = 0
                guard CTFontGetGlyphsForCharacters(font, &unit, &g, 1), g > 0, Int(g) < count else { return nil }
                return g
            }
            var seen = Set<UInt8>()
            for byte in bytes where seen.insert(byte).inserted {
                guard let value = toUnicodeMap[Int(byte)], value.utf16.count == 1,
                      let u = value.utf16.first, let actual = glyph(u),
                      let expected = glyph(0xF000 + UInt16(byte)) ?? glyph(UInt16(byte)),
                      expected != actual else { continue }
                let a = CTFontCreatePathForGlyph(font, actual, nil)
                let b = CTFontCreatePathForGlyph(font, expected, nil)
                if a != b, a?.isEmpty == false || b?.isEmpty == false { return true }
            }
            return false
        }

        /// A symbolic subset can repeat all its punctuation bytes verbatim in
        /// /ToUnicode while mapping the same outlines to letters in its cmap.
        /// Neither source can establish the editable string in that case.
        let ambiguousByteMap: Bool

        /// A stream with no character mapping must not become editable via guessed ASCII.
        var needsUnicodeMap: Bool {
            isType0 || (subtype == "TrueType" && traits.isSymbolic && baseEncoding == nil)
        }

        /// The font the editor should draw this run in: the document's real typeface when readable,
        /// otherwise the closest measured stand-in, with a cascade so missing glyphs still render.
        func editorFont(size: CGFloat, bytes: [UInt8], resolveTable: (Int) -> Data?) -> NSFont? {
            guard let face = PDFFontResolver.editorFont(embedded: embeddedProgram, traits: traits, size: size)
            else { return nil }
            guard !bytes.isEmpty else { return face }
            if bytePreviewConflicts(face, bytes: bytes) {
                return PDFFontResolver.editorFont(embedded: .absent, traits: traits, size: size) ?? face
            }
            guard let editorCIDMap, bytes.count.isMultiple(of: 2) else { return face }

            // A subset's Unicode cmap can resolve a letter to another *present* glyph,
            // bypassing font fallback. Check plain ASCII letters/digits only. Ligatures,
            // shaped text, missing glyphs and duplicate outlines are inconclusive.
            let font = face as CTFont
            let glyphCount = CTFontGetGlyphCount(font)
            var seen = Set<Int>()
            for i in stride(from: 0, to: bytes.count, by: 2) {
                let cid = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
                guard seen.insert(cid).inserted, let text = toUnicodeMap[cid],
                      text.utf16.count == 1, var unit = text.utf16.first,
                      (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit),
                      let expected = editorCIDMap.glyph(for: cid, resolve: resolveTable), expected != 0,
                      Int(expected) < glyphCount else { continue }
                var actual: CGGlyph = 0
                guard CTFontGetGlyphsForCharacters(font, &unit, &actual, 1),
                      actual != 0, actual != expected, Int(actual) < glyphCount,
                      let pagePath = CTFontCreatePathForGlyph(font, expected, nil), !pagePath.isEmpty,
                      let editorPath = CTFontCreatePathForGlyph(font, actual, nil), !editorPath.isEmpty,
                      pagePath != editorPath else { continue }
                // Change only this fragment's preview. Retain the PDF resource, codes,
                // /ToUnicode and original widths for encoding and write-back.
                return PDFFontResolver.editorFont(embedded: .absent, traits: traits, size: size) ?? face
            }
            return face
        }

        func widthEm(forCode code: Int, fallbackByte: UInt8? = nil) -> CGFloat {
            if let w = widthsByCode[code] {
                return w * fontMatrixScaleX
            }
            if hasExplicitWidths && defaultWidth > 0 {
                return defaultWidth * fontMatrixScaleX
            }
            if !hasExplicitWidths,
               let b = fallbackByte,
               let sc = PDFFontEncoder.winAnsiScalar(for: b),
               let nsFont = NSFont(name: baseFont, size: 1000.0) ?? PDFFontResolver.standInFont(for: traits, size: 1000.0) {
                var u16 = Array(String(Character(sc)).utf16)
                var glyphs = [CGGlyph](repeating: 0, count: u16.count)
                let ctFont = nsFont as CTFont
                if CTFontGetGlyphsForCharacters(ctFont, &u16, &glyphs, u16.count), glyphs[0] != 0 {
                    var adv = CGSize.zero
                    CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyphs, &adv, 1)
                    if adv.width > 0 {
                        return adv.width / 1000.0
                    }
                }
            }
            if let b = fallbackByte {
                switch b {
                case 32: return 0.278
                case 105, 108, 116, 102, 114, 73, 49, 46, 44, 58, 59, 33, 124, 39, 106: return 0.28
                case 109, 119, 77, 87, 64, 37: return 0.83
                case 65...90: return 0.67
                default: return 0.556
                }
            }
            return 0.556
        }

        func decodeBytesToUnicode(_ decoded: [UInt8]) -> (text: String, mappedCount: Int, unmappedCount: Int) {
            guard !decoded.isEmpty else { return ("", 0, 0) }
            var out = ""
            var mapped = 0
            var unmapped = 0

            let step: Int
            if !toUnicodeMap.isEmpty {
                step = (toUnicodeCodeByteLen == 2 || (toUnicodeCodeByteLen == 0 && isTwoByteEncoding)) ? 2 : 1
            } else {
                step = isTwoByteEncoding ? 2 : 1
            }

            if step == 2 {
                var k = 0
                while k + 1 < decoded.count {
                    let code = (Int(decoded[k]) << 8) | Int(decoded[k + 1])
                    if let u = toUnicodeMap[code] {
                        out += u
                        mapped += 1
                    } else {
                        unmapped += 1
                    }
                    k += 2
                }
                return (out, mapped, unmapped + decoded.count % 2)
            }

            for b in decoded {
                let code = Int(b)
                if let u = toUnicodeMap[code] {
                    out += u
                    mapped += 1
                } else if let diff = encodingDiffs[code] {
                    out += diff
                    mapped += 1
                } else if needsUnicodeMap {
                    unmapped += 1
                } else if !toUnicodeMap.isEmpty {
                    // Font has an explicit /ToUnicode CMap but this code wasn't mapped
                    if b == 32 {
                        out += " "
                        mapped += 1
                    } else {
                        unmapped += 1
                    }
                } else if baseEncoding == "MacRomanEncoding" {
                    if let s = String(bytes: [b], encoding: .macOSRoman) {
                        out += s
                        mapped += 1
                    } else {
                        unmapped += 1
                    }
                } else {
                    if let s = String(bytes: [b], encoding: .windowsCP1252) {
                        out += s
                        mapped += 1
                    } else if b >= 0x20 && b <= 0x7E {
                        out.append(Character(UnicodeScalar(b)))
                        mapped += 1
                    } else {
                        unmapped += 1
                    }
                }
            }
            return (out, mapped, unmapped)
        }
    }

    static func hasAmbiguousByteMap(_ map: [Int: String], in program: PDFFontResolver.EmbeddedProgram) -> Bool {
        guard (2...94).contains(map.count), let descriptor = program.descriptor,
              map.allSatisfy({ code, text in
                  (33...126).contains(code) && text.utf8.count == 1 && text.utf8.first == UInt8(code)
                      && !text.contains(where: { $0.isLetter || $0.isNumber })
              }) else { return false }
        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        func glyph(_ value: Int) -> CGGlyph? {
            var unit = UniChar(value)
            var g: CGGlyph = 0
            return CTFontGetGlyphsForCharacters(font, &unit, &g, 1) && g > 0 ? g : nil
        }
        let letters = Set((Array(65...90) + Array(97...122)).compactMap(glyph))
        var conflicts = Set<CGGlyph>()
        for code in map.keys {
            guard let id = glyph(code), letters.contains(id),
                  CTFontCreatePathForGlyph(font, id, nil)?.isEmpty == false else { continue }
            conflicts.insert(id)
            if conflicts.count >= 2 { return true }
        }
        return false
    }

    static func stripSubsetFontPrefix(_ name: String) -> String {
        let chars = Array(name)
        if chars.count > 7 && chars[6] == "+" {
            let allUpper = chars[0..<6].allSatisfy { $0.isASCII && $0.isUppercase }
            if allUpper {
                return String(chars[7...])
            }
        }
        return name
    }

    static func normalizeEditableFontFamily(baseFont: String, fontFamily: String?) -> String? {
        let raw = (fontFamily?.isEmpty == false ? fontFamily! : baseFont).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let stripped = stripSubsetFontPrefix(raw)
        let lower = stripped.lowercased()
        // macOS internal system fonts (e.g. .SFNS-Regular_wdth_...) should not be instantiated by raw internal name
        if stripped.hasPrefix(".") || lower.contains("sfns") || lower.hasPrefix("sfpro") || lower.hasPrefix("sfcompact") {
            return nil
        }
        if lower.contains("times") { return "Times New Roman" }
        if lower.contains("helvetica") { return "Helvetica" }
        if lower.contains("arial") { return "Arial" }
        if lower.contains("courier") { return "Courier" }
        if lower.contains("palatino") { return "Palatino" }
        if lower.contains("georgia") { return "Georgia" }
        if lower.contains("verdana") { return "Verdana" }
        if lower.contains("trebuchet") { return "Trebuchet MS" }
        if lower.contains("garamond") { return "Garamond" }
        if lower.contains("baskerville") { return "Baskerville" }
        if lower.contains("avenirnext") || lower.contains("avenir next") { return "Avenir Next" }
        if lower.contains("avenir") { return "Avenir" }
        if lower.contains("menlo") { return "Menlo" }
        if lower.contains("monaco") { return "Monaco" }
        if lower.contains("calibri") { return "Calibri" }
        if lower.contains("cambria") { return "Cambria" }
        if lower.contains("optima") { return "Optima" }
        if lower.contains("futura") { return "Futura" }
        if lower.contains("gill") { return "Gill Sans" }

        // Strip common PostScript style suffixes
        var candidate = stripped
        if let comma = candidate.firstIndex(of: ",") {
            candidate = String(candidate[..<comma])
        }
        for suffix in [
            "-BoldOblique", "-BoldItalic", "-SemiBoldItalic", "-DemiBoldItalic",
            "-Bold", "-Italic", "-Oblique", "-Regular", "-Roman", "-Medium",
            "-SemiBold", "-DemiBold", "-Light", "-Black", "-Heavy", "PSMT", "MT"
        ] {
            if candidate.hasSuffix(suffix) {
                candidate = String(candidate.dropLast(suffix.count))
                break
            }
        }
        candidate = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
        guard !candidate.isEmpty, !candidate.hasPrefix(".") else { return nil }
        return candidate
    }

    static func decodePDFStringValue(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        let rawBytes = [UInt8](trimmed.utf8)
        let fakeTok = StreamToken(kind: .literal, range: 0..<rawBytes.count)
        let decoded = decodePDFStringBytes(token: fakeTok, in: rawBytes)
        guard !decoded.isEmpty else { return nil }
        if decoded.count >= 2 && decoded[0] == 0xFE && decoded[1] == 0xFF {
            let utf16Data = Data(decoded.dropFirst(2))
            return String(data: utf16Data, encoding: .utf16BigEndian)
        }
        if decoded.count >= 2 && decoded[0] == 0xFF && decoded[1] == 0xFE {
            let utf16Data = Data(decoded.dropFirst(2))
            return String(data: utf16Data, encoding: .utf16LittleEndian)
        }
        if let s = String(bytes: decoded, encoding: .utf8) {
            return s
        }
        return String(bytes: decoded, encoding: .windowsCP1252)
    }

    static func resolveArrayString(forKey key: String, in dictStr: String, parser: inout PDFIncrementalFile) -> String? {
        if let inlineArr = parseArrayValue(forKey: key, in: dictStr) {
            return inlineArr
        }
        if let ref = parseRef(forKey: key, in: dictStr),
           let body = parser.objectBody(objNum: ref),
           let str = String(data: body, encoding: .isoLatin1) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") { return trimmed }
        }
        return nil
    }

    static func parseType0WidthsArray(_ arrStr: String) -> [Int: CGFloat] {
        var widths: [Int: CGFloat] = [:]
        let bytes = [UInt8](arrStr.utf8)
        let tokens = tokenizeContentStream(bytes)
        guard let outer = tokens.first, outer.kind == .array else { return widths }
        let items = tokenizeTJArrayInner(arrayTok: outer, in: bytes)
        var i = 0
        while i < items.count {
            guard items[i].kind == .number, let firstNum = items[i].number(in: bytes) else {
                i += 1
                continue
            }
            let cFirst = Int(firstNum.rounded())
            if i + 1 < items.count && items[i + 1].kind == .array {
                // Format 1: c [w1 w2 ... wn]
                let sub = tokenizeTJArrayInner(arrayTok: items[i + 1], in: bytes)
                var cid = cFirst
                for s in sub {
                    if s.kind == .number, let w = s.number(in: bytes) {
                        widths[cid] = w
                        cid += 1
                    }
                }
                i += 2
            } else if i + 2 < items.count,
                      items[i + 1].kind == .number, let lastNum = items[i + 1].number(in: bytes),
                      items[i + 2].kind == .number, let w = items[i + 2].number(in: bytes) {
                // Format 2: cFirst cLast w
                let cLast = Int(lastNum.rounded())
                if cLast >= cFirst && (cLast - cFirst) <= 65536 {
                    for cid in cFirst...cLast {
                        widths[cid] = w
                    }
                }
                i += 3
            } else {
                i += 1
            }
        }
        return widths
    }

    static func decodeHexToInt(_ hexToken: StreamToken, in bytes: [UInt8]) -> (value: Int, byteLen: Int)? {
        let decoded = decodePDFStringBytes(token: hexToken, in: bytes)
        guard !decoded.isEmpty, decoded.count <= 4 else { return nil }
        var val = 0
        for b in decoded { val = (val << 8) | Int(b) }
        return (val, decoded.count)
    }

    static func decodeUTF16BEHexToken(_ hexToken: StreamToken, in bytes: [UInt8]) -> String? {
        let decoded = decodePDFStringBytes(token: hexToken, in: bytes)
        guard !decoded.isEmpty else { return nil }
        if decoded.count == 1 {
            return String(Character(UnicodeScalar(decoded[0])))
        }
        let evenCount = decoded.count - (decoded.count % 2)
        return String(data: Data(decoded.prefix(evenCount)), encoding: .utf16BigEndian)
    }

    static func parseToUnicodeCMap(_ cmapData: Data) -> (map: [Int: String], codeByteLen: Int) {
        let bytes = [UInt8](cmapData)
        let tokens = tokenizeContentStream(bytes)
        var map: [Int: String] = [:]
        var detectedByteLen = 0

        enum Section { case none, codespace, bfchar, bfrange }
        var section: Section = .none
        var pending: [StreamToken] = []

        func flushBFChar() {
            var i = 0
            while i + 1 < pending.count {
                if let src = decodeHexToInt(pending[i], in: bytes),
                   let dst = decodeUTF16BEHexToken(pending[i + 1], in: bytes) {
                    if detectedByteLen == 0 { detectedByteLen = src.byteLen }
                    map[src.value] = dst
                }
                i += 2
            }
            pending.removeAll(keepingCapacity: true)
        }

        func flushBFRange() {
            var i = 0
            while i + 2 < pending.count {
                guard let lo = decodeHexToInt(pending[i], in: bytes),
                      let hi = decodeHexToInt(pending[i + 1], in: bytes),
                      hi.value >= lo.value, (hi.value - lo.value) <= 4096 else {
                    i += 3
                    continue
                }
                if detectedByteLen == 0 { detectedByteLen = lo.byteLen }
                let dstTok = pending[i + 2]
                if dstTok.kind == .array {
                    let arrItems = tokenizeTJArrayInner(arrayTok: dstTok, in: bytes)
                    for (offset, item) in arrItems.enumerated() {
                        let cid = lo.value + offset
                        if cid > hi.value { break }
                        if let u = decodeUTF16BEHexToken(item, in: bytes) {
                            map[cid] = u
                        }
                    }
                } else if dstTok.kind == .literal {
                    let baseBytes = decodePDFStringBytes(token: dstTok, in: bytes)
                    if baseBytes.count >= 2 && baseBytes.count % 2 == 0 {
                        var units: [UInt16] = []
                        for k in stride(from: 0, to: baseBytes.count, by: 2) {
                            units.append((UInt16(baseBytes[k]) << 8) | UInt16(baseBytes[k + 1]))
                        }
                        if let lastUnit = units.last {
                            for cid in lo.value...hi.value {
                                let delta = cid - lo.value
                                let nextLast = Int(lastUnit) + delta
                                guard nextLast <= 0xFFFF else { break }
                                var curUnits = units
                                curUnits[curUnits.count - 1] = UInt16(nextLast)
                                map[cid] = String(utf16CodeUnits: curUnits, count: curUnits.count)
                            }
                        }
                    }
                }
                i += 3
            }
            pending.removeAll(keepingCapacity: true)
        }

        for tok in tokens {
            if tok.kind == .word, let w = tok.string(in: bytes) {
                switch w {
                case "begincodespacerange":
                    section = .codespace; pending.removeAll(keepingCapacity: true)
                case "endcodespacerange":
                    if let first = pending.first, let info = decodeHexToInt(first, in: bytes) {
                        detectedByteLen = info.byteLen
                    }
                    section = .none; pending.removeAll(keepingCapacity: true)
                case "beginbfchar":
                    section = .bfchar; pending.removeAll(keepingCapacity: true)
                case "endbfchar":
                    flushBFChar(); section = .none
                case "beginbfrange":
                    section = .bfrange; pending.removeAll(keepingCapacity: true)
                case "endbfrange":
                    flushBFRange(); section = .none
                default:
                    break
                }
            } else if section != .none {
                if tok.kind == .literal || tok.kind == .array {
                    pending.append(tok)
                }
            }
        }
        return (map, detectedByteLen)
    }

    static let standardASCIIGlyphNames: [Int: String] = [
        0x20: "space", 0x21: "exclam", 0x22: "quotedbl", 0x23: "numbersign", 0x24: "dollar",
        0x25: "percent", 0x26: "ampersand", 0x27: "quotesingle", 0x28: "parenleft", 0x29: "parenright",
        0x2A: "asterisk", 0x2B: "plus", 0x2C: "comma", 0x2D: "hyphen", 0x2E: "period", 0x2F: "slash",
        0x3A: "colon", 0x3B: "semicolon", 0x3C: "less", 0x3D: "equal", 0x3E: "greater", 0x3F: "question",
        0x40: "at", 0x5B: "bracketleft", 0x5C: "backslash", 0x5D: "bracketright", 0x5E: "asciicircum",
        0x5F: "underscore", 0x60: "grave", 0x7B: "braceleft", 0x7C: "bar", 0x7D: "braceright",
        0x7E: "asciitilde", 0x30: "zero", 0x31: "one", 0x32: "two", 0x33: "three", 0x34: "four",
        0x35: "five", 0x36: "six", 0x37: "seven", 0x38: "eight", 0x39: "nine"
    ]

    static func baselineGlyphNames(forBaseEncoding encodingName: String?) -> [Int: String] {
        guard let encodingName,
              encodingName == "WinAnsiEncoding" || encodingName == "MacRomanEncoding" || encodingName == "StandardEncoding" else {
            return [:]
        }
        var names = standardASCIIGlyphNames
        for code in 0x41...0x5A {
            if let sc = UnicodeScalar(code) { names[code] = String(sc) }
        }
        for code in 0x61...0x7A {
            if let sc = UnicodeScalar(code) { names[code] = String(sc) }
        }
        return names
    }

    static func glyphNameToUnicode(_ name: String) -> String? {
        switch name {
        case "space", "nbspace": return " "
        case "bullet": return "•"
        case "endash": return "–"
        case "emdash": return "—"
        case "minus", "hyphen": return "-"
        case "quotedblleft": return "“"
        case "quotedblright": return "”"
        case "quoteleft": return "‘"
        case "quoteright", "quotesingle": return "’"
        case "ellipsis": return "…"
        case "fi": return "fi"
        case "fl": return "fl"
        case "ff": return "ff"
        case "ffi": return "ffi"
        case "ffl": return "ffl"
        case "degree": return "°"
        case "plusminus": return "±"
        case "multiply": return "×"
        case "divide": return "÷"
        case "lessequal": return "≤"
        case "greaterequal": return "≥"
        case "notequal": return "≠"
        case "approxequal": return "≈"
        case "arrowright": return "→"
        case "arrowleft": return "←"
        case "arrowup": return "↑"
        case "arrowdown": return "↓"
        case "alpha": return "α"
        case "beta": return "β"
        case "gamma": return "γ"
        case "delta": return "δ"
        case "mu", "micro": return "μ"
        case "Delta": return "Δ"
        default:
            if name.hasPrefix("uni") && name.count == 7,
               let code = UInt32(name.dropFirst(3), radix: 16),
               let sc = UnicodeScalar(code) {
                return String(Character(sc))
            }
            if name.count == 1 { return name }
            return nil
        }
    }

    static func parseEncodingDifferences(_ arrStr: String) -> (unicodeByCode: [Int: String], glyphNameByCode: [Int: String]) {
        var unicodeDiffs: [Int: String] = [:]
        var glyphNames: [Int: String] = [:]
        let bytes = [UInt8](arrStr.utf8)
        let tokens = tokenizeContentStream(bytes)
        guard let outer = tokens.first, outer.kind == .array else { return (unicodeDiffs, glyphNames) }
        let items = tokenizeTJArrayInner(arrayTok: outer, in: bytes)
        var code = 0
        for item in items {
            if item.kind == .number, let n = item.number(in: bytes) {
                code = Int(n.rounded())
            } else if item.kind == .name, var gName = item.string(in: bytes) {
                if gName.hasPrefix("/") { gName.removeFirst() }
                if !gName.isEmpty {
                    glyphNames[code] = gName
                    if let u = glyphNameToUnicode(gName) {
                        unicodeDiffs[code] = u
                    }
                }
                code += 1
            }
        }
        return (unicodeDiffs, glyphNames)
    }

    static func loadFontMetrics(resourcesData: Data?, parser: inout PDFIncrementalFile, cacheHandle: DocumentCacheHandle? = nil) -> [String: PDFFontMetricsInfo] {
        guard let resourcesData, let resStr = String(data: resourcesData, encoding: .isoLatin1) else { return [:] }
        let fontDictStr: String?
        if let fRef = parseRef(forKey: "Font", in: resStr),
           let body = parser.objectBody(objNum: fRef),
           let dRange = topLevelDictionaryRange(in: body) {
            fontDictStr = String(bytes: body[dRange], encoding: .isoLatin1)
        } else {
            fontDictStr = extractDictValue(forKey: "Font", in: resStr)
        }
        guard let fontDictStr else { return [:] }

        var result: [String: PDFFontMetricsInfo] = [:]
        for entry in parseTopLevelDictEntries(in: fontDictStr) {
            let resourceName = entry.key
            let fDictStr: String
            let valTrimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if valTrimmed.hasPrefix("<<") {
                fDictStr = valTrimmed
            } else {
                let parts = valTrimmed.split(whereSeparator: { $0.isWhitespace })
                guard parts.count == 3, parts[2] == "R", let objNum = Int(parts[0]),
                      let body = parser.objectBody(objNum: objNum),
                      let dRange = topLevelDictionaryRange(in: body),
                      let dStr = String(bytes: body[dRange], encoding: .isoLatin1) else {
                    continue
                }
                fDictStr = dStr
            }

            let subtype = parseNameValue(forKey: "Subtype", in: fDictStr) ?? ""
            let isType0 = (subtype == "Type0")
            let rawBaseFont = parseNameValue(forKey: "BaseFont", in: fDictStr) ?? ""

            // Type3 /FontMatrix (default 1/1000 = 0.001 for Type1/TrueType/Type0)
            var fontMatrixScaleX: CGFloat = 0.001
            if subtype == "Type3",
               let fmArr = resolveArrayString(forKey: "FontMatrix", in: fDictStr, parser: &parser) {
                let nums = fmArr.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .split(whereSeparator: { $0.isWhitespace })
                    .compactMap { Double($0) }
                if nums.count == 6 && abs(nums[0]) > 1e-8 {
                    fontMatrixScaleX = CGFloat(abs(nums[0]))
                }
            }

            // A Type 3 font has no font program: each glyph is a content-stream procedure in
            // `/CharProcs`. A character it has no procedure for cannot be drawn at all, and there
            // is nothing to substitute into, so the defined names are the whole story.
            var charProcNames: Set<String>? = nil
            if subtype == "Type3" {
                var names: Set<String> = []
                if let procsStr = parser.resolveDictValue(forKey: "CharProcs", in: fDictStr)
                    ?? extractDictValue(forKey: "CharProcs", in: fDictStr) {
                    let ns = procsStr as NSString
                    if let regex = cachedRegex("/([A-Za-z0-9_.+-]+)\\s*(?:\\d+\\s+\\d+\\s+R|<<)") {
                        for match in regex.matches(in: procsStr, range: NSRange(location: 0, length: ns.length)) {
                            names.insert(ns.substring(with: match.range(at: 1)))
                        }
                    }
                }
                charProcNames = names
            }

            // Resolve CIDFont (for Type0) and FontDescriptor
            var cidDictStr: String? = nil
            if isType0, let descArrStr = resolveArrayString(forKey: "DescendantFonts", in: fDictStr, parser: &parser) {
                let ns = descArrStr as NSString
                if let rx = cachedRegex("(\\d+)\\s+\\d+\\s+R"),
                   let m = rx.firstMatch(in: descArrStr, range: NSRange(location: 0, length: ns.length)),
                   let cidObjNum = Int(ns.substring(with: m.range(at: 1))),
                   let cidBody = parser.objectBody(objNum: cidObjNum),
                   let cidRange = topLevelDictionaryRange(in: cidBody) {
                    cidDictStr = String(bytes: cidBody[cidRange], encoding: .isoLatin1)
                }
            }

            let fdHostDict = cidDictStr ?? fDictStr
            var fdDictStr: String? = nil
            if let fdRef = parseRef(forKey: "FontDescriptor", in: fdHostDict),
               let fdBody = parser.objectBody(objNum: fdRef),
               let fdRange = topLevelDictionaryRange(in: fdBody) {
                fdDictStr = String(bytes: fdBody[fdRange], encoding: .isoLatin1)
            } else if let inlineFD = extractDictValue(forKey: "FontDescriptor", in: fdHostDict) {
                fdDictStr = inlineFD
            }

            let fontWeight = fdDictStr.flatMap { parseNumber(forKey: "FontWeight", in: $0) }.map { CGFloat($0) }
            let italicAngle = fdDictStr.flatMap { parseNumber(forKey: "ItalicAngle", in: $0) }.map { CGFloat($0) } ?? 0
            let flags = fdDictStr.flatMap { parseInt(forKey: "Flags", in: $0) } ?? 0
            let fdFontName = fdDictStr.flatMap { parseNameValue(forKey: "FontName", in: $0) } ?? ""
            let fdFontFamily = fdDictStr.flatMap { lastTopLevelDictValue(forKey: "FontFamily", in: $0) }.flatMap { decodePDFStringValue($0) }
            let missingWidth = fdDictStr.flatMap { parseNumber(forKey: "MissingWidth", in: $0) }.map { CGFloat($0) }

            let effectiveBaseFont = stripSubsetFontPrefix(!rawBaseFont.isEmpty ? rawBaseFont : fdFontName)
            let lowerName = effectiveBaseFont.lowercased()

            // Prioritize explicit /FontDescriptor /FontWeight (>= 600 bold, < 600 regular) over misleading variable-font names
            // (e.g. Dors Summary.pdf uses `.SFNS-Regular_wdth..._wght2580000` with `/FontWeight 600` for headings and `/FontWeight 400` for body!).
            let isBold: Bool
            if let w = fontWeight, w > 0 {
                isBold = (w >= 600.0)
            } else {
                let forceBoldFlag = (flags & (1 << 18)) != 0
                isBold = forceBoldFlag ||
                    lowerName.contains("bold") ||
                    lowerName.contains("black") ||
                    lowerName.contains("heavy") ||
                    lowerName.contains("semibold") ||
                    lowerName.contains("demibold") ||
                    lowerName.contains("demi") ||
                    lowerName.hasSuffix("-bd")
            }

            let italicFlag = (flags & (1 << 6)) != 0
            let isItalic = abs(italicAngle) > 1.0 || italicFlag ||
                lowerName.contains("italic") || lowerName.contains("oblique") || lowerName.contains("slant")

            let fontFamily = normalizeEditableFontFamily(baseFont: effectiveBaseFont, fontFamily: fdFontFamily)

            // Parse /ToUnicode CMap
            var toUnicodeMap: [Int: String] = [:]
            var toUnicodeByteLen = 0
            if let tuRef = parseRef(forKey: "ToUnicode", in: fDictStr),
               let tuBody = parser.objectBody(objNum: tuRef),
               let tuDictRange = topLevelDictionaryRange(in: tuBody),
               let tuDictStr = String(bytes: tuBody[tuDictRange], encoding: .isoLatin1),
               let cmapData = decompressStreamObject(
                   tuBody,
                   dictStr: tuDictStr,
                   resolvedLength: parser.resolveIntValue(forKey: "Length", in: tuDictStr),
                   resolvedDecodeParms: parser.resolveDictValue(forKey: "DecodeParms", in: tuDictStr),
                   resolvedFilters: parser.resolveFilterNames(in: tuDictStr)
               ) {
                let parsed = parseToUnicodeCMap(cmapData)
                toUnicodeMap = parsed.map
                toUnicodeByteLen = parsed.codeByteLen
            }

            // Parse /Encoding & /Differences
            var baseEncoding = parseNameValue(forKey: "Encoding", in: fDictStr)
            var encodingDiffs: [Int: String] = [:]
            var encodingGlyphNames: [Int: String] = [:]
            var encDictStr: String? = nil
            if baseEncoding == nil {
                if let encRef = parseRef(forKey: "Encoding", in: fDictStr),
                   let encBody = parser.objectBody(objNum: encRef),
                   let encRange = topLevelDictionaryRange(in: encBody) {
                    encDictStr = String(bytes: encBody[encRange], encoding: .isoLatin1)
                } else {
                    encDictStr = extractDictValue(forKey: "Encoding", in: fDictStr)
                }
                if let encDictStr {
                    baseEncoding = parseNameValue(forKey: "BaseEncoding", in: encDictStr)
                    encodingGlyphNames = baselineGlyphNames(forBaseEncoding: baseEncoding)
                    if let diffArr = resolveArrayString(forKey: "Differences", in: encDictStr, parser: &parser) {
                        let parsed = parseEncodingDifferences(diffArr)
                        for (k, v) in parsed.unicodeByCode { encodingDiffs[k] = v }
                        for (k, v) in parsed.glyphNameByCode { encodingGlyphNames[k] = v }
                    }
                }
            } else {
                encodingGlyphNames = baselineGlyphNames(forBaseEncoding: baseEncoding)
            }

            // Parse Widths
            var widthsByCode: [Int: CGFloat] = [:]
            var defaultWidth: CGFloat = missingWidth ?? 0
            if isType0 {
                if let cidDictStr {
                    defaultWidth = parseNumber(forKey: "DW", in: cidDictStr).map { CGFloat($0) } ?? 1000.0
                    if let wArr = resolveArrayString(forKey: "W", in: cidDictStr, parser: &parser) {
                        widthsByCode = parseType0WidthsArray(wArr)
                    }
                } else {
                    defaultWidth = 1000.0
                }
            } else {
                let firstChar = parseInt(forKey: "FirstChar", in: fDictStr) ?? 0
                if let wArr = resolveArrayString(forKey: "Widths", in: fDictStr, parser: &parser) {
                    let nums = wArr.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                        .split(whereSeparator: { $0.isWhitespace })
                        .compactMap { Double($0) }
                    for (idx, w) in nums.enumerated() {
                        widthsByCode[firstChar + idx] = CGFloat(w)
                    }
                }
            }

            let isTwoByteEncoding: Bool
            if isType0 {
                if toUnicodeByteLen == 1 {
                    isTwoByteEncoding = false
                } else {
                    isTwoByteEncoding = true
                }
            } else {
                isTwoByteEncoding = (toUnicodeByteLen == 2)
            }

            // Simple fonts (Type 3 / WinAnsi simple TrueType/Type1) without an explicit /ToUnicode
            // CMap still carry a deterministic 1-byte encoding via `/Differences` and `/BaseEncoding`.
            if !isType0 && toUnicodeMap.isEmpty {
                var synthesized: [Int: String] = encodingDiffs
                let symbolicBytes = subtype == "TrueType" && (flags & 4) != 0
                let useWinAnsiBase = baseEncoding == "WinAnsiEncoding"
                    || (baseEncoding == nil && subtype != "Type3" && !symbolicBytes)
                if useWinAnsiBase, !widthsByCode.isEmpty {
                    for code in widthsByCode.keys where synthesized[code] == nil && (0...255).contains(code) {
                        if let sc = PDFFontEncoder.winAnsiScalar(for: UInt8(code)) {
                            synthesized[code] = String(Character(sc))
                        }
                    }
                }
                if !synthesized.isEmpty {
                    toUnicodeMap = synthesized
                    toUnicodeByteLen = 1
                }
            }

            let embeddedProgram = loadEmbeddedFontProgram(
                fontDescriptorDict: fdDictStr,
                parser: &parser,
                cacheHandle: cacheHandle
            )
            var editorCIDMap: EditorCIDMap?
            if isType0, isTwoByteEncoding, baseEncoding == "Identity-H", !toUnicodeMap.isEmpty,
               embeddedProgram.descriptor != nil, let cidDictStr {
                editorCIDMap = Self.editorCIDMap(for: cidDictStr)
            }

            // /Widths is indexed by PDF code. Candidate system fonts are measured
            // against Unicode. Comparing a letter's advance with that of punctuation
            // can select a much wider substitute and introduce phantom word spaces.
            var matchingWidths = widthsByCode
            if subtype == "TrueType", flags & 4 != 0, baseEncoding == nil, !toUnicodeMap.isEmpty {
                matchingWidths = [:]
                for (code, text) in toUnicodeMap where text.utf16.count == 1 {
                    guard let unit = text.utf16.first, (32...126).contains(unit),
                          let width = widthsByCode[code], width > 0 else { continue }
                    matchingWidths[Int(unit)] = min(width, matchingWidths[Int(unit)] ?? width)
                }
            }
            result[resourceName] = PDFFontMetricsInfo(
                resourceName: resourceName,
                subtype: subtype,
                isType0: isType0,
                isTwoByteEncoding: isTwoByteEncoding,
                baseFont: effectiveBaseFont,
                fontFamily: fontFamily,
                fontWeight: fontWeight,
                isBold: isBold,
                isItalic: isItalic,
                fontMatrixScaleX: fontMatrixScaleX,
                defaultWidth: defaultWidth,
                widthsByCode: widthsByCode,
                hasExplicitWidths: !widthsByCode.isEmpty || isType0,
                toUnicodeMap: toUnicodeMap,
                toUnicodeCodeByteLen: toUnicodeByteLen,
                baseEncoding: baseEncoding,
                encodingDiffs: encodingDiffs,
                encodingGlyphNames: encodingGlyphNames,
                charProcNames: charProcNames,
                embeddedProgram: embeddedProgram,
                editorCIDMap: editorCIDMap,
                traits: PDFFontResolver.Traits(
                    baseFont: effectiveBaseFont,
                    family: fdFontFamily,
                    weight: fontWeight,
                    italicAngle: italicAngle,
                    flags: flags,
                    isBold: isBold,
                    isItalic: isItalic,
                    widthsByCode: matchingWidths
                ),
                ambiguousByteMap: subtype == "TrueType" && (flags & 4) != 0 && baseEncoding == nil
                    && encodingGlyphNames.isEmpty && hasAmbiguousByteMap(toUnicodeMap, in: embeddedProgram)
            )
        }
        return result
    }

    /// Reads the embedded font program from a `/FontDescriptor`, routed by which stream carries it.
    ///
    /// Opening a font program is not free, and the same resource recurs on page after page, so
    /// results are memoised per document against a hash of the program's own bytes. That keys on
    /// the font itself rather than on where it was found, so two pages sharing a font share the
    /// work even when they reference it under different resource names.
    static func loadEmbeddedFontProgram(
        fontDescriptorDict: String?,
        parser: inout PDFIncrementalFile,
        cacheHandle: DocumentCacheHandle?
    ) -> PDFFontResolver.EmbeddedProgram {
        guard let fontDescriptorDict else { return .absent }

        // Only one of these is present in a valid descriptor.
        let candidates: [(key: String, kind: PDFFontResolver.EmbeddedKind?)] = [
            ("FontFile2", .trueType),
            ("FontFile3", nil),   // kind depends on the stream's own /Subtype
            ("FontFile", .type1)
        ]

        for candidate in candidates {
            guard let ref = parseRef(forKey: candidate.key, in: fontDescriptorDict),
                  let body = parser.objectBody(objNum: ref),
                  let dictRange = topLevelDictionaryRange(in: body),
                  let dictStr = String(bytes: body[dictRange], encoding: .isoLatin1) else {
                continue
            }

            let kind = candidate.kind
                ?? PDFFontResolver.embeddedKindForFontFile3(
                    subtype: parseNameValue(forKey: "Subtype", in: dictStr)
                )

            // Bare CFF and Type 1 are not sfnt containers, so there is nothing to hand CoreText.
            // Say so without spending time inflating the stream.
            if kind == .bareCFF || kind == .type1 {
                return .unsupported(kind: kind)
            }

            guard let programData = decompressStreamObject(
                body,
                dictStr: dictStr,
                resolvedLength: parser.resolveIntValue(forKey: "Length", in: dictStr),
                resolvedDecodeParms: parser.resolveDictValue(forKey: "DecodeParms", in: dictStr),
                resolvedFilters: parser.resolveFilterNames(in: dictStr)
            ), !programData.isEmpty else {
                return .unsupported(kind: .strippedTrueType)
            }

            var hasher = Hasher()
            hasher.combine(programData.count)
            hasher.combine(programData)
            let programHash = hasher.finalize()

            if let cached = cacheHandle?.embeddedFont(forProgramHash: programHash) {
                return cached
            }
            let loaded = PDFFontResolver.loadEmbeddedProgram(programData, kind: kind)
            cacheHandle?.setEmbeddedFont(loaded, forProgramHash: programHash)
            return loaded
        }

        return .absent
    }

    // MARK: - Read-Only Content-Stream Text Line Inspector (True FontWeight, Unbroken Lines, Exact Baselines)

    /// One string as the page draws it, located on the page.
    struct ScannedTextFragment {
        let text: String
        /// Where the glyphs start and end on the baseline, including any text rise.
        let startBaselinePt: CGPoint
        let endBaselinePt: CGPoint
        /// The start point with the text rise removed: the baseline of the line it belongs to.
        let lineBaselinePt: CGPoint
        let pageRect: CGRect
        let fontSize: CGFloat
        let fontFamily: String?
        let isBold: Bool
        let isItalic: Bool
        let color: NSColor
        let angleRadians: CGFloat
        let renderingMode: Int
        /// Unit vector along the baseline, in page space.
        let uAlong: CGPoint
        /// Unit vector from the baseline towards the top of the glyphs, in page space.
        let uCross: CGPoint
        let resourceName: String?
        /// Text state in page points (see `scanTextFragments`).
        let charSpace: CGFloat
        let wordSpace: CGFloat
        let horizScale: CGFloat
        let textRise: CGFloat
        let colorSpec: PDFColorSpec?
        let editorFont: NSFont?

        var unverifiedCodes = false
        var hasActualText = false

        /// Position across the line, which is what separates one line from the next.
        var crossPosition: CGFloat { lineBaselinePt.x * uCross.x + lineBaselinePt.y * uCross.y }
        /// Position along the line.
        var alongPosition: CGFloat { startBaselinePt.x * uAlong.x + startBaselinePt.y * uAlong.y }
    }

    struct ScannedText {
        var visible: [ScannedTextFragment] = []
        var invisible: [ScannedTextFragment] = []
        var mapped = 0
        var unmapped = 0
    }

    /// Every piece of text a content stream draws, with where it sits on the page.
    ///
    /// One fragment per string: a `Tj` operand or one string element of a `TJ` array. With a
    /// `targetRect` only fragments overlapping it are kept (the click-time read); with none the
    /// whole stream is read, which is what the edit checks compare before and after a patch.
    static func scanTextFragments(
        contentData: Data,
        tokens: [StreamToken],
        formInfos: [String: FormXObjectInfo],
        fonts: [String: PDFFontMetricsInfo],
        parser parserIn: inout PDFIncrementalFile,
        targetRect: CGRect?,
        descendIntoForms: Bool = true
    ) -> ScannedText {
        var parser = parserIn
        defer { parserIn = parser }
        var result = ScannedText()

        // Resolve compressed CID tables only on a click, never on a page-wide scan
        // or a write. Avoid retaining a large copy on every page of a merged document.
        var editorTables: [Int: Data] = [:]
        func resolveEditorTable(_ ref: Int) -> Data? {
            if let cached = editorTables[ref] { return cached.isEmpty ? nil : cached }
            guard editorTables.count < 16 else { return nil } // 2 MiB maximum per click
            let bytes = loadEditorCIDTable(ref, parser: &parser)
            editorTables[ref] = bytes ?? Data()
            return bytes
        }

        func scanStream(
            _ streamData: Data,
            tokens: [StreamToken],
            formInfos: [String: FormXObjectInfo],
            fonts: [String: PDFFontMetricsInfo],
            initialCTM: CGAffineTransform,
            depth: Int
        ) {
            let bytes = [UInt8](streamData)
            var ctm = initialCTM
            var fillColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            // The fill in its original operator form, alongside the sRGB rendering above.
            var fillSpec: PDFColorSpec? = nil
            // The space most recently selected by `cs`, which a following sc/scn refers to.
            var fillColorSpaceName: String? = nil
            var textState = TextStateSnapshot()
            var textMatrix = CGAffineTransform.identity
            var lineMatrix = CGAffineTransform.identity

            var stateStack: [(
                ctm: CGAffineTransform,
                fill: NSColor,
                fillSpec: PDFColorSpec?,
                fillColorSpaceName: String?,
                text: TextStateSnapshot
            )] = []
            var operands: [StreamToken] = []

            var mcDepth = 0
            var activeEIDepth: Int? = nil
            var activeEIActualText: String? = nil
            var activeEIBold: Bool? = nil
            var activeEIItalic: Bool? = nil
            var activeEIFamily: String? = nil
            var markedLine: (origin: CGAffineTransform, width: CGFloat)?

            // With no target every fragment is kept: that is the whole-page read the edit checks use.
            let tCorners: [CGPoint]? = targetRect.map { targetRect in [
                CGPoint(x: targetRect.minX, y: targetRect.minY),
                CGPoint(x: targetRect.maxX, y: targetRect.minY),
                CGPoint(x: targetRect.maxX, y: targetRect.maxY),
                CGPoint(x: targetRect.minX, y: targetRect.maxY)
            ] }

            func considerSegment(
                decodedBytes: [UInt8],
                overrideText: String?,
                segStartTS: CGFloat,
                segAdvTS: CGFloat,
                trm: CGAffineTransform,
                denom: CGFloat,
                metrics: PDFFontMetricsInfo?,
                effectiveRenderingMode: Int
            ) {
                let aLen = hypot(trm.a, trm.b)
                let cLen = hypot(trm.c, trm.d)
                guard aLen > 1e-4, cLen > 1e-4 else { return }
                let uAlong = CGPoint(x: trm.a / aLen, y: trm.b / aLen)
                let uCross = CGPoint(x: trm.c / cLen, y: trm.d / cLen)

                let x0Em = segStartTS / denom
                let x1Em = (segStartTS + segAdvTS) / denom
                let startPt = CGPoint(x: x0Em, y: 0).applying(trm)
                let endPt = CGPoint(x: x1Em, y: 0).applying(trm)
                let pBL = CGPoint(x: x0Em, y: -0.22).applying(trm)
                let pTL = CGPoint(x: x0Em, y: 0.80).applying(trm)
                let pBR = CGPoint(x: x1Em, y: -0.22).applying(trm)
                let pTR = CGPoint(x: x1Em, y: 0.80).applying(trm)

                let minX = min(min(pBL.x, pTL.x), min(pBR.x, pTR.x))
                let maxX = max(max(pBL.x, pTL.x), max(pBR.x, pTR.x))
                let minY = min(min(pBL.y, pTL.y), min(pBR.y, pTR.y))
                let maxY = max(max(pBL.y, pTL.y), max(pBR.y, pTR.y))
                let segRect = CGRect(x: minX, y: minY, width: max(0.5, maxX - minX), height: max(1.0, maxY - minY))

                let dotAlong: (CGPoint) -> CGFloat = { $0.x * uAlong.x + $0.y * uAlong.y }
                let dotCross: (CGPoint) -> CGFloat = { $0.x * uCross.x + $0.y * uCross.y }

                if let tCorners {
                    let tAlongVals = tCorners.map(dotAlong)
                    let tCrossVals = tCorners.map(dotCross)
                    let tAlongMin = tAlongVals.min()!
                    let tAlongMax = tAlongVals.max()!
                    let tCrossMin = tCrossVals.min()!
                    let tCrossMax = tCrossVals.max()!

                    let sCross0 = dotCross(pBL)
                    let sCross1 = dotCross(pTL)
                    let sCrossMin = min(sCross0, sCross1)
                    let sCrossMax = max(sCross0, sCross1)
                    let sCrossMid = dotCross(CGPoint(x: x0Em, y: 0.35).applying(trm))
                    let crossH = max(1.0, sCrossMax - sCrossMin)
                    let crossOv = max(0, min(sCrossMax, tCrossMax + 1.5) - max(sCrossMin, tCrossMin - 1.5))
                    let crossOK = (sCrossMid >= tCrossMin - 1.5 && sCrossMid <= tCrossMax + 1.5) || (crossOv / crossH >= 0.50)
                    guard crossOK else { return }

                    let sAlong0 = dotAlong(startPt)
                    let sAlong1 = dotAlong(endPt)
                    let sAlongMin = min(sAlong0, sAlong1)
                    let sAlongMax = max(sAlong0, sAlong1)
                    let sAlongMid = (sAlongMin + sAlongMax) * 0.5
                    let sAlongW = max(1.0, sAlongMax - sAlongMin)
                    let alongOv = max(0, min(sAlongMax, tAlongMax + 2.0) - max(sAlongMin, tAlongMin - 2.0))
                    let alongOK = (sAlongMid >= tAlongMin - 2.0 && sAlongMid <= tAlongMax + 2.0) || (alongOv / sAlongW >= 0.45)
                    guard alongOK else { return }
                }

                var decodedText: String
                var unverifiedCodes = false
                if let overrideText {
                    decodedText = overrideText
                    result.mapped += max(1, overrideText.count)
                } else if let metrics {
                    let res = metrics.decodeBytesToUnicode(decodedBytes)
                    decodedText = res.text
                    result.mapped += res.mappedCount
                    result.unmapped += res.unmappedCount
                    unverifiedCodes = metrics.ambiguousByteMap || (metrics.needsUnicodeMap && res.unmappedCount != 0)
                } else {
                    decodedText = String(bytes: decodedBytes, encoding: .windowsCP1252) ?? ""
                    result.unmapped += decodedBytes.count
                    unverifiedCodes = !decodedBytes.isEmpty
                }
                // Keep the hit geometry for an unreadable span so a neighbouring
                // readable run cannot silently make the whole selection editable.
                if targetRect != nil, unverifiedCodes, decodedText.isEmpty { decodedText = "\u{FFFD}" }
                guard !decodedText.isEmpty else { return }

                let angle = atan2(trm.b, trm.a)
                // The same start point with the text rise taken out: the line's own baseline. A
                // superscript sits above it but still belongs to it, which is what lets lines be
                // told apart by baseline without splitting off every raised or lowered character.
                let lineBaselinePt = overrideText != nil ? startPt :
                    CGPoint(x: segStartTS, y: 0).applying(textMatrix.concatenating(ctm))
                // Tc, Tw and Ts are lengths in unscaled text space. The write-back sets the font
                // size in page points under a unit `Tm`, so they are carried in page points too:
                // a slide drawn at `1 Tf` under a x30 `Tm` would otherwise come back with its
                // spacing thirty times too small, and one under a shrinking `cm` too large.
                let crossScale = cLen / (abs(textState.fontSize) > 1e-4 ? abs(textState.fontSize) : 12.0)
                // Write-back uses a unit text matrix with the vertical size baked into Tf.
                // The remaining horizontal stretch belongs in Tz, which also scales Tc and Tw.
                let effectiveHorizontalScale = (textState.horizScale < 0 ? -aLen : aLen) / cLen
                let detTrm = trm.a * trm.d - trm.b * trm.c
                let riseSign: CGFloat = detTrm < 0 ? -1.0 : 1.0
                let frag = ScannedTextFragment(
                    text: decodedText,
                    startBaselinePt: startPt,
                    endBaselinePt: endPt,
                    lineBaselinePt: lineBaselinePt,
                    pageRect: segRect,
                    fontSize: cLen,
                    fontFamily: activeEIFamily ?? metrics?.fontFamily,
                    isBold: activeEIBold ?? metrics?.isBold ?? false,
                    isItalic: activeEIItalic ?? metrics?.isItalic ?? false,
                    color: fillColor,
                    angleRadians: angle,
                    renderingMode: effectiveRenderingMode,
                    uAlong: uAlong,
                    uCross: uCross,
                    resourceName: overrideText != nil || textState.fontName.isEmpty ? nil : textState.fontName,
                    charSpace: textState.charSpace * crossScale,
                    wordSpace: metrics?.isTwoByteEncoding == true ? 0 : textState.wordSpace * crossScale,
                    horizScale: effectiveHorizontalScale,
                    textRise: textState.textRise * crossScale * riseSign,
                    colorSpec: fillSpec,
                    editorFont: metrics?.editorFont(
                        size: cLen,
                        bytes: targetRect != nil && overrideText == nil ? decodedBytes : [],
                        resolveTable: resolveEditorTable
                    ),
                    unverifiedCodes: unverifiedCodes,
                    hasActualText: overrideText != nil
                )
                if effectiveRenderingMode == 3 {
                    result.invisible.append(frag)
                } else {
                    result.visible.append(frag)
                }
            }

            for tok in tokens {
                guard tok.kind == .word, let op = tok.string(in: bytes) else {
                    operands.append(tok)
                    continue
                }

                switch op {
                case "q":
                    stateStack.append((ctm, fillColor, fillSpec, fillColorSpaceName, textState))
                    operands.removeAll(keepingCapacity: true)
                case "Q":
                    if let prev = stateStack.popLast() {
                        ctm = prev.ctm
                        fillColor = prev.fill
                        fillSpec = prev.fillSpec
                        fillColorSpaceName = prev.fillColorSpaceName
                        textState = prev.text
                    }
                    operands.removeAll(keepingCapacity: true)
                case "cm":
                    if operands.count >= 6,
                       let a = operands[operands.count - 6].number(in: bytes),
                       let b = operands[operands.count - 5].number(in: bytes),
                       let c = operands[operands.count - 4].number(in: bytes),
                       let d = operands[operands.count - 3].number(in: bytes),
                       let tx = operands[operands.count - 2].number(in: bytes),
                       let ty = operands[operands.count - 1].number(in: bytes) {
                        ctm = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty).concatenating(ctm)
                    }
                    operands.removeAll(keepingCapacity: true)
                case "rg":
                    if operands.count >= 3,
                       let r = operands[operands.count - 3].number(in: bytes),
                       let g = operands[operands.count - 2].number(in: bytes),
                       let b = operands[operands.count - 1].number(in: bytes) {
                        fillSpec = .rgb(r, g, b)
                        fillColor = fillSpec!.displayColor
                    }
                    operands.removeAll(keepingCapacity: true)
                case "g":
                    if let gray = operands.last?.number(in: bytes) {
                        fillSpec = .gray(gray)
                        fillColor = fillSpec!.displayColor
                    }
                    operands.removeAll(keepingCapacity: true)
                case "k":
                    if operands.count >= 4,
                       let c = operands[operands.count - 4].number(in: bytes),
                       let m = operands[operands.count - 3].number(in: bytes),
                       let y = operands[operands.count - 2].number(in: bytes),
                       let k = operands[operands.count - 1].number(in: bytes) {
                        fillSpec = .cmyk(c, m, y, k)
                        fillColor = fillSpec!.displayColor
                    }
                    operands.removeAll(keepingCapacity: true)
                case "cs":
                    // Remember the space so a following sc/scn can be re-emitted against it.
                    fillColorSpaceName = operands.last.flatMap { $0.nameValue(in: bytes) }
                    operands.removeAll(keepingCapacity: true)
                case "sc", "scn":
                    let nums = operands.compactMap { $0.number(in: bytes) }
                    // A trailing name means a pattern fill, whose components alone cannot describe it.
                    let patternName = operands.last.flatMap { $0.nameValue(in: bytes) }
                    if !nums.isEmpty || patternName != nil {
                        fillSpec = .spaced(
                            colorSpaceName: fillColorSpaceName,
                            components: nums,
                            patternName: patternName
                        )
                        fillColor = fillSpec!.displayColor
                    }
                    operands.removeAll(keepingCapacity: true)
                case "BDC", "BMC":
                    mcDepth += 1
                    if activeEIDepth == nil {
                        let tagTok = (op == "BDC" && operands.count >= 2) ? operands[operands.count - 2] : operands.last
                        if let tagStr = tagTok?.string(in: bytes), tagStr == "/EIUnicodeRun" {
                            activeEIDepth = mcDepth
                            markedLine = nil
                            if op == "BDC", let propStr = operands.last?.string(in: bytes), propStr.hasPrefix("<<") {
                                let logical = lastTopLevelDictValue(forKey: "EILogicalText", in: propStr)
                                    ?? lastTopLevelDictValue(forKey: "ActualText", in: propStr)
                                activeEIActualText = logical.flatMap { decodePDFStringValue($0) }
                                activeEIBold = lastTopLevelDictValue(forKey: "EIBold", in: propStr).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "true" }
                                activeEIItalic = lastTopLevelDictValue(forKey: "EIItalic", in: propStr).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "true" }
                                activeEIFamily = lastTopLevelDictValue(forKey: "EIFamily", in: propStr).flatMap { decodePDFStringValue($0) }
                            }
                        }
                    }
                    operands.removeAll(keepingCapacity: true)
                case "EMC":
                    if let d = activeEIDepth, mcDepth == d {
                        if let line = markedLine, let text = activeEIActualText {
                            // All invisible runs describe a single logical line. The
                            // first run alone may cover only its leading digits.
                            considerSegment(decodedBytes: [], overrideText: text, segStartTS: 0,
                                            segAdvTS: line.width, trm: line.origin, denom: 1,
                                            metrics: nil, effectiveRenderingMode: 0)
                        }
                        activeEIDepth = nil
                        activeEIActualText = nil
                        activeEIBold = nil
                        activeEIItalic = nil
                        activeEIFamily = nil
                        markedLine = nil
                    }
                    mcDepth = max(0, mcDepth - 1)
                    operands.removeAll(keepingCapacity: true)
                case "BT":
                    textMatrix = .identity
                    lineMatrix = .identity
                    operands.removeAll(keepingCapacity: true)
                case "ET":
                    operands.removeAll(keepingCapacity: true)
                case "Tr":
                    if let v = operands.last?.number(in: bytes) { textState.renderingMode = Int(v.rounded()) }
                    operands.removeAll(keepingCapacity: true)
                case "Tf":
                    if operands.count >= 2,
                       let size = operands[operands.count - 1].number(in: bytes),
                       var fName = operands[operands.count - 2].string(in: bytes) {
                        if fName.hasPrefix("/") { fName.removeFirst() }
                        textState.fontName = fName
                        textState.fontSize = size
                    }
                    operands.removeAll(keepingCapacity: true)
                case "TL":
                    if let v = operands.last?.number(in: bytes) { textState.leading = v }
                    operands.removeAll(keepingCapacity: true)
                case "Tc":
                    if let v = operands.last?.number(in: bytes) { textState.charSpace = v }
                    operands.removeAll(keepingCapacity: true)
                case "Tw":
                    if let v = operands.last?.number(in: bytes) { textState.wordSpace = v }
                    operands.removeAll(keepingCapacity: true)
                case "Tz":
                    if let v = operands.last?.number(in: bytes) { textState.horizScale = v / 100.0 }
                    operands.removeAll(keepingCapacity: true)
                case "Ts":
                    if let v = operands.last?.number(in: bytes) { textState.textRise = v }
                    operands.removeAll(keepingCapacity: true)
                case "Tm":
                    if operands.count >= 6,
                       let a = operands[operands.count - 6].number(in: bytes),
                       let b = operands[operands.count - 5].number(in: bytes),
                       let c = operands[operands.count - 4].number(in: bytes),
                       let d = operands[operands.count - 3].number(in: bytes),
                       let e = operands[operands.count - 2].number(in: bytes),
                       let f = operands[operands.count - 1].number(in: bytes) {
                        lineMatrix = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                        textMatrix = lineMatrix
                    }
                    operands.removeAll(keepingCapacity: true)
                case "Td":
                    if operands.count >= 2,
                       let tx = operands[operands.count - 2].number(in: bytes),
                       let ty = operands[operands.count - 1].number(in: bytes) {
                        lineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(lineMatrix)
                        textMatrix = lineMatrix
                    }
                    operands.removeAll(keepingCapacity: true)
                case "TD":
                    if operands.count >= 2,
                       let tx = operands[operands.count - 2].number(in: bytes),
                       let ty = operands[operands.count - 1].number(in: bytes) {
                        textState.leading = -ty
                        lineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(lineMatrix)
                        textMatrix = lineMatrix
                    }
                    operands.removeAll(keepingCapacity: true)
                case "T*":
                    lineMatrix = CGAffineTransform(translationX: 0, y: -textState.leading).concatenating(lineMatrix)
                    textMatrix = lineMatrix
                    operands.removeAll(keepingCapacity: true)
                case "Do":
                    if depth < 2, descendIntoForms,
                       let nameTok = operands.last, nameTok.kind == .name, var xName = nameTok.string(in: bytes) {
                        if xName.hasPrefix("/") { xName.removeFirst() }
                        if let fInfo = formInfos[xName] {
                            let effCTM = fInfo.matrix.concatenating(ctm)
                            let formRect = fInfo.bbox.applying(effCTM).standardized
                            if targetRect.map({ formRect.insetBy(dx: -3.0, dy: -3.0).intersects($0) }) ?? true,
                               let body = parser.objectBody(objNum: fInfo.objNum),
                               let dRange = topLevelDictionaryRange(in: body),
                               let fDict = String(bytes: body[dRange], encoding: .isoLatin1),
                               let fStream = decompressStreamObject(
                                   body,
                                   dictStr: fDict,
                                   resolvedLength: parser.resolveIntValue(forKey: "Length", in: fDict),
                                   resolvedDecodeParms: parser.resolveDictValue(forKey: "DecodeParms", in: fDict),
                                   resolvedFilters: parser.resolveFilterNames(in: fDict)
                               ) {
                                let fRes = extractResourcesDictionaryData(forPageDict: fDict, parser: &parser)
                                let nestedForms = loadFormInfos(resourcesData: fRes, parser: &parser)
                                let nestedFonts = loadFontMetrics(resourcesData: fRes, parser: &parser)
                                var mergedForms = formInfos
                                for (k, v) in nestedForms { mergedForms[k] = v }
                                var mergedFonts = fonts
                                for (k, v) in nestedFonts { mergedFonts[k] = v }
                                scanStream(
                                    fStream,
                                    tokens: tokenizeContentStream(fStream),
                                    formInfos: mergedForms,
                                    fonts: mergedFonts,
                                    initialCTM: effCTM,
                                    depth: depth + 1
                                )
                            }
                        }
                    }
                    operands.removeAll(keepingCapacity: true)
                case "Tj", "TJ", "'", "\"":
                    if let mainOp = operands.last {
                        if op == "'" {
                            lineMatrix = CGAffineTransform(translationX: 0, y: -textState.leading).concatenating(lineMatrix)
                            textMatrix = lineMatrix
                        } else if op == "\"", operands.count >= 3 {
                            if let aw = operands[operands.count - 3].number(in: bytes),
                               let ac = operands[operands.count - 2].number(in: bytes) {
                                textState.wordSpace = aw
                                textState.charSpace = ac
                            }
                            lineMatrix = CGAffineTransform(translationX: 0, y: -textState.leading).concatenating(lineMatrix)
                            textMatrix = lineMatrix
                        }

                        let effFS = abs(textState.fontSize) > 1e-4 ? textState.fontSize : 12.0
                        let tfs = CGAffineTransform(a: effFS * textState.horizScale, b: 0, c: 0, d: effFS, tx: 0, ty: textState.textRise)
                        let trm = tfs.concatenating(textMatrix).concatenating(ctm)
                        let rawDenom = effFS * textState.horizScale
                        let denom = abs(rawDenom) > 1e-4 ? rawDenom : 1.0
                        let fMetrics = fonts[textState.fontName]
                        let isOurUnicodeRun = (activeEIDepth != nil)
                        let effRenderMode = isOurUnicodeRun ? 0 : textState.renderingMode

                        let totalAdvTS: CGFloat
                        if isOurUnicodeRun, activeEIActualText != nil {
                            let adv = (op == "TJ" && mainOp.kind == .array)
                                ? estimateTJAdvanceInTextSpace(arrayTok: mainOp, in: bytes, metrics: fMetrics, fontSize: effFS, horizScale: textState.horizScale, charSpace: textState.charSpace, wordSpace: textState.wordSpace)
                                : estimateStringAdvanceInTextSpace(token: mainOp, in: bytes, metrics: fMetrics, fontSize: effFS, horizScale: textState.horizScale, charSpace: textState.charSpace, wordSpace: textState.wordSpace)
                            let origin = markedLine?.origin ?? trm
                            let end = CGPoint(x: adv / denom, y: 0).applying(trm)
                            let norm = origin.a * origin.a + origin.b * origin.b
                            if norm > 1e-8 {
                                let width = ((end.x - origin.tx) * origin.a + (end.y - origin.ty) * origin.b) / norm
                                markedLine = (origin, max(markedLine?.width ?? 0, width))
                            }
                            totalAdvTS = adv
                        } else if op == "TJ", mainOp.kind == .array {
                            let elems = tokenizeTJArrayInner(arrayTok: mainOp, in: bytes)
                            var curTS: CGFloat = 0
                            for elem in elems {
                                if elem.kind == .literal {
                                    let decoded = decodePDFStringBytes(token: elem, in: bytes)
                                    let segAdv = estimateStringAdvanceInTextSpace(
                                        token: elem, in: bytes, metrics: fMetrics,
                                        fontSize: effFS, horizScale: textState.horizScale,
                                        charSpace: textState.charSpace, wordSpace: textState.wordSpace
                                    )
                                    considerSegment(
                                        decodedBytes: decoded,
                                        overrideText: nil,
                                        segStartTS: curTS,
                                        segAdvTS: segAdv,
                                        trm: trm,
                                        denom: denom,
                                        metrics: fMetrics,
                                        effectiveRenderingMode: effRenderMode
                                    )
                                    curTS += segAdv
                                } else if elem.kind == .number, let num = elem.number(in: bytes) {
                                    curTS += (-num / 1000.0) * denom
                                }
                            }
                            totalAdvTS = curTS
                        } else {
                            let decoded = decodePDFStringBytes(token: mainOp, in: bytes)
                            let adv = estimateStringAdvanceInTextSpace(
                                token: mainOp, in: bytes, metrics: fMetrics,
                                fontSize: effFS, horizScale: textState.horizScale,
                                charSpace: textState.charSpace, wordSpace: textState.wordSpace
                            )
                            considerSegment(
                                decodedBytes: decoded,
                                overrideText: nil,
                                segStartTS: 0,
                                segAdvTS: adv,
                                trm: trm,
                                denom: denom,
                                metrics: fMetrics,
                                effectiveRenderingMode: effRenderMode
                            )
                            totalAdvTS = adv
                        }
                        if abs(totalAdvTS) > 1e-4 {
                            textMatrix = CGAffineTransform(translationX: totalAdvTS, y: 0).concatenating(textMatrix)
                        }
                    }
                    operands.removeAll(keepingCapacity: true)
                default:
                    operands.removeAll(keepingCapacity: true)
                }
            }
        }


        scanStream(
            contentData,
            tokens: tokens,
            formInfos: formInfos,
            fonts: fonts,
            initialCTM: .identity,
            depth: 0
        )
        return result
    }


    static func cachedEditableLines(
        onPage pageIndex: Int,
        inBaseData baseData: Data,
        cacheHandle: DocumentCacheHandle?
    ) -> [CachedEditableLine]? {
        guard pageIndex >= 0, baseData.count > 64 else { return nil }
        if let cached = cacheHandle?.editableLines(for: pageIndex) {
            return cached
        }

        var parser = PDFIncrementalFile(data: baseData, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return nil }

        let baseline: BaselinePageData
        if let cached = cacheHandle?.baseline(for: pageIndex) {
            baseline = cached
        } else {
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData),
                  let dictStr = String(bytes: pageObjData[pageDictRange], encoding: .isoLatin1),
                  let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else {
                return nil
            }
            let resourcesData = extractResourcesDictionaryData(forPageDict: dictStr, parser: &parser)
            let fresh = BaselinePageData(
                contentData: contentBytes,
                resourcesData: resourcesData,
                tokens: tokenizeContentStream(contentBytes),
                formInfos: loadFormInfos(resourcesData: resourcesData, parser: &parser)
            )
            cacheHandle?.setIfMissing(fresh, for: pageIndex)
            baseline = fresh
        }

        let fontMetrics: [String: PDFFontMetricsInfo]
        if let cachedFonts = cacheHandle?.fontMetrics(for: pageIndex) {
            fontMetrics = cachedFonts
        } else {
            let loaded = loadFontMetrics(resourcesData: baseline.resourcesData, parser: &parser, cacheHandle: cacheHandle)
            cacheHandle?.setFontMetrics(loaded, for: pageIndex)
            fontMetrics = loaded
        }
        parser.flushUpdatesToCache()

        let scanned = scanTextFragments(
            contentData: baseline.contentData,
            tokens: baseline.tokens,
            formInfos: baseline.formInfos,
            fonts: fontMetrics,
            parser: &parser,
            targetRect: nil
        )
        let totalGlyphs = scanned.mapped + scanned.unmapped
        let reliable = scanned.mapped > 0 && (scanned.unmapped == 0 || scanned.unmapped * 5 < totalGlyphs)

        var lines: [CachedEditableLine] = []
        for cluster in lineClusters(of: scanned.visible) {
            let nonEmpty = cluster.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard let first = nonEmpty.first else { continue }
            var unionRect = first.pageRect
            for frag in nonEmpty.dropFirst() {
                unionRect = unionRect.union(frag.pageRect)
            }
            lines.append(CachedEditableLine(rect: unionRect, paintsInk: true, isDecodable: reliable))
        }
        for cluster in lineClusters(of: scanned.invisible) {
            let nonEmpty = cluster.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard let first = nonEmpty.first else { continue }
            var unionRect = first.pageRect
            for frag in nonEmpty.dropFirst() {
                unionRect = unionRect.union(frag.pageRect)
            }
            lines.append(CachedEditableLine(rect: unionRect, paintsInk: false, isDecodable: reliable))
        }

        cacheHandle?.setEditableLines(lines, for: pageIndex)
        return lines
    }

    static func inspectTextLineRuns(
        onPage pageIndex: Int,
        intersectingRect targetRect: CGRect,
        focusPoint: CGPoint? = nil,
        inBaseData baseData: Data,
        cacheHandle: DocumentCacheHandle?
    ) -> InspectedTextLineResult? {
        guard pageIndex >= 0, baseData.count > 64,
              targetRect.width > 0.5, targetRect.height > 0.5 else { return nil }

        var parser = PDFIncrementalFile(data: baseData, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return nil }

        let baseline: BaselinePageData
        if let cached = cacheHandle?.baseline(for: pageIndex) {
            baseline = cached
        } else {
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData),
                  let dictStr = String(bytes: pageObjData[pageDictRange], encoding: .isoLatin1),
                  let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else {
                return nil
            }
            let resourcesData = extractResourcesDictionaryData(forPageDict: dictStr, parser: &parser)
            let fresh = BaselinePageData(
                contentData: contentBytes,
                resourcesData: resourcesData,
                tokens: tokenizeContentStream(contentBytes),
                formInfos: loadFormInfos(resourcesData: resourcesData, parser: &parser)
            )
            cacheHandle?.setIfMissing(fresh, for: pageIndex)
            baseline = fresh
        }

        let fontMetrics: [String: PDFFontMetricsInfo]
        if let cachedFonts = cacheHandle?.fontMetrics(for: pageIndex) {
            fontMetrics = cachedFonts
        } else {
            let loaded = loadFontMetrics(resourcesData: baseline.resourcesData, parser: &parser, cacheHandle: cacheHandle)
            cacheHandle?.setFontMetrics(loaded, for: pageIndex)
            fontMetrics = loaded
        }
        parser.flushUpdatesToCache()

        let scanned = scanTextFragments(
            contentData: baseline.contentData,
            tokens: baseline.tokens,
            formInfos: baseline.formInfos,
            fonts: fontMetrics,
            parser: &parser,
            targetRect: targetRect
        )
        let totalMapped = scanned.mapped
        let totalUnmapped = scanned.unmapped

        let rawFrags = !scanned.visible.isEmpty ? scanned.visible : scanned.invisible
        guard !rawFrags.isEmpty else { return nil }

        // A rectangle is not a line. Callers hand in whatever rectangle they have — a text outline
        // spanning a whole slide body, a multi-line selection, a line PDFKit measured on a rotated
        // page — and sorting everything inside it along the baseline used to interleave the lines
        // letter by letter, which the write-back then saved. So the fragments are first grouped
        // into the lines they actually sit on, and only the line under the focus is returned.
        let lines = lineClusters(of: rawFrags)
        let focus = focusPoint ?? CGPoint(x: targetRect.midX, y: targetRect.midY)
        guard let chosenLine = nearestLine(in: lines, to: focus) else { return nil }

        // A wide gap inside a line is a tab stop or a column gutter, not a space: Word sets a label
        // and its value as two runs on one baseline with a tab between them. Merging them would
        // drop the second run's position, so the line is split there and only the part under the
        // focus is taken.
        let segments = columnSegments(of: chosenLine)
        let segment = nearestSegment(in: segments, to: focus)
        let primaryU = segment[0].uAlong
        let sorted = segment

        func colorsClose(_ a: NSColor, _ b: NSColor) -> Bool {
            let ca = a.usingColorSpace(.sRGB) ?? a
            let cb = b.usingColorSpace(.sRGB) ?? b
            return abs(ca.redComponent - cb.redComponent) < 0.025 &&
                abs(ca.greenComponent - cb.greenComponent) < 0.025 &&
                abs(ca.blueComponent - cb.blueComponent) < 0.025
        }

        var mergedRuns: [InspectedTextRun] = []
        var mergedLineBaselines: [CGPoint] = []
        for frag in sorted {
            if let last = mergedRuns.last {
                let gap = (frag.startBaselinePt.x - last.endBaselinePt.x) * primaryU.x +
                    (frag.startBaselinePt.y - last.endBaselinePt.y) * primaryU.y
                // A TJ number is measured in horizontal ems. A compressed slide font can
                // have an ordinary word space well below 0.22 of its vertical point size.
                let horizontalEm = max(0.5, (last.fontSize * abs(last.horizScale)
                    + frag.fontSize * abs(frag.horizScale)) * 0.5)
                let needsSpace = gap > horizontalEm * 0.22 &&
                    !last.text.hasSuffix(" ") && !last.text.hasSuffix("\t") &&
                    !frag.text.hasPrefix(" ") && !frag.text.hasPrefix("\t")

                let sameStyle = last.isBold == frag.isBold &&
                    last.hasActualText == frag.hasActualText &&
                    last.isItalic == frag.isItalic &&
                    last.fontFamily == frag.fontFamily &&
                    abs(last.fontSize - frag.fontSize) < 0.4 &&
                    abs(last.angleRadians - frag.angleRadians) < 0.05 &&
                    abs(last.textRise - frag.textRise) < 0.25 &&
                    last.renderingMode == frag.renderingMode &&
                    abs(last.charSpace - frag.charSpace) < 0.05 &&
                    abs(last.wordSpace - frag.wordSpace) < 0.05 &&
                    abs(last.horizScale - frag.horizScale) < 0.01 &&
                    last.resourceName == frag.resourceName &&
                    last.editorFont == frag.editorFont &&
                    colorsClose(last.color, frag.color)

                // Keep each positioning change at the boundary that produced it. A single
                // aggregate width cannot tell the editor where the gap between two words was.
                let index = mergedRuns.count - 1
                let boundary = last.text.utf16.count
                // Ignore round-off in thousandth-em widths. Even tiny individual kern
                // changes split a TextKit run and then a PDF text operator on write-back.
                let explicitSpace = last.text.hasSuffix(" ") || frag.text.hasPrefix(" ")
                let localized = abs(gap) > max(0.001, 0.001 * horizontalEm)
                    && (abs(gap) <= 0.5 * horizontalEm || (gap > 0 && explicitSpace))
                if needsSpace {
                    mergedRuns[index].text.append(" ")
                    mergedRuns[index].adjustments.append((boundary, gap, true))
                } else if boundary > 0, localized {
                    let location = sameStyle && frag.text.hasPrefix(" ") ? boundary : boundary - 1
                    mergedRuns[index].adjustments.append((location, gap, false))
                }
                if sameStyle {
                    mergedRuns[index].text.append(frag.text)
                    mergedRuns[index].pageRect = last.pageRect.union(frag.pageRect)
                    mergedRuns[index].endBaselinePt = frag.endBaselinePt
                    continue
                }
                // At a style boundary that space still takes up room, along the old baseline.
                if needsSpace || localized {
                    mergedRuns[index].endBaselinePt = CGPoint(
                        x: last.endBaselinePt.x + gap * primaryU.x,
                        y: last.endBaselinePt.y + gap * primaryU.y
                    )
                }
            }
            mergedLineBaselines.append(frag.lineBaselinePt)
            mergedRuns.append(InspectedTextRun(
                text: frag.text,
                pageRect: frag.pageRect,
                startBaselinePt: frag.startBaselinePt,
                endBaselinePt: frag.endBaselinePt,
                fontSize: frag.fontSize,
                fontFamily: frag.fontFamily,
                isBold: frag.isBold,
                isItalic: frag.isItalic,
                color: frag.color,
                angleRadians: frag.angleRadians,
                renderingMode: frag.renderingMode,
                resourceName: frag.resourceName,
                charSpace: frag.charSpace,
                wordSpace: frag.wordSpace,
                horizScale: frag.horizScale,
                textRise: frag.textRise,
                colorSpec: frag.colorSpec,
                editorFont: frag.editorFont,
                hasActualText: frag.hasActualText
            ))
        }

        // Trim leading/trailing pure whitespace while keeping anchorBaseline accurate
        while let first = mergedRuns.first, first.text.trimmingCharacters(in: .whitespaces).isEmpty {
            mergedRuns.removeFirst()
            mergedLineBaselines.removeFirst()
        }
        while let last = mergedRuns.last, last.text.trimmingCharacters(in: .whitespaces).isEmpty {
            mergedRuns.removeLast()
            mergedLineBaselines.removeLast()
        }
        guard !mergedRuns.isEmpty, let anchor = mergedLineBaselines.first else { return nil }

        var unionRect = mergedRuns[0].pageRect
        for r in mergedRuns.dropFirst() { unionRect = unionRect.union(r.pageRect) }
        let totalGlyphs = totalMapped + totalUnmapped
        let unverified = segment.contains { $0.unverifiedCodes }
        let reliable = !unverified && totalMapped > 0 && (totalUnmapped == 0 || totalUnmapped * 5 < totalGlyphs)

        return InspectedTextLineResult(
            runs: mergedRuns,
            lineRect: unionRect,
            anchorBaseline: anchor,
            angleRadians: mergedRuns[0].angleRadians,
            decodedTextReliable: reliable,
            hasUnverifiedCodes: unverified,
            lineCount: lines.count,
            wasSplitAtColumnGap: segments.count > 1
        )
    }

}
