//
//  PDFContentStreamEditor.swift
//  ExtractInteract
//
//  100% Mac-native (Foundation + CoreGraphics + ImageIO + PDFKit + zlib) PDF content-stream
//  editor and incremental PDF writer. Moves, resizes, deletes, and embeds figures directly inside
//  the PDF page's content stream using compact incremental updates instead of white-box masking or
//  rewriting hundreds of untouched pages.
//

import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import zlib
import os

private nonisolated let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFContentStreamEditor")

/// A fill colour exactly as the content stream expressed it.
///
/// Flattening everything to sRGB loses information that matters on the way back out: CMYK
/// `0 0 0 1 k` and `0 0 0 rg` look identical on screen and print differently, and a Separation
/// spot colour cannot be written as `rg` at all. Keeping the operator form lets the write-back
/// re-emit what was actually there instead of an approximation of it.
public nonisolated enum PDFElementLayerPlacement: String, Codable, Sendable, Equatable {
    case auto
    case behindContent
    case inFrontOfContent
}

public nonisolated enum PDFColorSpec: Equatable, @unchecked Sendable {
    /// `g` / `G`
    case gray(CGFloat)
    /// `rg` / `RG`
    case rgb(CGFloat, CGFloat, CGFloat)
    /// `k` / `K`
    case cmyk(CGFloat, CGFloat, CGFloat, CGFloat)
    /// `cs` followed by `sc` / `scn`: a named colour space with its components, plus a pattern
    /// name when the fill was a pattern. Covers ICCBased, Separation, DeviceN, Indexed and Lab.
    case spaced(colorSpaceName: String?, components: [CGFloat], patternName: String?)
    /// The original operator bytes, replayed verbatim when nothing else can express the fill.
    case originalBytes(Data)

    /// Best-effort sRGB rendering, for the editor only. The stored form above is what gets written.
    public var displayColor: NSColor {
        func clamp(_ v: CGFloat) -> CGFloat { min(1, max(0, v)) }
        switch self {
        case .gray(let g):
            return NSColor(srgbRed: clamp(g), green: clamp(g), blue: clamp(g), alpha: 1)
        case .rgb(let r, let g, let b):
            return NSColor(srgbRed: clamp(r), green: clamp(g), blue: clamp(b), alpha: 1)
        case .cmyk(let c, let m, let y, let k):
            return NSColor(
                srgbRed: clamp((1 - c) * (1 - k)),
                green: clamp((1 - m) * (1 - k)),
                blue: clamp((1 - y) * (1 - k)),
                alpha: 1
            )
        case .spaced(_, let components, _):
            switch components.count {
            case 1: return PDFColorSpec.gray(components[0]).displayColor
            case 3: return PDFColorSpec.rgb(components[0], components[1], components[2]).displayColor
            case 4: return PDFColorSpec.cmyk(components[0], components[1], components[2], components[3]).displayColor
            default: return .black
            }
        case .originalBytes:
            return .black
        }
    }
}

public nonisolated struct PDFStyledTextRun: Equatable, @unchecked Sendable {
    public let text: String
    public let x: CGFloat
    public let baselineY: CGFloat
    public let fontSize: CGFloat
    public let isBold: Bool
    public let isItalic: Bool
    public let color: NSColor
    public let fontName: String?
    public let cosAngle: CGFloat
    public let sinAngle: CGFloat
    /// The `/Font` resource name this run came from, so the write-back can re-use the document's
    /// own font rather than substituting a Standard-14 one.
    public let resourceName: String?
    /// Text state in force, kept so a re-emitted run reproduces the original spacing exactly.
    public let charSpace: CGFloat
    public let wordSpace: CGFloat
    public let horizScale: CGFloat
    public let textRise: CGFloat
    /// The fill colour in its original operator form; `color` is the sRGB rendering of it.
    public let colorSpec: PDFColorSpec?

    public init(
        text: String,
        x: CGFloat,
        baselineY: CGFloat,
        fontSize: CGFloat,
        isBold: Bool,
        isItalic: Bool,
        color: NSColor,
        fontName: String? = nil,
        cosAngle: CGFloat = 1.0,
        sinAngle: CGFloat = 0.0,
        resourceName: String? = nil,
        charSpace: CGFloat = 0.0,
        wordSpace: CGFloat = 0.0,
        horizScale: CGFloat = 1.0,
        textRise: CGFloat = 0.0,
        colorSpec: PDFColorSpec? = nil
    ) {
        self.text = text
        self.x = x
        self.baselineY = baselineY
        self.fontSize = fontSize
        self.isBold = isBold
        self.isItalic = isItalic
        self.color = color
        self.fontName = fontName
        self.cosAngle = cosAngle
        self.sinAngle = sinAngle
        self.resourceName = resourceName
        self.charSpace = charSpace
        self.wordSpace = wordSpace
        self.horizScale = horizScale
        self.textRise = textRise
        self.colorSpec = colorSpec
    }

    /// The outline writer uses natural spacing and a single baseline.
    var canShapeBidiLine: Bool {
        fontSize >= 4 && abs(horizScale - 1) < 0.001 &&
        abs(charSpace) < 0.05 && abs(wordSpace) < 0.05 && abs(textRise) < 0.01
    }

    /// The same run with different word spacing, used to re-justify a line whose breaks moved.
    public func withWordSpace(_ newWordSpace: CGFloat) -> PDFStyledTextRun {
        PDFStyledTextRun(
            text: text,
            x: x,
            baselineY: baselineY,
            fontSize: fontSize,
            isBold: isBold,
            isItalic: isItalic,
            color: color,
            fontName: fontName,
            cosAngle: cosAngle,
            sinAngle: sinAngle,
            resourceName: resourceName,
            charSpace: charSpace,
            wordSpace: newWordSpace,
            horizScale: horizScale,
            textRise: textRise,
            colorSpec: colorSpec
        )
    }

    public func translatedBy(dx: CGFloat, dy: CGFloat) -> PDFStyledTextRun {
        PDFStyledTextRun(
            text: text,
            x: x + dx,
            baselineY: baselineY + dy,
            fontSize: fontSize,
            isBold: isBold,
            isItalic: isItalic,
            color: color,
            fontName: fontName,
            cosAngle: cosAngle,
            sinAngle: sinAngle,
            resourceName: resourceName,
            charSpace: charSpace,
            wordSpace: wordSpace,
            horizScale: horizScale,
            textRise: textRise,
            colorSpec: colorSpec
        )
    }
}

