//
//  PDFFontResolver.swift
//  ExtractInteract
//
//  Works out which typeface a PDF font actually is, so editing text does not silently
//  substitute Helvetica for it.
//

import AppKit
import CoreText
import CryptoKit
import Foundation

/// Resolves a PDF font to something the editor can draw with.
///
/// Two routes, in order of fidelity:
///
/// 1. **The embedded program.** Most PDFs carry the font itself. `CTFontManagerCreateFontDescriptorFromData`
///    loads it in-process — no installation, no new entitlement, so it is sandbox-clean — and the
///    editor then draws in the document's real typeface, subset and all.
/// 2. **A trait-matched installed face.** When there is no usable program, pick the closest face
///    actually present on this Mac by name, then by `/FontDescriptor` traits, then by comparing
///    `/Widths` against the candidates' real advances. This is a guess, but a measured one, and it
///    beats falling through to Helvetica for everything.
///
/// A loaded descriptor also gets a cascade list pointing at its trait-matched face, so a character
/// missing from a subset is drawn by the same face the write-back will choose for it. Preview and
/// saved file then agree per character without any extra bookkeeping.
nonisolated public enum PDFFontResolver {

    // MARK: - Embedded font programs

    /// Which stream carried the font program, and therefore whether CoreText can read it.
    public enum EmbeddedKind: String, Sendable {
        /// `/FontFile2`: a TrueType sfnt. Loads.
        case trueType
        /// `/FontFile3` with `/Subtype /OpenType`: a complete sfnt. Loads.
        case openType
        /// `/FontFile3` with `/Subtype /Type1C` or `/CIDFontType0C`: bare CFF with no sfnt wrapper,
        /// which CoreText cannot open. Would need wrapping in a synthetic `'OTTO'` container.
        case bareCFF
        /// `/FontFile`: a Type 1 PFB. CoreText cannot open it either.
        case type1
        /// An sfnt that CoreText rejected, typically missing `head`, `maxp` or `hhea`.
        case strippedTrueType
    }

    public enum EmbeddedProgram: @unchecked Sendable {
        /// CoreText opened the program: the document's real typeface is available.
        case loaded(CTFontDescriptor, kind: EmbeddedKind, programHash: String = "")
        /// A program is embedded but cannot be opened. **This degrades the preview only** — the
        /// write-back still references the original font resource, so the saved file stays exact.
        case unsupported(kind: EmbeddedKind)
        /// No font program is embedded at all.
        case absent

        public var descriptor: CTFontDescriptor? {
            if case .loaded(let descriptor, _, _) = self { return descriptor }
            return nil
        }

        public var kind: EmbeddedKind? {
            switch self {
            case .loaded(_, let kind, _): return kind
            case .unsupported(let kind): return kind
            case .absent: return nil
            }
        }

        public var programHash: String? {
            if case .loaded(_, _, let hash) = self, !hash.isEmpty { return hash }
            return nil
        }
    }

    /// Opens a font program, routed by which stream it came from. Returns `.unsupported` rather than
    /// guessing when CoreText cannot read it, so callers can degrade deliberately.
    public static func loadEmbeddedProgram(_ data: Data, kind: EmbeddedKind) -> EmbeddedProgram {
        switch kind {
        case .bareCFF, .type1:
            // Not an sfnt, so there is nothing for CoreText to open.
            return .unsupported(kind: kind)
        case .trueType, .openType, .strippedTrueType:
            guard !data.isEmpty,
                  let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData) else {
                return .unsupported(kind: kind == .openType ? .openType : .strippedTrueType)
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return .loaded(descriptor, kind: kind, programHash: digest)
        }
    }

    /// Classifies a `/FontFile3` by its `/Subtype`, which says up front whether it is readable.
    public static func embeddedKindForFontFile3(subtype: String?) -> EmbeddedKind {
        switch subtype {
        case "OpenType": return .openType
        case "Type1C", "CIDFontType0C": return .bareCFF
        default:
            // An unlabelled /FontFile3 is most often bare CFF; treat it as unreadable rather than
            // claiming a typeface we cannot verify.
            return .bareCFF
        }
    }

    /// Attaches a cascade list so a character the embedded subset lacks is drawn by `fallback` —
    /// the same face the write-back will pick for it.
    public static func descriptorWithCascade(
        _ base: CTFontDescriptor,
        fallback: NSFontDescriptor?
    ) -> CTFontDescriptor {
        guard let fallback else { return base }
        let attributes: [CFString: Any] = [kCTFontCascadeListAttribute: [fallback]]
        return CTFontDescriptorCreateCopyWithAttributes(base, attributes as CFDictionary)
    }

    // MARK: - Traits read from the PDF

    /// What the PDF says the font should look like, used to find the closest installed face.
    public struct Traits: Sendable {
        /// `/BaseFont` with any subset prefix already stripped.
        public var baseFont: String
        /// `/FontDescriptor /FontFamily`, when present.
        public var family: String?
        /// `/FontDescriptor /FontWeight`, 100...900.
        public var weight: CGFloat?
        public var italicAngle: CGFloat
        /// `/FontDescriptor /Flags`, bit positions per PDF 32000-1 Table 123.
        public var flags: Int
        public var isBold: Bool
        public var isItalic: Bool
        /// `/Widths` in 1/1000 em, keyed by character code.
        public var widthsByCode: [Int: CGFloat] {
            didSet { sampleKey = Self.widthKey(widthsByCode) }
        }
        fileprivate var sampleKey: Int

        private static func widthKey(_ widths: [Int: CGFloat]) -> Int {
            var hash = Hasher()
            for code in 32...126 {
                if let w = widths[code], w > 0 {
                    hash.combine(code)
                    hash.combine(w)
                }
            }
            return hash.finalize()
        }

        public init(
            baseFont: String,
            family: String? = nil,
            weight: CGFloat? = nil,
            italicAngle: CGFloat = 0,
            flags: Int = 0,
            isBold: Bool = false,
            isItalic: Bool = false,
            widthsByCode: [Int: CGFloat] = [:]
        ) {
            self.baseFont = baseFont
            self.family = family
            self.weight = weight
            self.italicAngle = italicAngle
            self.flags = flags
            self.isBold = isBold
            self.isItalic = isItalic
            self.widthsByCode = widthsByCode
            self.sampleKey = Self.widthKey(widthsByCode)
        }

        /// Bit position 1 in `/Flags`.
        public var isFixedPitch: Bool { (flags & (1 << 0)) != 0 }
        /// Bit position 2.
        public var isSerif: Bool { (flags & (1 << 1)) != 0 }
        /// Bit position 3.
        public var isSymbolic: Bool { (flags & (1 << 2)) != 0 }

        /// `/FontWeight` translated to the 1...15 scale `NSFontManager` uses, where 5 is regular
        /// and 9 is bold. Keeping the real weight stops Light, Medium and Semibold collapsing
        /// into either Regular or Bold.
        public var fontManagerWeight: Int {
            guard let weight, weight > 0 else { return isBold ? 9 : 5 }
            switch weight {
            case ..<150: return 2
            case ..<250: return 3
            case ..<350: return 4
            case ..<450: return 5
            case ..<550: return 6
            case ..<650: return 8
            case ..<750: return 9
            case ..<850: return 10
            default: return 12
            }
        }
    }

    // MARK: - Stage 1: name mapping

    /// Maps the families Office and Windows documents actually use onto what macOS ships.
    ///
    /// Several have no equivalent at all — Calibri, Aptos and Segoe UI are not on macOS — so they
    /// map to the nearest humanist sans rather than being dropped. A family macOS does ship maps
    /// to itself so the real face wins.
    public static func mappedFamilyName(for rawName: String) -> String? {
        let stripped = stripSubsetPrefix(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        let lower = stripped.lowercased()

        // macOS's own system fonts must never be instantiated by their internal names.
        if stripped.hasPrefix(".") || lower.contains("sfns")
            || lower.hasPrefix("sfpro") || lower.hasPrefix("sfcompact") {
            return nil
        }

        let table: [(match: String, family: String)] = [
            // Shipped on macOS: map to themselves.
            ("timesnewroman", "Times New Roman"), ("times", "Times New Roman"),
            ("arial", "Arial"), ("helveticaneue", "Helvetica Neue"), ("helvetica", "Helvetica"),
            ("couriernew", "Courier New"), ("courier", "Courier"),
            ("georgia", "Georgia"), ("verdana", "Verdana"), ("trebuchet", "Trebuchet MS"),
            ("palatinolinotype", "Palatino"), ("palatino", "Palatino"),
            ("optima", "Optima"), ("futura", "Futura"), ("baskerville", "Baskerville"),
            ("garamond", "Garamond"), ("gill", "Gill Sans"), ("menlo", "Menlo"),
            ("monaco", "Monaco"), ("avenirnext", "Avenir Next"), ("avenir", "Avenir"),
            ("didot", "Didot"), ("hoefler", "Hoefler Text"), ("charter", "Charter"),
            // Windows-only, mapped to the nearest macOS equivalent.
            ("cambria", "Georgia"),
            ("constantia", "Palatino"),
            ("candara", "Optima"),
            ("corbel", "Helvetica Neue"),
            ("tahoma", "Verdana"),
            ("consolas", "Menlo"),
            ("lucidaconsole", "Menlo"),
            ("couriernewps", "Courier New"),
            ("centurygothic", "Avenir Next"),
            ("twcenmt", "Futura"),
            ("bookantiqua", "Palatino"),
            ("segoeui", "Helvetica Neue"),
            ("calibri", "Helvetica Neue"),
            ("aptos", "Helvetica Neue"),
            ("franklingothic", "Helvetica Neue"),
            ("myriad", "Helvetica Neue"),
            ("lato", "Helvetica Neue"),
            ("roboto", "Helvetica Neue"),
            ("opensans", "Helvetica Neue")
        ]
        for entry in table where lower.contains(entry.match) {
            return entry.family
        }
        return nil
    }

    public static func stripSubsetPrefix(_ name: String) -> String {
        let chars = Array(name)
        if chars.count > 7, chars[6] == "+", chars[0..<6].allSatisfy({ $0.isASCII && $0.isUppercase }) {
            return String(chars[7...])
        }
        return name
    }

    // MARK: - Stages 2 and 3: trait matching, then measurement

    /// Finds the installed face that best stands in for `traits`.
    ///
    /// Stage 1 trusts the name. Stage 2 asks the system for faces carrying the same symbolic
    /// traits. Stage 3 settles between them by measuring: for each candidate, compare the PDF's
    /// own `/Widths` against the face's real advances and keep the lowest mean absolute error.
    /// Without stage 3 "a serif font" can easily become a visibly wider or narrower serif font.
    public static func matchedFontDescriptor(for traits: Traits, size: CGFloat) -> NSFontDescriptor? {
        let resolvedSize = max(1, size)

        // Stage 1.
        if let mapped = mappedFamilyName(for: traits.family ?? traits.baseFont),
           let font = NSFontManager.shared.font(
            withFamily: mapped,
            traits: symbolicFontManagerTraits(traits),
            weight: traits.fontManagerWeight,
            size: resolvedSize
           ) {
            return font.fontDescriptor
        }

        // Stage 2: candidates chosen by the descriptor's own flags, each built with the real weight
        // and slant. A curated set is used rather than asking the system for every face carrying a
        // trait, because that returns hundreds of unpredictable results and makes the outcome
        // depend on what happens to be installed.
        let candidates = candidateFamilies(for: traits).compactMap { family in
            NSFontManager.shared.font(
                withFamily: family,
                traits: symbolicFontManagerTraits(traits),
                weight: traits.fontManagerWeight,
                size: resolvedSize
            )?.fontDescriptor
        }
        guard !candidates.isEmpty else { return nil }

        // Stage 3: settle it by measuring, when the PDF gave us widths to measure against.
        if !traits.widthsByCode.isEmpty {
            var best: (descriptor: NSFontDescriptor, error: CGFloat)?
            for candidate in candidates {
                guard let error = meanAbsoluteWidthError(
                    of: candidate, against: traits, size: resolvedSize
                ) else { continue }
                if best == nil || error < best!.error {
                    best = (candidate, error)
                }
            }
            if let best { return best.descriptor }
        }
        return candidates.first
    }

    /// The faces worth considering when the name gives nothing, picked by `/Flags`. macOS has no
    /// symbolic "serif" trait — serif-ness lives in the font class bits — so the distinction is
    /// made here and then settled by measurement.
    static func candidateFamilies(for traits: Traits) -> [String] {
        if traits.isFixedPitch {
            return ["Menlo", "Courier New", "Monaco", "Andale Mono"]
        }
        if traits.isSerif {
            return ["Times New Roman", "Georgia", "Palatino", "Baskerville", "Charter", "Hoefler Text"]
        }
        return ["Helvetica", "Helvetica Neue", "Arial", "Verdana", "Avenir Next", "Optima", "Gill Sans"]
    }

    public static func matchedFont(for traits: Traits, size: CGFloat) -> NSFont? {
        guard let descriptor = matchedFontDescriptor(for: traits, size: size) else { return nil }
        return NSFont(descriptor: descriptor, size: max(1, size))
    }

    private static func symbolicFontManagerTraits(_ traits: Traits) -> NSFontTraitMask {
        var mask: NSFontTraitMask = []
        if traits.isBold { mask.insert(.boldFontMask) }
        if traits.isItalic { mask.insert(.italicFontMask) }
        if traits.isFixedPitch { mask.insert(.fixedPitchFontMask) }
        return mask
    }

    /// Average difference, in ems, between the PDF's declared advances and a candidate's real ones.
    /// Only the printable ASCII range is compared, where a simple font's codes line up with
    /// characters closely enough for the comparison to mean something.
    static func meanAbsoluteWidthError(
        of descriptor: NSFontDescriptor,
        against traits: Traits,
        size: CGFloat
    ) -> CGFloat? {
        guard let font = NSFont(descriptor: descriptor, size: max(1, size)) else { return nil }
        let ctFont = font as CTFont
        let emSize = max(1, size)

        var total: CGFloat = 0
        var samples = 0
        for (code, width) in traits.widthsByCode where code >= 32 && code <= 126 && width > 0 {
            guard let scalar = UnicodeScalar(UInt32(code)) else { continue }
            var character = UniChar(scalar.value)
            var glyph = CGGlyph(0)
            guard CTFontGetGlyphsForCharacters(ctFont, &character, &glyph, 1), glyph != 0 else { continue }
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
            let candidateEm = advance.width / emSize
            let declaredEm = width / 1000.0
            total += abs(candidateEm - declaredEm)
            samples += 1
        }
        guard samples >= 4 else { return nil }
        return total / CGFloat(samples)
    }

    // MARK: - Putting it together

    /// Resolving a font means querying the font manager and measuring candidate advances, which is
    /// far too costly to repeat for every text fragment on a page. Results are memoised against
    /// everything that affects them.
    private static let memoLock = NSLock()
    private nonisolated(unsafe) static var memo: [String: NSFont] = [:]

    private static func memoKey(embedded: EmbeddedProgram, traits: Traits, size: CGFloat) -> String {
        let embeddedID: String
        if let program = embedded.programHash {
            // Same face name and traits do not imply the same glyph subset.
            embeddedID = "e\(program)"
        } else {
            embeddedID = "n\(embedded.kind?.rawValue ?? "none")"
        }
        // Size is part of the key because the measured match depends on it.
        let roundedSize = (size * 100).rounded() / 100
        return [
            embeddedID,
            traits.baseFont,
            traits.family ?? "",
            String(describing: traits.weight ?? -1),
            traits.isBold ? "b" : "-",
            traits.isItalic ? "i" : "-",
            String(traits.flags),
            String(traits.sampleKey),
            String(describing: roundedSize)
        ].joined(separator: "|")
    }

    /// The font the editor should draw a run in: the document's own typeface when it is readable,
    /// otherwise the closest measured stand-in. A readable embedded font also carries a cascade to
    /// that stand-in, so characters missing from a subset still render.
    public static func editorFont(
        embedded: EmbeddedProgram,
        traits: Traits,
        size: CGFloat
    ) -> NSFont? {
        let resolvedSize = max(1, size)
        if embedded.descriptor != nil && embedded.programHash == nil {
            return resolveEditorFont(embedded: embedded, traits: traits, size: resolvedSize)
        }
        let key = memoKey(embedded: embedded, traits: traits, size: resolvedSize)

        memoLock.lock()
        let cached = memo[key]
        memoLock.unlock()
        if let cached { return cached }

        let resolved = resolveEditorFont(embedded: embedded, traits: traits, size: resolvedSize)
        if let resolved {
            memoLock.lock()
            // Bound the table so a document with very many distinct fonts cannot grow it forever.
            if memo.count > 2000 { memo.removeAll(keepingCapacity: true) }
            memo[key] = resolved
            memoLock.unlock()
        }
        return resolved
    }

    /// The installed face used to **write** characters the page's own font cannot draw.
    ///
    /// Deliberately not the embedded program. `editorFont` hands back the document's own face, so
    /// what the editor shows matches the page — and that face is precisely the one missing the
    /// glyph. Measuring it to build a `/Widths` array gave 0 for every character the subset lacks,
    /// and a viewer that honours a declared width of zero draws the whole run at one pen position.
    /// A trait-matched installed face has the glyphs, so its widths describe what will be drawn.
    public static func standInFont(for traits: Traits, size: CGFloat) -> NSFont? {
        let resolvedSize = max(1, size)
        guard let descriptor = matchedFontDescriptor(for: traits, size: resolvedSize) else { return nil }
        return NSFont(descriptor: descriptor, size: resolvedSize)
    }

    private static func resolveEditorFont(
        embedded: EmbeddedProgram,
        traits: Traits,
        size: CGFloat
    ) -> NSFont? {
        let fallback = matchedFontDescriptor(for: traits, size: size)

        if let base = embedded.descriptor {
            let cascaded = descriptorWithCascade(base, fallback: fallback)
            if let font = NSFont(descriptor: cascaded as NSFontDescriptor, size: size) {
                return font
            }
        }
        if let fallback, let font = NSFont(descriptor: fallback, size: size) {
            return font
        }
        return nil
    }
}