nonisolated enum PDFContentStreamEditor {

    // MARK: - Public Request Types

    struct MaskRequest: @unchecked Sendable {
        let origRect: CGRect
        let imageName: String?
        let sliceNames: [String]?
        let sliceRects: [CGRect]?
        let pairedShadowNames: [String]?
        let pairedShadowRects: [CGRect]?
        let drawIndex: Int?
        let formPath: [String]?
        let isVectorGraphic: Bool
        let fallbackMaskColor: NSColor

        init(
            origRect: CGRect,
            imageName: String?,
            sliceNames: [String]? = nil,
            sliceRects: [CGRect]? = nil,
            pairedShadowNames: [String]? = nil,
            pairedShadowRects: [CGRect]? = nil,
            drawIndex: Int? = nil,
            formPath: [String]? = nil,
            isVectorGraphic: Bool,
            fallbackMaskColor: NSColor
        ) {
            self.origRect = origRect
            self.imageName = imageName
            self.sliceNames = sliceNames
            self.sliceRects = sliceRects
            self.pairedShadowNames = pairedShadowNames
            self.pairedShadowRects = pairedShadowRects
            self.drawIndex = drawIndex
            self.formPath = formPath
            self.isVectorGraphic = isVectorGraphic
            self.fallbackMaskColor = fallbackMaskColor
        }
    }

    struct MoveRequest: @unchecked Sendable {
        let origRect: CGRect
        let newRect: CGRect
        let imageName: String?
        let sliceNames: [String]?
        let sliceRects: [CGRect]?
        let pairedShadowNames: [String]?
        let pairedShadowRects: [CGRect]?
        let drawIndex: Int?
        let formPath: [String]?
        let isVectorGraphic: Bool
        let fallbackCGImage: CGImage?
        let fallbackMaskColor: NSColor
        let layerPlacement: PDFElementLayerPlacement
        let zOrder: Int

        init(
            origRect: CGRect,
            newRect: CGRect,
            imageName: String?,
            sliceNames: [String]? = nil,
            sliceRects: [CGRect]? = nil,
            pairedShadowNames: [String]? = nil,
            pairedShadowRects: [CGRect]? = nil,
            drawIndex: Int? = nil,
            formPath: [String]? = nil,
            isVectorGraphic: Bool,
            fallbackCGImage: CGImage?,
            fallbackMaskColor: NSColor,
            layerPlacement: PDFElementLayerPlacement = .auto,
            zOrder: Int = 0
        ) {
            self.origRect = origRect
            self.newRect = newRect
            self.imageName = imageName
            self.sliceNames = sliceNames
            self.sliceRects = sliceRects
            self.pairedShadowNames = pairedShadowNames
            self.pairedShadowRects = pairedShadowRects
            self.drawIndex = drawIndex
            self.formPath = formPath
            self.isVectorGraphic = isVectorGraphic
            self.fallbackCGImage = fallbackCGImage
            self.fallbackMaskColor = fallbackMaskColor
            self.layerPlacement = layerPlacement
            self.zOrder = zOrder
        }
    }

    struct InsertRequest: @unchecked Sendable {
        let newRect: CGRect
        let cgImage: CGImage
        let layerPlacement: PDFElementLayerPlacement
        let zOrder: Int

        init(
            newRect: CGRect,
            cgImage: CGImage,
            layerPlacement: PDFElementLayerPlacement = .auto,
            zOrder: Int = 0
        ) {
            self.newRect = newRect
            self.cgImage = cgImage
            self.layerPlacement = layerPlacement
            self.zOrder = zOrder
        }
    }

    typealias StyledTextRun = PDFStyledTextRun

    struct TextEditRequest: @unchecked Sendable {
        let origRect: CGRect
        let replacementRuns: [StyledTextRun]
        let fallbackMaskColor: NSColor
        let allowFallbackMask: Bool
        /// The width this line must reach, when it is a re-broken line of a justified paragraph.
        ///
        /// `nil` for everything else, which is the overwhelming majority: a line keeps whatever
        /// word spacing it already had. Set only for a *changed, non-last* line of a paragraph
        /// whose left and right edges both lined up, because that is the only case where the
        /// stored spacing is now wrong.
        let justifyToMeasure: CGFloat?
        /// How many lines of the page this request is allowed to clear. One for a line edit; a
        /// paragraph hidden while it is being typed into clears all of its lines at once.
        let expectedLineCount: Int
        /// Whether the new text must land on the baseline of the text it replaces. False only when
        /// the text was deliberately dragged somewhere else.
        let verifyBaseline: Bool
        /// Cover & Retype: leave the original operators alone, paint the background colour over
        /// `origRect` and draw the new text on top. Used only when the user chose it for a line
        /// that cannot be rewritten in the document's own font safely.
        let coversOriginal: Bool
        /// True when the user intentionally started an edit with a leading newline so line 1 drops
        /// by a full line height relative to `origRect`.
        let allowsLeadingNewlineShift: Bool

        init(
            origRect: CGRect,
            replacementRuns: [StyledTextRun],
            fallbackMaskColor: NSColor = .white,
            allowFallbackMask: Bool = true,
            justifyToMeasure: CGFloat? = nil,
            expectedLineCount: Int = 1,
            verifyBaseline: Bool = true,
            coversOriginal: Bool = false,
            allowsLeadingNewlineShift: Bool = false
        ) {
            self.origRect = origRect
            self.replacementRuns = replacementRuns
            self.fallbackMaskColor = fallbackMaskColor
            self.allowFallbackMask = allowFallbackMask
            self.justifyToMeasure = justifyToMeasure
            self.expectedLineCount = max(1, expectedLineCount)
            self.verifyBaseline = verifyBaseline
            self.coversOriginal = coversOriginal
            self.allowsLeadingNewlineShift = allowsLeadingNewlineShift
        }
    }

    struct PageEditPlan: @unchecked Sendable {
        var deletes: [MaskRequest] = []
        var moves: [MoveRequest] = []
        var inserts: [InsertRequest] = []
        var textEdits: [TextEditRequest] = []

        var isEmpty: Bool { deletes.isEmpty && moves.isEmpty && inserts.isEmpty && textEdits.isEmpty }
    }

    /// What reading the page back after a text edit found.
    ///
    /// The write-back is checked by its result, not its intent: the page is read before and after
    /// the patch with the same scanner, and anything that changed has to be explained by one of the
    /// requested edits. This is what stops an edit that would scramble a page from ever being
    /// shown or saved, whatever bug upstream produced it.
    struct TextEditVerdict: Sendable, Equatable {
        enum Problem: Sendable, Equatable {
            /// The edit would clear text from more lines than it covers.
            case spansSeveralLines(found: Int, expected: Int)
            /// Text the engine cannot read sits where the new text goes, so both would show.
            case unreadableTextUnderEdit
            /// The new pieces of text land on top of each other.
            case overlappingText
            /// A title is painted more than once, e.g. as a foreground and offset shadow.
            case layeredOriginal
            /// A wrapped or widened edit would obscure a different line or column.
            case coversNeighbor
            /// What was written back does not read as what was typed: a character the page's
            /// fonts could not carry was left out rather than drawn.
            case textLost(expected: String, written: String)
            /// The new text would not sit on the line it replaces.
            case baselineMoved(points: CGFloat)
        }

        /// Problems found, keyed by the index of the request in `PageEditPlan.textEdits`.
        var problemsByEdit: [Int: [Problem]] = [:]
        /// Pieces of text outside every edit that the patch removed or moved.
        var disturbedElsewhere = 0

        var isSafe: Bool { problemsByEdit.isEmpty && disturbedElsewhere == 0 }

        static let neighborExplanation = "The new text overlaps other text on this page. Shorten it or reduce the font size."
        static let glyphExplanation = "Some characters can’t be drawn reliably in this PDF. Replace them or choose another font."
        static let bidiStyleExplanation = "This right-to-left line needs a single text style. Use one font, size and color for the line."

        /// One sentence for the person editing, naming the most important problem.
        var explanation: String {
            if disturbedElsewhere > 0 {
                return "Rewriting this line would also change text elsewhere on the page."
            }
            let all = problemsByEdit.keys.sorted().flatMap { problemsByEdit[$0] ?? [] }
            for problem in all {
                switch problem {
                case .spansSeveralLines:
                    return "This text is drawn together with neighbouring lines, so it can't be rewritten on its own."
                case .unreadableTextUnderEdit:
                    return "Part of this line uses a font the app can't read, so the old text would show through."
                case .overlappingText:
                    return "The new text would be drawn on top of itself."
                case .layeredOriginal:
                    return "This text has overlapping copies, possibly a shadow. Editing it could remove a layer."
                case .coversNeighbor:
                    return Self.neighborExplanation
                case .textLost:
                    return Self.glyphExplanation
                case .baselineMoved:
                    return "The new text wouldn't sit on the original line."
                }
            }
            return "This text can't be rewritten safely."
        }
    }

    struct InspectedTextRun: @unchecked Sendable {
        var text: String
        var pageRect: CGRect
        let startBaselinePt: CGPoint
        var endBaselinePt: CGPoint
        let fontSize: CGFloat
        let fontFamily: String?
        let isBold: Bool
        let isItalic: Bool
        let color: NSColor
        let angleRadians: CGFloat
        let renderingMode: Int
        /// The `/Font` resource this run was drawn with, so the write-back can re-use it.
        let resourceName: String?
        /// Text state in force when the run was drawn.
        let charSpace: CGFloat
        let wordSpace: CGFloat
        let horizScale: CGFloat
        let textRise: CGFloat
        /// The fill colour in its original operator form; `color` is only its sRGB rendering.
        let colorSpec: PDFColorSpec?
        /// The font the editor should draw this run in: the document's own typeface when readable.
        let editorFont: NSFont?
        /// Already in logical order from the editor's marked content.
        var hasActualText = false
        /// UTF-16 offsets into this run. A gap that supplied an implicit space specifies its
        /// entire advance. A positioning change beside an explicit glyph adds to its advance.
        var adjustments: [(offset: Int, points: CGFloat, replacesSpace: Bool)] = []
    }

    struct InspectedTextLineResult: @unchecked Sendable {
        let runs: [InspectedTextRun]
        let lineRect: CGRect
        /// The line's baseline at its first glyph, with any text rise removed.
        let anchorBaseline: CGPoint
        let angleRadians: CGFloat
        let decodedTextReliable: Bool
        var hasUnverifiedCodes = false
        /// How many distinct lines the requested rectangle held. Only the one under the focus is
        /// in `runs`; more than one means the caller's rectangle was wider than a line.
        var lineCount: Int = 1
        /// True when the line was split at a tab stop or column gap and only one side returned.
        var wasSplitAtColumnGap: Bool = false

        /// Whether the result is the whole of what the rectangle held. When it is not, the caller
        /// must edit `lineRect`, not its own rectangle, or it would remove text it never showed.
        var isNarrowerThanRequest: Bool { lineCount > 1 || wasSplitAtColumnGap }
    }

    struct BaselinePageData: @unchecked Sendable {
        let contentData: Data
        let resourcesData: Data?
        let tokens: [StreamToken]
        let formInfos: [String: FormXObjectInfo]
    }

    // MARK: - Session Baseline & XRef Cache (Zero Drift Across Saves / Undo / Redo)

    struct CachedXRefState: @unchecked Sendable {
        let baseByteCount: Int
        let prevStartXRef: Int
        var entries: [Int: XRefEntry]
        var objStmCache: [Int: [Int: Data]]
        let trailerSize: Int
        let rootObjNum: Int?
        let infoObjNum: Int?
        let idEntry: String?
        let usesXRefStream: Bool
        let isEncrypted: Bool
        var totalPageCount: Int
        var pageObjByIndex: [Int: Int]
    }

    /// Thread-safe handle to per-document cached XRef tables, `/Pages` map, and pre-tokenized baselines.
    /// Can be acquired once on `@MainActor` and used safely on background queues without touching `PDFDocument`.
    nonisolated struct CachedEditableLine: Sendable {
        let rect: CGRect
        let paintsInk: Bool
        let isDecodable: Bool
    }

    final class DocumentCacheHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var pages: [Int: BaselinePageData] = [:]
        private var fontMetricsByPage: [Int: [String: PDFFontMetricsInfo]] = [:]
        private var editableLinesByPage: [Int: [CachedEditableLine]] = [:]
        /// Opened font programs, keyed by a hash of the program's own bytes rather than by where it
        /// was referenced, so pages sharing a font share the work.
        private var embeddedFontsByProgramHash: [Int: PDFFontResolver.EmbeddedProgram] = [:]
        private var xrefState: CachedXRefState?

        /// Built at most once per document, and only when a replacement character needs rescuing.
        private var siblings: SiblingFontIndex?

        func siblingFontIndex() -> SiblingFontIndex? {
            lock.lock()
            let value = siblings
            lock.unlock()
            return value
        }

        func setSiblingFontIndex(_ index: SiblingFontIndex) {
            lock.lock()
            siblings = index
            lock.unlock()
        }

        func embeddedFont(forProgramHash hash: Int) -> PDFFontResolver.EmbeddedProgram? {
            lock.lock()
            let value = embeddedFontsByProgramHash[hash]
            lock.unlock()
            return value
        }

        func setEmbeddedFont(_ program: PDFFontResolver.EmbeddedProgram, forProgramHash hash: Int) {
            lock.lock()
            embeddedFontsByProgramHash[hash] = program
            lock.unlock()
        }

        func baseline(for pageIndex: Int) -> BaselinePageData? {
            lock.lock()
            let v = pages[pageIndex]
            lock.unlock()
            return v
        }

        func fontMetrics(for pageIndex: Int) -> [String: PDFFontMetricsInfo]? {
            lock.lock()
            let v = fontMetricsByPage[pageIndex]
            lock.unlock()
            return v
        }

        func setFontMetrics(_ metrics: [String: PDFFontMetricsInfo], for pageIndex: Int) {
            lock.lock()
            fontMetricsByPage[pageIndex] = metrics
            lock.unlock()
        }

        func setIfMissing(_ baseline: BaselinePageData, for pageIndex: Int) {
            lock.lock()
            if pages[pageIndex] == nil {
                pages[pageIndex] = baseline
            }
            lock.unlock()
        }

        func set(_ baseline: BaselinePageData, for pageIndex: Int) {
            lock.lock()
            pages[pageIndex] = baseline
            editableLinesByPage.removeValue(forKey: pageIndex)
            lock.unlock()
        }

        func editableLines(for pageIndex: Int) -> [CachedEditableLine]? {
            lock.lock()
            let v = editableLinesByPage[pageIndex]
            lock.unlock()
            return v
        }

        func setEditableLines(_ lines: [CachedEditableLine], for pageIndex: Int) {
            lock.lock()
            editableLinesByPage[pageIndex] = lines
            lock.unlock()
        }

        func allPageIndices() -> [Int] {
            lock.lock()
            let keys = Array(pages.keys)
            lock.unlock()
            return keys
        }

        func cachedXRef(baseByteCount: Int, startXRef: Int) -> CachedXRefState? {
            lock.lock()
            let s = xrefState
            lock.unlock()
            guard let s, s.baseByteCount == baseByteCount, s.prevStartXRef == startXRef else {
                return nil
            }
            return s
        }

        func storeXRef(_ state: CachedXRefState) {
            lock.lock()
            xrefState = state
            lock.unlock()
        }

        func mergeResolved(
            baseByteCount: Int,
            startXRef: Int,
            pageObjByIndex: [Int: Int],
            totalPageCount: Int,
            objStmCache: [Int: [Int: Data]]
        ) {
            lock.lock()
            if var existing = xrefState,
               existing.baseByteCount == baseByteCount,
               existing.prevStartXRef == startXRef {
                for (k, v) in pageObjByIndex where existing.pageObjByIndex[k] == nil {
                    existing.pageObjByIndex[k] = v
                }
                if totalPageCount > 0 && existing.totalPageCount == 0 {
                    existing.totalPageCount = totalPageCount
                }
                for (k, v) in objStmCache where existing.objStmCache[k] == nil {
                    existing.objStmCache[k] = v
                }
                xrefState = existing
            }
            lock.unlock()
        }

        fileprivate func snapshotForReplacement() -> (
            pages: [Int: BaselinePageData],
            fontMetricsByPage: [Int: [String: PDFFontMetricsInfo]],
            embeddedFontsByProgramHash: [Int: PDFFontResolver.EmbeddedProgram],
            xrefState: CachedXRefState?,
            siblings: SiblingFontIndex?
        ) {
            lock.lock()
            let copy = (pages, fontMetricsByPage, embeddedFontsByProgramHash, xrefState, siblings)
            lock.unlock()
            return copy
        }

        fileprivate func replaceContents(with snap: (
            pages: [Int: BaselinePageData],
            fontMetricsByPage: [Int: [String: PDFFontMetricsInfo]],
            embeddedFontsByProgramHash: [Int: PDFFontResolver.EmbeddedProgram],
            xrefState: CachedXRefState?,
            siblings: SiblingFontIndex?
        )) {
            lock.lock()
            editableLinesByPage.removeAll()
            pages = snap.pages
            fontMetricsByPage = snap.fontMetricsByPage
            embeddedFontsByProgramHash = snap.embeddedFontsByProgramHash
            xrefState = snap.xrefState
            siblings = snap.siblings
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            pages.removeAll()
            editableLinesByPage.removeAll()
            embeddedFontsByProgramHash.removeAll()
            fontMetricsByPage.removeAll()
            xrefState = nil
            siblings = nil
            lock.unlock()
        }
    }

    nonisolated(unsafe) static var baselineCacheKey: UInt8 = 0

    static func documentCache(for owner: AnyObject) -> DocumentCacheHandle {
        if let existing = objc_getAssociatedObject(owner, &baselineCacheKey) as? DocumentCacheHandle {
            return existing
        }
        let created = DocumentCacheHandle()
        objc_setAssociatedObject(owner, &baselineCacheKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    static func baselineCache(for owner: AnyObject) -> DocumentCacheHandle {
        documentCache(for: owner)
    }

    static func hasBaseline(for owner: AnyObject, pageIndex: Int) -> Bool {
        (objc_getAssociatedObject(owner, &baselineCacheKey) as? DocumentCacheHandle)?.baseline(for: pageIndex) != nil
    }

    static func baselinePageIndices(for owner: AnyObject) -> [Int] {
        (objc_getAssociatedObject(owner, &baselineCacheKey) as? DocumentCacheHandle)?.allPageIndices() ?? []
    }

    static func clearBaselines(for owner: AnyObject) {
        (objc_getAssociatedObject(owner, &baselineCacheKey) as? DocumentCacheHandle)?.removeAll()
    }

    /// Atomically migrates captured baselines & caches from a temporary staging owner onto the live document owner
    /// only after the rewritten file has been swapped onto disk (preventing failed saves or Save a Copy from poisoning live caches).
    static func replaceBaselines(for targetOwner: AnyObject, withFrom sourceOwner: AnyObject) {
        guard let sourceHandle = objc_getAssociatedObject(sourceOwner, &baselineCacheKey) as? DocumentCacheHandle else {
            clearBaselines(for: targetOwner)
            return
        }
        let snap = sourceHandle.snapshotForReplacement()
        documentCache(for: targetOwner).replaceContents(with: snap)
        sourceHandle.removeAll()
    }

    // MARK: - Live Preview & Incremental Save Entry Points

    struct LivePreviewPatch: @unchecked Sendable {
        let tailData: Data
        let totalByteCount: Int
        let totalPageCount: Int
    }

    /// Pre-parses XRef index, page object numbers, and pre-tokenized baselines for `pageIndices`
    /// without touching `PDFDocument` (safe to call on any background queue).
    static func prewarmDocumentCache(
        baseData: Data,
        pageIndices: [Int],
        cacheHandle: DocumentCacheHandle
    ) {
        guard baseData.count > 64 else { return }
        var parser = PDFIncrementalFile(data: baseData, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return }

        for pageIndex in pageIndices where pageIndex >= 0 {
            if cacheHandle.baseline(for: pageIndex) != nil { continue }
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData) else { continue }
            let dictBytes = pageObjData.subdata(in: pageDictRange)
            guard let dictStr = String(data: dictBytes, encoding: .isoLatin1),
                  let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else { continue }
            let resourcesData = extractResourcesDictionaryData(forPageDict: dictStr, parser: &parser)
            let tokens = tokenizeContentStream(contentBytes)
            let formInfos = loadFormInfos(resourcesData: resourcesData, parser: &parser)
            let baseline = BaselinePageData(
                contentData: contentBytes,
                resourcesData: resourcesData,
                tokens: tokens,
                formInfos: formInfos
            )
            cacheHandle.setIfMissing(baseline, for: pageIndex)
        }
        parser.flushUpdatesToCache()
    }

    /// Computes an incremental PDF trailer + updated object patch for in-memory live rendering
    /// (`VirtualIncrementalDataProvider`) using the exact same content-stream patcher as disk saves.
    static func buildLivePreviewPatch(
        editsByPage: [Int: PageEditPlan],
        againstBaseData baseData: Data,
        baselineOwner documentForBaselines: PDFDocument? = nil,
        cacheHandle: DocumentCacheHandle? = nil
    ) -> LivePreviewPatch? {
        guard baseData.count > 64 else { return nil }
        let resolvedHandle = cacheHandle ?? documentForBaselines.map { documentCache(for: $0) }
        var parser = PDFIncrementalFile(data: baseData, cacheHandle: resolvedHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return nil }

        guard let tail = buildIncrementalTail(
            editsByPage: editsByPage,
            parser: &parser,
            cacheHandle: resolvedHandle,
            compressStreams: false
        ) else {
            return nil
        }
        parser.flushUpdatesToCache()
        return LivePreviewPatch(
            tailData: tail,
            totalByteCount: baseData.count + tail.count,
            totalPageCount: parser.totalPageCount
        )
    }

    /// Patches one page in memory and reports how its text edits read back, returning BOTH the
    /// verification verdict and (when safe) the ready-to-apply `LivePreviewPatch` so callers do
    /// not have to patch and verify the page twice.
    static func evaluateAndBuildLivePreviewPatch(
        onPage pageIndex: Int,
        editsByPage: [Int: PageEditPlan],
        againstBaseData baseData: Data,
        cacheHandle: DocumentCacheHandle?
    ) -> (verdict: TextEditVerdict?, patch: LivePreviewPatch?) {
        guard let plan = editsByPage[pageIndex] else { return (TextEditVerdict(), nil) }
        guard baseData.count > 64 else { return (nil, nil) }
        var parser = PDFIncrementalFile(data: baseData, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return (nil, nil) }

        var lastVerdict: TextEditVerdict? = plan.textEdits.isEmpty ? TextEditVerdict() : nil
        let tail = buildIncrementalTail(
            editsByPage: editsByPage,
            parser: &parser,
            cacheHandle: cacheHandle,
            compressStreams: false,
            verdictOut: { page, v in
                if page == pageIndex { lastVerdict = v }
            }
        )
        parser.flushUpdatesToCache()
        guard let tail else {
            return (lastVerdict, nil)
        }
        let patch = LivePreviewPatch(
            tailData: tail,
            totalByteCount: baseData.count + tail.count,
            totalPageCount: parser.totalPageCount
        )
        return (lastVerdict ?? TextEditVerdict(), patch)
    }

    /// Patches one page in memory and reports how its text edits read back, without writing or
    /// showing anything. The editor asks this before hiding a line and before committing an edit.
    ///
    /// Returns `nil` when the page could not be patched at all, which callers treat as unsafe.
    static func evaluateTextEdits(
        onPage pageIndex: Int,
        plan: PageEditPlan,
        againstBaseData baseData: Data,
        cacheHandle: DocumentCacheHandle?
    ) -> TextEditVerdict? {
        guard !plan.textEdits.isEmpty else { return TextEditVerdict() }
        guard baseData.count > 64 else { return nil }
        var parser = PDFIncrementalFile(data: baseData, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted,
              let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
              let pageObjData = parser.objectBody(objNum: pageRef),
              let pageDictRange = topLevelDictionaryRange(in: pageObjData),
              let dictStr = String(bytes: pageObjData[pageDictRange], encoding: .isoLatin1) else { return nil }

        let baseline: BaselinePageData
        if let cached = cacheHandle?.baseline(for: pageIndex) {
            baseline = cached
        } else {
            guard let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else { return nil }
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
        let fonts: [String: PDFFontMetricsInfo]
        if let cachedFonts = cacheHandle?.fontMetrics(for: pageIndex) {
            fonts = cachedFonts
        } else {
            let loaded = loadFontMetrics(resourcesData: baseline.resourcesData, parser: &parser, cacheHandle: cacheHandle)
            cacheHandle?.setFontMetrics(loaded, for: pageIndex)
            fonts = loaded
        }
        var scratchObjNum = parser.trailerSize
        let result = patchContentStream(
            baseline.contentData,
            precomputedTokens: baseline.tokens,
            precomputedFontMetrics: fonts,
            cacheHandle: cacheHandle,
            plan: plan,
            formInfos: baseline.formInfos,
            existingResourceDictData: baseline.resourcesData,
            nextObjNum: &scratchObjNum,
            parser: &parser
        )
        parser.flushUpdatesToCache()
        return result?.textEditVerdict
    }

    /// Captures clean pre-edit `BaselinePageData` directly from PDF bytes for any pages missing a baseline
    /// (for example, immediately after `PDFDocument.write` rewrites and renumbers objects).
    static func ensureBaselines(
        forPages pageIndices: Set<Int>,
        from pdfData: Data,
        baselineOwner: AnyObject,
        overwriteExisting: Bool = false
    ) {
        guard !pageIndices.isEmpty, pdfData.count > 64 else { return }
        let cacheBox = baselineCache(for: baselineOwner)
        var parser = PDFIncrementalFile(data: pdfData, cacheHandle: cacheBox)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return }
        for pageIndex in pageIndices.sorted() {
            if !overwriteExisting, cacheBox.baseline(for: pageIndex) != nil { continue }
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData) else { continue }
            let dictBytes = pageObjData.subdata(in: pageDictRange)
            guard let dictStr = String(data: dictBytes, encoding: .isoLatin1),
                  let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else { continue }
            let resourcesData = extractResourcesDictionaryData(forPageDict: dictStr, parser: &parser)
            let baseline = BaselinePageData(
                contentData: contentBytes,
                resourcesData: resourcesData,
                tokens: tokenizeContentStream(contentBytes),
                formInfos: loadFormInfos(resourcesData: resourcesData, parser: &parser)
            )
            if overwriteExisting {
                cacheBox.set(baseline, for: pageIndex)
            } else {
                cacheBox.setIfMissing(baseline, for: pageIndex)
            }
        }
        parser.flushUpdatesToCache()
    }

    /// Applies figure moves, deletes, inserts, and optional `/Info` metadata updates directly inside
    /// the target pages' PDF content streams and appends a compact incremental update to `fileURL`
    /// (O(edited pages), zero full-file rewrite).
    /// Returns `true` when all edits succeeded incrementally; `false` falls back cleanly.
    static func applyIncrementalUpdates(
        editsByPage: [Int: PageEditPlan],
        infoAttributes: [AnyHashable: Any]? = nil,
        toFileAt fileURL: URL,
        baselineOwner documentForBaselines: AnyObject? = nil,
        verifyAfterWrite: Bool = true
    ) -> Bool {
        let hasInfoPatch = !(infoAttributes?.isEmpty ?? true)
        guard !editsByPage.isEmpty || hasInfoPatch else { return true }
        guard let mappedData = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
              mappedData.count > 64 else {
            return false
        }

        let cacheHandle = documentForBaselines.map { documentCache(for: $0) }
        var parser = PDFIncrementalFile(data: mappedData, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else {
            return false
        }

        guard let increment = buildIncrementalTail(
            editsByPage: editsByPage,
            infoAttributes: infoAttributes,
            parser: &parser,
            cacheHandle: cacheHandle,
            compressStreams: true
        ) else {
            return false
        }
        parser.flushUpdatesToCache()
        guard !increment.isEmpty else { return true }

        do {
            let handle = try FileHandle(forUpdating: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: increment)
            try handle.close()
        } catch {
            log.error("Incremental append failed")
            return false
        }

        if verifyAfterWrite {
            guard let checkDoc = PDFDocument(url: fileURL),
                  (parser.totalPageCount == 0 || checkDoc.pageCount == parser.totalPageCount),
                  verifyPatchedStreams(in: fileURL, pageIndices: Set(editsByPage.keys)) else {
                return false
            }
        }
        return true
    }

    static func buildIncrementalTail(
        editsByPage: [Int: PageEditPlan],
        infoAttributes: [AnyHashable: Any]? = nil,
        parser: inout PDFIncrementalFile,
        cacheHandle: DocumentCacheHandle?,
        compressStreams: Bool,
        verdictOut: ((Int, TextEditVerdict?) -> Void)? = nil
    ) -> Data? {
        var appendedObjects: [(objNum: Int, body: Data)] = []
        var nextObjNum = parser.trailerSize

        for pageIndex in editsByPage.keys.sorted() {
            guard let plan = editsByPage[pageIndex] else { continue }
            let hadCachedBaseline = cacheHandle?.baseline(for: pageIndex) != nil
            if plan.isEmpty && !hadCachedBaseline { continue }
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData) else {
                return nil
            }

            let dictBytes = pageObjData.subdata(in: pageDictRange)
            guard let dictStr = String(data: dictBytes, encoding: .isoLatin1) else { return nil }

            let baseline: BaselinePageData
            if let cached = cacheHandle?.baseline(for: pageIndex) {
                baseline = cached
            } else {
                guard let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else {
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

            let cachedFonts: [String: PDFFontMetricsInfo]?
            if !plan.textEdits.isEmpty {
                if let existing = cacheHandle?.fontMetrics(for: pageIndex) {
                    cachedFonts = existing
                } else {
                    let loaded = loadFontMetrics(resourcesData: baseline.resourcesData, parser: &parser, cacheHandle: cacheHandle)
                    cacheHandle?.setFontMetrics(loaded, for: pageIndex)
                    cachedFonts = loaded
                }
            } else {
                cachedFonts = nil
            }

            guard let patchResult = patchContentStream(
                baseline.contentData,
                precomputedTokens: baseline.tokens,
                precomputedFontMetrics: cachedFonts,
                cacheHandle: cacheHandle,
                plan: plan,
                formInfos: baseline.formInfos,
                existingResourceDictData: baseline.resourcesData,
                nextObjNum: &nextObjNum,
                parser: &parser
            ) else {
                return nil
            }
            // Never show or save a page whose text edit reads back wrong. The editor checks each
            // edit before committing it, so this only catches what slipped past that check; the
            // file on disk is left as it was.
            verdictOut?(pageIndex, patchResult.textEditVerdict)
            if let verdict = patchResult.textEditVerdict, !verdict.isSafe {
                log.error("Refused text edit")
                return nil
            }

            appendedObjects.append(contentsOf: patchResult.extraObjects)

            let contentsObjNum = nextObjNum
            nextObjNum += 1
            var streamBody: Data
            if compressStreams, let compressedStream = compressFlate(patchResult.updatedContent) {
                streamBody = Data("<< /Filter /FlateDecode /Length \(compressedStream.count) >>\nstream\n".utf8)
                streamBody.append(compressedStream)
            } else {
                streamBody = Data("<< /Length \(patchResult.updatedContent.count) >>\nstream\n".utf8)
                streamBody.append(patchResult.updatedContent)
            }
            streamBody.append(Data("\nendstream".utf8))
            appendedObjects.append((contentsObjNum, streamBody))

            var updatedPageDictStr = replaceOrInsertDictEntry(
                in: dictStr,
                key: "Contents",
                value: "\(contentsObjNum) 0 R"
            )
            if !patchResult.addedXObjectRefs.isEmpty || !patchResult.addedFontRefs.isEmpty {
                var updatedResStr = resolveResourcesWithInlineSubdicts(
                    resourcesData: baseline.resourcesData,
                    includeXObject: !patchResult.addedXObjectRefs.isEmpty,
                    includeFont: !patchResult.addedFontRefs.isEmpty,
                    parser: &parser
                )
                if !patchResult.addedXObjectRefs.isEmpty {
                    updatedResStr = mergeSubdictEntries(
                        key: "XObject",
                        intoResourcesStr: updatedResStr,
                        entries: patchResult.addedXObjectRefs
                    )
                }
                if !patchResult.addedFontRefs.isEmpty {
                    updatedResStr = mergeSubdictEntries(
                        key: "Font",
                        intoResourcesStr: updatedResStr,
                        entries: patchResult.addedFontRefs
                    )
                }
                let resObjNum = nextObjNum
                nextObjNum += 1
                guard let resourceBytes = updatedResStr.data(using: .isoLatin1) else { return nil }
                appendedObjects.append((resObjNum, resourceBytes))
                updatedPageDictStr = replaceOrInsertDictEntry(
                    in: updatedPageDictStr,
                    key: "Resources",
                    value: "\(resObjNum) 0 R"
                )
            }

            // These strings are byte views of existing PDF syntax. Literal
            // strings inside may contain opaque data, including binary IDs.
            guard let pageBytes = updatedPageDictStr.data(using: .isoLatin1) else { return nil }
            appendedObjects.append((pageRef, pageBytes))
        }

        var infoObjNumOverride: Int? = nil
        if let infoAttributes, !infoAttributes.isEmpty,
           let infoDictData = serializeInfoDictionary(infoAttributes) {
            let newInfoObjNum = nextObjNum
            nextObjNum += 1
            appendedObjects.append((newInfoObjNum, infoDictData))
            infoObjNumOverride = newInfoObjNum
        }

        guard !appendedObjects.isEmpty else { return Data() }
        return parser.buildIncrementalAppend(
            objects: appendedObjects,
            newSize: nextObjNum,
            overrideInfoObjNum: infoObjNumOverride
        )
    }

    /// Serializes a PDF `/Info` dictionary per ISO 32000-1 §14.3.3 for compact incremental metadata updates.
    static func serializeInfoDictionary(_ attributes: [AnyHashable: Any]) -> Data? {
        var entries: [(key: String, pdfValue: String)] = []
        var seenKeys: Set<String> = []

        for (rawKey, rawValue) in attributes {
            let keyName: String
            if let s = rawKey.base as? String {
                keyName = s
            } else if let attr = rawKey.base as? PDFDocumentAttribute {
                keyName = attr.rawValue
            } else {
                continue
            }
            guard !keyName.isEmpty, !seenKeys.contains(keyName) else { continue }

            let encodedValue: String?
            if keyName == PDFDocumentAttribute.keywordsAttribute.rawValue {
                let list = PDFTOCMarker.keywords(from: rawValue)
                if list.isEmpty { continue }
                encodedValue = encodePDFString(PDFTOCMarker.joined(list))
            } else if keyName == "AAPL:Keywords" {
                let list = PDFTOCMarker.keywords(from: rawValue)
                if list.isEmpty { continue }
                encodedValue = "[ " + list.map { encodePDFString($0) }.joined(separator: " ") + " ]"
            } else if let date = rawValue as? Date {
                encodedValue = encodePDFDate(date)
            } else if let str = rawValue as? String {
                encodedValue = encodePDFString(str)
            } else if let list = rawValue as? [String] {
                if list.isEmpty { continue }
                encodedValue = encodePDFString(PDFTOCMarker.joined(list))
            } else {
                continue
            }

            if let encodedValue {
                seenKeys.insert(keyName)
                entries.append((keyName, encodedValue))
            }
        }

        guard !entries.isEmpty else { return nil }
        entries.sort { $0.key < $1.key }
        let body = entries.map { "/\(encodePDFName($0.key)) \($0.pdfValue)" }.joined(separator: "\n")
        return Data("<<\n\(body)\n>>".utf8)
    }

    static func encodePDFName(_ name: String) -> String {
        var out = ""
        out.reserveCapacity(name.count)
        let delimiters: Set<UInt8> = [40, 41, 60, 62, 91, 93, 123, 125, 47, 37, 35] // ()<>[]{}/%#
        for b in name.utf8 {
            if b < 33 || b > 126 || delimiters.contains(b) {
                out += String(format: "#%02X", b)
            } else {
                out.append(Character(UnicodeScalar(b)))
            }
        }
        return out
    }

    static func encodePDFString(_ string: String) -> String {
        let isPurePrintableASCII = string.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value <= 126 }
        if isPurePrintableASCII {
            var escaped = ""
            escaped.reserveCapacity(string.count + 8)
            for ch in string {
                switch ch {
                case "\\": escaped += "\\\\"
                case "(": escaped += "\\("
                case ")": escaped += "\\)"
                default: escaped.append(ch)
                }
            }
            return "(\(escaped))"
        }
        // UTF-16BE with BOM (ISO 32000-1 §7.9.2.2) — lossless across CoreGraphics, PDFKit, and Preview.app
        var hex = "<FEFF"
        hex.reserveCapacity(6 + string.utf16.count * 4)
        for unit in string.utf16 {
            hex += String(format: "%04X", unit)
        }
        hex += ">"
        return hex
    }

    static func encodePDFDate(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "(D:%04d%02d%02d%02d%02d%02dZ)",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

}
